import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Desktop's Save dialog name rules (SavePresetDialog::Item::update), for
/// feedback as the owner types. The engine checks again when it saves.
enum StudioPresetNameRules {
    struct Result: Equatable {
        var ok: Bool
        /// The name is one of the owner's presets: saving replaces it.
        var replace: Bool
        var message: String
    }

    static func check(_ name: String, existing: [StudioPreset]) -> Result {
        func refuse(_ message: String) -> Result { Result(ok: false, replace: false, message: message) }
        if name.isEmpty { return refuse("Enter a name") }
        if name.contains(where: { "<>[]:/\\|?*\"".contains($0) }) { return refuse("A name can't contain < > [ ] : / \\ | ? * \"") }
        if name.unicodeScalars.contains(where: { $0.value < 0x20 }) { return refuse("A name can't contain line breaks or tabs") }
        if name.first == " " || name.last == " " { return refuse("A name can't start or end with a space") }
        if name.first == "." { return refuse("A name can't start with a dot") }
        if name.utf8.count > 200 { return refuse("That name is too long") }
        if ["Default Setting", "Default Filament", "Default Printer"].contains(name) { return refuse("That name is reserved") }
        var replace = false
        let folded = name.lowercased()
        for preset in existing {
            if preset.name == name {
                if preset.origin == .system { return refuse("Built-in presets are read-only. Choose a new name for your copy.") }
                if preset.origin == .project { return refuse("A preset in this project already has this name") }
                replace = true
            } else if preset.name.lowercased() == folded {
                return refuse("\"\(preset.name)\" already exists; names can't differ only in capitals")
            } else if !preset.alias.isEmpty && preset.alias == name {
                return refuse("Another preset already uses this as its short name")
            }
        }
        return Result(ok: true, replace: replace, message: replace ? "\"\(name)\" already exists. Saving replaces it." : "")
    }

    /// The Save sheet's first name: the owner's own preset keeps its name
    /// (Save replaces it); any other gets " - Copy" before the " @…" part, so
    /// short names that cut at "@" still tell the copy from the original.
    static func defaultName(for preset: StudioPreset?, current: String) -> String {
        if preset?.origin == .user { return current }
        guard let at = current.range(of: " @") else { return current + " - Copy" }
        return current[..<at.lowerBound] + " - Copy" + current[at.lowerBound...]
    }
}

/// What the Save sheet saves: the process, or one project filament.
struct StudioPresetSaveRequest: Identifiable, Equatable {
    enum Scope: String { case process, filament }
    let scope: Scope
    /// 0-based project filament (filament scope only).
    var filament: Int?
    var id: String { scope.rawValue + (filament.map { "." + String($0) } ?? "") }
}

/// Save Preset As (desktop SavePresetDialog): a name with live checks, the
/// preset it is based on, and Save — or Replace for one of the owner's own.
struct StudioPresetSaveSheet: View {
    @ObservedObject var model: StudioModel
    let request: StudioPresetSaveRequest
    let close: () -> Void
    /// Called after a successful save, once the sheet has closed.
    var onSaved: (() -> Void)? = nil
    @State private var name = ""
    @State private var saving = false
    @FocusState private var focused: Bool

