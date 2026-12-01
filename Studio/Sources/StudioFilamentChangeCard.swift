import SwiftUI

/// Bambu Studio's filament-change panel (StatusPanel::update_filament_loading_panel,
/// FilamentLoad.cpp): the ordered step list with the current step, the
/// extruder-switch state (DevExtruderSystem), Retry / Stop, and the printer's
/// own questions while it changes filament (print_error 07FF8007 / 07FE8007
/// "did new filament come out?", HMS actions 7 and 8; 07FFC006 / 07FEC006
/// "feed the PTFE tube", action 9).
/// Every button only opens a confirmation; the confirm button sends one
/// ams_control command on this iPad's own session, never again automatically,
/// and the next report shows what happened.
struct StudioFilamentChangeCard: View {
    @ObservedObject var device: StudioDeviceStore
    let snapshot: StudioPrinterSnapshot
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13
    @ScaledMetric(relativeTo: .subheadline) private var valueSize: CGFloat = 15
    @State private var failure: String?
    /// The command whose confirmation is open. Cleared on cancel, on confirm and
    /// whenever the printer's step, prompt or switch state changes, so an
    /// approval never carries over to a later tap or a different step.
    @State private var pendingControl: StudioFilamentCommand.Control?
    /// Bambu ignores extruder-switch reports for 6 s after Retry / Stop (StatusPanel HOLD_TIME_6SEC).
    @State private var switchHoldUntil: Date?
    /// The furthest listed step the printer has reported during this change. Steps the
    /// printer adds outside the list (check location, switch extruder…) appear after it.
    @State private var reachedIndex = -1

    private typealias ChangeProgress = (steps: [Int], current: Int?, external: Bool)
    private enum Mode { case loading, unloading, unknown }
    private struct Row {
        let code: Int
        let name: String
        let status: StudioPrinterStageStatus
    }

    private var labelFont: Font { .system(size: labelSize) }
    private var valueFont: Font { .system(size: valueSize) }

    var body: some View {
        if let progress = snapshot.filamentChangeProgress() {
            content(progress)
        }
    }

