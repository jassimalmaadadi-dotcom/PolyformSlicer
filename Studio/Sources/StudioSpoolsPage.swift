import SwiftUI

// The Filament Manager's screens (phase 1): App Settings › Spools, a spool's page (also the
// "New spool" page), and the spool picker the slot sheet pushes. Everything here is local:
// binding a spool to a slot never sends a printer command (Bambu's picker sets the slot as
// well; Studio's slot editor does that, on its own Save). Amounts are typed, never dragged.
// Failures go to the thin bar; nothing on these pages reports status in words.

/// Where a spool is, for the one picked printer: its slot ("A3"), or "In <name>" on another
/// printer (no slot), or nil on the shelf. Printers are matched by the SHA-256 of their serial.
@MainActor enum StudioSpoolPlace {
    static func printerSHA256(_ store: StudioDeviceStore?) -> String? {
        guard let serial = store?.endpoint?.serial, !serial.isEmpty else { return nil }
        return StudioRemotePrintPolicy.printerSerialSHA256(serial)
    }

    static func text(_ spool: StudioSpool, picked: String?, fleet: StudioPrinterFleet?) -> String? {
        guard let mount = spool.mount else { return nil }
        if mount.printerSHA256 == picked { return mount.slot.name() }
        let other = fleet?.members.first { printerSHA256($0.store) == mount.printerSHA256 }
        return "In " + (other?.store.endpoint?.displayName ?? "another printer")
    }
}

/// App Settings › Spools: New spool, the spools in a printer, then the shelf, then used up. Swipe a
/// row to remove it (asked first, as on the spool's page).
struct StudioSpoolsPage: View {
    @ObservedObject var inventory: StudioSpoolInventory
    @ObservedObject var device: StudioDeviceStore
    let filamentChoices: () async -> [StudioFilamentChoice]
    @Environment(\.studioPrinterFleet) private var fleet
    @State private var adding = false
    @State private var removing: StudioSpool?

    private var picked: String? { StudioSpoolPlace.printerSHA256(device) }
    private var loaded: [StudioSpool] {
        inventory.spools.filter { $0.mount != nil && !$0.usedUp }.sorted { order($0) < order($1) }
    }
    private var shelf: [StudioSpool] {
        inventory.spools.filter { $0.mount == nil && !$0.usedUp }.sorted { $0.updated > $1.updated }
    }
    private var usedUp: [StudioSpool] { inventory.spools.filter(\.usedUp).sorted { $0.updated > $1.updated } }

    /// The picked printer's slots first, in slot order; other printers after.
    private func order(_ spool: StudioSpool) -> String {
        guard let mount = spool.mount else { return "2" }
        return (mount.printerSHA256 == picked ? "0" : "1" + mount.printerSHA256) + String(format: "%03d%03d", mount.amsID, mount.slotID)
    }

    var body: some View {
        Form {
            Section {
                // A row, as "Add printer…" is: green is for a main action.
                Button { adding = true } label: {
                    Label("New spool", systemImage: "plus").foregroundStyle(StudioColor.textPrimary)
                }
                .disabled(!inventory.canChange)
                .accessibilityIdentifier("spools.add")
            } footer: {
                if inventory.spools.isEmpty {
                    Text("Bambu Lab spools appear here once the AMS reads them. Add other spools here or from their slot on Device.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("spools.empty")
                }
            }
            // "Loaded" means in a nozzle everywhere else in the app.
            section("In a printer", loaded, id: "loaded")
            section("On the shelf", shelf, id: "shelf")
            section("Used up", usedUp, id: "usedUp")
        }
        .studioFormRow().studioFormSheet()
        .navigationTitle("Spools")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $adding) {
            StudioSpoolDetail(inventory: inventory, device: device, spoolID: nil,
                              draft: StudioSpoolDraft(name: "", filamentID: "", material: "", colors: []),
                              filamentChoices: filamentChoices) { adding = false }
        }
        .alert("Remove this spool?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { spool in
            Button("Remove", role: .destructive) { inventory.remove(spool.id) }
                .accessibilityIdentifier("spools.confirmRemove")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Polyform Slicer forgets this spool and how much is left on it. Nothing changes on the printer.")
        }
        .studioNotice(inventory.issue, tone: .failure, identifier: "spools.issue")
        .accessibilityIdentifier("spools.page")
    }

