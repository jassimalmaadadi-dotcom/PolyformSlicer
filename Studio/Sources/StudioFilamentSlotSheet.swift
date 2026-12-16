import SwiftUI
import UIKit

/// Bambu Studio's per-slot dialog for iPad: AMSMaterialsSetting for
/// third-party spools and empty slots, the read-only AMSRFIDMaterialView for
/// Bambu Lab RFID spools, the flow-dynamics (K) choice for both, and Load /
/// Unload / RFID re-read for this slot. Anything that heats, cuts or moves is
/// confirmed first; every command is sent once and never retried or queued.
/// Success is claimed only when the printer's next reports show it.
struct StudioFilamentSlotSheet: View {
    @ObservedObject var device: StudioDeviceStore
    let slot: StudioFilamentSlot
    let filamentChoices: () async -> [StudioFilamentChoice]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.studioFilamentNames) private var filamentNames
    /// The spool inventory: the Spool card for a third-party spool (binding is local, nothing is sent).
    @Environment(\.studioSpools) private var spools
    @State private var choosingSpool = false
    @State private var choices: [StudioFilamentChoice]?
    @State private var choiceID: String?
    /// RRGGBBAA; more than one only when the printer takes multi-colour spools.
    @State private var colors: [String] = []
    /// ctype on the wire: 0 gradient, 1 multi-colour, 2 single.
    @State private var colorType = 2
    @State private var editorReady = false
    /// The warnings shown so far (nil: not shown yet). Save goes ahead once they cover every current warning.
    @State private var acknowledgedWarnings: Set<String>?
    @State private var flowSelection: String?
    @State private var flowLoading = false
    @State private var flowError: String?
    @State private var sending: Action?
    @State private var status: Status?
    @State private var pending: Action?
    @State private var confirmationScope: StudioFilamentConfirmationScope?
    @State private var loadRequest: StudioFilamentDestinationRequest?
    /// An accepted command whose effect the printer's report hasn't shown yet.
    @State private var hold: Hold?

    private enum Action: String, Identifiable {
        case save, clear, flow, load, unload, readTag
        var id: String { rawValue }
        var isPhysical: Bool { self == .load || self == .unload || self == .readTag }
    }
    private struct Status {
        enum Tone { case done, waiting, warning, error }
        let text: String
        var tone: Tone = .done
    }
    /// Keeps this sheet's commands off after the printer accepted one, until a
    /// report shows its effect, or ~10 s and then five more reports pass
    /// (Bambu holds a tray for 5 reports), or 30 s pass.
    private struct Hold {
        let id = UUID()
        let action: Action
        /// What the slot should report: tray_info_idx ("" after Clear), first colour, cali_idx.
        var filamentID: String? = nil
        var color: String? = nil
        var caliIndex: Int? = nil
        /// After a partial failure the error stays on screen; the hold only keeps the buttons off.
        var quiet = false
        var late = false
        var reportsSinceLate = 0
    }
    private static let acceptedCommand = "Sent. Progress shows on Device once the printer reports it."
    private static let changing = "The printer is changing filament. Progress shows on the Device page."
    private static let waitingForReport = "Waiting for the printer's report…"
    private static let otherCommand = "Another command is still waiting for the printer. Try again when it finishes."

    private var filamentFixtureCount: String {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] != nil {
            return String(StudioFilamentUIFixture.shared.sent.filter { ["ams_change_filament", "ams_get_rfid"].contains($0["command"] as? String ?? "") }.count)
        }
        #endif
        return ""
    }

    // MARK: Report

    private var snapshot: StudioPrinterSnapshot? { device.snapshot }
    private var tray: StudioPrinterTray? { snapshot?.tray(for: slot) }
    private var isRFID: Bool { tray?.isBrandFilament == true }
    private var extruderID: Int? { snapshot?.extruderID(for: slot) }
    private var side: String { extruderID == 1 ? "left" : "right" }
    private var availableChoices: [StudioFilamentChoice]? {
        choices?.filter { !$0.isUserPreset || snapshot?.supportsUserFilamentPresets == true }
    }
    private var choiceLoadKey: String {
        let nozzles = snapshot?.nozzles.map { "\($0.id.map { String($0) } ?? "-"):\($0.diameter.map { String($0) } ?? "-")" }.joined(separator: ",") ?? ""
        let side = StudioPhoneLaunch.isPhone ? (extruderID.map(String.init) ?? "") : ""
        return (snapshot?.printerModel ?? "") + "|" + (snapshot?.productName ?? "") + "|" + nozzles + "|" + side + "|" +
            String(snapshot?.supportsUserFilamentPresets == true)
    }
    private var choice: StudioFilamentChoice? { choiceID.flatMap { id in availableChoices?.first { $0.filamentID == id } } }
    private var busy: Bool { sending != nil || device.filamentCommandInFlight != nil || hold != nil }
    private var multiColorAllowed: Bool { snapshot?.supportsMultiColorSetting == true }
    private var connectionBlock: String? {
        guard device.canSendControlCommands && snapshot != nil else { return "Connect to the printer to make changes." }
        return device.identityChangeBlock
    }
    /// Why the slot's information can't be edited now (besides the connection).
    private var slotBlock: String? { tray == nil ? "The printer has not reported this slot." : snapshot?.slotEditBlock }
    private var editBlocked: Bool { connectionBlock != nil || slotBlock != nil || busy }
    private var material: String {
        if let material = tray?.material, !material.isEmpty { return material }
        return tray?.isPresent == false ? "Empty" : "Filament not set"
    }
    /// The spool's name as the printer gives it: a tagged spool's own words, else the name of the
    /// filament the slot was set to, with its maker in front when the name does not say it.
    private var filamentName: String {
        if let tray, let named = StudioDeviceFilamentPresentation.slotBrandedName(tray, names: filamentNames) { return named }
        let name = isRFID ? tray?.subBrand : choices?.first(where: { $0.filamentID == tray?.filamentID })?.name
        return name.flatMap { $0.isEmpty ? nil : $0 } ?? material
    }
    /// "Left spool" / "Right spool" for external spools, as on the tile.
    private var slotTitle: String { slot.displayName(externalCount: snapshot?.externalSpools.count ?? 2) }
    private var printingBadge: String? {
        guard let tray, tray.isPresent != false, let snapshot else { return nil }
        let feeding = StudioDevicePresentation.feedingExtruders(snapshot, tray: tray, unitID: slot.isExternal ? nil : String(slot.amsID))
        return StudioDeviceFilamentPresentation.printingBadge(snapshot: snapshot, isCurrent: device.phase == .connected, feeding: feeding)
    }
    private var inNozzle: Bool {
        guard device.phase == .connected, tray?.isPresent != false, let extruderID, let snapshot else { return false }
        return snapshot.loadedSlot(extruderID: extruderID) == slot && snapshot.extruderHasFilament(extruderID)
    }
    /// Bambu sends extruder 0's nozzle diameter for every slot (save_pa_profile_selection).
    private var nozzleDiameter: Double { snapshot?.mountedNozzle(extruderID: 0)?.diameter ?? 0.4 }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    if let connectionBlock { notice(connectionBlock) }
                    if isRFID {
                        actionsCard
                        #if targetEnvironment(simulator)
                        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] != nil,
                           ["filament", "filament-track-switch"].contains(ProcessInfo.processInfo.environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] ?? "") {
                            Text("Synthetic filament command count")
                                .font(.system(size: 8)).foregroundStyle(StudioColor.textMuted)
                                .accessibilityIdentifier("filament.fixture.commandCount")
                                .accessibilityValue(String(StudioFilamentUIFixture.shared.sent.filter {
                                    ["ams_change_filament", "ams_get_rfid"].contains($0["command"] as? String ?? "")
                                }.count)).allowsHitTesting(false)
                        }
                        #endif
                        rfidCard
                        flowCard
                    } else {
                        // A third-party spool opens on its material and colour.
                        // Load/Unload remain available on the Device card itself.
                        editorCard
                        spoolCard
                        flowCard
                        actionsCard
                    }
                }
                .padding(StudioSpace.x20)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("filament.slot.sheet")
            }
            // The calm sheet look (surface ground, raised groups with their headers above).
            .studioFormSheet()
            .navigationDestination(isPresented: $choosingSpool) {
                if let spools, let printer = printerSHA256 {
                    StudioSpoolPicker(inventory: spools, device: device, slot: slot, printerSHA256: printer,
                                      filamentChoices: { await filamentChoices() }) { choosingSpool = false }
                }
            }
            .navigationTitle(slotTitle + " · " + material)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // A picked preset or colour is never thrown away by "Done":
                // while it differs from the slot, the bar offers Cancel and Save.
                if editorChanged {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("filament.slot.close")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(saveLabel == "Save anyway" ? "Save anyway" : "Save") { save() }
                            .disabled(choice == nil || colors.isEmpty || prohibited || editBlocked)
                            .keyboardShortcut(.defaultAction)
                            .accessibilityIdentifier("filament.slot.toolbarSave")
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("filament.slot.close")
                    }
                }
            }
            .interactiveDismissDisabled(editorChanged)
            .safeAreaInset(edge: .bottom) { footer }
            .alert(pending.map { alertTitle($0) } ?? "",
                   isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                   presenting: pending) { action in
                Button(confirmLabel(action), role: action == .clear ? .destructive : nil) { confirm(action) }
                    .accessibilityIdentifier("filament.confirm." + action.rawValue)
                Button("Cancel", role: .cancel) {}
            } message: { action in
                Text(alertMessage(action)).accessibilityIdentifier("filament.confirm.message")
                    .accessibilityValue(filamentFixtureCount)
            }
        }
        .tint(StudioColor.textPrimary)
        .presentationBackground(StudioColor.surface)
        .presentationSizing(.form)
        .frame(idealWidth: 620, idealHeight: 760)
        .onAppear { prepareEditor() }
        .onChange(of: device.activitySessionID) { _, _ in
            if pending?.isPhysical == true { pending = nil }
            confirmationScope = nil; loadRequest = nil
        }
        .onChange(of: device.phase) { _, phase in
            if phase != .connected {
                if pending?.isPhysical == true { pending = nil }
                confirmationScope = nil; loadRequest = nil
            }
        }
        .task(id: choiceLoadKey) {
            choices = nil
            await loadChoices()
        }
        .task(id: flowRefreshKey) { await refreshFlow(force: false) }
        .task(id: hold?.id) { await runHoldClock() }
        // After the report is fully applied, as the onChange it replaces ran.
        .onReceive(device.statusReports.receive(on: DispatchQueue.main)) { _ in reportArrived() }
        .sheet(item: $loadRequest) { request in
            StudioFilamentDestinationSheet(device: device, request: request) {
                startHold(Hold(action: .load))
                status = Status(text: Self.acceptedCommand, tone: .waiting)
            }
        }
    }

    // MARK: Header

    private var header: some View {
        let reported = SlotColor.trayColors(tray)
        return HStack(spacing: 16) {
            Group {
                if tray?.isPresent == false || reported.isEmpty {
                    Circle().strokeBorder(StudioColor.swatchEdge, style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                } else {
                    SpoolDisc(colors: reported, type: tray?.colorType == 0 ? 0 : 1)
                }
            }
            .frame(width: 56, height: 56)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(slotTitle).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                Text(materialLine).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                if let remaining = remainingLine {
                    Text(remaining).font(.caption).monospacedDigit().foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("filament.slot.remaining")
                }
                if isRFID || tray?.isReading == true || inNozzle || printingBadge != nil {
                    HStack(spacing: 6) {
                        if isRFID { badge("Bambu Lab RFID", systemImage: "wave.3.right") }
                        if tray?.isReading == true {
                            HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("Reading tag…") }
                                .font(.caption2.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
                        }
                        if let printingBadge {
                            badge(printingBadge, systemImage: "printer.fill")
                        } else if inNozzle {
                            badge("In the \(side) nozzle", systemImage: "arrow.down.to.line")
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, StudioSpace.x4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// The printer's own figure, in the cells' words ("≈82% remaining", "640 g remaining"). A spool
    /// Studio counts shows its amount once, in the Spool card below, where it is typed.
    private var remainingLine: String? {
        guard !slot.isExternal, let tray else { return nil }
        return StudioDevicePresentation.remainingFilament(tray) ?? (isRFID && tray.isPresent == true ? "Remaining not reported" : nil)
    }

    private var printerSHA256: String? {
        guard let serial = device.endpoint?.serial, !serial.isEmpty else { return nil }
        return StudioRemotePrintPolicy.printerSerialSHA256(serial)
    }

    // MARK: Spool (third-party spools; the inventory, local only)

    /// Which spool is in this slot and how much is left: Studio counts what the printer can't measure.
    @ViewBuilder private var spoolCard: some View {
        if let spools, let tray, tray.isPresent != false, !(tray.material ?? "").isEmpty {
            card("Spool") {
                StudioSpoolCardRows(inventory: spools, slot: slot, printerSHA256: printerSHA256, tray: tray) { choosingSpool = true }
            }
        }
    }

    private var materialLine: String {
        guard let tray else { return "Not reported" }
        if tray.isPresent == false, (tray.material ?? "").isEmpty { return "Empty" }
        guard let type = tray.material, !type.isEmpty else { return "Filament not set" }
        return filamentName == type ? type : filamentName + " · " + type
    }

    private func badge(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption2.weight(.semibold)).foregroundStyle(StudioColor.textPrimary)
            .padding(.horizontal, StudioSpace.x8).padding(.vertical, StudioSpace.x2)
            .background(StudioColor.control, in: Capsule())
    }

    // MARK: RFID spool (read-only)

    private var rfidCard: some View {
        card("Filament") {
            infoRow("Filament", filamentName)
            Divider()
            infoRow("Type", material)
            Divider()
            HStack(spacing: 10) {
                Text("Color")
                Spacer(minLength: 12)
                let reported = SlotColor.trayColors(tray)
                if !reported.isEmpty {
                    SpoolDisc(colors: reported, type: tray?.colorType == 0 ? 0 : 1).frame(width: 22, height: 22)
                }
                Text(SlotColor.summary(reported, type: tray?.colorType ?? 1)).foregroundStyle(StudioColor.textSecondary)
            }
            .font(.subheadline).frame(minHeight: 36)
            .accessibilityElement(children: .combine)
            Divider()
            infoRow("Nozzle temperature", reportedRange ?? "Not reported")
            if let spools, let tray, let spool = spools.noteSpool(on: slot, printerSHA256: printerSHA256, tray: tray) {
                Divider()
                StudioSpoolNoteField(inventory: spools, spoolID: spool.id)
            }
            Text("Bambu Lab spools set themselves up from their RFID tag, so their type and color can't be changed here.")
                .font(.caption).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Third-party spool or empty slot (editor)

    private var editorCard: some View {
        card("Filament") {
            NavigationLink {
                FilamentPicker(choices: availableChoices ?? [], selectedID: choiceID) { pick($0) }
            } label: {
                HStack(spacing: 10) {
                    Text("Preset").foregroundStyle(StudioColor.textPrimary)
                    Spacer(minLength: 12)
                    if choices == nil {
                        ProgressView().controlSize(.small)
                        Text("Loading filaments…").foregroundStyle(StudioColor.textSecondary)
                    } else {
                        Text(presetTitle).foregroundStyle(choice == nil && substitute == nil ? StudioColor.textSecondary : StudioColor.textPrimary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
                }
                .font(.subheadline)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(availableChoices?.isEmpty != false || editBlocked)
            .accessibilityIdentifier("filament.slot.preset")
            Text(StudioPhoneLaunch.isPhone
                 ? "For a third-party spool, choose its brand or a matching Generic material."
                 : "For a third-party spool, choose its brand or a matching Generic material. A profile based on a Generic material uses that material on the printer; its custom name stays in Project filaments.")
                .font(.caption).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("filament.slot.custom-guidance")
            Divider()
            infoRow("Nozzle temperature", choice.map { "\($0.temperatureMin)–\($0.temperatureMax) °C" } ?? reportedRange ?? "—")
            Divider()
            colorEditor
            findingsView
            if connectionBlock == nil, let slotBlock { notice(slotBlock) }
            if choices != nil, choice == nil, slotBlock == nil {
                if let note = substitute?.note {
                    Text(note).font(.caption).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("filament.slot.substitute")
                } else {
                    Text("You need to select the material type and color first.")
                        .font(.caption).foregroundStyle(StudioColor.textSecondary)
                }
            }
            if snapshot?.caliVersion != nil, choice != nil {
                // Save sends this K choice too, as Bambu's Confirm does.
                Text("Flow dynamics: " + selectedFlowText)
                    .font(.caption).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("filament.slot.saveFlow")
            }
            HStack(spacing: 12) {
                Button(role: .destructive) { pending = .clear } label: {
                    Text("Clear").foregroundStyle(editBlocked ? StudioColor.textSecondary.opacity(0.45) : StudioColor.dangerText)
                }
                .buttonStyle(.studioSecondary)
                .disabled(editBlocked)
                .accessibilityIdentifier("filament.slot.clear")
                Spacer()
                Button(saveLabel) { save() }
                    .buttonStyle(.studioPrimary)
                    .disabled(choice == nil || colors.isEmpty || prohibited || editBlocked)
                    .accessibilityIdentifier("filament.slot.save")
            }
            .padding(.top, 4)
        }
    }

    /// The preset Studio uses for this spool when its own isn't in the list
    /// (desktop sync_ams_list: Generic <type>). Shown only; never saved.
    private var substitute: StudioFilamentMatch<StudioFilamentChoice>? {
        guard !isRFID, choice == nil, let tray, let choices, !choices.isEmpty else { return nil }
        return StudioFilamentMatcher.resolve(filamentID: tray.filamentID ?? "", presetID: tray.presetID ?? "",
                                             reportedType: tray.material ?? "", presets: choices)
    }

    private var presetTitle: String {
        if let choice { return choice.name }
        if choices?.isEmpty == true { return "No presets available" }
        if let substitute { return substitute.preset.name }
        if let id = tray?.filamentID, !id.isEmpty { return (tray?.material ?? id) + " (not in the list)" }
        return "Choose…"
    }

    private var reportedRange: String? {
        guard let low = tray?.nozzleTempMin, let high = tray?.nozzleTempMax, high > 0 else { return nil }
        return "\(low)–\(high) °C"
    }

    private var colorEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("Color")
                Spacer(minLength: 12)
                if colors.isEmpty {
                    Text("Choose a color").foregroundStyle(StudioColor.textSecondary)
                } else {
                    SpoolDisc(colors: colors, type: colorType).frame(width: 24, height: 24).accessibilityHidden(true)
                    Text(SlotColor.summary(colors, type: colorType)).foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                }
                ColorPicker("Custom color", selection: customColor, supportsOpacity: false)
                    .labelsHidden()
                    .accessibilityLabel("Custom color")
                    .accessibilityIdentifier("filament.slot.color.custom")
            }
            .font(.subheadline)
            .frame(minHeight: 44)
            if !amsSwatches.isEmpty { swatches("In your AMS", amsSwatches, prefix: "filament.slot.color.ams.") }
            swatches(choice?.colors.isEmpty == false ? "Preset colors" : "Colors", presetSwatches, prefix: "filament.slot.color.")
        }
        .disabled(editBlocked)
    }

    /// Colours of the other slots; multi-colour spools stay whole when the printer takes them.
    private var amsSwatches: [Swatch] {
        guard let snapshot else { return [] }
        var trays: [StudioPrinterTray] = []
        for unit in snapshot.ams { trays += unit.trays.filter { StudioFilamentSlot(unit: unit, tray: $0) != slot } }
        trays += snapshot.externalSpools.filter { StudioFilamentSlot(external: $0) != slot }
        var seen = Set<String>()
        return trays.filter { $0.isPresent != false }.compactMap { tray -> Swatch? in
            let reported = SlotColor.trayColors(tray)
            guard let first = reported.first else { return nil }
            return multiColorAllowed && reported.count > 1
                ? Swatch(colors: reported, type: tray.colorType == 0 ? 0 : 1) : Swatch(colors: [first], type: 2)
        }.filter { seen.insert($0.id).inserted }
    }

    /// The chosen preset's own colours, else Bambu's 24 defaults.
    private var presetSwatches: [Swatch] {
        let source = choice.flatMap { $0.colors.isEmpty ? nil : $0.colors } ?? StudioFilamentPalette.defaults
        var seen = Set<String>()
        return source.compactMap { SlotColor.normalized($0) }.filter { seen.insert($0).inserted }.map { Swatch(colors: [$0], type: 2) }
    }

    private func swatches(_ title: String, _ items: [Swatch], prefix: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(StudioColor.textSecondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 44, maximum: 44), spacing: 2)], alignment: .leading, spacing: 2) {
                ForEach(items) { swatch in
                    let selected = swatch.colors == colors
                    Button { select(swatch) } label: {
                        SpoolDisc(colors: swatch.colors, type: swatch.type)
                            .frame(width: 30, height: 30)
                            .padding(4)
                            // Spool colours stay round; the chosen one gets a neutral ring.
                            .overlay(Circle().strokeBorder(selected ? StudioColor.textPrimary : Color.clear, lineWidth: 2))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(swatch.label)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier(prefix + swatch.id)
                }
            }
        }
    }

    private var customColor: Binding<Color> {
        Binding(get: { SlotColor.color(colors.first) }, set: { value in
            guard let hex = SlotColor.hex(value) else { return }
            colors = [hex]; colorType = 2; status = nil
        })
    }

    /// Bambu's checks before saving (blacklist, per-extruder printability, hotend warnings).
    private var findings: [StudioFilamentRules.Finding] {
        guard let choice, let snapshot else { return [] }
        return StudioFilamentRules.check(choice, slot: slot, snapshot: snapshot)
    }
    private var prohibited: Bool { findings.contains { $0.prohibited } }
    private var warnings: Set<String> { Set(findings.filter { !$0.prohibited }.map(\.text)) }
    private var saveLabel: String {
        let warnings = self.warnings
        return !warnings.isEmpty && warnings.isSubset(of: acknowledgedWarnings ?? []) ? "Save anyway" : "Save to printer"
    }

    @ViewBuilder private var findingsView: some View {
        ForEach(findings.filter { $0.prohibited }, id: \.text) { finding in
            Label(finding.text, systemImage: "xmark.octagon.fill")
                .font(.subheadline).foregroundStyle(StudioColor.dangerText)
                .fixedSize(horizontal: false, vertical: true)
        }
        if acknowledgedWarnings != nil {
            ForEach(findings.filter { !$0.prohibited }, id: \.text) { finding in
                notice(finding.text)
            }
        }
    }

    // MARK: Flow dynamics (K)

    /// The filament the K profiles belong to: the editor's choice, else the slot's.
    private var flowFilamentID: String { choice?.filamentID ?? tray?.filamentID ?? "" }
    private var filamentUnsaved: Bool { !isRFID && choiceID != nil && choiceID != tray?.filamentID }

    /// Bambu's PaHistoryFilter for the slot's hotend: same filament, extruder,
    /// nozzle diameter and (when known) nozzle flow. Without a known nozzle
    /// diameter or filament only Default is offered.
    private func historyRows(for filamentID: String) -> [StudioFlowProfile] {
        guard !filamentID.isEmpty, let extruder = extruderID,
              let nozzle = snapshot?.mountedNozzle(extruderID: extruder), let diameter = nozzle.diameter else { return [] }
        let flow = nozzle.flowName
        return device.flowProfiles.filter {
            $0.filamentID == filamentID && $0.extruderID == extruder && abs($0.diameter - diameter) < 0.001
                && (flow == nil || $0.flowName == flow)
        }
        .sorted { ($0.nozzlePosition, $0.caliIndex) < ($1.nozzlePosition, $1.caliIndex) }
    }
    private var flowRows: [StudioFlowProfile] { historyRows(for: flowFilamentID) }

    /// The slot's reported K choice; "current" when it isn't one of the rows offered.
    private var currentFlowTag: String {
        guard let index = tray?.caliIndex, index >= 0 else { return "default" }
        if filamentUnsaved { return "current" }
        return flowRows.first { $0.caliIndex == index }?.id ?? "current"
    }
    private var selectedFlowTag: String {
        if let flowSelection, flowSelection == "default" || flowRows.contains(where: { $0.id == flowSelection }) {
            return flowSelection
        }
        // A new filament never inherits the old filament's profile.
        return filamentUnsaved ? "default" : currentFlowTag
    }
    private var currentFlowText: String {
        guard let index = tray?.caliIndex, index >= 0 else { return "Default" }
        let id = tray?.filamentID ?? ""
        let extruder = extruderID
        let row = historyRows(for: id).first(where: { $0.caliIndex == index })
            ?? device.flowProfiles.first(where: { $0.caliIndex == index && $0.filamentID == id && (extruder == nil || $0.extruderID == extruder) })
        return row.map(flowText) ?? "Profile \(index)"
    }
    private var selectedFlowText: String {
        switch selectedFlowTag {
        case "default": return "Default"
        case "current": return currentFlowText
        case let tag: return flowRows.first(where: { $0.id == tag }).map(flowText) ?? "Default"
        }
    }
    private func flowText(_ profile: StudioFlowProfile) -> String {
        var parts = [profile.label, "K " + String(format: "%.3f", profile.k), String(format: "%g mm", profile.diameter)]
        if let flow = profile.flowName { parts.append(flow) }
        return parts.joined(separator: " · ")
    }

    /// AMSMaterialsSetting's "nozzle flow is not set" warning (F22). It doesn't block anything.
    private var nozzleNotice: String? {
        guard let snapshot, snapshot.nozzleFlowUnset(for: slot) else { return nil }
        return "The nozzle type of the \(side) hotend isn't known, so flow dynamics can't be matched. Check the hotend on the printer."
    }
    private var nozzleSizeUnknown: Bool {
        guard let extruderID, let snapshot else { return false }
        return snapshot.mountedNozzle(extruderID: extruderID)?.diameter == nil
    }
    private var flowPickerBlocked: Bool { connectionBlock != nil || snapshot?.slotEditBlock != nil || busy }
    private var applyBlocked: Bool {
        flowPickerBlocked || filamentUnsaved || selectedFlowTag == currentFlowTag || selectedFlowTag == "current"
    }

    private var flowCard: some View {
        card("Flow dynamics (K)") {
            if flowFilamentID.isEmpty {
                Text("Set this slot's filament first.").font(.subheadline).foregroundStyle(StudioColor.textSecondary)
            } else {
                // The calm menu row: label left, value and chevron flush right.
                StudioMenuValue("Profile", selection: Binding(get: { selectedFlowTag },
                                                              set: { flowSelection = $0; status = nil }),
                                options: [(value: "default", label: "Default")]
                                    + (!filamentUnsaved && currentFlowTag == "current" ? [(value: "current", label: currentFlowText)] : [])
                                    + flowRows.map { (value: $0.id, label: flowText($0)) },
                                identifier: "filament.slot.flowProfile")
                    .disabled(flowPickerBlocked)
                Text("In use: " + currentFlowText).font(.caption).foregroundStyle(StudioColor.textSecondary)
                if nozzleNotice == nil, nozzleSizeUnknown {
                    Text("Only Default can be chosen until the printer reports the \(side) hotend's nozzle size.")
                        .font(.caption).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if flowLoading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading the printer's flow dynamics history…")
                    }
                    .font(.caption).foregroundStyle(StudioColor.textSecondary)
                }
                if let flowError {
                    HStack(spacing: 10) {
                        Label(flowError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(StudioColor.warning)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("Try again") { Task { await refreshFlow(force: true) } }
                            .buttonStyle(.studioQuiet)
                            .disabled(busy || connectionBlock != nil)
                    }
                    .font(.caption)
                }
                if connectionBlock == nil, let block = snapshot?.slotEditBlock { notice(block) }
                if filamentUnsaved {
                    Text(snapshot?.caliVersion != nil ? "This choice is sent when you save the filament."
                                                      : "Save the new filament to the printer first.")
                        .font(.caption).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Apply") { applyFlow() }
                        .buttonStyle(.studioSecondary)
                        .disabled(applyBlocked)
                        .accessibilityIdentifier("filament.slot.flowApply")
                }
            }
            if let nozzleNotice { notice(nozzleNotice) }
        }
    }

    // MARK: Load, unload, read tag
    // As in Bambu Studio's AMS panel these start on the tap; the card below
    // shows the printer's progress. Only clearing the slot's info asks first.

    private var sharedActionBlock: String? {
        var blocks: [String?] = []
        if extruderID != nil || snapshot?.hasFilamentTrackSwitch == true {
            blocks += [snapshot?.loadBlock(for: slot), snapshot?.unloadBlock(for: slot)]
        }
        if !slot.isExternal { blocks.append(snapshot?.rfidBlock(for: slot)) }
        if StudioPhoneLaunch.isPhone {
            let reasons = blocks.compactMap { $0 }
            return reasons.first { reason in reasons.filter { $0 == reason }.count > 1 }
        }
        guard blocks.count > 1, blocks.allSatisfy({ $0 != nil }),
              Set(blocks.compactMap { $0 }).count == 1 else { return nil }
        return blocks.first ?? nil
    }

    @ViewBuilder private var actionsCard: some View {
        if extruderID != nil || !slot.isExternal {
            card("Spool actions") {
                if let sharedActionBlock {
                    Text(sharedActionBlock).font(.caption)
                        .foregroundStyle(StudioPhoneLaunch.isPhone ? StudioColor.warning : StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("filament.slot.actionsUnavailable")
                }
                if extruderID != nil || snapshot?.hasFilamentTrackSwitch == true {
                    actionRow(snapshot?.hasFilamentTrackSwitch == true ? "Choose a nozzle to load" : "Load into the \(side) nozzle", block: snapshot?.loadBlock(for: slot),
                              detail: "Heats the nozzle and feeds this filament into it.", button: "Load",
                              id: "filament.slot.load") {
                        if snapshot?.hasFilamentTrackSwitch == true { confirm(.load) } else { requestPhysical(.load) }
                    }
                    Divider()
                    actionRow(extruderID == nil ? "Unload filament" : "Unload from the \(side) nozzle", block: snapshot?.unloadBlock(for: slot),
                              detail: "Heats the nozzle, cuts the filament and pulls it back.", button: "Unload",
                              id: "filament.slot.unload") { requestPhysical(.unload) }
                }
                if !slot.isExternal {
                    if extruderID != nil { Divider() }
                    actionRow("Read RFID tag", block: snapshot?.rfidBlock(for: slot),
                              detail: "The AMS rolls the spool to read its tag.", button: "Read tag",
                              id: "filament.slot.readTag") { requestPhysical(.readTag) }
                }
            }
        }
    }

    private func actionRow(_ title: String, block: String?, detail: String, button: String, id: String,
                           action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                if !StudioPhoneLaunch.isPhone || block == nil || block != sharedActionBlock {
                    Text(block == sharedActionBlock ? detail : (block ?? detail)).font(.caption)
                        .foregroundStyle(block == nil || block == sharedActionBlock ? StudioColor.textSecondary : StudioColor.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            Button(button, action: action)
                .buttonStyle(.studioSecondary)
                .disabled(block != nil || connectionBlock != nil || busy)
                .accessibilityHint(StudioPhoneLaunch.isPhone ? (block ?? detail) : "")
                .accessibilityIdentifier(id)
        }
    }

    /// Midpoints of the loaded and target spools' ranges, -1 when unknown.
    private var loadTemperatures: (current: Int, target: Int) {
        func midpoint(_ tray: StudioPrinterTray?) -> Int? {
            guard let low = tray?.nozzleTempMin, let high = tray?.nozzleTempMax, low > 0, high >= low else { return nil }
            return (low + high) / 2
        }
        let preset = choice.flatMap { $0.filamentID == tray?.filamentID ? $0.temperatureMidpoint : nil }
        let loaded = extruderID.flatMap { snapshot?.loadedSlot(extruderID: $0) }.flatMap { snapshot?.tray(for: $0) }
        return (midpoint(loaded) ?? -1, midpoint(tray) ?? preset ?? -1)
    }

    private var loadMessage: String {
        let target = loadTemperatures.target
        let heat = target > 0 ? "heats the nozzle to about \(target) °C" : "heats the nozzle"
        let lead = "Load \(filamentName) from \(slotTitle) into the \(side) nozzle? The printer \(heat), "
        if slot.isExternal { return lead + "then feeds and purges the new filament. Follow any prompts on the printer's screen." }
        let full = extruderID.map { snapshot?.extruderHasFilament($0) == true } ?? false
        return lead + (full ? "cuts and pulls back the filament that is in it now, then pushes and purges the new filament."
                            : "then pushes and purges the new filament.")
    }

    // MARK: Confirmations

    private func alertTitle(_ action: Action) -> String {
        switch action {
        case .load: return "Load filament?"
        case .unload: return "Unload filament?"
        case .readTag: return "Read the RFID tag?"
        case .clear: return "Clear this slot's filament information?"
        case .save, .flow: return ""
        }
    }

    private func alertMessage(_ action: Action) -> String {
        let kind: StudioFilamentConfirmation.Kind
        switch action {
        case .load: kind = .load
        case .unload: kind = .unload
        case .readTag: kind = .readTag
        case .clear: return "The printer forgets this slot's type, color and temperatures, and its flow dynamics go back to Default."
        case .save, .flow: return ""
        }
        return StudioFilamentConfirmation(kind: kind, slot: slotTitle, nozzle: extruderID.map { $0 == 1 ? "left" : "right" }).message
    }

    private func confirmLabel(_ action: Action) -> String {
        switch action {
        case .load: return "Load"
        case .unload: return "Unload"
        case .readTag: return "Read tag"
        case .clear: return "Clear"
        case .save, .flow: return "OK"
        }
    }

    // MARK: Sending

    private func requestPhysical(_ action: Action) {
        guard let scope = StudioFilamentConfirmationScope.capture(slot: slot, device: device) else { return }
        confirmationScope = scope
        pending = action
    }

    private func confirm(_ action: Action) {
        let scopeForSend = confirmationScope
        if action.isPhysical && !(action == .load && snapshot?.hasFilamentTrackSwitch == true) {
            guard let scope = confirmationScope, !busy,
                  StudioFilamentConfirmationScope.capture(slot: slot, device: device) == scope else {
                confirmationScope = nil
                status = Status(text: "The printer or filament grouping changed. Try again.", tone: .error); return
            }
            confirmationScope = nil
        }
        // An action is never dropped without saying so.
        guard let snapshot else {
            status = Status(text: connectionBlock ?? "The printer hasn't reported its status.", tone: .error)
            return
        }
        switch action {
        case .load:
            if let block = snapshot.loadBlock(for: slot) { status = Status(text: block, tone: .error); return }
            if snapshot.hasFilamentTrackSwitch {
                loadRequest = .init(slot: slot, device: device)
                return
            }
            Task {
                let accepted = await perform(.load, expectedScope: scopeForSend, build: {
                    let temperatures = loadTemperatures
                    return [StudioFilamentCommand.load(slot, currentTemperature: temperatures.current, targetTemperature: temperatures.target)]
                })
                // The filament-change card on the Device page shows the progress.
                if accepted > 0 { startHold(Hold(action: .load)); dismiss() }
            }
        case .unload:
            if let block = snapshot.unloadBlock(for: slot) { status = Status(text: block, tone: .error); return }
            Task {
                let accepted = await perform(.unload, expectedScope: scopeForSend, build: {
                    guard let current = device.snapshot else { throw StudioFilamentQuickActions.QuickActionBlock(text: "Wait for current printer status.") }
                    return [try StudioFilamentQuickActions.fields(.unload, slot: slot, snapshot: current).get()]
                })
                if accepted > 0 { startHold(Hold(action: .unload)); dismiss() }
            }
        case .readTag:
            if let block = snapshot.rfidBlock(for: slot) { status = Status(text: block, tone: .error); return }
            Task {
                let accepted = await perform(.readTag, expectedScope: scopeForSend, build: { [StudioFilamentCommand.readRFID(slot)] })
                if accepted > 0 { startHold(Hold(action: .readTag)) }
            }
        case .clear:
            let filamentID = tray?.filamentID ?? "", diameter = nozzleDiameter
            Task {
                // AMSMaterialsSetting::on_select_reset: clear the slot, then reset its K to Default.
                let accepted = await perform(.clear, partial: "The printer cleared the slot, but its flow dynamics weren't reset.", build: {
                    [StudioFilamentCommand.resetSlot(slot),
                     StudioFilamentCommand.selectFlowProfile(slot, caliIndex: -1, filamentID: filamentID, nozzleDiameter: diameter)]
                })
                guard accepted > 0 else { return }
                choiceID = nil; colors = []; colorType = 2; flowSelection = nil; acknowledgedWarnings = nil
                startHold(Hold(action: .clear, filamentID: "", caliIndex: accepted > 1 ? -1 : nil, quiet: accepted < 2))
            }
        case .save, .flow: break
        }
    }

    /// What Save sends as the K choice (save_pa_profile_selection): the row, or Default (-1) for the new filament.
    private func flowChoice(for choice: StudioFilamentChoice) -> (caliIndex: Int, filamentID: String) {
        switch selectedFlowTag {
        case "default": return (-1, choice.filamentID)
        // The filament is unchanged and the printer's profile isn't one of the rows: keep it.
        case "current": return (tray?.caliIndex ?? -1, choice.filamentID)
        case let tag:
            guard let row = flowRows.first(where: { $0.id == tag }) else { return (-1, choice.filamentID) }
            return (row.caliIndex, row.filamentID)
        }
    }

    private func save() {
        guard let choice, let snapshot, !prohibited else { return }
        // Warnings don't block, but they must be seen: the next tap ("Save anyway") saves.
        let warnings = self.warnings
        guard warnings.isSubset(of: acknowledgedWarnings ?? []) else { acknowledgedWarnings = warnings; return }
        let multi = multiColorAllowed
        let sent = multi ? colors : Array(colors.prefix(1))
        let ctype = sent.count > 1 ? colorType : 2
        // tray_type is what Bambu sends (PLA-S for support filaments), not the display type.
        let trayType = choice.trayType.isEmpty ? choice.type : choice.trayType
        // AMSMaterialsSetting::on_select_ok sends the K choice right after the filament.
        let flow: (caliIndex: Int, filamentID: String)? = snapshot.caliVersion != nil ? flowChoice(for: choice) : nil
        let diameter = nozzleDiameter
        let expected = flow == nil ? 1 : 2
        Task {
            let accepted = await perform(.save, partial: "The printer accepted the filament, but not the flow dynamics choice.", build: {
                let setting = try StudioFilamentCommand.setSlot(slot, filamentID: choice.filamentID, settingID: choice.settingID,
                    type: trayType, color: sent.first ?? "", colors: sent, colorType: ctype,
                    temperatureMin: choice.temperatureMin, temperatureMax: choice.temperatureMax, multiColor: multi)
                guard let flow else { return [setting] }
                return [setting, StudioFilamentCommand.selectFlowProfile(slot, caliIndex: flow.caliIndex,
                                                                         filamentID: flow.filamentID, nozzleDiameter: diameter)]
            })
            guard accepted > 0 else { return }
            acknowledgedWarnings = nil
            startHold(Hold(action: .save, filamentID: choice.filamentID, color: sent.first,
                           caliIndex: accepted == expected ? flow?.caliIndex : nil, quiet: accepted < expected))
        }
    }

    private func applyFlow() {
        let row = flowRows.first { $0.id == selectedFlowTag }
        let caliIndex = row?.caliIndex ?? -1, filamentID = row?.filamentID ?? flowFilamentID, diameter = nozzleDiameter
        Task {
            let accepted = await perform(.flow, build: {
                [StudioFilamentCommand.selectFlowProfile(slot, caliIndex: caliIndex, filamentID: filamentID, nozzleDiameter: diameter)]
            })
            if accepted > 0 { startHold(Hold(action: .flow, caliIndex: caliIndex)) }
        }
    }

    /// Sends the commands in order, stopping at the first refusal. Never
    /// retried or queued. Returns how many the printer accepted.
    private func perform(_ action: Action, partial: String = "", expectedScope: StudioFilamentConfirmationScope? = nil,
                         build: () throws -> [[String: Any]]) async -> Int {
        if action.isPhysical {
            guard let expectedScope, StudioFilamentConfirmationScope.capture(slot: slot, device: device) == expectedScope else {
                status = Status(text: "The printer or filament grouping changed. Try again.", tone: .error); return 0
            }
            guard let current = device.snapshot else { return 0 }
            let block: String?
            switch action {
            case .load: block = current.loadBlock(for: slot)
            case .unload: block = current.unloadBlock(for: slot)
            case .readTag: block = current.rfidBlock(for: slot)
            default: block = nil
            }
            if let block { status = Status(text: block, tone: .error); return 0 }
        }
        guard sending == nil, device.filamentCommandInFlight == nil else {
            status = Status(text: Self.otherCommand, tone: .error)
            return 0
        }
        guard hold == nil else {
            status = Status(text: "Waiting for the printer to report the last change…", tone: .warning)
            return 0
        }
        status = nil
        let commands: [[String: Any]]
        do { commands = try build() } catch {
            status = Status(text: error.localizedDescription, tone: .error)
            return 0
        }
        sending = action
        defer { sending = nil }
        var accepted = 0
        do {
            for fields in commands {
                _ = try await device.sendFilamentCommand(fields, expectedSession: expectedScope?.session)
                accepted += 1
            }
        } catch {
            let busyRefusal = (error as? StudioFilamentCommandError).map { $0 == .busy } ?? false
            let text = busyRefusal ? Self.otherCommand : error.localizedDescription
            status = Status(text: accepted > 0 && !partial.isEmpty ? partial + " " + text : text, tone: .error)
        }
        return accepted
    }

    // MARK: Waiting for the report

    private func startHold(_ new: Hold) {
        hold = new
        guard !new.quiet else { return }
        status = new.action.isPhysical ? Status(text: Self.acceptedCommand) : Status(text: Self.waitingForReport, tone: .waiting)
    }

    /// Does the latest report show what the held command asked for?
    private func reflected(_ hold: Hold) -> Bool {
        guard let snapshot else { return false }
        let tray = snapshot.tray(for: slot)
        switch hold.action {
        case .save, .clear, .flow:
            guard let tray else { return false }
            if let id = hold.filamentID, (tray.filamentID ?? "") != id { return false }
            if let color = hold.color, SlotColor.trayColors(tray).first != color { return false }
            if let index = hold.caliIndex, (tray.caliIndex ?? -1) != index { return false }
            return true
        case .load, .unload:
            if snapshot.isChangingFilament { return true }
            guard let extruder = snapshot.extruderID(for: slot) else { return false }
            let loaded = snapshot.loadedSlot(extruderID: extruder) == slot && snapshot.extruderHasFilament(extruder)
            return hold.action == .load ? loaded : !loaded
        case .readTag:
            return tray?.isReading == true
        }
    }

    private func reflectedText(_ action: Action) -> String {
        switch action {
        case .save: return "Saved. The printer's report shows the new filament settings."
        case .clear: return "Cleared. The printer's report shows the slot without filament information."
        case .flow: return "The printer's report shows the new flow dynamics profile."
        case .load, .unload: return snapshot?.isChangingFilament == true ? Self.changing : "The printer's report shows the change."
        case .readTag: return "The AMS is reading the tag."
        }
    }

    private func reportArrived() {
        guard var current = hold else { return }
        if reflected(current) {
            hold = nil
            if !current.quiet { status = Status(text: reflectedText(current.action)) }
            // Saved or cleared as the report shows: close after a moment to read it.
            if current.action == .save || current.action == .clear, !current.quiet {
                Task { try? await Task.sleep(for: .seconds(1.2)); if hold == nil, sending == nil { dismiss() } }
            }
            return
        }
        guard current.late else { return }
        current.reportsSinceLate += 1
        hold = current.reportsSinceLate >= 5 ? nil : current
    }

    /// After ~10 s without the change, say so; after 30 s let go regardless.
    private func runHoldClock() async {
        guard let id = hold?.id else { return }
        try? await Task.sleep(for: .seconds(10))
        guard !Task.isCancelled, var current = hold, current.id == id else { return }
        current.late = true
        hold = current
        if !current.quiet {
            status = Status(text: current.action == .readTag ? "The printer hasn't reported reading the tag yet."
                                                             : "The printer hasn't reported the change yet.", tone: .warning)
        }
        try? await Task.sleep(for: .seconds(20))
        guard !Task.isCancelled, hold?.id == id else { return }
        hold = nil
    }

    // MARK: Flow history

    /// Re-read the K history when cali_version changes, but not while this sheet sends or asks for a confirmation.
    private var flowRefreshKey: String {
        (device.snapshot?.caliVersion.map { String($0) } ?? "-") + (sending == nil && pending == nil ? "|idle" : "|busy")
    }

    private func refreshFlow(force: Bool) async {
        guard !flowLoading, sending == nil, device.canSendControlCommands, let snapshot = device.snapshot else { return }
        if !force {
            guard pending == nil else { return }
            if device.flowProfilesVersion == snapshot.caliVersion,
               snapshot.caliVersion != nil || !device.flowProfiles.isEmpty { return }
        }
        flowLoading = true; flowError = nil
        defer { flowLoading = false }
        do { try await device.refreshFlowProfiles() } catch { flowError = error.localizedDescription }
    }

    // MARK: Editor state

    private func prepareEditor() {
        guard !editorReady else { return }
        editorReady = true
        let initial = StudioFilamentSlotEdit.initialColors(tray: tray, multiColorAllowed: multiColorAllowed)
        colors = initial.colors; colorType = initial.type
    }

    /// A preset or colour picked here that the slot doesn't report yet. A
    /// save the printer accepted counts as done while its report is awaited.
    private var editorChanged: Bool {
        guard editorReady, !isRFID, sending != .save, hold?.action != .save else { return false }
        return StudioFilamentSlotEdit.hasUnsavedChange(tray: tray, choiceID: choiceID, colors: colors, colorType: colorType,
                                                       multiColorAllowed: multiColorAllowed)
    }

    private func loadChoices() async {
        guard choices == nil else { return }
        let load = filamentChoices
        let list = await load()
        guard !Task.isCancelled else { return }
        choices = list
        if choiceID == nil, let id = tray?.filamentID, list.contains(where: { $0.filamentID == id }) { choiceID = id }
    }

    private func pick(_ picked: StudioFilamentChoice) {
        guard picked.filamentID != choiceID else { return }
        choiceID = picked.filamentID; acknowledgedWarnings = nil; status = nil
        if colors.isEmpty { colors = [SlotColor.normalized(picked.colors.first) ?? "FFFFFFFF"]; colorType = 2 }
        // Bambu preselects the history row named like the new preset, else Default.
        // Back on the slot's saved filament, its reported profile stays selected.
        if picked.filamentID == tray?.filamentID {
            flowSelection = nil
        } else {
            flowSelection = historyRows(for: picked.filamentID).first(where: { $0.name == picked.name })?.id ?? "default"
        }
    }

    private func select(_ swatch: Swatch) {
        colors = swatch.colors; colorType = swatch.colors.count > 1 ? swatch.type : 2; status = nil
    }

    // MARK: Pieces

    @ViewBuilder private var footer: some View {
        if device.filamentCommandInFlight != nil || status != nil {
            HStack(spacing: 10) {
                if device.filamentCommandInFlight != nil {
                    ProgressView().controlSize(.small)
                    Text("Waiting for the printer…").foregroundStyle(StudioColor.textSecondary)
                } else if let status {
                    if status.tone == .waiting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: status.tone == .done ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    }
                    Text(status.text).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .font(.subheadline)
            .foregroundStyle(footerColor)
            .padding(.horizontal, StudioSpace.x20).padding(.vertical, StudioSpace.x12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.surface)
            .overlay(alignment: .top) { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("filament.slot.message")
        }
    }

    private var footerColor: Color {
        guard device.filamentCommandInFlight == nil, let status else { return StudioColor.textSecondary }
        switch status.tone {
        case .done: return StudioColor.textPrimary
        case .waiting: return StudioColor.textSecondary
        case .warning: return StudioColor.warning
        case .error: return StudioColor.dangerText
        }
    }

    /// A Form-style group: the header above (StudioFormHeader), the rows on `raised`.
    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            StudioFormHeader(title).padding(.horizontal, StudioSpace.x4)
            VStack(alignment: .leading, spacing: StudioSpace.x12) { content() }
                .padding(StudioSpace.x16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 12)
            Text(value).foregroundStyle(StudioColor.textValue).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
        .frame(minHeight: 36)
        .accessibilityElement(children: .combine)
    }

    private func notice(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline).foregroundStyle(StudioColor.warning)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One palette entry: a single colour, or a whole multi-colour spool.
private struct Swatch: Identifiable, Hashable {
    let colors: [String]
    let type: Int
    var id: String { colors.joined(separator: "-") }
    var label: String { SlotColor.summary(colors, type: type) }
}


/// Searchable preset list: Bambu Lab first, then the other vendors.
/// The searchable, brand-grouped filament list (slot editor and drying sheet).
struct FilamentPicker: View {
    let choices: [StudioFilamentChoice]
    let selectedID: String?
    let select: (StudioFilamentChoice) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private struct Group: Identifiable { let vendor: String; let items: [StudioFilamentChoice]; var id: String { vendor } }

    private var groups: [Group] {
        let text = query.trimmingCharacters(in: .whitespaces)
        let matches = choices.filter { $0.matches(text) }
        let grouped = Dictionary(grouping: matches) { $0.vendor.isEmpty ? "Other" : $0.vendor }
        return grouped.keys.sorted { ($0 == "Bambu Lab" ? 0 : 1, $0) < ($1 == "Bambu Lab" ? 0 : 1, $1) }.map { vendor in
            Group(vendor: vendor, items: (grouped[vendor] ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        }
    }

    var body: some View {
        List {
            if groups.isEmpty {
                Text("No filament matches “\(query)”.").foregroundStyle(StudioColor.textSecondary)
                Text(StudioPhoneLaunch.isPhone
                     ? "Try the material type, such as PLA or PETG, to find a compatible Generic preset."
                     : "Try the material type, such as PLA or PETG, to find a compatible Generic preset. Keep your custom slicing profile in Project filaments.")
                    .font(.caption).foregroundStyle(StudioColor.textSecondary)
            }
            ForEach(groups) { group in
                Section {
                    ForEach(group.items) { item in
                        Button { select(item); dismiss() } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name).foregroundStyle(StudioColor.textPrimary)
                                    Text("\(item.type) · Nozzle \(item.temperatureMin)–\(item.temperatureMax) °C")
                                        .font(.caption).foregroundStyle(StudioColor.textSecondary)
                                    if !item.projectPresetNames.isEmpty {
                                        Text("Project profiles: " + item.projectPresetNames.joined(separator: ", ") + ". Printer uses " + item.name + ".")
                                            .font(.caption).foregroundStyle(StudioColor.textSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer(minLength: 8)
                                if item.filamentID == selectedID {
                                    Image(systemName: "checkmark").foregroundStyle(StudioColor.textPrimary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(item.filamentID == selectedID ? .isSelected : [])
                        .accessibilityIdentifier("filament.slot.preset." + item.filamentID)
                    }
                } header: { StudioFormHeader(group.vendor) }
                .studioFormRow()
            }
        }
        .studioFormSheet()
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search filaments")
        .navigationTitle("Filament")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// RRGGBBAA colour strings as the printer reports and takes them.
/// The slot editor's starting values and whether the owner changed them.
enum StudioFilamentSlotEdit {
    /// The slot's reported colours as the editor starts with them.
    static func initialColors(tray: StudioPrinterTray?, multiColorAllowed: Bool) -> (colors: [String], type: Int) {
        let reported = SlotColor.trayColors(tray)
        let multi = multiColorAllowed && reported.count > 1
        return (multi ? reported : Array(reported.prefix(1)), multi ? (tray?.colorType == 0 ? 0 : 1) : 2)
    }

    /// True when the chosen preset or colour differs from what the slot reports.
    static func hasUnsavedChange(tray: StudioPrinterTray?, choiceID: String?, colors: [String], colorType: Int,
                                 multiColorAllowed: Bool) -> Bool {
        if let choiceID, choiceID != (tray?.filamentID ?? "") { return true }
        let initial = initialColors(tray: tray, multiColorAllowed: multiColorAllowed)
        guard !colors.isEmpty else { return false }
        if colors.map({ SlotColor.normalized($0) ?? $0 }) != initial.colors { return true }
        return colors.count > 1 && colorType != initial.type
    }
}

