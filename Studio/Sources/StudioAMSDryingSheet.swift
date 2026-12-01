import SwiftUI

enum StudioPhoneDryingAnchor { case header, actions }

extension EnvironmentValues {
    @Entry var phoneDryingScrollProxy: ScrollViewProxy?
}

/// Bambu Studio's AMS Dryness Control (G/AMSDryControl.cpp) for one AMS 2 Pro
/// or AMS HT: status, settings, the remove-filament guide, then
/// ams_filament_drying start / stop, plus the Unload offered while filament
/// sits in the AMS outlet. Each send goes on the tap (as Bambu Studio's), once, and only the
/// printer's next report says drying started or stopped or the outlet cleared.
struct StudioAMSDryingSheet: View {
    @ObservedObject var device: StudioDeviceStore
    let amsID: Int
    let filamentChoices: () async -> [StudioFilamentChoice]
    /// Closes the sheet and opens the Device page's Assistant (drying errors).
    var openAssistant: (() -> Void)? = nil

    var inline = false
    @State private var expanded = false
    @State private var revealAfterRefresh = false
    @Environment(\.phoneDryingScrollProxy) private var dryingScrollProxy

    private func revealPhoneDrying(_ anchor: StudioPhoneDryingAnchor) {
        dryingScrollProxy?.scrollTo(anchor, anchor: anchor == .actions ? .bottom : .center)
    }

