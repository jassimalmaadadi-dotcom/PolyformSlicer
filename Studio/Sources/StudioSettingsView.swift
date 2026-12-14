import SwiftUI
import Combine

/// Group header icons, matching the desktop pages' icon-plus-rule headers.
enum StudioSettingsGroupIcon {
    static func symbol(for title: String) -> String {
        let value = title.lowercased()
        let table: [(String, String)] = [
            ("layer height", "square.3.layers.3d"), ("line width", "line.3.horizontal"), ("seam", "scribble"),
            ("precision", "scope"), ("ironing", "square.stack.3d.down.forward"), ("wall generator", "point.3.connected.trianglepath.dotted"),
            ("walls", "square.dashed"), ("shells", "rectangle.split.1x2"), ("sparse infill", "circle.grid.cross"),
            ("travel", "arrow.left.and.right"), ("speed", "speedometer"), ("acceleration", "gauge.with.dots.needle.67percent"),
            ("jerk", "waveform.path"), ("raft", "square.stack"), ("support", "building.columns"),
            ("bed adhe", "square.bottomhalf.filled"), ("prime tower", "cylinder.split.1x2"), ("flush", "drop"), ("purge", "drop"),
            ("special mode", "sparkles"), ("g-code", "chevron.left.forwardslash.chevron.right"), ("script", "terminal"),
            ("notes", "note.text"), ("basic information", "info.circle"), ("temperature", "thermometer.medium"),
            ("volumetric", "gauge.with.needle"), ("fan", "fan"), ("retraction", "arrow.uturn.backward"),
            ("printable space", "cube.transparent"), ("clearance", "ruler"), ("accessory", "puzzlepiece"),
            ("limits", "arrow.up.and.down"), ("position", "move.3d"), ("multi filament", "circle.hexagongrid"),
            ("load/unload", "arrow.down.to.line"), ("advanced", "gearshape.2")
        ]
        return table.first { value.contains($0.0) }?.1 ?? "slider.horizontal.3"
    }
}

enum StudioSettingsScope: String, CaseIterable, Identifiable {
    case process, filament, printer, all
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var prefersPopup: Bool { self == .filament || self == .printer }
}

/// Cheap layout metadata only. Each header and desktop row is a direct lazy
/// child; nesting a whole group in a VStack would realize all of its controls.
/// Identity comes from the source group/row, never its position or edit state.
/// The inspector shows one of these at a time, each with the whole panel.
/// The printer and the project's filaments share one panel (owner, 11 Nov
/// 2026: "Printer and filaments can be put in one panel"): `.filaments` is
/// not a tab of its own any more, it means that panel at its filaments.
enum StudioInspectorTab: String, CaseIterable, Hashable {
    case printer, filaments, process, objects
    /// The tabs the inspector offers.
    static let shown: [StudioInspectorTab] = [.printer, .process, .objects]
    /// The tab whose panel shows this one's content.
    var panel: StudioInspectorTab { self == .filaments ? .printer : self }
    var title: String {
        switch self { case .printer: "Printer & filaments"; case .filaments: "Filaments"; case .process: "Process"; case .objects: "Objects" }
    }
}

struct StudioSettingsRowPlan {
    enum ID: Hashable {
        case header(group: String)
        case row(group: String, row: String)
    }
    struct Entry: Identifiable {
        let id: ID
        let group: StudioDesktopSettingsLayout.Group
        let row: StudioDesktopSettingsLayout.Row?
        let standaloneEditor: Bool
    }
    let entries: [Entry]

    init(groups: [StudioDesktopSettingsLayout.Group], embedded: Bool, multilineKeys: Set<String>) {
        var entries: [Entry] = []
        entries.reserveCapacity(groups.reduce(0) { $0 + $1.rows.count + 1 })
        for group in groups where !group.rows.isEmpty {
            let standaloneEditor = !embedded && group.rows.count == 1 && group.rows[0].options.count == 1
                && multilineKeys.contains(group.rows[0].options[0].key)
            if !standaloneEditor {
                entries.append(.init(id: .header(group: group.id), group: group, row: nil, standaloneEditor: false))
            }
            for row in group.rows {
                entries.append(.init(id: .row(group: group.id, row: row.id), group: group, row: row,
                                     standaloneEditor: standaloneEditor))
            }
        }
        self.entries = entries
    }
}

/// Uses the nearest scrolling host, including the sidebar's outer ScrollView.
/// The closure resolves definitions and builds UIKit editors only for rows the
/// lazy stack needs. Kept separate so mounted tests exercise this same container.
///
/// A page of at most `eagerLimit` rows is built whole instead: inside the
/// sidebar's outer scroll view, a nested lazy stack re-placed its rows and
/// built their editors on every scrolled frame (13% of frames missed at
/// 600 pt/s on the iPad, 0.5% built whole), for about 0.1 s more per page change.
struct StudioSettingsLazyRows<Content: View>: View {
    let entries: [StudioSettingsRowPlan.Entry]
    let eagerLimit: Int
    let content: (StudioSettingsRowPlan.Entry) -> Content

    init(entries: [StudioSettingsRowPlan.Entry], eagerLimit: Int = 0,
         @ViewBuilder content: @escaping (StudioSettingsRowPlan.Entry) -> Content) {
        self.entries = entries
        self.eagerLimit = eagerLimit
        self.content = content
    }

    var body: some View {
        if entries.count <= eagerLimit {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(entries) { entry in
                    content(entry).id(entry.id)
                }
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(entries) { entry in
                    content(entry).id(entry.id)
                }
            }
        }
    }
}


/// A page shares its label/value boundary. Editing a value or revealing Revert
/// must never move an input, and paired controls retain the same column origin.
/// Equatable: it is part of every row's `StudioSettingsRowKey`.
struct StudioSettingsFormMetrics: Equatable {
    static let labelSpacing: CGFloat = 14
    static let columnSpacing: CGFloat = 8
    static let revertSpacing: CGFloat = 4
    static let revertWidth: CGFloat = 44

    let contentWidth: CGFloat
    let labelWidth: CGFloat
    let valueWidth: CGFloat
    let labelsAbove: Bool

    init(contentWidth: CGFloat, minimumControlWidth: CGFloat, accessibility: Bool) {
        let width = max(0, contentWidth)
        let minimumCell = max(44, minimumControlWidth) + Self.revertSpacing + Self.revertWidth
        self.contentWidth = width
        labelsAbove = accessibility || width < 112 + Self.labelSpacing + minimumCell
        let preferredLabel = min(220, floor(width * 0.42), width - Self.labelSpacing - minimumCell)
        let pairedLabel = width - Self.labelSpacing - 2 * minimumCell - Self.columnSpacing
        // A wide sheet keeps two real minimum-width controls and their Revert
        // targets beside one shared label column. Narrow sheets keep one cell.
        labelWidth = labelsAbove ? width : min(preferredLabel, pairedLabel >= 112 ? pairedLabel : preferredLabel)
        valueWidth = labelsAbove ? width : width - labelWidth - Self.labelSpacing
    }

    func columns(itemCount: Int, minimumControlWidth: CGFloat, accessibility: Bool, availableWidth: CGFloat? = nil) -> Int {
        guard !accessibility, itemCount > 1 else { return 1 }
        let minimumCell = max(44, minimumControlWidth) + Self.revertSpacing + Self.revertWidth
        return max(1, min(2, itemCount, Int(((availableWidth ?? valueWidth) + Self.columnSpacing) / (minimumCell + Self.columnSpacing))))
    }

    var controlOrigin: CGFloat { labelsAbove ? 0 : labelWidth + Self.labelSpacing }

    func cellWidth(columns: Int, availableWidth: CGFloat? = nil) -> CGFloat {
        max(0, (availableWidth ?? valueWidth) - CGFloat(max(0, columns - 1)) * Self.columnSpacing) / CGFloat(max(1, columns))
    }

    static func controlWidth(in cellWidth: CGFloat) -> CGFloat {
        max(0, cellWidth - revertSpacing - revertWidth)
    }

    static func reservedUnitWidth(textWidth: CGFloat, indicatorWidth: CGFloat) -> CGFloat {
        max(StudioSize.minimumTarget, ceil(textWidth) + ceil(indicatorWidth) + 2 * StudioSpace.x4)
            + (StudioSize.stepperHitWidth - StudioSize.stepperDrawnWidth) / 2
    }

    static func compactControlWidth(availableWidth: CGFloat, preferredWidth: CGFloat) -> CGFloat {
        min(preferredWidth, availableWidth)
    }

    /// Embedded fields budget both bare signs and 8 pt of breathing room.
    private static var compactNumericInsets: CGFloat {
        StudioSpace.x8 + 2 * StudioSize.bareStepper
    }

    static func compactNumericControlWidth(valueWidth: CGFloat, passiveUnitWidth: CGFloat) -> CGFloat {
        max(StudioSize.minimumTarget, valueWidth) + passiveUnitWidth + compactNumericInsets
    }

    static func numericEditorWidth(availableWidth: CGFloat, preferredWidth: CGFloat,
                                   passiveUnitWidth: CGFloat, compact: Bool) -> CGFloat {
        let clearance = StudioSize.stepperHitWidth - StudioSize.stepperDrawnWidth
        let fixedWidth = passiveUnitWidth + (compact ? compactNumericInsets
            : 1.5 * clearance + 2 * StudioSize.stepperDrawnWidth)
        let minimum = compact ? StudioSize.minimumTarget : StudioSize.valueMinWidth
        return min(preferredWidth, max(minimum, availableWidth - fixedWidth))
    }

    static func numericControlWidth(valueWidth: CGFloat, suffixWidth: CGFloat = 0,
                                    passiveUnitWidth: CGFloat = StudioSize.unitSlot) -> CGFloat {
        let clearance = (StudioSize.stepperHitWidth - StudioSize.stepperDrawnWidth) / 2
        let unitWidth = suffixWidth > 0 ? max(StudioSize.minimumTarget, suffixWidth) + clearance
            : max(clearance, passiveUnitWidth)
        return max(StudioSize.valueMinWidth, valueWidth) + 2 * StudioSize.stepperDrawnWidth
            + unitWidth + 3 * clearance
    }

}

/// The sidebar's number boxes hug their content. Each page's numbers share a
/// lane as wide as that page's longest number, and its units a lane as wide as
/// its longest unit, instead of room for any number and any unit (owner,
/// 11 Nov 2026: "the space between the number and the + and − doesn't need to
/// be that large"). The row's cell keeps its full width, so a row whose own
/// number is longer, or is being typed, takes what it needs.
enum StudioSettingsNumericLanes {
    /// `value` and `unit` fit the whole page. `groupValues`: each setting's
    /// number lane as wide as its own card needs, so one long number at the
    /// bottom of a page does not push every − sign away from its number.
    struct Lanes: Equatable {
        let value: CGFloat; let unit: CGFloat
        var groupValues: [String: CGFloat] = [:]
        /// Changes whenever any lane does (row keys carry it).
        var signature: CGFloat { value + groupValues.values.reduce(0, +) }
    }
    /// One setting on the page: its type, the unit its row shows and its stored value.
    struct Item { let type: String; let unit: String; let stored: String }

    static let numericTypes: Set<String> = ["float", "int", "percent", "float_or_percent",
                                            "floats", "ints", "percents", "floats_or_percents"]
    static let floor = "0.00"

    /// The numbers a stored value shows: "220,255" is two, "15%" shows 15, "nil" shows N/A.
    static func numbers(in stored: String) -> [String] {
        stored.split(whereSeparator: { $0 == "," || $0 == ";" }).map { piece in
            let text = piece.trimmingCharacters(in: .whitespaces)
            if text == "nil" { return "N/A" }
            return text.hasSuffix("%") ? String(text.dropLast()) : text
        }
    }

    /// `full`: the lanes that fit any number and any unit (the cell is sized
    /// for them). The result is never wider than that.
    static func lanes(items: [Item], full: Lanes, valueWidth: (String) -> CGFloat, unitWidth: (String) -> CGFloat) -> Lanes {
        let numeric = items.filter { numericTypes.contains($0.type) }
        guard !numeric.isEmpty else { return full }
        let widest = numeric.flatMap { numbers(in: $0.stored) }.map(valueWidth).max() ?? 0
        // Never narrower than a touch target: the number is what you tap to type.
        let value = min(full.value, max(StudioSize.minimumTarget, ceil(max(valueWidth(floor), widest)) + 2))
        // A unit chooser (mm or %) is a control with its own target: those pages keep the full unit lane.
        if numeric.contains(where: { $0.type == "float_or_percent" || $0.type == "floats_or_percents" }) {
            return Lanes(value: value, unit: full.unit)
        }
        let unit = numeric.map { $0.unit.isEmpty ? 0 : unitWidth($0.unit) }.max() ?? 0
        return Lanes(value: value, unit: unit == 0 ? 0 : min(full.unit, ceil(unit) + StudioSpace.x4))
    }
}

/// Display N/A without ever manufacturing a numeric value for an unknown
/// setting. The native editor selects the text on focus; only typing changes it.
enum StudioSettingsNumericText {
    /// Keep the schema's real absolute unit (including speed/acceleration).
    /// The percent alternative belongs in the selector, not in this label.
    static func absoluteUnit(_ unit: String) -> String {
        let trimmed = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "or %" { return "Absolute" }
        let suffix = [" or %", "/%"].first { trimmed.hasSuffix($0) }
        let absolute = (suffix.map { String(trimmed.dropLast($0.count)) } ?? trimmed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return absolute.isEmpty ? "Absolute" : absolute
    }

    static func displayed(_ stored: String, type: String, nullable: Bool) -> String {
        if nullable && stored == "nil" { return "N/A" }
        return ["percent", "float_or_percent"].contains(type) && stored.hasSuffix("%") ? String(stored.dropLast()) : stored
    }

    static func stored(_ edited: String, type: String, nullable: Bool, previous: String) -> String {
        if nullable && ["N/A", "nil"].contains(edited) { return "nil" }
        let percent = type == "percent" || (type == "float_or_percent" && previous.hasSuffix("%"))
        return edited + (percent ? "%" : "")
    }
}

/// The embedded inspector uses these exact columns; sheet metrics stay separate.
struct StudioEmbeddedSettingsMetrics {
    static let labelSpacing: CGFloat = 8
    static let resetSpacing: CGFloat = 4
    static let resetWidth: CGFloat = 44
    private static let minimumInlineLabelWidth: CGFloat = 112
    // Current system switches are wider than the older 51-point shape.
    // Reserve a lane, without resizing or replacing the native toggle.
    static let switchMinimum: CGFloat = 64
    let contentWidth: CGFloat
    let labelsAbove: Bool

    init(panelWidth: CGFloat, accessibility: Bool) {
        contentWidth = max(0, panelWidth - 2 * StudioSpace.sidebarInset)
        labelsAbove = accessibility
    }

    var stackedLabelWidth: CGFloat { max(0, contentWidth - Self.resetSpacing - Self.resetWidth) }

    // Inline Reset belongs beside the label. Only stacked rows reserve a separate reset lane.
    var maximumInlineControlWidth: CGFloat {
        max(0, contentWidth - Self.labelSpacing - Self.minimumInlineLabelWidth)
    }

    func stacks(minimumControl: CGFloat, fullRow: Bool = false) -> Bool {
        labelsAbove || fullRow || minimumControl > maximumInlineControlWidth
    }

    func pairedColumns(minimumControls: [CGFloat]) -> Int {
        !labelsAbove && minimumControls.count == 2 &&
            (contentWidth - Self.labelSpacing) / 2 >= (minimumControls.max() ?? 0) ? 2 : 1
    }

