import Foundation
import XCTest
@testable import Studio

final class StudioSyncedFilamentOriginTests: XCTestCase {
    func testExactSyncMapsRowsToReportedPhysicalSlotsAndRejectsChangedContext() throws {
        let project = UUID(), session = UUID()
        let binding = StudioH2CObservationBinding(deviceKey: String(repeating: "a", count: 64),
            transportSessionID: session, selectionGeneration: 1, connectionGeneration: 1)
        let receipt = StudioH2CObservationReceipt(receivedAt: Date(timeIntervalSince1970: 100), receivedUptime: 100)
        let observation = StudioPrinterSyncObservation(binding: binding, generation: 1,
            identityReceipt: receipt, nozzleReceipt: receipt, amsReceipt: receipt)
        var inventory = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C")
        inventory.slots = [
            .init(amsID: 0, trayID: 0, physicalExtruderID: 1, filamentID: "A", presetID: "", material: "PLA", color: "#FF0000FF"),
            .init(amsID: 1, trayID: 1, physicalExtruderID: 0, filamentID: "B", presetID: "", material: "PLA", color: "#0000FFFF")]
        var selection = ProfileSelection(); selection.filaments = ["red", "blue"]
        let colors = ["#FF0000", "#0000FF"], selected = ["0:0": "red", "1:1": "blue"]
        let origin = try XCTUnwrap(StudioSyncedFilamentOrigin(project: project, revision: 9, selection: selection,
            colors: colors, inventory: inventory, observation: observation, selected: selected))
        let individual = try XCTUnwrap(StudioSyncedFilamentOrigin(project: project, revision: 9, selection: selection,
            colors: colors, inventory: inventory, observation: observation, slotsByIndex: [1: inventory.slots[1]]))
        XCTAssertEqual(individual.slotsByIndex.keys.sorted(), [1])
        XCTAssertEqual(individual.slot(at: 1, project: project, revision: 9, selection: selection, colors: colors,
                                      current: inventory, observation: observation), inventory.slots[1])
        XCTAssertNil(individual.slot(at: 0, project: project, revision: 9, selection: selection, colors: colors,
                                    current: inventory, observation: observation))
        func slot(_ index: Int, project: UUID, revision: UInt64, selection: ProfileSelection,
                  colors: [String], inventory: StudioPrinterSyncInventory, observation: StudioPrinterSyncObservation) -> StudioPrinterSyncSlot? {
            origin.slot(at: index, project: project, revision: revision, selection: selection,
                        colors: colors, current: inventory, observation: observation)
        }
        XCTAssertEqual(slot(0, project: project, revision: 9, selection: selection, colors: colors, inventory: inventory, observation: observation)?.physicalExtruderID, 1)
        XCTAssertEqual(slot(1, project: project, revision: 9, selection: selection, colors: colors, inventory: inventory, observation: observation)?.physicalExtruderID, 0)
        XCTAssertNil(slot(0, project: UUID(), revision: 9, selection: selection, colors: colors, inventory: inventory, observation: observation))
        XCTAssertNotNil(slot(0, project: project, revision: 10, selection: selection, colors: colors, inventory: inventory, observation: observation), "Unrelated geometry revision preserves the reported slot")
        var process = selection; process.process = "Other process"
        XCTAssertNotNil(slot(0, project: project, revision: 10, selection: process, colors: colors, inventory: inventory, observation: observation))
        var grouping = selection; grouping.filamentMap = [2, 1]
        XCTAssertNotNil(slot(0, project: project, revision: 10, selection: grouping, colors: colors, inventory: inventory, observation: observation))
        var printer = selection; printer.printer = "Another printer"
        XCTAssertNil(slot(0, project: project, revision: 9, selection: printer, colors: colors, inventory: inventory, observation: observation))
        var edited = selection; edited.filaments.swapAt(0, 1)
        XCTAssertNil(slot(0, project: project, revision: 9, selection: edited, colors: colors, inventory: inventory, observation: observation))
        XCTAssertNil(slot(0, project: project, revision: 9, selection: selection, colors: colors.reversed().map { $0 }, inventory: inventory, observation: observation))
        var changed = inventory; changed.slots[0].physicalExtruderID = 0
        XCTAssertNil(slot(0, project: project, revision: 9, selection: selection, colors: colors, inventory: changed, observation: observation))
        XCTAssertEqual(slot(1, project: project, revision: 9, selection: selection, colors: colors, inventory: changed, observation: observation),
                       inventory.slots[1], "The unchanged tray still supplies its own project filament")
        var reordered = inventory; reordered.slots.swapAt(0, 1)
        XCTAssertEqual(slot(0, project: project, revision: 9, selection: selection, colors: colors, inventory: reordered, observation: observation),
                       inventory.slots[0], "Report order does not change physical addresses")
        var swapped = inventory
        swapped.slots[0].color = inventory.slots[1].color
        swapped.slots[1].color = inventory.slots[0].color
        XCTAssertNil(slot(0, project: project, revision: 9, selection: selection, colors: colors, inventory: swapped, observation: observation),
                     "Matching another address would lose the user's explicit choice")
        var retiring = origin
        retiring.retireChangedSlots(project: project, selection: selection, colors: colors, current: changed, observation: observation)
        XCTAssertEqual(retiring.slotsByIndex, [1: inventory.slots[1]])
        retiring.retireChangedSlots(project: project, selection: selection, colors: colors, current: inventory, observation: observation)
        XCTAssertEqual(retiring.slotsByIndex, [1: inventory.slots[1]], "Later telemetry cannot recreate a retired choice")
        var otherBinding = binding; otherBinding.deviceKey = String(repeating: "b", count: 64)
        var otherPrinter = StudioPrinterSyncInventory(kind: .filaments, binding: otherBinding, model: inventory.model)
        otherPrinter.slots = inventory.slots
        XCTAssertNil(slot(0, project: project, revision: 9, selection: selection, colors: colors, inventory: otherPrinter, observation: observation))
        var sessionBinding = binding; sessionBinding.transportSessionID = UUID()
        let otherSession = StudioPrinterSyncObservation(binding: sessionBinding, generation: 1,
            identityReceipt: receipt, nozzleReceipt: receipt, amsReceipt: receipt)
        XCTAssertNil(slot(0, project: project, revision: 9, selection: selection, colors: colors, inventory: inventory, observation: otherSession))
        var duplicate = inventory; duplicate.slots[1] = duplicate.slots[0]
        XCTAssertNil(StudioSyncedFilamentOrigin(project: project, revision: 9, selection: selection,
            colors: colors, inventory: duplicate, observation: observation, selected: selected))
        let newObservation = StudioPrinterSyncObservation(binding: binding, generation: 2,
            identityReceipt: receipt, nozzleReceipt: receipt, amsReceipt: receipt)
        XCTAssertNotNil(slot(0, project: project, revision: 9, selection: selection, colors: colors, inventory: inventory, observation: newObservation), "Unrelated observation generation does not retire unchanged slot evidence")
        let later = StudioH2CObservationReceipt(receivedAt: Date(timeIntervalSince1970: 105), receivedUptime: 105)
        let refreshed = StudioPrinterSyncObservation(binding: binding, generation: 4,
            identityReceipt: later, nozzleReceipt: later, amsReceipt: later)
        XCTAssertNotNil(slot(0, project: project, revision: 9, selection: selection, colors: colors, inventory: inventory, observation: refreshed))
        let older = StudioH2CObservationReceipt(receivedAt: Date(timeIntervalSince1970: 99), receivedUptime: 99)
        let staleReceipt = StudioPrinterSyncObservation(binding: binding, generation: 4,
            identityReceipt: older, nozzleReceipt: older, amsReceipt: older)
        XCTAssertNil(slot(0, project: project, revision: 9, selection: selection, colors: colors, inventory: inventory, observation: staleReceipt))
        XCTAssertNil(slot(2, project: project, revision: 9, selection: selection, colors: colors, inventory: inventory, observation: observation))
        XCTAssertNil(StudioSyncedFilamentOrigin(project: project, revision: 9, selection: selection,
            colors: colors, inventory: inventory, observation: observation, selected: ["0:0": "blue", "1:1": "red"]))
    }
}