    @ViewBuilder private func section(_ title: String, _ list: [StudioSpool], id: String) -> some View {
        if !list.isEmpty {
            Section {
                ForEach(list) { spool in
                    NavigationLink {
                        StudioSpoolDetail(inventory: inventory, device: device, spoolID: spool.id, draft: nil,
                                          filamentChoices: filamentChoices) {}
                    } label: {
                        StudioSpoolRow(spool: spool, place: StudioSpoolPlace.text(spool, picked: picked, fleet: fleet))
                    }
                    .accessibilityIdentifier("spools.row." + id)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        // Asked first: the spool and its count are forgotten.
                        Button { removing = spool } label: { Label("Remove", systemImage: "trash") }
                            .tint(StudioColor.dangerFill)
                            .disabled(!inventory.canChange)
                            .accessibilityIdentifier("spools.remove")
                    }
                }
            } header: {
                // A form's own background isn't in the accessibility tree; the section header is.
                StudioFormHeader(title).studioSpoolFixtureProbe()
            }
        }
    }
}

/// ● Name  ·  place  ·  amount, on one line.
struct StudioSpoolRow: View {
    let spool: StudioSpool
    let place: String?
    var dimmed = false
    var checked = false

    var body: some View {
        HStack(spacing: StudioSpace.x12) {
            SpoolDisc(colors: spool.colors, type: spool.colorType).frame(width: 18, height: 18).accessibilityHidden(true)
            Text(spool.name.isEmpty ? (spool.material.isEmpty ? "Spool" : spool.material) : spool.name)
                .foregroundStyle(dimmed ? StudioColor.textDisabled : StudioColor.textPrimary)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: StudioSpace.x8)
            if let place {
                Text(place).foregroundStyle(StudioColor.textSecondary).lineLimit(1)
            }
            Text(spool.amount.text).monospacedDigit()
                .foregroundStyle(dimmed ? StudioColor.textDisabled : StudioColor.textValue)
                .frame(minWidth: 64, alignment: .trailing)
            if checked { Image(systemName: "checkmark").foregroundStyle(StudioColor.textPrimary).accessibilityHidden(true) }
        }
        .font(.subheadline)
        .frame(minHeight: 36)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([spool.name, place, spool.amount.text.replacingOccurrences(of: "≈", with: "about ")]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}

/// A spool's page, or the "New spool" page when `spoolID` is nil (`draft` prefilled). An existing
/// spool changes as it is edited; a new one is added by Save, mounted on `slot` when one is given.
struct StudioSpoolDetail: View {
    @ObservedObject var inventory: StudioSpoolInventory
    @ObservedObject var device: StudioDeviceStore
    let spoolID: UUID?
    let draft: StudioSpoolDraft?
    var slot: StudioFilamentSlot? = nil
    var tray: StudioPrinterTray? = nil
    let filamentChoices: () async -> [StudioFilamentChoice]
    /// After a new spool is saved (the caller pops back) or a spool is removed.
    let finished: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var values: StudioSpoolDraft?
    @State private var choices: [StudioFilamentChoice]?
    @State private var confirmsRemove = false
    /// A new spool's amounts as they are typed, read by Save.
    @State private var typing = StudioGramsTyping()

    private var spool: StudioSpool? { inventory.spool(spoolID) }
    private var isNew: Bool { spoolID == nil }
    private var picked: String? { StudioSpoolPlace.printerSHA256(device) }
    private var current: StudioSpoolDraft {
        if let values { return values }
        if let spool {
            return StudioSpoolDraft(name: spool.name, filamentID: spool.filamentID, material: spool.material, colors: spool.colors,
                                    colorType: spool.colorType, fullGrams: spool.fullGrams, remainingGrams: spool.remainingGrams)
        }
        return draft ?? StudioSpoolDraft(name: "", filamentID: "", material: "", colors: [])
    }
    /// The printer reports this spool's amount right now (its own grams, or a tag's percentage).
    private var printerMeasures: Bool {
        guard let mount = spool?.mount, mount.printerSHA256 == picked,
              let tray = device.snapshot?.tray(for: mount.slot) else { return false }
        return StudioSpoolMatching.printerAmount(tray) != nil
    }
    private var title: String {
        if isNew { return "New spool" }
        let name = spool?.name ?? ""
        return name.isEmpty ? "Spool" : name
    }
    /// No filament list (no printer has reported): the name is typed instead of picked.
    private var typesName: Bool { spool?.isRFID != true && choices?.isEmpty == true }