    static func numericMinimum(valueWidth: CGFloat, suffixWidth: CGFloat = 0) -> CGFloat {
        // Include the editor clearance and the increment hit frame beyond its drawing.
        StudioSettingsFormMetrics.numericControlWidth(valueWidth: valueWidth, suffixWidth: suffixWidth)
    }
}

/// An inline read-only disclosure owns its state per rendered setting row.
/// Its exact value is selectable but never bound to an editor or draft mutation.
private struct StudioReadOnlySettingDetails: View {
    let title: String
    let rawValue: String
    let reason: String
    let controlKey: String
    let dismissInputs: () -> Void
    @State private var isExpanded = false
    private var areaSummary: String? {
        StudioDisplayFormat.areaSummary(StudioSettingStringCodec.decode(rawValue) ?? rawValue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                dismissInputs()
                isExpanded.toggle()
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(areaSummary ?? "View details").studioFont(.body)
                            .foregroundStyle(StudioColor.textPrimary)
                        Label("Read-only", systemImage: "lock").studioFont(.caption)
                            .foregroundStyle(StudioColor.textTertiary)
                    }
                    Spacer(minLength: StudioSpace.x8)
                    StudioSymbol(isExpanded ? "chevron.down" : "chevron.right", size: 12, relativeTo: .caption,
                                 weight: .semibold, color: StudioColor.textTertiary)
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([title, areaSummary].compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(reason)
            .accessibilityIdentifier("settings.readonly." + controlKey)
            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text(reason).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(rawValue.isEmpty ? "—" : rawValue)
                        .studioFont(.value).foregroundStyle(StudioColor.textValue).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(title)
                        .accessibilityValue(rawValue.isEmpty ? "—" : rawValue)
                        .accessibilityIdentifier("settings.readonly.raw." + controlKey)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

@MainActor final class StudioSettingsPresentation: ObservableObject {
    @Published var scope: StudioSettingsScope = .process
    @Published var materialIndex = 0
    @Published var motionExtruderIndex = 0
    @Published var processExtruderIndex = 0
    @Published var search = ""
    @Published var category = ""
    /// Desktop Simple/Advanced. One remembered value shared by the sidebar
    /// and the full sheet (backlog §7 "Advanced toggle forgets its state").
    @Published var advanced = StudioSettingsPresentation.storedAdvanced {
        didSet {
            guard advanced != oldValue else { return }
            UserDefaults.standard.set(advanced, forKey: Self.advancedKey)
            if Self.sharedAdvanced.value != advanced { Self.sharedAdvanced.send(advanced) }
        }
    }
    @Published var editing: StudioSettingDefinition?
    @Published var complexValue = ""
    @Published var commitMessage: String?
    /// The sidebar's Global / Objects pill. Kept here so it survives the
    /// sidebar moving between the column and the Print setup sheet.
    @Published var processScope: StudioProcessScope = .global
    /// The inspector's tab. Process and Objects keep `processScope` in step,
    /// so everything that already switches the scope also switches the tab.
    @Published var inspectorTab: StudioInspectorTab = .process
    /// The in-place Process search field is shown on demand.
    @Published var processSearchVisible = false
    /// Show only the settings that differ from their preset.
    @Published var changedOnly = false
    var focusedKey: String?
    private var advancedObserver: AnyCancellable?

    /// UI test sessions keep their own value so one test can't change the next.
    static var advancedKey: String {
        ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].map { "settings.advanced." + $0 } ?? "settings.advanced"
    }
    static var storedAdvanced: Bool { UserDefaults.standard.object(forKey: advancedKey) as? Bool ?? true }
    private static let sharedAdvanced = CurrentValueSubject<Bool, Never>(storedAdvanced)
    /// The sidebar asks the next full sheet to search: "" focuses the empty
    /// search field (Search settings, ⌘F); a key shows that setting ("Show").
    /// The sheet takes the request when it appears.
    static var pendingSearch: String?

    init() {
        advancedObserver = Self.sharedAdvanced.dropFirst().sink { [weak self] value in
            guard let self, self.advanced != value else { return }
            self.advanced = value
        }
    }

    func selectScope(_ scope: StudioSettingsScope) {
        focusedKey = nil; search = ""; category = ""
        self.scope = scope
    }
    func begin(scope: StudioSettingsScope = .process, materialIndex: Int = 0) {
        self.scope = scope; self.materialIndex = materialIndex
        motionExtruderIndex = 0; processExtruderIndex = 0
        search = ""; category = ""; editing = nil; complexValue = ""; commitMessage = nil; focusedKey = nil
    }
}

/// The embedded rows have no workspace callbacks. Unrelated parent updates
/// (including live printer reports) therefore need not reconstruct this form.
/// The panel inside keeps observing the model, draft and presentation itself;
/// changes to those objects and its environment still update the real editors.
struct StudioEmbeddedSettingsRows: View, Equatable {
    let model: StudioModel
    let draft: StudioSettingsDraft
    let presentation: StudioSettingsPresentation
    let autoCommit: StudioSettingsAutoCommit
    let sharedCache: StudioSettingsPanelCache
    /// Receives the page tabs these rows show, for the sidebar's pinned header.
    var tabsSignal: StudioSettingsTabsSignal? = nil

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.draft === rhs.draft &&
            lhs.presentation === rhs.presentation && lhs.autoCommit === rhs.autoCommit && lhs.sharedCache === rhs.sharedCache
            && lhs.tabsSignal === rhs.tabsSignal
    }

    var body: some View {
        StudioSettingsPanel(model: model, draft: draft, presentation: presentation,
                            embedded: true, part: .rows, close: {}, sharedAutoCommit: autoCommit, sharedCache: sharedCache,
                            tabsSignal: tabsSignal)
    }
}

// MARK: - Page tabs as a value (the sidebar's pinned header)

/// What the page tabs and the context under them show, as a value. The panel
/// builds it from its cached layout. The sidebar's pinned Process header draws
/// the same value without observing the model, draft or presentation, so a
/// keystroke, a model refresh or a sidebar redraw no longer rebuilds the tabs.
struct StudioSettingsTabsSnapshot: Equatable {
    struct Page: Equatable, Identifiable {
        var id: String
        var title: String
        var modified = false
        /// The page's own scope ("process", "filament"…), for All settings' "…" menu.
        var scope = ""
    }
    var scope: StudioSettingsScope = .process
    var tabs: [Page] = []
    /// Pages the desktop shows only on request (the "…" menu).
    var fallback: [Page] = []
    /// `presentation.category` as stored: the tab strip scrolls to it when it changes.
    var category = ""
    var current: Page?
    var currentIsFallback = false
    var searching = false
    var filteredSearch = ""
    /// Which nozzle switches show (`visibleContexts`), their values and labels.
    var motion = false
    var process = false
    var motionIndex = 0
    var processIndex = 0
    var extruderTitles: [String] = []
}

/// The rows panel's latest tabs snapshot, for the sidebar's pinned header.
/// Publishes only when the value changes. Nil while no rows are live (not yet
/// shown, unloaded by the lazy column, Objects or a collapsed section): the
/// header then draws the live tabs panel instead of a value nothing updates.
@MainActor final class StudioSettingsTabsSignal: ObservableObject {
    @Published private(set) var snapshot: StudioSettingsTabsSnapshot?

    func publish(_ value: StudioSettingsTabsSnapshot) {
        if snapshot != value { snapshot = value }
    }

    /// The rows went away: their last value no longer follows the page.
    func reset() {
        if snapshot != nil { snapshot = nil }
    }
}

/// The page tabs (Quality · Strength · Speed · Support · Others with a neutral
/// underline; a menu at accessibility sizes) and, when `showsContext`, the
/// nozzle switches, "Additional settings" title and search note under them.
/// Drawn only from `snapshot`: equal snapshots skip the redraw entirely. The
/// actions only write shared state (the presentation, the owner's own state),
/// so a kept older copy of them stays correct.
struct StudioSettingsPageTabsBar: View, Equatable {
    let snapshot: StudioSettingsTabsSnapshot
    let embedded: Bool
    let showsContext: Bool
    let motionSelection: Binding<Int>
    let processSelection: Binding<Int>
    let select: (String) -> Void
    let clearSearch: () -> Void
    let extruderChanged: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.snapshot == rhs.snapshot && lhs.embedded == rhs.embedded && lhs.showsContext == rhs.showsContext
    }

    var body: some View {
        VStack(spacing: 0) {
            tabs
            if showsContext { context }
        }
    }

    @ViewBuilder private var tabs: some View {
        let snapshot = self.snapshot
        let select = self.select
        let selection = Binding<String>(get: { snapshot.searching ? "" : (snapshot.current?.id ?? "") },
                                        set: { select($0) })
        if embedded && dynamicTypeSize.isAccessibilitySize {
            Menu {
                ForEach(snapshot.tabs) { page in
                    Button {
                        selection.wrappedValue = page.id
                    } label: {
                        if snapshot.current?.id == page.id { Label(page.title, systemImage: "checkmark") }
                        else { Text(page.title) }
                    }
                    .accessibilityIdentifier("settings.page." + page.id)
                }
                if !snapshot.fallback.isEmpty {
                    Section("Additional settings") {
                        ForEach(snapshot.fallback) { page in
                            Button {
                                selection.wrappedValue = page.id
                            } label: {
                                if snapshot.current?.id == page.id { Label(page.title, systemImage: "checkmark") }
                                else { Text(page.title) }
                            }
                            .accessibilityIdentifier("settings.page." + page.id)
                        }
                    }
                }
            } label: {
                HStack(spacing: StudioSpace.x8) {
                    Text(snapshot.current?.title ?? "Settings pages")
                        .studioFont(.rowLabel).lineLimit(2)
                    if let current = snapshot.current, current.modified {
                        Circle().fill(StudioColor.warning).frame(width: 6, height: 6).accessibilityHidden(true)
                    }
                    Spacer(minLength: StudioSpace.x8)
                    Image(systemName: "chevron.up.chevron.down").accessibilityHidden(true)
                }
                .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                .foregroundStyle(StudioColor.textPrimary)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.control))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings page")
            .accessibilityValue(snapshot.current?.title ?? "")
            .accessibilityIdentifier("settings.pages.menu")
            .disabled(snapshot.tabs.isEmpty && snapshot.fallback.isEmpty)
            .padding(.horizontal, StudioSpace.sidebarInset).padding(.vertical, StudioSpace.x4)
        } else {
            if embedded && snapshot.scope == .process && snapshot.tabs.count > 1 {
                ViewThatFits(in: .horizontal) {
                    inlineTabs(snapshot.tabs[...], overflow: snapshot.fallback, selection: selection)
                    inlineTabs(snapshot.tabs.dropLast(), overflow: Array(snapshot.tabs.suffix(1)) + snapshot.fallback, selection: selection)
                    inlineTabs(snapshot.tabs.prefix(2), overflow: Array(snapshot.tabs.dropFirst(2)) + snapshot.fallback, selection: selection)
                    inlineTabs(snapshot.tabs.prefix(0), overflow: snapshot.tabs + snapshot.fallback, selection: selection)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 0) {
                    ScrollViewReader { tabs in
                        ScrollView(.horizontal) {
                            StudioUnderlineTabs(snapshot.scope == .process ? "Process pages" : "Settings pages", selection: selection,
                                                tabs: snapshot.tabs.map { page in
                                .init(value: page.id, title: page.title, modified: page.modified,
                                      identifier: "settings.page." + page.id)
                            }, padding: embedded && snapshot.scope == .process ? StudioSpace.x4 : nil,
                               overlayModified: embedded && snapshot.scope == .process)
                            .padding(.leading, embedded ? StudioSpace.sidebarInset - StudioSpace.x8 : 0)
                        }
                        .scrollIndicators(.hidden)
                        .accessibilityIdentifier("settings.pages")
                        .onChange(of: snapshot.category) { _, value in tabs.scrollTo(value, anchor: .center) }
                    }
                    if !snapshot.fallback.isEmpty {
                        Menu {
                            ForEach(snapshot.fallback) { page in
                                Button(snapshot.scope == .all ? page.scope.capitalized + " · " + page.title : page.title) {
                                    selection.wrappedValue = page.id
                                }
                            }
                        } label: {
                            StudioSymbol("ellipsis", size: 18, relativeTo: .body,
                                         color: snapshot.currentIsFallback ? StudioColor.textPrimary : StudioColor.textMuted)
                                .frame(width: StudioSize.minimumTarget, height: StudioSize.underlineTabSidebar)
                                .contentShape(Rectangle())
                        }
                        .studioIconButton("Additional settings", symbol: "ellipsis")
                        .accessibilityValue(snapshot.currentIsFallback ? snapshot.current?.title ?? "" : "")
                        .accessibilityIdentifier("settings.additional")
                    }
                }
                .padding(.trailing, embedded ? StudioSpace.x4 : 0)
                .frame(minHeight: StudioSize.underlineTabSidebar)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(StudioColor.divider).frame(height: 0.5)
                        .padding(.horizontal, embedded ? StudioSpace.sidebarInset : 0)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    private func inlineTabs(_ shown: ArraySlice<StudioSettingsTabsSnapshot.Page>,
                            overflow: [StudioSettingsTabsSnapshot.Page], selection: Binding<String>) -> AnyView {
        HStack(spacing: 0) {
            if !shown.isEmpty {
                StudioUnderlineTabs("Process pages", selection: selection, tabs: shown.map { page in
                    .init(value: page.id, title: page.title, modified: page.modified, identifier: "settings.page." + page.id)
                }, padding: StudioSpace.x4, overlayModified: true)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityIdentifier("settings.pages")
            }
            if !overflow.isEmpty {
                let selected = overflow.first { $0.id == selection.wrappedValue }
                Menu {
                    ForEach(overflow) { page in
                        Button { selection.wrappedValue = page.id } label: {
                            if page.id == selection.wrappedValue { Label(page.title, systemImage: "checkmark") }
                            else { Text(page.title) }
                        }
                        .accessibilityIdentifier("settings.page." + page.id)
                    }
                } label: {
                    Group {
                        if let selected { Text(selected.title).studioFont(.rowLabel).lineLimit(1) }
                        else if shown.isEmpty { Text("Settings pages").studioFont(.rowLabel) }
                        else { Image(systemName: "ellipsis") }
                    }
                    .foregroundStyle(selected == nil ? StudioColor.textMuted : StudioColor.accentText)
                    .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.underlineTabSidebar)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Additional settings")
                .accessibilityValue(selected?.title ?? "")
                .accessibilityIdentifier("settings.additional")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .studioErased()
    }

    /// Keep the active nozzle context beside the pinned category tabs, and
    /// the "Show" result for a setting that needs fixing.
    @ViewBuilder private var context: some View {
        let snapshot = self.snapshot
        let additional = snapshot.currentIsFallback && !snapshot.searching
        if snapshot.motion || snapshot.process || snapshot.searching || additional {
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                if additional, let page = snapshot.current {
                    Text(page.title).studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                }
                let both = snapshot.motion && snapshot.process
                if snapshot.motion {
                    StudioSettingsExtruderPicker(title: "Motion extruder", selection: motionSelection,
                                                 identifier: "settings.motion-extruder", both: both,
                                                 titles: snapshot.extruderTitles, changed: extruderChanged)
                }
                if snapshot.process {
                    StudioSettingsExtruderPicker(title: "Process extruder", selection: processSelection,
                                                 identifier: "settings.process-extruder", both: both,
                                                 titles: snapshot.extruderTitles, changed: extruderChanged)
                }
                if snapshot.motion || snapshot.process { StudioSettingsExtruderNote() }
                if snapshot.searching {
                    HStack(spacing: StudioSpace.x8) {
                        Text("Showing “\(snapshot.filteredSearch)”").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                            .accessibilityIdentifier("settings.search.scope")
                        Spacer(minLength: 0)
                        Button("Show all") { clearSearch() }
                            .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, height: 32))
                            .accessibilityIdentifier("settings.search.clear")
                    }
                }
            }
            .padding(.horizontal, StudioSpace.sidebarInset).padding(.vertical, StudioSpace.x8)
        }
    }
}

/// Which nozzle's motion or process values the rows show: the calm
/// light-pill segments (`StudioSegmented`, segments `identifier.<index>`).
/// The caption says what the switch does; when a mixed search shows
/// `both` switches, each names its own values ("Show motion values for").
struct StudioSettingsExtruderPicker: View {
    let title: String
    let selection: Binding<Int>
    let identifier: String
    let both: Bool
    /// One label per nozzle ("Left nozzle", "Right nozzle").
    let titles: [String]
    let changed: () -> Void

    var body: some View {
        let kind = title.replacingOccurrences(of: " extruder", with: "").lowercased()
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text(both ? "Show \(kind) values for" : "Show values for")
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .accessibilityIdentifier(identifier + ".caption")
            StudioSegmented(title.replacingOccurrences(of: " extruder", with: " settings for"), selection: selection,
                            options: titles.enumerated().map { (value: $0.offset, label: $0.element) },
                            identifierPrefix: identifier)
                .accessibilityIdentifier(identifier)
                .onChange(of: selection.wrappedValue) { _, _ in changed() }
        }
    }
}

struct StudioSettingsExtruderNote: View {
    var body: some View {
        Text("Each nozzle keeps its own values.")
            .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("settings.extruder.note")
    }
}

/// The sidebar's pinned page tabs: the rows' published snapshot drawn by
/// `StudioSettingsPageTabsBar`. Observes only `signal`, which publishes when
/// the tabs actually change; the model, draft and presentation are not
/// observed here. The rows are lazy, so whenever none are live (a header at
/// the very bottom of the column, or just back from Objects or collapsed)
/// the full tabs panel stands in.
struct StudioSidebarPageTabs: View, Equatable {
    let signal: StudioSettingsTabsSignal
    let model: StudioModel
    let draft: StudioSettingsDraft
    let presentation: StudioSettingsPresentation
    let onPageSelected: () -> Void
    let sharedCache: StudioSettingsPanelCache

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.signal === rhs.signal && lhs.model === rhs.model && lhs.draft === rhs.draft &&
            lhs.presentation === rhs.presentation && lhs.sharedCache === rhs.sharedCache
    }

    var body: some View {
        Content(signal: signal, model: model, draft: draft, presentation: presentation,
                onPageSelected: onPageSelected, sharedCache: sharedCache)
    }

    /// The observing part: redraws when the rows publish new tabs.
    private struct Content: View {
        @ObservedObject var signal: StudioSettingsTabsSignal
        let model: StudioModel
        let draft: StudioSettingsDraft
        let presentation: StudioSettingsPresentation
        let onPageSelected: () -> Void
        let sharedCache: StudioSettingsPanelCache

        var body: some View {
            if let snapshot = signal.snapshot {
                let presentation = self.presentation, onPageSelected = self.onPageSelected
                StudioSettingsPageTabsBar(
                    snapshot: snapshot, embedded: true, showsContext: true,
                    motionSelection: Binding(get: { presentation.motionExtruderIndex },
                                             set: { presentation.motionExtruderIndex = $0 }),
                    processSelection: Binding(get: { presentation.processExtruderIndex },
                                              set: { presentation.processExtruderIndex = $0 }),
                    select: { value in
                        // The rows end their own field when the page changes.
                        if !presentation.search.isEmpty { presentation.search = "" }
                        presentation.category = value
                        onPageSelected()
                    },
                    // The rows end their own field on Show all or a nozzle switch.
                    clearSearch: { presentation.search = "" },
                    extruderChanged: {})
                    .equatable()
                    .background(StudioColor.surface)
                    .tint(StudioColor.textPrimary)
            } else {
                StudioEmbeddedSettingsTabs(model: model, draft: draft, presentation: presentation,
                                           onPageSelected: onPageSelected, sharedCache: sharedCache)
                    .equatable()
            }
        }
    }
}

// MARK: - Rows that redraw only when their own inputs change

/// Everything one settings row draws from, as a value. A panel update (a
/// keystroke in another row, an unchanged draft refresh, a catalog publish)
/// compares each row's key and redraws only rows whose own inputs changed;
/// the rest keep their views and native editors untouched (no updateUIView).
/// Anything a row reads must be here.
struct StudioSettingsRowKey: Equatable {
    struct Item: Equatable {
        /// The layout option (key:index), its sub-label and unit.
        var option: String
        var optionLabel: String
        var optionUnit: String
        /// The displayed (resolved element) definition and any resolution note.
        var definition: StudioSettingDefinition
        var issue: String?
        /// The draft text, its validation error, read-only and editing notes.
        var value: String
        var error: String?
        var readOnly: String?
        var editingIssue: String?
        /// Differs from its preset (dot, reset arrow), changed in the sheet's draft (Revert).
        var presetModified: Bool
        var displayedChanged: Bool
        var focused: Bool
        /// A filament-choice menu's labels ("1 · PLA Basic"); empty otherwise.
        var choices: [String]
    }
    /// What every row on the page shares.
    struct Shared: Equatable {
        /// The objects the row's actions write to. A kept row keeps its older
        /// actions, so a replacement owner must redraw every row.
        var draft: ObjectIdentifier
        var model: ObjectIdentifier
        var presentation: ObjectIdentifier
        var committer: ObjectIdentifier
        var session: ObjectIdentifier?
        var embedded: Bool
        var metrics: StudioSettingsFormMetrics
        var numericControlWidth: CGFloat
        var numericUnitWidth: CGFloat
        var numericValueWidth: CGFloat
        var containerBounds: CGRect
        var dynamicTypeSize: DynamicTypeSize
        var enabled: Bool
        var materialIndex: Int
        /// The scoped session's identity; nil for project-wide settings.
        var scope: String?
        /// The sheet hides preset resets while its draft has changes.
        var sheetHasChanges: Bool
    }
    var row: String
    var label: String
    var subline: Bool
    /// Under the row that controls it (0 to 2), and shown but not editable.
    var level = 0
    var ruleDisabled = false
    var group: String
    /// The standalone editor's title (its group's).
    var title: String?
    /// The fine rule under a row that isn't its group's last.
    var rule: Bool
    var standalone: Bool
    var items: [Item]
    var shared: Shared
}

