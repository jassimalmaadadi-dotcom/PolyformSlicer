import XCTest
@testable import Studio

/// Exercise the same report reducer and palette planner as automatic sync. No
/// connection is created. Every inventory is bound to one simulated session.
final class StudioAMSResyncMaintenanceTests: XCTestCase {
    private let colors = ["#E24C22", "#1B7339", "#2244CC", "#DDEEFF"]
    private let binding = StudioH2CObservationBinding(deviceKey: "OFFLINE_AMS_RESYNC", transportSessionID: UUID(),
                                                       selectionGeneration: 1, connectionGeneration: 1)

    private func receipt(_ seconds: Double) -> StudioH2CObservationReceipt {
        .init(receivedAt: Date(timeIntervalSince1970: 1_800_000_000 + seconds), receivedUptime: 100 + seconds)
    }

    private func catalog(_ model: String) -> ProfileCatalogState {
        var value = ProfileCatalogState()
        let sides = model == "H2C" ? [1, 0] : [0]
        let flows = [StudioNozzleFlow(value: 0, label: "Standard", variant: "Direct Drive Standard"),
                     StudioNozzleFlow(value: 1, label: "High Flow", variant: "Direct Drive High Flow")]
        let process = "Standard @\(model)"
        value.printers = [StudioPreset(name: "Bambu Lab \(model) 0.4 nozzle", alias: "", compatible: true,
            nozzleCount: sides.count, system: true, printerModel: "Bambu Lab " + model, defaultProcess: process,
            nozzleDiameters: Array(repeating: 0.4, count: sides.count),
            nozzleCapabilities: sides.indices.map { .init(logicalExtruder: $0 + 1, maximumCount: $0 == 0 ? 1 : 6,
                                                         defaultVolumeType: 0, flows: flows) },
            physicalExtruderMap: sides)]
        value.processes = [StudioPreset(name: process, alias: "Standard", compatible: true, system: true)]
        value.filaments = [StudioPreset(name: "PLA @\(model)", alias: "PLA", compatible: true, system: true,
            filamentType: "PLA", filamentID: "GFA00", settingID: "pla-" + model,
            filamentExtruderVariants: flows.map(\.variant))]
        return value
    }

    private func observe(_ code: String, trays: [Int], bits: String, at time: Double,
                         observer: inout StudioPrinterSyncObservedInventory,
                         reducer: inout StudioPrinterTelemetryReducer) throws {
        let rows = trays.map { index in
            ["id": String(index), "tray_info_idx": "GFA00", "tray_type": "PLA",
             "tray_color": String(colors[index].dropFirst()) + "FF"]
        }
        let unit: [String: Any] = ["id": "0", "info": code == "N7" ? "003" : "001", "tray": rows]
        let ams: [String: Any] = ["ams_exist_bits": "1", "tray_exist_bits": bits, "ams": [unit]]
        let report: [String: Any] = ["command": "push_status", "msg": 0, "printer_type": code, "gcode_state": "IDLE",
                                      "nozzle_diameter": "0.4", "nozzle_type": "hardened_steel", "ams": ams]
        let data = try JSONSerialization.data(withJSONObject: ["print": report])
        _ = try reducer.consume(data)
        try observer.consume(data, report: reducer.latestH2CEvent?.report, receipt: receipt(time), binding: binding)
    }

    func testP1SAndP2SAutomaticOneFourOneRebuildsAllMaterialRowsInTrayOrder() throws {
        for (model, code) in [("P1S", "C12"), ("P2S", "N7")] {
            let choices = catalog(model), printer = choices.printers[0]
            var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
            var selection = ProfileSelection(), palette = ["#111111"]
            for (time, trays, bits) in [(0.0, [0], "1"), (1.0, [3, 0, 2, 1], "F"), (2.0, [2], "4")] {
                try observe(code, trays: trays, bits: bits, at: time, observer: &observer, reducer: &reducer)
                let hardware = try observer.syncInventory(kind: .printer, catalog: choices, now: receipt(time))
                let spools = try observer.syncInventory(kind: .filaments, catalog: choices, now: receipt(time))
                let draft = try StudioPrinterSync.automaticDraft(inputs: .init(hardware: hardware, spools: spools),
                    printer: printer, current: selection, colors: palette, previous: choices,
                    choices: choices, untouched: true, origin: nil)
                selection = draft.selection
                palette = draft.colors
                let ordered = trays.sorted()
                XCTAssertEqual(selection.printer, printer.name)
                XCTAssertEqual(selection.process, printer.defaultProcess)
                XCTAssertEqual(selection.filaments, Array(repeating: choices.filaments[0].name, count: trays.count))
                XCTAssertEqual(selection.commandValue["filament_map"] as? [Int], Array(repeating: 1, count: trays.count))
                XCTAssertEqual(selection.commandValue["filament_volume_map"] as? [Int], Array(repeating: 0, count: trays.count))
                XCTAssertEqual(palette, ordered.map { colors[$0] })
                XCTAssertEqual(draft.slots.count, ordered.count)
                XCTAssertEqual(ordered.indices.compactMap { draft.slots[$0]?.trayID }, ordered)
                XCTAssertEqual(draft.unmatched, 0)
            }
        }
    }

