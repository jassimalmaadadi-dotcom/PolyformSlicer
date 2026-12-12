import SwiftUI
import UIKit

/// Time and flush for the grouping the editor opened with ("before") and the
/// current one, from the core's private estimate slice. Quiet and off the
/// main thread; any edit cancels a running estimate first.
@MainActor final class StudioNozzleGroupingEstimator: ObservableObject {
    @Published private(set) var before: StudioNozzleGrouping.EstimateState = .idle
    @Published private(set) var now: StudioNozzleGrouping.EstimateState = .idle
    private(set) var baseline: ProfileSelection?
    private var task: Task<Void, Never>?
    private var finishedKey: String?
    private struct Context: Equatable {
        let project: UUID
        let plate: Int
        let revision: UInt64
    }
    private var estimateContext: Context?

    func begin(with selection: ProfileSelection) {
        guard baseline == nil else { return }
        baseline = selection
    }

    /// Estimates whatever isn't known yet for the model's current grouping.
    func refresh(_ model: StudioModel) {
        guard var baseline else { return }
        let target = model.selection
        let context = Context(project: model.historyProjectID, plate: model.plateLayout.active, revision: model.profileRevision)
        // A comparison belongs to one project's plate and profile inputs.
        // Geometry, settings and live filament changes also affect both estimates.
        if estimateContext?.project != context.project || estimateContext?.plate != context.plate
            || !target.hasSameProfileInputs(as: baseline) {
            baseline = target; self.baseline = target
        }
        if estimateContext != context {
            task?.cancel(); finishedKey = nil
            before = .idle; now = .idle; estimateContext = context
        }
        guard model.hasObjects else {
            task?.cancel(); finishedKey = nil
            before = .unavailable("Add a model to this plate to see time and flush."); now = before
            return
        }
        let key = "\(context.project)|\(context.plate)|\(context.revision)|\(StudioNozzleGroupingEstimator.routingKey(target))"
        if key == finishedKey, isSettled(before), isSettled(now) { return }
        task?.cancel()
        if !isSettled(before) { before = .estimating }
        now = target.hasSameRouting(as: baseline) ? before : .estimating
        task = Task { [weak self, weak model] in
            // Quick successive moves share one estimate.
            try? await Task.sleep(for: .milliseconds(350))
            while model?.busy == true, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
            guard let self, let model, !Task.isCancelled else { return }
            if !self.isSettled(self.before) {
                guard let state = await Self.estimate(model, baseline), !Task.isCancelled else { return }
                self.before = state
            }
            if target.hasSameRouting(as: baseline) {
                self.now = self.before
            } else {
                self.now = .estimating
                guard let state = await Self.estimate(model, target), !Task.isCancelled else { return }
                self.now = state
            }
            self.finishedKey = key
        }
    }

    func stop(_ model: StudioModel) {
        task?.cancel(); task = nil
        Task { await model.stopQuietWork() }
    }

    private func isSettled(_ state: StudioNozzleGrouping.EstimateState) -> Bool {
        switch state {
        case .ready, .unavailable: return true
        case .idle, .estimating: return false
        }
    }

    /// nil when a user action took the core (try again later).
    private static func estimate(_ model: StudioModel, _ selection: ProfileSelection) async -> StudioNozzleGrouping.EstimateState? {
        do { return StudioNozzleGrouping.estimateState(try await model.routingEstimate(for: selection)) }
        catch is CancellationError { return nil }
        catch { return .unavailable(StudioNozzleGrouping.plainReason(error.localizedDescription)) }
    }

    static func routingKey(_ selection: ProfileSelection) -> String {
        "\(selection.filamentMapMode.rawValue)|\(selection.filamentMap)|\(selection.filamentVolumeMap)|\(selection.filamentNozzleMap)"
    }
}