/// A settings row behind its key (`.equatable()`): SwiftUI redraws `content`
/// only when the key changes. The content's actions write shared state (the
/// draft, the presentation, the panel's own state), so a kept older copy of
/// them stays correct.
struct StudioSettingsRowBoundary<Content: View>: View, Equatable {
    let key: StudioSettingsRowKey
    let content: () -> Content

    init(key: StudioSettingsRowKey, @ViewBuilder content: @escaping () -> Content) {
        self.key = key
        self.content = content
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }

    var body: some View {
        let _ = StudioSettingsRowDiagnostics.recordBody(row: key.row, owner: key.shared.draft)
        content()
    }
}

@MainActor enum StudioSettingsRowDiagnostics {
    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    /// Mounted regression tests count row redraws by row id, for the draft
    /// they own (other panels in the test application's window don't count).
    static var bodyObserverForTesting: ((_ row: String, _ owner: ObjectIdentifier) -> Void)?
    #endif
    static func recordBody(row: String, owner: ObjectIdentifier) {
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        bodyObserverForTesting?(row, owner)
        #endif
    }
}

/// The pinned Process page tabs as a full panel. The sidebar uses it only
/// until its rows first publish their tabs (`StudioSidebarPageTabs`); sidebar
/// updates such as printer reports need not rebuild it. The panel inside still
/// observes the model, draft and presentation itself.
/// `onPageSelected` only writes the sidebar's own state, so an older copy of
/// the closure stays correct.
struct StudioEmbeddedSettingsTabs: View, Equatable {
    let model: StudioModel
    let draft: StudioSettingsDraft
    let presentation: StudioSettingsPresentation
    let onPageSelected: () -> Void
    let sharedCache: StudioSettingsPanelCache

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.draft === rhs.draft &&
            lhs.presentation === rhs.presentation && lhs.sharedCache === rhs.sharedCache
    }

    var body: some View {
        StudioSettingsPanel(model: model, draft: draft, presentation: presentation, embedded: true,
                            part: .tabs, onPageSelected: onPageSelected, close: {}, sharedCache: sharedCache)
    }
}

/// Global settings display forwards its model inputs synchronously (the normal
/// ObservableObject will-set contract),
/// without reading the previous model value or delaying draft acknowledgement.
@MainActor final class StudioSettingsModelObservation: @MainActor ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private var subscriptions: [AnyCancellable] = []

    init(global model: StudioModel) {
        observe(model.$settingDefinitions.dropFirst())
        observe(model.$selection.dropFirst())
        observe(model.$catalog.dropFirst())
        observe(model.$effectiveSettings.map { $0["printer_model"] ?? "" }.removeDuplicates().dropFirst())
        observe(model.$initialized.dropFirst())
        observe(model.$presetDifference.dropFirst())
        observe(model.$settingRules.dropFirst())
        observe(model.$nozzleMirrors.dropFirst())
    }

    /// Scoped marks also read live object/range ownership and inherited values.
    /// Preserve every existing model notification, including manual forwards.
    init(scoped model: StudioModel) { observe(model.objectWillChange) }

    private func observe<P: Publisher>(_ publisher: P) where P.Failure == Never {
        subscriptions.append(publisher.sink { [weak self] _ in self?.objectWillChange.send() })
    }
}