    var body: some View {
        // The title names the spool; the rows below say the rest, each once.
        Form {
            Section {
                if typesName {
                    HStack(spacing: StudioSpace.x12) {
                        Text("Name").foregroundStyle(StudioColor.textPrimary)
                        Spacer(minLength: StudioSpace.x12)
                        TextField("Generic PLA", text: Binding(get: { current.name }, set: { value in change { $0.name = value } }))
                            .multilineTextAlignment(.trailing).foregroundStyle(StudioColor.textValue)
                            .autocorrectionDisabled()
                            .disabled(!inventory.canChange)
                            .accessibilityLabel("Name")
                            .accessibilityIdentifier("spool.detail.name")
                    }
                    .font(.subheadline).frame(minHeight: 36)
                } else {
                    filamentRow
                }
                colorRow
            }
            Section {
                // A new spool's numbers count as they are typed: Save in the bar doesn't end editing.
                if spool?.hasAmount == false {
                    row("Filament left", "Not reported")
                } else {
                    StudioGramsRow(title: "Filament left", grams: current.remainingGrams, identifier: "spool.detail.remaining",
                                   readOnly: printerMeasures || !inventory.canChange, approximate: spool?.measured != true,
                                   typing: isNew ? { [typing] in typing.remaining = $0 } : nil) { grams in
                        change { $0.remainingGrams = grams }
                    }
                }
                StudioGramsRow(title: "Full spool", grams: current.fullGrams, identifier: "spool.detail.full",
                               readOnly: printerMeasures || !inventory.canChange,
                               typing: isNew ? { [typing] in typing.full = $0 } : nil) { grams in
                    change { $0.fullGrams = grams }
                }
                if !isNew, let spool {
                    Toggle("Used up", isOn: Binding(get: { spool.usedUp }, set: { value in inventory.update(spool.id) { $0.usedUp = value } }))
                        .disabled(!inventory.canChange)
                        .accessibilityIdentifier("spool.detail.usedUp")
                }
            } footer: {
                if spool?.isRFID == true {
                    Text("Bambu Lab spools report this themselves.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("spool.detail.rfidNote")
                }
            }
            if let spool {
                Section {
                    StudioSpoolNoteField(inventory: inventory, spoolID: spool.id)
                }
                Section {
                    Button("Remove spool", role: .destructive) { confirmsRemove = true }
                        .foregroundStyle(StudioColor.dangerText)
                        .disabled(!inventory.canChange)
                        .accessibilityIdentifier("spool.detail.remove")
                }
            }
        }
        .studioFormRow().studioFormSheet()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isNew {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!inventory.canChange || current.name.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityIdentifier("spool.detail.save")
                }
            }
        }
        .alert("Remove this spool?", isPresented: $confirmsRemove) {
            Button("Remove", role: .destructive) {
                if let spoolID, inventory.remove(spoolID) { finished(); dismiss() }
            }
            .accessibilityIdentifier("spool.detail.confirmRemove")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Polyform Slicer forgets this spool and how much is left on it. Nothing changes on the printer.")
        }
        .task { if choices == nil { choices = await filamentChoices() } }
        .studioNotice(inventory.issue, tone: .failure, identifier: "spools.issue")
        .accessibilityIdentifier("spool.detail")
    }

    @ViewBuilder private var filamentRow: some View {
        let name = current.name.isEmpty ? "Choose…" : current.name
        if spool?.isRFID == true || choices?.isEmpty != false {
            row("Filament", name).accessibilityIdentifier("spool.detail.filament")
        } else {
            NavigationLink {
                FilamentPicker(choices: choices ?? [], selectedID: current.filamentID.isEmpty ? nil : current.filamentID) { choice in
                    change { value in
                        // "PolyLite PLA" by Polymaker is "Polymaker PolyLite PLA"; "Bambu PLA Basic" says its maker already.
                        let maker = choice.vendor.split(separator: " ").first.map(String.init) ?? ""
                        value.name = maker.isEmpty || choice.name.localizedCaseInsensitiveContains(maker) ? choice.name : choice.vendor + " " + choice.name
                        value.filamentID = choice.filamentID
                        value.material = choice.trayType.isEmpty ? choice.type : choice.trayType
                        if value.colors.isEmpty, let first = SlotColor.normalized(choice.colors.first) { value.colors = [first]; value.colorType = 2 }
                    }
                }
            } label: { row("Filament", name) }
            .disabled(!inventory.canChange)
            .accessibilityIdentifier("spool.detail.filament")
        }
    }

