import SwiftUI

/// Bambu Studio's AMS Settings dialog (AMSSetting.cpp) and its Auto Refill
/// groups (AmsMappingPopup.cpp). Each change sends one command on this iPad's
/// own session and is never sent again automatically. As in Bambu Studio the
/// new values show at once and reports for them are ignored for 3 s
/// (DevFilaSystem / DeviceManager hold windows); then the printer's reported
/// values are shown again.
struct StudioAMSSettingsSheet: View {
    @ObservedObject var device: StudioDeviceStore
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .subheadline) private var backupSlotMinimumWidth: CGFloat = 64
    /// Optimistic values per setting; `until` is nil while the command is waiting for its answer.
    @State private var held: [Setting: Hold] = [:]
    @State private var sending: Setting?
    @State private var failure: Notice?
    @State private var notice: Notice?

    private enum Setting: Hashable { case insert, powerOn, remain, autoRefill }
    private struct Hold { let value: Bool; let token: UUID; var until: Date? }
    private struct Notice {
        let setting: Setting
        let text: String
        /// For "didn't change": the value that was sent. The text is shown
        /// only while the report still differs from it.
        var expected: Bool? = nil

        func isSettled(by reported: Bool?) -> Bool { expected != nil && reported == expected }
    }
    private static let holdSeconds: TimeInterval = 3

    var body: some View {
        NavigationStack {
            // A calm Form sheet: raised rows on the surface ground, 44 pt rows.
            Form {
                if let status = statusNote {
                    Section {
                        Label(status, systemImage: "info.circle")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("ams.settings.status")
                    }
                    .studioFormRow()
                }
                Section {
                    toggleRow(.insert, title: "Read new Bambu spools when inserted", id: "ams.settings.insert")
                    toggleRow(.powerOn, title: "Read spools when the printer starts", id: "ams.settings.powerOn")
                    if device.snapshot?.hidesRemainingSetting != true {
                        toggleRow(.remain, title: "Estimate remaining filament", id: "ams.settings.remain")
                    }
                } header: { StudioFormHeader("Reading spools") }
                .studioFormRow()
                Section {
                    toggleRow(.autoRefill, title: "Auto-refill from a matching spool", id: "ams.settings.autoRefill")
                    groupsSection
                } header: { StudioFormHeader("Auto-refill") }
                .studioFormRow()
            }
            .studioFormSheet()
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
            .background(StudioColor.surface)
            .navigationTitle("AMS settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("ams.settings.close")
                }
            }
        }
        .presentationBackground(StudioColor.surface)
        .onChange(of: device.snapshot) { _, _ in
            // A later report showing the sent value settles the row's notice.
            if let notice, notice.isSettled(by: reported(notice.setting)) { self.notice = nil }
        }
    }

    private var statusNote: String? {
        if device.snapshot == nil { return "Waiting for the printer's report." }
        if !device.canSendControlCommands {
            return "Connect to the printer to change these settings."
        }
        return device.identityChangeBlock
    }

    // MARK: Values

    private func reported(_ setting: Setting) -> Bool? {
        guard let snapshot = device.snapshot else { return nil }
        switch setting {
        case .insert: return snapshot.insertReadEnabled
        case .powerOn: return snapshot.powerOnReadEnabled
        case .remain: return snapshot.remainingDetectionEnabled
        case .autoRefill: return snapshot.autoRefillEnabled
        }
    }

    /// The value to show: the optimistic one while it is held, else the report.
    private func value(_ setting: Setting) -> Bool? {
        if let hold = held[setting], hold.until.map({ $0 > Date() }) ?? true { return hold.value }
        return reported(setting)
    }

    private var canSend: Bool {
        device.snapshot != nil && device.canSendControlCommands && device.identityChangeBlock == nil && device.filamentCommandInFlight == nil
    }

    /// ams_user_setting always carries all three reading values, so it is only
    /// sent when the printer has reported all three; an unknown value is never guessed.
    private var readingValuesKnown: Bool {
        value(.insert) != nil && value(.powerOn) != nil && value(.remain) != nil
    }

    private func canChange(_ setting: Setting) -> Bool {
        guard canSend, value(setting) != nil else { return false }
        return setting == .autoRefill || readingValuesKnown
    }

    // MARK: Rows

    private func toggleRow(_ setting: Setting, title: String, id: String) -> some View {
        let current = value(setting)
        return VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { value(setting) ?? false }, set: { change(setting, to: $0) })) {
                Text(title).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
            }
            .tint(StudioColor.accent)
            .frame(minHeight: 44)
            .disabled(!canChange(setting))
            .accessibilityIdentifier(id)
            Group {
                if let current { Text(tip(setting, enabled: current)) } else { Text("Not reported") }
            }
            .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id + ".tip")
            if current != nil, setting != .autoRefill, !readingValuesKnown {
                Text("Waiting for the printer to report all spool-reading settings.")
                    .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if sending == setting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Sending to the printer…")
                }
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(id + ".sending")
            }
            if let failure, failure.setting == setting {
                Label(failure.text, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(StudioColor.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(id + ".error")
            }
            if let notice, notice.setting == setting, !notice.isSettled(by: reported(setting)) {
                Label(notice.text, systemImage: "info.circle")
                    .font(.caption).foregroundStyle(StudioColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(id + ".notice")
            }
        }
    }

    /// AMSSetting.cpp tips; the reading rows have separate on and off texts.
    private func tip(_ setting: Setting, enabled: Bool) -> String {
        switch setting {
        case .insert:
            return enabled
                ? "Reads new Bambu spools in about 20 seconds. Spools inserted during a print are read when it finishes."
                : "Enter new spool details manually."
        case .powerOn:
            return enabled
                ? "Reads inserted spools at startup in about a minute. Spools rotate during the check."
                : "Keeps the spool details saved before shutdown."
        case .remain:
            return "Estimates how much filament remains on Bambu spools."
        case .autoRefill:
            return "Continues with a matching spool when the current one runs out."
        }
    }

    // MARK: Sending

    /// One ams_user_setting (all three reading values, the changed one flipped)
    /// or one print_option. Errors stay on the row; nothing is retried.
    private func change(_ setting: Setting, to newValue: Bool) {
        guard canChange(setting), value(setting) != newValue else { return }
        var applied: [Setting: Bool] = [setting: newValue]
        if setting != .autoRefill {
            for other in [Setting.insert, .powerOn, .remain] where other != setting {
                guard let current = value(other) else { return }
                applied[other] = current
            }
        }
        let token = UUID()
        for (key, flag) in applied { held[key] = Hold(value: flag, token: token, until: nil) }
        failure = nil
        notice = nil
        sending = setting
        let keys = Array(applied.keys)
        Task {
            let fields: [String: Any] = setting == .autoRefill
                ? StudioFilamentCommand.autoRefill(newValue)
                : StudioFilamentCommand.amsSettings(powerOnRead: applied[.powerOn] ?? false,
                                                    insertRead: applied[.insert] ?? false,
                                                    remainingEstimate: applied[.remain] ?? false)
            do {
                _ = try await device.sendFilamentCommand(fields)
            } catch {
                if sending == setting { sending = nil }
                release(keys, token: token)
                failure = Notice(setting: setting, text: error.localizedDescription)
                return
            }
            if sending == setting { sending = nil }
            let until = Date().addingTimeInterval(Self.holdSeconds)
            for key in keys where held[key]?.token == token { held[key]?.until = until }
            try? await Task.sleep(for: .seconds(Self.holdSeconds))
            // A newer change owns these values now.
            guard held[setting]?.token == token else { return }
            release(keys, token: token)
            if device.statusIsFresh, let shown = reported(setting), shown != newValue {
                notice = Notice(setting: setting, text: setting == .remain && !newValue
                    ? "The printer kept remaining-filament estimation on. Some printers don't allow turning it off."
                    : "The printer didn't change this setting. Check the printer, then try again.",
                    expected: newValue)
            }
        }
    }

    private func release(_ keys: [Setting], token: UUID) {
        for key in keys where held[key]?.token == token { held[key] = nil }
    }

    // MARK: Auto-refill groups

    @ViewBuilder private var groupsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Backup groups").studioFont(.body, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
            Text("When a spool runs out, the printer continues with an identical spool (same brand, type and color).")
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let snapshot = device.snapshot {
                switch value(.autoRefill) {
                case .some(true):
                    groupList(snapshot)
                case .some(false):
                    Text("Turn on auto-refill to use backup groups.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("ams.settings.groups.off")
                case .none:
                    Text("The printer hasn't reported whether auto-refill is on.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ams.settings.groups")
    }

    @ViewBuilder private func groupList(_ snapshot: StudioPrinterSnapshot) -> some View {
        let extruderIDs = Array(Set(snapshot.extruders.compactMap(\.id))).sorted()
        if extruderIDs.isEmpty {
            Text("The printer hasn't reported its nozzles yet.")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
        }
        ForEach(extruderIDs, id: \.self) { extruderID in
            let groups = Self.backupGroups(snapshot.extruder(extruderID)?.backupGroups ?? [])
            VStack(alignment: .leading, spacing: 6) {
                Text(nozzleName(extruderID, count: extruderIDs.count))
                    .font(.caption.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityAddTraits(.isHeader)
                if groups.isEmpty {
                    Text("No backup groups. The printer groups identical spools on its own.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(groups.enumerated()), id: \.offset) { index, slots in
                    groupRow(slots, number: index + 1, extruderID: extruderID, snapshot: snapshot)
                }
            }
        }
    }

    /// filam_bak (DevExtruderSystem.cpp): one tray bitmask per group. Bits 0–15
    /// are AMS trays (ams = bit / 4, slot = bit % 4), bits 16–23 AMS HT
    /// 128 + (bit − 16). Groups with fewer than two trays are not shown.
    private static func backupGroups(_ masks: [UInt64]) -> [[StudioFilamentSlot]] {
        masks.map { mask in
            (0..<24).compactMap { bit -> StudioFilamentSlot? in
                guard (mask >> UInt64(bit)) & 1 == 1 else { return nil }
                return bit < 16 ? StudioFilamentSlot(amsID: bit / 4, slotID: bit % 4)
                                : StudioFilamentSlot(amsID: 128 + bit - 16, slotID: 0)
            }
        }
        .filter { $0.count >= 2 }
    }

    private func nozzleName(_ extruderID: Int, count: Int) -> String {
        count > 1 ? (extruderID == 1 ? "Left nozzle" : "Right nozzle") : "Nozzle"
    }

    private func groupRow(_ slots: [StudioFilamentSlot], number: Int, extruderID: Int,
                          snapshot: StudioPrinterSnapshot) -> some View {
        let trays = slots.map { snapshot.tray(for: $0) }
        let externalCount = snapshot.externalSpools.count == 1 ? 1 : 2
        let names = slots.map { $0.name(externalCount: externalCount) }
        // Bambu labels a group with the material of its last tray.
        let material = trays.compactMap { $0 }.reversed().compactMap { tray -> String? in
            [tray.subBrand, tray.material].compactMap { $0 }.first { !$0.isEmpty }
        }.first ?? "Unknown filament"
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Group \(number)").font(.caption.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
                Spacer(minLength: 8)
                Text(material).font(.caption.weight(.medium)).lineLimit(1)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: backupSlotMinimumWidth), spacing: 8, alignment: .leading)],
                      alignment: .leading, spacing: 6) {
                ForEach(Array(slots.enumerated()), id: \.offset) { index, _ in
                    HStack(spacing: 5) {
                        // AMS spools stay round (design API), with the swatch edge.
                        Circle().fill(swatch(trays[index]?.color))
                            .overlay(Circle().strokeBorder(StudioColor.swatchEdge, lineWidth: 0.5))
                            .frame(width: StudioSize.swatchSmall, height: StudioSize.swatchSmall)
                        Text(names[index]).font(.subheadline.weight(.medium)).monospacedDigit()
                            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
        .padding(StudioSpace.x12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.control, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Group \(number)")
        .accessibilityValue(names.joined(separator: ", ") + ", " + material)
        .accessibilityIdentifier("ams.settings.group.\(extruderID).\(number)")
    }

    private func swatch(_ hex: String?) -> Color {
        guard let hex, hex.count == 6 || hex.count == 8,
              let rgb = UInt32(hex.prefix(6), radix: 16) else { return StudioColor.textSecondary.opacity(0.18) }
        return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }
}