/// One draft follows scope navigation between the left inspector and native popups.
struct StudioSettingsPanel: View {
    let model: StudioModel
    @ObservedObject private var modelChanges: StudioSettingsModelObservation
    @ObservedObject var draft: StudioSettingsDraft
    @ObservedObject var presentation: StudioSettingsPresentation
    /// Inline in the sidebar like the desktop Process panel: no title bar,
    /// close button, search or Apply bar; edits apply by themselves.
    var embedded = false
    /// Nil is the project-wide draft. Object/part forms share the same pages
    /// and controls but commit only through their retained target session.
    var scopedSession: StudioScopedSettingsSession? = nil
    /// The sidebar shows the page tabs in its pinned Process header and the
    /// rows in the scrolling column: two instances over the same draft.
    var part: Part = .whole
    /// Only an explicit embedded page choice asks the owning sidebar to scroll.
    /// Profile restoration and changes made in a full sheet do not move it.
    var onPageSelected: () -> Void = {}
    let close: () -> Void
    enum Part { case whole, tabs, rows }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.isEnabled) private var isEnabled
    /// The sidebar passes its own, so a wait survives switching to Objects.
    var sharedAutoCommit: StudioSettingsAutoCommit? = nil
    /// The pinned global tabs and scrolling global rows share identical layout inputs.
    var sharedCache: StudioSettingsPanelCache? = nil
    /// The sidebar's rows publish the page tabs they show here; its pinned
    /// header draws them without a second panel (`StudioSidebarPageTabs`).
    var tabsSignal: StudioSettingsTabsSignal? = nil
    @StateObject private var autoCommit = StudioSettingsAutoCommit()
    private var committer: StudioSettingsAutoCommit { sharedAutoCommit ?? autoCommit }
    @State private var confirmClose = false
    /// This panel's own Apply is running (one tap applies once). Other project
    /// work never disables the panel: an edit queues and stops a running slice.
    @State private var applying = false
    @State private var help: StudioSettingDefinition?
    /// Where the label that asked for help was tapped, in the panel's own
    /// space, so the card opens beside that row instead of over the panel.
    @State private var helpAnchor: CGPoint?
    private static let helpSpace = "settings.help.space"
    @State private var focusedKey: String?
    @State private var filteredSearch = ""
    @State private var numericContainerBounds = CGRect.zero
    @State private var embeddedWidth: CGFloat = 330
    @State private var cache = StudioSettingsPanelCache()
    private var layoutCache: StudioSettingsPanelCache { sharedCache ?? cache }
    @FocusState private var nativeFocusedKey: String?

    init(model: StudioModel, draft: StudioSettingsDraft, presentation: StudioSettingsPresentation,
         embedded: Bool = false, scopedSession: StudioScopedSettingsSession? = nil,
         part: Part = .whole, onPageSelected: @escaping () -> Void = {}, close: @escaping () -> Void,
         sharedAutoCommit: StudioSettingsAutoCommit? = nil, sharedCache: StudioSettingsPanelCache? = nil,
         tabsSignal: StudioSettingsTabsSignal? = nil) {
        self.model = model
        // ObservedObject rebinds when the model or scope input changes. A
        // StateObject here would retain the first owner's signal indefinitely.
        _modelChanges = ObservedObject(wrappedValue: scopedSession == nil
            ? model.globalSettingsPanelChanges : model.scopedSettingsPanelChanges)
        self.draft = draft; self.presentation = presentation
        self.embedded = embedded; self.scopedSession = scopedSession; self.part = part
        self.onPageSelected = onPageSelected; self.close = close
        self.sharedAutoCommit = sharedAutoCommit; self.sharedCache = sharedCache
        self.tabsSignal = tabsSignal
        if embedded, let seed = EmbeddedGeometrySeed.values[EmbeddedGeometrySeed.key(part)] {
            _embeddedWidth = State(initialValue: seed.width)
            _numericContainerBounds = State(initialValue: seed.bounds)
        }
    }

    /// An embedded panel's last measured width and keypad bounds, per text size
    /// and part. A new sidebar starts from them instead of 330 pt and .zero;
    /// the first measurement still corrects them. Starting at 330 laid every
    /// visible row out stacked, then rebuilt each one (and its text field)
    /// inline at the real width, on every return to Prepare.
    @MainActor private enum EmbeddedGeometrySeed {
        static var values: [String: (width: CGFloat, bounds: CGRect)] = [:]
        static func key(_ part: Part) -> String { UIApplication.shared.preferredContentSizeCategory.rawValue + "|\(part)" }
    }

    private var search: String { get { presentation.search } nonmutating set { presentation.search = newValue } }
    private var category: String { get { presentation.category } nonmutating set { presentation.category = newValue } }
    private var commitMessage: String? { get { presentation.commitMessage } nonmutating set { presentation.commitMessage = newValue } }
    private var motionExtruderIndex: Int { presentation.motionExtruderIndex }
    private var processExtruderIndex: Int { presentation.processExtruderIndex }

    // The filtered definitions, pages and rows are cached per change of their
    // inputs. Recomputing them on every access made each redraw scale with
    // (rows x all settings) and stalled scrolling.
    private var isModifierScope: Bool { scopedSession?.allowedKeys.contains("periodic_modifier") == true }
    private var definitionsKey: StudioSettingsPanelCache.DefinitionsKey {
        let all = model.settingDefinitions
        return .init(address: all.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }, count: all.count,
                     first: all.first?.key, last: all.last?.key, baseline: draft.availableKeysVersion,
                     scope: presentation.scope.rawValue + (scopedSession?.identity ?? "") + (isModifierScope ? "/modifier" : ""),owner: draft.cacheIdentity)
    }
    private var definitions: [StudioSettingDefinition] { definitionIndex.definitions }
    private var definitionsByKey: [String: StudioSettingDefinition] { definitionIndex.byKey }
    private var definitionIndex: (definitions: [StudioSettingDefinition], byKey: [String: StudioSettingDefinition]) {
        let key = definitionsKey
        if layoutCache.definitionsKey != key {
            layoutCache.recordBuild(.definitions, owner: draft)
            let computed = model.settingDefinitions.filter {
                draft.baseline[$0.key] != nil && (scopedSession?.allowedKeys.contains($0.key) ?? true)
                    && (presentation.scope == .all || $0.presetScopes.contains(presentation.scope.rawValue))
            }
            layoutCache.definitions = computed
            layoutCache.byKey = Dictionary(computed.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            layoutCache.definitionsKey = key
        }
        return (layoutCache.definitions, layoutCache.byKey)
    }
    private var pagesKey: StudioSettingsPanelCache.PagesKey {
        let printer = model.catalog.printers.first { $0.name == model.selection.printer }
        return .init(definitions: definitionsKey, printer: model.selection.printer,
              printerModel: model.effectiveSettings["printer_model"] ?? "", flavor: draft.value(for: "gcode_flavor"),
              searching: searching, nozzleCount: printer?.nozzleCount ?? 1, vendor: printer?.vendor ?? "")
    }
    private var groupsKey: StudioSettingsPanelCache.GroupsKey {
        .init(pages: pagesKey, search: filteredSearch, category: category, advanced: presentation.advanced,
              silent: draft.value(for: "silent_mode"), chamber: draft.value(for: "support_chamber_temp_control"),
              periodic: draft.value(for: "periodic_modifier"), rules: rules.version, changed: changedVersion)
    }
    /// "Changed settings only": nonzero while it filters, and different whenever
    /// the set of changed settings is.
    private var changedOnly: Bool { presentation.changedOnly && scopedSession == nil }
    private var changedVersion: Int {
        guard changedOnly else { return 0 }
        var hasher = Hasher()
        hasher.combine(1); hasher.combine(presentation.materialIndex)
        let difference = model.presetDifference
        hasher.combine(difference.process.keys); hasher.combine(difference.printer.keys)
        for filament in difference.filaments { hasher.combine(filament.keys) }
        return hasher.finalize()
    }
    /// The desktop's dependent-setting rules apply to the project's process
    /// settings; an object's own settings keep every row.
    private var rules: StudioSettingRules { scopedSession == nil ? model.settingRules : .none }
    /// How far each row sits under the row that controls it (see `StudioSettingRules.levels`).
    private var ruleLevels: [String: Int] {
        let key = groupsKey
        if layoutCache.levelsKey != key {
            let rules = rules
            layoutCache.levels = groups.reduce(into: [:]) { result, group in
                guard group.scope == "process" else { return }
                result.merge(rules.levels(rows: group.rows.map { ($0.id, $0.options.map(\.key)) })) { first, _ in first }
            }
            layoutCache.levelsKey = key
        }
        return layoutCache.levels
    }
    private func rowIndent(_ row: StudioDesktopSettingsLayout.Row) -> CGFloat {
        (row.subline ? StudioSpace.x12 : 0) + CGFloat(ruleLevels[row.id] ?? 0) * StudioSpace.x16
    }
    /// Shown but not editable with the current settings, as on the desktop.
    private func ruleDisabled(_ row: StudioDesktopSettingsLayout.Row, group: StudioDesktopSettingsLayout.Group) -> Bool {
        group.scope == "process" && !row.options.isEmpty && row.options.allSatisfy { rules.disabled.contains($0.key) }
    }
    private var nozzleCount: Int {
        max(1, model.catalog.printers.first { $0.name == model.selection.printer }?.nozzleCount ?? 1)
    }
    private func extruderTitle(_ index: Int) -> String {
        let titles = StudioDesktopSettingsLayout.bundled?.extruderTitlesByPrinterModel[model.effectiveSettings["printer_model"] ?? ""] ?? []
        return titles.indices.contains(index) ? titles[index] : "Extruder \(index + 1)"
    }
    private var desktopPages: [StudioDesktopSettingsLayout.Page] {
        let key = pagesKey
        if layoutCache.pagesKey != key {
            layoutCache.recordBuild(.pages, owner: draft)
            layoutCache.pages = computeDesktopPages(); layoutCache.pagesKey = key
        }
        return layoutCache.pages
    }
    private func computeDesktopPages() -> [StudioDesktopSettingsLayout.Page] {
        let pages = StudioDesktopSettingsLayout.bundled?.pages(scope: presentation.scope,
            availableKeys: Set(definitions.map(\.key)),
            nozzleCount: model.catalog.printers.first { $0.name == model.selection.printer }?.nozzleCount ?? 1,
            printerModel: model.effectiveSettings["printer_model"] ?? "",
            isModifier: isModifierScope, value: { draft.value(for: $0) }) ?? []
        // Desktop Tab.cpp only creates this page for these G-code dialects.
        return pages.filter { searching || $0.id != "printer.motion-ability" ||
            ["marlin", "marlin2", "klipper"].contains(draft.value(for: "gcode_flavor")) }
    }
    private var currentPage: StudioDesktopSettingsLayout.Page? {
        let pages = tabPages
        if let chosen = desktopPages.first(where: { $0.id == category }), chosen.fallback || pages.contains(where: { $0.id == chosen.id }) {
            return chosen
        }
        return pages.first ?? desktopPages.first
    }
    /// The page tabs: pages with no visible row for the Advanced switch are
    /// dropped (backlog §7 "Turning off Advanced leaves pages that say No Results").
    private var tabPages: [StudioDesktopSettingsLayout.Page] {
        let key = StudioSettingsPanelCache.TabsKey(pages: pagesKey, advanced: presentation.advanced,
                                                   silent: draft.value(for: "silent_mode"),
                                                   chamber: draft.value(for: "support_chamber_temp_control"),
                                                   periodic: draft.value(for: "periodic_modifier"), rules: rules.version,
                                                   changed: changedVersion)
        if layoutCache.tabsKey != key {
            layoutCache.recordBuild(.tabs, owner: draft)
            layoutCache.tabPages = desktopPages.filter { !$0.fallback && !computeGroups(for: [$0], searching: false).isEmpty }
            layoutCache.tabsKey = key
        }
        return layoutCache.tabPages
    }
    private var searching: Bool { !filteredSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var groups: [StudioDesktopSettingsLayout.Group] {
        let key = groupsKey
        let entry = layoutCache.groups(for: key) {
            layoutCache.recordBuild(.groups, owner: draft)
            let groups = computeGroups()
            let byKey = definitionsByKey
            return (groups, groups.flatMap(\.rows).flatMap(\.options).compactMap { byKey[$0.key] })
        }
        return entry.groups
    }
    private func computeGroups() -> [StudioDesktopSettingsLayout.Group] {
        computeGroups(for: searching ? desktopPages : currentPage.map { [$0] } ?? [], searching: searching)
    }
    private func computeGroups(for pages: [StudioDesktopSettingsLayout.Page], searching: Bool) -> [StudioDesktopSettingsLayout.Group] {
        let query = filteredSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        return pages.flatMap { page in
            page.groups.compactMap { source in
                var group = source
                group.rows = group.rows.compactMap { sourceRow in
                    var row = sourceRow
                    if !searching && !StudioSettingsPageFilter.rowVisible(row, advanced: presentation.advanced) { return nil }
                    row.options = row.options.filter {
                        StudioDesktopSettingsLayout.modifierOptionVisible($0.key,
                            isModifier: isModifierScope,
                            periodic: draft.value(for: "periodic_modifier"), searching: searching)
                    }
                    // Mode 1 is Silent; source Tab.cpp does not create a second
                    // cell for scalar motion limits or printers without it.
                    if page.id == "printer.motion-ability" {
                        row.options = row.options.filter { option in
                            option.index != "1" || (draft.value(for: "silent_mode") == "1" && definitionsByKey[option.key]?.isScalar != true)
                        }
                    }
                    if !searching {
                        // The desktop hides these rows for the current settings (toggle_line).
                        if group.scope == "process" { row.options = row.options.filter { !rules.hidden.contains($0.key) } }
                        if changedOnly {
                            row.options = row.options.filter { option in definitionsByKey[option.key].map { presetModified($0) } ?? false }
                        }
                        row.options = row.options.filter { option in
                            if group.scope == "process" && ["flush_into_objects", "print_flow_ratio", "wall_filament", "solid_infill_filament", "sparse_infill_filament"].contains(option.key) { return false }
                            if ["extruder_printable_area", "extruder_printable_height"].contains(option.key),
                               model.catalog.printers.first(where: { $0.name == model.selection.printer })?.nozzleCount != 2 { return false }
                            if option.key == "chamber_temperatures" && draft.value(for: "support_chamber_temp_control") == "0" { return false }
                            if ["pressure_advance", "enable_pressure_advance"].contains(option.key),
                               model.catalog.printers.first(where: { $0.name == model.selection.printer })?.vendor == "BBL" { return false }
                            return true
                        }
                    }
                    if searching {
                        row.options = row.options.filter { option in
                            guard let item = definitionsByKey[option.key] else { return false }
                            let identity = option.key + (item.perMaterial ? "" : ":" + (group.extruderIndex.map(String.init) ?? option.index ?? ""))
                            guard !seen.contains(identity) else { return false }
                            let matches = ([item.title, item.label, item.key, row.label, group.title, page.title] + item.aliases)
                                .contains { $0.localizedCaseInsensitiveContains(query) }
                            if matches { seen.insert(identity) }
                            return matches
                        }
                    }
                    return row.options.isEmpty ? nil : row
                }
                return group.rows.isEmpty ? nil : group
            }
        }
    }
    private var filtered: [StudioSettingDefinition] {
        let key = groupsKey
        _ = groups
        return layoutCache.groups(for: key) { ([], []) }.filtered
    }
    private var formEntries: [StudioSettingsRowPlan.Entry] {
        let key = StudioSettingsPanelCache.FormKey(groups: groupsKey, embedded: embedded)
        return layoutCache.formEntries(for: key) {
            layoutCache.recordBuild(.form, owner: draft)
            return StudioSettingsRowPlan(groups: groups, embedded: embedded,
                multilineKeys: Set(definitions.filter(\.multiline).map(\.key))).entries
        }
    }
    /// Match the displayed rows, including the same index resolution as their
    /// controls. Search scope alone does not make an extruder or filament picker
    /// relevant, and hiding a picker never changes its retained selection.
    private var visibleContexts: (material: Bool, motion: Bool, process: Bool) {
        let key = StudioSettingsPanelCache.ContextsKey(groups: groupsKey, values: draft.valuesVersion,
                                                       motion: motionExtruderIndex, process: processExtruderIndex)
        if layoutCache.contextsKey != key { layoutCache.contexts = computeVisibleContexts(); layoutCache.contextsKey = key }
        return layoutCache.contexts
    }
    private func computeVisibleContexts() -> (material: Bool, motion: Bool, process: Bool) {
        var material = false, motion = false, process = false
        for group in groups {
            for option in group.rows.flatMap(\.options) {
                guard let source = definitionsByKey[option.key] else { continue }
                if source.perMaterial && (source.isScalar || source.scalarElementDefinition != nil) {
                    material = true
                }
                guard nozzleCount > 1, source.indexedElementDefinition(at: 0) != nil,
                      case .element = StudioDesktopSettingIndex.resolve(key: source.key, sourceIndex: option.index,
                        extruderIndex: group.extruderIndex, motionExtruderIndex: min(motionExtruderIndex, nozzleCount - 1),
                        processExtruderIndex: min(processExtruderIndex, nozzleCount - 1), values: draft.values) else { continue }
                motion = motion || StudioDesktopSettingIndex.motionVariantKeys.contains(source.key)
                process = process || StudioDesktopSettingIndex.processVariantKeys.contains(source.key)
            }
        }
        return (material, motion, process)
    }
    private var valid: Bool { draft.hasChanges && draft.errors.isEmpty && !applying }

    var body: some View {
        let _ = StudioSettingsScrollDiagnostics.recordPanelBody(owner: draft)
        if part == .tabs {
            pageTabsBar(showsContext: embedded)
                .background(StudioColor.surface)
                .tint(StudioColor.textPrimary)
        } else if part == .rows, let tabsSignal {
            // The sidebar's pinned header draws these rows' page tabs from
            // this value (StudioSidebarPageTabs) instead of a second panel.
            // Only while the rows are live: unloaded, they stop updating it,
            // so the header falls back to the live tabs panel until they return.
            panel.environment(\.studioCompactValueFields, embedded)
                .onChange(of: tabsSnapshot, initial: true) { _, snapshot in tabsSignal.publish(snapshot) }
                .onAppear { tabsSignal.publish(tabsSnapshot) }
                .onDisappear { tabsSignal.reset() }
        } else {
            // The sidebar's number boxes drop − / + (owner, 28 Oct): about half
            // as wide. The sheet keeps them.
            panel.environment(\.studioCompactValueFields, embedded)
        }
    }

    /// Several sizes: the inputs of the per-size values (mode, printer, the values they scale).
    private var mirrorTrigger: String {
        guard scopedSession == nil, model.selection.severalSizes else { return "" }
        return ([model.selection.printer] + StudioModel.nozzleMirrorKeys.map { model.effectiveSettings[$0] ?? "" }).joined(separator: "|")
    }

    private var panel: some View {
        panelBody
            // A view task, so the read takes its own turn on the project lane.
            .task(id: mirrorTrigger) { if part != .tabs { await model.refreshNozzleMirrors() } }
    }

    private var panelBody: some View {
        VStack(spacing: 0) {
            if !embedded {
                header
                Divider()
                searchAndCategory
                Divider()
            } else if part != .rows {
                pageTabsBar(showsContext: true)
            }
            if embedded {
                // Inline in the scrolling sidebar: rows lay out at full height
                // and the sidebar itself scrolls, as on the desktop.
                formContent(metrics: formMetrics(width: embeddedWidth)).studioErased()
                    // Measure the containing sidebar's width, never a child's
                    // intrinsic width: large labels must not enlarge their own
                    // next layout pass inside the vertical ScrollView.
                    .containerRelativeFrame(.horizontal, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                        if width > 0 && abs(width - embeddedWidth) > 0.5 { embeddedWidth = width }
                        if width > 0 { EmbeddedGeometrySeed.values[EmbeddedGeometrySeed.key(part), default: (330, .zero)].width = width }
                    }
                    .id(currentPage?.id ?? presentation.scope.rawValue)
                    .accessibilityIdentifier("settings.scroll")
            } else {
                GeometryReader { geometry in
                    ScrollView {
                        formContent(metrics: formMetrics(width: geometry.size.width)).studioErased()
                    }
                    .id(currentPage?.id ?? presentation.scope.rawValue)
                    .accessibilityIdentifier("settings.scroll")
                    .scrollDismissesKeyboard(.never)
                }
            }
            if !embedded {
                Divider()
                footer
            }
        }
        // The panel's type ends here and the form's above (studioErased): under
        // this long run of modifiers it was 40 levels deep, close to what an
        // iPad's main-thread stack can resolve at the largest text sizes.
        .studioErased()
        .background(embedded ? StudioColor.surface : StudioColor.window)
        // Neutral tint: green is only the Apply capsule (fix 1).
        .tint(StudioColor.textPrimary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.panel")
        .onGeometryChange(for: CGRect.self) { geometry in
            // Only the horizontal extent places the keypad beside the panel.
            // Tracking the vertical position re-laid the whole panel on every
            // frame while the sidebar scrolled.
            let frame = geometry.frame(in: .global)
            return CGRect(x: frame.minX, y: 0, width: frame.width, height: 1)
        } action: { bounds in
            if numericContainerBounds != bounds { numericContainerBounds = bounds }
            if embedded { EmbeddedGeometrySeed.values[EmbeddedGeometrySeed.key(part), default: (330, .zero)].bounds = bounds }
        }
        .interactiveDismissDisabled(draft.hasChanges || applying)
        .alert("Keep your settings changes?", isPresented: $confirmClose) {
            Button("Apply changes") { Task { await apply(closeAfter: true) } }.disabled(!valid)
            Button("Discard changes", role: .destructive) { draft.discardChanges(); close() }
            Button("Keep editing", role: .cancel) {}
        } message: { Text("Your changes have not been applied to the project.") }
        .sheet(item: $presentation.editing) { item in
            StudioComplexSettingEditor(item: item, draft: draft, presentation: presentation)
        }
        .coordinateSpace(name: Self.helpSpace)
        // Beside the row that asked: in the sidebar the card opens over the
        // canvas, level with the row; in the sheet, next to the tapped label.
        .popover(item: $help, attachmentAnchor: helpAnchor.map {
            .rect(.rect(CGRect(x: embedded ? max(0, embeddedWidth - 28) : $0.x - 12, y: $0.y - 14, width: 24, height: 28)))
        } ?? .rect(.bounds), arrowEdge: .leading) { item in
            StudioSettingHelpCard(item: item,
                readOnlyReason: draft.readOnlyReason(for: item.key) ?? (item.readonly ? "Defined by the selected printer profile." : nil))
        }
        .task {
            // Restore the shared presentation after SwiftUI has mounted the
            // panel, rather than publishing while its first view is updating.
            await Task.yield()
            guard !Task.isCancelled else { return }
            committer.enabled = isEnabled
            if !embedded, let pending = StudioSettingsPresentation.pendingSearch {
                StudioSettingsPresentation.pendingSearch = nil
                if presentation.search != pending { presentation.search = pending }
                presentation.focusedKey = pending.isEmpty ? "search" : nil
            }
            let restored = presentation.focusedKey
            if restored == "search" {
                nativeFocusedKey = restored; focusedKey = nil
            } else {
                focusedKey = restored; nativeFocusedKey = nil
            }
            filteredSearch = search
            // The sidebar always shows Process. A schema without scopes (an
            // empty one before the project loads counts as unknown) uses All.
            if embedded { if presentation.scope != .process { presentation.scope = .process } }
            else if !model.settingDefinitions.isEmpty && model.settingDefinitions.allSatisfy({ $0.presetScopes.isEmpty }) {
                presentation.scope = .all
            }
            let material = min(max(0, presentation.materialIndex), max(0, model.selection.filaments.count - 1))
            if presentation.materialIndex != material { presentation.materialIndex = material }
        }
        .task(id: search) {
            let query = search
            // Keep rapid keyboard entry independent of rebuilding result rows.
            // Filtering changes only the row plan. Stable source identities
            // keep an onscreen editor/menu mounted when its decoration changes.
            if !query.isEmpty {
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            }
            guard !Task.isCancelled, query == search else { return }
            filteredSearch = query
        }
        .onChange(of: presentation.scope) { _, _ in
            focusedKey = nil; nativeFocusedKey = nil
        }
        .onChange(of: presentation.materialIndex) { _, _ in focusedKey = nil; nativeFocusedKey = nil }
        // The sidebar's tabs live in another instance: a page switch ends the field here.
        .onChange(of: presentation.category) { _, _ in if embedded { focusedKey = nil } }
        // So do its nozzle switches and Show all, as the sheet's own do.
        .onChange(of: presentation.motionExtruderIndex) { _, _ in finishEmbeddedField() }
        .onChange(of: presentation.processExtruderIndex) { _, _ in finishEmbeddedField() }
        .onChange(of: presentation.search) { _, _ in finishEmbeddedField() }
        .onChange(of: presentation.advanced) { _, _ in
            // Filtering can dismantle the focused UIKit input before its
            // delegate can publish resignation. Do not restore that stale key
            // when Advanced settings are shown again; keep the draft intact.
            if let key = focusedKey ?? presentation.focusedKey {
                StudioNumericField.finishEditing(identifier: "settings." + key)
            }
            focusedKey = nil; nativeFocusedKey = nil; presentation.focusedKey = nil
        }
        .onChange(of: isEnabled) { _, enabled in committer.enabled = enabled }
        .onChange(of: focusedKey) { old, key in
            // A field ends: the sidebar applies it after the short wait.
            if old != nil && old != key { scheduleAutoCommit() }
            if let key {
                nativeFocusedKey = nil
                presentation.focusedKey = key
            } else if nativeFocusedKey == nil {
                presentation.focusedKey = nil
            }
        }
        .onChange(of: nativeFocusedKey) { _, key in
            // Search uses SwiftUI focus. Inline setting fields share the UIKit
            // focus binding and must not lose focus to an unrelated reset.
            if let key {
                focusedKey = nil
                presentation.focusedKey = key
            } else if focusedKey == nil {
                presentation.focusedKey = nil
            }
        }
        // Lifecycle closures and tasks belong to one model. Keep the existing
        // subtree stable for ordinary updates, and replace it for a new owner.
        .id(ObjectIdentifier(model))
    }

    private func formMetrics(width: CGFloat) -> StudioSettingsFormMetrics {
        // Room for the value box (− value unit +) next to its label.
        StudioSettingsFormMetrics(contentWidth: width - 2 * (embedded ? 0 : StudioTheme.panelInset) - (embedded ? 0 : rowLeading),
            minimumControlWidth: embedded ? numericValueWidth + 2 * StudioSize.stepperDrawnWidth + StudioSize.unitSlot - 48
                : StudioSettingsFormMetrics.numericControlWidth(valueWidth: numericValueWidth - 48),
            accessibility: dynamicTypeSize.isAccessibilitySize)
    }

    @ViewBuilder private func formContent(metrics: StudioSettingsFormMetrics) -> some View {
        Group {
            if StudioDesktopSettingsLayout.bundled == nil {
                ContentUnavailableView("Settings could not be loaded", systemImage: "exclamationmark.triangle",
                                       description: Text("Close and reopen the app to try again."))
            } else if filtered.isEmpty, !model.initialized || model.settingDefinitions.isEmpty {
                // Still loading at launch: not a search, so no "No Results".
                HStack(spacing: StudioSpace.x8) {
                    ProgressView()
                    Text("Loading settings…").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            } else if filtered.isEmpty, searching {
                ContentUnavailableView.search(text: search)
            } else if filtered.isEmpty {
                Text("No settings on this page.").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                // Read once per update for every row's key.
                let shared = rowKeyShared(metrics: metrics)
                StudioSettingsLazyRows(entries: formEntries, eagerLimit: embedded ? 150 : 0) { entry in
                    let group = entry.group
                    if let row = entry.row {
                        // Each row redraws only when its own key changes: a
                        // keystroke or refresh elsewhere leaves it (and its
                        // native editor) untouched.
                        let standalone = entry.standaloneEditor
                        let title: String? = standalone ? (searching ? group.pageTitle + " · " + group.title : group.title) : nil
                        let items = desktopItems(row, group: group)
                        StudioSettingsRowBoundary(key: rowKey(row, group: group, items: items, title: title,
                                                              standalone: standalone, shared: shared)) {
                            if standalone {
                                // A script/notes section has one editor. Its meaningful
                                // group title becomes the row label instead of repeating
                                // a heading above an almost identical label.
                                VStack(alignment: .leading, spacing: 0) {
                                    desktopRow(row, items: items, group: group, metrics: metrics, title: title)
                                        .id(row.id)
                                    Rectangle().fill(StudioColor.divider).frame(height: 0.5)
                                        .accessibilityHidden(true)
                                }
                                .background { groupWellPiece(top: true, bottom: true) }
                                .padding(.top, groupGap)
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("settings.group." + group.id)
                                .accessibilityAddTraits(.isHeader)
                            } else {
                                desktopRow(row, items: items, group: group, metrics: metrics)
                                    // A fine rule between a group's rows; none after its last.
                                    .overlay(alignment: .bottom) {
                                        if row.id != group.rows.last?.id {
                                            Rectangle().fill(StudioColor.hairline).frame(height: 0.5)
                                                .padding(.leading, rowLeading).padding(.trailing, embedded ? StudioSpace.sidebarInset : 0)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .padding(.bottom, embedded && row.id == group.rows.last?.id ? StudioSpace.x4 : 0)
                                    .background { groupWellPiece(top: false, bottom: row.id == group.rows.last?.id) }
                                    .id(row.id)
                            }
                        }
                        .equatable()
                    } else {
                        StudioSectionHeader(searching ? group.pageTitle + " · " + group.title : group.title,
                                            symbol: StudioSettingsGroupIcon.symbol(for: group.title), style: .group, showsSymbol: true)
                            .padding(.leading, embedded ? StudioSpace.sidebarInset - StudioSpace.x16 : -StudioSpace.x16)
                            .padding(.trailing, embedded ? StudioSpace.sidebarInset - StudioSpace.x8 : 0)
                            .background { groupWellPiece(top: true, bottom: false) }
                            .padding(.top, groupGap)
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("settings.group." + group.id)
                    }
                }
            }
        }
        .padding(.horizontal, embedded ? 0 : StudioTheme.panelInset).padding(.bottom, embedded ? StudioSpace.x24 : StudioSpace.x12)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(StudioSettingsScope.allCases) { scope in
                    Button(scope.title) { presentation.selectScope(scope) }
                        .accessibilityIdentifier("settings.scope." + scope.rawValue)
                }
            } label: {
                // The sheet title is neutral text (fix 1), never the tint green.
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: StudioSpace.x8) {
                        Text(presentation.scope.title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                        StudioSymbol("chevron.down", size: 11, relativeTo: .caption, weight: .semibold, color: StudioColor.textTertiary)
                    }
                    if presentation.scope == .process || presentation.scope == .printer {
                        Text(selectedProfile).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.field))
            .tint(StudioColor.textPrimary)
            .accessibilityLabel(presentation.scope.title + " settings")
            .accessibilityValue(selectedProfile).accessibilityIdentifier("settings.scope")
            HStack(spacing: StudioSpace.x8) {
                Text("Advanced").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).accessibilityHidden(true)
                StudioSwitch("Advanced settings", isOn: $presentation.advanced, identifier: "settings.advanced")
            }.fixedSize().frame(minHeight: 44)
            // The hosting controller can keep shortcut actions across a panel rebind.
            // Capture the installed bindings so the action does not keep the panel's model.
            Button { [focus = $focusedKey, nativeFocus = $nativeFocusedKey, confirmation = $confirmClose, draft, close] in
                focus.wrappedValue = nil
                nativeFocus.wrappedValue = nil
                if draft.hasChanges { confirmation.wrappedValue = true } else { close() }
            } label: {
                StudioSymbol("xmark", size: 14, relativeTo: .subheadline, weight: .semibold, color: StudioColor.textSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }.buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.control))
                .accessibilityLabel("Close settings").accessibilityIdentifier("settings.close")
                .keyboardShortcut(.cancelAction)
                .disabled(applying)
        }.padding(.horizontal, StudioTheme.panelInset).padding(.vertical, StudioSpace.x4)
    }

    private var selectedProfile: String {
        switch presentation.scope {
        case .process: return model.catalog.processes.first { $0.name == model.selection.process }?.displayName ?? model.selection.process
        case .printer: return model.catalog.printers.first { $0.name == model.selection.printer }?.displayName ?? model.selection.printer
        case .filament, .all:
            guard model.selection.filaments.indices.contains(presentation.materialIndex) else { return "No filament selected" }
            let name = model.selection.filaments[presentation.materialIndex]
            return model.catalog.filaments.first { $0.name == name }?.displayName ?? name
        }
    }

    private var compactSearchContext: Bool {
        numericContainerBounds.width >= 600 && !dynamicTypeSize.isAccessibilitySize
    }

    private var materialPicker: some View {
        // A calm menu row (fix 9) instead of the system menu picker.
        StudioMenuValue("Filament", selection: $presentation.materialIndex,
                        options: model.selection.filaments.indices.map { index in
                            (value: index, label: "\(index + 1) · " + (model.catalog.filaments.first { $0.name == model.selection.filaments[index] }?.displayName
                                                                     ?? model.selection.filaments[index]))
                        },
                        identifier: "settings.material")
            .frame(maxWidth: compactSearchContext ? 320 : .infinity, minHeight: 44, alignment: .leading)
    }

    private var searchField: some View {
        HStack(spacing: 0) {
            Button { [focus = $focusedKey, nativeFocus = $nativeFocusedKey] in
                focus.wrappedValue = nil
                nativeFocus.wrappedValue = "search"
            } label: {
                StudioSymbol("magnifyingglass", size: 16, relativeTo: .body, color: StudioColor.textSecondary)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).keyboardShortcut("f", modifiers: .command)
                .accessibilityLabel("Search settings").accessibilityIdentifier("settings.search.focus")
            TextField("Search settings", text: $presentation.search)
                .studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                .padding(.trailing, 8)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .focused($nativeFocusedKey, equals: "search").submitLabel(.search)
                .onSubmit { nativeFocusedKey = nil }
                .accessibilityLabel("Search settings").accessibilityIdentifier("settings.search")
            if !search.isEmpty {
                Button { search = ""; focusedKey = nil; nativeFocusedKey = nil } label: {
                    StudioSymbol("xmark.circle.fill", size: 16, relativeTo: .body, color: StudioColor.textTertiary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Clear search").accessibilityIdentifier("settings.search.clear")
            }
        }.frame(maxWidth: .infinity, minHeight: 44)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
    }

    @ViewBuilder private var searchAndCategory: some View {
        let contexts = visibleContexts
        VStack(alignment: .leading, spacing: 4) {
            if currentPage?.fallback == true && !searching {
                Text("Additional settings").studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
            }
            let both = contexts.motion && contexts.process
            if contexts.motion {
                extruderPicker("Motion extruder", selection: $presentation.motionExtruderIndex, identifier: "settings.motion-extruder", both: both)
            }
            if contexts.process {
                extruderPicker("Process extruder", selection: $presentation.processExtruderIndex, identifier: "settings.process-extruder", both: both)
            }
            if contexts.motion || contexts.process { extruderNote }
            let contextLayout = compactSearchContext
                ? AnyLayout(HStackLayout(alignment: .center, spacing: 12))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            contextLayout {
                if contexts.material { materialPicker }
                searchField
            }
            if searching {
                Text(presentation.scope == .all ? "Results from all settings" : "Results from " + presentation.scope.title.lowercased() + " settings")
                    .studioFont(.caption).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.search.scope")
            }
        }.padding(.horizontal, StudioTheme.panelInset).padding(.vertical, StudioSpace.x8)
        pageTabsBar(showsContext: false)
    }

    /// Quality · Strength · Speed · Support · Others with a neutral underline
    /// (`StudioUnderlineTabs`); a page that differs from its preset shows the dot.
    /// `showsContext` adds the embedded nozzle switches and search note.
    private func pageTabsBar(showsContext: Bool) -> some View {
        StudioSettingsPageTabsBar(
            snapshot: tabsSnapshot, embedded: embedded, showsContext: showsContext,
            motionSelection: $presentation.motionExtruderIndex,
            processSelection: $presentation.processExtruderIndex,
            select: { value in
                focusedKey = nil; nativeFocusedKey = nil; search = ""; category = value
                if embedded { onPageSelected() }
            },
            clearSearch: { search = ""; focusedKey = nil; nativeFocusedKey = nil },
            extruderChanged: { focusedKey = nil })
            .equatable()
    }

    /// Everything the page tabs and the embedded context show, from the
    /// cached layout. The sidebar's rows publish it for the pinned header.
    private var tabsSnapshot: StudioSettingsTabsSnapshot {
        let filament = presentation.scope == .filament || presentation.scope == .all ? presentation.materialIndex : nil
        let contexts = visibleContexts
        var snapshot = StudioSettingsTabsSnapshot()
        snapshot.scope = presentation.scope
        snapshot.tabs = tabPages.map { .init(id: $0.id, title: $0.title, modified: pageModified($0, filament: filament)) }
        snapshot.fallback = desktopPages.filter(\.fallback).map { .init(id: $0.id, title: $0.title, scope: $0.scope) }
        snapshot.category = category
        if let page = currentPage {
            snapshot.current = snapshot.tabs.first { $0.id == page.id }
                ?? .init(id: page.id, title: page.title, modified: pageModified(page, filament: filament), scope: page.scope)
            snapshot.currentIsFallback = page.fallback
        }
        snapshot.searching = searching
        snapshot.filteredSearch = filteredSearch
        snapshot.motion = contexts.motion
        snapshot.process = contexts.process
        snapshot.motionIndex = presentation.motionExtruderIndex
        snapshot.processIndex = presentation.processExtruderIndex
        if contexts.motion || contexts.process {
            snapshot.extruderTitles = (0..<nozzleCount).map { extruderTitle($0).replacingOccurrences(of: " Extruder", with: " nozzle") }
        }
        return snapshot
    }

    /// The sheet's nozzle switch (`StudioSettingsExtruderPicker`).
    private func extruderPicker(_ title: String, selection: Binding<Int>, identifier: String, both: Bool) -> some View {
        StudioSettingsExtruderPicker(title: title, selection: selection, identifier: identifier, both: both,
            titles: (0..<nozzleCount).map { extruderTitle($0).replacingOccurrences(of: " Extruder", with: " nozzle") },
            changed: { focusedKey = nil })
    }

    private var extruderNote: some View { StudioSettingsExtruderNote() }

    private struct DesktopItem: Identifiable {
        let option: StudioDesktopSettingsLayout.Option
        let item: StudioSettingDefinition
        let issue: String?
        var id: String { option.id }
    }

    // MARK: - Setting rows (spec 2.2.5): label, preset reset, control

    /// A row's options with their displayed (resolved element) definitions.
    private func desktopItems(_ row: StudioDesktopSettingsLayout.Row, group: StudioDesktopSettingsLayout.Group) -> [DesktopItem] {
        row.options.compactMap { option -> DesktopItem? in
            guard let source = definitionsByKey[option.key] else { return nil }
            let resolution: StudioDesktopSettingIndex.Resolution = source.indexedElementDefinition(at: 0) == nil ? .wholeValue :
                StudioDesktopSettingIndex.resolve(key: source.key, sourceIndex: option.index,
                    extruderIndex: group.extruderIndex, motionExtruderIndex: min(motionExtruderIndex, nozzleCount - 1),
                    processExtruderIndex: min(processExtruderIndex, nozzleCount - 1), values: draft.values)
            let index: Int?
            let issue: String?
            switch resolution {
            case .wholeValue: index = nil; issue = nil
            case .element(let value): index = value; issue = nil
            case .unsupported(let reason): index = nil; issue = reason
            }
            let element = index.flatMap { source.indexedElementDefinition(at: $0) } ?? source.scalarElementDefinition ?? source
            let displayed = StudioSettingDefinition(key: element.key, type: element.type, label: element.label,
                category: element.category, description: element.description, unit: option.unit,
                minimum: element.minimum, maximum: element.maximum, mode: element.mode, enumChoices: element.enumChoices,
                readonly: element.readonly || ["extruder_printable_area", "extruder_printable_height"].contains(element.key),
                nullable: element.nullable, multiline: element.multiline,
                aliases: element.aliases, presetScopes: element.presetScopes, perMaterial: element.perMaterial,
                fullLabel: element.fullLabel, elementEditingIndex: element.elementEditingIndex)
            return .init(option: option, item: displayed, issue: issue)
        }
    }

    /// The values every row's key shares, read once per update.
    private func rowKeyShared(metrics: StudioSettingsFormMetrics) -> StudioSettingsRowKey.Shared {
        .init(draft: ObjectIdentifier(draft), model: ObjectIdentifier(model), presentation: ObjectIdentifier(presentation),
              committer: ObjectIdentifier(committer), session: scopedSession.map(ObjectIdentifier.init),
              embedded: embedded, metrics: metrics, numericControlWidth: sharedNumericControlWidth,
              numericUnitWidth: laneUnitWidth, numericValueWidth: pageLanes?.signature ?? numericValueWidth,
              containerBounds: numericContainerBounds, dynamicTypeSize: dynamicTypeSize, enabled: isEnabled,
              materialIndex: presentation.materialIndex, scope: scopedSession?.identity,
              sheetHasChanges: !embedded && draft.hasChanges)
    }

    /// Everything `desktopRow` reads for this row (see `StudioSettingsRowKey`).
    private func rowKey(_ row: StudioDesktopSettingsLayout.Row, group: StudioDesktopSettingsLayout.Group,
                        items: [DesktopItem], title: String?, standalone: Bool,
                        shared: StudioSettingsRowKey.Shared) -> StudioSettingsRowKey {
        let errors = draft.errors
        return StudioSettingsRowKey(
            row: row.id, label: row.label, subline: row.subline, level: ruleLevels[row.id] ?? 0,
            ruleDisabled: ruleDisabled(row, group: group), group: group.id, title: title,
            rule: !standalone && row.id != group.rows.last?.id, standalone: standalone,
            items: items.map { entry in
                let item = entry.item
                return .init(option: entry.option.id, optionLabel: entry.option.label, optionUnit: entry.option.unit,
                             definition: item, issue: entry.issue, value: fieldValue(item), error: errors[item.key],
                             readOnly: draft.readOnlyReason(for: item.key), editingIssue: editingIssue(item),
                             presetModified: presetModified(item),
                             displayedChanged: !embedded && isDisplayedChanged(item),
                             focused: focusedKey == controlKey(item),
                             choices: Self.filamentChoiceKeys.contains(item.key) && item.type == "int"
                                ? filamentChoices.map(\.label) : [])
            },
            shared: shared)
    }

    @ViewBuilder private func desktopRow(_ row: StudioDesktopSettingsLayout.Row, items: [DesktopItem],
                                         group: StudioDesktopSettingsLayout.Group,
                                         metrics: StudioSettingsFormMetrics, title: String? = nil) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if embedded {
                    embeddedDesktopRow(row, items: items, panelWidth: metrics.contentWidth)
                } else {
                    sheetDesktopRow(row, items: items, metrics: metrics, title: title)
                }
                // Several nozzle sizes: what the other sizes use (desktop lists these under the row).
                if items.count == 1, let caption = mirrorCaption(items[0].item.key) {
                    Text(caption).studioFont(.caption).foregroundStyle(StudioColor.textSecondary).monospacedDigit()
                        .padding(.bottom, StudioSpace.x4)
                        .accessibilityLabel("Other nozzle sizes: " + caption.replacingOccurrences(of: " → ", with: " millimeter nozzle, "))
                        .accessibilityIdentifier("settings.mirror." + items[0].item.key)
                }
            }
            // End the desktop-control type before the row's layout and decoration
            // modifiers; this chain reached 41 levels in the device build.
            .studioErased()
            .padding(.leading, rowLeading)
            .padding(.trailing, embedded ? StudioSpace.sidebarInset : 0)
            .padding(.vertical, !embedded && metrics.labelsAbove ? StudioSpace.x8 : 0)
            .frame(maxWidth: .infinity, minHeight: embedded ? rowTarget : StudioSize.settingRow, alignment: .leading)
            .overlay(alignment: .leading) {
                let level = ruleLevels[row.id] ?? 0
                if level > 0 {
                    Rectangle().fill(StudioColor.fieldBorder.opacity(0.6)).frame(width: 1.5)
                        .padding(.leading, rowLeading + (row.subline ? StudioSpace.x12 : 0) + CGFloat(level - 1) * StudioSpace.x16 + StudioSpace.x4)
                        .accessibilityHidden(true)
                }
            }
            .disabled(ruleDisabled(row, group: group))
            .opacity(ruleDisabled(row, group: group) ? 0.45 : 1)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings.desktop-row." + row.id)
        }
    }

    /// "0.2 → 0.1 · 0.6 → 0.3 · 0.8 → 0.4 mm", in several-sizes mode.
    private func mirrorCaption(_ key: String) -> String? {
        guard model.selection.severalSizes, let values = model.nozzleMirrors[key], !values.isEmpty else { return nil }
        let parts = values.keys.sorted { (Double($0) ?? 0) < (Double($1) ?? 0) }.map { size in
            size + " → " + String(format: "%g", ((values[size] ?? 0) * 1000).rounded() / 1000)
        }
        return parts.joined(separator: " · ") + " mm"
    }

    private func sheetDesktopRow(_ row: StudioDesktopSettingsLayout.Row, items: [DesktopItem],
                                 metrics: StudioSettingsFormMetrics, title: String?) -> some View {
        let first = items[0]
        let minimumControl = items.map { sheetMinimumControlWidth($0.item) }.max() ?? 44
        // Keep paired scalar values alongside the label when both fit. Wider
        // nullable/menu controls use the full row before falling back to one
        // column. Accessibility always keeps labels above a single column.
        let inlineColumns = metrics.columns(itemCount: items.count, minimumControlWidth: minimumControl,
                                            accessibility: dynamicTypeSize.isAccessibilitySize)
        let stacked = metrics.labelsAbove || minimumControl > StudioSettingsFormMetrics.controlWidth(in: metrics.valueWidth)
            || (items.count > 1 && inlineColumns < 2)
        let available = stacked ? metrics.contentWidth : metrics.valueWidth
        let columns = items.count == 2 ? metrics.columns(itemCount: items.count,
            minimumControlWidth: minimumControl, accessibility: dynamicTypeSize.isAccessibilitySize,
            availableWidth: available) : 1
        let cellWidth = metrics.cellWidth(columns: columns, availableWidth: available)
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: StudioSettingsFormMetrics.labelSpacing))
        // Longer numeric sequences keep the same label/value columns as
        // adjacent settings. Narrow and accessibility layouts stay stacked.
        let sequentialNumeric = items.count > 2 && items.allSatisfy { $0.item.isScalar && $0.item.isNumeric }
            && !dynamicTypeSize.isAccessibilitySize && !metrics.labelsAbove
            && minimumControl <= StudioSettingsFormMetrics.controlWidth(in: metrics.valueWidth)
        return Group {
            if sequentialNumeric {
                sheetNumericSequence(row, items: items, metrics: metrics, title: title)
            } else {
                layout {
                    HStack(spacing: StudioSpace.rowGap) {
                        desktopLabel(title ?? row.label, item: first.item)
                            .padding(.leading, rowIndent(row))
                        presetResetButton(items.map(\.item))
                    }
                    .frame(width: stacked ? metrics.contentWidth : metrics.labelWidth, alignment: .leading)
                    let valueLayout = columns == 2 ? AnyLayout(HStackLayout(alignment: .top, spacing: StudioSettingsFormMetrics.columnSpacing))
                        : AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
                    valueLayout {
                        ForEach(items) { entry in
                            desktopCell(entry.item, option: entry.option, width: cellWidth,
                                        showLabel: items.count > 1, resolutionIssue: entry.issue)
                        }
                    }
                    .frame(width: available, alignment: .leading)
                }
            }
        }
        .padding(.vertical, items.count > 1 ? StudioSpace.x4 : 0)
    }

    private func sheetNumericSequence(_ row: StudioDesktopSettingsLayout.Row, items: [DesktopItem],
                                      metrics: StudioSettingsFormMetrics, title: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: StudioSpace.rowGap) {
                desktopLabel(title ?? row.label, item: items[0].item)
                    .padding(.leading, rowIndent(row))
                presetResetButton(items.map(\.item))
            }
            .frame(width: metrics.contentWidth, alignment: .leading)
            ForEach(items) { entry in
                HStack(alignment: .center, spacing: StudioSettingsFormMetrics.labelSpacing) {
                    Text(entry.option.label)
                        .studioFont(.caption).foregroundStyle(StudioColor.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: metrics.labelWidth, alignment: .leading)
                        .accessibilityIdentifier("settings.sublabel." + controlKey(entry.item))
                    desktopCell(entry.item, option: entry.option, width: metrics.valueWidth,
                                showLabel: false, resolutionIssue: entry.issue)
                }
                .frame(minHeight: StudioSize.settingRow, alignment: .leading)
            }
        }
        .frame(width: metrics.contentWidth, alignment: .leading)
    }

    private func sheetMinimumControlWidth(_ item: StudioSettingDefinition) -> CGFloat {
        if item.isNumeric {
            return numericControlMinimum(item,
                valueWidth: numericValueWidth - 48)
        }
        return item.type == "bool" && !item.nullable ? StudioEmbeddedSettingsMetrics.switchMinimum : StudioSize.menuFieldRowMinWidth
    }

    @ViewBuilder private func embeddedDesktopRow(_ row: StudioDesktopSettingsLayout.Row, items: [DesktopItem], panelWidth: CGFloat) -> some View {
        let metrics = StudioEmbeddedSettingsMetrics(panelWidth: panelWidth,
            accessibility: dynamicTypeSize.isAccessibilitySize)
        let first = items[0]
        let minimums = items.map { embeddedMinimumControlWidth($0.item, single: items.count == 1) }
        let stacked = metrics.stacks(minimumControl: minimums.max() ?? 44,
            fullRow: items.count != 1 || !first.item.isScalar || first.item.multiline)
        let indent = rowIndent(row)
        // Compact inputs give their unused width back to the label while
        // retaining the shared trailing edge. Reset sits beside a changed label.
        let ordinarySwitch = first.item.type == "bool" && !first.item.nullable
        let compactNumber = first.item.isNumeric && sharedNumericControlWidth > metrics.maximumInlineControlWidth
        let inlineControlWidth = min(metrics.maximumInlineControlWidth,
                                     ordinarySwitch || compactNumber ? minimums[0] : max(minimums[0], sharedNumericControlWidth))
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                    HStack(alignment: .top, spacing: StudioEmbeddedSettingsMetrics.resetSpacing) {
                        desktopLabel(row.label, item: first.item).padding(.leading, indent)
                            .frame(width: metrics.stackedLabelWidth, alignment: .leading)
                        embeddedResetSlot(items.map(\.item))
                    }
                    if metrics.pairedColumns(minimumControls: minimums) == 2 {
                        HStack(alignment: .top, spacing: StudioEmbeddedSettingsMetrics.labelSpacing) {
                            ForEach(items) { entry in
                                desktopCell(entry.item, option: entry.option,
                                    width: (metrics.contentWidth - StudioEmbeddedSettingsMetrics.labelSpacing) / 2,
                                    showLabel: true, resolutionIssue: entry.issue)
                            }
                        }
                    } else if items.count > 1, !dynamicTypeSize.isAccessibilitySize,
                              items.allSatisfy({ $0.item.isScalar && $0.item.isNumeric }),
                              sharedNumericControlWidth + 64 <= metrics.contentWidth {
                        // A desktop line of several numbers (Overhang speed 10%…100%):
                        // one compact row each, sub-label left, box in the shared right column.
                        ForEach(items) { entry in
                            HStack(alignment: .center, spacing: StudioEmbeddedSettingsMetrics.labelSpacing) {
                                Text(entry.option.label)
                                    .studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.leading, StudioSpace.x12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .accessibilityIdentifier("settings.sublabel." + controlKey(entry.item))
                                desktopCell(entry.item, option: entry.option, width: sharedNumericControlWidth,
                                    showLabel: false, resolutionIssue: entry.issue)
                            }
                            .frame(minHeight: StudioSize.minimumTarget)
                        }
                    } else {
                        ForEach(items) { entry in
                            desktopCell(entry.item, option: entry.option, width: metrics.contentWidth,
                                showLabel: items.count > 1, resolutionIssue: entry.issue)
                        }
                    }
                }
                .frame(width: metrics.contentWidth, alignment: .leading)
                .padding(.vertical, StudioSpace.x4)
            } else {
                // The box sits flush with the panel's right edge; Reset follows the
                // label only on a changed row, so no empty lane is reserved.
                let flushLabelWidth = max(0, metrics.contentWidth - inlineControlWidth - StudioEmbeddedSettingsMetrics.labelSpacing)
                HStack(alignment: .center, spacing: StudioEmbeddedSettingsMetrics.labelSpacing) {
                    // Indentation consumes label space, never moves the value column.
                    HStack(alignment: .center, spacing: StudioEmbeddedSettingsMetrics.resetSpacing) {
                        desktopLabel(row.label, item: first.item).padding(.leading, indent)
                        presetResetButton(items.map(\.item))
                    }
                    .frame(width: flushLabelWidth, alignment: .leading)
                    desktopCell(first.item, option: first.option, width: inlineControlWidth,
                        showLabel: false, resolutionIssue: first.issue)
                }
            }
        }
    }

    private func embeddedResetSlot(_ items: [StudioSettingDefinition]) -> some View {
        ZStack {
            Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            presetResetButton(items)
        }.frame(width: StudioEmbeddedSettingsMetrics.resetWidth, height: rowTarget)
    }

    /// The sheet's compact box widths: numbers share one column width, menus a
    /// little wider for their labels; text, scripts and lists keep the full cell.
    private func sheetPreferredControlWidth(_ item: StudioSettingDefinition) -> CGFloat {
        if item.isNumeric && item.isScalar { return sharedNumericControlWidth }
        if item.type == "bool" && !item.nullable { return StudioEmbeddedSettingsMetrics.switchMinimum }
        if item.type == "enum" || (item.type == "bool" && item.nullable) { return 260 }
        return .infinity
    }

    private func embeddedMinimumControlWidth(_ item: StudioSettingDefinition, single: Bool) -> CGFloat {
        if item.isNumeric {
            // Match the editor's measured card and page lanes. Unit choosers
            // retain their entire target, and paired controls keep their shared column.
            guard single, item.isScalar, !Self.filamentChoiceKeys.contains(item.key) else { return sharedNumericControlWidth }
            return StudioSettingsFormMetrics.compactNumericControlWidth(valueWidth: laneValueWidth(item),
                passiveUnitWidth: laneUnitWidth)
        }
        if item.type == "bool" { return item.nullable ? StudioSize.menuFieldRowMinWidth : StudioEmbeddedSettingsMetrics.switchMinimum }
        if item.type == "enum" {
            // The menu label wraps inside the shared value column. An
            // unrelated longer choice must not force this whole row to stack.
            return StudioSize.menuFieldRowMinWidth
        }
        return 180
    }

    /// Calm sidebar (fix 17): rows and group titles share the one 20 pt
    /// inset; a changed row's dot hangs in it. The sheet indents rows 16.
    private var rowLeading: CGFloat { embedded ? StudioSpace.sidebarInset : StudioSpace.x16 }
    /// In the inspector each group is one block: its title and rows share a
    /// quiet well, with clear air between blocks, so settings that belong
    /// together read together. Every title and row is its own lazy child, so
    /// the well is drawn in pieces: the title is its top, the last row its bottom.
    @ViewBuilder private func groupWellPiece(top: Bool, bottom: Bool) -> some View {
        if embedded {
            UnevenRoundedRectangle(topLeadingRadius: top ? StudioRadius.tile : 0, bottomLeadingRadius: bottom ? StudioRadius.tile : 0,
                                   bottomTrailingRadius: bottom ? StudioRadius.tile : 0, topTrailingRadius: top ? StudioRadius.tile : 0,
                                   style: .continuous)
                .fill(StudioColor.window)
                .padding(.horizontal, StudioSpace.x8)
                .accessibilityHidden(true)
        }
    }
    /// The air between two group blocks in the inspector.
    private var groupGap: CGFloat { embedded ? StudioSpace.x12 : 0 }

    /// A row's own height: the inspector's compact rows, or the 44 pt touch target in the sheet.
    private var rowTarget: CGFloat {
        embedded && !dynamicTypeSize.isAccessibilitySize ? StudioSize.compactSettingRow : StudioSize.minimumTarget
    }

    private func desktopLabel(_ title: String, item: StudioSettingDefinition) -> some View {
        let modified = presetModified(item)
        let text = (title.isEmpty || item.key == "filament_flush_temp_fast" ? item.title : title)
            .replacingOccurrences(of: "(experimental)", with: " (experimental)")
            .replacingOccurrences(of: "  (experimental)", with: " (experimental)")
            // Desktop shows the raw config name here.
            .replacingOccurrences(of: "Enable accel_to_decel", with: "Limit deceleration")
        // Fix 10: the label stays neutral; a changed value shows the dot
        // before it, and Reset is also in the label's context menu.
        return Button { help = item } label: {
            Text(text)
                .studioFont(.rowLabel)
                .foregroundStyle(StudioColor.textPrimary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .studioModified(modified, spoken: false)
                .frame(maxWidth: .infinity, minHeight: rowTarget, alignment: .leading)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .simultaneousGesture(SpatialTapGesture(coordinateSpace: .named(Self.helpSpace)).onEnded { helpAnchor = $0.location })
            .contextMenu {
                Button("About this setting", systemImage: "info.circle") { help = item }
                if modified && (embedded || !draft.hasChanges) {
                    Button(scopedSession == nil ? "Back to the preset value" : "Use inherited value", systemImage: "arrow.counterclockwise") { resetToPreset([item]) }
                }
            }
            .accessibilityLabel("About " + item.title)
            .accessibilityValue(text + (modified ? ", changed from preset" : ""))
            .accessibilityIdentifier("settings.label." + controlKey(item))
            .help(item.description.isEmpty ? item.title : item.description)
    }

    /// The per-row "back to the preset value" arrow. The sidebar applies edits
    /// at once, so it always offers it; the sheet only while it has no draft.
    @ViewBuilder private func presetResetButton(_ items: [StudioSettingDefinition]) -> some View {
        let modified = items.filter(presetModified)
        if let first = modified.first, embedded || !draft.hasChanges {
            StudioResetButton(.value(title: first.title), identifier: "settings.presetReset." + controlKey(first)) {
                resetToPreset(modified)
            }
        }
    }

    private func presetModified(_ item: StudioSettingDefinition) -> Bool {
        if let session = scopedSession {
            return model.scopedSettingIsOverridden(item.key, index: item.elementEditingIndex, session: session)
        }
        return StudioSettingsPresetMarks.isModified(item.key, filament: isMaterialControl(item) ? presentation.materialIndex : nil,
                                             in: model.presetDifference)
    }

    private func pageModified(_ page: StudioDesktopSettingsLayout.Page, filament: Int?) -> Bool {
        if let session = scopedSession {
            return page.groups.flatMap(\.rows).flatMap(\.options).contains {
                model.scopedSettingIsOverridden($0.key, index: nil, session: session)
            }
        }
        return StudioSettingsPresetMarks.isModified(page, filament: filament, in: model.presetDifference)
    }

    private func resetToPreset(_ items: [StudioSettingDefinition]) {
        if let session = scopedSession {
            focusedKey = nil; nativeFocusedKey = nil
            Task { await model.resetScopedSettings(session, items: items.map { (key: $0.key, index: $0.elementEditingIndex) }) }
            return
        }
        let keys = Array(Set(items.map(\.key))).sorted()
        let filament = items.contains(where: isMaterialControl) ? presentation.materialIndex : nil
        focusedKey = nil; nativeFocusedKey = nil
        Task {
            let result = await model.resetToPreset(keys: keys, filament: filament)
            if result.didCommit { draft.adoptApplied(model.effectiveSettings, keys: keys); commitMessage = nil }
            else if case .notApplied(let message) = result { commitMessage = message }
        }
    }

    @ViewBuilder private func desktopCell(_ item: StudioSettingDefinition, option: StudioDesktopSettingsLayout.Option,
                                         width: CGFloat, showLabel: Bool, resolutionIssue: String? = nil) -> some View {
        let revertSlot = embedded ? 0 : StudioSettingsFormMetrics.revertSpacing + StudioSettingsFormMetrics.revertWidth
        // The sheet never stretches a number or menu across the page: a compact
        // box, flush right, with Revert beside it on the left.
        let controlWidth = embedded ? max(44, width - revertSlot)
            : min(max(44, width - revertSlot), sheetPreferredControlWidth(item))
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            if showLabel && !option.label.isEmpty {
                Text(option.label).studioFont(.caption).foregroundStyle(StudioColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("settings.sublabel." + controlKey(item))
            }
            if embedded {
                desktopControl(item, width: controlWidth, resolutionIssue: resolutionIssue)
                    .frame(width: controlWidth, alignment: .trailing)
            } else {
                HStack(alignment: .center, spacing: StudioSettingsFormMetrics.revertSpacing) {
                    Spacer(minLength: 0)
                    sheetRevert(item)
                    desktopControl(item, width: controlWidth, resolutionIssue: resolutionIssue)
                        .frame(width: controlWidth, alignment: .trailing)
                }
                .frame(width: width)
            }

            if let error = draft.errors[item.key] {
                Label(error, systemImage: "exclamationmark.circle")
                    .studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: controlWidth, alignment: .leading)
                    .accessibilityIdentifier("settings.error." + controlKey(item))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: width, alignment: .leading)
        // Fields stay editable while other work runs: an applied edit queues
        // behind it (and stops a running slice), never greys the rows out.
        .id(inputContextIdentity(item))
    }

    /// The sheet keeps its draft: Revert goes back to the value the draft
    /// began with (not the preset).
    private func sheetRevert(_ item: StudioSettingDefinition) -> some View {
        revert(item)
            .opacity(isDisplayedChanged(item) ? 1 : 0)
            .disabled(!isDisplayedChanged(item))
            .accessibilityHidden(!isDisplayedChanged(item))
    }

    @ViewBuilder private func desktopControl(_ item: StudioSettingDefinition, width: CGFloat, resolutionIssue: String?) -> some View {
        if model.selection.severalSizes && StudioSeveralSizesAuto.keys.contains(item.key) {
            // Several nozzle sizes: the engine sets these per nozzle size (desktop shows "Auto").
            HStack(spacing: StudioSpace.x8) {
                Text("Auto").studioFont(.value).foregroundStyle(StudioColor.textSecondary)
                StudioSymbol("lock", size: 12, relativeTo: .caption, color: StudioColor.textTertiary)
            }
            .frame(maxWidth: width, minHeight: rowTarget, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
            .accessibilityValue("Automatic for each nozzle size")
            .accessibilityIdentifier("settings." + controlKey(item) + ".auto")
        } else if item.key == "default_ams_type" {
            // Desktop shows this read-only: the AMS the printer preset times its loads with.
            Text(StudioDesktopSettingsLayout.amsTypeName(fieldValue(item))).studioFont(.value)
                .foregroundStyle(StudioColor.textSecondary)
                .frame(maxWidth: width, minHeight: rowTarget, alignment: .leading)
                .accessibilityLabel(item.title)
                .accessibilityIdentifier("settings." + controlKey(item) + ".readonly")
        } else if let reason = draft.readOnlyReason(for: item.key) ?? (item.readonly ? "Defined by the selected printer profile." : nil) {
            if item.key == "extruder_printable_area" {
                StudioReadOnlySettingDetails(title: item.title, rawValue: fieldValue(item),
                                             reason: reason, controlKey: controlKey(item)) {
                    focusedKey = nil; nativeFocusedKey = nil
                }
                .frame(maxWidth: width, alignment: .leading)
            } else {
                let rawValue = fieldValue(item)
                let displayedValue = ["bed_shape", "printable_area"].contains(item.key)
                    ? StudioDisplayFormat.areaSummary(rawValue) ?? rawValue
                    : (rawValue.isEmpty ? "—" : rawValue)
                // Keep the resolved scalar value exact. Vector/complex values,
                // nullable sentinels and an existing percent suffix stay intact.
                let unit = item.isNumeric && !rawValue.isEmpty && rawValue != "nil"
                    && !rawValue.hasSuffix("%") ? item.unit : ""
                HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x8) {
                    Text(displayedValue).studioFont(.value)
                        .foregroundStyle(StudioColor.textValue).lineLimit(2)
                    if !unit.isEmpty {
                        Text(unit).studioFont(.caption).foregroundStyle(StudioColor.textPrimary).fixedSize()
                    }
                    StudioSymbol("lock", size: 12, relativeTo: .caption, color: StudioColor.textTertiary)
                }.frame(maxWidth: width, minHeight: rowTarget, alignment: .leading)
                    .accessibilityElement(children: .ignore).accessibilityAddTraits(.isStaticText)
                    .accessibilityLabel(item.title)
                    .accessibilityValue(unit.isEmpty ? displayedValue : displayedValue + " " + unit)
                    .accessibilityHint(reason)
                    .help(reason)
                    .accessibilityIdentifier("settings.readonly." + controlKey(item))
            }
        } else if let issue = resolutionIssue ?? editingIssue(item) {
            // A note, not an error: grey with a lock (backlog §7).
            Label(issue, systemImage: "lock")
                .studioFont(.footnote).foregroundStyle(StudioColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: width, alignment: .leading)
        } else if item.isScalar && !item.multiline {
            editableControl(item, availableWidth: width)
        } else {
            Button {
                focusedKey = nil; nativeFocusedKey = nil; presentation.complexValue = draft.value(for: item.key); presentation.editing = item
            } label: {
                // A calm chevron row (no boxed "Edit…" button): the value's
                // first line, then a chevron; the whole row opens the editor.
                HStack(spacing: StudioSpace.x8) {
                    Text(complexSummary(item)).studioFont(.body).foregroundStyle(StudioColor.textValue)
                        .lineLimit(1).truncationMode(.tail)
                    StudioSymbol("chevron.right", size: 11, relativeTo: .caption, weight: .semibold, color: StudioColor.textTertiary)
                }
                .frame(maxWidth: width, minHeight: rowTarget, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.field))
                .accessibilityLabel("Edit " + item.title)
                .accessibilityValue(complexSummary(item))
                .accessibilityIdentifier("settings.complex." + item.key)
        }
    }

    /// A short preview for a complex value's row: its first line, or "Not set".
    private func complexSummary(_ item: StudioSettingDefinition) -> String {
        let stored = fieldValue(item)
        let readable: String
        if item.type == "string", let decoded = StudioSettingStringCodec.decode(stored) {
            readable = decoded
        } else if item.type == "strings", let entries = StudioSettingStringVectorCodec.decode(stored) {
            readable = item.perMaterial && entries.indices.contains(presentation.materialIndex)
                ? entries[presentation.materialIndex] : entries.joined(separator: ", ")
        } else { readable = stored }
        if ["bed_shape", "printable_area", "extruder_printable_area"].contains(item.key),
           let summary = StudioDisplayFormat.areaSummary(readable) { return summary }
        if let summary = StudioDisplayFormat.pointSummary(readable, type: item.type) { return summary }
        let first = readable.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return first.isEmpty || first == "[]" ? "Not set" : first
    }

    private func isMaterialControl(_ item: StudioSettingDefinition) -> Bool { item.perMaterial && item.isScalar }
    private func controlKey(_ item: StudioSettingDefinition) -> String {
        item.key + (item.elementEditingIndex.map { ".\($0)" } ?? "")
    }
    private func inputContextIdentity(_ item: StudioSettingDefinition) -> String {
        (scopedSession?.identity ?? "global") + ":" + controlKey(item) + (isMaterialControl(item) ? ":material:\(presentation.materialIndex)" : "")
    }
    /// The page's number fields in reading order, for Tab and Shift-Tab.
    private var numericFocusOrder: [String] {
        formEntries.flatMap { entry -> [String] in
            guard let row = entry.row else { return [] }
            return desktopItems(row, group: entry.group).map(\.item)
                .filter { $0.isNumeric && $0.isScalar && !$0.readonly }.map { controlKey($0) }
        }
    }
    /// Tab moves to the next number on the page, Shift-Tab to the previous one.
    /// At either end the focus stays where it is.
    private func focusNeighbor(of item: StudioSettingDefinition, forward: Bool) -> Bool {
        let order = numericFocusOrder
        guard let index = order.firstIndex(of: controlKey(item)) else { return false }
        let next = index + (forward ? 1 : -1)
        if order.indices.contains(next) { focusedKey = order[next] }
        return true
    }

    private func focusBinding(_ item: StudioSettingDefinition) -> Binding<Bool> {
        let material = isMaterialControl(item) ? presentation.materialIndex : nil
        let key = controlKey(item)
        return Binding(get: {
            (material == nil || material == presentation.materialIndex) && focusedKey == key
        }, set: { focused in
            guard material == nil || material == presentation.materialIndex else { return }
            if focused { focusedKey = key }
            else if focusedKey == key { focusedKey = nil }
        })
    }
    private func editingIssue(_ item: StudioSettingDefinition) -> String? {
        if let index = item.elementEditingIndex { return draft.indexedEditingIssue(for: item.key, index: index) }
        return isMaterialControl(item) ? draft.materialEditingIssue(for: item.key) : nil
    }
    private func fieldValue(_ item: StudioSettingDefinition, materialIndex: Int? = nil) -> String {
        if let index = item.elementEditingIndex { return draft.indexedValue(for: item.key, index: index) }
        return isMaterialControl(item) ? draft.materialValue(for: item.key, index: materialIndex ?? presentation.materialIndex) : draft.value(for: item.key)
    }
    private func setFieldValue(_ raw: String, _ item: StudioSettingDefinition, materialIndex: Int? = nil) {
        if let index = item.elementEditingIndex { draft.setIndexedValue(raw, for: item.key, index: index) }
        else if isMaterialControl(item) { draft.setMaterialValue(raw, for: item.key, index: materialIndex ?? presentation.materialIndex) }
        else { draft.setValue(raw, for: item.key) }
        // Every keystroke runs this: a published write notifies even when equal.
        if commitMessage != nil { commitMessage = nil }
        // Typing in a focused field waits for the field to end; a menu pick
        // or a switch flip starts the wait now.
        if focusedKey != controlKey(item) { scheduleAutoCommit() }
    }
    private func isDisplayedChanged(_ item: StudioSettingDefinition) -> Bool {
        if let index = item.elementEditingIndex { return draft.isIndexedChanged(for: item.key, index: index) }
        return isMaterialControl(item) ? draft.isMaterialChanged(for: item.key, index: presentation.materialIndex) : draft.isChanged(item.key)
    }
    private func revert(_ item: StudioSettingDefinition) -> some View {
        let material = presentation.materialIndex
        return Button {
            if let index = item.elementEditingIndex { draft.resetIndexed(for: item.key, index: index) }
            else if isMaterialControl(item) { draft.resetMaterial(for: item.key, index: material) }
            else { draft.reset(key: item.key) }
            if commitMessage != nil { commitMessage = nil }
        } label: {
            StudioSymbol("arrow.uturn.backward", size: 14, relativeTo: .subheadline, weight: .medium, color: StudioColor.textTertiary)
                .frame(width: StudioSettingsFormMetrics.revertWidth, height: StudioSize.minimumTarget).contentShape(Rectangle())
        }.buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.control))
            .studioIconButton("Revert " + item.title, symbol: "arrow.uturn.backward")
            .accessibilityIdentifier("settings.reset." + controlKey(item))
    }

    /// The sidebar applies its own edits (spec 2.2.5); the sheet never does.
    private func scheduleAutoCommit() {
        guard embedded else { return }
        let draft = draft, model = model, presentation = presentation
        let session = scopedSession
        let settle = model.workspace == .preview ? Duration.milliseconds(220) : nil
        committer.schedule(settleFor: settle, canCommit: {
            draft.hasChanges && draft.errors.isEmpty && draft.contextIssue == nil
        }, isBusy: { model.busy }, commit: {
            let message: String?
            if session != nil {
                let applied = await model.applyPendingOwnSettings()
                message = applied ? nil : model.ownSettingsBlockMessage ?? model.error
            } else { message = await StudioSettingsPanel.commit(draft, model: model) }
            // An equal write still redraws every observer of the presentation.
            if presentation.commitMessage != message { presentation.commitMessage = message }
        })
    }

    /// Ends the sidebar's field from a control in another instance (the
    /// pinned header): the row's editor can be replaced before it publishes
    /// losing focus. Clearing the key applies the edit after the short wait
    /// (onChange of focusedKey) and keeps the field from taking focus back
    /// when its row returns.
    private func finishEmbeddedField() {
        guard embedded, let key = focusedKey else { return }
        StudioNumericField.finishEditing(identifier: "settings." + key)
        focusedKey = nil
    }

    private var numericTypography: StudioSettingsPanelCache.NumericTypography {
        layoutCache.numericTypography(for: .current(dynamicTypeSize: dynamicTypeSize))
    }
    private var numericValueWidth: CGFloat { numericTypography.valueWidth(embedded: embedded) }
    private func numericUnit(_ item: StudioSettingDefinition) -> String {
        if item.key == "filament_cost" { return "per kg" }
        if ["float_or_percent", "floats_or_percents"].contains(item.type) { return "" }
        return ["percent", "percents"].contains(item.type) && item.unit.isEmpty ? "%" : item.unit
    }

    /// Every numeric and menu field reserves the same unit lane. It includes
    /// a full unit-selector target even when this row only paints passive text.
    /// Scale the widest common slicer unit with Dynamic Type, not per-row values.
    private var sharedNumericUnitWidth: CGFloat { numericTypography.unitWidth }

    /// The sidebar's lanes for the page in view (`StudioSettingsNumericLanes`);
    /// nil in the sheet, whose boxed fields keep the full lanes. While a
    /// number is being edited the page keeps the lanes it has.
    private var pageLanes: StudioSettingsNumericLanes.Lanes? {
        guard embedded else { return nil }
        let typography = numericTypography
        let key = StudioSettingsPanelCache.LanesKey(owner: ObjectIdentifier(draft), groups: groupsKey, values: draft.valuesVersion,
            valueWidth: typography.embeddedValueWidth, unitWidth: typography.unitWidth)
        return layoutCache.lanes(for: key, frozen: focusedKey != nil || nativeFocusedKey != nil) {
            typealias Lanes = StudioSettingsNumericLanes
            let full = Lanes.Lanes(value: typography.embeddedValueWidth, unit: typography.unitWidth)
            let fit: ([StudioSettingDefinition]) -> Lanes.Lanes = { definitions in
                Lanes.lanes(items: definitions.map { .init(type: $0.type, unit: numericUnit($0), stored: draft.value(for: $0.key)) },
                            full: full, valueWidth: typography.valueTextWidth, unitWidth: typography.unitTextWidth)
            }
            var lanes = fit(filtered)
            let byKey = definitionsByKey
            for group in groups {
                let keys = group.rows.flatMap(\.options).map(\.key)
                let value = fit(keys.compactMap { byKey[$0] }).value
                for key in keys { lanes.groupValues[key] = value }
            }
            return lanes
        }
    }
    private var laneUnitWidth: CGFloat { pageLanes?.unit ?? sharedNumericUnitWidth }
    private func laneValueWidth(_ item: StudioSettingDefinition) -> CGFloat {
        guard let lanes = pageLanes else { return numericValueWidth }
        return lanes.groupValues[item.key] ?? lanes.value
    }

    private var sharedNumericControlWidth: CGFloat {
        // The sidebar uses compact stepper signs alongside the value and unit.
        if embedded {
            return StudioSettingsFormMetrics.compactNumericControlWidth(valueWidth: numericValueWidth,
                passiveUnitWidth: sharedNumericUnitWidth)
        }
        return numericControlMinimum(valueWidth: numericValueWidth)
    }

    private func numericControlMinimum(valueWidth: CGFloat) -> CGFloat {
        StudioSettingsFormMetrics.numericControlWidth(valueWidth: valueWidth,
            passiveUnitWidth: sharedNumericUnitWidth)
    }

    private func numericControlMinimum(_ item: StudioSettingDefinition, valueWidth: CGFloat? = nil) -> CGFloat {
        numericControlMinimum(valueWidth: valueWidth ?? numericValueWidth)
    }

    private func compactControlWidth(_ availableWidth: CGFloat) -> CGFloat {
        StudioSettingsFormMetrics.compactControlWidth(availableWidth: availableWidth, preferredWidth: sharedNumericControlWidth)
    }

    private func numericSuffixWidth(_ item: StudioSettingDefinition) -> CGFloat {
        let metrics = UIFontMetrics(forTextStyle: .caption1)
        let font = metrics.scaledFont(for: .systemFont(ofSize: StudioFont.caption.size))
        let suffix = item.type == "float_or_percent" ? StudioSettingsNumericText.absoluteUnit(item.unit) : item.unit
        let measured = ceil((suffix as NSString).size(withAttributes: [.font: font]).width)
        // Caption, compact indicator and insets, with a full touch target.
        return item.type == "float_or_percent" ? max(44, measured + ceil(metrics.scaledValue(for: 11)) + 8) : measured
    }
    private func binding(_ item: StudioSettingDefinition) -> Binding<String> {
        // Capture the represented slot now. A queued UIKit/menu notification
        // can precede SwiftUI's next render after the material menu changes.
        let material = presentation.materialIndex
        return Binding(get: {
            let value = fieldValue(item, materialIndex: material)
            return item.type == "percent" ? value.replacingOccurrences(of: "%", with: "") : value
        }, set: {
            setFieldValue($0, item, materialIndex: material)
        })
    }
    private func numericBinding(_ item: StudioSettingDefinition) -> Binding<String> {
        let material = presentation.materialIndex
        return Binding(get: {
            StudioSettingsNumericText.displayed(fieldValue(item, materialIndex: material), type: item.type, nullable: item.nullable)
        }, set: { value in
            setFieldValue(StudioSettingsNumericText.stored(value, type: item.type, nullable: item.nullable,
                previous: fieldValue(item, materialIndex: material)), item, materialIndex: material)
        })
    }

    /// −/+ (and Up/Down arrows) step the shown value by the setting's step.
    private func stepValue(_ item: StudioSettingDefinition, by multiple: Double) {
        let value = numericBinding(item)
        let shown = value.wrappedValue
        let unit = item.type == "percent" ? "%" : item.unit
        let delta = StudioStepping.defaultStep(key: item.key, type: item.type, unit: unit, shown: shown) * multiple
        guard let next = StudioStepping.step(shown, by: delta, minimum: item.minimum, maximum: item.maximum,
                                             integer: item.type == "int", keepsPercent: false), next != shown else { return }
        value.wrappedValue = next
        scheduleAutoCommit()
    }

    @ViewBuilder private func editableControl(_ item: StudioSettingDefinition, availableWidth: CGFloat) -> some View {
        let value = binding(item)
        if item.nullable && item.type == "bool" {
            let current = fieldValue(item)
            StudioMenuField(title: item.title, value: current == "nil" ? "Automatic" : (["1", "true"].contains(current) ? "On" : "Off"),
                            selection: value, options: [("nil", "Automatic"), ("1", "On"), ("0", "Off")],
                            height: embedded ? rowTarget : StudioSize.menuFieldRow, minWidth: embedded ? nil : compactControlWidth(availableWidth),
                            identifier: "settings." + controlKey(item), filled: !embedded, alignsLeading: false)
            .frame(width: compactControlWidth(availableWidth), alignment: .trailing)
        } else {
            control(item, availableWidth: availableWidth)
        }
    }

    /// Integer options that name a project filament (0 = Default), shown as a menu.
    private static let filamentChoiceKeys: Set<String> = ["support_filament", "support_interface_filament", "wipe_tower_filament",
                                                          "wall_filament", "sparse_infill_filament", "solid_infill_filament"]
    /// The project's filaments as that menu lists them ("1 · PLA Basic").
    private var filamentChoices: [(value: String, label: String)] {
        model.selection.filaments.enumerated().map { index, name in
            (value: String(index + 1), label: "\(index + 1) · " + (model.catalog.filaments.first { $0.name == name }?.displayName ?? name))
        }
    }

    @ViewBuilder private func control(_ item: StudioSettingDefinition, availableWidth: CGFloat) -> some View {
        let value = binding(item)
        let material = presentation.materialIndex
        if item.type == "bool" {
            StudioSwitch(item.title, isOn: Binding(get: {
                let raw = value.wrappedValue; return raw == "1" || raw == "true"
            }, set: { value.wrappedValue = $0 ? "1" : "0" }), identifier: "settings." + controlKey(item))
                .frame(minHeight: rowTarget)
                .frame(width: availableWidth, alignment: .trailing)
        } else if Self.filamentChoiceKeys.contains(item.key) && item.type == "int" {
            // Desktop's filament combo: Default (0) or one of the project's filaments.
            let current = fieldValue(item)
            let filaments = filamentChoices
            let options: [(value: String, label: String)] = [("0", "Default")] + filaments
                + (current != "0" && !filaments.contains(where: { $0.value == current }) ? [(current, current)] : [])
            StudioMenuField(title: item.title, value: options.first { $0.value == current }?.label ?? current, selection: value,
                            options: options, height: embedded ? rowTarget : StudioSize.menuFieldRow, minWidth: embedded ? nil : compactControlWidth(availableWidth),
                            identifier: "settings." + controlKey(item), filled: !embedded, alignsLeading: false)
            .frame(width: compactControlWidth(availableWidth), alignment: .trailing)
        } else if item.type == "enum" && !item.enumChoices.isEmpty {
            let current = fieldValue(item)
            let shown = item.enumChoices.first { $0.value == current }?.label ?? (current == "nil" ? "Automatic" : current)
            let options: [(value: String, label: String)] = (item.nullable ? [("nil", "Automatic")] : [])
                + (!(item.nullable && current == "nil") && !item.enumChoices.contains(where: { $0.value == current }) ? [(current, current)] : [])
                + item.enumChoices.map { ($0.value, $0.label) }
            StudioMenuField(title: item.title, value: shown, selection: value, options: options,
                            height: embedded ? rowTarget : StudioSize.menuFieldRow, minWidth: embedded ? nil : compactControlWidth(availableWidth),
                            identifier: "settings." + controlKey(item), filled: !embedded, alignsLeading: false,
                            pictures: StudioChoicePictures.assets(for: item.enumChoices.map(\.value)))
            .frame(width: compactControlWidth(availableWidth), alignment: .trailing)
        } else if !item.isNumeric {
            textControl(item, availableWidth: availableWidth)
        } else {
            numericControl(item, availableWidth: availableWidth, material: material)
        }
    }

    /// `StudioValueField` around the native numeric editor: − value unit +.
    private func numericControl(_ item: StudioSettingDefinition, availableWidth: CGFloat, material: Int) -> some View {
        let numericValue = numericBinding(item)
        let shown = numericValue.wrappedValue
        let number = StudioSettingsDraft.numericValue(shown, type: item.type == "int" ? "int" : "float")
        let canDecrement = number.map { value in item.minimum.map { value > $0 } ?? true } ?? !item.nullable
        let canIncrement = number.map { value in item.maximum.map { value < $0 } ?? true } ?? !item.nullable
        let percentMode = item.type == "float_or_percent" && fieldValue(item, materialIndex: material).hasSuffix("%")
        let unit = numericUnit(item)
        let spokenUnit = item.type == "float_or_percent" ? (percentMode ? "percent" : StudioStepping.spokenUnit(item.unit))
            : StudioStepping.spokenUnit(unit)
        let error = draft.errors[item.key]
        // The field's value stays its exact text (tests and Voice Control read it);
        // the unit, the preset mark and any error are spoken as its hint.
        let hint = [spokenUnit.isEmpty ? nil : "In " + spokenUnit, presetModified(item) ? "Changed from preset" : nil,
                    error.map { "Needs fixing: " + $0 }].compactMap { $0 }.joined(separator: ". ")
        let focused = focusedKey == controlKey(item)
        let hitClearance = StudioSize.stepperHitWidth - StudioSize.stepperDrawnWidth
        let unitWidth = laneUnitWidth
        let modeWidth = unitWidth - hitClearance / 2
        // The sidebar's lane, or this row's own number when that is longer
        // (also while it is typed): never wider than the cell allows for.
        let preferredWidth = embedded
            ? min(numericValueWidth, max(laneValueWidth(item), ceil(numericTypography.valueTextWidth(shown)) + 2)) : numericValueWidth
        // Compact rows reserve only their actual insets, not removed steppers.
        let editorWidth = StudioSettingsFormMetrics.numericEditorWidth(availableWidth: availableWidth,
            preferredWidth: preferredWidth, passiveUnitWidth: unitWidth, compact: embedded)
        return StudioValueField(title: item.title, unit: unit, identifier: "settings." + controlKey(item),
                                canDecrement: canDecrement, canIncrement: canIncrement,
                                onDecrement: { stepValue(item, by: -1) }, onIncrement: { stepValue(item, by: 1) },
                                accessibilityValue: shown, focused: focused,
                                unitAccessory: item.type == "float_or_percent"
                                    ? AnyView(valueModeMenu(item, material: material, width: modeWidth)) : nil,
                                reservesTrailingHitSpace: true, passiveUnitWidth: unitWidth) {
            StudioNumericField(text: numericValue, title: item.title,
                               identifier: "settings." + controlKey(item), integer: item.type == "int",
                               allowsNegative: item.minimum == nil || item.minimum! < 0,
                               contextIdentity: inputContextIdentity(item),
                               trailingClearance: unitWidth + StudioSize.stepperDrawnWidth,
                               minimumHeight: embedded ? StudioSize.compactSettingRow : StudioTheme.minimumTarget,
                               containerBounds: numericContainerBounds,
                               isFocused: focusBinding(item),
                               onStep: { multiple in stepValue(item, by: multiple) },
                               onTab: { forward in focusNeighbor(of: item, forward: forward) })
                .frame(width: editorWidth)
                .accessibilityHint(hint)
        }
        .overlay {
            if error != nil {
                RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous)
                    .strokeBorder(StudioColor.dangerText, lineWidth: 1.5)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("settings.value." + controlKey(item))
        // A sidebar field narrower than its cell ends where switches and menus end.
        .frame(width: embedded ? compactControlWidth(availableWidth) : nil, alignment: .trailing)
    }

    private func valueModeMenu(_ item: StudioSettingDefinition, material: Int, width: CGFloat) -> some View {
        let percent = fieldValue(item, materialIndex: material).hasSuffix("%")
        let absolute = StudioSettingsNumericText.absoluteUnit(item.unit)
        let shownUnit = percent ? "%" : (absolute == "Absolute" ? "" : absolute)
        let automatic = fieldValue(item, materialIndex: material) == "nil"
        let identifier = "settings.mode." + controlKey(item)
        let entries = [
            StudioNativeMenuButton.Item(id: identifier + ".absolute", title: absolute, selected: !automatic && !percent, enabled: !automatic),
            StudioNativeMenuButton.Item(id: identifier + ".percent", title: "%", selected: !automatic && percent, enabled: !automatic)
        ]
        func setMode(_ usesPercent: Bool) {
            focusedKey = nil; nativeFocusedKey = nil
            // Read/write the represented material, preserving invalid input.
            let source = fieldValue(item, materialIndex: material)
            guard source != "nil" else { focusedKey = controlKey(item); return }
            let numeric = source.hasSuffix("%") ? String(source.dropLast()) : source
            setFieldValue(numeric + (usesPercent ? "%" : ""),
                          item, materialIndex: material)
        }
        return HStack(spacing: StudioSpace.x4) {
            Text(shownUnit).studioFont(.caption).lineLimit(1)
            StudioSymbol("chevron.up.chevron.down", size: 11, relativeTo: .caption,
                         weight: .semibold, color: StudioColor.textTertiary)
        }
        .foregroundStyle(StudioColor.textPrimary)
        .padding(.leading, StudioSpace.x4)
        .frame(width: width)
        .frame(minHeight: rowTarget)
        .allowsHitTesting(false).accessibilityHidden(true)
        .overlay {
            StudioNativeMenuButton(sections: [entries], enabled: true,
                                   actions: [identifier + ".absolute": { setMode(false) },
                                             identifier + ".percent": { setMode(true) }],
                                   accessibilityLabel: item.title + " value mode",
                                   accessibilityValue: automatic ? "N/A" : (percent ? "%" : absolute), identifier: identifier)
        }
    }

    private func textControl(_ item: StudioSettingDefinition, availableWidth: CGFloat) -> some View {
        let width = min(240, availableWidth)
        let suffixWidth = item.unit.isEmpty ? 0 : numericSuffixWidth(item) + 5
        let focused = focusedKey == controlKey(item)
        return HStack(spacing: StudioSpace.x4) {
            StudioTextField(text: binding(item), title: item.title,
                            identifier: "settings." + controlKey(item),
                            contextIdentity: inputContextIdentity(item),
                            isFocused: focusBinding(item))
                .frame(width: max(44, width - 18 - suffixWidth))
                .frame(minHeight: rowTarget)
            if !item.unit.isEmpty {
                Text(item.unit).studioFont(.caption).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityIdentifier("settings.unit." + controlKey(item))
            }
        }.padding(.horizontal, 9)
            .frame(width: width, alignment: .leading)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous)
                    .strokeBorder(draft.errors[item.key] != nil ? StudioColor.dangerText :
                        (focused ? StudioColor.accent : StudioColor.fieldBorder), lineWidth: focused || draft.errors[item.key] != nil ? 1.5 : 1)
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("settings.value." + controlKey(item))
    }

    /// The Printer and Filament sheets' footer (calm): the change count, a
    /// neutral Discard capsule and the one green Apply capsule.
    private var footer: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            if draft.changedValues.keys.contains(where: { key in !definitions.contains(where: { $0.key == key }) }) {
                Text("Includes changes in other settings sections.")
                    .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            }
            if let message = commitMessage {
                Text(message).studioFont(.caption).foregroundStyle(StudioColor.dangerText).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.commit-error")
            }
            if let issue = draft.contextIssue {
                Text(issue).studioFont(.caption).foregroundStyle(StudioColor.dangerText).fixedSize(horizontal: false, vertical: true)
            }
            let layout = !embedded && !dynamicTypeSize.isAccessibilitySize && numericContainerBounds.width >= 600
                ? AnyLayout(HStackLayout(alignment: .center, spacing: StudioSpace.x12))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
            layout {
                footerStatus
                footerActions
            }
        }.padding(.horizontal, embedded ? StudioSpace.x12 : StudioSpace.x20).padding(.vertical, StudioSpace.x8)
    }
    private var footerStatus: some View {
        HStack(spacing: StudioSpace.x12) {
            Text(draft.hasChanges ? "\(draft.changedValues.count) " + (draft.changedValues.count == 1 ? "change" : "changes") : "No changes")
                .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("settings.draft-status")
            Spacer(minLength: 0)
            if let invalidKey = draft.errors.keys.sorted().first {
                Button("Review \(draft.errors.count) " + (draft.errors.count == 1 ? "value" : "values")) {
                    focusedKey = nil; nativeFocusedKey = nil
                    if let index = draft.firstInvalidMaterialIndex(for: invalidKey) { presentation.materialIndex = index }
                    if let index = draft.firstInvalidIndexedIndex(for: invalidKey), index >= 0 {
                        // Review can move Printer from a sheet to All in the
                        // inspector. Keep its owning extruder in the shared
                        // presentation so that remount cannot hide the error.
                        if StudioDesktopSettingIndex.processVariantKeys.contains(invalidKey), index < nozzleCount {
                            presentation.processExtruderIndex = index
                        } else if StudioDesktopSettingIndex.motionVariantKeys.contains(invalidKey), index / 2 < nozzleCount {
                            presentation.motionExtruderIndex = index / 2
                        }
                    }
                    presentation.selectScope(.all)
                    presentation.search = invalidKey
                }.studioFont(.caption).foregroundStyle(StudioColor.dangerText)
                    .frame(minHeight: 44).contentShape(Rectangle())
                    .accessibilityIdentifier("settings.review-errors")
            }
        }
    }

    private var footerActions: some View {
        HStack(spacing: StudioSpace.x12) {
            Spacer(minLength: 0)
            Button(embedded ? "Revert" : "Discard") {
                draft.discardChanges(); commitMessage = nil; focusedKey = nil; nativeFocusedKey = nil
            }
            .buttonStyle(.studioSecondary)
            .disabled(!draft.hasChanges || applying)
            .accessibilityIdentifier("settings.discard")
            Button { Task { await apply(closeAfter: false) } } label: {
                HStack(spacing: StudioSpace.x8) {
                    if applying { ProgressView().controlSize(.small).tint(StudioColor.onAccent) }
                    Text("Apply")
                }
            }
            .buttonStyle(.studioPrimary)
            .disabled(!valid)
            .accessibilityIdentifier("settings.apply")
        }
    }

    /// The sidebar's apply bar uses the same commit path as the panel footer.
    @MainActor static func commit(_ draft: StudioSettingsDraft, model: StudioModel) async -> String? {
        guard draft.hasChanges, draft.errors.isEmpty else { return nil }
        let result = await model.updateSettings(draft)
        if result.didCommit { return model.error }
        return model.error ?? "The settings could not be applied. Your draft is preserved."
    }

    private func apply(closeAfter: Bool) async {
        guard valid else { return }
        applying = true
        defer { applying = false }
        focusedKey = nil; nativeFocusedKey = nil
        let result = await model.updateSettings(draft)
        if result.didCommit {
            commitMessage = model.error
            if closeAfter && !draft.hasChanges { close() }
        } else { commitMessage = model.error ?? "The settings could not be applied. Your draft is preserved." }
    }
}