    private var colorRow: some View {
        HStack(spacing: StudioSpace.x12) {
            Text("Color")
            Spacer(minLength: StudioSpace.x12)
            if !current.colors.isEmpty {
                SpoolDisc(colors: current.colors, type: current.colorType).frame(width: 22, height: 22).accessibilityHidden(true)
            }
            Text(SlotColor.summary(current.colors, type: current.colorType)).foregroundStyle(StudioColor.textValue).lineLimit(1)
            if spool?.isRFID != true {
                ColorPicker("Color", selection: Binding(get: { SlotColor.color(current.colors.first) }, set: { color in
                    guard let hex = SlotColor.hex(color) else { return }
                    change { $0.colors = [hex]; $0.colorType = 2 }
                }), supportsOpacity: false)
                .labelsHidden()
                .disabled(!inventory.canChange)
                .accessibilityLabel("Spool color")
                .accessibilityIdentifier("spool.detail.color")
            }
        }
        .font(.subheadline)
        .frame(minHeight: 36)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(spacing: StudioSpace.x12) {
            Text(title).foregroundStyle(StudioColor.textPrimary)
            Spacer(minLength: StudioSpace.x12)
            Text(value).foregroundStyle(StudioColor.textValue).lineLimit(1).truncationMode(.middle)
        }
        .font(.subheadline)
        .frame(minHeight: 36)
        .accessibilityElement(children: .combine)
    }

    /// An existing spool saves each change at once; a new one keeps it until Save.
    private func change(_ edit: (inout StudioSpoolDraft) -> Void) {
        var next = current
        edit(&next)
        guard let spoolID else { values = next; return }
        inventory.update(spoolID) { spool in
            spool.name = next.name; spool.filamentID = next.filamentID; spool.material = next.material
            spool.colors = next.colors; spool.colorType = next.colorType
            spool.fullGrams = next.fullGrams; spool.remainingGrams = next.remainingGrams
        }
        values = nil
    }

    private func save() {
        // A number still being typed counts: tapping Save doesn't end the field's editing first.
        var draft = current
        if let typed = typing.remaining { draft.remainingGrams = typed }
        if let typed = typing.full { draft.fullGrams = typed }
        guard inventory.add(draft, mountOn: slot, printerSHA256: slot == nil ? nil : picked, tray: tray) != nil else { return }
        finished()
    }
}

/// What is typed on a New spool page and not yet committed: the number keys have no Return, and
/// Save in the bar doesn't end editing. A plain box, so typing doesn't redraw the page.
final class StudioGramsTyping {
    var remaining: Double?
    var full: Double?
}

/// "Filament left   [ 640 ] g": a typed number (the keypad), committed on Return, when the field
/// loses focus, or when the page goes away; `typing` hears every valid number as it is typed (nil
/// for anything else). Never a slider, dial or stepper.
struct StudioGramsRow: View {
    let title: String
    let grams: Double
    let identifier: String
    var readOnly = false
    /// Read-only only: the figure is an estimate and reads "≈820".
    var approximate = false
    var typing: ((Double?) -> Void)? = nil
    let commit: (Double) -> Void
    @State private var text = ""
    @State private var selection: TextSelection?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: StudioSpace.x8) {
            Text(title).foregroundStyle(StudioColor.textPrimary)
            Spacer(minLength: StudioSpace.x12)
            if readOnly {
                Text((approximate ? "≈" : "") + Self.format(grams)).monospacedDigit().foregroundStyle(StudioColor.textValue)
                    .accessibilityIdentifier(identifier)
            } else {
                // The design system's compact value: plain text at rest, the accent ring while edited.
                TextField("0", text: Binding(get: { text }, set: { typed in text = typed; typing?(Self.parse(typed)) }),
                          selection: $selection)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .studioFont(.value).foregroundStyle(StudioColor.textValue)
                    .monospacedDigit()
                    .focused($focused)
                    .frame(width: 96)
                    .padding(.horizontal, StudioSpace.x8)
                    .frame(minHeight: 36)
                    .background(focused ? StudioColor.accentSurface : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(focused ? StudioColor.accent : Color.clear, lineWidth: 1.5))
                    .submitLabel(.done)
                    .onSubmit { finish() }
                    .accessibilityLabel(title)
                    .accessibilityValue(text + " grams")
                    .accessibilityIdentifier(identifier)
            }
            Text("g").foregroundStyle(StudioColor.textSecondary)
        }
        .font(.subheadline)
        .frame(minHeight: StudioSize.minimumTarget)
        .onAppear { text = Self.format(grams) }
        .onChange(of: grams) { _, value in if !focused { text = Self.format(value) } }
        .onChange(of: focused) { _, now in if now { selectAll() } else { finish() } }
        .onDisappear { if focused || text != Self.format(grams) { finish() } }
    }

    /// A typed weight, or nil when the text isn't one (the field then reverts when it ends).
    static func parse(_ typed: String) -> Double? {
        Double(typed.trimmingCharacters(in: .whitespaces)).flatMap(StudioSpoolInventory.grams)
    }

    /// Focusing selects the whole number, so typing replaces it (as StudioValueFieldEditor does).
    private func selectAll() {
        let typed = text
        DispatchQueue.main.async {
            guard focused, text == typed else { return }
            selection = TextSelection(range: text.startIndex..<text.endIndex)
        }
    }

    private func finish() {
        let typed = text.trimmingCharacters(in: .whitespaces)
        guard let value = Double(typed), let grams = StudioSpoolInventory.grams(value) else { text = Self.format(self.grams); return }
        text = Self.format(grams)
        if grams != self.grams.rounded() { commit(grams) }
    }

    static func format(_ value: Double) -> String { String(StudioSpoolAmount.whole(value)) }
}

