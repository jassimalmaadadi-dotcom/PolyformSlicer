import SwiftUI

extension StudioFilamentConfirmationScope {
    @MainActor static func capture(slot: StudioFilamentSlot, device: StudioDeviceStore,
                                   destination: Int? = nil) -> Self? {
        guard device.canSendControlCommands, let serial = device.endpoint?.serial, !serial.isEmpty,
              let snapshot = device.snapshot else { return nil }
        let extruder = destination ?? snapshot.extruderID(for: slot)
        let nozzle = extruder.flatMap { snapshot.mountedNozzle(extruderID: $0) }
        return .init(serial: serial, session: device.activitySessionID, routing: snapshot.trackSwitchRoutingKey,
                     extruder: extruder, nozzleID: nozzle?.id, nozzleDiameter: nozzle?.diameter, nozzleType: nozzle?.type)
    }
}

/// The Device page's "Filament" card (redesign E2): one AMS unit (or the
/// external spools) at a time, its humidity / temperature / drying line,
/// the slot tiles, and Load · Unload · Dry · AMS settings on the panel.
/// Load and Unload send on one tap with the slot sheet's own checks and
/// commands (StudioFilamentQuickActions); progress comes from the printer's
/// reports (StudioFilamentChangeCard), never assumed.
struct StudioDeviceFilamentPanel: View {
    @ObservedObject var device: StudioDeviceStore
    let snapshot: StudioPrinterSnapshot
    let canSyncToProject: Bool
    let syncToProject: () -> Void
    let openSheet: (StudioDeviceView.FilamentSheet) -> Void
    /// The hairline above this section (calm Device sections).
    var divider = true
    /// The stage layout's rack: every unit side by side as a tray of spools.
    var stage = false
    /// One tile of the Device board (owner's pick, 13 Nov 2026): the same spools, checks and
    /// actions as the stage's rack, in one row. A tapped spool's actions open beside it.
    var board = false
    /// The iPhone's Filament section: each unit's spools in a row; a tap opens the spool's sheet.
    var phone = false
    var openDryingAssistant: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.studioFilamentNames) private var filamentNames
    /// The inventory's amounts for this printer's loaded spools: only shown where the printer reports none.
    @Environment(\.studioSpoolAmounts) private var spoolAmounts
    @State private var phoneSourceID: String?
    @State private var showsPhoneSources = false
    @State private var unitID: String?
    @State private var selected: StudioFilamentSlot?
    @State private var status: (text: String, tone: StudioInlineStatus.Tone)?
    @State private var sending = false
    @State private var loadRequest: StudioFilamentDestinationRequest?
    private struct PendingFilament {
        let kind: StudioFilamentConfirmation.Kind
        let slot: StudioFilamentSlot
        let scope: StudioFilamentConfirmationScope
        let prompt: StudioFilamentConfirmation
    }
    @State private var confirmation = StudioFilamentConfirmationGate<PendingFilament>()

    private var filamentFixtureCount: String {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] != nil {
            return String(StudioFilamentUIFixture.shared.sent.filter { ["ams_change_filament", "ams_get_rfid"].contains($0["command"] as? String ?? "") }.count)
        }
        #endif
        return ""
    }
    private static let externalID = "external"

    private var isCurrent: Bool { device.phase == .connected }
    private var canEdit: Bool { isCurrent && device.canSendControlCommands }
    private var mutationBlock: String? { device.identityChangeBlock }

    /// (id, label) per unit in report order, then the external spools.
    private var units: [(id: String, label: String)] {
        var list = snapshot.ams.compactMap { unit in unit.id.map { ($0, StudioDevicePresentation.amsName(unit)) } }
        if snapshot.externalSpoolsReported { list.append((Self.externalID, "External")) }
        return list
    }

    private var currentUnitID: String? {
        let ids = units.map(\.id)
        if let unitID, ids.contains(unitID) { return unitID }
        return ids.first
    }

    var body: some View {
        Group {
        if phone {
            VStack(alignment: .leading, spacing: 0) { phoneRack }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .contain)
        } else if board { boardRack } else if stage { stageRack } else {
        StudioDeviceSection(divider: divider) {
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                if isCurrent, snapshot.isChangingFilament {
                    StudioFilamentChangeCard(device: device, snapshot: snapshot)
                }
                if dynamicTypeSize.isAccessibilitySize {
                    header
                    filamentItems(compact: false)
                    actions(compact: false)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: StudioSpace.x16) {
                            wideUnitColumn.frame(width: 300, alignment: .topLeading)
                            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                                if selected == nil, canEdit, !sending, device.filamentCommandInFlight == nil {
                                    Text("Tap a spool to load or unload it").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                                        .accessibilityIdentifier("device.filaments.chooseHint")
                                }
                                filamentItems(compact: true)
                            }.frame(width: 600, alignment: .leading)
                            actions(compact: true).frame(width: 190, alignment: .topLeading)
                        }
                        VStack(alignment: .leading, spacing: StudioSpace.x12) {
                            header
                            filamentItems(compact: false)
                            actions(compact: false)
                        }
                    }
                }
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
            }
        }
        }
        }
        .accessibilityIdentifier("device.filaments")
        // A filament command that could not be sent is said in the thin bar at the bottom.
        .studioNotice(status?.text, tone: status?.tone ?? .failure, identifier: "device.filaments.status") { status = nil }
        .onChange(of: device.activitySessionID) { _, _ in
            confirmation.cancel(); loadRequest = nil
        }
        .onChange(of: device.phase) { _, phase in
            if phase != .connected { confirmation.cancel(); loadRequest = nil }
        }
        .onChange(of: device.identityChangeBlock) { _, block in
            if block != nil { confirmation.cancel(); loadRequest = nil }
        }
        .alert(confirmation.pending?.prompt.title ?? "", isPresented: Binding(
            get: { confirmation.pending != nil }, set: { if !$0 { confirmation.cancel() } }),
            presenting: confirmation.pending) { pending in
                Button(pending.prompt.button) {
                    confirmation.cancel()
                    let confirmed = pending
                    guard canEdit, mutationBlock == nil, !sending, device.filamentCommandInFlight == nil,
                          let current = device.snapshot,
                          StudioFilamentConfirmationScope.capture(slot: confirmed.slot, device: device) == confirmed.scope else {
                        status = ("The printer or filament grouping changed. Try again.", .failure); return
                    }
                    let block: String?
                    switch confirmed.kind {
                    case .load: block = current.loadBlock(for: confirmed.slot)
                    case .unload: block = current.unloadBlock(for: confirmed.slot)
                    case .readTag: block = current.rfidBlock(for: confirmed.slot)
                    }
                    if let block { status = (block, .failure); return }
                    switch confirmed.kind {
                    case .load: run(.load, confirmed.slot, scope: confirmed.scope)
                    case .unload: run(.unload, confirmed.slot, scope: confirmed.scope)
                    case .readTag: readTag(confirmed.slot, scope: confirmed.scope)
                    }
                }
                .accessibilityIdentifier("filament.confirm." + (pending.kind == .readTag ? "readTag" : pending.kind == .load ? "load" : "unload"))
                Button("Cancel", role: .cancel) { confirmation.cancel() }
            } message: { pending in Text(pending.prompt.message).accessibilityIdentifier("filament.confirm.message")
                .accessibilityValue(filamentFixtureCount) }
        .sheet(item: $loadRequest) { request in
            // Sent: the slot's own state shows the progress.
            StudioFilamentDestinationSheet(device: device, request: request) { status = nil }
        }
    }

    @ViewBuilder private func filamentItems(compact: Bool) -> some View {
        if !snapshot.amsReported && !snapshot.externalSpoolsReported {
            muted("Waiting for the AMS…")
        } else if let id = currentUnitID {
            if id == Self.externalID { external(compact: compact) }
            else if let unit = snapshot.ams.first(where: { $0.id == id }) { ams(unit, compact: compact) }
        } else {
            muted("No AMS units reported.")
        }
    }

    private var wideUnitColumn: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            HStack(spacing: StudioSpace.x8) {
                StudioDeviceSectionTitle("Filament")
                Spacer(minLength: StudioSpace.x8)
                StudioIconButton("Use these filaments in the project", symbol: "arrow.triangle.2.circlepath",
                                 reason: canSyncToProject ? nil : "Nothing to use from this printer report yet.",
                                 identifier: "device.filaments.syncToProject", action: syncToProject)
                    .accessibilityHint("Updates project filaments.")
                StudioIconButton("AMS settings", symbol: "gearshape", reason: canEdit ? mutationBlock : "Connect to the printer to change AMS settings.",
                                 identifier: "device.filaments.amsSettings") { openSheet(.settings) }
            }.frame(minHeight: StudioSize.minimumTarget)
            ScrollView(.horizontal, showsIndicators: false) {
                unitPicker.fixedSize(horizontal: true, vertical: false)
            }
            unitInfo
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack(spacing: StudioSpace.x8) {
                StudioDeviceSectionTitle("Filament")
                // Load and Unload wait for a spool: say so before anyone taps them,
                // on the title's line so the card doesn't grow.
                if selected == nil, canEdit, sending == false, device.filamentCommandInFlight == nil,
                   !dynamicTypeSize.isAccessibilitySize {
                    Text("Tap a spool to load or unload it").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                        .accessibilityIdentifier("device.filaments.chooseHint")
                }
                Spacer(minLength: StudioSpace.x8)
                StudioIconButton("Use these filaments in the project", symbol: "arrow.triangle.2.circlepath",
                                 reason: canSyncToProject ? nil : "Nothing to use from this printer report yet.",
                                 identifier: "device.filaments.syncToProject", action: syncToProject)
                    .accessibilityHint("Updates project filaments.")
                StudioIconButton("AMS settings", symbol: "gearshape",
                                 reason: canEdit ? mutationBlock : "Connect to the printer to change AMS settings.",
                                 identifier: "device.filaments.amsSettings") { openSheet(.settings) }
            }
            .frame(minHeight: StudioSize.minimumTarget)
            if dynamicTypeSize.isAccessibilitySize {
                unitPicker
                unitInfo
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: StudioSpace.x12) {
                        unitPicker.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: StudioSpace.x8)
                        unitInfo.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: StudioSpace.x8) { unitPicker; unitInfo }
                }
            }
        }
    }

    @ViewBuilder private var unitPicker: some View {
        if units.count > 1 {
            StudioSegmented("Filament unit", selection: Binding(
                get: { currentUnitID ?? "" },
                set: { unitID = $0; selected = nil }),
                options: units.map { ($0.id, $0.label) }, height: StudioSize.minimumTarget,
                identifierPrefix: "device.filaments.unit")
        } else if let unit = units.first {
            Text(unit.label).studioFont(.footnote, weight: .semibold)
        }
    }

    @ViewBuilder private var unitInfo: some View {
        if let id = currentUnitID, let unit = snapshot.ams.first(where: { $0.id == id }) {
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                unitReadings(unit)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(StudioDeviceFilamentPresentation.unitInfo(unit, snapshot: snapshot))
                    .accessibilityIdentifier("device.ams.info." + id)
                // Older/read-only AMS units can report drying without supporting
                // the drying sheet. Keep their report visible without a new action.
                if dryingUnitID(unit) == nil,
                   let drying = StudioDevicePresentation.ReportContext(phase: device.phase).dryingStatus(unit) {
                    Label(drying, systemImage: "sun.max").studioFont(.footnote)
                        .foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("device.ams.drying")
                }
            }
        } else if currentUnitID == Self.externalID {
            Text("External spools").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("device.ams.info." + Self.externalID)
        }
    }

    /// Separate the reported readings visually while keeping the same full
    /// description for assistive technology. Missing values remain absent.
    private func unitReadings(_ unit: StudioPrinterAMS) -> some View {
        let extruder = snapshot.extruders.first { $0.id == unit.boundExtruderID }
            .flatMap { $0.side == nil ? nil : $0 }
        @ViewBuilder func readings() -> some View {
            if let humidity = unit.humidityPercent {
                Label(StudioDevicePresentation.number(humidity) + "%", systemImage: "humidity")
            }
            if let temperature = unit.temperature {
                Label(StudioDevicePresentation.number(temperature) + " °C", systemImage: "thermometer")
            }
            if let extruder {
                Label("Feeds " + StudioDevicePresentation.extruderName(extruder), systemImage: "arrow.triangle.branch")
            }
            if unit.humidityPercent == nil && unit.temperature == nil && extruder == nil {
                Text("Unit details not reported")
            }
        }
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: StudioSpace.x8) { readings() }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: StudioSpace.x16) { readings() }
                    VStack(alignment: .leading, spacing: StudioSpace.x8) { readings() }
                }
            }
        }
        .studioFont(.footnote)
        .foregroundStyle(StudioColor.textSecondary)
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Stage look

    /// Every unit side by side as a tray of spools seen from the side (owner's
    /// pick, 10 Nov 2026). A tap selects a spool; Load, Unload, Edit and Read
    /// tag then act on it through the same checks as the page layout.
    private var stageRack: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            if isCurrent, snapshot.isChangingFilament {
                StudioFilamentChangeCard(device: device, snapshot: snapshot)
            }
            HStack(alignment: .center, spacing: StudioSpace.x16) {
                Text("Filament").font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(StudioColor.textPrimary).accessibilityAddTraits(.isHeader)
                Spacer(minLength: StudioSpace.x8)
                ForEach(Array(StudioDevicePresentation.orderedExtruders(snapshot.extruders).enumerated()), id: \.offset) { _, extruder in
                    stageNozzle(extruder)
                }
                StudioIconButton("Use these filaments in the project", symbol: "arrow.triangle.2.circlepath",
                                 reason: canSyncToProject ? nil : "Nothing to use from this printer report yet.",
                                 identifier: "device.filaments.syncToProject", action: syncToProject)
                    .accessibilityHint("Updates project filaments.")
                StudioIconButton("AMS settings", symbol: "gearshape",
                                 reason: canEdit ? mutationBlock : "Connect to the printer to change AMS settings.",
                                 identifier: "device.filaments.amsSettings") { openSheet(.settings) }
            }
            .frame(minHeight: StudioSize.minimumTarget)
            if !snapshot.amsReported && !snapshot.externalSpoolsReported {
                muted("Waiting for the AMS…")
            } else if units.isEmpty {
                muted("No AMS units reported.")
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: StudioSpace.x12) {
                        ForEach(Array(snapshot.ams.enumerated()), id: \.offset) { _, unit in stageTray(unit) }
                        if snapshot.externalSpoolsReported { stageExternalTray }
                    }
                    .padding(1)
                }
            }
            stageFooter
            #if targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] != nil,
               ["filament", "filament-track-switch"].contains(ProcessInfo.processInfo.environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] ?? "") {
                Text("Synthetic filament command count")
                    .font(.system(size: 8)).foregroundStyle(StudioColor.textMuted)
                    .accessibilityIdentifier("filament.fixture.commandCount")
                    .accessibilityValue(filamentFixtureCount).allowsHitTesting(false)
            }
            #endif
        }
        // One container: without it the section's identifier replaces the
        // identifiers of the title line and the footer.
        .accessibilityElement(children: .contain)
    }

    /// What is loaded in a nozzle, shown whether or not anything is printing.
    private func stageNozzle(_ extruder: StudioPrinterExtruder) -> some View {
        let tray = extruder.id.flatMap { snapshot.loadedSlot(extruderID: $0) }.flatMap { snapshot.tray(for: $0) }
        let hex = SlotColor.trayColors(tray).first
        return HStack(spacing: 7) {
            Circle().fill(hex.map { SlotColor.color($0) } ?? Color.clear).frame(width: 10, height: 10)
                .overlay(Circle().strokeBorder(StudioColor.swatchEdge, lineWidth: 1))
            Text(StudioDevicePresentation.extruderName(extruder)).foregroundStyle(StudioColor.textSecondary)
            Text(tray.map { StudioDeviceFilamentPresentation.slotReportedName($0, names: filamentNames) ?? StudioDevicePresentation.materialName($0) } ?? "empty")
                .fontWeight(.medium).foregroundStyle(StudioColor.textPrimary)
        }
        .font(.system(size: 13)).lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("device.filaments.nozzle." + (extruder.side ?? String(extruder.id ?? 0)))
    }

    /// `spools` is how many spools wide the tray is: the header never makes a
    /// tray wider than its spools, it picks the wording that fits them.
    private func stageTrayFrame<Content: View>(_ title: String, header: StudioDeviceFilamentPresentation.TrayHeader?, spools: Int,
                                               identifier: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(StudioColor.textPrimary)
                        .layoutPriority(1)
                    // The gap is the only spacing, so "Right" still fits beside "AMS HT 1" on a one-spool tray.
                    Spacer(minLength: StudioSpace.x8)
                    if let feeds = header?.feeds, !feeds.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            ForEach(feeds, id: \.self) { Text($0) }
                        }
                        .font(.system(size: 12)).foregroundStyle(StudioColor.textSecondary)
                    }
                }
                Group {
                    if let words = header?.readings {
                        ViewThatFits(in: .horizontal) {
                            Text(words)
                            HStack(spacing: StudioSpace.x8) {
                                if let humidity = header?.humidity {
                                    HStack(spacing: 3) { Image(systemName: "humidity").imageScale(.small); Text(humidity) }
                                }
                                if let temperature = header?.temperature { Text(temperature) }
                            }
                        }
                    } else {
                        Text(" ")   // keeps every tray's spools on one line
                    }
                }
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(StudioColor.textSecondary)
            }
            .lineLimit(1)
            .frame(width: CGFloat(max(1, spools)) * Self.stageCellWidth, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(header?.spoken ?? "")
            .accessibilityIdentifier(identifier)
            content()
        }
        .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x12)
        .frame(minHeight: 200, alignment: .topLeading)
        .background(StudioColor.surfaceHeader, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(StudioColor.hairline, lineWidth: 1))
    }

    private func stageTray(_ unit: StudioPrinterAMS) -> some View {
        let feeding = unit.trays.map { StudioDevicePresentation.feedingExtruders(snapshot, tray: $0, unitID: unit.id) }
        return stageTrayFrame(StudioDevicePresentation.amsName(unit),
                              header: StudioDeviceFilamentPresentation.trayHeader(unit, snapshot: snapshot),
                              spools: unit.isPresent != false && unit.traysReported ? unit.trays.count : 2,
                              identifier: "device.ams.info." + (unit.id ?? "")) {
            if unit.isPresent == false {
                muted("Not connected")
            } else if unit.traysReported {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(unit.trays.enumerated()), id: \.offset) { index, tray in
                        stageCell(tray, title: StudioDevicePresentation.slotName(tray, unit: unit), feeding: feeding[index],
                                  slot: StudioFilamentSlot(unit: unit, tray: tray))
                    }
                }
            } else {
                muted("Slot details not reported")
            }
            Spacer(minLength: 0)
            // As wide as the tray's spools, so a long drying line wraps instead of widening the tray.
            let width = CGFloat(max(1, unit.trays.count)) * Self.stageCellWidth
            if let dryingID = dryingUnitID(unit) {
                stageAction(StudioDeviceFilamentPresentation.dryingButton(unit, isCurrent: isCurrent), id: "device.ams.dry." + (unit.id ?? ""),
                            quiet: unit.dryingState == 0, height: 30, width: width,
                            reason: canEdit ? mutationBlock : "Connect to the printer to dry filament.") { openSheet(.drying(dryingID)) }
                    .frame(width: width, alignment: .leading)
            } else if let drying = StudioDevicePresentation.ReportContext(phase: device.phase).dryingStatus(unit) {
                Text(drying).font(.system(size: 12)).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: width, alignment: .leading)
                    .accessibilityIdentifier("device.ams.drying")
            }
        }
    }

    private var stageExternalTray: some View {
        let feeding = snapshot.externalSpools.map { StudioDevicePresentation.feedingExtruders(snapshot, tray: $0, unitID: nil) }
        return stageTrayFrame("External", header: nil, spools: max(2, snapshot.externalSpools.count),
                              identifier: "device.ams.info." + Self.externalID) {
            if snapshot.externalSpools.isEmpty {
                muted("No external spools reported.")
            } else {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(snapshot.externalSpools.enumerated()), id: \.offset) { index, tray in
                        stageCell(tray, title: StudioDevicePresentation.externalSpoolName(tray), feeding: feeding[index],
                                  slot: StudioFilamentSlot(external: tray), external: true)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func stageCell(_ tray: StudioPrinterTray, title: String, feeding: [StudioPrinterExtruder],
                           slot: StudioFilamentSlot?, external: Bool = false) -> some View {
        // An external holder has no sensor: a filament set for it is drawn as
        // a setting, not as a spool, unless its filament is in a nozzle.
        let look = StudioDeviceFilamentPresentation.slotLook(tray, isExternal: external, feedsNozzle: !feeding.isEmpty)
        let present = look == .spool || look == .setting
        let hex = SlotColor.trayColors(tray).first
        let badge = present ? StudioDeviceFilamentPresentation.printingBadge(snapshot: snapshot, isCurrent: isCurrent, feeding: feeding) : nil
        // Loaded but not printing: say which nozzle holds it.
        let loaded: String? = badge == nil && present && isCurrent
            ? StudioDevicePresentation.orderedExtruders(feeding).first.map {
                board ? StudioDevicePresentation.extruderName($0) : "In the " + StudioDevicePresentation.extruderName($0).lowercased() } : nil
        let cellWidth = board ? Self.boardCellWidth : Self.stageCellWidth
        let isSelected = slot != nil && selected == slot
        let name = present ? (StudioDeviceFilamentPresentation.slotCellName(tray, names: filamentNames) ?? StudioDevicePresentation.materialName(tray))
            : (look == .unset ? "Not set" : "Empty")
        // "Right spool · Tap to set" does not fit a cell: an unset holder's hint takes the third line.
        // The board's cells are narrower: "A1 · ≈82%", and an empty slot is just its name.
        // "Left spool · ≈640 g" doesn't fit a board cell (and sits over "Not detected"): an external
        // holder's counted amount is on its slot sheet only.
        let spool = present && !(board && external) ? spoolAmounts[slot] : nil
        let left = present ? StudioDeviceFilamentPresentation.slotCompactRemaining(tray, spool: spool).map { board ? $0 : $0 + " left" }
            : (canEdit && look != .unset && !board ? "Tap to set" : nil)
        let quiet: String? = look == .setting ? "Not detected" : (look == .unset && canEdit ? "Tap to set" : nil)
        return Button {
            guard let slot, canEdit else { return }
            status = nil
            // On the board a selected spool opens its actions beside it; an empty one goes straight to its sheet.
            if present { selected = isSelected ? nil : slot } else { selected = board ? nil : slot; openSheet(.slot(slot)) }
        } label: {
            VStack(spacing: 2) {
                StudioSpoolGlyph(color: present ? (hex.map { SlotColor.color($0) } ?? StudioColor.control) : nil,
                                 remaining: tray.remainingPercent.map { $0 / 100 } ?? spool?.fraction,
                                 rimColor: badge != nil || loaded != nil ? StudioColor.accent : nil,
                                 settingOnly: look == .setting, size: board ? 54 : 76)
                    .padding(.bottom, board ? 6 : StudioSpace.x8)
                Text(name).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(StudioColor.textPrimary)
                Text([title, left].compactMap { $0 }.joined(separator: " · ")).font(.system(size: 12)).monospacedDigit()
                    .foregroundStyle(StudioColor.textSecondary)
                if let quiet {
                    Text(quiet).font(.system(size: 12)).foregroundStyle(StudioColor.textTertiary)
                        .accessibilityIdentifier(look == .setting ? "device.filaments.notDetected" : "device.filaments.tapToSet")
                } else {
                    Text(badge ?? loaded ?? " ").font(.system(size: 12, weight: .semibold)).foregroundStyle(StudioColor.accent)
                        .accessibilityIdentifier(badge == nil ? "device.filaments.loaded" : "device.filaments.inUse")
                        .accessibilityHidden(badge == nil && loaded == nil)
                }
            }
            .lineLimit(1).minimumScaleFactor(board ? 1 : 0.8)
            .frame(width: cellWidth)
            .padding(.vertical, StudioSpace.x4)
            .background(isSelected ? StudioColor.selectedRow : Color.clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(canEdit ? "Selects this spool for Load, Unload and Edit." : "")
        .accessibilityIdentifier("device.filaments.slot." + (slot?.name() ?? title))
        .contextMenu {
            if let slot, canEdit {
                Button("Load", systemImage: "arrow.down.to.line") { request(.load, slot) }.studioDisabledReason(mutationBlock)
                Button("Unload", systemImage: "arrow.up.to.line") { request(.unload, slot) }.studioDisabledReason(mutationBlock)
                Button("Edit filament", systemImage: "pencil") { selected = slot; status = nil; openSheet(.slot(slot)) }
                if !slot.isExternal {
                    Button("Read RFID", systemImage: "wave.3.right") { request(.readTag, slot) }.studioDisabledReason(mutationBlock)
                }
            }
        }
    }

    /// The selected spool's actions as plain words; a hint until one is chosen.
    @ViewBuilder private var stageFooter: some View {
        let slot = selected
        let busy = sending || device.filamentCommandInFlight != nil
        let reason: (String?) -> String? = { block in
            if !canEdit { return "Connect to the printer to load or unload." }
            if let mutationBlock { return mutationBlock }
            if busy { return "Waiting for the printer." }
            return block
        }
        HStack(spacing: StudioSpace.x24) {
            if let slot {
                Text(slot.displayName()).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                stageAction("Load", id: "device.filaments.load", reason: reason(snapshot.loadBlock(for: slot))) { request(.load, slot) }
                stageAction("Unload", id: "device.filaments.unload", reason: reason(snapshot.unloadBlock(for: slot))) { request(.unload, slot) }
                stageAction("Edit", id: "device.filaments.edit", reason: canEdit ? mutationBlock : "Connect to the printer to edit spools.") {
                    status = nil; openSheet(.slot(slot))
                }
                if !slot.isExternal {
                    stageAction("Read tag", id: "device.filaments.readTag", quiet: true, reason: reason(snapshot.rfidBlock(for: slot))) { request(.readTag, slot) }
                }
            } else if canEdit, !busy {
                Text("Tap a spool to load, unload or change it.").studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                    .accessibilityIdentifier("device.filaments.chooseHint")
            }
            Spacer(minLength: 0)
            if snapshot.hasFilamentTrackSwitch {
                Text(snapshot.trackSwitchSetupBlock ?? "Filament Track Switch · choose a nozzle when loading")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).lineLimit(2)
                    .accessibilityIdentifier("device.filaments.trackSwitch")
            }
        }
        .frame(minHeight: 40)
        if let slot, snapshot.loadBlock(for: slot) == nil, canEdit, let note = StudioFilamentQuickActions.heatNote(slot, snapshot: snapshot) {
            Text(note).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .accessibilityIdentifier("device.filaments.heatNote")
        }
    }

    private static let stageCellWidth: CGFloat = 108
    private static let boardCellWidth: CGFloat = 88

    // MARK: Board look

    /// Every unit as a group of spools in one row. The row scrolls sideways when a printer has
    /// more units than fit. While the printer changes filament, its steps take the tile.
    private var boardRack: some View {
        Group {
            if isCurrent, snapshot.isChangingFilament {
                ScrollView { StudioFilamentChangeCard(device: device, snapshot: snapshot) }
            } else if !snapshot.amsReported && !snapshot.externalSpoolsReported {
                muted("Waiting for the AMS…").frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else if units.isEmpty {
                muted("No AMS units reported.").frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(Array(snapshot.ams.enumerated()), id: \.offset) { index, unit in
                            if index > 0 { boardDivider }
                            boardGroup(unit)
                        }
                        if snapshot.externalSpoolsReported {
                            if !snapshot.ams.isEmpty { boardDivider }
                            boardExternalGroup
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 0) {
                StudioIconButton("Use these filaments in the project", symbol: "arrow.triangle.2.circlepath",
                                 reason: canSyncToProject ? nil : "Nothing to use from this printer report yet.",
                                 identifier: "device.filaments.syncToProject", action: syncToProject)
                    .accessibilityHint("Updates project filaments.")
                StudioIconButton("AMS settings", symbol: "gearshape",
                                 reason: canEdit ? mutationBlock : "Connect to the printer to change AMS settings.",
                                 identifier: "device.filaments.amsSettings") { openSheet(.settings) }
            }
            .background(StudioColor.surface)
            .offset(x: StudioSpace.x8, y: -StudioSpace.x12)
        }
        #if targetEnvironment(simulator)
        .overlay(alignment: .bottomTrailing) {
            if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] != nil,
               ["filament", "filament-track-switch"].contains(ProcessInfo.processInfo.environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] ?? "") {
                Text("Synthetic filament command count")
                    .font(.system(size: 8)).foregroundStyle(StudioColor.textMuted)
                    .accessibilityIdentifier("filament.fixture.commandCount")
                    .accessibilityValue(filamentFixtureCount).allowsHitTesting(false)
            }
        }
        #endif
        .accessibilityElement(children: .contain)
    }

    // MARK: Phone look

    private struct PhoneSource: Identifiable {
        let id: String
        let name: String
        let unit: StudioPrinterAMS?
    }

    private var phoneSources: [PhoneSource] {
        var sources = snapshot.ams.enumerated().compactMap { index, unit -> PhoneSource? in
            guard unit.isPresent != false else { return nil }
            return PhoneSource(id: unit.id ?? "unidentified-" + String(index),
                               name: StudioDevicePresentation.amsName(unit), unit: unit)
        }
        if snapshot.externalSpoolsReported && !snapshot.externalSpools.isEmpty {
            sources.append(PhoneSource(id: Self.externalID, name: "External", unit: nil))
        }
        return sources
    }

    @ViewBuilder private var phoneRack: some View {
        let sources = phoneSources
        if isCurrent, snapshot.isChangingFilament {
            StudioFilamentChangeCard(device: device, snapshot: snapshot)
                .disabled(!device.statusIsFresh)
        } else if let source = sources.first(where: { $0.id == phoneSourceID }) ?? sources.first {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                if sources.count > 1 {
                    Button { showsPhoneSources = true } label: {
                        HStack(spacing: 6) {
                            Text(source.name).font(.subheadline.weight(.semibold))
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                            Spacer(minLength: StudioSpace.x4)
                            Text("\(sources.count) sources").font(.caption)
                                .foregroundStyle(StudioColor.textSecondary)
                        }
                        .frame(minHeight: StudioSize.minimumTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Filament source")
                    .accessibilityValue(source.name)
                    .accessibilityHint("Choose from \(sources.count) sources")
                    .accessibilityIdentifier("phone.filament.source")
                    .sheet(isPresented: $showsPhoneSources) {
                        phoneSourcePicker(sources, selectedID: source.id)
                    }
                }
                if let unit = source.unit {
                    let humidity = StudioDeviceFilamentPresentation.trayHeader(unit, snapshot: snapshot).humidity
                    phoneGroup(source.name, detail: humidity.map { $0 + " humidity" },
                               showsName: sources.count == 1, identifier: "device.ams.info." + source.id, unit: unit) {
                        if unit.traysReported {
                            ForEach(Array(unit.trays.enumerated()), id: \.offset) { _, tray in
                                phoneCell(tray, title: StudioDevicePresentation.slotName(tray, unit: unit),
                                          feeding: StudioDevicePresentation.feedingExtruders(snapshot, tray: tray, unitID: unit.id),
                                          slot: StudioFilamentSlot(unit: unit, tray: tray))
                            }
                        } else { muted("Slot details not reported") }
                    }
                } else {
                    phoneGroup("External", detail: nil, showsName: sources.count == 1, identifier: "device.ams.info.external") {
                        ForEach(Array(snapshot.externalSpools.enumerated()), id: \.offset) { _, tray in
                            phoneCell(tray, title: StudioDevicePresentation.externalSpoolName(tray),
                                      feeding: StudioDevicePresentation.feedingExtruders(snapshot, tray: tray, unitID: nil),
                                      slot: StudioFilamentSlot(external: tray), external: true)
                        }
                    }
                }
            }
        } else {
            muted(!snapshot.amsReported && !snapshot.externalSpoolsReported ? "Waiting for filament details…" : "No filament sources reported.")
        }
    }

    private func phoneSourcePicker(_ sources: [PhoneSource], selectedID: String) -> some View {
        NavigationStack {
            List(sources) { item in
                let trays = item.unit?.trays ?? snapshot.externalSpools
                let materials = Set(trays.filter { $0.isPresent != false }
                    .map { StudioDevicePresentation.materialName($0) }.filter { !$0.isEmpty }).sorted()
                Button {
                    phoneSourceID = item.id
                    selected = nil
                    showsPhoneSources = false
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: StudioSpace.x4) {
                            Text(item.name).foregroundStyle(StudioColor.textPrimary)
                            if !materials.isEmpty {
                                Text(materials.joined(separator: " · ")).font(.caption)
                                    .foregroundStyle(StudioColor.textSecondary)
                            }
                        }
                        Spacer()
                        if !dynamicTypeSize.isAccessibilitySize {
                            HStack(spacing: 3) {
                                ForEach(Array(trays.enumerated()), id: \.offset) { _, tray in
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(SlotColor.trayColors(tray).first.map { SlotColor.color($0) } ?? StudioColor.control)
                                        .frame(width: 13, height: 17)
                                        .overlay { RoundedRectangle(cornerRadius: 2).stroke(StudioColor.divider) }
                                }
                            }.accessibilityHidden(true)
                        }
                        Image(systemName: "checkmark")
                            .foregroundStyle(StudioColor.accentText)
                            .opacity(item.id == selectedID ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.name)
                .accessibilityHint(materials.joined(separator: ", "))
                .accessibilityAddTraits(item.id == selectedID ? [.isSelected] : [])
                .accessibilityIdentifier("phone.filament.source." + item.id)
            }
            .navigationTitle("Filament source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showsPhoneSources = false }
                }
            }
        }
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
    }

    private func phoneGroup<Cells: View>(_ name: String, detail: String?, showsName: Bool, identifier: String,
                                         unit: StudioPrinterAMS? = nil,
                                         @ViewBuilder cells: () -> Cells) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            let headerLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
                : AnyLayout(HStackLayout(spacing: StudioSpace.x8))
            if showsName || detail != nil {
                headerLayout {
                    if showsName || detail != nil {
                        Text([showsName ? name : nil, detail].compactMap { $0 }.joined(separator: " · "))
                            .studioPhoneFont(13, relativeTo: .footnote, weight: .semibold)
                            .foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(identifier)
                    }
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                }
            }
            if dynamicTypeSize.isAccessibilitySize {
                LazyVGrid(columns: [GridItem(.flexible())], alignment: .leading, spacing: StudioSpace.x12) { cells() }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), alignment: .leading, spacing: 10) { cells() }
            }
            if let unit, let id = dryingUnitID(unit) {
                StudioAMSDryingSheet(device: device, amsID: id,
                                     filamentChoices: { await StudioPhoneDryingPresets.choices(for: device.snapshot) },
                                     openAssistant: openDryingAssistant, inline: true)
                    .id(id).id(device.activitySessionID).id(ObjectIdentifier(device))
            }
        }
        .studioErased()
    }

    private func phoneCell(_ tray: StudioPrinterTray, title: String, feeding: [StudioPrinterExtruder],
                           slot: StudioFilamentSlot?, external: Bool = false) -> some View {
        let look = StudioDeviceFilamentPresentation.slotLook(tray, isExternal: external, feedsNozzle: !feeding.isEmpty)
        let present = look == .spool || look == .setting
        let colors = SlotColor.trayColors(tray).map { SlotColor.color($0) }
        let spool = present ? spoolAmounts[slot] : nil
        let name = present ? (StudioDeviceFilamentPresentation.slotCellName(tray, names: filamentNames) ?? StudioDevicePresentation.materialName(tray))
            : (look == .unset ? "Not set" : "Empty")
        let amount = present ? StudioDeviceFilamentPresentation.slotCompactRemaining(tray, spool: spool) : nil
        let inUse = present && isCurrent && !feeding.isEmpty
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(HStackLayout(alignment: .center, spacing: StudioSpace.x12))
            : AnyLayout(VStackLayout(spacing: 5))
        return Button {
            guard let slot, canEdit else { return }
            status = nil
            selected = slot
            openSheet(.slot(slot))
        } label: {
            layout {
                StudioPhoneMaterialSwatch(colors: colors, present: present, active: inUse)
                    .frame(maxWidth: 78).frame(height: 35)
                    .accessibilityHidden(true)
                VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .center, spacing: 5) {
                    Text(name).studioPhoneFont(12.5, relativeTo: .caption, weight: .semibold)
                        .foregroundStyle(present ? StudioColor.textPrimary : StudioColor.textSecondary)
                    Text(amount.map { title + " · " + $0 } ?? title).studioPhoneFont(11.5, relativeTo: .caption2)
                        .monospacedDigit().foregroundStyle(StudioColor.textSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.8)
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget,
                   alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(canEdit ? "Opens filament details." : "")
        .accessibilityIdentifier("device.filaments.slot." + (slot?.name() ?? title))
        .contextMenu {
            if let slot, canEdit {
                Button("Load", systemImage: "arrow.down.to.line") { request(.load, slot) }.studioDisabledReason(mutationBlock)
                Button("Unload", systemImage: "arrow.up.to.line") { request(.unload, slot) }.studioDisabledReason(mutationBlock)
                Button("Edit filament", systemImage: "pencil") { selected = slot; status = nil; openSheet(.slot(slot)) }
                if !slot.isExternal {
                    Button("Read RFID", systemImage: "wave.3.right") { request(.readTag, slot) }.studioDisabledReason(mutationBlock)
                }
            }
        }
        .disabled(!canEdit)
        .studioErased()
    }

    private var boardDivider: some View {
        Rectangle().fill(StudioColor.divider).frame(width: 1).padding(.horizontal, StudioSpace.x20).accessibilityHidden(true)
    }

    /// The group's name, its humidity (the way into drying) and the nozzle it feeds, on one line.
    private func boardGroupHeader(_ title: String, header: StudioDeviceFilamentPresentation.TrayHeader?, unit: StudioPrinterAMS?,
                                  identifier: String) -> some View {
        HStack(spacing: StudioSpace.x8) {
            Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(StudioColor.textSecondary)
                .accessibilityLabel(title).accessibilityValue(header?.spoken ?? "").accessibilityIdentifier(identifier)
            if let unit, let dryingID = dryingUnitID(unit) {
                let drying = unit.dryingState != 0
                // While drying, the time left stands where the humidity was; the sheet has the rest.
                let dryTime = unit.remainingDryMinutes.flatMap { $0.isFinite && $0 > 0 ? StudioDevicePresentation.duration($0) : nil }
                Button { openSheet(.drying(dryingID)) } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "humidity").imageScale(.small)
                        Text(drying ? (dryTime ?? "Drying") : (header?.humidity ?? "Dry…"))
                    }
                    .font(.system(size: 13, weight: drying ? .semibold : .regular)).monospacedDigit()
                    .foregroundStyle(drying ? StudioColor.accent : StudioColor.textSecondary)
                    .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(height: 20)
                .accessibilityLabel(drying ? "Drying" : "Dry filament")
                .accessibilityValue(drying ? StudioDeviceFilamentPresentation.dryingButton(unit, isCurrent: isCurrent) : (header?.humidity.map { $0 + " humidity" } ?? ""))
                .accessibilityIdentifier("device.ams.dry." + (unit.id ?? ""))
                .studioDisabledReason(canEdit ? mutationBlock : "Connect to the printer to dry filament.")
            } else if let humidity = header?.humidity {
                HStack(spacing: 3) { Image(systemName: "humidity").imageScale(.small); Text(humidity) }
                    .font(.system(size: 13)).monospacedDigit().foregroundStyle(StudioColor.textSecondary)
                    .accessibilityHidden(true)
            }
            if let feeds = header?.feeds, feeds.count > 2 {
                // A one-spool unit has room for one word.
                Text((unit?.trays.count ?? 4) < 2 ? feeds[2] : feeds[1]).font(.system(size: 12, weight: .medium)).foregroundStyle(StudioColor.textSecondary)
                    .padding(.horizontal, StudioSpace.x8).frame(height: 20)
                    .background(StudioColor.control, in: Capsule())
                    .accessibilityHidden(true)
            }
        }
        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
        .frame(height: 20)
    }

    private func boardGroup(_ unit: StudioPrinterAMS) -> some View {
        let feeding = unit.trays.map { StudioDevicePresentation.feedingExtruders(snapshot, tray: $0, unitID: unit.id) }
        return VStack(alignment: .leading, spacing: 0) {
            boardGroupHeader(StudioDevicePresentation.amsName(unit), header: StudioDeviceFilamentPresentation.trayHeader(unit, snapshot: snapshot),
                             unit: unit, identifier: "device.ams.info." + (unit.id ?? ""))
            Spacer(minLength: StudioSpace.x4)
            if unit.isPresent == false {
                muted("Not connected")
            } else if unit.traysReported {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(unit.trays.enumerated()), id: \.offset) { index, tray in
                        boardCell(tray, title: StudioDevicePresentation.slotName(tray, unit: unit), feeding: feeding[index],
                                  slot: StudioFilamentSlot(unit: unit, tray: tray))
                    }
                }
            } else {
                muted("Slot details not reported")
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var boardExternalGroup: some View {
        let feeding = snapshot.externalSpools.map { StudioDevicePresentation.feedingExtruders(snapshot, tray: $0, unitID: nil) }
        return VStack(alignment: .leading, spacing: 0) {
            boardGroupHeader("External", header: nil, unit: nil, identifier: "device.ams.info." + Self.externalID)
            Spacer(minLength: StudioSpace.x4)
            if snapshot.externalSpools.isEmpty {
                muted("No external spools reported.")
            } else {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(snapshot.externalSpools.enumerated()), id: \.offset) { index, tray in
                        boardCell(tray, title: StudioDevicePresentation.externalSpoolName(tray), feeding: feeding[index],
                                  slot: StudioFilamentSlot(external: tray), external: true)
                    }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// The stage's cell with the selected spool's actions in a popover beside it.
    private func boardCell(_ tray: StudioPrinterTray, title: String, feeding: [StudioPrinterExtruder],
                           slot: StudioFilamentSlot?, external: Bool = false) -> some View {
        stageCell(tray, title: title, feeding: feeding, slot: slot, external: external)
            .popover(isPresented: Binding(get: { slot != nil && selected == slot && canEdit },
                                          set: { shown in if !shown, selected == slot { selected = nil } }),
                     arrowEdge: .bottom) {
                if let slot { boardActions(slot).presentationCompactAdaptation(.popover) }
            }
    }

    /// Load, Unload, Edit and Read tag for one spool: the same checks and requests as the stage's
    /// footer. A choice closes the popover first, so its question or sheet has the screen.
    private func boardActions(_ slot: StudioFilamentSlot) -> some View {
        let busy = sending || device.filamentCommandInFlight != nil
        let reason: (String?) -> String? = { block in
            if !canEdit { return "Connect to the printer to load or unload." }
            if let mutationBlock { return mutationBlock }
            if busy { return "Waiting for the printer." }
            return block
        }
        func row(_ title: String, _ symbol: String, id: String, blocked: String?, action: @escaping @MainActor @Sendable () -> Void) -> some View {
            Button {
                selected = nil
                DispatchQueue.main.async(execute: action)
            } label: {
                HStack(spacing: StudioSpace.x12) {
                    StudioSymbol(symbol, size: 16, color: blocked == nil ? StudioColor.textPrimary : StudioColor.textDisabled)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.system(size: 15, weight: .medium))
                            .foregroundStyle(blocked == nil ? StudioColor.textPrimary : StudioColor.textDisabled)
                        if let blocked {
                            Text(blocked).font(.system(size: 12)).foregroundStyle(StudioColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, StudioSpace.x12)
                .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(id)
            .studioDisabledReason(blocked)
        }
        return VStack(alignment: .leading, spacing: 0) {
            Text(slot.displayName()).font(.system(size: 13, weight: .semibold)).foregroundStyle(StudioColor.textSecondary)
                .padding(.horizontal, StudioSpace.x12).frame(height: 32)
            row("Load", "arrow.down.to.line", id: "device.filaments.load", blocked: reason(snapshot.loadBlock(for: slot))) { request(.load, slot) }
            row("Unload", "arrow.up.to.line", id: "device.filaments.unload", blocked: reason(snapshot.unloadBlock(for: slot))) { request(.unload, slot) }
            row("Edit filament", "pencil", id: "device.filaments.edit", blocked: canEdit ? mutationBlock : "Connect to the printer to edit spools.") {
                status = nil; openSheet(.slot(slot))
            }
            if !slot.isExternal {
                row("Read tag", "wave.3.right", id: "device.filaments.readTag", blocked: reason(snapshot.rfidBlock(for: slot))) { request(.readTag, slot) }
            }
            if snapshot.loadBlock(for: slot) == nil, canEdit, let note = StudioFilamentQuickActions.heatNote(slot, snapshot: snapshot) {
                Text(note).font(.system(size: 12)).foregroundStyle(StudioColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, StudioSpace.x12).padding(.top, StudioSpace.x4)
                    .accessibilityIdentifier("device.filaments.heatNote")
            }
            if snapshot.hasFilamentTrackSwitch {
                Text(snapshot.trackSwitchSetupBlock ?? "Filament Track Switch · choose a nozzle when loading")
                    .font(.system(size: 12)).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, StudioSpace.x12).padding(.top, StudioSpace.x4)
                    .accessibilityIdentifier("device.filaments.trackSwitch")
            }
        }
        .padding(.vertical, StudioSpace.x8)
        .frame(width: 260, alignment: .leading)
    }

    /// A plain word that acts. The word is small; the touch area is not: it is
    /// at least 44 pt tall and reaches `reach` points past the word on each side
    /// (or spans `width`), without moving the words around it.
    private func stageAction(_ title: String, id: String, quiet: Bool = false, height: CGFloat = 40, width: CGFloat? = nil,
                             reason: String?, action: @escaping () -> Void) -> some View {
        let grow = max(0, (StudioSize.minimumTarget - height) / 2)
        let reach: CGFloat = width == nil ? StudioSpace.x12 : 0
        return Button(action: action) {
            Text(title).font(.system(size: height < 40 ? 12.5 : 14, weight: quiet ? .regular : .medium))
                .foregroundStyle(reason != nil ? StudioColor.textDisabled : (quiet ? StudioColor.textSecondary : StudioColor.textPrimary))
                .multilineTextAlignment(.leading).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: width, minHeight: height, alignment: .leading)
                .padding(.vertical, grow).padding(.horizontal, reach)
                .contentShape(Rectangle())
                .padding(.vertical, -grow).padding(.horizontal, -reach)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .studioDisabledReason(reason)
    }

    // MARK: Units

    private func ams(_ unit: StudioPrinterAMS, compact: Bool) -> some View {
        let feeding = unit.trays.map { StudioDevicePresentation.feedingExtruders(snapshot, tray: $0, unitID: unit.id) }
        return VStack(alignment: .leading, spacing: StudioSpace.x12) {
            if unit.isPresent == false {
                muted("Not connected")
            } else if unit.traysReported {
                tiles(Array(unit.trays.enumerated()).map { index, tray in
                    (tray, StudioDevicePresentation.slotName(tray, unit: unit), feeding[index], StudioFilamentSlot(unit: unit, tray: tray))
                }, compact: compact)
            } else {
                muted("Slot details not reported")
            }
        }
    }

    private func external(compact: Bool) -> some View {
        let feeding = snapshot.externalSpools.map { StudioDevicePresentation.feedingExtruders(snapshot, tray: $0, unitID: nil) }
        return VStack(alignment: .leading, spacing: StudioSpace.x12) {
            if snapshot.externalSpools.isEmpty {
                muted("No external spools reported.")
            } else {
                tiles(Array(snapshot.externalSpools.enumerated()).map { index, tray in
                    (tray, StudioDevicePresentation.externalSpoolName(tray), feeding[index], StudioFilamentSlot(external: tray))
                }, compact: compact)
            }
        }
    }

    private func dryingUnitID(_ unit: StudioPrinterAMS) -> Int? {
        guard snapshot.supportsRemoteDrying, StudioFilamentCommand.dryingRange(typeCode: unit.typeCode) != nil else { return nil }
        return unit.id.flatMap(Int.init)
    }

    // MARK: Slots

    private func tiles(_ items: [(tray: StudioPrinterTray, title: String, feeding: [StudioPrinterExtruder], slot: StudioFilamentSlot?)], compact: Bool) -> some View {
        let columns = dynamicTypeSize.isAccessibilitySize ? 1 : (dynamicTypeSize >= .xxxLarge ? 2 : 4)
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: StudioSpace.tileGap, alignment: .top), count: columns),
                         alignment: .leading, spacing: StudioSpace.tileGap) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                slotTile(item.tray, title: item.title, feeding: item.feeding, slot: item.slot, compact: compact)
            }
        }
    }

    @ViewBuilder private func slotTile(_ tray: StudioPrinterTray, title: String, feeding: [StudioPrinterExtruder],
                                       slot: StudioFilamentSlot?, compact: Bool) -> some View {
        let badge = tray.isPresent == false ? nil
            : StudioDeviceFilamentPresentation.printingBadge(snapshot: snapshot, isCurrent: isCurrent, feeding: feeding)
        let identifier = "device.filaments.slot." + (slot?.name() ?? title)
        let action: (() -> Void)? = (slot != nil && canEdit) ? {
            guard let slot else { return }
            selected = slot
            status = nil
            openSheet(.slot(slot))
        } : nil
        StudioTile(selected: slot != nil && selected == slot, height: compact ? 104 : 140, identifier: identifier, action: action) {
            let layout = compact ? AnyLayout(HStackLayout(spacing: StudioSpace.x8)) : AnyLayout(VStackLayout(spacing: StudioSpace.x8))
            layout {
                spool(tray).frame(width: compact ? 48 : 70, height: compact ? 48 : 70).accessibilityHidden(true)
                VStack(alignment: compact ? .leading : .center, spacing: StudioSpace.x4) {
                // The in-use badge replaces the detail line, so the title keeps the material then.
                let heading = badge == nil ? StudioDeviceFilamentPresentation.slotTitle(title, tray: tray, names: filamentNames)
                    : title + " · " + StudioDevicePresentation.materialName(tray)
                Text(heading)
                    .studioFont(.rowLabel, weight: .semibold)
                    .lineLimit(compact || dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(heading)
                if let badge {
                    Text(badge).studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.accent)
                        .lineLimit(compact || dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(badge)
                        .accessibilityIdentifier("device.filaments.inUse")
                } else if let detail = StudioDeviceFilamentPresentation.slotDetail(tray, names: filamentNames, spool: spoolAmounts[slot]) {
                    slotDetail(tray, spool: spoolAmounts[slot], fullDescription: detail, compact: compact)
                }
                }
            }
            .padding(.vertical, StudioSpace.x8)
            .frame(maxWidth: .infinity, minHeight: compact ? 104 : 140, alignment: .top)
        }
        .overlay {
            if badge != nil {
                RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous)
                    .strokeBorder(StudioColor.accent, lineWidth: 2).allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityHint(canEdit ? "Opens filament details and selects this spool for Load and Unload." : "")
        .contextMenu {
            if let slot, canEdit {
                Button("Load", systemImage: "arrow.down.to.line") { request(.load, slot) }.studioDisabledReason(mutationBlock)
                Button("Unload", systemImage: "arrow.up.to.line") { request(.unload, slot) }.studioDisabledReason(mutationBlock)
                Button("Edit filament", systemImage: "pencil") { selected = slot; status = nil; openSheet(.slot(slot)) }
                if !slot.isExternal {
                    Button("Read RFID", systemImage: "wave.3.right") { request(.readTag, slot) }.studioDisabledReason(mutationBlock)
                }
            }
        }
    }

    @ViewBuilder private func slotDetail(_ tray: StudioPrinterTray, spool: StudioSpoolAmount?, fullDescription: String, compact: Bool) -> some View {
        if compact || dynamicTypeSize.isAccessibilitySize {
            Text(fullDescription).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        } else {
            let name = StudioDeviceFilamentPresentation.slotReportedName(tray, names: filamentNames)
            let remaining = StudioDeviceFilamentPresentation.slotCompactRemaining(tray, spool: spool)
            HStack(spacing: StudioSpace.x4) {
                if let name { Text(name).lineLimit(1).truncationMode(.tail) }
                if let remaining {
                    Text((name == nil ? "" : "· ") + remaining)
                        .fixedSize(horizontal: true, vertical: false)
                } else if name == nil {
                    Text(fullDescription).lineLimit(1).truncationMode(.tail)
                }
            }
            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(fullDescription)
        }
    }

    @ViewBuilder private func spool(_ tray: StudioPrinterTray) -> some View {
        let colors = SlotColor.trayColors(tray)
        if tray.isPresent == false {
            Circle().strokeBorder(StudioColor.swatchEdge, style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                .overlay { Circle().strokeBorder(StudioColor.swatchEdge, lineWidth: 1).padding(22) }
        } else {
            SpoolDisc(colors: colors, type: colors.count > 1 ? (tray.colorType == 0 ? 0 : 1) : 2)
                .overlay { Circle().strokeBorder(StudioColor.swatchEdge, lineWidth: 1) }
                .overlay {
                    Circle().fill(StudioColor.chipDark)
                        .overlay(Circle().strokeBorder(StudioColor.swatchEdge, lineWidth: 1))
                        .padding(20)
                }
        }
    }

    // MARK: Actions

    private func actions(compact: Bool) -> some View {
        let slot = selected
        let loadBlock = slot.flatMap { snapshot.loadBlock(for: $0) }
        let unloadBlock = slot.flatMap { snapshot.unloadBlock(for: $0) }
        let unit = currentUnitID.flatMap { id in snapshot.ams.first { $0.id == id } }
        let dryingID = unit.flatMap(dryingUnitID)
        let busy = sending || device.filamentCommandInFlight != nil
        let reason: (String?) -> String? = { block in
            if !canEdit { return "Connect to the printer to load or unload." }
            if let mutationBlock { return mutationBlock }
            if slot == nil { return "Select a slot first." }
            if busy { return "Waiting for the printer." }
            return block
        }
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            if snapshot.hasFilamentTrackSwitch {
                Text(snapshot.trackSwitchSetupBlock ?? "Filament Track Switch · choose a nozzle when loading")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("device.filaments.trackSwitch")
            }
            let layout = (compact || dynamicTypeSize.isAccessibilitySize)
                ? AnyLayout(VStackLayout(spacing: StudioSpace.x8))
                : AnyLayout(HStackLayout(spacing: StudioSpace.x8))
            layout {
                actionButton("Load", symbol: "arrow.down.to.line", primary: true, id: "device.filaments.load",
                             reason: reason(loadBlock)) {
                    if let slot {
                        request(.load, slot)
                    }
                }
                actionButton("Unload", symbol: "arrow.up.to.line", primary: false, id: "device.filaments.unload",
                             reason: reason(unloadBlock)) { if let slot { request(.unload, slot) } }
                if let dryingID, let unit {
                    actionButton(StudioDeviceFilamentPresentation.dryingButton(unit, isCurrent: isCurrent), symbol: "sun.max", primary: false,
                                 id: "device.ams.dry." + (unit.id ?? ""), disclosure: unit.dryingState != 0,
                                 reason: canEdit ? mutationBlock : "Connect to the printer to dry filament.") { openSheet(.drying(dryingID)) }
                }
            }
            if let slot, loadBlock == nil, canEdit, let note = StudioFilamentQuickActions.heatNote(slot, snapshot: snapshot) {
                Text(note).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    .accessibilityIdentifier("device.filaments.heatNote")
            }
        }
    }

    private func actionButton(_ title: String, symbol: String, primary: Bool, id: String, disclosure: Bool = false, reason: String?,
                              action: @escaping () -> Void) -> some View {
        // Neutral capsules (calm spec: the Device page keeps green for live progress, not
        // for physical actions); Load stays first. A disabled one shows disabled text.
        Button(action: action) {
            HStack(spacing: StudioSpace.x8) {
                Label(title, systemImage: symbol).fixedSize(horizontal: false, vertical: true)
                if disclosure { Image(systemName: "chevron.right").accessibilityHidden(true) }
            }
                .studioFont(.bodyStrong)
                .foregroundStyle(reason != nil ? StudioColor.textDisabled : StudioColor.textPrimary)
                .padding(.horizontal, StudioSpace.x16)
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Capsule())
        }
        .buttonStyle(StudioPressStyle(fill: .control, capsule: true))
        .accessibilityIdentifier(id)
        .studioDisabledReason(reason)
    }

    private func request(_ kind: StudioFilamentConfirmation.Kind, _ slot: StudioFilamentSlot) {
        guard canEdit, !sending, device.filamentCommandInFlight == nil, let current = device.snapshot,
              let scope = StudioFilamentConfirmationScope.capture(slot: slot, device: device) else { status = ("Connect to the printer and try again.", .failure); return }
        if let mutationBlock { status = (mutationBlock, .failure); return }
        let block: String?
        switch kind {
        case .load: block = current.loadBlock(for: slot)
        case .unload: block = current.unloadBlock(for: slot)
        case .readTag: block = current.rfidBlock(for: slot)
        }
        if let block { status = (block, .failure); return }
        if kind == .load && current.hasFilamentTrackSwitch {
            loadRequest = .init(slot: slot, device: device); return
        }
        let nozzle = current.extruderID(for: slot).map { $0 == 1 ? "left" : "right" }
        let prompt = StudioFilamentConfirmation(kind: kind, slot: slot.displayName(), nozzle: nozzle)
        confirmation.request(.init(kind: kind, slot: slot, scope: scope, prompt: prompt))
    }

    private func run(_ kind: StudioFilamentQuickActions.Kind, _ slot: StudioFilamentSlot, scope: StudioFilamentConfirmationScope) {
        guard !sending else { return }
        sending = true
        status = nil
        Task {
            let outcome = kind == .load ? await StudioFilamentQuickActions.load(slot, device: device, expectedScope: scope)
                                        : await StudioFilamentQuickActions.unload(slot, device: device, expectedScope: scope)
            sending = false
            switch outcome {
            case .blocked(let text), .failed(let text): status = (text, .failure)
            // Sent: nothing to say; the slot shows loading or unloading as the printer reports it.
            case .sent: status = nil
            }
        }
    }

    private func readTag(_ slot: StudioFilamentSlot, scope: StudioFilamentConfirmationScope) {
        guard let current = device.snapshot else { status = ("Wait for current printer status.", .failure); return }
        if let block = current.rfidBlock(for: slot) { status = (block, .failure); return }
        guard !sending, device.filamentCommandInFlight == nil else { return }
        sending = true
        Task {
            do {
                guard StudioFilamentConfirmationScope.capture(slot: slot, device: device) == scope,
                      device.snapshot?.rfidBlock(for: slot) == nil else {
                    sending = false; status = ("The printer or filament grouping changed. Try again.", .failure); return
                }
                _ = try await device.sendFilamentCommand(StudioFilamentCommand.readRFID(slot), expectedSession: scope.session)
                status = nil    // The slot shows the reading as the printer reports it.
            } catch {
                status = (error.localizedDescription, .failure)
            }
            sending = false
        }
    }

    private func muted(_ text: String) -> some View {
        Text(text).studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
    }
}