/// The full H2C grouping editor (desktop FilamentMapDialog), as a sheet:
/// mode, Left and Right columns of filament chips (drag, or "Move to …"),
/// the right nozzle's hotend type per filament, and time and flush against
/// the grouping it opened with. Every change is one undo step.
struct StudioNozzleGroupingEditor: View {
    @ObservedObject var model: StudioModel
    @ObservedObject var device: StudioDeviceStore
    var showUSBFirst = false
    @State private var reviewedCustom: ProfileSelection?
    @StateObject private var estimator = StudioNozzleGroupingEstimator()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var message: (text: String, failure: Bool)?
    @State private var targetedSide: Int?

    private var context: StudioNozzleGrouping.Context { Self.context(model: model, device: device) }

    static func context(model: StudioModel, device: StudioDeviceStore) -> StudioNozzleGrouping.Context {
        context(model: model, hotends: reportedHotends(device: device))
    }

    /// The hotends a fresh H2C report names; empty without one.
    struct ReportedHotends: Equatable {
        var printerModel: String?
        var left: StudioNozzleGrouping.Hotend?
        var right: [StudioNozzleGrouping.Hotend]?
    }

    static func reportedHotends(device: StudioDeviceStore) -> ReportedHotends {
        guard let snapshot = device.snapshot, let inventory = try? device.printerSyncInventory(.printer) else { return .init() }
        let hotends = StudioNozzleGrouping.hotends(from: StudioHotendReport(snapshot))
        return .init(printerModel: inventory.model, left: hotends.left, right: hotends.right.isEmpty ? nil : hotends.right)
    }

    static func context(model: StudioModel, hotends: ReportedHotends) -> StudioNozzleGrouping.Context {
        let settings = model.routingState.effective.isEmpty ? model.effectiveSettings : model.routingState.effective
        var context = StudioNozzleGrouping.Context(selection: model.selection, settings: settings, catalog: model.catalog)
        guard let reportedModel = hotends.printerModel, !reportedModel.isEmpty,
              reportedModel == context.printer?.printerModel else { return context }
        context.rightHotends = hotends.right
        context.leftHotend = hotends.left
        return context
    }

    private var actualSides: [Int]? {
        if case .ready(let estimate) = estimator.now, model.selection.filamentMapMode.isAutomatic { return estimate.sides }
        return nil
    }