/// Spool › in the slot sheet: New spool (prefilled from the slot), the matching free spools, the
/// other free spools, and the other untagged spools already in a printer (dimmed and not pickable,
/// as in Bambu Studio). Picking binds locally; nothing is sent to the printer.
struct StudioSpoolPicker: View {
    @ObservedObject var inventory: StudioSpoolInventory
    @ObservedObject var device: StudioDeviceStore
    let slot: StudioFilamentSlot
    let printerSHA256: String
    let filamentChoices: () async -> [StudioFilamentChoice]
    let done: () -> Void
    @Environment(\.studioFilamentNames) private var names
    @Environment(\.studioPrinterFleet) private var fleet
    @State private var creating = false

    private var tray: StudioPrinterTray? { device.snapshot?.tray(for: slot) }
    private var current: StudioSpool? { inventory.spool(on: slot, printerSHA256: printerSHA256) }
    private var free: [StudioSpool] { inventory.spools.filter { $0.mount == nil && !$0.usedUp } }
    private func matches(_ spool: StudioSpool) -> Bool {
        guard let tray else { return false }
        if let id = tray.filamentID, !id.isEmpty, spool.filamentID == id { return true }
        return !(tray.material ?? "").isEmpty && spool.material.caseInsensitiveCompare(tray.material ?? "") == .orderedSame
    }
    private var matching: [StudioSpool] {
        // The same filament first, then the same material; the most recently changed first.
        free.filter(matches).sorted { a, b in
            let first = a.filamentID == tray?.filamentID, second = b.filamentID == tray?.filamentID
            return first != second ? first : a.updated > b.updated
        }
    }
    private var others: [StudioSpool] { free.filter { !matches($0) }.sorted { $0.updated > $1.updated } }
    /// Other untagged spools already in a printer. A Bambu Lab spool never goes into this slot by
    /// hand (its tag places it), so those aren't listed at all.
    private var elsewhere: [StudioSpool] {
        inventory.spools.filter { $0.mount != nil && $0.id != current?.id && !$0.usedUp && !$0.isRFID }
    }

