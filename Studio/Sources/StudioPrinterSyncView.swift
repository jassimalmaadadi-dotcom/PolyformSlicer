import SwiftUI

struct StudioPrinterSyncSheet: View {
    var openSetup: () -> Void = {}
    @ObservedObject var model: StudioModel
    @ObservedObject var device: StudioDeviceStore
    let kind: StudioPrinterSyncKind
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var baselineRevision: UInt64
    @State private var inventory: StudioPrinterSyncInventory?
    @State private var latestObservation: StudioPrinterSyncObservation?
    @State private var choices = ProfileCatalogState()
    @State private var targetPrinter: StudioPreset?
    @State private var diameter = 0.4
    @State private var selected: [String: String] = [:]
    /// Why an automatic choice isn't the spool's own preset (generic, kept…).
    @State private var notes: [String: String] = [:]
    @State private var selectionInventory: StudioPrinterSyncInventory?
    @State private var choosingSlot: StudioPrinterSyncSlot?
    @State private var loading = false
    @State private var notice: String?
    @State private var isVisible = false
    @State private var applying = false
    @State private var loadID: UUID?
    @State private var pendingRefresh: PendingRefresh?
    #if targetEnvironment(simulator)
    @ObservedObject private var syncFixtureEvidence = StudioDeviceUIFixture.syncEvidence
    #endif
    @State private var latestFullReport: FullReport?
    @State private var reviewedInventoryGeneration: UInt64?
    @State private var refreshFailure: String?

    private struct PendingRefresh {
        let id = UUID()
        let binding: StudioH2CObservationBinding
        let inventoryGeneration: UInt64
        let revision: UInt64
        let deadline: TimeInterval
        var checkingCatalog = false
    }
    private struct FullReport {
        let binding: StudioH2CObservationBinding
        let generation: UInt64
        let observation: StudioDeviceStore.JobObservation
    }

    init(model: StudioModel, device: StudioDeviceStore, kind: StudioPrinterSyncKind, openSetup: @escaping () -> Void = {}) {
        self.model = model; self.device = device; self.kind = kind; self.openSetup = openSetup
        _baselineRevision = State(initialValue: model.profileRevision)
        _diameter = State(initialValue: model.catalog.printers.first { $0.name == model.selection.printer }?.nozzleDiameters.first ?? 0.4)
    }

