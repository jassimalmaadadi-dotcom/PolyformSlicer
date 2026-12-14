import SwiftUI

/// One foreground read. Closing the view or changing printers cancels the
/// wait. A deferred read shares the existing window and never starts a timer
/// to publish another query.
struct StudioDirectPrintCheck: Equatable {
    let session: UUID
    let boundary: StudioDeviceStore.TransportReceipt
    let deadline: ContinuousClock.Instant
    var timedOut = false

    @MainActor init?(device: StudioDeviceStore, session: UUID) {
        self.session = session
        boundary = device.printReviewBoundary()
        guard let result = device.requestDirectPrintStatus(.review, session: session) else { return nil }
        switch result {
        case .sent: deadline = .now + .seconds(10)
        case .deferred(_, let delay): deadline = .now + .seconds(delay)
        }
    }

    @MainActor func answered(by device: StudioDeviceStore) -> Bool {
        session == device.directPrintReadSession && device.printFullReceipt?.arrived(after: boundary) == true
    }
}

struct StudioDirectPrintCheckNotice: View {
    let device: StudioDeviceStore
    @Binding var check: StudioDirectPrintCheck?
    let prefix: String
    let retry: () -> Void

    var body: some View {
        if let current = check, current.session == device.directPrintReadSession {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                Label(current.timedOut ? "No fresh printer report arrived. Check the connection and try again." :
                    "Checking the nozzle and filament with the printer…", systemImage: "clock")
                    .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(prefix + ".report-refresh-notice")
                if current.timedOut {
                    Button("Retry", action: retry)
                        .buttonStyle(.studioSecondary)
                        .accessibilityIdentifier(prefix + ".report-refresh-retry")
                }
            }
            .onReceive(device.groupingInventoryChanges) { _ in
                if check == current, current.answered(by: device) { check = nil }
            }
            .task(id: current) {
                guard !current.timedOut, check == current else { return }
                if current.answered(by: device) { check = nil; return }
                do { try await Task.sleep(until: current.deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled, check == current, device.directPrintReadSession == current.session else { return }
                if current.answered(by: device) { check = nil }
                else { check?.timedOut = true }
            }
        }
    }
}

/// One iPad destination for printer selection and connection. It observes the
/// automatic project update, and owns neither its lifetime nor any edits.
struct StudioPrintersDestination: View {
    let model: StudioModel
    let device: StudioDeviceStore
    let controller: StudioControllerStore
    @Environment(\.studioPrinterFleet) private var fleet

    var body: some View {
        if let fleet {
            StudioPrinterMemberView(model: model, fleet: fleet)
        } else {
            StudioPrinterDetails(model: model, device: device, controller: controller)
        }
    }
}

private struct StudioPrinterMemberView: View {
    let model: StudioModel
    @ObservedObject var fleet: StudioPrinterFleet

    var body: some View {
        let member = fleet.pickedMember
        if let controller = fleet.controller(for: member) {
            StudioPrinterDetails(model: model, device: member.store, controller: controller)
                .id(member.id)
        }
    }
}

/// Presentation shared by the project palette and the reported AMS inventory.
enum StudioPrinterSetupPresentation {
    static func color(_ raw: String?) -> (swatch: String?, label: String) {
        // SpoolDisc accepts raw RRGGBBAA. The leading # is display-only.
        let swatch = SlotColor.normalized(raw)
        return (swatch, swatch.map { "#" + String($0.prefix(6)) } ?? "Color not reported")
    }

    /// The origin map is revalidated against the current session, project and
    /// receipt by StudioModel. A partial or shared assignment still needs
    /// separate project and AMS lists. Never match by position or nearest color.
    static func completeOrigins(reported: [StudioPrinterSyncSlot], current: [Int: StudioPrinterSyncSlot],
                                colors: [String], filamentCount: Int) -> [Int: StudioPrinterSyncSlot]? {
        guard filamentCount > 0, reported.count == filamentCount, colors.count == filamentCount,
              current.count == filamentCount, Set(reported.map(\.id)).count == filamentCount,
              Set(current.values.map(\.id)).count == filamentCount else { return nil }
        for index in colors.indices {
            guard let slot = current[index], reported.contains(slot),
                  let rgb = SlotColor.normalized(colors[index]), let actual = SlotColor.normalized(slot.color),
                  rgb.prefix(6) == actual.prefix(6) else { return nil }
        }
        return current
    }