    var body: some View {
        Form {
            Section {
                Button { creating = true } label: {
                    Label("New spool", systemImage: "plus").foregroundStyle(StudioColor.textPrimary)
                }
                .disabled(!inventory.canChange)
                .accessibilityIdentifier("spool.picker.new")
            }
            if let current {
                Section {
                    StudioSpoolRow(spool: current, place: slot.name(), checked: true).accessibilityIdentifier("spool.picker.current")
                } header: { StudioFormHeader("In this slot") }
            }
            pickable("Matching", matching, id: "matching")
            pickable("Other spools", others, id: "other")
            if !elsewhere.isEmpty {
                Section {
                    ForEach(elsewhere) { spool in
                        StudioSpoolRow(spool: spool, place: StudioSpoolPlace.text(spool, picked: printerSHA256, fleet: fleet), dimmed: true)
                            .accessibilityHint("Already in a printer.")
                    }
                } header: { StudioFormHeader("In a printer") }
            }
            if current != nil {
                Section {
                    Button("Don't track this slot") { if inventory.untrack(slot, printerSHA256: printerSHA256) { done() } }
                        .foregroundStyle(StudioColor.textPrimary)
                        .disabled(!inventory.canChange)
                        .accessibilityIdentifier("spool.picker.untrack")
                }
            }
        }
        .studioFormRow().studioFormSheet()
        .navigationTitle("Spool")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $creating) {
            StudioSpoolDetail(inventory: inventory, device: device, spoolID: nil, draft: StudioSpoolDraft(tray: tray, names: names),
                              slot: slot, tray: tray, filamentChoices: filamentChoices) { done() }
        }
        .studioNotice(inventory.issue, tone: .failure, identifier: "spools.issue")
        .accessibilityIdentifier("spool.picker")
    }

    @ViewBuilder private func pickable(_ title: String, _ list: [StudioSpool], id: String) -> some View {
        if !list.isEmpty {
            Section {
                ForEach(list) { spool in
                    Button {
                        if inventory.mount(spool.id, on: slot, printerSHA256: printerSHA256, tray: tray) { done() }
                    } label: { StudioSpoolRow(spool: spool, place: nil) }
                    .disabled(!inventory.canChange)
                    .accessibilityIdentifier("spool.picker." + id)
                }
            } header: { StudioFormHeader(title) }
        }
    }
}

/// The slot sheet's Spool card rows for a third-party spool: which spool is in the slot, and how
/// much is left on it (typed). Only this view observes the inventory.
struct StudioSpoolCardRows: View {
    @ObservedObject var inventory: StudioSpoolInventory
    let slot: StudioFilamentSlot
    let printerSHA256: String?
    let tray: StudioPrinterTray
    let choose: () -> Void

    private var spool: StudioSpool? { inventory.noteSpool(on: slot, printerSHA256: printerSHA256, tray: tray) }

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 10) {
                Text("In this slot").foregroundStyle(StudioColor.textPrimary)
                Spacer(minLength: 12)
                if let spool { SpoolDisc(colors: spool.colors, type: spool.colorType).frame(width: 18, height: 18).accessibilityHidden(true) }
                Text(spool.map { $0.name.isEmpty ? "Spool" : $0.name } ?? "Not tracked")
                    .foregroundStyle(spool == nil ? StudioColor.textSecondary : StudioColor.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
            }
            .font(.subheadline)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(printerSHA256 == nil)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("In this slot")
        .accessibilityValue(spool?.name ?? "Not tracked")
        .accessibilityIdentifier("filament.slot.spool")
        .studioSpoolFixtureProbe()
        if let spool {
            Divider()
            StudioGramsRow(title: "Filament left", grams: spool.remainingGrams, identifier: "filament.slot.spool.remaining",
                           readOnly: !inventory.canChange, approximate: !spool.measured) { grams in inventory.setRemaining(spool.id, grams: grams) }
            Divider()
            StudioSpoolNoteField(inventory: inventory, spoolID: spool.id)
        }
    }
}

/// Save against the original UUID even if the slot changes while editing.
/// The printer report never supplies this text and printer commands never read it.
struct StudioSpoolNoteField: View {
    @ObservedObject var inventory: StudioSpoolInventory
    let spoolID: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text("Spool note · This device only").font(.caption).foregroundStyle(StudioColor.textSecondary)
            TextField("Add a note", text: Binding(get: { inventory.spool(spoolID)?.note ?? "" }, set: { value in
                inventory.update(spoolID) { $0.note = value.isEmpty ? nil : value }
            }), axis: .vertical)
                .font(.subheadline).lineLimit(1...5)
                .disabled(!inventory.canChange)
                .accessibilityLabel("Spool note on this device")
                .accessibilityIdentifier("spool.note")
                .id(spoolID)
        }
    }
}

extension View {
    /// UI tests on the filament test printer only: an invisible count of every command that printer
    /// received, so a screen test can prove spool work sends nothing. A no-op in normal launches.
    @ViewBuilder func studioSpoolFixtureProbe() -> some View {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] != nil,
           ["filament", "filament-track-switch"].contains(ProcessInfo.processInfo.environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] ?? "") {
            background(alignment: .topLeading) {
                // Refreshed twice a second: the count changes without anything here redrawing.
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityLabel("Synthetic printer command count")
                        .accessibilityValue(String(StudioFilamentUIFixture.shared.sent.count))
                        .accessibilityIdentifier("spools.fixture.sent")
                }
                .allowsHitTesting(false)
            }
        } else {
            self
        }
        #else
        self
        #endif
    }
}