/// Structured coordinates and vectors; scripts retain a multiline code editor.
private struct StudioComplexSettingEditor: View {
    let item: StudioSettingDefinition
    @ObservedObject var draft: StudioSettingsDraft
    @ObservedObject var presentation: StudioSettingsPresentation
    @Environment(\.dismiss) private var dismiss

    private var decodedString: Bool {
        item.type == "string" && StudioSettingStringCodec.decode(draft.value(for: item.key)) != nil
    }
    private var decodedEntries: [String]? {
        guard item.type == "strings", StudioSettingStringVectorCodec.decode(draft.value(for: item.key)) != nil else { return nil }
        return StudioSettingStringVectorCodec.decode(presentation.complexValue)
    }
    private var text: Binding<String> {
        Binding(get: { decodedString ? StudioSettingStringCodec.decode(presentation.complexValue) ?? presentation.complexValue
                                     : presentation.complexValue },
                set: { presentation.complexValue = decodedString ? StudioSettingStringCodec.encode($0) : $0 })
    }
    private func entry(_ index: Int) -> Binding<String> {
        Binding(get: { decodedEntries?[index] ?? "" }, set: { value in
            guard var entries = decodedEntries, entries.indices.contains(index) else { return }
            entries[index] = value
            presentation.complexValue = StudioSettingStringVectorCodec.encodeForEditor(entries)
        })
    }
    private func editor(_ value: Binding<String>, label: String) -> some View {
        TextEditor(text: value).font(.body.monospaced()).frame(minHeight: 180)
            .scrollContentBackground(.hidden)
            .foregroundStyle(StudioColor.textValue)
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .accessibilityLabel(label)
    }
    var body: some View {
        NavigationStack {
            StudioForm {
                if StudioStructuredSetting.rows(presentation.complexValue, type: item.type) != nil {
                    StudioStructuredSettingFields(item: item, raw: $presentation.complexValue)
                } else if let entries = decodedEntries {
                    ForEach(entries.indices, id: \.self) { index in
                        let label = (item.perMaterial ? "Filament " : "Value ") + String(index + 1)
                        Section { editor(entry(index), label: item.title + " · " + label) }
                            header: { StudioFormHeader(label) }
                    }
                    if entries.isEmpty { Text("No values.").foregroundStyle(StudioColor.textSecondary) }
                } else {
                    Section { editor(text, label: item.title) }
                        header: { StudioFormHeader(decodedString ? "Value" : "Serialized value") }
                        footer: {
                            Text(decodedString ? "Line breaks are preserved when saved." : "This value uses the slicer's text format.")
                                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                        }
                }
                if !item.description.isEmpty {
                    Section { Text(item.description).studioFont(.body).foregroundStyle(StudioColor.textSecondary) }
                }
            }
            .navigationTitle(item.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { draft.setValue(presentation.complexValue, for: item.key); dismiss() }
                        .buttonStyle(.studioPrimary)
                        .disabled(StudioStructuredSetting.rows(presentation.complexValue, type: item.type) != nil &&
                                  StudioStructuredSetting.issue(presentation.complexValue, definition: item) != nil)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }.presentationDetents([.large])
            .tint(StudioColor.textPrimary)
            .interactiveDismissDisabled(presentation.complexValue != draft.value(for: item.key))
    }
}


/// Memoized panel layout (see StudioSettingsPanel.definitionsKey).
@MainActor final class StudioSettingsPanelCache {
    enum Build: String, CaseIterable, Hashable { case definitions, pages, tabs, groups, form }
    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    /// Observe actual cache misses for an owned mounted panel/sidebar. Nil in
    /// the app; never publishes UI state or changes which work executes.
    static var buildObserverForTesting: ((StudioSettingsDraft, StudioSettingsPanelCache, Build) -> Void)?
    #endif
    func recordBuild(_ build: Build, owner: StudioSettingsDraft) {
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        Self.buildObserverForTesting?(owner, self, build)
        #endif
    }