    func testSavedH2CRowsKeepTheirColorsWhenMovingToP2SAndRejectInvalidCounts() throws {
        let previous = catalog("H2C"), choices = catalog("P2S"), printer = choices.printers[0]
        var saved = ProfileSelection()
        saved.printer = previous.printers[0].name
        saved.process = previous.processes[0].name
        saved.filaments = Array(repeating: previous.filaments[0].name, count: 4)
        let settings = ["filament_map": "2,1,2,1", "filament_volume_map": "1,0,1,0",
                        "nozzle_volume_type": "Standard,High Flow", "extruder_max_nozzle_count": "1,6",
                        "extruder_nozzle_stats": "Standard#1;High Flow#1"]
        try saved.readMappings(from: settings)
        XCTAssertEqual(saved.filamentMap, [2, 1, 2, 1])
        XCTAssertEqual(saved.filamentVolumeMap, [1, 0, 1, 0])
        for (key, value) in [("filament_map", "2"), ("filament_volume_map", "0,0,0"),
                             ("filament_volume_map", "0,0,0,0,0")] {
            var rejected = saved, invalid = settings
            invalid[key] = value
            XCTAssertThrowsError(try rejected.readMappings(from: invalid))
            XCTAssertEqual(rejected, saved)
        }
        let reported = StudioPrinterSyncInventory(kind: .printer, binding: binding, model: printer.printerModel,
                                                  legacyNozzleDiameter: 0.4)
        let inputs = StudioPrinterSyncAction.AutomaticInventory(hardware: reported, spools: nil)
        let draft = try StudioPrinterSync.automaticDraft(inputs: inputs, printer: printer, current: saved, colors: colors,
            previous: previous, choices: choices, untouched: false, origin: nil, restoring: true)
        XCTAssertEqual(draft.selection.printer, printer.name)
        XCTAssertEqual(draft.selection.process, printer.defaultProcess)
        XCTAssertEqual(draft.selection.filaments, Array(repeating: choices.filaments[0].name, count: 4))
        XCTAssertEqual(draft.selection.filamentMap, [1, 1, 1, 1])
        XCTAssertEqual(draft.selection.filamentVolumeMap, [0, 0, 0, 0])
        XCTAssertEqual(draft.colors, colors)
        XCTAssertThrowsError(try StudioPrinterSync.automaticDraft(inputs: inputs, printer: printer, current: saved,
            colors: [colors[0]], previous: previous, choices: choices, untouched: true, origin: nil))
    }

    func testH2CSideAndFlowFollowPhysicalFeedEvenWhenSlotsArriveInReverseOrder() throws {
        let choices = catalog("H2C"), printer = choices.printers[0]
        let nozzles = [0, 1].map { physical in
            StudioPrinterNozzle(id: physical, position: nil, location: nil, diameter: 0.4,
                                type: physical == 0 ? "HH01" : "HS01", status: 0, filamentID: nil, color: nil, wear: nil)
        }
        let hardware = StudioPrinterSyncInventory(kind: .printer, binding: binding, model: printer.printerModel, nozzles: nozzles)
        let slots = [1, 0].map { physical in
            StudioPrinterSyncSlot(amsID: physical, trayID: 0, physicalExtruderID: physical,
                filamentID: "GFA00", presetID: "pla-H2C", material: "PLA", color: colors[physical] + "FF")
        }
        let inventory = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: printer.printerModel, slots: slots)
        let draft = try StudioPrinterSync.automaticDraft(inputs: .init(hardware: hardware, spools: inventory),
            printer: printer, current: ProfileSelection(), colors: ["#111111"], previous: choices,
            choices: choices, untouched: true, origin: nil)
        XCTAssertEqual(draft.selection.filamentMap, [2, 1])
        XCTAssertEqual(draft.selection.filamentVolumeMap, [1, 0])
        XCTAssertEqual(draft.colors, Array(colors.prefix(2)))
        XCTAssertEqual(draft.slots[0]?.physicalExtruderID, 0)
        XCTAssertEqual(draft.slots[1]?.physicalExtruderID, 1)
    }

    func testExpiredPartialAndRetiredSessionReportsCannotReplaceCurrentRows() throws {
        let choices = catalog("P2S")
        var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
        try observe("N7", trays: [0], bits: "1", at: 0, observer: &observer, reducer: &reducer)
        let hardware = try observer.syncInventory(kind: .printer, catalog: choices, now: receipt(0))
        let spools = try observer.syncInventory(kind: .filaments, catalog: choices, now: receipt(0))
        XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: choices, now: receipt(31)))
        try observe("N7", trays: [0], bits: "F", at: 32, observer: &observer, reducer: &reducer)
        XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: choices, now: receipt(32)))
        let other = StudioH2CObservationBinding(deviceKey: binding.deviceKey, transportSessionID: UUID(),
                                                selectionGeneration: 1, connectionGeneration: 2)
        let retired = StudioPrinterSyncInventory(kind: .filaments, binding: other, model: hardware.model, slots: spools.slots)
        XCTAssertThrowsError(try StudioPrinterSync.automaticDraft(inputs: .init(hardware: hardware, spools: retired),
            printer: choices.printers[0], current: ProfileSelection(), colors: ["#111111"], previous: choices,
            choices: choices, untouched: true, origin: nil)) { error in
            guard case StudioPrinterSyncError.changed = error else { return XCTFail("Expected a different printer session, got \(error)") }
        }
    }
}