    private var stale: Bool { model.profileRevision != baselineRevision }
    private var sizes: [Double] {
        guard let inventory else { return [] }
        let supported = StudioPrinterSyncAction.presetSizes(model: inventory.model, catalog: model.catalog)
        return StudioPrinterSyncAction.sizes(inventory).filter { size in supported.contains { abs($0 - size) < 0.0001 } }
    }
    private var proposal: Result<StudioPrinterSyncProposal, Error> {
        Result {
            guard let inventory else { throw StudioPrinterSyncError.incomplete("inventory") }
            guard !model.routingState.globalRequiresRepair else {
                throw StudioPrinterSyncError.incompatible("Review and repair filament grouping in print setup before synchronizing.")
            }
            if kind == .printer {
                guard let targetPrinter else { throw StudioPrinterSyncError.noPrinterPreset }
                return try StudioPrinterSync.hardware(inventory: inventory, printer: targetPrinter, current: model.selection,
                                                       previous: model.catalog, choices: choices)
            }
            return try StudioPrinterSync.filaments(inventory: inventory, selected: selected, current: model.selection, choices: choices,
                currentColors: model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) ?? [])
        }
    }

    var body: some View {
        #if targetEnvironment(simulator)
        let _ = syncFixtureEvidence.revision
        #endif
        NavigationStack {
            List {
                connectionSection
                if loading {
                    ProgressView("Checking compatible presets…").accessibilityIdentifier("sync.loading")
                }
                if device.hasSession, device.observedPrinterSyncInventory?.modelConflict == true, pendingRefresh == nil {
                    Section {
                        Label(StudioPrinterSyncError.conflictingModel.localizedDescription,
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(StudioColor.warning)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("sync.identity.conflict")
                        Button("Refresh printer", action: requestRefresh)
                            .frame(minHeight: StudioSize.minimumTarget)
                            .disabled(model.busy || loading || stale || applying)
                            .accessibilityIdentifier("sync.identity.refresh")
                    }
                } else if let notice {
                    Section {
                        Text(notice).foregroundStyle(StudioColor.textSecondary).accessibilityIdentifier("sync.notice")
                        if !device.hasSession {
                            // Connects in place when a printer is saved; the sheet fills in once it reports.
                            if device.endpoint != nil, device.savedAccessCodeAvailable {
                                Button {
                                    _ = device.reconnectSavedConnection()
                                } label: {
                                    HStack(spacing: 8) {
                                        if device.isBusy { ProgressView().controlSize(.small) }
                                        Text(device.isBusy ? "Connecting…" : "Connect")
                                    }
                                    .frame(minHeight: StudioSize.minimumTarget)
                                }
                                .disabled(device.isBusy)
                                .accessibilityIdentifier("sync.connect")
                            } else {
                                Button("Set up printer") { openSetup(); dismiss() }
                                    .frame(minHeight: StudioSize.minimumTarget)
                            }
                        }
                    }
                }
                if kind == .filaments, let inventory {
                    Section {
                        ForEach(Array(inventory.slots.enumerated()), id: \.element.id) { index, slot in
                            filamentMappingRow(slot, index: index)
                        }
                    } header: {
                        HStack {
                            Text("Reported in AMS").frame(maxWidth: .infinity, alignment: .leading)
                            Text("Project slicing preset").frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } footer: {
                        Text("Tap a row to change its preset.")
                    }
                }
                if inventory != nil, !loading, case .success(let proposed) = proposal {
                    if kind == .printer { hardwareChanges(proposed) }
                    if !proposed.warnings.isEmpty {
                        Section("Review notes") {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(proposed.warnings, id: \.self) {
                                    Text($0).font(.footnote).foregroundStyle(StudioColor.textSecondary)
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(StudioColor.surface)
            .listSectionSpacing(12)
            .font(.subheadline)
            .environment(\.defaultMinListRowHeight, StudioTheme.minimumTarget)
            .navigationTitle(kind == .printer ? "Sync printer information" : "Sync AMS filaments")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) { applyBar }
            .toolbar {
                #if targetEnvironment(simulator)
                if StudioDeviceUIFixture.activeName == "sync-deltas-before-report" {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Release synthetic report") { StudioDeviceUIFixture.releaseDelayedSync() }
                            .disabled(!StudioDeviceUIFixture.canReleaseDelayedSync)
                            .accessibilityIdentifier("sync.fixture.release")
                    }
                }
                #endif
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { closeReview() }.disabled(applying).keyboardShortcut(.cancelAction).accessibilityIdentifier("sync.cancel")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh report", systemImage: "arrow.clockwise", action: requestRefresh)
                        .disabled(model.busy || loading || stale || pendingRefresh != nil)
                        .accessibilityIdentifier("sync.refresh")
                }
            }
            .onAppear { isVisible = true }
            .task { await load() }
            .task(id: pendingRefresh?.id) {
                if let token = pendingRefresh { await watchRefresh(token) }
            }
            .onChange(of: diameter) { _, _ in
                if pendingRefresh == nil { Task { await loadHardwareChoices() } }
            }
            .onChange(of: device.phase) { _, phase in
                if phase != .connected && phase != .stale { latestFullReport = nil }
                if pendingRefresh != nil && phase != .connected && phase != .stale {
                    stopRefresh("The printer connection changed. Refresh the report after reconnecting.")
                }
                if phase == .connected && inventory == nil && pendingRefresh == nil && refreshFailure == nil { Task { await load() } }
            }
            .onChange(of: model.profileRevision) { _, _ in
                if stale { invalidateReview("The project changed. Close and reopen Sync to review its current setup.") }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    latestFullReport = nil
                    invalidateReview("Review paused. Refresh the printer report before applying.")
                }
            }
            .onDisappear {
                isVisible = false; latestFullReport = nil
                invalidateReview("Review closed. Refresh the printer report before applying.")
            }
            .onReceive(device.groupingInventoryChanges) { _ in
                let observation = device.printerSyncObservation()
                if latestObservation != observation { latestObservation = observation }
                if inventory == nil && !loading && pendingRefresh == nil && refreshFailure == nil { Task { await load() } }
            }
            .onReceive(device.jobObservations) { observation in
                rememberFullReport(observation)
            }
            .sheet(item: $choosingSlot) { slot in
                StudioSyncFilamentChooser(slot: slot,
                    filamentNumber: (inventory?.slots.firstIndex { $0.id == slot.id } ?? 0) + 1,
                    presets: choices.filaments.filter(\.compatible), current: selected[slot.id]) { name in
                    guard pendingRefresh == nil, !loading, !applying else { return }
                    selected[slot.id] = name; notes[slot.id] = nil; choosingSlot = nil
                    #if targetEnvironment(simulator)
                    StudioDeviceUIFixture.didChooseSyncPreset(slotID: slot.id)
                    #endif
                }
            }
        }
        // Neutral tint: green is only the Apply capsule (fix 1).
        .tint(StudioColor.textPrimary)
        .presentationDetents([.large])
        .presentationBackground(StudioColor.surface)
        .interactiveDismissDisabled(model.busy || loading || inventory != nil || !selected.isEmpty)
    }

    private var connectionSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "printer").font(.title3).foregroundStyle(StudioColor.textSecondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(device.endpoint?.name.isEmpty == false ? device.endpoint!.name : "Printer")
                        .fontWeight(.semibold)
                    if let inventory { Text(inventory.model).font(.caption).foregroundStyle(StudioColor.textSecondary) }
                }
                Spacer(minLength: 8)
                if inventory != nil, !loading {
                    Label(pendingRefresh != nil ? "Refreshing report" : (refreshFailure == nil && inventoryIssue == nil ? "Report ready" : "Refresh needed"),
                          systemImage: pendingRefresh == nil && refreshFailure == nil && inventoryIssue == nil ? "checkmark.circle" : "arrow.clockwise")
                        .font(.caption).foregroundStyle(pendingRefresh == nil && refreshFailure == nil && inventoryIssue == nil ? StudioColor.success : StudioColor.warning)
                        .accessibilityIdentifier("sync.report-status")
                        .accessibilityValue(StudioDeviceUIFixture.syncRefreshTestEvidence)
                }
            }.frame(minHeight: 44)
            if kind == .printer, inventory != nil {
                // A calm menu row (fix 9) instead of the system menu picker.
                StudioMenuValue("Nozzle size", selection: $diameter,
                                options: sizes.map { (value: $0, label: String(format: "%g mm", $0)) },
                                identifier: "sync.nozzle-size")
                    .disabled(loading || model.busy || pendingRefresh != nil)
            }
        } footer: {
            Text("Changes this project only.")
        }
    }

    private func filamentMappingRow(_ slot: StudioPrinterSyncSlot, index: Int) -> some View {
        let preset = choices.filaments.first { $0.name == selected[slot.id] }
        let previous = model.selection.filaments.indices.contains(index) ? model.selection.filaments[index] : nil
        return Button { choosingSlot = slot } label: {
            HStack(alignment: .center, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    // AMS spools stay round (`SpoolDisc`, 0.5 pt edge).
                    SpoolDisc(colors: [slot.color])
                        .frame(width: StudioSize.swatchMedium, height: StudioSize.swatchMedium)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(slot.label).font(.subheadline.weight(.semibold)).foregroundStyle(StudioColor.textPrimary)
                        let type = StudioPrinterSync.trayType(of: slot, catalog: choices)
                        Text(type.isEmpty ? "Material not reported" : type)
                            .font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                            .accessibilityIdentifier("sync.slot.reported." + slot.id)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "arrow.right").font(.caption).foregroundStyle(StudioColor.textSecondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Filament \(index + 1)").font(.caption).foregroundStyle(StudioColor.textSecondary)
                    Text(preset?.displayName ?? "Choose a compatible preset")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(preset == nil ? StudioColor.warning : StudioColor.textPrimary)
                    if let preset {
                        Text(previous == nil ? "Adds a project filament" : previous == preset.name ? "Keeps preset · uses spool color" : "Replaces \(filamentName(previous!))")
                            .font(.caption).foregroundStyle(StudioColor.textSecondary)
                        if let note = notes[slot.id] {
                            Label(note, systemImage: "info.circle")
                                .font(.caption).foregroundStyle(StudioColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("sync.slot.note." + slot.id)
                        }
                    } else {
                        Label("Selection required", systemImage: "exclamationmark.circle")
                            .font(.caption).foregroundStyle(StudioColor.warning)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
            }.padding(.vertical, 8).frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(loading || model.busy || pendingRefresh != nil)
            .accessibilityIdentifier("sync.slot." + slot.id)
            .accessibilityHint("Choose the slicing preset for project filament \(index + 1). Changes stay in this review until Apply.")
    }

    private func filamentName(_ name: String) -> String {
        choices.filaments.first { $0.name == name }?.displayName ?? model.catalog.filaments.first { $0.name == name }?.displayName ?? name
    }

    @ViewBuilder private func hardwareChanges(_ proposed: StudioPrinterSyncProposal) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(targetPrinter?.displayName ?? proposed.selection.printer).fontWeight(.semibold)
                if proposed.selection.printer != model.selection.printer {
                    Text("Replaces \(model.selection.printer)").font(.caption).foregroundStyle(StudioColor.textSecondary)
                }
            }.padding(.vertical, 4)
            ForEach(Array(proposed.changes.dropFirst(2)), id: \.self) { Text($0) }
            if proposed.selection.process != model.selection.process {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Process: \(proposed.selection.process)")
                    Text("Matched to the selected printer and nozzle size").font(.caption).foregroundStyle(StudioColor.textSecondary)
                }.padding(.vertical, 4)
            }
            if proposed.selection.filaments != model.selection.filaments {
                Text("Compatible filament presets were matched to this printer. Review Filament in Prepare after applying.")
                    .font(.footnote).foregroundStyle(StudioColor.textSecondary)
            }
        } header: {
            Text("Project setup after sync")
        } footer: {
            Text("Counts include healthy reported hotends of the selected size. Project filament numbers and filament grouping are kept.")
        }
    }

    private var applyBar: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Rectangle().fill(StudioColor.divider).frame(height: 0.5)
            HStack(alignment: .center, spacing: StudioSpace.x16) {
                VStack(alignment: .leading, spacing: 4) {
                    if let blocker = applyBlocker {
                        Label(blocker.message, systemImage: loading ? "hourglass" : "exclamationmark.circle")
                            .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(blocker.identifier)
                    } else {
                        Text("Ready to update this project").font(.subheadline.weight(.semibold))
                        Text("Cancel keeps the current setup.").font(.caption).foregroundStyle(StudioColor.textSecondary)
                    }
                    if let error = model.error, !loading {
                        Text(error).font(.caption).foregroundStyle(StudioColor.dangerText).accessibilityIdentifier("sync.apply-error")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button("Apply") {
                    guard canApply, let inventory, case .success(let proposed) = proposal else { return }
                    applying = true
                    let selectedForSync = selected
                    Task {
                        defer { applying = false }
                        if await model.synchronizePrinter(proposed, inventory: inventory, device: device, expectedRevision: baselineRevision,
                            syncedSlotSelections: inventory.kind == .filaments ? selectedForSync : nil) { dismiss() }
                    }
                }.buttonStyle(.studioPrimary).disabled(!canApply).accessibilityIdentifier("sync.apply")
            }.padding(.horizontal, StudioSpace.x20).padding(.bottom, StudioSpace.x16)
        }.background(StudioColor.surface)
    }

    private var applyBlocker: (message: String, identifier: String)? {
        if applying { return ("Applying project changes…", "sync.applying") }
        if device.hasSession, device.observedPrinterSyncInventory?.modelConflict == true, pendingRefresh == nil {
            return ("No changes applied. Verify the printer model first.", "sync.identity.blocked")
        }
        if let refreshFailure { return (refreshFailure, "sync.refresh-failed") }
        if pendingRefresh?.checkingCatalog == false { return ("Waiting for a new printer report…", "sync.refresh-waiting") }
        if loading { return ("Checking compatible presets…", "sync.checking") }
        if stale { return ("The project changed. Close and reopen Sync to review its current setup.", "sync.project-changed") }
        if inventory == nil { return (notice ?? "Waiting for a complete printer report.", "sync.report-needed") }
        if let inventoryIssue { return (inventoryIssue, "sync.inventory-error") }
        if case .failure(let error) = proposal { return (error.localizedDescription, "sync.validation") }
        if kind == .printer, targetPrinter?.nozzleDiameters.allSatisfy({ abs($0 - diameter) < 0.0001 }) != true {
            return ("Choose a matching printer preset for this nozzle size.", "sync.validation")
        }
        return nil
    }

    private var canApply: Bool {
        guard device.observedPrinterSyncInventory?.modelConflict != true,
              !applying, !model.busy, !loading, !stale, pendingRefresh == nil, refreshFailure == nil,
              inventory != nil, case .success = proposal else { return false }
        if kind == .printer, targetPrinter?.nozzleDiameters.allSatisfy({ abs($0 - diameter) < 0.0001 }) != true { return false }
        return inventoryIssue == nil
    }

    private var inventoryIssue: String? {
        _ = latestObservation
        guard let inventory else { return nil }
        do {
            guard try device.printerSyncInventory(kind, catalog: model.catalog) == inventory else { throw StudioPrinterSyncError.changed }
            return nil
        } catch { return error.localizedDescription }
    }

    @MainActor private func closeReview() {
        isVisible = false
        invalidateReview("Review closed. Refresh the printer report before applying.")
        dismiss()
    }
    @MainActor private func invalidateReview(_ explanation: String) {
        loadID = nil; loading = false
        pendingRefresh = nil
        refreshFailure = explanation
    }
    @MainActor private func stopRefresh(_ explanation: String) {
        guard pendingRefresh != nil else { return }
        invalidateReview(explanation)
    }
    @MainActor private func requestRefresh() {
        guard isVisible, scenePhase == .active, !stale, !loading, !model.busy,
              pendingRefresh == nil, !applying else { return }
        guard [.connected, .stale].contains(device.phase),
              let observed = device.printerSyncObservation() else {
            notice = device.hasSession ? device.phase.title : StudioPrinterSyncError.needsConnection.localizedDescription
            refreshFailure = nil
            return
        }
        let binding = observed.binding
        notice = nil; refreshFailure = nil
        var token = PendingRefresh(binding: binding, inventoryGeneration: observed.generation,
            revision: baselineRevision, deadline: ProcessInfo.processInfo.systemUptime + 20)
        if let reviewedInventoryGeneration, inventory?.binding == binding,
           let full = latestFullReport, full.binding == binding,
           full.generation > reviewedInventoryGeneration, let next = currentInventory(matching: full) {
            // The explicit tap reviews a newer complete report already received.
            // It does not need another transport query or renew any receipt.
            token.checkingCatalog = true; pendingRefresh = token
            let refreshID = token.id
            Task { await loadInventory(next, refreshID: refreshID) }
            return
        }
        // Install before the one query; even an immediate synthetic response
        // must be newer than the observation present at this tap.
        pendingRefresh = token
        let refreshID = token.id, expectedToken = token
        device.refreshInventoryForSync { decision in
            Task { @MainActor in
                guard pendingRefresh?.id == refreshID else { return }
                guard refreshContextMatches(expectedToken) else {
                    stopRefresh("The printer or project changed. Refresh the report before applying."); return
                }
                if case .deferred = decision {
                    let age = latestFullReport.flatMap { full in
                        full.binding == binding ? max(0, Int(ProcessInfo.processInfo.systemUptime - full.observation.receipt.receivedUptime)) : nil
                    }
                    let report = age.map { "The last complete report is \($0) seconds old. " } ?? "No complete report age is available. "
                    stopRefresh(report + "A fresh report is scheduled. Refresh again when it arrives.")
                } else if decision == nil {
                    stopRefresh("The printer connection changed. Refresh the report after reconnecting.")
                }
            }
        }
    }
    private func refreshContextMatches(_ token: PendingRefresh) -> Bool {
        isVisible && scenePhase == .active && !stale && model.profileRevision == token.revision
            && [.connected, .stale].contains(device.phase)
            && device.printerSyncObservation()?.binding == token.binding
    }
    @MainActor private func rememberFullReport(_ observation: StudioDeviceStore.JobObservation?) {
        // This publisher follows raw printer inventory consumption. Capture its exact
        // generation now, then validate after receive finishes phase updates.
        guard isVisible, scenePhase == .active, let observation, observation.report.messageKind == .full,
              let observed = device.printerSyncObservation(),
              observation.transportSessionID == observed.binding.transportSessionID,
              observation.printerSerialSHA256 == observed.binding.deviceKey else { return }
        let binding = observed.binding
        let full = FullReport(binding: binding, generation: observed.generation, observation: observation)
        Task { @MainActor in
            guard isVisible, scenePhase == .active,
                  device.printerSyncObservation()?.binding == binding else { return }
            // Observation only: no catalog load, adoption or failure clearing.
            latestFullReport = full
        }
    }
    private func candidate(for token: PendingRefresh) -> StudioPrinterSyncInventory? {
        guard let full = latestFullReport, full.binding == token.binding,
              full.generation > token.inventoryGeneration else { return nil }
        return currentInventory(matching: full)
    }
    private func currentInventory(matching full: FullReport) -> StudioPrinterSyncInventory? {
        guard full.observation.report.messageKind == .full,
              let observed = device.printerSyncObservation(), observed.binding == full.binding,
              observed.generation == full.generation || observed.usesVersionIdentity,
              full.observation.transportSessionID == full.binding.transportSessionID,
              full.observation.printerSerialSHA256 == full.binding.deviceKey else { return nil }
        let receipt = full.observation.receipt
        func matches(_ value: StudioH2CObservationReceipt?) -> Bool {
            value?.receivedAt == receipt.receivedAt && value?.receivedUptime == receipt.receivedUptime
        }
        guard matches(observed.identityReceipt) || observed.usesVersionIdentity,
              (kind == .filaments ? matches(observed.amsReceipt) : matches(observed.nozzleReceipt)) else { return nil }
        // Full-report observation is evidence, not a causally correlated reply
        // or permission. The existing projector owns binding/completeness/age.
        return try? device.printerSyncInventory(kind, catalog: model.catalog)
    }
    @MainActor private func watchRefresh(_ token: PendingRefresh) async {
        while !Task.isCancelled, pendingRefresh?.id == token.id {
            guard refreshContextMatches(token) else {
                stopRefresh("The printer or project changed. Refresh the report before applying."); return
            }
            guard ProcessInfo.processInfo.systemUptime < token.deadline else {
                stopRefresh(pendingRefresh?.checkingCatalog == true
                    ? "Timed out. Refresh to try again; your choices are kept."
                    : refreshTimeoutMessage(token)); return
            }
            if pendingRefresh?.checkingCatalog == false, !loading, !model.busy, let next = candidate(for: token) {
                pendingRefresh?.checkingCatalog = true
                // Keep the deadline watcher alive during a non-cancellable
                // catalog query. Late results are discarded by token/load ID.
                Task { await loadInventory(next, refreshID: token.id) }
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
    }
    private func refreshTimeoutMessage(_ token: PendingRefresh) -> String {
        if let full = latestFullReport, full.binding == token.binding, full.generation > token.inventoryGeneration {
            do { _ = try device.printerSyncInventory(kind, catalog: model.catalog) }
            catch { return error.localizedDescription }
        }
        return "No update from the printer with a complete report. Your choices are kept."
    }
    @MainActor private func load() async {
        guard isVisible, scenePhase == .active, !loading, !model.busy, !stale,
              pendingRefresh == nil, refreshFailure == nil else { return }
        do { await loadInventory(try device.printerSyncInventory(kind, catalog: model.catalog)) }
        catch { notice = error.localizedDescription }
    }
    @MainActor private func loadHardwareChoices() async {
        guard kind == .printer, let inventory, pendingRefresh == nil, refreshFailure == nil,
              !loading, !model.busy, !stale,
              targetPrinter?.nozzleDiameters.allSatisfy({ abs($0 - diameter) < 0.0001 }) != true else { return }
        await loadInventory(inventory)
    }
    @MainActor private func loadInventory(_ next: StudioPrinterSyncInventory, refreshID: UUID? = nil) async {
        guard isVisible, scenePhase == .active, !loading, !model.busy, !stale,
              refreshID == pendingRefresh?.id else { return }
        let operation = UUID(); loadID = operation; loading = true; notice = nil
        let previousInventory = selectionInventory, previousSelections = selected
        defer { if loadID == operation { loading = false; loadID = nil } }
        func stillCurrent() -> Bool {
            guard isVisible, scenePhase == .active, !Task.isCancelled, !stale,
                  loadID == operation, refreshID == pendingRefresh?.id else { return false }
            if let token = pendingRefresh {
                return refreshContextMatches(token) && ProcessInfo.processInfo.systemUptime < token.deadline
            }
            return refreshFailure == nil
        }
        do {
            var nextDiameter = diameter
            var nextTarget: StudioPreset?
            var available: ProfileCatalogState
            if kind == .printer {
                let sizes = StudioPrinterSyncAction.sizes(next)
                let availableSizes = StudioPrinterSyncAction.presetSizes(model: next.model, catalog: model.catalog)
                if !sizes.contains(where: { abs($0 - nextDiameter) < 0.0001 }) ||
                    !availableSizes.contains(where: { abs($0 - nextDiameter) < 0.0001 }) {
                    guard let preferred = StudioPrinterSyncAction.preferredSize(reported: sizes, available: availableSizes,
                        current: model.catalog.printers.first { $0.name == model.selection.printer }) else {
                        throw StudioPrinterSyncError.noPrinterPreset
                    }
                    nextDiameter = preferred
                }
                let target = try StudioPrinterSync.targetPrinter(inventory: next, diameter: nextDiameter, current: model.selection, catalog: model.catalog)
                guard let initial = await model.choices(printer: target.name, process: model.selection.process) else {
                    throw StudioProblem.message(model.error ?? "Compatible presets could not be loaded.")
                }
                guard stillCurrent() else { return }
                available = initial
                let process = StudioProfileChoice.process(for: target.name, current: model.selection.process, previous: model.catalog, choices: available)
                if process != model.selection.process {
                    guard let refreshed = await model.choices(printer: target.name, process: process) else {
                        throw StudioProblem.message(model.error ?? "Compatible presets could not be loaded.")
                    }
                    guard stillCurrent() else { return }
                    available = refreshed
                }
                nextTarget = target
            } else {
                guard let catalog = await model.choices(printer: model.selection.printer, process: model.selection.process) else {
                    throw StudioProblem.message(model.error ?? "Compatible presets could not be loaded.")
                }
                available = catalog
            }
            guard stillCurrent() else { return }
            guard try device.printerSyncInventory(kind, catalog: model.catalog) == next else { throw StudioPrinterSyncError.changed }
            var nextSelected = previousSelections
            var nextNotes: [String: String] = [:]
            if kind == .filaments {
                let retained = StudioPrinterSync.retainedSelections(previous: previousInventory, current: next, selected: previousSelections, catalog: available)
                nextSelected = retained
                for (index, slot) in next.slots.enumerated() {
                    if retained[slot.id] != nil { nextNotes[slot.id] = notes[slot.id]; continue }
                    let current = model.selection.filaments.indices.contains(index) ? model.selection.filaments[index] : nil
                    let matches = StudioPrinterSync.candidates(for: slot, catalog: available)
                    if StudioPrinterSyncObservedInventory.a1FamilyModels.contains(next.model) {
                        if let current, !slot.material.isEmpty,
                           available.filaments.contains(where: { $0.name == current && $0.compatible && $0.matchTrayType == slot.material }) {
                            nextSelected[slot.id] = current
                            nextNotes[slot.id] = "Your compatible project preset is kept."
                        } else {
                            let consistent = matches.filter { slot.material.isEmpty || $0.matchTrayType == slot.material }
                            nextSelected[slot.id] = consistent.count == 1 ? consistent[0].name : nil
                        }
                    } else if matches.count == 1 { nextSelected[slot.id] = matches[0].name }
                    else if let current, matches.contains(where: { $0.name == current }) {
                        nextSelected[slot.id] = current
                    } else if matches.isEmpty,
                              let match = StudioPrinterSync.resolve(slot, catalog: available, current: current, fallback: true) {
                        // Desktop sync_ams_list: Generic <type>, else keep the
                        // project's preset, else the first compatible one; say so.
                        nextSelected[slot.id] = match.preset.name; nextNotes[slot.id] = match.note
                    } else { nextSelected[slot.id] = nil }
                }
            }
            // Commit only after catalog and current-inventory checks. A stayed
            // visible throughout; changed report B cannot inherit A's choice.
            inventory = next; choices = available; targetPrinter = nextTarget
            diameter = nextDiameter; selected = nextSelected; notes = nextNotes; selectionInventory = next
            reviewedInventoryGeneration = device.printerSyncObservation()?.generation
            refreshFailure = nil; pendingRefresh = nil
        } catch {
            guard stillCurrent() else { return }
            if refreshID != nil { stopRefresh(error.localizedDescription) }
            else { refreshFailure = error.localizedDescription; notice = error.localizedDescription }
        }
    }
}

private struct StudioSyncFilamentChooser: View {
    let slot: StudioPrinterSyncSlot
    let filamentNumber: Int
    let presets: [StudioPreset]
    let current: String?
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    private var matches: [StudioPreset] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return presets.filter { query.isEmpty || [$0.name, $0.alias, $0.filamentVendor, $0.filamentType].contains { $0.localizedCaseInsensitiveContains(query) } }
    }
    private var groups: [String] { Array(Set(matches.map { $0.filamentType + " · " + $0.filamentVendor })).sorted() }
    private var reportedSpoolSection: some View {
        Section {
            HStack(spacing: 12) {
                SpoolDisc(colors: [slot.color])
                    .frame(width: StudioSize.swatchMedium, height: StudioSize.swatchMedium)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(slot.label).fontWeight(.semibold)
                    Text("Reported material: \(slot.material.isEmpty ? "Unknown" : slot.material)")
                        .font(.caption).foregroundStyle(StudioColor.textSecondary)
                }
            }.frame(minHeight: 44)
        } footer: {
            Text("Choose the slicing preset for project filament \(filamentNumber). Apply on the sync review saves this change.")
        }
    }
    var body: some View {
        NavigationStack {
            List {
                if !searchFocused { reportedSpoolSection }
                if matches.isEmpty { ContentUnavailableView.search(text: search) }
                ForEach(groups, id: \.self) { group in
                    Section(group) {
                        ForEach(matches.filter { $0.filamentType + " · " + $0.filamentVendor == group }.sorted { $0.name < $1.name }) { preset in
                            Button { select(preset.name) } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(preset.displayName).foregroundStyle(StudioColor.textPrimary)
                                        if preset.name != preset.displayName { Text(preset.name).font(.caption).foregroundStyle(StudioColor.textSecondary) }
                                    }
                                    Spacer()
                                    if current == preset.name { Image(systemName: "checkmark").foregroundStyle(StudioColor.textPrimary) }
                                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityAddTraits(current == preset.name ? .isSelected : [])
                                .accessibilityIdentifier("sync.preset." + preset.name)
                        }
                    }
                }
                if searchFocused { reportedSpoolSection }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(StudioColor.surface)
            .listSectionSpacing(8)
            .font(.subheadline)
            .environment(\.defaultMinListRowHeight, StudioTheme.minimumTarget)
            .scrollDismissesKeyboard(.interactively)
            .searchable(text: $search, prompt: "Search filaments, material or vendor")
            .searchFocused($searchFocused)
            .navigationTitle("Filament \(filamentNumber) preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .topBarTrailing) {
                    if searchFocused {
                        Button { searchFocused = false } label: {
                            Text("Done").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                            .accessibilityLabel("Finish searching")
                            .accessibilityIdentifier("sync.search.done")
                    }
                }
            }
        }
        .tint(StudioColor.textPrimary)
        .presentationBackground(StudioColor.surface)
    }
}