    static func source(_ slot: StudioPrinterSyncSlot, model: String) -> String {
        if ["Bambu Lab A1", "Bambu Lab A1 mini"].contains(model) {
            return "AMS Lite · Slot \(slot.trayID + 1)"
        }
        return slot.label
    }

    static func reportTitle(_ count: Int?) -> String {
        guard let count, count > 0 else { return "Reported by the AMS" }
        return "Reported by the AMS · \(count) loaded " + (count == 1 ? "slot" : "slots")
    }

    static func hotends(_ runs: [[StudioNozzleCount]]) -> (title: String, value: String) {
        let active = runs.map { $0.filter { $0.count > 0 } }
        let flows = Set(active.flatMap { $0.map(\.volumeType) })
        if flows.count == 1, let flow = flows.first {
            let name = StudioNozzleFlow.label(flow)
            let counts = active.map { $0.reduce(0) { $0 + $1.count } }
            if counts == [1] { return ("Nozzle flow", name) }
            if counts.count == 2 {
                return (name + " hotends", "\(counts[0]) left · \(counts[1]) right")
            }
        }
        let sides = active.enumerated().map { side, values in
            let prefix = active.count == 1 ? "" : side == 0 ? "Left " : "Right "
            let configured = values.map { "\($0.count)× " + StudioNozzleFlow.label($0.volumeType) }
            return prefix + (configured.isEmpty ? "None" : configured.joined(separator: ", "))
        }
        return ("Hotends", sides.joined(separator: " · "))
    }
}

private struct StudioPrinterDetails: View {
    @ObservedObject var model: StudioModel
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    @ObservedObject var automatic: StudioAutomaticPrinterSync
    @Environment(\.dismiss) private var dismiss
    @Environment(\.studioPrinterFleet) private var fleet
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showingSetup = false
    @State private var printCheck: StudioDirectPrintCheck?
    @State private var showingChoices = false
    @State private var firstSetup: Bool

    init(model: StudioModel, device: StudioDeviceStore, controller: StudioControllerStore) {
        self.model = model
        self.device = device
        self.controller = controller
        self.automatic = model.printerSync
        _firstSetup = State(initialValue: device.endpoint == nil)
    }