    private var presets: [StudioPreset] { request.scope == .process ? model.catalog.processes : model.catalog.filaments }
    private var current: String {
        switch request.scope {
        case .process: return model.selection.process
        case .filament:
            let filaments = model.selection.filaments
            return request.filament.flatMap { filaments.indices.contains($0) ? filaments[$0] : nil } ?? ""
        }
    }
    private var currentPreset: StudioPreset? { presets.first { $0.name == current } }
    private var title: String {
        request.scope == .process ? "Save process preset" : "Save filament \((request.filament ?? 0) + 1) preset"
    }
    private var check: StudioPresetNameRules.Result { StudioPresetNameRules.check(name, existing: presets) }
    /// The parent the file records (desktop save_current_preset).
    private var basedOn: String? {
        guard let preset = currentPreset else { return nil }
        if preset.origin == .user && name == preset.name { return preset.inherits.isEmpty ? nil : preset.inherits }
        let base = preset.origin == .system || (preset.origin == .user && preset.inherits.isEmpty)
        return base ? preset.name : (preset.inherits.isEmpty ? nil : preset.inherits)
    }
    private var changes: Int {
        let difference = model.presetDifference
        switch request.scope {
        case .process: return difference.process.entries.count
        case .filament:
            return request.filament.flatMap { difference.filaments.indices.contains($0) ? difference.filaments[$0].entries.count : nil } ?? 0
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Preset name", text: $name)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit(save)
                        .accessibilityIdentifier("preset.save.name")
                } footer: {
                    if !check.message.isEmpty {
                        Text(check.message).studioFont(.caption)
                            .foregroundStyle(check.ok ? StudioColor.textSecondary : StudioColor.dangerText)
                            .accessibilityIdentifier("preset.save.status")
                    }
                }
                .studioFormRow()
                Section {
                    LabeledContent("Based on") {
                        Text(basedOn ?? "Nothing (its own preset)").foregroundStyle(StudioColor.textValue)
                    }
                    LabeledContent("Your changes") {
                        Text(changes == 1 ? "1 setting" : "\(changes) settings").foregroundStyle(StudioColor.textValue)
                    }
                } footer: {
                    if currentPreset?.origin == .system {
                        Label("The built-in preset stays unchanged. Save a custom copy to reuse your settings.",
                              systemImage: "lock")
                            .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                            .accessibilityIdentifier("preset.save.builtin")
                    } else {
                        Text("Saved in Files › On My iPad › Polyform Slicer › Presets, in Bambu Studio's format.")
                            .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    }
                }
                .studioFormRow()
            }
            .studioFormSheet()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close).disabled(saving).keyboardShortcut(.cancelAction) }
                // The sheet's one primary action (calm sheets: a green capsule).
                ToolbarItem(placement: .confirmationAction) {
                    Button(check.replace ? "Replace" : currentPreset?.origin == .system ? "Save copy" : "Save", action: save)
                        .buttonStyle(.studioPrimary)
                        .disabled(!check.ok || saving)
                        .accessibilityIdentifier("preset.save.confirm")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .tint(StudioColor.textPrimary)
        .interactiveDismissDisabled(saving)
        .onAppear {
            name = StudioPresetNameRules.defaultName(for: currentPreset, current: current)
            focused = true
        }
    }

    private func save() {
        guard check.ok, !saving else { return }
        saving = true
        let name = name, replace = check.replace
        Task {
            let saved = await model.savePreset(request, name: name, replace: replace)
            saving = false
            if saved { close(); onSaved?() }
        }
    }
}

/// A third-party spool starts with a compatible material profile. Creating
/// it changes only the library; the parent browser still owns Apply/Cancel.
struct StudioNewFilamentSheet: View {
    @ObservedObject var model: StudioModel
    let printer: String
    let process: String
    let presets: [StudioPreset]
    let close: () -> Void
    let created: (String) async -> Void
    @State private var name = ""
    @State private var nameFocused = false
    @State private var base = ""
    @State private var choosingBase = false
    @State private var saving = false
    @State private var problem: String?

