import Combine
import Foundation

/// One iPad workspace, one selected store. A status report is an input to the
/// project only. Neither a write to the printer nor a status request is needed.
@MainActor final class StudioAutomaticPrinterSync: ObservableObject {
    enum State: Equatable {
        case waiting, syncing
        case synced(String), paused(String), blocked(String)
    }
    @Published private(set) var state: State = .waiting
    @TaskLocal static var applying = false

    private struct Owner: Equatable {
        let binding: UUID
        let session: UUID
        let project: UUID
        let generation: Int
        let load: UInt64
    }
    private struct Input: Equatable {
        let owner: Owner
        let inventory: StudioPrinterSyncAction.AutomaticInventory
    }
    private struct Restore: Equatable {
        let input: Input
        let gate: UInt64
        let revision: UInt64
    }

    private weak var model: StudioModel?
    private weak var device: StudioDeviceStore?
    private weak var fleet: StudioPrinterFleet?
    private var member: UUID?
    private var binding = UUID()
    private var load: UInt64 = 0
    private var gate: UInt64 = 0
    private var subscriptions = Set<AnyCancellable>()
    private var reviewBlocked = false
    private var deferred = false
    private var requested = false
    private var pendingRestore: Restore?
    // Undo retires live slot evidence. Match the project, report, material
    // identities and routing exactly. The planner checks colors per row,
    // so a new swatch edit cannot discard protection for the whole palette.
    private var restorePalette: (input: Input, selection: ProfileSelection, origin: StudioPrinterSyncAction.AutomaticOrigin)?
    private var worker: Task<Void, Never>?
    private var handled: (input: Input, state: State, blockedRevision: UInt64?)?
    private var conflictMayHaveCleared: Bool {
        guard let previous = handled?.blockedRevision else { return false }
        return previous != model?.profileRevision
    }

    func bind(model: StudioModel, device: StudioDeviceStore, fleet: StudioPrinterFleet?) {
        guard fleet == nil || fleet?.picked === device else { return }
        guard self.model !== model || self.device !== device || self.fleet !== fleet || member != fleet?.pickedID else {
            request()
            return
        }
        subscriptions.removeAll()
        binding = UUID()
        self.model = model
        self.device = device
        self.fleet = fleet
        member = fleet?.pickedID
        handled = nil
        restorePalette = nil
        model.automaticPrinterOrigin = nil
        publish(.waiting)
        let wake: () -> Void = { [weak self] in self?.request() }
        device.groupingInventoryChanges.sink { wake() }.store(in: &subscriptions)
        device.$phase.dropFirst().sink { _ in wake() }.store(in: &subscriptions)
        model.$initialized.dropFirst().sink { _ in wake() }.store(in: &subscriptions)
        model.$historyProjectID.dropFirst().sink { _ in wake() }.store(in: &subscriptions)
        model.$replacingProject.dropFirst().sink { _ in wake() }.store(in: &subscriptions)
        model.workingChanges.sink { [weak self] working in
            if !working { self?.resumeIfDeferred() }
        }.store(in: &subscriptions)
        // Fence a picker bounce even if SwiftUI coalesces A → B → A into
        // a single frame and never calls bind for B.
        fleet?.$pickedID.dropFirst().sink { [weak self] _ in
            self?.gate &+= 1
            wake()
        }.store(in: &subscriptions)
        request()
    }

    func setReviewBlocked(_ blocked: Bool) {
        guard reviewBlocked != blocked else { return }
        reviewBlocked = blocked
        gate &+= 1
        request()
    }

    func projectDidLoad() {
        load &+= 1
        handled = nil
        restorePalette = nil
        request()
    }

    /// An explicit project choice wins over every repeat of the same input,
    /// including the report received while Undo was running.
    func projectChoicesDidChange() {
        guard let model, let device, let owner = owner(model, device) else { return }
        gate &+= 1
        let previous = handled?.input.owner == owner ? handled?.input.inventory : nil
        var inventory = try? StudioPrinterSyncAction.automaticInventory(model: model, device: device)
        if inventory == nil || (inventory?.spools == nil && inventory?.hardware == previous?.hardware) {
            inventory = previous
        }
        if let inventory {
            handled = (Input(owner: owner, inventory: inventory),
                       .paused("Your changes are kept until the printer setup changes."), nil)
        }
        request()
    }

    func resumeIfDeferred() {
        if deferred || conflictMayHaveCleared { request() }
    }

    /// Offer the decision we actually paused, including version-only printers
    /// whose identity is available only through the verified inventory.
    func restoreTarget(for device: StudioDeviceStore) -> String? {
        guard let model, let handled, owner(model, device) == handled.input.owner,
              device.statusIsFresh, state == handled.state || state == .syncing else { return nil }
        switch handled.state {
        case .paused, .blocked: return handled.input.inventory.hardware.model
        default: return nil
        }
    }

    var canSyncNow: Bool {
        // A connected session can outlive the independent nozzle and AMS
        // receipts. Use the same live report check for enablement and a tap.
        guard let model, let device, let handled, pendingRestore == nil, state != .syncing,
              !reviewBlocked, !model.working, model.canAutomaticallySyncPrinter,
              restoreTarget(for: device) != nil else { return false }
        return (try? StudioPrinterSyncAction.automaticInventory(model: model, device: device)) == handled.input.inventory
    }