/// Captured when the owner opens the destination chooser. Temperature updates
/// do not close it; a different printer or changed topology invalidates it.
private struct StudioPhoneMaterialSwatch: View {
    let colors: [Color]
    let present: Bool
    let active: Bool

    private struct Outline: Shape {
        func path(in rect: CGRect) -> Path {
            let cut = min(8, rect.height / 4)
            return Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.maxX - cut, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + cut))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                path.closeSubpath()
            }
        }
    }

    var body: some View {
        let outline = Outline()
        ZStack(alignment: .bottomTrailing) {
            if present {
                HStack(spacing: 0) {
                    ForEach(Array(colors.enumerated()), id: \.offset) { _, color in color }
                }
                .background(StudioColor.control)
                .clipShape(outline)
            }
            outline.stroke(StudioColor.textSecondary.opacity(present ? 0.45 : 0.7),
                           style: StrokeStyle(lineWidth: 1, dash: present ? [] : [3, 3]))
            if active {
                Image(systemName: "checkmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black)
                    .font(.caption).padding(4)
            }
        }
    }
}

struct StudioFilamentDestinationRequest: Identifiable {
    let id = UUID()
    let slot: StudioFilamentSlot
    let printerSerial: String
    let sessionID: UUID
    let routingKey: String

    @MainActor init(slot: StudioFilamentSlot, device: StudioDeviceStore) {
        self.slot = slot
        printerSerial = device.endpoint?.serial ?? ""
        sessionID = device.activitySessionID
        routingKey = device.snapshot?.trackSwitchRoutingKey ?? ""
    }
}