    private var bases: [StudioPreset] {
        presets.filter { $0.compatible && $0.origin == .system }
            .sorted { ($0.filamentVendor == "Generic" ? 0 : 1, $0.displayName, $0.name) <
                      ($1.filamentVendor == "Generic" ? 0 : 1, $1.displayName, $1.name) }
    }
    private var check: StudioPresetNameRules.Result { StudioPresetNameRules.check(name, existing: presets) }
    private var canCreate: Bool { check.ok && !check.replace && bases.contains { $0.name == base } && !saving && !model.busy }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: StudioSpace.x4) {
                        Text("Name").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                        StudioTextField(text: $name, title: "Filament name",
                                        identifier: "filament.create.name", contextIdentity: "filament.create.name",
                                        placeholderOverride: "For example, eSUN PLA+", isFocused: $nameFocused)
                    }
                    .padding(.vertical, StudioSpace.x4)
                    Button {
                        // Flush the native name and release its focus ownership
                        // before opening the picker.
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                        to: nil, from: nil, for: nil)
                        nameFocused = false
                        choosingBase = true
                    } label: {
                        HStack {
                            Text("Starting preset")
                            Spacer(minLength: 12)
                            Text(bases.first { $0.name == base }?.displayName ?? "Choose material…")
                                .foregroundStyle(StudioColor.textSecondary)
                                .multilineTextAlignment(.trailing)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(StudioColor.textTertiary)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("filament.create.base")
                } header: { Text("Your filament") } footer: {
                    Text("Choose the same material, such as Generic PLA or Generic PETG. You can tune its settings after creating your copy.")
                }
                .studioFormRow()
                Section {
                    LabeledContent("Printer", value: printer)
                } footer: {
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        Label("Built-in presets stay unchanged.", systemImage: "lock")
                        Text("Your name and settings stay in Polyform Slicer. The AMS uses the starting material, such as Generic PLA.")
                    }
                }
                .studioFormRow()
                if let problem {
                    Section { Text(problem).foregroundStyle(StudioColor.dangerText) }
                } else if !name.isEmpty && (!check.ok || check.replace) {
                    Section {
                        Text(check.replace ? "This name already exists. Choose another name." : check.message)
                            .foregroundStyle(StudioColor.dangerText)
                    }
                }
            }
            .studioFormSheet()
            .navigationDestination(isPresented: $choosingBase) {
                StudioFilamentBasePicker(presets: bases, selection: $base)
            }
            // Leaving for Starting preset must not restore this editor's
            // keyboard when the name form becomes visible again.
            .onDisappear { nameFocused = false }
            .navigationTitle("New filament preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { nameFocused = false; close() }.disabled(saving).keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        // Flush the current native name before validation and
                        // capture; focus-state updates alone run asynchronously.
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                        to: nil, from: nil, for: nil)
                        nameFocused = false
                        guard canCreate else { return }
                        let submittedName = name
                        let submittedBase = base
                        saving = true; problem = nil
                        Task {
                            let result = await model.createFilamentPreset(name: submittedName, base: submittedBase,
                                                                         printer: printer, process: process)
                            if let result {
                                await created(result)
                                saving = false
                                close()
                            } else {
                                saving = false
                                problem = model.error ?? "Couldn't create this preset. Try again."
                            }
                        }
                    }
                    .buttonStyle(.studioPrimary).disabled(!canCreate)
                    .accessibilityIdentifier("filament.create.confirm")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .tint(StudioColor.textPrimary)
        .interactiveDismissDisabled(saving)
    }
}

/// A full, searchable list avoids a long pop-up competing with the software
/// keyboard. Selection returns to the name form without saving anything.
private struct StudioFilamentBasePicker: View {
    let presets: [StudioPreset]
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var material = ""
    @FocusState private var searchFocused: Bool

    private var materials: [String] {
        Array(Set(presets.map(\.filamentType).filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var matches: [StudioPreset] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return presets.filter { preset in
            (material.isEmpty || preset.filamentType == material) &&
                (query.isEmpty || [preset.displayName, preset.filamentType, preset.filamentVendor]
                    .contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                searchField
                StudioMenuValue("Material", selection: $material,
                    options: [(value: "", label: "All materials")] + materials.map { (value: $0, label: $0) },
                    identifier: "filament.create.material")
            }
            .padding(.horizontal, StudioSpace.x16)
            .padding(.vertical, StudioSpace.x8)
            Divider().overlay(StudioColor.divider)
            List {
                if matches.isEmpty {
                    VStack(alignment: .leading, spacing: StudioSpace.x4) {
                        Text("No matching preset").studioFont(.bodyStrong)
                        Text("Try another material or clear your search.")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    }
                    .padding(.vertical, StudioSpace.x12)
                    .listRowSeparator(.hidden)
                } else {
                    let generic = matches.filter { $0.filamentVendor == "Generic" }
                    let other = matches.filter { $0.filamentVendor != "Generic" }
                    presetSection("Generic materials", presets: generic)
                    presetSection("Other built-in presets", presets: other)
                }
            }
            .listStyle(.plain)
            .contentMargins(.top, 0, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
            .studioFormSheet()
            .accessibilityIdentifier("filament.create.results")
        }
        .background(StudioColor.surface)
        .navigationTitle("Starting preset")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: material) { _, _ in searchFocused = false }
    }

    private var searchField: some View {
        HStack(spacing: StudioSpace.x8) {
            Image(systemName: "magnifyingglass").foregroundStyle(StudioColor.textSecondary)
                .accessibilityHidden(true)
            TextField("Search starting presets", text: $search)
                .studioFont(.body)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($searchFocused)
                .submitLabel(.search)
                .onSubmit { searchFocused = false }
                .accessibilityIdentifier("filament.create.search")
            if !search.isEmpty {
                StudioIconButton("Clear search", symbol: "xmark.circle.fill", identifier: "filament.create.search.clear") {
                    search = ""
                }
            }
        }
        .padding(.leading, StudioSpace.x12)
        .padding(.trailing, search.isEmpty ? StudioSpace.x12 : 0)
        .frame(minHeight: StudioSize.minimumTarget)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field))
    }