    var body: some View {
        NavigationStack {
            if firstSetup {
                StudioConnectionPage(device: device, controller: controller, hasFirstSetupDismissal: true)
                    .toolbar {
                        if let fleet, !fleet.printers.isEmpty {
                            ToolbarItem(placement: .cancellationAction) { choosePrinterButton }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(device.savedAccessCodeAvailable ? "Done" : "Not now") { dismiss() }
                                .keyboardShortcut(.cancelAction)
                                .accessibilityIdentifier("setup.close")
                        }
                    }
                    .navigationDestination(isPresented: $showingChoices) {
                        if let fleet {
                            List { printerChoices(fleet) }
                                .navigationTitle("Choose printer")
                                .navigationBarTitleDisplayMode(.inline)
                        }
                    }
            } else {
                List {
                    connectionSection
                    #if targetEnvironment(simulator)
                    if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_REPORT_CONTROL"] == "1" {
                        StudioPrinterReportFixture()
                    }
                    #endif
                    projectAndMaterials
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .background(StudioColor.window)
                .listSectionSpacing(StudioSpace.x12)
                .environment(\.defaultMinListRowHeight, StudioSize.minimumTarget)
                .navigationTitle("Printers")
                .navigationBarTitleDisplayMode(.inline)
                .accessibilityIdentifier("printers.list")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("printers.done")
                    }
                }
                .navigationDestination(isPresented: $showingSetup) {
                    StudioConnectionPage(device: device, controller: controller)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showingSetup = false }
                                    .accessibilityIdentifier("connection.page.done")
                            }
                        }
                }
            }
        }
        .tint(StudioColor.textPrimary)
        .presentationBackground(StudioColor.window)
        .onChange(of: device.activitySessionID) { printCheck = nil }
    }

    private var printerState: String {
        if device.phase == .stale { return "Waiting for a current printer report" }
        guard device.statusIsFresh else { return device.phase.title }
        let state = StudioPrinterFleet.status(phase: device.phase, snapshot: device.snapshot)
        let route = device.connectionUsesRemoteAccess ? "Away via Companion" : "Local network"
        let name = device.reportedSetupModel ?? currentReport?.model
        return [name, route, state].compactMap { $0 }.joined(separator: " · ")
    }

    private var connectionSection: some View {
        Section {
            HStack(alignment: .center, spacing: StudioSpace.x12) {
                Image(systemName: "printer").font(.title2).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                    Text(device.endpoint?.displayName ?? "Printer").font(.headline)
                        .foregroundStyle(StudioColor.textPrimary)
                    Text(printerState).font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("printers.connectionStatus")
                }
            }
            .padding(.vertical, StudioSpace.x4)
            if let fleet, fleet.members.count > 1, !fleet.printers.isEmpty {
                choosePrinterButton
                if showingChoices { printerChoices(fleet) }
            }
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
                : AnyLayout(HStackLayout(spacing: StudioSpace.x24))
            layout {
                Button { showingSetup = true } label: {
                    managementLabel("Connection and remote access", symbol: "wifi")
                }
                .accessibilityIdentifier("printers.connection")
                if let fleet, fleet.canAdd, fleet.members.first?.store.endpoint != nil {
                    Button { _ = fleet.add() } label: {
                        managementLabel("Add printer", symbol: "plus")
                    }
                    .accessibilityIdentifier("app.settings.printers.add")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .buttonStyle(.plain)
            .disabled(model.busy)
        } header: {
            Text("Selected printer")
        } footer: {
            if device.connectionUsesRemoteAccess, let guidance = controller.additionalPrinterGuidance {
                Text(guidance)
            }
        }
    }

    /// A stable inline list survives live status changes. No selection occurs
    /// until the owner taps a named printer, including after a reset.
    private var choosePrinterButton: some View {
        Button { showingChoices.toggle() } label: {
            if firstSetup {
                Label("Choose printer", systemImage: "printer")
                    .labelStyle(.iconOnly).fixedSize()
                    .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
            } else {
                managementLabel("Choose printer", symbol: showingChoices ? "chevron.up" : "chevron.down")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .accessibilityLabel("Choose printer")
        .accessibilityValue(showingChoices ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("printers.choose")
    }

    @ViewBuilder private func printerChoices(_ fleet: StudioPrinterFleet) -> some View {
        ForEach(fleet.members.filter { $0.first || $0.store.endpoint != nil }) { member in
            let selected = member.id == fleet.pickedID
            let name = member.store.endpoint?.displayName ?? "Set up first printer"
            let state = member.store.phase == .stale ? "Waiting for a current printer report"
                : StudioPrinterFleet.status(phase: member.store.phase, snapshot: member.store.snapshot)
            Button {
                showingChoices = false
                fleet.pick(member.id)
            } label: {
                HStack(spacing: StudioSpace.x12) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? StudioColor.accentText : StudioColor.textSecondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: StudioSpace.x4) {
                        Text(name).fontWeight(.medium)
                        Text(state).font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.busy)
            .accessibilityLabel(name)
            .accessibilityValue(state)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("printers.select." + member.id.uuidString.lowercased())
        }
    }

    private func managementLabel(_ title: String, symbol: String) -> some View {
        HStack(spacing: StudioSpace.x8) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(StudioColor.accentText)
        .frame(minHeight: StudioSize.minimumTarget)
        .contentShape(Rectangle())
    }

    private var profile: StudioPreset? {
        model.catalog.printers.first { $0.name == model.selection.printer }
    }

    private var currentReport: StudioPrinterSyncInventory? {
        guard device.statusIsFresh, device.observedPrinterSyncInventory?.modelConflict != true else { return nil }
        if let rack = StudioRackPrinter(model: device.reportedSetupModel),
           let report = try? device.rackPrintFeeds(for: rack, includeCompanionReports: true) {
            return .init(kind: .filaments, binding: report.binding, model: rack.model, slots: report.feeds.map(\.spool))
        }
        return try? device.printerSyncInventory(.filaments, catalog: model.catalog)
    }

    private var updateStatus: (text: String, symbol: String, color: Color) {
        if device.observedPrinterSyncInventory?.modelConflict == true {
            return (StudioPrinterSyncError.conflictingModel.localizedDescription, "exclamationmark.triangle", StudioColor.warning)
        }
        guard device.statusIsFresh else {
            return ("Waiting for the printer. The current project settings are kept.", "clock", StudioColor.textSecondary)
        }
        switch automatic.state {
        case .waiting: return ("Waiting for a complete printer report.", "clock", StudioColor.textSecondary)
        case .syncing: return ("Updating the project from the printer…", "arrow.triangle.2.circlepath", StudioColor.textSecondary)
        case .synced(let text):
            guard let report = try? StudioPrinterSyncAction.automaticInventory(model: model, device: device),
                  report.hardware.model == profile?.printerModel else {
                return ("Waiting to verify the printer profile.", "clock", StudioColor.textSecondary)
            }
            if report.spoolIssue != nil {
                return (text, "exclamationmark.triangle", StudioColor.warning)
            }
            if report.spools == nil {
                return (text, "info.circle", StudioColor.textSecondary)
            }
            return (text, "checkmark.circle.fill", StudioColor.success)
        case .blocked(let text): return (text, "exclamationmark.triangle", StudioColor.warning)
        case .paused(let text): return (text, "pause.circle", StudioColor.textSecondary)
        }
    }

    @ViewBuilder private var projectAndMaterials: some View {
        let report = currentReport
        let colors = projectColors
        let origins = report.flatMap { current in
            StudioPrinterSetupPresentation.completeOrigins(reported: current.slots,
                current: model.currentSyncedFilamentSlots(in: current, device: device),
                colors: colors, filamentCount: model.selection.filaments.count)
        }
        projectSection(colors: colors, report: report, origins: origins)
        if origins == nil { reportedMaterials(report) }
    }

    #if targetEnvironment(simulator)
    /// Isolated import regression only. Include eligibility flags, never project
    /// names, connection details or identifiers, in the XCTest accessibility tree.
    private var importDiagnostics: String {
        guard StudioDeviceUIFixture.activeName == "sync-mixed-nozzles",
              ProcessInfo.processInfo.environment["STUDIO_UI_TEST_IMPORT_DIAGNOSTICS"] == "1" else { return "" }
        let flags: [String: Bool] = [
            "initialized": model.initialized, "eligible": model.canAutomaticallySyncPrinter,
            "busy": model.busy, "working": model.working, "staleDocument": model.needsDocumentRefresh,
            "slicing": model.slicing, "preparingPackage": model.preparingPackage,
            "draft": model.settingsDraft?.hasChanges == true,
            "draftBlock": model.settingsDraft?.sliceBlockMessage != nil,
            "objectEdits": !model.ownSettingsEdits.isEmpty, "multipleSizes": model.selection.severalSizes,
            "mixed": !model.mixedFilaments.isEmpty, "manual": !model.selection.filamentMapMode.isAutomatic,
            "fresh": device.statusIsFresh, "undo": model.canUndo
        ]
        return flags.keys.sorted().map { "\($0)=\(flags[$0] == true ? 1 : 0)" }.joined(separator: " ")
    }
    #endif

    private func projectSection(colors: [String], report: StudioPrinterSyncInventory?,
                                origins: [Int: StudioPrinterSyncSlot]?) -> some View {
        let status = updateStatus
        return Section {
            HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x8) {
                Image(systemName: status.symbol).foregroundStyle(status.color).accessibilityHidden(true)
                Text(status.text).font(.subheadline).foregroundStyle(StudioColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("printers.automatic.status")
                    #if targetEnvironment(simulator)
                    .accessibilityValue(importDiagnostics)
                    #endif
            }
            .padding(.vertical, StudioSpace.x4)
            if let session = device.directPrintReadSession,
               report == nil || (try? device.printerSyncInventory(.printer, catalog: model.catalog)) == nil {
                if printCheck?.session == session {
                    StudioDirectPrintCheckNotice(device: device, check: $printCheck, prefix: "printers") {
                        printCheck = StudioDirectPrintCheck(device: device, session: session)
                    }
                } else {
                    Button("Refresh nozzle and AMS") {
                        printCheck = StudioDirectPrintCheck(device: device, session: session)
                    }
                    .accessibilityIdentifier("printers.ams.refresh")
                }
            }
            LabeledContent("Printer profile", value: profile?.printerGroupTitle ?? model.selection.printer)
                .accessibilityIdentifier("printers.project.profile")
            if let profile, !profile.nozzleDiameters.isEmpty {
                let selection = model.selection
                let sizes = selection.severalSizes ? selection.hotendSizes.map { $0 + " mm" }
                    : profile.nozzleDiameters.map { String(format: "%g mm", $0) }
                let title = selection.severalSizes ? "Nozzle sizes" : sizes.count == 1 ? "Nozzle size" : "Nozzles · left / right"
                LabeledContent(title, value: sizes.joined(separator: " / "))
                    .accessibilityIdentifier("printers.project.nozzles")
                if !selection.severalSizes, !selection.nozzleConfiguration.isEmpty {
                    let summary = StudioPrinterSetupPresentation.hotends(selection.nozzleConfiguration)
                    LabeledContent(summary.title, value: summary.value)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(summary.title)
                        .accessibilityValue(summary.value)
                        .accessibilityIdentifier("printers.project.hotends")
                }
            }
            ForEach(Array(model.selection.filaments.enumerated()), id: \.offset) { index, name in
                let color = colors.indices.contains(index) ? colors[index] : nil
                let material = model.catalog.filaments.first { $0.name == name }?.displayName ?? name
                let slot = origins?[index]
                let source = slot.map { StudioPrinterSetupPresentation.source($0, model: report?.model ?? "") }
                materialRow(label: "Filament \(index + 1)", material: material, color: slot?.color ?? color,
                            id: "printers.project.filament.\(index + 1)", source: source)
            }
        } header: {
            Text("Automatic project settings")
        } footer: {
            Text("The project follows the selected printer’s nozzle setup and compatible loaded filaments. You can still edit presets in Prepare.")
        }
    }

    private var projectColors: [String] {
        model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) ?? []
    }

    @ViewBuilder private func reportedMaterials(_ report: StudioPrinterSyncInventory?) -> some View {
        Section {
            if let report {
                if report.slots.isEmpty {
                    Text("No loaded AMS slots reported.").foregroundStyle(StudioColor.textSecondary)
                } else {
                    ForEach(report.slots) { slot in
                        let type = StudioPrinterSync.trayType(of: slot, catalog: model.catalog)
                        let source = StudioPrinterSetupPresentation.source(slot, model: report.model)
                        materialRow(label: source, material: type.isEmpty ? "Unknown material" : type,
                                    color: slot.color, id: "printers.ams." + slot.id)
                    }
                }
            } else {
                Text("No current AMS report. Project colors are shown above.")
                    .foregroundStyle(StudioColor.textSecondary).accessibilityIdentifier("printers.ams.unavailable")
            }
        } header: {
            Text(StudioPrinterSetupPresentation.reportTitle(report?.slots.count))
        }
    }

    private func materialRow(label: String, material: String, color: String?, id: String, source: String? = nil) -> some View {
        let presentation = StudioPrinterSetupPresentation.color(color)
        let spoken = [label, material, presentation.label, source].compactMap { $0 }.joined(separator: ", ")
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x12))
        return layout {
            Text(label).fontWeight(.medium)
            HStack(spacing: StudioSpace.x8) {
                if let swatch = presentation.swatch {
                    SpoolDisc(colors: [swatch]).frame(width: 24, height: 24).accessibilityHidden(true)
                }
                Text(material).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let source {
                Label(source, systemImage: "arrow.right")
                    .font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(presentation.label)
                    .font(.caption.monospaced()).foregroundStyle(StudioColor.textSecondary)
            }
        }
        .padding(.vertical, StudioSpace.x4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spoken)
        .accessibilityIdentifier(id)
    }
}

#if targetEnvironment(simulator)
/// Release a delayed report through the isolated transport only. This cannot
/// request a report from a real printer or invoke the project edit path.
private struct StudioPrinterReportFixture: View {
    @ObservedObject private var evidence = StudioDeviceUIFixture.syncEvidence
    var body: some View {
        let _ = evidence.revision
        let status = StudioDeviceUIFixture.syncRefreshTestEvidence
        if !status.isEmpty {
            Section {
                Text("Isolated report counters")
                    .accessibilityValue(status)
                    .accessibilityIdentifier("sync.report-status")
                if StudioDeviceUIFixture.canReleaseDelayedSync {
                    Button("Release synthetic report") { StudioDeviceUIFixture.releaseDelayedSync() }
                        .accessibilityIdentifier("sync.fixture.release")
                } else {
                    Button("Push synthetic report") { StudioDeviceUIFixture.pushSyncFixtureReport() }
                        .accessibilityIdentifier("sync.fixture.push")
                }
            }
        }
    }
}
#endif