    private func content(_ progress: ChangeProgress) -> some View {
        let rows = stepRows(progress)
        let prompt = snapshot.filamentChangePrompt
        return VStack(alignment: .leading, spacing: 10) {
            header(rows)
            switchStatus
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in stepRow(row) }
                }
            }
            if progress.current == nil {
                Text("Waiting for the printer to report the next step.")
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("filament.change.waiting")
            }
            if let prompt { promptView(prompt) }
            actions(prompt)
            feedback
        }
        .padding(StudioSpace.x12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("filament.change.card")
        .onChange(of: listIndex(progress), initial: true) { _, index in
            if let index { reachedIndex = max(reachedIndex, index) }
        }
        // A confirmation opened for one printer state must not send in another.
        .onChange(of: progress.current) { pendingControl = nil }
        .onChange(of: snapshot.extruderSwitchState) { pendingControl = nil }
        .onChange(of: snapshot.filamentChangePrompt) { pendingControl = nil }
        .onChange(of: snapshot.resumeBlockedOnPrinter) { pendingControl = nil }
        .onDisappear { pendingControl = nil }
        .task(id: switchHoldUntil) {
            guard let until = switchHoldUntil else { return }
            let wait = until.timeIntervalSinceNow
            if wait > 0 {
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            }
            if switchHoldUntil == until { switchHoldUntil = nil }
        }
    }

    // MARK: What is changing

    private var extruderID: Int { snapshot.loadingExtruderID ?? 0 }
    private var twoNozzles: Bool { snapshot.extruders.count > 1 || (snapshot.physicalExtruderCount ?? 0) > 1 }
    /// Extruder 0 is the right nozzle, 1 the left (DevExtruderSystem).
    private func nozzleTitle(_ id: Int) -> String { twoNozzles ? (id == 1 ? "Left nozzle" : "Right nozzle") : "Nozzle" }
    private var nozzleName: String { nozzleTitle(extruderID) }
    private func extruderName(_ id: Int) -> String { twoNozzles ? (id == 1 ? "left extruder" : "right extruder") : "extruder" }

    /// star (ams 255, tray 255) is Bambu's unload target. The report parser drops
    /// star 0xFFFF, so a change whose extruder reports no target is an unload too.
    private var mode: Mode {
        guard let extruder = snapshot.extruder(extruderID) else { return .unknown }
        guard let target = extruder.targetAMS else { return .unloading }
        return target.amsID == "255" && target.trayID == "255" ? .unloading : .loading
    }

    private var title: String {
        switch mode {
        case .loading: return "Loading filament"
        case .unloading: return "Unloading filament"
        case .unknown: return "Changing filament"
        }
    }

    /// The slot being loaded, or the slot being unloaded (the extruder's snow).
    private var changeSlot: StudioFilamentSlot? {
        switch mode {
        case .loading: return Self.targetSlot(snapshot.extruder(extruderID)?.targetAMS)
        case .unloading: return snapshot.loadedSlot(extruderID: extruderID)
        case .unknown: return nil
        }
    }

    private static func targetSlot(_ reference: StudioPrinterSlotReference?) -> StudioFilamentSlot? {
        guard let reference, let ams = Int(reference.amsID), let tray = Int(reference.trayID) else { return nil }
        switch ams {
        case 254, 255: return tray == 255 ? nil : StudioFilamentSlot(amsID: ams, slotID: 0)
        case 128...135: return StudioFilamentSlot(amsID: ams, slotID: 0)
        case 0...3: return (0...3).contains(tray) ? StudioFilamentSlot(amsID: ams, slotID: tray) : nil
        default: return nil
        }
    }

    private var routeText: String {
        let nozzle = nozzleName.lowercased()
        guard let slot = changeSlot else { return nozzleName }
        var label = slot.displayName(externalCount: snapshot.externalSpools.count == 1 ? 1 : 2)
        if let material = snapshot.tray(for: slot)?.material, !material.isEmpty { label += " " + material }
        switch mode {
        case .loading: return label + " into the " + nozzle
        case .unloading: return label + " out of the " + nozzle
        case .unknown: return label + ", " + nozzle
        }
    }

    private func header(_ rows: [Row]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(valueFont.weight(.semibold))
                    .accessibilityIdentifier("filament.change.title")
                HStack(spacing: 6) {
                    if let slot = changeSlot {
                        Circle().fill(swatch(snapshot.tray(for: slot)?.color))
                            .overlay(Circle().strokeBorder(StudioColor.fieldBorder, lineWidth: 0.5))
                            .frame(width: 10, height: 10)
                            .accessibilityHidden(true)
                    }
                    Text(routeText).font(labelFont).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("filament.change.route")
                }
            }
            Spacer(minLength: 8)
            if !rows.isEmpty {
                Text(position(rows)).font(labelFont).foregroundStyle(StudioColor.textSecondary).monospacedDigit()
                    .accessibilityLabel("Step " + position(rows))
            }
        }
    }

    // MARK: Steps

    /// The printer's own list (cfs) or Bambu's default list for this change.
    private func codes(_ progress: ChangeProgress) -> [Int] {
        // filamentChangeProgress cannot see an unload (star 0xFFFF is dropped), so
        // without the printer's list use Bambu's unload list: heat, cut, pull back.
        if mode == .unloading, snapshot.filamentChangeSteps?.isEmpty != false {
            return StudioFilamentStep.defaultSteps(loading: false, external: false, filamentInExtruder: true)
        }
        return progress.steps
    }

    private func listIndex(_ progress: ChangeProgress) -> Int? {
        progress.current.flatMap { codes(progress).firstIndex(of: $0) }
    }

    private func stepRows(_ progress: ChangeProgress) -> [Row] {
        let list = codes(progress)
        let currentIndex = listIndex(progress)
        var rows: [Row] = []
        for (index, code) in list.enumerated() {
            guard let name = StudioFilamentStep.name(code) else { continue }
            let status: StudioPrinterStageStatus
            if let currentIndex {
                status = index < currentIndex ? .done : (index == currentIndex ? .current : .upcoming)
            } else {
                status = index <= reachedIndex ? .done : .upcoming
            }
            rows.append(Row(code: code, name: name, status: status))
        }
        // A step the list doesn't name (check location, switch extruder…) goes
        // after the last step reached.
        if currentIndex == nil, let current = progress.current, let name = StudioFilamentStep.name(current) {
            let doneCount = rows.filter { $0.status == .done }.count
            rows.insert(Row(code: current, name: name, status: .current), at: min(doneCount, rows.count))
        }
        return rows
    }

    /// "2 of 5": the current step's position, or how many are done.
    private func position(_ rows: [Row]) -> String {
        let index = rows.firstIndex { $0.status == .current }.map { $0 + 1 } ?? rows.filter { $0.status == .done }.count
        return "\(index) of \(rows.count)"
    }

    /// The "Getting ready" checklist look (StudioDeviceView.stageRow).
    private func stepRow(_ row: Row) -> some View {
        let textColor: Color = row.status == .current ? StudioColor.textPrimary
            : (row.status == .done ? StudioColor.textSecondary : StudioColor.textSecondary)
        return HStack(spacing: 8) {
            Group {
                switch row.status {
                case .done:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.textSecondary)
                case .current:
                    ProgressView().controlSize(.mini)
                case .upcoming:
                    Image(systemName: "circle").foregroundStyle(StudioColor.textTertiary)
                }
            }
            .font(labelFont).frame(width: 18, height: 18)
            Text(row.name).font(labelFont.weight(row.status == .current ? .semibold : .regular))
                .foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.name)
        .accessibilityValue(row.status == .done ? "Done" : (row.status == .current ? "In progress" : "Not started"))
        .accessibilityIdentifier("filament.change.step.\(row.code)")
    }

    // MARK: Extruder switching

    private enum SwitchDisplay { case hidden, switching, failed, waiting }

    /// device.extruder.state bits 12–14: 2 switching, 3 failed. Only a report
    /// of 2 shows "Switching". A reported failure always shows as failed, except
    /// in the 6 s Bambu ignores switch reports after the owner's own Retry /
    /// Stop; then the card only says it is waiting for the printer.
    private var switchDisplay: SwitchDisplay {
        switch snapshot.extruderSwitchState {
        case .some(2): return .switching
        case .some(3):
            if let until = switchHoldUntil, until > Date() { return .waiting }
            return .failed
        default: return .hidden
        }
    }

    @ViewBuilder private var switchStatus: some View {
        switch switchDisplay {
        case .switching:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Switching extruder…").font(labelFont.weight(.medium))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("filament.change.switching")
        case .waiting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for the printer…").font(labelFont.weight(.medium)).foregroundStyle(StudioColor.textSecondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("filament.change.switchWaiting")
        case .failed:
            VStack(alignment: .leading, spacing: 2) {
                Label("Extruder switch failed", systemImage: "exclamationmark.triangle.fill")
                    .font(labelFont.weight(.semibold)).foregroundStyle(StudioColor.dangerText)
                Text("Clear any problem the printer shows, then retry.")
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("filament.change.switchFailed")
        case .hidden:
            EmptyView()
        }
    }

    // MARK: Actions

    /// The printer's own question (print_error, hms_action_31B): 07FF8007 / 07FE8007
    /// "did new filament come out of the nozzle?" (actions 7, 8); 07FFC006 /
    /// 07FEC006 "feed filament into the extruder's PTFE tube" (action 9).
    private func promptView(_ prompt: StudioFilamentPrompt) -> some View {
        let text: String, icon: String, id: String
        switch prompt {
        case .confirmExtruded(extruderID: let extruder):
            text = "Look at the " + nozzleTitle(extruder).lowercased() + ". If new filament has come out, continue."
            icon = "eye"; id = "filament.change.confirmPrompt"
        case .feedExternal(extruderID: let extruder):
            text = "Feed filament into the PTFE tube of the " + extruderName(extruder) + ", then continue."
            icon = "hand.point.right"; id = "filament.change.feedPrompt"
        }
        return Label(text, systemImage: icon)
            .font(labelFont.weight(.medium))
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(StudioColor.textPrimary)
            .padding(StudioSpace.x12).frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.control, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
            .accessibilityIdentifier(id)
    }

    private static func asksExtruded(_ prompt: StudioFilamentPrompt?) -> Bool {
        if case .confirmExtruded? = prompt { return true }
        return false
    }

    private static func asksFeed(_ prompt: StudioFilamentPrompt?) -> Bool {
        if case .feedExternal? = prompt { return true }
        return false
    }

    private var canSend: Bool { device.canSendControlCommands && device.identityChangeBlock == nil && device.filamentCommandInFlight == nil }

    /// Continue and Retry answer the printer's own question, so they send on the
    /// tap (as Bambu Studio's buttons do); only Stop asks first.
    private func actions(_ prompt: StudioFilamentPrompt?) -> some View {
        let asksExtruded = Self.asksExtruded(prompt)
        let asksFeed = Self.asksFeed(prompt)
        let resumeBlocked = snapshot.resumeBlockedOnPrinter
        return VStack(alignment: .leading, spacing: 8) {
            if asksExtruded {
                Button { send(.done) } label: {
                    Label("Filament came out — continue", systemImage: "checkmark")
                }
                .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: true))
                .disabled(!canSend)
                .accessibilityIdentifier("filament.change.continue")
            }
            if asksFeed {
                // Action 9 "Finished, continue" is ams_control resume, so it takes Retry's place.
                Button { send(.resume) } label: {
                    Label("Finished — continue", systemImage: "checkmark")
                }
                .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: true))
                .disabled(!canSend || resumeBlocked)
                .accessibilityIdentifier("filament.change.finished")
            }
            HStack(spacing: 10) {
                if !asksFeed {
                    Button { send(.resume) } label: {
                        Label(asksExtruded ? "Not yet — retry" : "Retry", systemImage: "arrow.clockwise")
                            .frame(minWidth: 92)
                    }
                    .buttonStyle(.studioSecondary)
                    .disabled(!canSend || resumeBlocked)
                    .accessibilityIdentifier("filament.change.retry")
                }
                if snapshot.supportsFilamentChangeAbort {
                    Button(role: .destructive) { pendingControl = .abort } label: {
                        Label("Stop", systemImage: "stop.fill").frame(minWidth: 92)
                            .foregroundStyle(canSend ? StudioColor.dangerText : StudioColor.textDisabled)
                    }
                    // Neutral capsule with red text; the red fill is for the confirmed Stop.
                    .buttonStyle(.studioSecondary)
                    .disabled(!canSend)
                    .accessibilityIdentifier("filament.change.stop")
                    .popover(isPresented: presenting(.abort), attachmentAnchor: .rect(.bounds)) {
                        confirmation(.abort, feeding: false)
                    }
                }
                Spacer(minLength: 0)
            }
            if resumeBlocked {
                // check_resume_condition: job_attr bits 4–7 above 1.
                Text(StudioPrinterSnapshot.resumeOnPrinterText)
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("filament.change.resumeBlocked")
            }
        }
    }

    /// Whether the confirmation for `action` is open. Dismissing it clears the request.
    private func presenting(_ action: StudioFilamentCommand.Control) -> Binding<Bool> {
        Binding(get: { pendingControl == action },
                set: { if !$0, pendingControl == action { pendingControl = nil } })
    }

    private struct ConfirmationText {
        let title: String, message: String, confirm: String, cancel: String, tag: String
    }

    private func confirmationText(_ action: StudioFilamentCommand.Control, feeding: Bool) -> ConfirmationText {
        switch action {
        case .resume where feeding:
            return ConfirmationText(title: "Continue the filament change?",
                                    message: "The printer resumes with the filament you fed into the PTFE tube. It may heat the nozzle, feed and purge.",
                                    confirm: "Continue", cancel: "Cancel", tag: "retry")
        case .resume where snapshot.extruderSwitchState == 3:
            return ConfirmationText(title: "Retry the extruder switch?",
                                    message: "The printer tries to switch extruders again. Clear any problem it shows first.",
                                    confirm: "Retry", cancel: "Cancel", tag: "retry")
        case .resume:
            return ConfirmationText(title: "Retry this step?",
                                    message: "The printer reheats the nozzle and repeats the current feed, cut or purge step.",
                                    confirm: "Retry", cancel: "Cancel", tag: "retry")
        case .done:
            return ConfirmationText(title: "Continue?",
                                    message: "The printer treats the new filament as extruded and finishes purging.",
                                    confirm: "Continue", cancel: "Cancel", tag: "continue")
        case .abort:
            return ConfirmationText(title: "Stop the filament change?",
                                    message: "The printer stops feeding and leaves the nozzle as it is.",
                                    confirm: "Stop", cancel: "Keep going", tag: "stop")
        }
    }

    /// One confirmation for every ams_control action; only its confirm button sends.
    private func confirmation(_ action: StudioFilamentCommand.Control, feeding: Bool) -> some View {
        let text = confirmationText(action, feeding: feeding)
        let blocked = !canSend || (action == .resume && snapshot.resumeBlockedOnPrinter)
        return VStack(alignment: .leading, spacing: 16) {
            Text(text.title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
            Text(text.message)
                .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button(text.cancel, role: .cancel) { pendingControl = nil }
                    .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: true)).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("filament.cancel." + text.tag)
                Button(text.confirm, role: action == .abort ? .destructive : nil) {
                    pendingControl = nil
                    send(action)
                }
                .buttonStyle(StudioCapsuleButtonStyle(kind: action == .abort ? .destructive : .primary, fullWidth: true))
                .disabled(blocked)
                .accessibilityIdentifier("filament.confirm." + text.tag)
            }
        }
        .padding(20).frame(width: 380)
        .presentationCompactAdaptation(.popover)
    }

    @ViewBuilder private var feedback: some View {
        if device.filamentCommandInFlight == "ams_control" {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for the printer to answer…")
            }
            .font(labelFont).foregroundStyle(StudioColor.textSecondary)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("filament.change.sending")
        }
        if let failure {
            Label(failure, systemImage: "exclamationmark.triangle.fill")
                .font(labelFont).foregroundStyle(StudioColor.dangerText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("filament.change.error")
        }
        if !device.canSendControlCommands || device.identityChangeBlock != nil {
            Text(device.identityChangeBlock ?? "Connect to the printer to retry or stop.")
                .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("filament.change.unavailable")
        }
    }

    /// One ams_control command (resume, abort or done), called only from a
    /// confirm button; errors stay on the card. Nothing here says the step
    /// worked: the card changes only when the printer's report moves on.
    private func send(_ action: StudioFilamentCommand.Control) {
        guard canSend else { return }
        if action == .resume, snapshot.resumeBlockedOnPrinter {
            failure = StudioPrinterSnapshot.resumeOnPrinterText
            return
        }
        if action == .done, !Self.asksExtruded(snapshot.filamentChangePrompt) {
            failure = "The printer is no longer asking about the new filament. Nothing was sent."
            return
        }
        failure = nil
        // Bambu's 6 s hold applies to Retry / Stop on a failed extruder switch.
        let holdsSwitch = action != .done && snapshot.extruderSwitchState == 3
        let until = Date().addingTimeInterval(6)
        if holdsSwitch { switchHoldUntil = until }
        // Answering the printer's own question (print_error 07FF/07FE-8007, -C006)
        // here stands in for Bambu's error dialog, which then tells the printer it closed.
        let answeredError = (action == .done || action == .resume) && snapshot.filamentChangePrompt != nil
            ? snapshot.printError.flatMap { StudioPrinterErrorCode.isActive($0) ? $0 : nil } : nil
        Task {
            do {
                _ = try await device.sendFilamentCommand(StudioFilamentCommand.control(action))
            } catch {
                if holdsSwitch, switchHoldUntil == until { switchHoldUntil = nil }
                failure = error.localizedDescription
                return
            }
            if let answeredError {
                _ = try? await device.sendControlCommand(StudioPrinterErrorCommand.closeNotice(printError: answeredError),
                    envelope: StudioPrinterErrorCommand.closeNoticeEnvelope, awaitReply: false)
            }
        }
    }

    private func swatch(_ hex: String?) -> Color {
        guard let hex, hex.count == 6 || hex.count == 8,
              let rgb = UInt32(hex.prefix(6), radix: 16) else { return StudioColor.textSecondary.opacity(0.18) }
        return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }
}