    @ViewBuilder private func presetSection(_ title: String, presets: [StudioPreset]) -> some View {
        if !presets.isEmpty {
            Section {
                ForEach(presets) { preset in
                    Button {
                        // End the native search session before returning to the name form.
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                        to: nil, from: nil, for: nil)
                        searchFocused = false
                        selection = preset.name
                        dismiss()
                    } label: {
                        HStack(spacing: StudioSpace.x12) {
                            Text(preset.displayName)
                                .studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Image(systemName: "checkmark")
                                .foregroundStyle(StudioColor.accent)
                                .opacity(selection == preset.name ? 1 : 0)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: StudioSize.settingRow)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets(top: StudioSpace.x4, leading: StudioSpace.x20,
                                              bottom: StudioSpace.x4, trailing: StudioSpace.x20))
                    .listRowBackground(StudioColor.surface)
                    .listRowSeparatorTint(StudioColor.divider)
                    .accessibilityLabel(preset.displayName)
                    .accessibilityAddTraits(selection == preset.name ? .isSelected : [])
                    .accessibilityIdentifier("filament.create.base." + preset.name)
                }
            } header: {
                Text(title).studioFont(.caption, weight: .semibold)
                    .foregroundStyle(StudioColor.textSecondary)
                    .textCase(nil)
            }
        }
    }
}

/// Files Import Presets… accepts: Bambu Studio's preset .json files and its
/// exported bundles (.bbscfg printer bundle, .bbsflmt filament bundle, .zip).
enum StudioPresetFile {
    static let printerBundle = UTType(importedAs: "com.bambulab.bambustudio.bbscfg", conformingTo: .zip)
    static let filamentBundle = UTType(importedAs: "com.bambulab.bambustudio.bbsflmt", conformingTo: .zip)
    static let contentTypes: [UTType] = [.json, .zip, printerBundle, filamentBundle]
}

/// What an import did: the presets now in the folder and the files left out.
struct StudioPresetImportResult: Equatable, Identifiable {
    let id = UUID()
    var imported: [String]
    var skipped: [StudioPresetProblem]
    /// Files left out only because the owner already has a preset of that name.
    var replaceable: Int { skipped.filter { $0.reason == "Already in your presets" }.count }

    var title: String {
        imported.isEmpty ? "No presets imported" : imported.count == 1 ? "Imported 1 preset" : "Imported \(imported.count) presets"
    }
    var message: String {
        let left = skipped.prefix(6).map { $0.file + ": " + $0.reason }
        let more = skipped.count > 6 ? ["…and \(skipped.count - 6) more"] : []
        return (left + more).joined(separator: "\n")
    }
}

/// Desktop's unsaved-changes dialog on a preset switch (UnsavedChangesDialog):
/// each changed setting with your value and the new preset's, a Keep switch
/// per setting, then Keep, Use preset values, or Save as Preset First.
struct StudioPresetSwitchSheet: View {
    @ObservedObject var model: StudioModel
    let change: StudioPresetSwitch
    let offersSaveFirst: Bool
    /// The values to keep on the new presets; nil takes the presets' own values.
    let apply: ([String: String]?) -> Void
    let saveFirst: () -> Void
    let close: () -> Void
    @State private var dropped: Set<String> = []

    private var rows: [StudioPresetEdits.Row] { change.edits.rows(model.settingDefinitions) }

    /// "Switching to 0.16mm High Quality" (and the filaments that change).
    private var destination: String {
        var names: [String] = []
        if change.proposed.process != model.selection.process {
            names.append(model.catalog.processes.first { $0.name == change.proposed.process }?.displayName ?? change.proposed.process)
        }
        for (index, name) in change.proposed.filaments.enumerated()
        where !model.selection.filaments.indices.contains(index) || model.selection.filaments[index] != name {
            names.append("filament \(index + 1): " + (model.catalog.filaments.first { $0.name == name }?.displayName ?? name))
        }
        return names.isEmpty ? "Switching presets" : "Switching to " + names.joined(separator: ", ")
    }
    private var keptCount: Int { rows.filter { $0.movable && !dropped.contains($0.key) }.count }