    /// UIFontMetrics' existing default-trait measurement is retained. Track
    /// both UIKit category sources as well as the panel's SwiftUI environment
    /// so neither system settings nor a local Dynamic Type override reuse an
    /// earlier typography context. Token sizes also belong to this key.
    struct NumericTypographyKey: Equatable {
        let dynamicTypeSize: DynamicTypeSize
        let traitCategory: UIContentSizeCategory
        let preferredCategory: UIContentSizeCategory
        let legibility: Int
        let boldText: Bool
        let numericFontSize: CGFloat
        let unitFontSize: CGFloat

        @MainActor static func current(dynamicTypeSize: DynamicTypeSize,
                                      numericFontSize: CGFloat = StudioTheme.numericFontSize,
                                      unitFontSize: CGFloat = StudioFont.caption.size) -> Self {
            let traits = UITraitCollection.current
            return .init(dynamicTypeSize: dynamicTypeSize, traitCategory: traits.preferredContentSizeCategory,
                         preferredCategory: UIApplication.shared.preferredContentSizeCategory,
                         legibility: traits.legibilityWeight.rawValue, boldText: UIAccessibility.isBoldTextEnabled,
                         numericFontSize: numericFontSize, unitFontSize: unitFontSize)
        }
    }

    @MainActor final class NumericTypography {
        let embeddedValueWidth: CGFloat
        let sheetValueWidth: CGFloat
        let unitWidth: CGFloat
        private let valueFont: UIFont
        private let unitFont: UIFont