    /// A tap can reconsider this one report. Never erase the manual choice
    /// to force a retry: a cancelled restore must leave it in force.
    @discardableResult func syncNow(for device: StudioDeviceStore) -> Bool {
        guard self.device === device, let model, let handled, canSyncNow else { return false }
        pendingRestore = Restore(input: handled.input, gate: gate, revision: model.profileRevision)
        publish(.syncing)
        request()
        return true
    }

    // Reuse the existing grouping expiry tick. This does not poll the printer.
    func checkFreshness() {
        if !reviewBlocked, device?.phase == .connected || deferred { request() }
    }

    private func owner(_ model: StudioModel, _ device: StudioDeviceStore) -> Owner? {
        guard self.model === model, self.device === device,
              member == fleet?.pickedID, member == nil || fleet?.picked === device else { return nil }
        return Owner(binding: binding, session: device.activitySessionID, project: model.historyProjectID,
                     generation: model.lane.generation, load: load)
    }

    private func publish(_ value: State) {
        if state != value { state = value }
    }

    private func request() {
        guard model != nil, device != nil else { return }
        requested = true
        guard worker == nil else { return }
        worker = Task { [weak self] in
            // Combine may wake us from inside a project edit. Never inherit
            // its right to run nested work on the native action lane.
            await StudioActionLane.$owner.withValue(nil) {
                await Self.$applying.withValue(false) { await self?.drain() }
            }
        }
    }

    private func drain() async {
        defer { worker = nil }
        while requested && !Task.isCancelled {
            // Coalesce a burst of telemetry without resetting a timer on
            // every packet. A continuously reporting printer still syncs.
            try? await Task.sleep(for: .milliseconds(120))
            requested = false
            await reconcile()
        }
    }

    private func reconcile() async {
        // Consume even when grouping, review or freshness prevents this pass.
        // A later automatic wake must never replay a tap in a new context.
        let restore = pendingRestore
        pendingRestore = nil
        deferred = false
        guard let model, let device, let start = owner(model, device), !Task.isCancelled else { return }
        guard model.initialized, device.statusIsFresh else {
            publish(.waiting)
            return
        }
        guard !reviewBlocked, model.canAutomaticallySyncPrinter else {
            deferred = true
            publish(.paused("Printer settings will sync when the project is ready."))
            return
        }
        let startedAt = gate
        guard await model.waitForPrinterGrouping(device: device),
              owner(model, device) == start, gate == startedAt, !reviewBlocked, model.canAutomaticallySyncPrinter else {
            deferred = true
            return
        }
        let input: Input
        do {
            input = Input(owner: start, inventory: try StudioPrinterSyncAction.automaticInventory(model: model, device: device))
        } catch StudioPrinterSyncError.needsConnection, StudioPrinterSyncError.waitingForStatus, StudioPrinterSyncError.stale {
            publish(.waiting)
            return
        } catch {
            publish(.blocked(error.localizedDescription))
            return
        }
        // Successful decisions and explicit choices ignore project revisions
        // and receipt timestamps. A blocked comparison may become safe if a
        // conflicting custom setting was reset while the report stayed valid.
        let restoring = restore == Restore(input: input, gate: startedAt, revision: model.profileRevision)
        if !restoring, let handled, handled.input.owner == input.owner {
            if handled.input == input && !conflictMayHaveCleared {
                publish(handled.state)
                return
            }
            // Losing only the AMS receipt is not a new printer setup. Keep
            // the last decision (including Undo) through a stale/fresh pair.
            if input.inventory.spools == nil, handled.input.inventory.spools != nil,
               input.inventory.hardware == handled.input.inventory.hardware {
                publish(input.inventory.spoolIssue.map(State.blocked) ?? .waiting)
                return
            }
        }
        let revision = model.profileRevision
        let current = { [weak self, weak model, weak device] in
            guard let self, let model, let device, !Task.isCancelled,
                  self.owner(model, device) == start, self.gate == startedAt, !self.reviewBlocked,
                  device.statusIsFresh, model.profileRevision == revision, model.canAutomaticallySyncPrinter else { return false }
            return (try? StudioPrinterSyncAction.automaticInventory(model: model, device: device)) == input.inventory
        }
        publish(.syncing)
        let selection = model.selection
        let previous = restorePalette.flatMap {
            restoring && $0.input == input && $0.selection == selection ? $0.origin : nil
        }
        let result = await Self.$applying.withValue(true) {
            await StudioPrinterSyncAction.automatic(model: model, device: device, restoring: restoring,
                                                     restoreOrigin: previous, isCurrent: current)
        }
        guard owner(model, device) == start else { request(); return }
        let final: State
        switch result {
        case .synced(let message), .unchanged(let message):
            final = .synced(message)
        case .needsConnection:
            publish(.waiting)
            return
        case .failed(let message):
            guard current() else {
                deferred = true
                request()
                return
            }
            final = .blocked(message)
        case .chooseNozzle:
            final = .blocked("This printer hasn’t reported a compatible nozzle setup.")
        }
        guard gate == startedAt || handled?.input != input else { request(); return }
        if restoring, case .synced = result, let origin = model.automaticPrinterOrigin {
            restorePalette = (input, selection, origin)
        }
        // Only an automatic conflict may retry on revision changes. A
        // rejected tap still owns the manual choice until another tap.
        if case .blocked = final, !restoring { handled = (input, final, revision) }
        else { handled = (input, final, nil) }
        if !reviewBlocked { publish(final) }
    }
}