    /// The new preset's name for a value ("0.16mm High Quality", or the
    /// filament's new preset), so "Yours: 5 · 0.16mm High Quality: 2" can't
    /// read as a preset called "New preset 2".
    private func presetName(filament: Int?) -> String {
        if let filament {
            guard change.proposed.filaments.indices.contains(filament) else { return "New preset" }
            let name = change.proposed.filaments[filament]
            return model.catalog.filaments.first { $0.name == name }?.displayName ?? name
        }
        if change.proposed.process != model.selection.process {
            return model.catalog.processes.first { $0.name == change.proposed.process }?.displayName ?? change.proposed.process
        }
        return "New preset"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(rows) { row in
                        Toggle(isOn: Binding(get: { row.movable && !dropped.contains(row.key) },
                                             set: { if $0 { dropped.remove(row.key) } else { dropped.insert(row.key) } })) {
                            label(row)
                        }
                        .tint(StudioColor.accent)
                        .disabled(!row.movable)
                        .accessibilityIdentifier("preset.switch.row." + row.key)
                    }
                } header: {
                    StudioFormHeader(destination)
                } footer: {
                    Text("Kept settings move to the new preset. The others take its values.")
                        .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                }
                .studioFormRow()
            }
            .studioFormSheet()
            .navigationTitle(change.edits.question)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close).keyboardShortcut(.cancelAction) } }
            .safeAreaInset(edge: .bottom) { buttons }
        }
        // Opaque, so the canvas doesn't blur through the values.
        .presentationBackground(StudioColor.surface)
        .tint(StudioColor.textPrimary)
        .accessibilityIdentifier("preset.switch.sheet")
    }

    private func label(_ row: StudioPresetEdits.Row) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text(row.title).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
            ForEach(Array(row.values.enumerated()), id: \.offset) { _, value in
                Text((value.filament.map { "Filament \($0 + 1)  ·  " } ?? "")
                     + "Yours: \(value.yours)  ·  \(presetName(filament: value.filament)): \(value.preset)")
                    .studioFont(.footnote, monospacedDigits: true)
                    .foregroundStyle(StudioColor.textSecondary)
            }
            if !row.movable {
                Text("Can't move: the new preset has a different nozzle layout.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
            }
        }
    }

    private var buttons: some View {
        VStack(spacing: StudioSpace.x8) {
            if keptCount > 0 {
                Button(keptCount == 1 ? "Keep 1 change" : "Keep \(keptCount) changes") {
                    apply(change.edits.keeping(except: dropped))
                }
                .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: true))
                .accessibilityIdentifier("preset.switch.keep")
            }
            // With nothing kept, "Use preset values" is the sheet's one answer.
            Button("Use preset values") { apply(nil) }
                .buttonStyle(StudioCapsuleButtonStyle(kind: keptCount > 0 ? .secondary : .primary, fullWidth: true))
                .accessibilityIdentifier("preset.switch.discard")
            if offersSaveFirst {
                Button("Save as preset first…", action: saveFirst)
                    .buttonStyle(StudioCapsuleButtonStyle(kind: .quiet, fullWidth: true))
                    .accessibilityIdentifier("preset.switch.save")
            }
        }
        .padding(.horizontal, StudioSpace.x20).padding(.vertical, StudioSpace.x12)
        .background(StudioColor.surface)
        .overlay(alignment: .top) { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }
    }
}

/// Desktop "Compare presets" (DiffPresetDialog): two presets of one type
/// and every setting where they differ, with both values.
struct StudioPresetComparison: Equatable {
    struct Row: Equatable, Identifiable {
        let key: String
        let title: String
        /// The desktop page and group it sits in ("Speed · Acceleration").
        let category: String
        let left: String
        let right: String
        var order = Int.max
        var id: String { key }
    }
    var rows: [Row] = []
    /// Rows by their desktop page and group, in desktop order.
    var sections: [(title: String, rows: [Row])] {
        var result: [(title: String, rows: [Row])] = []
        for row in rows {
            if let index = result.firstIndex(where: { $0.title == row.category }) { result[index].rows.append(row) }
            else { result.append((row.category, [row])) }
        }
        return result
    }