        init(key: NumericTypographyKey) {
            // These are the same fonts, samples, rounding and minimum widths
            // used by the uncached panel. Measure both presentations together.
            let valueFont = UIFontMetrics(forTextStyle: .body).scaledFont(
                for: .monospacedDigitSystemFont(ofSize: key.numericFontSize, weight: .regular))
            self.valueFont = valueFont
            embeddedValueWidth = max(58, ceil(("0000.0" as NSString).size(withAttributes: [.font: valueFont]).width) + 2)
            sheetValueWidth = max(84, ceil(("-0000.00" as NSString).size(withAttributes: [.font: valueFont]).width) + 2)
            let metrics = UIFontMetrics(forTextStyle: .caption1)
            let unitFont = metrics.scaledFont(for: .systemFont(ofSize: key.unitFontSize))
            self.unitFont = unitFont
            let widest = ["mm/s²", "mm³/s", "per kg", "g/cm³", "layers", "∆°C"].map {
                ceil(($0 as NSString).size(withAttributes: [.font: unitFont]).width)
            }.max() ?? 0
            unitWidth = StudioSettingsFormMetrics.reservedUnitWidth(textWidth: widest, indicatorWidth: metrics.scaledValue(for: 11))
        }

        func valueWidth(embedded: Bool) -> CGFloat { embedded ? embeddedValueWidth : sheetValueWidth }
        /// A number or a unit as the fields draw them.
        func valueTextWidth(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: valueFont]).width }
        func unitTextWidth(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: unitFont]).width }
    }

    private var numericTypographyKey: NumericTypographyKey?
    private var cachedNumericTypography: NumericTypography?

    func numericTypography(for key: NumericTypographyKey) -> NumericTypography {
        if numericTypographyKey == key, let cachedNumericTypography { return cachedNumericTypography }
        let measured = NumericTypography(key: key)
        numericTypographyKey = key
        cachedNumericTypography = measured
        return measured
    }

    struct DefinitionsKey: Equatable {
        // `baseline` is the baseline's available-key generation, not its value
        // generation. Other schema/scope and value-dependent keys stay exact.
        let address: UInt, count: Int, first: String?, last: String?, baseline: Int, scope: String
        // Generations are local to a draft. Preserve safety when a shared cache
        // receives a replacement draft with the same numeric generation.
        var owner: UUID? = nil
    }
    struct PagesKey: Equatable {
        let definitions: DefinitionsKey, printer: String, printerModel: String, flavor: String, searching: Bool
        // Import/replace can change a selected preset's metadata under the same
        // name. Both inputs affect desktop page/group visibility.
        var nozzleCount = 1
        var vendor = ""
    }
    struct GroupsKey: Equatable {
        let pages: PagesKey, search: String, category: String, advanced: Bool, silent: String, chamber: String
        var periodic: String = ""
        var rules = 0
        var changed = 0
    }
    var levelsKey: GroupsKey?
    var levels: [String: Int] = [:]
    struct ContextsKey: Equatable { let groups: GroupsKey, values: Int, motion: Int, process: Int }
    struct TabsKey: Equatable {
        let pages: PagesKey, advanced: Bool, silent: String, chamber: String
        var periodic: String = ""
        var rules = 0
        var changed = 0
    }
    struct FormKey: Equatable { let groups: GroupsKey, embedded: Bool }
    private var formEntriesByKey: [(key: FormKey, entries: [StudioSettingsRowPlan.Entry])] = []
    private var groupsByKey: [(key: GroupsKey, groups: [StudioDesktopSettingsLayout.Group], filtered: [StudioSettingDefinition])] = []
    private let pageCacheLimit = 8

    /// `owner`: generations are local to a draft. The full lanes stand for the text size.
    struct LanesKey: Equatable {
        let owner: ObjectIdentifier, groups: GroupsKey, values: Int, valueWidth: CGFloat, unitWidth: CGFloat
        func samePage(as other: LanesKey) -> Bool {
            owner == other.owner && groups == other.groups && valueWidth == other.valueWidth && unitWidth == other.unitWidth
        }
    }
    private var lanesKey: LanesKey?
    private var cachedLanes: StudioSettingsNumericLanes.Lanes?
    /// `frozen`: a number on this page is being edited, so nothing moves under the keyboard.
    func lanes(for key: LanesKey, frozen: Bool, build: () -> StudioSettingsNumericLanes.Lanes) -> StudioSettingsNumericLanes.Lanes {
        if let lanesKey, let cachedLanes, lanesKey == key || (frozen && lanesKey.samePage(as: key)) { return cachedLanes }
        let lanes = build()
        lanesKey = key; cachedLanes = lanes
        return lanes
    }
    func groups(for key: GroupsKey, build: () -> ([StudioDesktopSettingsLayout.Group], [StudioSettingDefinition]))
        -> (groups: [StudioDesktopSettingsLayout.Group], filtered: [StudioSettingDefinition]) {
        if let hit = groupsByKey.first(where: { $0.key == key }) { return (hit.groups, hit.filtered) }
        let value = build()
        groupsByKey.append((key, value.0, value.1))
        if groupsByKey.count > pageCacheLimit { groupsByKey.removeFirst() }
        return (value.0, value.1)
    }
    func formEntries(for key: FormKey, build: () -> [StudioSettingsRowPlan.Entry]) -> [StudioSettingsRowPlan.Entry] {
        if let hit = formEntriesByKey.first(where: { $0.key == key }) { return hit.entries }
        let entries = build()
        formEntriesByKey.append((key, entries))
        if formEntriesByKey.count > pageCacheLimit { formEntriesByKey.removeFirst() }
        return entries
    }
    var tabsKey: TabsKey?
    var tabPages: [StudioDesktopSettingsLayout.Page] = []
    var definitionsKey: DefinitionsKey?
    var definitions: [StudioSettingDefinition] = []
    var byKey: [String: StudioSettingDefinition] = [:]
    var pagesKey: PagesKey?
    var pages: [StudioDesktopSettingsLayout.Page] = []
    var contextsKey: ContextsKey?
    var contexts = (material: false, motion: false, process: false)
}
