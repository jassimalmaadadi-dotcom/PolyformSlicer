import SwiftUI
import UIKit

/// Native text leaves keep the actual glyph drawing and accessibility bounds
/// together. SwiftUI's Dynamic Type environment can differ from UIKit's trait.
@MainActor struct StudioProfileWrappingText: UIViewRepresentable {
    let text: String
    let style: UIFont.TextStyle
    let weight: UIFont.Weight?
    let color: UIColor
    let maximumLines: Int
    let identifier: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.legibilityWeight) private var legibilityWeight

    init(_ text: String, style: UIFont.TextStyle, weight: UIFont.Weight? = nil,
         color: UIColor = .label, maximumLines: Int = 0, identifier: String) {
        self.text = text; self.style = style; self.weight = weight
        self.color = color; self.maximumLines = maximumLines; self.identifier = identifier
    }

    static func category(for size: DynamicTypeSize) -> UIContentSizeCategory {
        switch size {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        @unknown default: return .large
        }
    }

    func makeUIView(context: Context) -> Label {
        let label = Label()
        label.backgroundColor = .clear
        label.isAccessibilityElement = true
        label.lineBreakMode = .byWordWrapping
        label.adjustsFontSizeToFitWidth = false
        // Font changes follow the SwiftUI environment exactly; UIKit must not
        // apply a second scale from its potentially different trait category.
        label.adjustsFontForContentSizeCategory = false
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: Label, context: Context) {
        let bold = legibilityWeight == .bold || (legibilityWeight == nil && UIAccessibility.isBoldTextEnabled)
        let category = Self.category(for: dynamicTypeSize)
        let traits = UITraitCollection { traits in
            traits.preferredContentSizeCategory = category
            traits.legibilityWeight = bold ? .bold : .regular
        }
        let preferred = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
        let font = weight.map {
            UIFont(descriptor: preferred.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: $0.rawValue]]), size: 0)
        } ?? preferred
        if label.text != text { label.text = text }
        if label.font != font { label.font = font }
        if label.numberOfLines != maximumLines { label.numberOfLines = maximumLines }
        label.lineBreakMode = maximumLines == 0 ? .byWordWrapping : .byTruncatingTail
        label.textColor = color
        label.accessibilityIdentifier = identifier
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Label, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.intrinsicContentSize.width
        guard width.isFinite, width > 0 else { return nil }
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: size.height)
    }

    final class Label: UILabel {
        private static let verticalInset: CGFloat = 2
        override var intrinsicContentSize: CGSize {
            let size = super.intrinsicContentSize
            guard text?.isEmpty == false else { return size }
            let width = preferredMaxLayoutWidth > 0 ? preferredMaxLayoutWidth : size.width
            let height = max(size.height, typographicHeight(width: width))
            return CGSize(width: size.width, height: ceil(max(height, font.lineHeight)) + 2 * Self.verticalInset)
        }
        override func sizeThatFits(_ size: CGSize) -> CGSize {
            let measured = super.sizeThatFits(size)
            guard text?.isEmpty == false else { return measured }
            let height = max(measured.height, typographicHeight(width: size.width))
            return CGSize(width: measured.width, height: ceil(max(height, font.lineHeight)) + 2 * Self.verticalInset)
        }

        private func typographicHeight(width: CGFloat) -> CGFloat {
            guard width.isFinite, width > 0, let text, !text.isEmpty, let font else { return 0 }
            let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byWordWrapping
            let storage = NSTextStorage(string: text,attributes: [.font: font,.paragraphStyle: paragraph])
            let layout = NSLayoutManager()
            let container = NSTextContainer(size: CGSize(width: width,height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            container.lineBreakMode = .byWordWrapping
            container.maximumNumberOfLines = numberOfLines
            layout.addTextContainer(container); storage.addLayoutManager(layout)
            layout.ensureLayout(for: container)
            let glyphs = layout.glyphRange(for: container)
            // Include both line fragments (font leading) and actual fallback
            // glyph extents. UILabel's fitting size remains a separate lower bound.
            return max(layout.usedRect(for: container).maxY,
                       layout.boundingRect(forGlyphRange: glyphs,in: container).maxY)
        }
        override func drawText(in rect: CGRect) {
            super.drawText(in: rect.insetBy(dx: 0, dy: Self.verticalInset))
        }
    }
}

/// Familiar Prepare entry points share one pending profile transaction.
enum StudioProfileSection: String, CaseIterable, Identifiable {
    case printer = "Printer", filament = "Filament", process = "Process"
    var id: String { rawValue }
}

/// Exact pending replacements caused by a process choice. Presentation only;
/// compatible-identity matching remains in StudioProfileChoice.
struct StudioProfileMaterialChange: Equatable, Identifiable {
    let index: Int
    let previous: String
    let replacement: String
    var id: Int { index }

    static func between(_ previous: [String], and updated: [String], retaining pending: [Self] = []) -> [Self] {
        zip(previous, updated).enumerated().compactMap { index, names in
            // A later process may keep a previous automatic replacement. Keep
            // its original identity visible until the user changes that slot
            // explicitly, or automatic matching returns to the original name.
            let original = pending.first { $0.index == index }?.previous ?? names.0
            return original == names.1 ? nil : Self(index: index, previous: original, replacement: names.1)
        }
    }
}


/// Pure displayed-choice derivation. The key contains only the bounded setup
/// (at most 32 slots/nozzle assignments), not the thousands of preset records.
struct StudioProfileFilamentProjection {
    struct Key: Equatable {
        let draft: ProfileSelection
        let material: Int
        let query: String
        let vendor: String
        let type: String
        let showUnsupported: Bool
        var localeIdentifier = Locale.current.identifier
    }
    struct Family: Identifiable {
        let id: String, title: String, origin: String
        let presets: [StudioPreset]
    }
    let vendors: [String], types: [String]
    let filtered: [StudioPreset], families: [Family], unsupported: [StudioPreset]
    let compatibleCount: Int
    let familiesByOrigin: [String: [Family]]

    static func make(catalog: ProfileCatalogState, key: Key) -> Self {
        let draft = key.draft
        let material = min(max(0,key.material),max(0,draft.filaments.count-1))
        let selected = draft.filaments.indices.contains(material) ? draft.filaments[material] : ""
        let printer = catalog.printers.first { $0.name == draft.printer }
        let variants: [String]
        if draft.filamentMapMode.isAutomatic {
            variants = printer?.nozzleCapabilities.enumerated().flatMap { index, capability -> [String] in
                guard draft.nozzleConfiguration.indices.contains(index) else { return [] }
                let configured = draft.nozzleConfiguration[index]
                return capability.flows.filter { flow in configured.contains { $0.count > 0 && $0.volumeType == flow.value } }.map(\.variant)
            } ?? []
        } else if draft.filamentMap.indices.contains(material),
                  let printer, printer.nozzleCapabilities.indices.contains(draft.filamentMap[material]-1),
                  draft.nozzleConfiguration.indices.contains(draft.filamentMap[material]-1) {
            let head = draft.filamentMap[material]-1
            let flow = draft.filamentVolumeMap.indices.contains(material) ? draft.filamentVolumeMap[material] : -1
            variants = printer.nozzleCapabilities[head].flows.filter { choice in
                choice.value == flow && draft.nozzleConfiguration[head].contains { $0.volumeType == choice.value && $0.count > 0 }
            }.prefix(1).map(\.variant)
        } else { variants = [] }
        func compatible(_ preset: StudioPreset) -> Bool {
            preset.compatible && variants.contains { preset.filamentExtruderVariants.contains($0) }
        }
        let browsable = catalog.filaments.filter { key.showUnsupported || $0.name == selected || compatible($0) }
        let vendors = Array(Set(browsable.map(\.filamentVendor).filter { !$0.isEmpty })).sorted()
        let types = Array(Set(browsable.filter { key.vendor.isEmpty || $0.filamentVendor == key.vendor }
            .map(\.filamentType).filter { !$0.isEmpty })).sorted()
        let filtered = browsable.filter { preset in
            if !key.query.isEmpty {
                return [preset.name,preset.alias,preset.filamentVendor,preset.filamentType]
                    .contains { $0.localizedCaseInsensitiveContains(key.query) }
            }
            return (key.vendor.isEmpty || preset.filamentVendor == key.vendor) &&
                (key.type.isEmpty || preset.filamentType == key.type)
        }.sorted { $0.name < $1.name }
        let supported = filtered.filter(compatible)
        let families = Dictionary(grouping: supported, by: { $0.originTitle + "|" + $0.displayName })
            .compactMap { id,presets -> Family? in
                guard let first = presets.first else { return nil }
                return Family(id: id,title: first.displayName,origin: first.originTitle,presets: presets)
            }.sorted { $0.title < $1.title }
        return Self(vendors: vendors,types: types,filtered: filtered,families: families,
                    unsupported: filtered.filter { !compatible($0) },compatibleCount: supported.count,
                    familiesByOrigin: Dictionary(grouping: families,by: \.origin))
    }
}

/// The sheet replaces this immutable owner for EVERY accepted catalogue
/// update, including user-preset import/create/rename/delete. No deep equality
/// or hashing is needed; one current derived result is retained per owner.
final class StudioProfileBrowserCatalog {
    let id = UUID()
    let value: ProfileCatalogState
    private var key: StudioProfileFilamentProjection.Key?
    private var cached: StudioProfileFilamentProjection?
    init(_ value: ProfileCatalogState) { self.value = value }
    func projection(for key: StudioProfileFilamentProjection.Key) -> (value: StudioProfileFilamentProjection, built: Bool) {
        if self.key == key, let cached { return (cached,false) }
        let value = StudioProfileFilamentProjection.make(catalog: self.value,key: key)
        self.key = key; cached = value; return (value,true)
    }
}

#if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
@MainActor enum StudioProfileProjectionDiagnostics {
    // Nil in production: no row enumeration, publication or UI state is added.
    static var observerForTesting: ((ObjectIdentifier, UUID, StudioProfileFilamentProjection.Key, Bool, Bool) -> Void)?
}
#endif

struct StudioProfileSheet: View {
    @ObservedObject var model: StudioModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var draft: ProfileSelection
    /// The applied filament this sheet removes (with objects, one at a time).
    @State private var removedMaterial: Int?
    @State private var availableSource: StudioProfileBrowserCatalog
    private var available: ProfileCatalogState {
        get { availableSource.value }
        nonmutating set { availableSource = StudioProfileBrowserCatalog(newValue) }
    }
    /// Rename… / Delete… on the owner's own presets.
    @State private var renamingPreset: StudioPreset?
    @State private var renameText = ""
    @State private var deletingPreset: StudioPreset?
    @State private var creatingFilament = false
    @State private var importingPresets = false
    @State private var presetImport: StudioPresetImportResult?
    @State private var presetImportURLs: [URL] = []
    @State private var section: StudioProfileSection
    @State private var materialIndex = 0
    @State private var loading = false
    @State private var applying = false
    @State private var search = ""
    @State private var filamentSearch = ""
    @State private var searchPresented = false
    // Keep compact search chrome through keyboard-only dismissal. Ending the
    // native search presentation clears its query, so Done owns layout separately.
    @State private var searchLayoutActive = false
    @FocusState private var searchFocused: Bool
    @State private var showUnsupported = false
    @State private var expandedPrinter: String?
    @State private var nozzleConfigurationExpanded = false
    @State private var filamentVendor = ""
    @State private var filamentType = ""
    @State private var filamentRoutingExpanded = false
    @State private var expandedFilamentFamilies = Set<String>()
    @State private var notice: String?
    /// The Apply that would replace applied edits, waiting for an answer.
    @State private var presetSwitch: StudioPresetSwitch?
    @State private var checkedSelection = ""
    @State private var compatibilityCheckFailed = false
    @State private var compatibilityCheckAttempts = 0
    @State private var processMaterialChanges: [StudioProfileMaterialChange] = []
    @State private var reviewScrollTarget: String?
    @State private var reviewScrollRequest = 0
    @State private var baselineRevision: UInt64
    /// A printer chosen from the sidebar dropdown; re-matched and reviewed here.
    @State private var pendingPrinter: String?
    private let plates = ["Textured PEI Plate", "High Temp Plate", "Cool Plate", "Engineering Plate", "Supertack Plate"]
    private let choiceInsets = EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)

    init(model: StudioModel, startingSection: StudioProfileSection, startingMaterialIndex: Int = 0,
         addingFilament: Bool = false, startingPrinter: String? = nil) {
        self.model = model
        _pendingPrinter = State(initialValue: startingPrinter)
        let appended = addingFilament ? Self.appendingMaterial(to: model.selection) : nil
        let initialSelection = appended ?? model.selection
        _filamentRoutingExpanded = State(initialValue: model.routingState.globalRequiresRepair || model.profileMappingIssue != nil)
        _baselineRevision = State(initialValue: model.profileRevision)
        _draft = State(initialValue: initialSelection)
        _availableSource = State(initialValue: StudioProfileBrowserCatalog(model.catalog))
        _section = State(initialValue: appended == nil ? startingSection : .filament)
        _materialIndex = State(initialValue: appended == nil ? startingMaterialIndex : initialSelection.filaments.count - 1)
        _expandedPrinter = State(initialValue: model.catalog.printers.first { $0.name == model.selection.printer }?.printerGroupID)
        _nozzleConfigurationExpanded = State(initialValue: StudioProfileChoice.nozzleIssue(model.selection,
            printer: model.catalog.printers.first { $0.name == model.selection.printer }) != nil)
        if appended == nil, model.selection.filaments.indices.contains(startingMaterialIndex),
           let preset = model.catalog.filaments.first(where: { $0.name == model.selection.filaments[startingMaterialIndex] }) {
            _filamentVendor = State(initialValue: preset.filamentVendor)
            _filamentType = State(initialValue: preset.filamentType)
            _expandedFilamentFamilies = State(initialValue: [preset.originTitle + "|" + preset.displayName])
        }
    }

    private var selectionKey: String { draft.printer + "\u{1f}" + draft.process }
    private var selectedPrinter: StudioPreset? { available.printers.first { $0.name == draft.printer } }
    private var nozzleCount: Int { max(1, selectedPrinter?.nozzleCount ?? 1) }
    private var nozzleIssue: String? { StudioProfileChoice.nozzleIssue(draft, printer: selectedPrinter) }
    private var stale: Bool { model.profileRevision != baselineRevision }
    private var compatible: Bool {
        !loading && !stale && checkedSelection == selectionKey && nozzleIssue == nil &&
        available.printers.contains { $0.name == draft.printer && $0.compatible } &&
        available.processes.contains { $0.name == draft.process && $0.compatible } &&
        !draft.filaments.isEmpty && draft.filaments.allSatisfy { name in available.filaments.contains { $0.name == name && $0.compatible } } &&
        draft.filaments.indices.allSatisfy { StudioProfileChoice.materialIssue(draft, index: $0, choices: available) == nil }
    }
    private var activeMaterial: Int { min(max(0, materialIndex), max(0, draft.filaments.count - 1)) }
    private var selectedMaterial: String { draft.filaments.indices.contains(activeMaterial) ? draft.filaments[activeMaterial] : "" }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !searchLayoutActive { scopeTabs }
                if section == .filament && !dynamicTypeSize.isAccessibilitySize {
                    if !searchLayoutActive && draft.filaments.count > 1 { materialTabs }
                    filamentBrowserHeader
                    Divider()
                }
                ScrollViewReader { proxy in
                    List {
                        // At accessibility sizes the setup summary and filters
                        // scroll with the choices, so a fixed header cannot
                        // compress their labels into overlapping rows.
                        if section == .filament && dynamicTypeSize.isAccessibilitySize {
                            Section {
                                if !searchLayoutActive && draft.filaments.count > 1 { materialTabs }
                                filamentBrowserHeader
                            }.listRowInsets(EdgeInsets())
                        }
                        compatibilityRecoveryContent
                        dependentMaterialChangesContent
                        switch section {
                        case .printer: printerContent
                        case .filament:
                            if !searchLayoutActive { customFilamentContent }
                            filamentContent
                        case .process: processContent
                        }
                        statusContent
                        userPresetsContent
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(StudioColor.surface)
                    .font(.subheadline)
                    .environment(\.defaultMinListRowHeight, StudioTheme.minimumTarget)
                    .listSectionSpacing(8)
                    .scrollDismissesKeyboard(.interactively)
                    .accessibilityIdentifier("profiles.choices")
                    // Filament grouping is the last row: opening it would otherwise unfold its
                    // controls below the sheet's edge, as if nothing happened.
                    .onChange(of: filamentRoutingExpanded) { _, expanded in
                        guard expanded else { return }
                        Task { @MainActor in
                            await Task.yield()
                            withAnimation { proxy.scrollTo("profiles.review.filament-routing", anchor: .top) }
                        }
                    }
                    .onChange(of: reviewScrollRequest) { _, _ in
                        guard let target = reviewScrollTarget else { return }
                        // The requested section and disclosure must first exist
                        // in the List, including when Review stays on this slot.
                        Task { @MainActor in
                            await Task.yield()
                            withAnimation { proxy.scrollTo(target, anchor: .top) }
                        }
                    }
                }
            }
            .searchable(text: $search, isPresented: $searchPresented, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: section == .printer ? "Search printers" : section == .filament ? "Search filaments" : "Search process presets")
            .searchFocused($searchFocused)
            .onChange(of: searchFocused) { _, focused in
                if focused { searchLayoutActive = true }
            }
            .onChange(of: searchPresented) { _, presented in
                if !presented { searchLayoutActive = false }
            }
            .task(id: search) {
                // Filament search filters ~2,000 presets: wait for a pause in
                // typing (clearing applies at once).
                if !search.isEmpty { try? await Task.sleep(for: .milliseconds(150)); guard !Task.isCancelled else { return } }
                filamentSearch = search
            }
            .navigationTitle(section.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .presetSwitchConfirmation($presetSwitch, model: model) { dismiss() }
            .sheet(isPresented: $creatingFilament) {
                StudioNewFilamentSheet(model: model, printer: draft.printer, process: draft.process,
                    presets: available.filaments, close: { creatingFilament = false }) { name in
                    let target = activeMaterial
                    await reloadAfterPresetChange()
                    guard draft.filaments.indices.contains(target), !stale else { return }
                    draft.filaments[target] = name
                    processMaterialChanges.removeAll { $0.index == target }
                    search = ""; filamentSearch = ""
                    if activeMaterial == target { focusFilamentFilters() }
                }
            }
            .fileImporter(isPresented: $importingPresets, allowedContentTypes: StudioPresetFile.contentTypes,
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): if !urls.isEmpty { importPresets(urls) }
                case .failure(let error): notice = error.localizedDescription
                }
            }
            .alert(presetImport?.title ?? "", isPresented: Binding(get: { presetImport != nil }, set: { if !$0 { presetImport = nil } }),
                   presenting: presetImport) { result in
                if result.replaceable > 0 {
                    Button("Replace my presets", role: .destructive) { importPresets(presetImportURLs, replace: true) }
                    Button("Keep mine", role: .cancel) {}
                } else { Button("OK", role: .cancel) {} }
            } message: { result in Text(result.message) }
            .alert("Rename preset", isPresented: Binding(get: { renamingPreset != nil }, set: { if !$0 { renamingPreset = nil } }),
                   presenting: renamingPreset) { preset in
                TextField("Name", text: $renameText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Rename") {
                    let name = renameText.trimmingCharacters(in: .newlines), type = presetType
                    Task {
                        if await model.renamePreset(preset.name, to: name, type: type) { await reloadAfterPresetChange() }
                    }
                }
                .disabled(!StudioPresetNameRules.check(renameText, existing: available.processes + available.filaments + available.printers).ok
                          || renameText == preset.name)
                Button("Cancel", role: .cancel) {}
            } message: { preset in
                let check = StudioPresetNameRules.check(renameText, existing: available.processes + available.filaments + available.printers)
                Text(renameText == preset.name || check.ok && !check.replace ? "Its file in Files › Polyform Slicer › Presets is renamed too."
                     : check.replace ? "\"\(renameText)\" already exists" : check.message)
            }
            .confirmationDialog(deletingPreset.map { "Delete \u{201C}\($0.name)\u{201D}?" } ?? "",
                                isPresented: Binding(get: { deletingPreset != nil }, set: { if !$0 { deletingPreset = nil } }),
                                titleVisibility: .visible, presenting: deletingPreset) { preset in
                Button("Delete preset", role: .destructive) {
                    let type = presetType
                    Task { if await model.deletePreset(preset.name, type: type) { await reloadAfterPresetChange() } }
                }
                Button("Cancel", role: .cancel) {}
            } message: { preset in
                Text("This removes the preset file from this iPad. It can't be undone."
                     + (preset.origin == .user && preset.isRoot && section == .filament
                        ? " If a spool on your printer is set to this preset, set that slot again." : ""))
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(model.busy || loading)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("profiles.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.routingState.globalRequiresRepair ? "Repair grouping" : "Apply") {
                        // One tap applies once; a second tap while it runs does nothing.
                        guard !applying else { return }
                        applying = true
                        Task {
                            defer { applying = false }
                            // Desktop asks before a preset switch replaces applied edits.
                            let edits = await model.presetEdits(for: draft)
                            if !edits.isEmpty {
                                presetSwitch = StudioPresetSwitch(proposed: draft, expectedRevision: baselineRevision, edits: edits)
                                return
                            }
                            if await model.selectProfiles(draft, expectedRevision: baselineRevision, removingFilament: removedMaterial) { dismiss() }
                        }
                    }
                        .buttonStyle(.studioPrimary)
                        .disabled(!compatible || model.busy || applying)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("profiles.apply")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .topBarTrailing) {
                    if searchLayoutActive {
                        Button { finishSearch() } label: {
                            Text("Done").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                            .accessibilityLabel("Finish searching")
                            .accessibilityIdentifier("profiles.search.done")
                    } else if section != .printer {
                        Menu {
                            Toggle("Show unsupported presets", isOn: $showUnsupported).tint(StudioColor.accent)
                        } label: {
                            Image(systemName: "line.3.horizontal.decrease").frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                            .accessibilityLabel("Filter presets").accessibilityIdentifier("profiles.filters")
                    }
                }
            }
            .disabled(model.busy || loading)
            .task {
                await refreshInitialChoices()
                if let printer = pendingPrinter {
                    pendingPrinter = nil
                    await choosePrinter(printer)
                }
            }
            .onChange(of: section) { _, _ in search = ""; finishSearch() }
            .onChange(of: materialIndex) { _, _ in focusFilamentFilters() }
            .onChange(of: filamentVendor) { _, _ in
                if !filamentType.isEmpty && !filamentTypes.contains(filamentType) { filamentType = "" }
            }
        }
        // Neutral tint: green is only the Apply capsule (fix 1).
        .tint(StudioColor.textPrimary)
        .presentationDetents([.large])
        .presentationBackground(StudioColor.surface)
        .interactiveDismissDisabled(model.busy || loading || draft != model.selection)
    }

    /// Keyboard focus may end during an interactive List scroll. Keep the
    /// compact search structure until the owner explicitly leaves the search
    /// session; the query and pending profile values are not changed here.
    private func finishSearch() {
        searchFocused = false
        searchLayoutActive = false
    }

    private var scopeTabs: some View {
        HStack(spacing: 0) {
            ForEach(StudioProfileSection.allCases) { item in
                Button { section = item } label: {
                    VStack(spacing: 0) {
                        // Calm tabs: neutral 2 pt underline and a semibold label (fix 1).
                        Text(item.rawValue).studioFont(.tab, weight: section == item ? .semibold : .regular)
                            .foregroundStyle(section == item ? StudioColor.textPrimary : StudioColor.textSecondary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                        Rectangle().fill(section == item ? StudioColor.textPrimary : .clear).frame(height: 2)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("profiles.section." + item.rawValue.lowercased())
                .accessibilityAddTraits(section == item ? .isSelected : [])
            }
        }
        .background(StudioColor.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }
    }

    private var materialTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(draft.filaments.indices, id: \.self) { index in
                    Button { materialIndex = index; search = "" } label: {
                        HStack(spacing: StudioSpace.x8) {
                            materialSwatch(index)
                            Text("\(index + 1)").studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                        }
                        .padding(.horizontal, StudioSpace.x16).frame(minWidth: 64, minHeight: 44)
                        .contentShape(Rectangle())
                        // The slot being edited is a neutral selected row (fix 1).
                        .background(activeMaterial == index ? StudioColor.selectedRow : .clear,
                                    in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Filament \(index + 1), \(materialName(draft.filaments[index]))")
                    .accessibilityIdentifier("profiles.filament.slot.\(index + 1)")
                    .accessibilityAddTraits(activeMaterial == index ? .isSelected : [])
                }
            }.padding(.horizontal, 16).padding(.vertical, 2)
        }
    }

    @ViewBuilder private var printerContent: some View {
        Section("Selected printer") {
            HStack(spacing: 12) {
                Image(systemName: "printer").foregroundStyle(StudioColor.textSecondary).frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(selectedPrinter?.printerGroupTitle ?? draft.printer).fontWeight(.semibold)
                    Text(selectedPrinter?.nozzleLabel ?? "Choose a printer preset").font(.caption).foregroundStyle(StudioColor.textSecondary)
                }
                Spacer(minLength: 8)
                Image(systemName: selectedPrinter?.compatible == true ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(selectedPrinter?.compatible == true ? StudioColor.success : StudioColor.warning)
            }.frame(minHeight: 44)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("profiles.printer.current")
                .accessibilityValue(draft.printer)
        }
        if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nozzleConfigurationContent
            Section {
                let usable = plates.filter { !StudioSidebar.plateUnsupported($0, printerModel: selectedPrinter?.printerModel) }
                Picker("Plate type", selection: $draft.bedType) {
                    if !usable.contains(draft.bedType) { Text(draft.bedType + " (not for this printer)").tag(draft.bedType) }
                    ForEach(usable, id: \.self) { Text($0).tag($0) }
                }.frame(minHeight: 44)
                    .accessibilityIdentifier("profiles.plate")
            }
        }
        let groups = printerGroups
        if groups.isEmpty { Section { ContentUnavailableView.search(text: search) } }
        ForEach(originTitles, id: \.self) { origin in
            let matches = groups.filter { $0.origin == origin }
            if !matches.isEmpty {
                Section(origin) {
                    ForEach(matches) { group in
                        DisclosureGroup(isExpanded: Binding(get: { expandedPrinter == group.id }, set: { expandedPrinter = $0 ? group.id : nil })) {
                            ForEach(group.variants) { preset in
                                Button { finishSearch(); Task { await choosePrinter(preset.name) } } label: {
                                    choiceRow(group.variants.filter { $0.nozzleLabel == preset.nozzleLabel }.count > 1 ? preset.displayName : preset.nozzleLabel,
                                              detail: preset.nozzleCount > 1 ? "\(preset.nozzleCount) nozzles" : nil,
                                              selected: draft.printer == preset.name, enabled: preset.compatible)
                                }
                                .buttonStyle(.plain).disabled(!preset.compatible)
                                .listRowInsets(choiceInsets)
                                .accessibilityIdentifier("profiles.printer." + preset.name)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "printer").foregroundStyle(StudioColor.textSecondary).frame(width: 24)
                                Text(group.title).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                if group.variants.contains(where: { $0.name == draft.printer }) {
                                    Image(systemName: "checkmark").foregroundStyle(StudioColor.textPrimary)
                                }
                            }.frame(minHeight: 44)
                                .accessibilityIdentifier("profiles.model." + group.id)
                        }.listRowInsets(choiceInsets)
                    }
                }
            }
        }
    }

    @ViewBuilder private var nozzleConfigurationContent: some View {
        Section {
            DisclosureGroup(isExpanded: $nozzleConfigurationExpanded) {
                nozzleConfigurationControls
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Nozzle configuration")
                    Text(nozzleIssue ?? "Flow types and installed counts for slicing")
                        .font(.caption).foregroundStyle(nozzleIssue == nil ? StudioColor.textSecondary : StudioColor.warning)
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("profiles.nozzle.configuration")
            }.id("profiles.review.nozzles")
        } footer: {
            if nozzleConfigurationExpanded {
                Text("Choose Custom grouping to set each filament's nozzle.")
            }
        }
    }

    @ViewBuilder private var nozzleConfigurationControls: some View {
        Group {
            ForEach(selectedPrinter?.nozzleCapabilities ?? []) { capability in
                let index = capability.logicalExtruder - 1
                let configured = draft.nozzleConfiguration.indices.contains(index) ? draft.nozzleConfiguration[index] : []
                if capability.maximumCount == 1 {
                    Picker(nozzleTitle(capability.logicalExtruder), selection: Binding(get: {
                        draft.nozzleVolumeTypes.indices.contains(index) ? draft.nozzleVolumeTypes[index] : -1
                    }, set: { value in
                        setNozzleConfiguration(index, entries: [StudioNozzleCount(volumeType: value, count: configured.contains { $0.count > 0 } ? 1 : 0)], mode: value)
                    })) {
                        let current = draft.nozzleVolumeTypes.indices.contains(index) ? draft.nozzleVolumeTypes[index] : -1
                        if current == 2 { Text("Mixed flow types").tag(2) }
                        else if !capability.flows.contains(where: { $0.value == current }) {
                            Text("Review configuration").tag(current)
                        }
                        ForEach(capability.flows) { flow in Text(flow.label).tag(flow.value) }
                    }.frame(minHeight: 44)
                        .accessibilityIdentifier("profiles.nozzle.\(capability.logicalExtruder).flow")
                    Toggle("Use \(nozzleTitle(capability.logicalExtruder))", isOn: Binding(get: {
                        configured.contains { $0.count > 0 }
                    }, set: { enabled in
                        let mode = draft.nozzleVolumeTypes.indices.contains(index) ? draft.nozzleVolumeTypes[index] : capability.defaultVolumeType
                        setNozzleConfiguration(index, entries: [StudioNozzleCount(volumeType: mode, count: enabled ? 1 : 0)], mode: mode)
                    })).tint(StudioColor.accent).accessibilityIdentifier("profiles.nozzle.\(capability.logicalExtruder).enabled")
                        .disabled(!draft.nozzleVolumeTypes.indices.contains(index) || !capability.flows.contains { $0.value == draft.nozzleVolumeTypes[index] })
                } else {
                    DisclosureGroup {
                        Picker("All nozzles", selection: Binding(get: {
                            draft.nozzleVolumeTypes.indices.contains(index) ? draft.nozzleVolumeTypes[index] : -1
                        }, set: { flow in
                            guard flow != 2 else { return }
                            guard configured.allSatisfy({ $0.count >= 0 && $0.count <= capability.maximumCount }) else {
                                notice = "Review the nozzle counts before changing all flow types."; return
                            }
                            let total = configured.reduce(0) { $0 + $1.count }
                            guard total <= capability.maximumCount else {
                                notice = "Reduce the configured nozzle count before changing all flow types."; return
                            }
                            setNozzleConfiguration(index, entries: [StudioNozzleCount(volumeType: flow, count: total)], mode: flow)
                        })) {
                            let mode = draft.nozzleVolumeTypes.indices.contains(index) ? draft.nozzleVolumeTypes[index] : -1
                            if mode == 2 { Text("Mixed flow types").tag(2) }
                            else if !capability.flows.contains(where: { $0.value == mode }) {
                                Text("Review configuration").tag(mode)
                            }
                            ForEach(capability.flows) { flow in Text(flow.label).tag(flow.value) }
                        }.frame(minHeight: 44)
                            .accessibilityIdentifier("profiles.nozzle.\(capability.logicalExtruder).flow")
                        ForEach(capability.flows) { flow in
                            Stepper(value: Binding(get: {
                                configured.first { $0.volumeType == flow.value }?.count ?? 0
                            }, set: { count in
                                var entries = configured.filter { $0.volumeType != flow.value }
                                entries.append(StudioNozzleCount(volumeType: flow.value, count: count))
                                setNozzleConfiguration(index, entries: entries.sorted { $0.volumeType < $1.volumeType })
                            }), in: 0...max(0, capability.maximumCount)) {
                                HStack { Text(flow.label); Spacer(); Text("\(configured.first { $0.volumeType == flow.value }?.count ?? 0)").monospacedDigit() }
                            }.frame(minHeight: 44)
                                .accessibilityIdentifier("profiles.nozzle.\(capability.logicalExtruder).count.\(flow.value)")
                        }
                        Text("Configure up to \(capability.maximumCount) nozzles in total.").font(.caption).foregroundStyle(StudioColor.textSecondary)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(nozzleTitle(capability.logicalExtruder))
                            Text(configured.isEmpty ? "Choose flow types and counts" : configured.map {
                                "\($0.count) × \(StudioNozzleFlow.label($0.volumeType))"
                            }.joined(separator: ", ")).font(.caption).foregroundStyle(StudioColor.textSecondary)
                        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("profiles.nozzle.\(capability.logicalExtruder).configuration")
                    }
                }
            }
            Button("Use printer nozzle defaults") {
                if let selectedPrinter {
                    draft.nozzleConfiguration = StudioProfileChoice.defaultNozzles(for: selectedPrinter)
                    draft.nozzleVolumeTypes = StudioProfileChoice.defaultNozzleModes(for: selectedPrinter)
                }
            }.accessibilityIdentifier("profiles.nozzle.defaults")
            if let nozzleIssue { Label(nozzleIssue, systemImage: "exclamationmark.triangle").foregroundStyle(StudioColor.warning) }
        }
    }

    private func setNozzleConfiguration(_ index: Int, entries: [StudioNozzleCount], mode: Int? = nil) {
        while draft.nozzleConfiguration.count <= index { draft.nozzleConfiguration.append([]) }
        while draft.nozzleVolumeTypes.count <= index { draft.nozzleVolumeTypes.append(-1) }
        draft.nozzleConfiguration[index] = entries
        let activeFlows = entries.filter { $0.count > 0 }
        if let mode { draft.nozzleVolumeTypes[index] = mode }
        else if activeFlows.count > 1 { draft.nozzleVolumeTypes[index] = 2 }
        else if draft.nozzleVolumeTypes[index] != 2, let flow = activeFlows.first { draft.nozzleVolumeTypes[index] = flow.volumeType }
    }

    private func nozzleTitle(_ number: Int) -> String {
        let titles = StudioDesktopSettingsLayout.bundled?.extruderTitlesByPrinterModel[selectedPrinter?.printerModel ?? ""] ?? []
        return titles.indices.contains(number - 1) ? titles[number - 1] : "Nozzle \(number)"
    }

    @ViewBuilder private var filamentContent: some View {
        // Preset selection is the primary task. Keep routing in one expandable
        // row, and leave the list entirely to matches during an active search.
        // Hiding these controls never changes their shared draft values.
        filamentPresetRows.id("profiles.review.filament-presets")
        if searchLayoutActive {
            // The keyboard leaves little vertical space on an 11-inch iPad.
            // Keep search metadata scrollable, after the actionable results.
            Section { filamentSearchMetadata }.listRowInsets(choiceInsets)
        }
        // Grouping decides which nozzle prints each filament: a one-nozzle printer has no choice to make
        // (the sidebar hides it too), unless a saved project's grouping needs repair.
        if filamentQuery.isEmpty && !searchLayoutActive && (nozzleCount > 1 || filamentRoutingExpanded) {
            Section {
                DisclosureGroup(isExpanded: $filamentRoutingExpanded) {
                    filamentRoutingControls
                } label: {
                    HStack(spacing: 12) {
                        Text("Filament grouping")
                        Spacer(minLength: 4)
                        Text(draft.filamentMapMode.title).foregroundStyle(StudioColor.textSecondary)
                            .multilineTextAlignment(.trailing)
                    }.frame(minHeight: 44)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("profiles.filament.routing")
                }.id("profiles.review.filament-routing")
            } footer: {
                if let issue = StudioProfileChoice.materialIssue(draft, index: activeMaterial, choices: available) {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(StudioColor.warning)
                }
            }
        }
    }

    @ViewBuilder private var filamentRoutingControls: some View {
        Group {
            Picker("Filament grouping", selection: $draft.filamentMapMode) {
                ForEach(StudioFilamentMappingMode.allCases) { mode in
                    if mode != .customNozzles || draft.filamentMapMode == .customNozzles {
                        if mode != .quality || selectedPrinter?.mappingModes.contains(mode.rawValue) == true || draft.filamentMapMode == .quality {
                            // Convenience uses the connected printer's spools; without
                            // them the slice says so plainly (grouping editor rule).
                            Text(mode.title).tag(mode)
                                .disabled(mode == .customNozzles)
                        }
                    }
                }
            }.frame(minHeight: 44).accessibilityIdentifier("profiles.filament.grouping")
                .disabled(!model.routingState.editable)
        }
        Group {
            if model.routingState.globalRequiresRepair {
                Text("The nozzle setup needs fixing.")
            } else if draft.filamentMapMode == .custom {
                Text("Assign each filament to a nozzle and flow for this plate.")
            } else if draft.filamentMapMode == .customNozzles {
                Text("Set per filament. Choose Custom to change.")
            } else {
                Text("Set when you slice.")
            }
        }.font(.caption).foregroundStyle(StudioColor.textSecondary)
        Group {
            if draft.filamentMapMode == .custom, nozzleCount > 1 || !draft.filamentMap.indices.contains(activeMaterial) || draft.filamentMap[activeMaterial] != 1 {
                Picker("Nozzle", selection: Binding(get: {
                    draft.filamentMap.indices.contains(activeMaterial) ? draft.filamentMap[activeMaterial] : -1
                }, set: { value in
                    while draft.filamentMap.count < draft.filaments.count { draft.filamentMap.append(-1) }
                    guard draft.filamentMap.indices.contains(activeMaterial) else { return }
                    draft.filamentMap[activeMaterial] = value
                })) {
                    let current = draft.filamentMap.indices.contains(activeMaterial) ? draft.filamentMap[activeMaterial] : -1
                    if !(1...nozzleCount).contains(current) { Text("Choose a nozzle").tag(current) }
                    ForEach(1...nozzleCount, id: \.self) { number in
                        Text(nozzleTitle(number)).tag(number)
                    }
                }.frame(minHeight: 44).accessibilityIdentifier("profiles.filament.nozzle")
            }
            if draft.filamentMapMode == .custom {
                Picker("Flow", selection: Binding(get: { activeFlow }, set: { value in
                while draft.filamentVolumeMap.count < draft.filaments.count { draft.filamentVolumeMap.append(-1) }
                if draft.filamentVolumeMap.indices.contains(activeMaterial) { draft.filamentVolumeMap[activeMaterial] = value }
            })) {
                if !configuredFlows.contains(where: { $0.value == activeFlow }) {
                    Text(activeFlow < 0 ? "Choose a flow type" : StudioNozzleFlow.label(activeFlow) + " (unavailable)").tag(activeFlow)
                }
                ForEach(configuredFlows) { flow in Text(flow.label).tag(flow.value) }
                }.frame(minHeight: 44).accessibilityIdentifier("profiles.filament.flow")
            } else {
                LabeledContent("Nozzle and flow", value: draft.filamentMapMode.isAutomatic ? "Assigned during slicing" : "Project nozzle assignment")
                    .frame(minHeight: 44).accessibilityIdentifier("profiles.filament.automatic-assignment")
            }
            if let issue = StudioProfileChoice.materialIssue(draft, index: activeMaterial, choices: available) {
                Label(issue, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(StudioColor.warning)
            }
        }
        Group {
            if model.hasObjects { Text("Existing filament slots keep their part and paint assignments.") }
        }.font(.caption).foregroundStyle(StudioColor.textSecondary)
    }

    private var activeFlow: Int { draft.filamentVolumeMap.indices.contains(activeMaterial) ? draft.filamentVolumeMap[activeMaterial] : -1 }
    private var configuredFlows: [StudioNozzleFlow] {
        guard draft.filamentMap.indices.contains(activeMaterial) else { return [] }
        let index = draft.filamentMap[activeMaterial] - 1
        guard let selectedPrinter, selectedPrinter.nozzleCapabilities.indices.contains(index),
              draft.nozzleConfiguration.indices.contains(index) else { return [] }
        return selectedPrinter.nozzleCapabilities[index].flows.filter { flow in
            draft.nozzleConfiguration[index].contains { $0.volumeType == flow.value && $0.count > 0 }
        }
    }
    private var filamentBrowserHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                if draft.filaments.count == 1 && !searchLayoutActive {
                    Button { materialIndex = 0 } label: {
                        HStack(spacing: 4) {
                            materialSwatch(0)
                            Text("1").font(.caption.bold())
                        }.frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel("Filament 1, \(materialName(selectedMaterial))")
                        .accessibilityIdentifier("profiles.filament.slot.1")
                        .accessibilityAddTraits(.isSelected)
                }
                HStack(spacing: 8) {
                    if draft.filaments.count > 1 || searchLayoutActive { materialSwatch(activeMaterial) }
                    if searchLayoutActive {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("Filament \(activeMaterial + 1)").font(.caption).foregroundStyle(StudioColor.textSecondary)
                                Text(selectedMaterial.isEmpty ? "Choose a preset below" : materialName(selectedMaterial))
                                    .font(.subheadline.weight(.semibold))
                            }.fixedSize(horizontal: true, vertical: false)
                            selectedFilamentSummary
                        }
                    } else {
                        selectedFilamentSummary
                    }
                }.fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44, alignment: .leading)
                    .layoutPriority(1)
                    .accessibilityElement(children: .ignore).accessibilityAddTraits(.isStaticText)
                    .accessibilityLabel("Filament \(activeMaterial + 1) preset, " + (selectedMaterial.isEmpty ? "Choose a preset below" : materialName(selectedMaterial)))
                    .accessibilityIdentifier("profiles.filament.current")
                    .accessibilityValue(selectedMaterial)
                Spacer(minLength: 0)
                if !searchLayoutActive {
                    Button {
                        addMaterial()
                    } label: {
                        Label("Add", systemImage: "plus").font(.subheadline)
                            .fixedSize(horizontal: true, vertical: true)
                            .frame(minWidth: 54, minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Add filament")
                        .accessibilityIdentifier("profiles.filament.add")
                        .disabled(draft.filaments.count >= 32 || draft.filamentMapMode == .customNozzles)
                    if draft.filaments.count > 1 {
                        Menu {
                            Button(role: .destructive) { removeActiveMaterial() } label: {
                                Label("Remove filament \(activeMaterial + 1)", systemImage: "minus.circle")
                            }.disabled(materialRemovalIssue != nil)
                                .accessibilityIdentifier("profiles.filament.remove")
                            if let materialRemovalIssue { Text(materialRemovalIssue) }
                        } label: {
                            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44).contentShape(Rectangle())
                        }.accessibilityLabel("Filament \(activeMaterial + 1) actions")
                            .accessibilityIdentifier("profiles.filament.actions")
                    }
                }
            }
            if filamentQuery.isEmpty && !searchLayoutActive {
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    StudioProfileFilterPicker(
                        title: "Vendor", emptyTitle: "All vendors", selection: $filamentVendor,
                        options: filamentVendors, enabled: !model.busy && !loading,
                        owner: ObjectIdentifier(model), revision: model.profileRevision,
                        accessibilityLabel: "Filament vendor filter", identifier: "profiles.filament.vendor")
                        .equatable()
                    StudioProfileFilterPicker(
                        title: "Material", emptyTitle: "All materials", selection: $filamentType,
                        options: filamentTypes, enabled: !model.busy && !loading,
                        owner: ObjectIdentifier(model), revision: model.profileRevision,
                        accessibilityLabel: "Filament material filter", identifier: "profiles.filament.type")
                        .equatable()
                    Button {
                        filamentVendor = ""; filamentType = ""; search = ""
                    } label: {
                        Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("Reset filament filters and search")
                        .accessibilityIdentifier("profiles.filament.clear-filters")
                }
            }
            if !searchLayoutActive { filamentSearchMetadata }
        }.padding(.horizontal, StudioSpace.x16).padding(.bottom, StudioSpace.x8)
            .background(StudioColor.surface)
    }

    private var filamentSearchMetadata: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !filamentQuery.isEmpty {
                Text("Searching all vendors and materials").font(.caption).foregroundStyle(StudioColor.textSecondary)
                    .frame(minHeight: 18, alignment: .leading).accessibilityIdentifier("profiles.filament.search-all")
            }
            let printer = available.printers.first { $0.name == draft.printer }?.displayName ?? draft.printer
            let compatibleCount = filamentProjection.compatibleCount
            StudioProfileWrappingText("\(compatibleCount) compatible \(compatibleCount == 1 ? "preset" : "presets") · \(printer)",
                style: .caption1, color: StudioColor.uiColor(.textSecondary), identifier: "profiles.filament.result-count")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var selectedFilamentSummary: some View {
        VStack(alignment: .leading, spacing: 2) {
            StudioProfileWrappingText("Filament \(activeMaterial + 1) preset", style: .caption1,
                color: StudioColor.uiColor(.textSecondary), identifier: "profiles.filament.summary-caption")
            StudioProfileWrappingText(selectedMaterial.isEmpty ? "Choose a preset below" : materialName(selectedMaterial),
                style: .subheadline, weight: .semibold, maximumLines: dynamicTypeSize.isAccessibilitySize ? 0 : 2,
                identifier: "profiles.filament.summary-value")
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var materialRemovalIssue: String? {
        if draft.filamentMapMode == .customNozzles { return "Individual nozzle assignments must be kept." }
        // Desktop's Delete filament: its objects and paint move to filament 1,
        // one applied filament at a time.
        if model.hasObjects && activeMaterial < model.selection.filaments.count {
            if removedMaterial != nil { return "Apply this change first, then remove another filament." }
            if draft.filaments.count != model.selection.filaments.count { return "Apply the added filament first, then remove this one." }
        }
        return nil
    }

    /// The filament search, applied 150 ms after typing pauses.
    private var filamentQuery: String { filamentSearch.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var filamentProjection: StudioProfileFilamentProjection {
        let key = StudioProfileFilamentProjection.Key(draft: draft,material: activeMaterial,query: filamentQuery,
            vendor: filamentVendor,type: filamentType,showUnsupported: showUnsupported)
        let result = availableSource.projection(for: key)
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        StudioProfileProjectionDiagnostics.observerForTesting?(ObjectIdentifier(model),availableSource.id,key,result.built,checkedSelection == selectionKey && !loading)
        #endif
        return result.value
    }
    private var filamentVendors: [String] { filamentProjection.vendors }
    private var filamentTypes: [String] { filamentProjection.types }

    @ViewBuilder private var filamentPresetRows: some View {
        // Header, filters and rows share one exact-input result across redraws.
        let projection = filamentProjection
        let filtered = projection.filtered
        let unsupported = projection.unsupported
        let showOriginHeadings = !searchLayoutActive || projection.familiesByOrigin.count > 1 || !unsupported.isEmpty
        if filtered.isEmpty {
            Section {
                ContentUnavailableView("No matching filaments", systemImage: "line.3.horizontal.decrease.circle",
                                       description: Text("Choose another vendor or material, or search all filaments."))
            }
        }
        ForEach(originTitles, id: \.self) { origin in
            let matches = projection.familiesByOrigin[origin] ?? []
            if !matches.isEmpty {
                Section {
                    ForEach(matches) { family in
                        if family.presets.count == 1, let preset = family.presets.first {
                            filamentChoice(preset, showIdentity: false)
                        } else {
                            DisclosureGroup(isExpanded: Binding(get: {
                                !filamentQuery.isEmpty || expandedFilamentFamilies.contains(family.id)
                            }, set: { expanded in
                                if expanded { expandedFilamentFamilies.insert(family.id) }
                                else { expandedFilamentFamilies.remove(family.id) }
                            })) {
                                ForEach(family.presets) { filamentChoice($0, showIdentity: true) }
                            } label: {
                                choiceRow(family.title, detail: "\(family.presets.count) presets",
                                          selected: family.presets.contains { $0.name == selectedMaterial }, enabled: true)
                                    .accessibilityIdentifier("profiles.filament.family." + family.id)
                            }.listRowInsets(choiceInsets)
                        }
                    }
                } header: {
                    if showOriginHeadings { Text(origin) }
                }
            }
        }
        if !unsupported.isEmpty {
            Section("Unsupported presets") {
                ForEach(unsupported) { preset in
                    choiceRow(preset.displayName, detail: "Not compatible with this setup", selected: selectedMaterial == preset.name, enabled: false)
                        .listRowInsets(choiceInsets)
                        .accessibilityIdentifier("profiles.unsupported." + preset.name)
                }
            }
        }
    }

    private func filamentChoice(_ preset: StudioPreset, showIdentity: Bool) -> some View {
        Button {
            guard draft.filaments.indices.contains(activeMaterial) else { return }
            draft.filaments[activeMaterial] = preset.name
            processMaterialChanges.removeAll { $0.index == activeMaterial }
            focusFilamentFilters()
            finishSearch()
        } label: {
            choiceRow(preset.displayName, detail: showIdentity ? preset.name : nil,
                      selected: selectedMaterial == preset.name, enabled: true)
        }.buttonStyle(.plain).listRowInsets(choiceInsets)
            .accessibilityIdentifier("profiles.preset." + preset.name)
            .contextMenu { userPresetActions(preset) }
    }

    /// Rename… and Delete… for the owner's own presets (long press or
    /// secondary click). A preset this project or this setup uses is
    /// switched away from first, so history never names a missing preset.
    @ViewBuilder private func userPresetActions(_ preset: StudioPreset) -> some View {
        if preset.origin == .user {
            let inUse = [model.selection.printer, model.selection.process, draft.printer, draft.process].contains(preset.name)
                || model.selection.filaments.contains(preset.name) || draft.filaments.contains(preset.name)
            Button("Rename…", systemImage: "pencil") { renameText = preset.name; renamingPreset = preset }
                .disabled(inUse || model.busy)
            Button("Delete…", systemImage: "trash", role: .destructive) { deletingPreset = preset }
                .disabled(inUse || preset.usedBy > 0 || model.busy)
            if inUse { Text("In use: choose another preset to change it") }
            else if preset.usedBy > 0 { Text(preset.usedBy == 1 ? "1 of your presets is based on it" : "\(preset.usedBy) of your presets are based on it") }
        }
    }

    private var presetType: String {
        switch section { case .printer: return "printer"; case .filament: return "filament"; case .process: return "process" }
    }

    private func reloadAfterPresetChange() async {
        if let choices = await model.choices(printer: draft.printer, process: draft.process) { available = choices }
    }

    private func focusFilamentFilters() {
        // A new slot must show every compatible brand and material, rather
        // than inheriting a filter from the previously selected spool.
        guard let preset = available.filaments.first(where: { $0.name == selectedMaterial }) else {
            filamentVendor = ""; filamentType = ""
            return
        }
        filamentVendor = preset.filamentVendor
        filamentType = preset.filamentType
        expandedFilamentFamilies.insert(preset.originTitle + "|" + preset.displayName)
    }

    @ViewBuilder private var processContent: some View {
        presetRows(items: available.processes.sorted { $0.name < $1.name }, selected: draft.process, aliases: true) { value in
            Task { await chooseProcess(value) }
        }
    }

    @ViewBuilder private func presetRows(items: [StudioPreset], selected: String, aliases: Bool, choose: @escaping (String) -> Void) -> some View {
        let filtered = items.filter { preset in
            (showUnsupported || preset.compatible || preset.name == selected) &&
            (search.isEmpty || preset.name.localizedCaseInsensitiveContains(search) || preset.alias.localizedCaseInsensitiveContains(search))
        }
        let names = Dictionary(grouping: filtered, by: \.displayName)
        if filtered.isEmpty { Section { ContentUnavailableView.search(text: search) } }
        ForEach(originTitles, id: \.self) { origin in
            let matches = filtered.filter { $0.compatible && $0.originTitle == origin }
            if !matches.isEmpty {
                Section(origin) {
                    ForEach(matches) { preset in
                        Button { finishSearch(); choose(preset.name) } label: {
                            choiceRow(aliases ? preset.displayName : preset.name,
                                      detail: aliases && (names[preset.displayName]?.count ?? 0) > 1 ? preset.name : nil,
                                      selected: selected == preset.name, enabled: true)
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(choiceInsets)
                        .accessibilityIdentifier("profiles.preset." + preset.name)
                        .contextMenu { userPresetActions(preset) }
                    }
                }
            }
        }
        let unsupported = filtered.filter { !$0.compatible }
        if !unsupported.isEmpty {
            Section("Unsupported presets") {
                ForEach(unsupported) { preset in
                    choiceRow(aliases ? preset.displayName : preset.name, detail: "Not compatible with this setup", selected: selected == preset.name, enabled: false)
                        .listRowInsets(choiceInsets)
                        .accessibilityIdentifier("profiles.unsupported." + preset.name)
                }
            }
        }
    }

    @ViewBuilder private var compatibilityRecoveryContent: some View {
        if compatibilityCheckFailed && !loading && !stale && checkedSelection != selectionKey {
            Section {
                Label("Compatibility could not be checked.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(StudioColor.warning)
                Button("Retry compatibility") { Task { await refreshInitialChoices() } }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("profiles.compatibility.retry")
            } footer: {
                Text("Your changes are kept.")
            }
        }
    }

    @ViewBuilder private var dependentMaterialChangesContent: some View {
        if !processMaterialChanges.isEmpty {
            Section("Filament presets updated") {
                Text("This process matched compatible filament presets. Review these pending changes before applying.")
                    .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                ForEach(processMaterialChanges) { change in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Filament \(change.index + 1)").fontWeight(.semibold)
                        Text("From: " + change.previous).font(.caption).foregroundStyle(StudioColor.textSecondary)
                        Text("To: " + change.replacement).font(.caption)
                    }.fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("profiles.filament.change.\(change.index + 1)")
                }
                Button("Review filaments") {
                    if let first = processMaterialChanges.first { revealFilament(first.index, routing: false) }
                }.frame(minHeight: 44)
                    .accessibilityIdentifier("profiles.filament.review-changes")
            }.id("profiles.review.dependent-changes")
        }
    }

    private func requestReviewScroll(to target: String) {
        finishSearch()
        reviewScrollTarget = target
        reviewScrollRequest += 1
    }

    private func revealFilament(_ index: Int, routing: Bool) {
        materialIndex = index
        section = .filament
        search = ""
        focusFilamentFilters()
        if routing { filamentRoutingExpanded = true }
        requestReviewScroll(to: routing ? "profiles.review.filament-routing" : "profiles.review.filament-presets")
    }

    /// The owner's own presets come from Files (Bambu Studio's layout); any
    /// file that didn't load is listed with the reason, never removed.
    @ViewBuilder private var userPresetsContent: some View {
        let catalog = model.catalog
        let hasUserPresets = (catalog.printers + catalog.processes + catalog.filaments).contains { $0.origin == .user }
        if !searchLayoutActive && (!model.presetProblems.isEmpty || !hasUserPresets) {
            Section {
                if !model.presetProblems.isEmpty {
                    DisclosureGroup(model.presetProblems.count == 1 ? "1 preset didn't load" : "\(model.presetProblems.count) presets didn't load") {
                        ForEach(model.presetProblems) { problem in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(problem.file).font(.footnote.weight(.semibold))
                                Text(problem.reason).font(.footnote).foregroundStyle(StudioColor.textSecondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .accessibilityIdentifier("profiles.userPresets.problems")
                }
            } footer: {
                if !hasUserPresets && section != .filament {
                    Text("Add your own presets from Bambu Studio with Import presets… in a preset menu.")
                        .accessibilityIdentifier("profiles.userPresets.hint")
                }
            }
        }
    }

    private var customFilamentContent: some View {
        Section {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout())
            layout {
                Button { creatingFilament = true } label: {
                    Label("New preset…", systemImage: "plus.circle")
                        .frame(minHeight: 44).contentShape(Rectangle())
                }.accessibilityIdentifier("profiles.filament.create")
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 12) }
                Button { importingPresets = true } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                        .frame(minHeight: 44).contentShape(Rectangle())
                }.accessibilityIdentifier("profiles.filament.import")
            }
            .buttonStyle(.borderless)
            .disabled(loading || model.busy || stale)
        } footer: {
            Text("For other brands, start with a matching Generic material.")
        }
    }

    private func importPresets(_ urls: [URL], replace: Bool = false) {
        presetImportURLs = urls
        Task {
            presetImport = await model.importPresets(from: urls, replace: replace)
            await reloadAfterPresetChange()
            search = ""; filamentSearch = ""; filamentVendor = ""; filamentType = ""
        }
    }

    @ViewBuilder private var statusContent: some View {
        if loading { Section { HStack { ProgressView(); Text("Checking compatibility…") } } }
        if let notice { Section { Text(notice).font(.footnote).foregroundStyle(StudioColor.textSecondary) } }
        if let issue = model.routingState.issue { Section { Text(issue).foregroundStyle(StudioColor.warning) } }
        if stale { Section { Text("The project changed while this setup was open. Cancel and reopen it to review the current assignments.").foregroundStyle(StudioColor.warning) } }
        if !loading && !compatible && !stale && checkedSelection == selectionKey {
            Section {
                Button {
                    search = ""
                    if nozzleIssue != nil {
                        section = .printer
                        nozzleConfigurationExpanded = true
                        requestReviewScroll(to: "profiles.review.nozzles")
                    } else if !available.processes.contains(where: { $0.name == draft.process && $0.compatible }) {
                        section = .process
                    } else if let index = draft.filaments.indices.first(where: { StudioProfileChoice.materialIssue(draft, index: $0, choices: available) != nil }) {
                        revealFilament(index, routing: true)
                    }
                } label: {
                    Label("Review incompatible selections", systemImage: "exclamationmark.triangle")
                        .frame(minHeight: 44)
                }.accessibilityIdentifier("profiles.review")
            } footer: { Text("Review the nozzle setup, process and each filament's nozzle and flow before applying.") }
        }
        if let error = model.error { Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(StudioColor.warning) } }
    }

    private func choiceRow(_ title: String, detail: String?, selected: Bool, enabled: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline).foregroundStyle(enabled ? StudioColor.textPrimary : StudioColor.textDisabled).fixedSize(horizontal: false, vertical: true)
                if let detail { Text(detail).font(.caption).foregroundStyle(StudioColor.textSecondary) }
            }
            Spacer(minLength: 8)
            if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(StudioColor.textPrimary) }
        }
        .frame(minHeight: 44).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The one filament swatch (fix 12), colour only beside its number.
    private func materialSwatch(_ index: Int) -> some View {
        StudioFilamentChip(number: index + 1, color: StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"]).value(at: index),
                           size: StudioSize.swatchMedium, showsNumber: false)
            .accessibilityHidden(true)
    }
    private func materialName(_ name: String) -> String { available.filaments.first { $0.name == name }?.displayName ?? name }
    private var originTitles: [String] { StudioPresetOrigin.allCases.map(\.title) }
    private struct PrinterGroup: Identifiable {
        let id: String
        let title: String
        let origin: String
        let variants: [StudioPreset]
    }
    private var printerGroups: [PrinterGroup] {
        Dictionary(grouping: available.printers, by: \.printerGroupID).compactMap { id, variants in
            let ordered = variants.sorted { $0.name < $1.name }
            guard let first = ordered.first,
                  search.isEmpty || ordered.contains(where: {
                      $0.name.localizedCaseInsensitiveContains(search) || $0.printerModel.localizedCaseInsensitiveContains(search) || $0.alias.localizedCaseInsensitiveContains(search)
                  }) else { return nil }
            return PrinterGroup(id: id, title: first.printerGroupTitle, origin: first.originTitle, variants: ordered)
        }.sorted { $0.title < $1.title }
    }

    @MainActor private func refreshInitialChoices() async {
        guard checkedSelection != selectionKey, !loading else { return }
        loading = true
        defer { loading = false }
        compatibilityCheckAttempts += 1
        #if targetEnvironment(simulator)
        // Offline failure injection only. Retry still uses the real local
        // catalog lookup and cannot manufacture a successful compatibility check.
        let environment = ProcessInfo.processInfo.environment
        if compatibilityCheckAttempts == 1,
           environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil,
           environment["STUDIO_UI_TEST_PROFILE_COMPATIBILITY_FAILURE"] == "once" {
            compatibilityCheckFailed = true
            return
        }
        #endif
        if let choices = await model.choices(printer: draft.printer, process: draft.process), !Task.isCancelled {
            available = choices; checkedSelection = selectionKey
            compatibilityCheckFailed = false
            focusFilamentFilters()
        } else if !Task.isCancelled {
            compatibilityCheckFailed = true
        }
    }

    @MainActor private func choosePrinter(_ name: String) async {
        guard !loading, !model.busy, name != draft.printer else { return }
        loading = true
        defer { loading = false }
        let previous = available
        guard var choices = await model.choices(printer: name, process: draft.process), !Task.isCancelled else { return }
        let process = StudioProfileChoice.process(for: name, current: draft.process, previous: previous, choices: choices)
        if process != draft.process {
            guard let refreshed = await model.choices(printer: name, process: process), !Task.isCancelled else { return }
            choices = refreshed
        }
        var updated = draft
        updated.printer = name; updated.process = process
        updated.filaments = StudioProfileChoice.materials(draft.filaments, previous: previous, choices: choices)
        if draft.severalSizes {
            // Another printer preset (a size pill, or another printer): back to one nozzle size. Each
            // hotend keeps its flow; the sizes and each filament's size go.
            updated = StudioProfileChoice.oneSize(updated)
        }
        if let printer = choices.printers.first(where: { $0.name == name }),
           let old = previous.printers.first(where: { $0.name == draft.printer }), old.printerModel != printer.printerModel {
            updated.nozzleConfiguration = StudioProfileChoice.defaultNozzles(for: printer)
            updated.nozzleVolumeTypes = StudioProfileChoice.defaultNozzleModes(for: printer)
            updated = StudioProfileChoice.adaptingRoutes(updated, previousPrinter: old, printer: printer, choices: choices)
        }
        let changedProcess = updated.process != draft.process
        let changedFilaments = updated.filaments != draft.filaments
        draft = updated; available = choices; checkedSelection = selectionKey
        compatibilityCheckFailed = false
        processMaterialChanges = []
        if nozzleIssue != nil { nozzleConfigurationExpanded = true }
        focusFilamentFilters()
        var updates: [String] = []
        if process.isEmpty { updates.append("Choose a process for this printer.") }
        else if changedProcess || changedFilaments { updates.append("Compatible presets were matched to this printer. Review Process and Filament before applying.") }
        if nozzleIssue != nil || draft.filaments.indices.contains(where: { StudioProfileChoice.materialIssue(draft, index: $0, choices: choices) != nil }) {
            updates.append("Nozzle and flow assignments were retained. Review them for this printer before applying.")
        }
        notice = updates.isEmpty ? nil : updates.joined(separator: " ")
    }

    @MainActor private func chooseProcess(_ name: String) async {
        guard !loading, !model.busy, name != draft.process else { return }
        loading = true
        defer { loading = false }
        let previous = available
        guard let choices = await model.choices(printer: draft.printer, process: name), !Task.isCancelled else { return }
        let previousFilaments = draft.filaments
        draft.process = name
        draft.filaments = StudioProfileChoice.materials(previousFilaments, previous: previous, choices: choices)
        processMaterialChanges = StudioProfileMaterialChange.between(previousFilaments, and: draft.filaments,
                                                                     retaining: processMaterialChanges)
        available = choices; checkedSelection = selectionKey; notice = nil
        compatibilityCheckFailed = false
        focusFilamentFilters()
        if !processMaterialChanges.isEmpty { requestReviewScroll(to: "profiles.review.dependent-changes") }
    }

    /// Both entry points create the same uncommitted, explicitly empty slot.
    /// Imported individual nozzle identities and the project slot limit stay intact.
    private static func appendingMaterial(to selection: ProfileSelection) -> ProfileSelection? {
        guard selection.filaments.count < 32, selection.filamentMapMode != .customNozzles else { return nil }
        var updated = selection
        updated.filaments.append("")
        updated.filamentMap.append(1)
        updated.filamentVolumeMap.append(selection.nozzleConfiguration.first?.first?.volumeType ?? -1)
        return updated
    }

    private func addMaterial() {
        guard let updated = Self.appendingMaterial(to: draft) else { return }
        draft = updated
        materialIndex = updated.filaments.count - 1
        search = ""
        filamentSearch = ""
        focusFilamentFilters()
    }

    private func removeActiveMaterial() {
        let index = activeMaterial
        guard draft.filaments.count > 1, materialRemovalIssue == nil else { return }
        if model.hasObjects && draft.filaments.count == model.selection.filaments.count { removedMaterial = index }
        draft.filaments.remove(at: index)
        processMaterialChanges = processMaterialChanges.compactMap { change in
            guard change.index != index else { return nil }
            return StudioProfileMaterialChange(index: change.index > index ? change.index - 1 : change.index,
                                              previous: change.previous, replacement: change.replacement)
        }
        if draft.filamentMap.indices.contains(index) { draft.filamentMap.remove(at: index) }
        if draft.filamentVolumeMap.indices.contains(index) { draft.filamentVolumeMap.remove(at: index) }
        if draft.severalSizes, draft.filamentNozzleSizes.indices.contains(index) { draft.filamentNozzleSizes.remove(at: index) }
        materialIndex = min(index, draft.filaments.count - 1)
        focusFilamentFilters()
    }
}