    init(_ value: [String: Any], definitions: [StudioSettingDefinition]) {
        let byKey = Dictionary(definitions.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let places = Self.places
        rows = (value["rows"] as? [[String: Any]] ?? []).compactMap { row in
            guard let key = row["key"] as? String else { return nil }
            let definition = byKey[key], place = places[key]
            return Row(key: key, title: place?.title ?? definition?.title ?? key,
                       category: place?.section ?? definition?.category ?? "",
                       left: Self.shown(row["left"] as? String ?? "", definition), right: Self.shown(row["right"] as? String ?? "", definition),
                       order: place?.order ?? Int.max)
        }
        .sorted { ($0.order, $0.category, $0.title) < ($1.order, $1.category, $1.title) }
    }

    /// Where each setting sits on the desktop's pages: "Page · Group", its
    /// row's words ("Overhang speed 10%" where one row holds several), and
    /// the desktop order.
    static let places: [String: (section: String, title: String, order: Int)] = {
        guard let layout = StudioDesktopSettingsLayout.bundled else { return [:] }
        var result: [String: (section: String, title: String, order: Int)] = [:]
        var order = 0
        for page in layout.pages.sorted(by: { $0.order < $1.order }) {
            for group in page.groups {
                for row in group.rows {
                    for option in row.options where result[option.key] == nil {
                        let title = row.options.count > 1 && !option.label.isEmpty && option.label != row.label
                            ? row.label + " " + option.label : (row.label.isEmpty ? option.label : row.label)
                        result[option.key] = (page.title + " · " + group.title, title, order)
                        order += 1
                    }
                }
            }
        }
        return result
    }()

    /// Booleans as words, enums by their label, "nil" (not set) as a dash;
    /// a value per nozzle shows once when they agree ("4000 mm/s²"), else
    /// each in turn ("4000 / 5000 mm/s²").
    static func shown(_ value: String, _ definition: StudioSettingDefinition?) -> String {
        if value.isEmpty || value == "nil" { return "—" }
        guard let definition else { return value }
        if let coordinates = StudioDisplayFormat.pointSummary(value, type: definition.type) { return coordinates }
        // String vectors use the desktop's quoted semicolon serialization;
        // scalar strings (including G-code) must never be parsed as vectors.
        if definition.type == "strings" {
            guard var entries = StudioSettingStringVectorCodec.decode(value), !entries.isEmpty else { return value }
            if entries.count > 1, Set(entries).count == 1 { entries = [entries[0]] }
            return entries.map { $0.isEmpty ? "“”" : $0 }.joined(separator: " / ")
        }
        let vectors: Set<String> = ["floats", "ints", "percents", "floats_or_percents", "bools", "enums"]
        var parts = vectors.contains(definition.type) ? value.split(separator: ",", omittingEmptySubsequences: false).map(String.init) : [value]
        if parts.count > 1, Set(parts).count == 1 { parts = [parts[0]] }
        let words = parts.map { part -> String in
            if part.isEmpty || part == "nil" { return "—" }
            if definition.type == "bool" || definition.type == "bools" { return part == "1" ? "On" : part == "0" ? "Off" : part }
            if let choice = definition.enumChoices.first(where: { $0.value == part }) { return choice.label }
            return part
        }
        let joined = words.joined(separator: " / ")
        let unit = definition.key == "filament_cost" ? "per kg" : definition.unit
        let plain = unit.isEmpty || ["bool", "bools", "enum", "enums", "string", "strings"].contains(definition.type)
            || (!vectors.contains(definition.type) && value.contains(","))
            // A value that already carries its unit ("25%") doesn't get it twice.
            || words.allSatisfy { $0 == "—" || $0.hasSuffix(unit) }
        return plain ? joined : joined + " " + unit
    }
}

struct StudioPresetCompareSheet: View {
    @ObservedObject var model: StudioModel
    /// "process", "filament" or "printer".
    let type: String
    let presets: [StudioPreset]
    @State var left: String
    @State var right: String
    let close: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var comparison: StudioPresetComparison?
    @State private var loadedRequest: Request?
    @State private var loading = false