    private enum Page { case settings, guide }
    private enum Pending { case start, stop }
    private struct Issue { let text: String; let blocks: Bool }
    private struct GuideSlot: Identifiable { let id: String; let label: String; let color: String?; let flagged: Bool }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title2) private var numberFieldWidth: CGFloat = 64
    @ScaledMetric(relativeTo: .title2) private var numberFontSize: CGFloat = StudioFont.heroValue.size
    @State private var choices: [StudioFilamentChoice] = []
    @State private var choicesLoaded = false
    @State private var choiceID: String?
    @State private var choosingFilament = false
    // Keep typed text as the sole draft; neither keyboard dismissal nor
    // telemetry may substitute an older numeric value for the latest edit.
    @State private var temperatureDraft = "45"
    @State private var hoursDraft = "8"
    // Unparseable input also fails the existing minimum-value command guards.
    private var temperature: Int { Int(temperatureDraft) ?? 0 }
    private var hours: Int { Int(hoursDraft) ?? 0 }
    @State private var rotate = false
    @State private var page = Page.settings
    /// AMSDryCtrWin keeps Unload disabled for 5 s after a send.
    @State private var unloadResting = false
    /// The printer accepted an unload; only its report shows the outlet clear.
    @State private var unloadAccepted = false
    /// The printer accepted a command; waiting for its report to show the result.
    @State private var sheetPending: Pending?
    private var commandState: StudioAMSDryingCommandState? { inline ? device.dryingCommandState(for: amsID) : nil }
    private var pending: Pending? {
        guard inline else { return sheetPending }
        switch commandState {
        case .awaitingReport(.start): return .start
        case .awaitingReport(.stop): return .stop
        default: return nil
        }
    }
    @State private var message: String?
    @State private var lastSent: StudioFilamentChoice?
    @State private var field: String?

    private var sheetHeight: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 760 : page == .guide ? 600 : 520
    }

    var body: some View {
        Group {
            if inline { inlineCard }
            else { sheetPresentation }
        }
        .onDisappear { device.dismissDryingStatusCheck(for: amsID) }
        .sheet(isPresented: $choosingFilament) {
            // A separate chooser preserves this panel's fitted size when the
            // list closes, including after searching with the keyboard.
            NavigationStack {
                FilamentPicker(choices: choices, selectedID: choiceID) { choiceID = $0.filamentID }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { choosingFilament = false }
                                .keyboardShortcut(.cancelAction)
                                .accessibilityIdentifier("drying.preset.cancel")
                        }
                    }
            }
            .frame(idealWidth: 620, idealHeight: dynamicTypeSize.isAccessibilitySize ? 760 : 640)
            .presentationSizing(.form.fitted(horizontal: true, vertical: true))
            .tint(StudioColor.textPrimary)
        }
        .task(id: !inline || expanded) {
            guard (!inline || expanded) && !choicesLoaded else { return }
            let available = await filamentChoices()
            guard !Task.isCancelled else { return }
            choices = available
            choicesLoaded = true
            selectDefault()
        }
        .onChange(of: device.statusIsFresh) { _, fresh in
            if inline && !fresh { field = nil; choosingFilament = false; page = .settings }
        }
        .onChange(of: device.identityChangeBlock) { _, block in
            if inline && block != nil { field = nil; choosingFilament = false; page = .settings }
        }
        .onChange(of: unit?.dryingControlState) { _, now in
            if now?.allowsStart != true {
                page = .settings
                choosingFilament = false
            }
            if sheetPending == .start, now == .checking || now == .drying { sheetPending = nil }
            if sheetPending == .stop, now?.allowsStart == true || now == .stopping { sheetPending = nil }
            selectDefault()
        }
        .onChange(of: choiceID) { _, id in
            // Selecting a preset fills Bambu's recommended values (OnFilamentSelectionChanged).
            guard let unit, let choice = choices.first(where: { $0.filamentID == id }),
                  let values = dryingValues(choice, unit, printing: printingHere(unit)) else { return }
            temperatureDraft = String(values.temperature); hoursDraft = String(values.hours)
        }
        .task(id: sheetPending) {
            guard let waiting = sheetPending else { return }
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            guard sheetPending == waiting else { return }
            sheetPending = nil
            message = waiting == .start
                ? "Sent, but drying isn't reported yet. Check the AMS before trying again."
                : "The printer accepted the command but still reports drying. Check the AMS before trying again."
        }
        .onChange(of: unit?.cannotDryReasons?.contains(3) == true) { _, outlet in
            if !outlet { unloadAccepted = false }
        }
        .task(id: unloadResting) {
            guard unloadResting else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            unloadResting = false
        }
    }

    private var sheetPresentation: some View {
        NavigationStack {
            ScrollView {
                content
                    .padding(StudioSpace.x20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
                .accessibilityIdentifier("drying.content")
                .background(StudioColor.surface)
                .safeAreaInset(edge: .bottom, spacing: 0) { footer }
                .navigationTitle(StudioPhoneLaunch.isPhone ? "Dry filament" : "Dry filament" + (unit.map { " · " + StudioDevicePresentation.amsName($0) } ?? ""))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    // Live state only: Done, top right; Esc closes it (backlog §14).
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("drying.close")
                    }
                }
                .scrollDismissesKeyboard(.interactively)
        }
        .frame(idealWidth: 720, idealHeight: sheetHeight)
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
        .tint(StudioColor.textPrimary)
    }

    private var inlineCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
                if !expanded {
                    page = .settings; field = nil; revealAfterRefresh = false
                    device.dismissDryingStatusCheck(for: amsID)
                }
            } label: {
                HStack(spacing: StudioSpace.x8) {
                    Label("Dry filament", systemImage: "humidity").studioFont(.bodyStrong)
                    Spacer(minLength: StudioSpace.x4)
                    if let unit {
                        Text(device.statusIsFresh ? reportedStatus(unit) : "Last known")
                            .studioFont(.footnote).foregroundStyle(reportedStatusColor(unit))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("drying.status")
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                }
                .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id(StudioPhoneDryingAnchor.header)
            .accessibilityLabel("Dry filament")
            .accessibilityValue([unit.map { device.statusIsFresh ? reportedStatus($0) : "Last known" }, expanded ? "Expanded" : "Collapsed"].compactMap { $0 }.joined(separator: ", "))
            .accessibilityIdentifier("device.ams.dry." + String(amsID))
            if expanded {
                Divider().padding(.bottom, StudioSpace.x8)
                if device.statusIsFresh {
                    content
                    if case .unconfirmed = commandState, unit?.dryingControlState != .checking {
                        refreshButton("drying.checkCommand")
                            .buttonStyle(.studioSecondary)
                    }
                    footer
                } else {
                    Text("Waiting for the latest printer status.").studioFont(.footnote)
                    refreshButton("drying.refresh").buttonStyle(.studioSecondary)
                }
                Color.clear.frame(height: 1).accessibilityHidden(true)
                    .id(StudioPhoneDryingAnchor.actions)
                    .onAppear { revealPhoneDrying(dynamicTypeSize.isAccessibilitySize ? .header : .actions) }
                    .onChange(of: page) { _, _ in revealPhoneDrying(.header) }
                    .onChange(of: unit.flatMap(blockingReasons) != nil || !device.statusIsFresh) { _, blocked in
                        guard !blocked && revealAfterRefresh else { return }
                        revealAfterRefresh = false
                        revealPhoneDrying(dynamicTypeSize.isAccessibilitySize ? .header : .actions)
                    }
                    .onChange(of: choicesLoaded) { _, isLoaded in
                        if isLoaded { revealPhoneDrying(dynamicTypeSize.isAccessibilitySize ? .header : .actions) }
                    }
            }
        }
        .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x4)
        .background(StudioColor.control, in: RoundedRectangle(cornerRadius: StudioRadius.control))
        .accessibilityElement(children: .contain).accessibilityIdentifier("drying.inline")
    }

    private var statusCheck: StudioDeviceStore.DryingStatusCheck? {
        guard let check = device.dryingStatusCheck, check.amsID == amsID else { return nil }
        return check
    }

    private var refreshTitle: String {
        switch statusCheck?.result {
        case .waiting: return "Checking…"
        case .scheduled: return "Check scheduled"
        case .noReply: return "No reply · Retry"
        case .unavailable: return "Offline · Retry"
        case .answered:
            guard device.statusIsFresh else { return "Check again" }
            if unit?.dryingControlState == .checking { return "Checked · Still preparing" }
            return unit.flatMap(blockingReasons) == nil ? "Status updated" : "Checked · Still blocked"
        case nil: return "Check again"
        }
    }

    @ViewBuilder private func refreshButton(_ identifier: String) -> some View {
        let feedback = refreshTitle == "Check again" ? "" : refreshTitle
        let button = Button(inline ? "Check again" : refreshTitle, systemImage: "arrow.clockwise") {
            revealAfterRefresh = inline
            device.checkDryingStatus(for: amsID)
        }
        .disabled(statusCheck?.pending == true)
        .accessibilityIdentifier(identifier)
        .accessibilityHint("Requests the latest drying status from the printer.")
        if inline {
            VStack(spacing: 2) {
                button.accessibilityValue(feedback)
                ZStack {
                    Text("Checked · Still preparing").hidden()
                    Text(feedback)
                }
                .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                .accessibilityHidden(true)
            }
        } else {
            button
        }
    }

    // MARK: Pages

    @ViewBuilder private var content: some View {
        if let unit, let range {
            let state = unit.dryingControlState
            let review = page == .guide && state?.allowsStart == true
            dryingColumns(unit, review: review) {
                if state == .checking {
                    Label("Waiting for the AMS to report that drying has started.", systemImage: "clock")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if state == nil || state == .factoryTesting {
                    Text(statusText(unit)).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                } else if state?.allowsStart != true {
                    runningSections(unit)
                } else if let reasons = blockingReasons(unit) {
                    VStack(alignment: .leading, spacing: StudioSpace.x16) {
                        VStack(alignment: .leading, spacing: StudioSpace.x12) {
                            if !isBlockedIdle(unit) {
                                Text("Can't dry right now").studioFont(.sectionTitle)
                            }
                            ForEach(reasons, id: \.self) { reason in
                                Label(reason, systemImage: "exclamationmark.circle")
                                    .foregroundStyle(StudioColor.warning)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .accessibilityIdentifier("drying.blocked")
                        if unit.cannotDryReasons?.contains(3) == true {
                            outletSection(reasons: reasons)
                        }
                    }
                } else if !choicesLoaded {
                    HStack(spacing: 10) { ProgressView(); Text("Loading filament presets…") }
                } else if choices.isEmpty {
                    Text("No filament presets are available for this printer, so drying can't be set up here.")
                        .foregroundStyle(StudioColor.textSecondary)
                } else if page == .guide {
                    guideSections(unit)
                } else {
                    settingsSections(unit, range: range)
                }
            }
        } else {
            Label("This AMS can't be dried from here.", systemImage: "humidity")
                .foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("drying.unavailable")
        }
    }

    @ViewBuilder private func dryingColumns<Detail: View>(_ unit: StudioPrinterAMS, review: Bool,
                                                          @ViewBuilder detail: () -> Detail) -> some View {
        if inline {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                detail()
                if review { phoneInventory(unit, review: true) }
                if [5, 6].contains(unit.dryingState ?? 0), let openAssistant {
                    Button("Open Assistant", systemImage: "stethoscope", action: openAssistant)
                        .buttonStyle(.studioSecondary).accessibilityIdentifier("drying.openAssistant")
                }
            }
        } else if StudioPhoneLaunch.isPhone {
            VStack(alignment: .leading, spacing: StudioSpace.x16) {
                Text(StudioDevicePresentation.amsName(unit))
                    .studioFont(.sectionTitle).accessibilityAddTraits(.isHeader)
                Label(reportedStatus(unit), systemImage: reportedStatusSymbol(unit))
                    .studioFont(.bodyStrong).foregroundStyle(reportedStatusColor(unit))
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("drying.status")
                detail()
                Divider()
                phoneInventory(unit, review: review)
                if [5, 6].contains(unit.dryingState ?? 0), let openAssistant {
                    Button("Open Assistant", systemImage: "stethoscope") { dismiss(); openAssistant() }
                        .buttonStyle(.studioSecondary).accessibilityIdentifier("drying.openAssistant")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            DryingColumnsLayout(forceVertical: dynamicTypeSize.isAccessibilitySize) {
                statusSection(unit, review: review)
                detail()
            }
        }
    }

    private func phoneInventory(_ unit: StudioPrinterAMS, review: Bool) -> some View {
        let slots = guideSlots(unit)
        return VStack(alignment: .leading, spacing: StudioSpace.x12) {
            if slots.isEmpty {
                Text("Spools not reported").studioFont(.footnote)
            } else {
                let columns = dynamicTypeSize.isAccessibilitySize || slots.count == 1 ? 1 : 2
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: columns),
                          alignment: .leading, spacing: StudioSpace.x8) {
                    ForEach(slots) { slot in phoneBay(slot, review: review) }
                }
            }
            let readings = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
                : AnyLayout(HStackLayout(spacing: StudioSpace.x16))
            readings {
                Label(unit.humidityPercent.map { "\(Int($0.rounded()))% humidity" } ?? "Humidity not reported", systemImage: "humidity")
                Label(unit.temperature.flatMap { $0 > -100 ? "\(Int($0.rounded())) °C inside" : nil }
                      ?? "Temperature not reported", systemImage: "thermometer")
            }
            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func phoneBay(_ slot: GuideSlot, review: Bool) -> some View {
        let material = slot.label == "/" ? "Empty" : slot.label == "?" ? "Unknown" : slot.label
        let flagged = review && slot.flagged
        return HStack(spacing: StudioSpace.x8) {
            RoundedRectangle(cornerRadius: 3)
                .fill(slot.label == "/" || slot.color == nil ? Color.clear : SlotColor.color(slot.color))
                .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(StudioColor.textSecondary, lineWidth: 1) }
                .frame(width: 24, height: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(Text(slot.id).fontWeight(.semibold))  \(material)")
                if flagged { Label("Withdraw", systemImage: "exclamationmark.circle.fill").foregroundStyle(StudioColor.dangerText) }
            }
            .studioFont(.footnote).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(slot.id + ", " + material + (flagged ? ", withdraw filament from the feeder before drying" : ""))
        .accessibilityIdentifier("drying.slot." + slot.id)
    }

    /// Choose from the available width, not a safety paragraph's unwrapped ideal width.
    /// The two children are always the reported AMS panel and the current page detail.
    private struct DryingColumnsLayout: Layout {
        var forceVertical: Bool
        private var sidebarWidth: CGFloat { 280 }
        private var columnGap: CGFloat { StudioSpace.x20 }
        private var minimumDetailWidth: CGFloat { 320 }
        private var rowGap: CGFloat { forceVertical ? StudioSpace.x24 : StudioSpace.x20 }

        private func availableWidth(for proposal: ProposedViewSize) -> CGFloat {
            guard let width = proposal.width, width.isFinite else { return 680 }
            return max(0, width)
        }

        private func usesColumns(at width: CGFloat) -> Bool {
            !forceVertical && width >= sidebarWidth + columnGap + minimumDetailWidth
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard subviews.count == 2 else { return .zero }
            let width = availableWidth(for: proposal)
            if usesColumns(at: width) {
                let sidebar = subviews[0].sizeThatFits(ProposedViewSize(width: sidebarWidth, height: nil))
                let detail = subviews[1].sizeThatFits(ProposedViewSize(width: width - sidebarWidth - columnGap, height: nil))
                return CGSize(width: width, height: max(sidebar.height, detail.height))
            }
            let childProposal = ProposedViewSize(width: width, height: nil)
            let sidebar = subviews[0].sizeThatFits(childProposal)
            let detail = subviews[1].sizeThatFits(childProposal)
            return CGSize(width: width, height: sidebar.height + rowGap + detail.height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard subviews.count == 2 else { return }
            let width = max(0, bounds.width)
            if usesColumns(at: width) {
                subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: sidebarWidth, height: nil))
                subviews[1].place(at: CGPoint(x: bounds.minX + sidebarWidth + columnGap, y: bounds.minY), anchor: .topLeading,
                                  proposal: ProposedViewSize(width: width - sidebarWidth - columnGap, height: nil))
            } else {
                let childProposal = ProposedViewSize(width: width, height: nil)
                let sidebar = subviews[0].sizeThatFits(childProposal)
                subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading, proposal: childProposal)
                subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + sidebar.height + rowGap), anchor: .topLeading,
                                  proposal: childProposal)
            }
        }
    }

    private func statusSection(_ unit: StudioPrinterAMS, review: Bool) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x20) {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                Text(StudioDevicePresentation.amsName(unit))
                    .studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                // A missing state is not evidence that the chamber is idle or heating.
                Label(reportedStatus(unit), systemImage: reportedStatusSymbol(unit))
                    .studioFont(.footnote)
                    .foregroundStyle(reportedStatusColor(unit))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("drying.status")
            }
            spoolRack(unit, review: review)
            let readings = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x16))
                : AnyLayout(HStackLayout(alignment: .top, spacing: StudioSpace.x16))
            readings {
                telemetryReading("Humidity", value: unit.humidityPercent.map { "\(Int($0.rounded()))%" } ?? "Not reported", symbol: "humidity")
                telemetryReading("Inside AMS", value: unit.temperature.flatMap { $0 > -100 ? "\(Int($0.rounded())) °C" : nil } ?? "Not reported",
                                 symbol: "thermometer")
            }
            if [5, 6].contains(unit.dryingState ?? 0), let openAssistant {
                Button("Open Assistant", systemImage: "stethoscope") { dismiss(); openAssistant() }
                    .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: true))
                    .frame(minHeight: StudioSize.minimumTarget)
                    .accessibilityIdentifier("drying.openAssistant")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func telemetryReading(_ title: String, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Label(title, systemImage: symbol).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(value).studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func hasReportedActivity(_ unit: StudioPrinterAMS) -> Bool {
        unit.dryingState != nil || (unit.remainingDryMinutes ?? 0) > 0
    }

    private func reportedStatus(_ unit: StudioPrinterAMS) -> String {
        if isBlockedIdle(unit) { return "Idle · Can’t start" }
        return hasReportedActivity(unit) ? statusText(unit) : "Status not reported"
    }

    private func reportedStatusSymbol(_ unit: StudioPrinterAMS) -> String {
        if isBlockedIdle(unit) { return "exclamationmark.circle" }
        guard hasReportedActivity(unit) else { return "questionmark.circle" }
        // Remaining time establishes activity, but cannot establish that the heater is on.
        guard unit.dryingState != nil else { return "clock" }
        return statusSymbol(unit)
    }

    private func reportedStatusColor(_ unit: StudioPrinterAMS) -> Color {
        if isBlockedIdle(unit) { return StudioColor.warning }
        return hasReportedActivity(unit) ? statusColor(unit) : StudioColor.textSecondary
    }

    private func isBlockedIdle(_ unit: StudioPrinterAMS) -> Bool {
        unit.dryingState == 0 && blockingReasons(unit) != nil
    }

    private func reading(_ title: String, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            Label(title, systemImage: symbol).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(value).studioFont(value == "Not reported" ? .body : .tileValue)
                .foregroundStyle(StudioColor.textPrimary).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func spoolRack(_ unit: StudioPrinterAMS, review: Bool) -> some View {
        let slots = guideSlots(unit)
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Text(review ? "Review spools" : "Spools in this AMS")
                .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            if slots.isEmpty {
                Label("Spools not reported", systemImage: "questionmark.circle")
                    .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if dynamicTypeSize.isAccessibilitySize {
                // At large text sizes the same reported slots become readable rows.
                VStack(alignment: .leading, spacing: StudioSpace.x16) {
                    ForEach(slots) { slot in spoolTile(slot, unit: unit, review: review, horizontal: true) }
                }
            } else {
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        // A static front schematic: the lid does not claim an open/closed report.
                        HStack(alignment: .top, spacing: StudioSpace.x8) {
                            ForEach(slots) { slot in spoolTile(slot, unit: unit, review: review, horizontal: false) }
                        }
                        .padding(.horizontal, StudioSpace.x12)
                        .padding(.top, StudioSpace.x24).padding(.bottom, StudioSpace.x16)
                        Capsule().fill(StudioColor.textTertiary.opacity(0.55))
                            .frame(width: 24, height: 3)
                            .frame(maxWidth: .infinity, minHeight: 16)
                            .background(StudioColor.control.opacity(0.65))
                            .accessibilityHidden(true)
                    }
                    .background(DryingHousingShape().fill(StudioColor.raised.opacity(0.45)))
                    .clipShape(DryingHousingShape())
                    .overlay(DryingHousingShape().stroke(StudioColor.fieldBorder, lineWidth: 0.75).accessibilityHidden(true))
                    HStack {
                        RoundedRectangle(cornerRadius: 1).fill(StudioColor.fieldBorder).frame(width: 16, height: 3)
                        Spacer()
                        RoundedRectangle(cornerRadius: 1).fill(StudioColor.fieldBorder).frame(width: 16, height: 3)
                    }
                    .padding(.horizontal, StudioSpace.x24)
                    .accessibilityHidden(true)
                }
                // The actual single HT bay has a narrower housing, never four dummy positions.
                .frame(maxWidth: slots.count == 1 ? 180 : .infinity)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drying.diagram")
    }

    /// A quiet curved lid and compact base, not a model-specific product rendering.
    private struct DryingHousingShape: Shape {
        func path(in rect: CGRect) -> Path {
            let roof = min(28, rect.width * 0.16)
            let base: CGFloat = 10
            var path = Path()
            path.move(to: CGPoint(x: rect.minX + roof, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - roof, y: rect.minY))
            path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + roof), control: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - base))
            path.addQuadCurve(to: CGPoint(x: rect.maxX - base, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX + base, y: rect.maxY))
            path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - base), control: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + roof))
            path.addQuadCurve(to: CGPoint(x: rect.minX + roof, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
            path.closeSubpath()
            return path
        }
    }

    private func spoolTile(_ slot: GuideSlot, unit: StudioPrinterAMS, review: Bool, horizontal: Bool) -> some View {
        let flagged = review && slot.flagged
        let layout = horizontal ? AnyLayout(HStackLayout(alignment: .center, spacing: StudioSpace.x16))
            : AnyLayout(VStackLayout(alignment: .center, spacing: StudioSpace.x8))
        return layout {
            spoolGraphic(slot, unit: unit, size: horizontal || unit.typeCode == 4 ? 72 : 48)
                .overlay(alignment: .topTrailing) {
                    if flagged {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(StudioColor.dangerText)
                            .background(StudioColor.surface, in: Circle())
                            .offset(x: 4, y: -4)
                    }
                }
                .accessibilityHidden(true)
            VStack(alignment: horizontal ? .leading : .center, spacing: StudioSpace.x4) {
                Text(slot.id).studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                Text(slot.label == "/" ? "Empty" : slot.label == "?" ? "Unknown" : slot.label)
                    .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(horizontal ? .leading : .center)
                if flagged {
                    Text("Withdraw").studioFont(.caption, weight: .semibold).foregroundStyle(StudioColor.dangerText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: horizontal ? .leading : .center)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(slot.id): \(slot.label == "/" ? "empty" : slot.label == "?" ? "unknown" : slot.label)" + (flagged ? ", withdraw filament from the feeder before drying" : ""))
        .accessibilityIdentifier("drying.slot." + slot.id)
    }

    private func spoolGraphic(_ slot: GuideSlot, unit: StudioPrinterAMS, size: CGFloat) -> some View {
        let tray = unit.trays.first { StudioDevicePresentation.slotName($0, unit: unit) == slot.id }
        return ZStack {
            if slot.label == "/" {
                Circle().strokeBorder(StudioColor.fieldBorder, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                Image(systemName: "minus").foregroundStyle(StudioColor.textTertiary)
            } else {
                Circle().fill(StudioColor.surface)
                    .overlay(Circle().strokeBorder(StudioColor.fieldBorder, lineWidth: 0.75))
                SpoolDisc(colors: SlotColor.trayColors(tray), type: tray?.colorType ?? 2).padding(4)
                // Static concentric filament rings describe a spool, not remaining material or progress.
                Circle().strokeBorder(StudioColor.surface.opacity(0.35), lineWidth: 1).padding(size * 0.19)
                Circle().fill(StudioColor.surface)
                    .overlay(Circle().strokeBorder(StudioColor.swatchEdge, lineWidth: 0.5))
                    .frame(width: size * 0.28, height: size * 0.28)
            }
        }
        .frame(width: size, height: size)
    }

    private func runningSections(_ unit: StudioPrinterAMS) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x24) {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                Label("Time left", systemImage: "clock").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                if let minutes = unit.remainingDryMinutes {
                    Text(StudioDevicePresentation.duration(minutes))
                        .studioFont(.heroValue).foregroundStyle(StudioColor.textPrimary).monospacedDigit()
                        .accessibilityIdentifier("drying.timeLeft")
                } else {
                    Text("Not reported").studioFont(.sectionTitle).foregroundStyle(StudioColor.textSecondary)
                }
            }
            VStack(alignment: .leading, spacing: StudioSpace.x16) {
                Text("Reported drying settings").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                summaryFilament(unit.dryFilament.map { type in lastSent?.type == type ? lastSent?.name ?? type : type } ?? "Not reported")
                summaryValues(temperature: unit.dryTemperature.map { "\($0) °C" } ?? "Not reported",
                              duration: unit.dryHours.map { "\($0) h" } ?? "Not reported")
            }
        }
    }

    @ViewBuilder private func settingsSections(_ unit: StudioPrinterAMS, range: ClosedRange<Int>) -> some View {
        let issues = inputIssues.isEmpty ? issues(unit, range: range) : inputIssues
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            if !inline { Text("Drying settings").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary) }
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                Button { field = nil; choosingFilament = true } label: {
                    HStack(spacing: StudioSpace.x12) {
                        let layout = inline && !dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(HStackLayout(spacing: StudioSpace.x8))
                            : AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
                        layout {
                            Text("Filament preset").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                            if inline && !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                            Text(selectedChoice?.name ?? "Choose a filament")
                                .studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: StudioSpace.x8)
                        Image(systemName: "chevron.right").studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                    }
                    .padding(.vertical, inline ? 0 : StudioSpace.x12)
                    .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.control))
                .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true) }
                .accessibilityIdentifier("drying.preset")
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x12))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: StudioSpace.x12))
                layout {
                    numberTile("Target temperature", draft: $temperatureDraft, unit: "°C", range: range, id: "drying.temperature")
                    numberTile("Duration", draft: $hoursDraft, unit: "h", range: 1...24, id: "drying.hours")
                }
            }
            .disabled(busy || waitingToSend)
            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: StudioSpace.x12) {
                    ForEach(issues, id: \.text) { issue in
                        Label(issue.text, systemImage: issue.blocks ? "exclamationmark.triangle.fill" : "info.circle")
                            .studioFont(.footnote).foregroundStyle(StudioColor.warning)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("drying.validation")
                    }
                }
            }
        }
    }

    private var inputIssues: [Issue] {
        var result: [Issue] = []
        if Int(temperatureDraft) == nil { result.append(Issue(text: "Enter a whole number for the temperature.", blocks: true)) }
        if Int(hoursDraft) == nil { result.append(Issue(text: "Enter a whole number of hours.", blocks: true)) }
        return result
    }

    private func numberTile(_ title: String, draft: Binding<String>, unit: String, range: ClosedRange<Int>, id: String) -> some View {
        let font = UIFont.monospacedDigitSystemFont(ofSize: numberFontSize, weight: .bold)
        let baselineOffset = font.ascender - font.lineHeight / 2
        let number = Int(draft.wrappedValue)
        let canDecrease = number.map { $0 > range.lowerBound } ?? false
        let canIncrease = number.map { $0 < range.upperBound } ?? false
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            Text(title).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x4) {
                StudioTextField(text: draft, title: title, identifier: id, contextIdentity: "drying.\(amsID).\(id)",
                                numericDisplaySize: numberFontSize, doneAccessoryIdentifier: "drying.keyboardDone",
                                isFocused: Binding(get: { field == id }, set: { focused in
                                    if focused { field = id }
                                    else if field == id { field = nil }
                                }))
                    .frame(width: max(StudioSize.minimumTarget, numberFieldWidth))
                    .frame(minHeight: StudioSize.minimumTarget)
                    .alignmentGuide(.firstTextBaseline) { dimensions in
                        dimensions.height / 2 + baselineOffset
                    }
                Text(unit).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                Spacer(minLength: 0)
            }
            if !inline {
                HStack(spacing: 0) {
                    Button {
                        if let number, canDecrease { draft.wrappedValue = String(number - 1) }
                    } label: {
                        Image(systemName: "minus").studioFont(.bodyStrong)
                            .foregroundStyle(!canDecrease || busy || waitingToSend
                                             ? StudioColor.textDisabled : StudioColor.textPrimary)
                            .frame(minWidth: StudioSize.minimumTarget, maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                            .contentShape(Rectangle())
                    }
                    .disabled(!canDecrease)
                    .accessibilityLabel("Decrease " + title.lowercased())
                    .accessibilityIdentifier(id + ".decrement")
                    Rectangle().fill(StudioColor.fieldBorder).frame(width: 0.5, height: 20).accessibilityHidden(true)
                    Button {
                        if let number, canIncrease { draft.wrappedValue = String(number + 1) }
                    } label: {
                        Image(systemName: "plus").studioFont(.bodyStrong)
                            .foregroundStyle(!canIncrease || busy || waitingToSend
                                             ? StudioColor.textDisabled : StudioColor.textPrimary)
                            .frame(minWidth: StudioSize.minimumTarget, maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                            .contentShape(Rectangle())
                    }
                    .disabled(!canIncrease)
                    .accessibilityLabel("Increase " + title.lowercased())
                    .accessibilityIdentifier(id + ".increment")
                }
                .foregroundStyle(StudioColor.textPrimary)
                .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.control))
                .padding(StudioSpace.x4)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.control, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(id + ".stepper")
            }
        }
        .padding(StudioSpace.x12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous)
            .strokeBorder(StudioColor.fieldBorder, lineWidth: 0.75).accessibilityHidden(true))
    }

    private func guideSections(_ unit: StudioPrinterAMS) -> some View {
        let flagged = guideSlots(unit).contains { $0.flagged }
        return VStack(alignment: .leading, spacing: StudioSpace.x20) {
            Text("Before you start").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                if flagged {
                    Label("Withdraw the filament marked ! from the feeder before drying at this temperature.", systemImage: "exclamationmark.circle.fill")
                        .studioFont(.bodyStrong).foregroundStyle(StudioColor.dangerText)
                        .accessibilityIdentifier("drying.guide.remove")
                    Text("Filament left in the feeder may soften, because \(temperature) °C is above the heat distortion point of materials like PLA and TPU.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                } else {
                    Text("Withdraw the filament from the feeder so the spool can rotate.")
                        .studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                    Text("Keep the spools inside the AMS. Spool rotation helps them dry evenly.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
                Text("Unknown filaments are treated as PLA.").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            summaryFilament(selectedChoice?.name ?? "Not chosen")
            summaryValues(temperature: "\(temperature) °C", duration: "\(hours) h")
            Toggle("Rotate spools while drying", isOn: $rotate)
                .studioFont(.body).tint(StudioColor.accent)
                .frame(minHeight: StudioSize.minimumTarget)
                .disabled(busy || waitingToSend)
                .accessibilityIdentifier("drying.rotate")
        }
    }

    private func summaryFilament(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text("Filament").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            Text(name).studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func summaryValues(temperature: String, duration: String) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x16))
            : AnyLayout(HStackLayout(alignment: .top, spacing: StudioSpace.x16))
        return layout {
            reading("Target temperature", value: temperature, symbol: "thermometer")
                .accessibilityIdentifier("drying.summary.temperature")
            reading("Duration", value: duration, symbol: "clock")
                .accessibilityIdentifier("drying.summary.duration")
        }
    }

    @ViewBuilder private var footer: some View {
        if let unit, let range {
            let state = unit.dryingControlState
            let isBlocked = state?.allowsStart == true && blockingReasons(unit) != nil
            let hasAction = state?.allowsStart != true || isBlocked || (choicesLoaded && !choices.isEmpty)
            if hasAction || busy || waitingToSend || message != nil || commandState?.message != nil {
                VStack(alignment: .leading, spacing: StudioSpace.x12) {
                    feedback
                    if state?.allowsStop == true || state == .stopping {
                        // Sends on the tap, as Bambu Studio does; sent once, never retried.
                        HStack {
                            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                            Button(role: .destructive) { send(.stop) } label: {
                                Label(state == .stopping ? "Stopping…" : "Stop drying", systemImage: "stop.circle.fill")
                                    .foregroundStyle(busy || waitingToSend || state == .stopping
                                                     ? StudioColor.textDisabled : StudioColor.dangerText)
                            }
                            .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: inline || dynamicTypeSize.isAccessibilitySize))
                            .disabled(busy || waitingToSend || state == .stopping)
                            .studioDisabledReason(device.identityChangeBlock)
                            .accessibilityIdentifier("drying.stop")
                        }
                    } else if isBlocked || state?.allowsStart != true {
                        HStack {
                            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                            refreshButton("drying.refresh")
                                .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: inline || dynamicTypeSize.isAccessibilitySize))
                        }
                    } else if blockingReasons(unit) == nil && choicesLoaded && !choices.isEmpty {
                        if page == .guide {
                            let layout = dynamicTypeSize.isAccessibilitySize
                                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x12))
                                : AnyLayout(HStackLayout(spacing: StudioSpace.x12))
                            layout {
                                Button("Back") { page = .settings }
                                    .buttonStyle(.studioSecondary).disabled(waitingToSend)
                                    .accessibilityIdentifier("drying.back")
                                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                                Button("Start drying") { send(.start) }
                                    .keyboardShortcut(.defaultAction)
                                    .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: inline || dynamicTypeSize.isAccessibilitySize))
                                    .disabled(busy || waitingToSend || startBlock(unit) != nil)
                                    .accessibilityIdentifier("drying.start")
                            }
                        } else {
                            HStack {
                                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                                Button { field = nil; page = .guide } label: {
                                    HStack(spacing: StudioSpace.x8) {
                                        Text(inline ? "Review drying" : "Review spools")
                                        Image(systemName: "arrow.right")
                                    }
                                }
                                .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: inline || dynamicTypeSize.isAccessibilitySize))
                                .keyboardShortcut(.defaultAction)
                                .disabled(busy || waitingToSend || selectedChoice == nil || !inputIssues.isEmpty || issues(unit, range: range).contains { $0.blocks })
                                .accessibilityIdentifier("drying.next")
                            }
                        }
                    }
                }
                .padding(.horizontal, inline ? 0 : StudioSpace.x20).padding(.vertical, inline ? StudioSpace.x8 : StudioSpace.x16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(inline ? Color.clear : StudioColor.surface)
                .overlay(alignment: .top) { if !inline { Rectangle().fill(StudioColor.divider).frame(height: 0.5) } }
            }
        }
    }

    @ViewBuilder private var feedback: some View {
        if busy || waitingToSend || message != nil || commandState?.message != nil {
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                if busy {
                    HStack(spacing: 10) { ProgressView(); Text("Waiting for the printer…") }
                        .accessibilityIdentifier("drying.waiting")
                } else if let pending {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(pending == .start ? "The printer accepted the command. Waiting for the AMS to report drying…"
                                               : "The printer accepted the command. Waiting for the AMS to report that drying stopped…")
                    }.accessibilityIdentifier("drying.pending")
                }
                if let message = commandState?.message ?? message {
                    Text(message).foregroundStyle(StudioColor.dangerText).accessibilityIdentifier("drying.message")
                }
            }
            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }


    /// AMSDryCtrWin's Unload, shown while dry_sf_reason reports filament in the AMS outlet (3).
    private func outletSection(reasons: [String]) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            if outletSlot != nil {
                Text("The printer heats the nozzle to 210 °C, cuts the filament and pulls it back into the AMS.")
                    .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                // The same rules as the Filament card's Unload (never during a print).
                if let block = outletUnloadBlock {
                    Text(block).font(.footnote).foregroundStyle(StudioColor.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("drying.unload.blocked")
                }
                Button { sendUnload() } label: {
                    Label("Unload filament from the AMS outlet", systemImage: "eject")
                        .studioFont(.bodyStrong)
                        .foregroundStyle(busy || waitingToSend || unloadResting || device.snapshot?.isChangingFilament == true
                                         || outletUnloadBlock != nil ? StudioColor.textDisabled : StudioColor.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, StudioSpace.x16).padding(.vertical, StudioSpace.x12)
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                }
                .buttonStyle(StudioPressStyle(fill: .control, radius: StudioRadius.control))
                .disabled(busy || waitingToSend || unloadResting || device.snapshot?.isChangingFilament == true
                          || outletUnloadBlock != nil)
                .accessibilityIdentifier("drying.unload")
                if unloadAccepted || commandState == .awaitingReport(.unload) {
                    Text("The printer accepted the command. Drying can start once the AMS stops reporting filament in its outlet.")
                        .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("drying.unload.accepted")
                }
            } else {
                // No extruder reports a slot of this AMS, so there is nothing to address the unload to.
                Text((reasons.contains(StudioDryingBlock.text(3)) ? "" : "Filament is in the AMS outlet. ")
                     + "Unload it from the printer's screen.")
                    .font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("drying.unload.manual")
            }
        }
    }

    // MARK: Report

    private var unit: StudioPrinterAMS? {
        // AMSDryCtrWin::update closes when the AMS vanishes or !IsSupportRemoteDry.
        guard let snapshot = device.snapshot, snapshot.supportsRemoteDrying else { return nil }
        return snapshot.ams.first { $0.id.flatMap { Int($0) } == amsID && $0.isPresent != false }
    }
    /// The slot of this AMS that extruder 0 or 1 is fed from, which Unload addresses.
    private var outletSlot: StudioFilamentSlot? {
        guard let snapshot = device.snapshot else { return nil }
        return [0, 1].compactMap { snapshot.loadedSlot(extruderID: $0) }.first { $0.amsID == amsID }
    }
    /// Why the outlet slot can't be unloaded now (printing, paused AMS slot, changing filament…).
    private var outletUnloadBlock: String? {
        outletSlot.flatMap { device.snapshot?.unloadBlock(for: $0) }
    }
    private var range: ClosedRange<Int>? { StudioFilamentCommand.dryingRange(typeCode: unit?.typeCode) }
    private var busy: Bool { device.filamentCommandInFlight != nil }
    private var waitingToSend: Bool { pending != nil || commandState?.blocksSend == true }
    private var selectedChoice: StudioFilamentChoice? { choices.first { $0.filamentID == choiceID } }

    private func statusText(_ unit: StudioPrinterAMS) -> String {
        switch unit.dryingState {
        case 0: return "Idle"
        case 3: return "Cooling"
        case 4: return "Stopping"
        case 5, 6: return "Drying needs attention"
        default:
            return StudioDevicePresentation.dryingStatus(unit)?.components(separatedBy: " · ").first ?? "Status not reported"
        }
    }

    private func statusSymbol(_ unit: StudioPrinterAMS) -> String {
        switch unit.dryingState {
        case 1: return "clock"
        case 3: return "snowflake"
        case 4: return "stop.circle"
        case 5, 6: return "exclamationmark.triangle.fill"
        default: return unit.dryingControlState == .drying ? (unit.dryingSubstate == 2 ? "wind" : "flame") : "humidity"
        }
    }

    private func statusColor(_ unit: StudioPrinterAMS) -> Color {
        if [5, 6].contains(unit.dryingState) { return StudioColor.dangerText }
        return unit.dryingControlState?.allowsStart == true ? StudioColor.textSecondary : StudioColor.warning
    }

    private func blockingReasons(_ unit: StudioPrinterAMS) -> [String]? {
        StudioDryingBlock.messages(unit.cannotDryReasons)
    }

    // MARK: Presets

    private var pla: StudioFilamentChoice? {
        choices.first { $0.filamentID == "GFA00" } ?? choices.first { $0.type == "PLA" && hasDryingData($0) }
    }
    /// DevUtilBackend HasUsableAmsDryingValues.
    private func hasDryingData(_ choice: StudioFilamentChoice) -> Bool {
        (choice.dryingTemperatures.first ?? 0) > 0 && (choice.dryingHours.first ?? 0) > 0
    }
    private func isPresent(_ tray: StudioPrinterTray) -> Bool {
        tray.isPresent ?? !((tray.material ?? "").isEmpty && (tray.filamentID ?? "").isEmpty)
    }
    /// The tray's drying preset, found like desktop sync_ams_list: its own
    /// preset, else Generic <type> (a custom PETG preset dries as PETG).
    /// Blank or unknown filaments count as PLA.
    private func preset(for tray: StudioPrinterTray) -> StudioFilamentChoice? {
        guard !(tray.material ?? "").isEmpty || !(tray.filamentID ?? "").isEmpty else { return pla }
        let usable = choices.filter(hasDryingData)
        return StudioFilamentMatcher.resolve(filamentID: tray.filamentID ?? "", presetID: tray.presetID ?? "",
                                             reportedType: tray.material ?? "", presets: usable)?.preset ?? pla
    }

    /// The AMS feeds an extruder of a running print (update_printer_state).
    private func printingHere(_ unit: StudioPrinterAMS) -> Bool {
        guard let snapshot = device.snapshot, snapshot.isPrintingJob else { return false }
        return snapshot.extruders.contains { $0.id.flatMap { snapshot.loadedSlot(extruderID: $0) }?.amsID == amsID }
    }

    /// filament_dev_ams_drying_temperature / _time: idle [0 AMS 2 Pro, 1 AMS HT], printing [2, 3].
    private func dryingValues(_ choice: StudioFilamentChoice, _ unit: StudioPrinterAMS, printing: Bool) -> (temperature: Int, hours: Int)? {
        guard printing else { return choice.dryingDefaults(typeCode: unit.typeCode) }
        let index = unit.typeCode == 4 ? 3 : 2
        guard index < choice.dryingTemperatures.count, index < choice.dryingHours.count,
              choice.dryingTemperatures[index] > 0, choice.dryingHours[index] > 0 else { return nil }
        return (Int(choice.dryingTemperatures[index]), Int(choice.dryingHours[index]))
    }

    private func recommended(_ choice: StudioFilamentChoice, _ unit: StudioPrinterAMS, printing: Bool) -> Double {
        guard let base = dryingValues(choice, unit, printing: printing)?.temperature else { return .infinity }
        guard printing else { return Double(base) }
        return [Double(base), choice.softeningTemperature, choice.heatDistortionTemperature].compactMap { $0 }.min() ?? Double(base)
    }

    /// Among the spools present, the preset with the lowest recommended temperature; PLA when none.
    private func defaultChoice(_ unit: StudioPrinterAMS) -> StudioFilamentChoice? {
        let present = unit.trays.filter(isPresent)
        let candidates = present.isEmpty ? [pla].compactMap { $0 } : present.compactMap { preset(for: $0) }
        let printing = printingHere(unit)
        return candidates.min { recommended($0, unit, printing: printing) < recommended($1, unit, printing: printing) }
            ?? pla ?? choices.first
    }

    private func selectDefault() {
        guard choiceID == nil, let unit, unit.dryingControlState?.allowsStart == true, let choice = defaultChoice(unit) else { return }
        choiceID = choice.filamentID
    }

    // MARK: Validation

    /// update_normal_description: range, AMS-type limitation, printing cap or heat distortion, hours.
    private func issues(_ unit: StudioPrinterAMS, range: ClosedRange<Int>) -> [Issue] {
        var list: [Issue] = []
        let kind = unit.typeCode == 4 ? "AMS HT" : "AMS 2 Pro"
        if temperature > range.upperBound {
            list.append(Issue(text: "\(kind) maximum drying temperature is \(range.upperBound) °C.", blocks: true))
        } else if temperature < range.lowerBound {
            list.append(Issue(text: "\(kind) minimum drying temperature is \(range.lowerBound) °C.", blocks: true))
        }
        let choice = selectedChoice
        // filament_dev_ams_drying_ams_limitations: "0" AMS 2 Pro (N3F), "1" AMS HT (N3S).
        let code = unit.typeCode == 4 ? ["1", "N3S"] : ["0", "N3F"]
        if let choice, !(hasDryingData(choice) && choice.dryingLimitations.contains(where: code.contains)) {
            list.append(Issue(text: "This filament may not be completely dried.", blocks: false))
        }
        let printing = printingHere(unit)
        let cap = defaultChoice(unit).map { recommended($0, unit, printing: true) }
        if printing, let cap, cap.isFinite, Double(temperature) > cap {
            list.append(Issue(text: "This AMS is currently printing. To ensure print quality, the drying temperature cannot exceed the recommended drying temperature (\(Int(cap)) °C).", blocks: true))
        } else if let choice, hasDryingData(choice), unit.trays.contains(where: isPresent),
                  let limit = choice.heatDistortionTemperature, Double(temperature) > limit {
            list.append(Issue(text: "Max \(Int(limit)) °C for this filament.", blocks: true))
        }
        if hours < 1 { list.append(Issue(text: "Dry for 1–24 hours.", blocks: true)) }
        else if hours > 24 { list.append(Issue(text: "Dry for 1–24 hours.", blocks: true)) }
        return list
    }

    /// update_filament_guide_info: "!" when the temperature exceeds a present spool's heat distortion temperature.
    private func guideSlots(_ unit: StudioPrinterAMS) -> [GuideSlot] {
        unit.trays.sorted { (Int($0.id ?? "") ?? 0) < (Int($1.id ?? "") ?? 0) }.map { tray in
            let name = StudioDevicePresentation.slotName(tray, unit: unit)
            guard isPresent(tray) else { return GuideSlot(id: name, label: "/", color: nil, flagged: false) }
            let preset = preset(for: tray)
            let limit = preset?.heatDistortionTemperature ?? preset?.softeningTemperature
            let material = tray.material ?? ""
            return GuideSlot(id: name, label: material.isEmpty ? "?" : material, color: tray.color,
                             flagged: limit.map { Double(temperature) > $0 } ?? true)
        }
    }

    private func startBlock(_ unit: StudioPrinterAMS) -> String? {
        if let block = device.identityChangeBlock { return block }
        guard let range else { return "This AMS can't be dried from here." }
        if unit.dryingControlState?.allowsStart != true { return "The AMS can't start a new drying cycle yet." }
        if blockingReasons(unit) != nil { return "The AMS can't dry right now." }
        if selectedChoice == nil { return "Choose the filament to dry." }
        if issues(unit, range: range).contains(where: { $0.blocks }) { return "Review the drying settings." }
        let slots = guideSlots(unit)
        if slots.isEmpty || slots.contains(where: { $0.flagged }) {
            return "Remove the filament marked ! before drying at this temperature."
        }
        return nil
    }

    // MARK: Commands

    private func send(_ action: Pending) {
        let session = device.activitySessionID
        Task { await perform(action, session: session) }
    }

    /// One send, never retried. Success only means the printer accepted it.
    private func perform(_ action: Pending, session: UUID) async {
        guard !busy, !waitingToSend else { return }
        if let block = device.identityChangeBlock { message = block; return }
        guard let unit else { message = "This AMS can't be dried from here."; return }
        message = nil
        let fields: [String: Any]
        switch action {
        case .start:
            if let block = startBlock(unit) { message = block; page = .settings; return }
            guard let choice = selectedChoice else { return }
            do {
                fields = try StudioFilamentCommand.startDrying(
                    amsID: amsID, typeCode: unit.typeCode, filamentType: choice.type, temperature: temperature, hours: hours,
                    rotateSpools: rotate, coolingTemperature: choice.softeningTemperature.map { Int($0.rounded()) } ?? 50)
            } catch { message = error.localizedDescription; return }
            lastSent = choice
        case .stop:
            guard unit.dryingControlState?.allowsStop == true else {
                message = "The AMS isn't reporting a cycle that can be stopped."
                return
            }
            fields = StudioFilamentCommand.stopDrying(amsID: amsID)
        }
        do {
            if inline {
                try await device.sendAMSDryingCommand(fields, amsID: amsID, expectedSession: session)
                return
            }
            _ = try await device.sendFilamentCommand(fields, expectedSession: session)
            // The report may already show the result by the time the reply arrives.
            let now = self.unit?.dryingControlState
            let done = action == .start ? now == .checking || now == .drying : now?.allowsStart == true || now == .stopping
            if !done { sheetPending = action }
        } catch {
            message = error.localizedDescription
        }
    }

    private func sendUnload() {
        let session = device.activitySessionID
        Task { await performUnload(session: session) }
    }

    /// AMSDryCtrWin's Unload: ams_change_filament unload for this AMS, sent once
    /// and never retried. Success only means the printer accepted it.
    private func performUnload(session: UUID) async {
        guard !busy, !waitingToSend, !unloadResting else { return }
        // Re-read the report: the outlet may have cleared or the loaded slot changed since the tap.
        guard unit?.cannotDryReasons?.contains(3) == true else {
            message = "The AMS no longer reports filament in its outlet, so nothing was sent."; return
        }
        guard let slot = outletSlot else {
            message = "The printer doesn't report which slot of this AMS is loaded. Unload it from the printer's screen."; return
        }
        if device.snapshot?.isChangingFilament == true { message = "The printer is already changing filament."; return }
        // Always the Filament card's rules: never during a print, paused AMS slots, etc.
        if let block = device.snapshot?.unloadBlock(for: slot) {
            message = block; return
        }
        message = nil
        unloadAccepted = false
        do {
            if inline {
                try await device.sendAMSDryingCommand(StudioFilamentCommand.unload(slot), amsID: amsID, expectedSession: session)
            } else {
                _ = try await device.sendFilamentCommand(StudioFilamentCommand.unload(slot), expectedSession: session)
                unloadAccepted = true
            }
        } catch {
            message = error.localizedDescription
        }
        unloadResting = true
    }
}