/// Shared by the Device panel and the slot sheet. No default destination and
/// no command on presentation; each button is an explicit load action.
struct StudioFilamentDestinationSheet: View {
    @ObservedObject var device: StudioDeviceStore
    let request: StudioFilamentDestinationRequest
    let accepted: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sending = false
    @State private var message: String?
    private struct PendingDestination {
        let side: Int
        let scope: StudioFilamentConfirmationScope
    }
    @State private var confirmation = StudioFilamentConfirmationGate<PendingDestination>()

    private var fixtureCommandCount: String {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] != nil {
            return String(StudioFilamentUIFixture.shared.sent.filter { ["ams_change_filament", "ams_get_rfid"].contains($0["command"] as? String ?? "") }.count)
        }
        #endif
        return ""
    }
    private var scopeBlock: String? {
        guard device.canSendControlCommands, let snapshot = device.snapshot else { return "Connect to the printer to load filament." }
        if let block = device.identityChangeBlock { return block }
        guard !request.printerSerial.isEmpty, device.endpoint?.serial == request.printerSerial,
              device.activitySessionID == request.sessionID,
              snapshot.trackSwitchRoutingKey == request.routingKey else { return "The filament grouping changed. Close this sheet and choose again." }
        if sending || device.filamentCommandInFlight != nil { return "Waiting for the printer." }
        return nil
    }

    var body: some View {
        NavigationStack {
          ScrollView {
            VStack(alignment: .leading, spacing: StudioSpace.x16) {
                Text("Load \(request.slot.displayName()) into which nozzle?").studioFont(.bodyStrong)
                Text("The printer heats the selected nozzle and feeds the filament. Any filament already there is unloaded first.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                ForEach([1, 0], id: \.self) { side in
                    let title = side == 1 ? "Left" : "Right"
                    let block = scopeBlock ?? device.snapshot?.loadBlock(for: request.slot, destination: side)
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        if let snapshot = device.snapshot, snapshot.extruderHasFilament(side), let current = snapshot.loadedSlot(extruderID: side) {
                            Text("\(title) · currently \(current.displayName())").studioFont(.footnote)
                        }
                        Button("Load into \(title.lowercased()) nozzle") {
                            guard scopeBlock == nil, let scope = StudioFilamentConfirmationScope.capture(slot: request.slot, device: device, destination: side) else { return }
                            confirmation.request(.init(side: side, scope: scope))
                        }
                            .buttonStyle(.studioSecondary).studioDisabledReason(block)
                            .accessibilityIdentifier("filament.destination.\(side)")
                        if let block { Text(block).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary) }
                    }
                }
                if let message { Text(message).studioFont(.footnote).foregroundStyle(StudioColor.dangerText) }
                #if targetEnvironment(simulator)
                if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] != nil {
                    Text("Synthetic filament command count").font(.system(size: 8)).foregroundStyle(StudioColor.textMuted)
                        .accessibilityIdentifier("filament.fixture.commandCount")
                        .accessibilityValue(fixtureCommandCount).allowsHitTesting(false)
                }
                #endif
            }
            .padding(StudioSpace.x20)
            .frame(maxWidth: .infinity, alignment: .leading)
          }
            .studioFormSheet()
            .navigationTitle("Load filament")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(sending) } }
            .interactiveDismissDisabled(sending)
        }
        .onChange(of: device.activitySessionID) { _, _ in confirmation.cancel() }
        .onChange(of: device.identityChangeBlock) { _, block in if block != nil { confirmation.cancel() } }
        .onChange(of: device.phase) { _, phase in
            if phase != .connected { confirmation.cancel() }
        }
        .alert("Load filament?", isPresented: Binding(get: { confirmation.pending != nil },
            set: { if !$0 { confirmation.cancel() } }), presenting: confirmation.pending) { pending in
                Button("Load") {
                    confirmation.cancel()
                    guard scopeBlock == nil,
                          StudioFilamentConfirmationScope.capture(slot: request.slot, device: device, destination: pending.side) == pending.scope else {
                        message = "The printer or filament grouping changed. Close this sheet and choose again."; return
                    }
                    load(pending.side, scope: pending.scope)
                }
                    .accessibilityIdentifier("filament.confirm.load")
                Button("Cancel", role: .cancel) { confirmation.cancel() }
            } message: { pending in
                Text(StudioFilamentConfirmation(kind: .load, slot: request.slot.displayName(),
                    nozzle: pending.side == 1 ? "left" : "right").message)
                    .accessibilityIdentifier("filament.confirm.message").accessibilityValue(fixtureCommandCount)
            }
        .presentationSizing(.form)
        .frame(idealWidth: 520, idealHeight: 420)
    }

    private func load(_ side: Int, scope: StudioFilamentConfirmationScope) {
        guard scopeBlock == nil else { message = scopeBlock; return }
        sending = true
        Task {
            let result = await StudioFilamentQuickActions.load(request.slot, device: device, destination: side,
                expectedPrinter: request.printerSerial, expectedRouting: request.routingKey, expectedScope: scope)
            sending = false
            switch result {
            case .sent: accepted(); dismiss()
            case .blocked(let text), .failed(let text): message = text
            }
        }
    }
}