    private struct Request: Equatable {
        let type: String
        let left: String
        let right: String
    }
    private var request: Request { Request(type: type, left: left, right: right) }
    private func displayName(_ name: String) -> String { presets.first { $0.name == name }?.displayName ?? name }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let stacked = dynamicTypeSize.isAccessibilitySize || geometry.size.width < 640
                let contentWidth = max(1, geometry.size.width - StudioSpace.x20 * 2)
                VStack(alignment: .leading, spacing: 0) {
                    selectors(stacked: stacked)
                        .padding(StudioSpace.x20)
                    Divider().overlay(StudioColor.divider)
                    comparisonContent(stacked: stacked, width: contentWidth)
                }
                .background(StudioColor.surface)
            }
            .navigationTitle("Compare presets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: close).buttonStyle(.studioSecondary)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("preset.compare.close")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .presentationSizing(.page)
        .presentationBackground(StudioColor.surface)
        .tint(StudioColor.textPrimary)
        .task(id: request) {
            let requested = request
            loading = true
            comparison = nil
            loadedRequest = nil
            let result = await model.comparePresets(type: requested.type, left: requested.left, right: requested.right)
            // The read may complete after a newer choice canceled this task.
            // Never label the old values with the newly selected preset names.
            guard !Task.isCancelled, requested == request else { return }
            comparison = result
            loadedRequest = requested
            loading = false
        }
    }