/// Filter-only menu isolation. State stores values captured at construction,
/// never reads a live Binding from ==, and includes every displayed option.
/// Do not reuse this for printer-command menus that capture report authority.
private struct StudioProfileFilterPicker: View, Equatable {
    private struct State: Equatable {
        let title: String
        let emptyTitle: String
        let selected: String
        let options: [String]
        let enabled: Bool
        let owner: ObjectIdentifier
        let revision: UInt64
        let accessibilityLabel: String
        let identifier: String
    }

    private let state: State
    private let selection: Binding<String>

    init(title: String, emptyTitle: String, selection: Binding<String>, options: [String],
         enabled: Bool, owner: ObjectIdentifier, revision: UInt64,
         accessibilityLabel: String, identifier: String) {
        self.selection = selection
        state = State(title: title, emptyTitle: emptyTitle, selected: selection.wrappedValue,
                      options: options, enabled: enabled, owner: owner, revision: revision,
                      accessibilityLabel: accessibilityLabel, identifier: identifier)
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.state == rhs.state }

    var body: some View {
        Picker(state.title, selection: selection) {
            Text(state.emptyTitle).tag("")
            ForEach(state.options, id: \.self) { Text($0).tag($0) }
        }
        .pickerStyle(.menu).labelsHidden().font(.subheadline).padding(.horizontal, 10).padding(.vertical, 8)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
        .accessibilityLabel(state.accessibilityLabel)
        .accessibilityValue(state.selected.isEmpty ? state.emptyTitle : state.selected)
        .accessibilityIdentifier(state.identifier)
        .disabled(!state.enabled)
    }
}