    private var filaments: [StudioNozzleGrouping.Filament] { StudioNozzleGrouping.filaments(context, actualSides: actualSides) }
    private var printerModel: String? { context.printer?.printerModel }
    private func sideName(_ side: Int) -> String { StudioNozzleGrouping.sideTitle(side, printerModel: printerModel) }
    /// Only while a project opens (`model.busy`); other work never disables.
    private var busyReason: String? { model.busy ? "Wait for the project to finish opening" : nil }
    private var inventory: Result<StudioPrinterSyncInventory, Error> { Result { try model.groupingInventory(device) } }
    private var convenienceReason: String? {
        StudioNozzleGrouping.convenienceReason(inventory: inventory, projectPrinterModel: printerModel)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: StudioSpace.x16) {
                    if !showUSBFirst { modeSection }
                    let offlineContext = Self.context(model: model, hotends: .init())
                    if StudioNozzleGrouping.supportsX2DUSBAMS(offlineContext) {
                        StudioX2DUSBAMSPanel(model: model, context: offlineContext, openInitially: showUSBFirst)
                    }
                    if showUSBFirst { modeSection }
                    if let message {
                        StudioInlineStatus(message.text, tone: message.failure ? .failure : .info, identifier: "grouping.message") {
                            self.message = nil
                        }
                    }
                    columns
                    estimateSection
                }
                .padding(StudioSpace.x20)
            }
            .background(StudioColor.surface)
            .navigationTitle("Filament grouping")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button { Task { await model.undo() } } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                        .disabled(!model.canUndo || model.busy)
                        .accessibilityIdentifier("grouping.undo")
                    Button { Task { await model.redo() } } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                        .disabled(!model.canRedo || model.busy)
                        .accessibilityIdentifier("grouping.redo")
                }
                // Changes already apply as you go: Done is a neutral capsule (calm sheets).
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .buttonStyle(.studioSecondary)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("grouping.done")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .presentationSizing(.page)
        .presentationBackground(StudioColor.surface)
        .alert("Review X2D hotends", isPresented: Binding(
            get: { reviewedCustom != nil }, set: { if !$0 { reviewedCustom = nil } }
        ), presenting: reviewedCustom) { proposed in
            Button("Apply Custom") {
                apply(done: "Custom grouping applied. Slice again to check the selected hotends.") {
                    guard model.selection.filamentMapMode.isAutomatic,
                          StudioNozzleGrouping.switching(to: .custom, context: context) == proposed else { return nil }
                    return proposed
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { proposed in
            Text(x2dReview(proposed))
        }
        .tint(StudioColor.textPrimary)
        .onAppear { estimator.begin(with: model.selection); estimator.refresh(model) }
        .onDisappear { estimator.stop(model) }
        .onChange(of: model.profileRevision) { _, _ in estimator.refresh(model) }
        .onChange(of: model.historyProjectID) { _, _ in estimator.refresh(model) }
        .onChange(of: model.plateLayout.active) { _, _ in estimator.refresh(model) }
        // Estimates pause while project work runs; finish them afterwards.
        .onReceive(model.workingChanges) { working in if !working { estimator.refresh(model) } }
    }

    // MARK: - Mode

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            Text("Grouping mode").studioFont(.sectionHeader).foregroundStyle(StudioColor.textSecondary)
                .accessibilityAddTraits(.isHeader)
            let options = StudioNozzleGrouping.modes(context, convenienceReason: convenienceReason)
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
                : AnyLayout(HStackLayout(alignment: .top, spacing: StudioSpace.x8))
            layout {
                ForEach(options.filter { $0.mode != .customNozzles }) { option in modeButton(option) }
            }
            if let manual = options.first(where: { $0.mode == .customNozzles }) { modeButton(manual) }
            if model.selection.filamentMapMode == .customNozzles {
                Text("Filaments in one group share a hotend. Other plates keep their existing groups.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
            } else if model.selection.filamentMapMode.isAutomatic {
                Text("Moving a filament switches to Custom.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
            }
        }
    }

    private func modeButton(_ option: StudioNozzleGrouping.ModeOption) -> some View {
        let selected = model.selection.filamentMapMode == option.mode
        let reason = option.reason ?? busyReason
        return Button { choose(option.mode) } label: {
            HStack(alignment: .top, spacing: StudioSpace.x8) {
                StudioSymbol(selected ? "largecircle.fill.circle" : "circle", size: 18, relativeTo: .body,
                             color: option.reason != nil ? StudioColor.textDisabled : (selected ? StudioColor.textPrimary : StudioColor.textTertiary))
                VStack(alignment: .leading, spacing: StudioSpace.x2) {
                    Text(option.title).studioFont(.bodyStrong)
                        .foregroundStyle(option.reason != nil ? StudioColor.textDisabled : StudioColor.textPrimary)
                    Text(option.reason ?? option.detail).studioFont(.footnote)
                        .foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(StudioSpace.x12)
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        // The chosen mode is a neutral selection (fix 1): a light edge, no green.
        .buttonStyle(StudioPressStyle(fill: .raised, radius: StudioRadius.tile,
                                      border: selected ? StudioColor.textPrimary : nil, borderWidth: 1.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(option.title + " mode")
        .accessibilityValue(option.reason ?? option.detail)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("grouping.mode." + String(describing: option.mode))
        .studioDisabledReason(reason)
    }

    private func x2dReview(_ proposed: ProfileSelection) -> String {
        var review = context
        review.selection = proposed
        return StudioNozzleGrouping.filaments(review).map { row in
            let side = row.side == 1 ? "Left (main)" : "Right (auxiliary)"
            return "\(row.number) · \(row.name) → \(side)"
        }.joined(separator: "\n") + "\n\nCheck that the filament source feeds each selected hotend."
    }

    private func choose(_ mode: StudioFilamentMappingMode) {
        guard mode != model.selection.filamentMapMode else { return }
        if mode == .custom, model.selection.filamentMapMode.isAutomatic,
           StudioNozzleGrouping.supportsX2DUSBAMS(context) {
            // Auto can estimate a hotend for which a material variant wasn't
            // saved. Review the authored map, not an unverified estimate.
            let proposed = StudioNozzleGrouping.switching(to: .custom, context: context)
            for index in proposed.filaments.indices {
                guard proposed.filamentMap.indices.contains(index), proposed.filamentVolumeMap.indices.contains(index),
                      (1...2).contains(proposed.filamentMap[index]) else {
                    message = ("Choose a hotend for filament \(index + 1).", true)
                    return
                }
                if let issue = StudioNozzleGrouping.moveIssue(index, to: proposed.filamentMap[index],
                        flow: proposed.filamentVolumeMap[index], context: context) {
                    message = (issue, true)
                    return
                }
            }
            reviewedCustom = proposed
            return
        }
        if mode == .convenience {
            guard case .success(let value) = inventory else { return }
            let payload = StudioNozzleGrouping.machineFilaments(value.slots, catalog: model.catalog)
            Task {
                let sent = await model.setMachineFilaments(payload, validate: {
                    (try? model.groupingInventory(device)) == value
                })
                guard sent != nil, (try? model.groupingInventory(device)) == value else {
                    message = ("The printer's loaded filaments changed. Refresh and try again.", true); return
                }
                apply(done: "Grouping: Convenience.") {
                    StudioNozzleGrouping.switching(to: mode, context: context, actualSides: actualSides)
                }
            }
            return
        }
        apply(done: "Grouping: " + StudioNozzleGrouping.modeTitle(mode) + ".") {
            StudioNozzleGrouping.switching(to: mode, context: context, actualSides: actualSides)
        }
    }

    // MARK: - Columns

    private var columns: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: StudioSpace.x12))
        return layout {
            column(StudioNozzleGrouping.left)
            column(StudioNozzleGrouping.right)
        }
    }

    private func column(_ side: Int) -> some View {
        let members = filaments.filter { $0.side == side }
        let targeted = targetedSide == side
        return StudioCard(padding: StudioSpace.cardPaddingSidebar, radius: StudioRadius.tile, fill: StudioColor.surfaceHeader, bordered: false) {
            VStack(alignment: .leading, spacing: StudioSpace.x2) {
                Text(sideName(side) + " nozzle").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                Text(nozzleLine(side)).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        } content: {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                if members.isEmpty {
                    Text("No filaments. Drag one here or use Move.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                }
                ForEach(members) { filament in row(filament) }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous)
                .strokeBorder(targeted ? StudioColor.textPrimary : .clear, lineWidth: 2)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .dropDestination(for: String.self) { items, _ in
            guard let text = items.first, let index = Int(text) else { return false }
            return move(index, to: side)
        } isTargeted: { targetedSide = $0 ? side : (targetedSide == side ? nil : targetedSide) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(sideName(side) + " nozzle, \(members.count) filament\(members.count == 1 ? "" : "s")")
        .accessibilityIdentifier("grouping.column.\(side)")
    }

    /// "0.4 mm · Hardened steel · Standard" (printer hotend when reported).
    private func nozzleLine(_ side: Int) -> String {
        var parts = [StudioNozzleGrouping.diameterText(StudioNozzleGrouping.diameter(context, side: side))]
        if side == StudioNozzleGrouping.left, let hotend = context.leftHotend, let material = hotend.material {
            parts.append(material)
        } else if let type = StudioNozzleGrouping.nozzleType(context, side: side) {
            parts.append(StudioNozzleGrouping.nozzleTypeName(type).capitalized)
        }
        let flows = StudioNozzleGrouping.configuredFlows(context, side: side)
        if !flows.isEmpty { parts.append(flows.map { StudioNozzleFlow.label($0.volumeType) + ($0.count > 1 ? " ×\($0.count)" : "") }.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    private func row(_ filament: StudioNozzleGrouping.Filament) -> some View {
        let other = StudioNozzleGrouping.otherSide(filament.side)
        let blocked = StudioNozzleGrouping.blockedMove(filament.index, to: other, context: context)
        let moveTitle = "Move to " + sideName(other)
        let spokenSide = sideName(filament.side).lowercased()
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x8))
        return VStack(alignment: .leading, spacing: StudioSpace.x4) {
            layout {
                HStack(spacing: StudioSpace.x8) {
                    StudioFilamentChip(number: filament.number,
                                       color: StudioMaterialColors.Value(hex: filament.color) ?? StudioMaterialColors.unavailable,
                                       size: StudioSize.swatchLarge, materialName: filament.type)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(filament.name).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(StudioNozzleFlow.label(filament.flow) + " hotend").studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Filament \(filament.number), \(filament.type.isEmpty ? filament.name : filament.type)")
                .accessibilityValue("On the \(spokenSide) nozzle, \(StudioNozzleFlow.label(filament.flow)) hotend")
                .accessibilityIdentifier("grouping.chip.\(filament.number)")
                .draggable(String(filament.index)) {
                    StudioFilamentChip(number: filament.number,
                                       color: StudioMaterialColors.Value(hex: filament.color) ?? StudioMaterialColors.unavailable,
                                       size: 40, materialName: filament.type)
                }
                Spacer(minLength: 0)
                if filament.side == StudioNozzleGrouping.right { hotendMenu(filament) }
                Button { _ = move(filament.index, to: other) } label: {
                    Label(moveTitle, systemImage: other == StudioNozzleGrouping.right ? "arrow.right" : "arrow.left")
                        .labelStyle(.titleAndIcon)
                        .studioFont(.rowLabel)
                        .foregroundStyle(blocked == nil && busyReason == nil ? StudioColor.textPrimary : StudioColor.textDisabled)
                        .padding(.horizontal, StudioSpace.x16)
                        .frame(minHeight: StudioSize.minimumTarget)
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(StudioPressStyle(fill: .control, capsule: true))
                .accessibilityLabel("Move filament \(filament.number) to the \(sideName(other).lowercased()) nozzle")
                .accessibilityIdentifier("grouping.move.\(filament.number)")
                .studioDisabledReason(blocked ?? busyReason)
            }
            if model.selection.filamentMapMode == .customNozzles { nozzleGroupMenu(filament) }
            if let blocked {
                Text(blocked).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("grouping.blocked.\(filament.number)")
            }
        }
        .padding(StudioSpace.x8)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.control, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private func nozzleGroupMenu(_ filament: StudioNozzleGrouping.Filament) -> some View {
        let groups = StudioNozzleGrouping.logicalGroups(context)
        let current = model.selection.filamentNozzleMap.indices.contains(filament.index)
            ? model.selection.filamentNozzleMap[filament.index] : nil
        return StudioMenuField(title: "Filament \(filament.number) nozzle group", value: current.map { "Group \($0)" } ?? "Choose group",
                               identifier: "grouping.group.\(filament.number)", reason: busyReason) {
            Section("Share a nozzle group") {
                ForEach(groups) { group in
                    let issue = StudioNozzleGrouping.groupAssignmentIssue(filament.index, to: group.id, context: context)
                    Button {
                        assignGroup(filament.index, to: group.id)
                    } label: {
                        let title = "Group \(group.id) · " + sideName(group.side) + " · " + StudioNozzleFlow.label(group.flow)
                        if group.id == current { Label(title, systemImage: "checkmark") }
                        else { Text(title) }
                        Text(issue ?? "Filaments " + group.filaments.map { String($0 + 1) }.joined(separator: ", "))
                    }
                    .disabled(issue != nil || group.id == current)
                }
            }
            Section {
                let issue = StudioNozzleGrouping.groupAssignmentIssue(filament.index, to: nil, context: context)
                Button {
                    assignGroup(filament.index, to: nil)
                } label: {
                    Text("Use a separate group")
                    Text(issue ?? "Give this side and hotend type a group of its own.")
                }
                .disabled(issue != nil)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func assignGroup(_ index: Int, to group: Int?) {
        apply(done: group.map { "Filament \(index + 1) now uses group \($0)." } ?? "Filament \(index + 1) now has a separate nozzle group.") {
            StudioNozzleGrouping.assigningGroup(index, to: group, context: context)
        }
    }

    /// Which Vortek hotend type the filament uses on the right nozzle.
    @ViewBuilder private func hotendMenu(_ filament: StudioNozzleGrouping.Filament) -> some View {
        let options = StudioNozzleGrouping.hotendOptions(context)
        if options.count > 1 || context.rightHotends != nil {
            let presentation = StudioNozzleGrouping.hotendMenuPresentation(filament, options: options, context: context)
            StudioMenuField(title: "Filament \(filament.number) hotend", value: presentation.value,
                            identifier: "grouping.hotend.\(filament.number)", reason: busyReason) {
                Section(context.rightHotends != nil ? "Hotends on the printer" : "Hotends in Print setup") {
                    ForEach(options) { option in
                        let issue = StudioNozzleGrouping.hotendIssue(option, filament: filament.index, context: context)
                        Button {
                            apply(done: "Filament \(filament.number) uses a \(StudioNozzleFlow.label(option.flow)) hotend.") {
                                StudioNozzleGrouping.choosingHotend(filament.index, flow: option.flow, context: context, actualSides: actualSides)
                            }
                        } label: {
                            if presentation.isCurrent(option) {
                                Label(option.title, systemImage: "checkmark")
                                Text(issue ?? "Current flow · " + option.detail)
                            } else {
                                Text(option.title)
                                Text(issue ?? option.detail)
                            }
                        }
                        .disabled(issue != nil || option.flow == filament.flow)
                    }
                }
            }
            .frame(maxWidth: 240)
        }
    }

    @discardableResult
    private func move(_ index: Int, to side: Int) -> Bool {
        guard filaments.indices.contains(index), filaments[index].side != side else { return false }
        if let reason = busyReason { message = (reason, false); return false }
        guard let flow = StudioNozzleGrouping.flow(for: index, on: side, context: context) else {
            message = (StudioNozzleGrouping.blockedMove(index, to: side, context: context) ?? "This filament can't move there.", true)
            UIAccessibility.post(notification: .announcement, argument: message?.text)
            return false
        }
        _ = flow
        apply(done: "Filament \(index + 1) now prints on the \(sideName(side).lowercased()) nozzle.") {
            // Worked out again when its turn comes: an earlier move may have
            // changed the grouping since this tap.
            guard let flow = StudioNozzleGrouping.flow(for: index, on: side, context: context) else { return nil }
            return StudioNozzleGrouping.moving(index, to: side, flow: flow, context: context, actualSides: actualSides)
        }
        return true
    }

    /// Quick successive changes apply one after another, each worked out
    /// from the grouping the previous one left (never dropped, never undone
    /// by a stale proposal).
    private func apply(done: String, _ make: @escaping @MainActor () -> ProfileSelection?) {
        guard !model.busy else { return }
        let previous = StudioNozzleGroupingEditor.changes
        let change = Task { @MainActor in
            await previous?.value
            guard let proposed = make() else {
                message = ("That change no longer applies to the current grouping.", true)
                UIAccessibility.post(notification: .announcement, argument: message?.text)
                return
            }
            if let issue = StudioNozzleGrouping.nozzleGroupIssue(proposed, context: context) {
                message = (issue, true)
                UIAccessibility.post(notification: .announcement, argument: issue)
                return
            }
            let applied = await model.selectProfiles(proposed, expectedRevision: model.profileRevision)
            if applied {
                message = (done, false)
            } else {
                message = (model.error ?? "The grouping couldn't change.", true)
            }
            UIAccessibility.post(notification: .announcement, argument: message?.text)
        }
        StudioNozzleGroupingEditor.changes = change
    }
    /// The last queued grouping change (one editor is open at a time).
    @MainActor private static var changes: Task<Void, Never>?

    // MARK: - Estimate

    private var estimateSection: some View {
        StudioCard(padding: StudioSpace.cardPaddingSidebar, radius: StudioRadius.tile, fill: StudioColor.raised, bordered: false) {
            Text("Time and flush").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
        } content: {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                if model.hasObjects {
                    estimateRow("When opened", estimator.before, identifier: "grouping.estimate.before")
                    estimateRow("Now", estimator.now, identifier: "grouping.estimate.now")
                    if case .ready(let now) = estimator.now, case .ready(let before) = estimator.before {
                        Text(StudioNozzleGrouping.difference(now, from: before))
                            .studioFont(.value, weight: .semibold)
                            .foregroundStyle(now.seconds <= before.seconds && now.flushGrams <= before.flushGrams ? StudioColor.successText : StudioColor.textPrimary)
                            .accessibilityLabel(StudioNozzleGrouping.spokenDifference(now, from: before))
                            .accessibilityIdentifier("grouping.estimate.difference")
                    }
                    Text("Estimate from a test slice.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Add a model to estimate print time and flushed filament.")
                        .studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("grouping.estimate.empty")
                }
            }
        }
    }

    private func estimateRow(_ title: String, _ state: StudioNozzleGrouping.EstimateState, identifier: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x8) {
            Text(title).studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
                .frame(minWidth: 110, alignment: .leading)
            switch state {
            case .idle, .estimating:
                ProgressView().tint(StudioColor.textSecondary).accessibilityHidden(true)
                Text("Estimating…").studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
            case .ready(let estimate):
                Text(StudioNozzleGrouping.duration(estimate.seconds) + " · \(Int(estimate.flushGrams.rounded())) g flush · \(estimate.flushChanges) changes")
                    .studioFont(.value).foregroundStyle(StudioColor.textValue)
                    .fixedSize(horizontal: false, vertical: true)
            case .unavailable(let reason):
                Text(reason).studioFont(.rowLabel).foregroundStyle(StudioColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}

extension StudioNozzleGroupingEditor {
    /// Moves one filament to the other nozzle from outside the editor (the
    /// sidebar's nozzle chip), with the same checks as the editor's own Move.
    /// Returns what stopped it, or nil when it was applied. Moving a filament
    /// switches an automatic mode to Custom, as in the editor.
    @MainActor static func move(_ index: Int, to side: Int, model: StudioModel,
                                context: StudioNozzleGrouping.Context, actualSides: [Int]?) async -> String? {
        guard !model.busy else { return "Wait for the current step to finish, then try again." }
        guard let flow = StudioNozzleGrouping.flow(for: index, on: side, context: context) else {
            return StudioNozzleGrouping.blockedMove(index, to: side, context: context) ?? "This filament can't move there."
        }
        let proposed = StudioNozzleGrouping.moving(index, to: side, flow: flow, context: context, actualSides: actualSides)
        if let issue = StudioNozzleGrouping.nozzleGroupIssue(proposed, context: context) { return issue }
        let applied = await model.selectProfiles(proposed, expectedRevision: model.profileRevision)
        return applied ? nil : (model.error ?? "The grouping couldn't change.")
    }
}

@MainActor
private struct StudioX2DUSBAMSPanel: View {
    @ObservedObject var model: StudioModel
    let context: StudioNozzleGrouping.Context
    let openInitially: Bool
    @State private var expanded = false
    @State private var draft = StudioNozzleGrouping.X2DUSBAMS(serialized: nil)
    @State private var route: Int?
    @State private var editingRevision: UInt64?
    @State private var editingPlate = 0
    @State private var applying = false
    @State private var message: String?
    @State private var failed = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                Text("Enter the AMS units connected directly to each X2D hotend. You can do this without pairing the printer.")
                    .studioFont(.body)
                if draft.declaration == .invalid {
                    Text("The saved AMS counts are incomplete or invalid. Check both hotends before replacing them.")
                    Button("Enter new counts") { draft = .init(serialized: nil) }
                        .accessibilityIdentifier("grouping.usbAMS.repair")
                }
                counts(for: 0, title: "Left (main)")
                    .disabled(draft.declaration == .invalid)
                counts(for: 1, title: "Right (auxiliary)")
                    .disabled(draft.declaration == .invalid)
                if draft.hasAMS(on: 1) || draft.hasAMS(on: 2) {
                    Picker("Filament routing for this plate", selection: Binding(get: {
                        route.flatMap { draft.hasAMS(on: $0) ? $0 : nil } ?? 0
                    }, set: { route = $0 })) {
                        Text("Keep current grouping").tag(0)
                        if draft.hasAMS(on: 1) { Text("All filaments to left AMS").tag(1) }
                        if draft.hasAMS(on: 2) { Text("All filaments to right AMS").tag(2) }
                    }
                    .accessibilityIdentifier("grouping.usbAMS.route")
                }
                Text("Slice and save to USB. On the X2D, open Print Files and match each filament to its AMS slot before starting.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                if let message {
                    StudioInlineStatus(message, tone: failed ? .failure : .info, identifier: "grouping.usbAMS.status") {
                        self.message = nil
                    }
                }
                Button("Apply AMS setup") { apply() }
                    .disabled(draft.declaration == .invalid)
                    .buttonStyle(.studioSecondary)
                    .accessibilityIdentifier("grouping.usbAMS.apply")
            }
            .padding(.top, StudioSpace.x8)
            .disabled(applying || model.busy || model.slicing)
        } label: {
            Text("AMS for USB printing")
                .studioFont(.sectionTitle)
                .accessibilityIdentifier("grouping.usbAMS")
        }
        .onAppear { if openInitially { expanded = true } }
        .onChange(of: expanded) { _, opened in if opened { resetDraft() } }
        .onChange(of: model.profileRevision) { _, _ in if expanded && !applying { resetDraft() } }
        .onChange(of: model.plateLayout.active) { _, _ in if expanded && !applying { resetDraft() } }
        .onChange(of: model.historyProjectID) { _, _ in if expanded && !applying { resetDraft() } }
    }

    private func counts(for index: Int, title: String) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text(title).studioFont(.sectionHeader).accessibilityAddTraits(.isHeader)
            Stepper("4-slot AMS units · \(draft.fourSlot[index])",
                    value: $draft.fourSlot[index], in: 0...(4 - draft.fourSlot[1 - index]))
                .accessibilityIdentifier("grouping.usbAMS.four.\(index)")
            Stepper("AMS HT units · \(draft.singleSlot[index])",
                    value: $draft.singleSlot[index], in: 0...(8 - draft.singleSlot[1 - index]))
                .accessibilityIdentifier("grouping.usbAMS.single.\(index)")
        }
    }

    private func resetDraft() {
        draft = StudioNozzleGrouping.X2DUSBAMS(serialized: model.effectiveSettings["extruder_ams_count"])
        route = nil
        editingRevision = model.profileRevision
        editingPlate = model.plateLayout.active
        message = nil
    }

    private func apply() {
        guard !applying, let editingRevision else { return }
        let selected = route.flatMap { draft.hasAMS(on: $0) ? $0 : nil } ?? 0
        do {
            let proposed = try StudioNozzleGrouping.routingForX2DUSBAMS(
                on: selected == 0 ? nil : selected, setup: draft, context: context)
            applying = true
            Task {
                let applied = await model.applyX2DUSBAMS(draft, routing: proposed,
                                                        expectedRevision: editingRevision, plate: editingPlate)
                applying = false
                if applied {
                    resetDraft()
                    failed = false
                    message = "AMS setup saved. Slice this plate again before saving to USB."
                } else {
                    failed = true
                    message = model.error ?? "The AMS setup couldn’t be applied."
                }
            }
        } catch {
            failed = true
            message = error.localizedDescription
        }
    }
}