    private func selectors(stacked: Bool) -> some View {
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    picker("Preset A", id: "left", selection: $left)
                    HStack(alignment: .center, spacing: StudioSpace.x8) {
                        Text("Preset B").studioFont(.caption).foregroundStyle(StudioColor.textMuted)
                            .accessibilityIdentifier("preset.compare.right.heading")
                        Spacer(minLength: 0)
                        swapButton
                    }
                    picker("Preset B", id: "right", selection: $right, showsTitle: false)
                }
            } else {
                HStack(alignment: .center, spacing: StudioSpace.x12) {
                    picker("Preset A", id: "left", selection: $left)
                    swapButton
                    picker("Preset B", id: "right", selection: $right)
                }
            }
        }
    }

    private var swapButton: some View {
        StudioIconButton("Swap presets", symbol: "arrow.left.arrow.right", identifier: "preset.compare.swap") {
            swap(&left, &right)
        }
        .background(StudioColor.control, in: RoundedRectangle(cornerRadius: StudioRadius.control))
    }

    @ViewBuilder private func comparisonContent(stacked: Bool, width: CGFloat) -> some View {
        if loading || loadedRequest != request {
            HStack(spacing: StudioSpace.x8) {
                ProgressView()
                Text("Comparing presets…").studioFont(.rowLabel)
            }
            .foregroundStyle(StudioColor.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("preset.compare.loading")
        } else if let comparison {
            if comparison.rows.isEmpty {
                Text("These presets have the same values.")
                    .studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(StudioSpace.x20)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: StudioSpace.x16, pinnedViews: [.sectionHeaders]) {
                        Text(comparison.rows.count == 1 ? "1 difference" : "\(comparison.rows.count) differences")
                            .studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                            .accessibilityIdentifier("preset.compare.count")
                        Section {
                            ForEach(comparison.sections, id: \.title) { section in
                                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                                    Text(section.title)
                                        .studioFont(.caption, weight: .semibold)
                                        .foregroundStyle(StudioColor.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    VStack(spacing: 0) {
                                        ForEach(section.rows) { row in
                                            comparisonRow(row, stacked: stacked, width: width - StudioSpace.x12 * 2)
                                                .padding(StudioSpace.x12)
                                            if row.id != section.rows.last?.id {
                                                Divider().overlay(StudioColor.divider).padding(.horizontal, StudioSpace.x12)
                                            }
                                        }
                                    }
                                    .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile))
                                }
                            }
                        } header: {
                            if !stacked {
                                columnHeadings(width: width - StudioSpace.x12 * 2)
                                    .padding(.horizontal, StudioSpace.x12)
                                    .padding(.vertical, StudioSpace.x8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(StudioColor.surface)
                            }
                        }
                    }
                    .padding(StudioSpace.x20)
                }
                .accessibilityIdentifier("preset.compare.results")
            }
        } else {
            Text("Couldn't compare these presets. Choose another preset or reopen comparison.")
                .studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(StudioSpace.x20)
                .accessibilityIdentifier("preset.compare.failure")
        }
    }

    private func columnHeadings(width: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x12) {
            Text("Setting").frame(width: settingWidth(width), alignment: .leading)
            Text("A").frame(width: valueWidth(width), alignment: .leading)
            Text("B").frame(width: valueWidth(width), alignment: .leading)
        }
        .studioFont(.caption, weight: .semibold)
        .foregroundStyle(StudioColor.textMuted)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Setting, Preset A, Preset B")
        .accessibilityIdentifier("preset.compare.heading")
    }

    private func settingWidth(_ width: CGFloat) -> CGFloat { max(1, (width - StudioSpace.x12 * 2) * 0.42) }
    /// Both value columns use the same explicit width in every row. Letting
    /// HStack negotiate their minimums shifted H2C's long per-nozzle lists
    /// sideways; those values must wrap inside their own column instead.
    private func valueWidth(_ width: CGFloat) -> CGFloat {
        max(1, (width - settingWidth(width) - StudioSpace.x12 * 2) / 2)
    }

    private func comparisonRow(_ row: StudioPresetComparison.Row, stacked: Bool, width: CGFloat) -> some View {
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    Text(row.title).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                    stackedValue("A", value: row.left, emphasized: false)
                    stackedValue("B", value: row.right, emphasized: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x12) {
                    Text(row.title).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                        .frame(width: settingWidth(width), alignment: .leading)
                    value(row.left, emphasized: false).frame(width: valueWidth(width), alignment: .leading)
                    value(row.right, emphasized: true).frame(width: valueWidth(width), alignment: .leading)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.title)
        .accessibilityValue("Preset A \(row.left), Preset B \(row.right)")
        .accessibilityIdentifier("preset.compare.row." + row.key)
    }

    private func value(_ text: String, emphasized: Bool) -> some View {
        Text(text)
            .studioFont(.footnote, weight: emphasized ? .semibold : .regular, monospacedDigits: true)
            .foregroundStyle(emphasized ? StudioColor.textValue : StudioColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func stackedValue(_ title: String, value text: String, emphasized: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x12) {
            Text(title).studioFont(.caption, weight: .semibold).foregroundStyle(StudioColor.textMuted)
            value(text, emphasized: emphasized)
        }
    }

    /// The native menu retains origin groups, stable choice IDs and its spoken
    /// value. Choosing either side changes only the local comparison binding.
    private func picker(_ title: String, id: String, selection: Binding<String>, showsTitle: Bool = true) -> some View {
        typealias Entry = StudioNativeMenuButton.Entry
        var entries: [Entry] = []
        var actions: [String: () -> Void] = [:]
        let selected = selection.wrappedValue
        let prefix = "preset.compare." + id + ".choice."
        for origin in StudioPresetOrigin.allCases {
            let group = presets.filter { $0.origin == origin }
            guard !group.isEmpty else { continue }
            let choices = group.map { preset -> Entry in
                let key = prefix + origin.rawValue + "." + preset.name
                actions[key] = { selection.wrappedValue = preset.name }
                return .action(.init(id: key, title: preset.displayName, selected: preset.name == selected))
            }
            entries.append(.group(id: "preset.compare." + id + "." + origin.rawValue,
                                  title: origin.title, inline: true, children: choices))
        }
        return VStack(alignment: .leading, spacing: StudioSpace.x4) {
            if showsTitle { Text(title).studioFont(.caption).foregroundStyle(StudioColor.textMuted) }
            HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x8) {
                Text(displayName(selected)).studioFont(.rowLabel, weight: .semibold)
                    .foregroundStyle(StudioColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                    .foregroundStyle(StudioColor.textMuted)
            }
        }
        .padding(StudioSpace.x12)
        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field))
        .overlay { RoundedRectangle(cornerRadius: StudioRadius.field).strokeBorder(StudioColor.fieldBorder, lineWidth: 0.5) }
        .allowsHitTesting(false).accessibilityHidden(true)
        .overlay {
            StudioNativeMenuButton(entries: entries, actions: actions,
                accessibilityLabel: title, accessibilityValue: displayName(selected),
                identifier: "preset.compare." + id)
        }
    }
}
