import Foundation

/// Transient provenance of a successful explicit AMS Sync. This is never a
/// printer command, physical-load assertion, slicer choice or saved schema.
struct StudioSyncedFilamentOrigin: Equatable {
    private(set) var slotsByIndex: [Int: StudioPrinterSyncSlot]
    let project: UUID
    let revision: UInt64
    let selection: ProfileSelection
    let colors: [String]
    let inventory: StudioPrinterSyncInventory
    let observation: StudioPrinterSyncObservation

    init?(project: UUID, revision: UInt64, selection: ProfileSelection, colors: [String],
          inventory: StudioPrinterSyncInventory, observation: StudioPrinterSyncObservation,
          selected: [String: String]) {
        guard inventory.slots.count <= selection.filaments.count,
              inventory.slots.enumerated().allSatisfy({ selected[$0.element.id] == selection.filaments[$0.offset] })
        else { return nil }
        self.init(project: project, revision: revision, selection: selection, colors: colors,
                  inventory: inventory, observation: observation,
                  slotsByIndex: Dictionary(uniqueKeysWithValues: inventory.slots.enumerated().map { ($0.offset, $0.element) }))
    }

    init?(project: UUID, revision: UInt64, selection: ProfileSelection, colors: [String],
          inventory: StudioPrinterSyncInventory, observation: StudioPrinterSyncObservation,
          slotsByIndex: [Int: StudioPrinterSyncSlot]) {
        guard inventory.kind == .filaments, !slotsByIndex.isEmpty,
              colors.count == selection.filaments.count,
              inventory.binding == observation.binding,
              Set(inventory.slots.map(\.id)).count == inventory.slots.count else { return nil }
        for (index, slot) in slotsByIndex {
            guard colors.indices.contains(index), inventory.slots.contains(slot),
                  let rowColor = StudioPrinterSync.normalizedColor(colors[index]),
                  let slotColor = StudioPrinterSync.normalizedColor(slot.color),
                  rowColor.prefix(7) == slotColor.prefix(7) else { return nil }
        }
        self.slotsByIndex = slotsByIndex
        self.project = project; self.revision = revision; self.selection = selection
        self.colors = colors; self.inventory = inventory; self.observation = observation
    }
    func slot(at index: Int, project: UUID, revision: UInt64, selection: ProfileSelection,
              colors: [String], current: StudioPrinterSyncInventory,
              observation: StudioPrinterSyncObservation) -> StudioPrinterSyncSlot? {
        liveSlots(project: project, selection: selection, colors: colors, current: current, observation: observation)[index]
    }

    mutating func retireChangedSlots(project: UUID, selection: ProfileSelection, colors: [String],
                                      current: StudioPrinterSyncInventory, observation: StudioPrinterSyncObservation) {
        slotsByIndex = liveSlots(project: project, selection: selection, colors: colors, current: current, observation: observation)
    }

    private func liveSlots(project: UUID, selection: ProfileSelection, colors: [String],
                           current: StudioPrinterSyncInventory, observation: StudioPrinterSyncObservation) -> [Int: StudioPrinterSyncSlot] {
        guard self.project == project, self.selection.printer == selection.printer,
              self.selection.filaments == selection.filaments,
              self.colors == colors, inventory.kind == current.kind, inventory.model == current.model,
              inventory.binding == current.binding, self.observation.binding == observation.binding,
              let original = self.observation.amsReceipt, let latest = observation.amsReceipt,
              original.receivedUptime.isFinite, latest.receivedUptime.isFinite,
              original.receivedAt.timeIntervalSince1970.isFinite, latest.receivedAt.timeIntervalSince1970.isFinite,
              latest.receivedUptime >= original.receivedUptime, latest.receivedAt >= original.receivedAt else { return [:] }
        let currentByID = Dictionary(grouping: current.slots, by: \.id)
        return slotsByIndex.filter { currentByID[$0.value.id] == [$0.value] }
    }
}
