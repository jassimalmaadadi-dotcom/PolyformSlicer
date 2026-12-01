import XCTest
import SwiftUI
import UIKit
@testable import Studio

final class StudioSettingsVirtualizationTests: XCTestCase {
    private func row(_ id: String, key: String? = nil) -> StudioDesktopSettingsLayout.Row {
        .init(id: id, label: id, options: [.init(key: key ?? id, index: nil, label: "", unit: "mm")],
              mode: "simple", subline: false, fallback: false)
    }

    private func group(_ id: String, rows: [StudioDesktopSettingsLayout.Row]) -> StudioDesktopSettingsLayout.Group {
        .init(id: id, title: id, rows: rows, scope: "process", pageTitle: "Quality")
    }

    @MainActor
    func testPageLayoutCacheReusesTabsAndInvalidatesRealInputs() {
        let cache = StudioSettingsPanelCache()
        let definition = StudioSettingsPanelCache.DefinitionsKey(address: 1, count: 1, first: "a", last: "a", baseline: 1, scope: "process")
        let pages = StudioSettingsPanelCache.PagesKey(definitions: definition, printer: "P", printerModel: "M", flavor: "", searching: false)
        func key(_ page: String, advanced: Bool = false, search: String = "") -> StudioSettingsPanelCache.GroupsKey {
            .init(pages: pages, search: search, category: page, advanced: advanced, silent: "0", chamber: "0")
        }
        var groupBuilds = 0, formBuilds = 0
        func groups(_ key: StudioSettingsPanelCache.GroupsKey) -> [StudioDesktopSettingsLayout.Group] {
            cache.groups(for: key) { groupBuilds += 1; return ([group(key.category, rows: [row("a")])], []) }.groups
        }
        func form(_ key: StudioSettingsPanelCache.GroupsKey) -> [StudioSettingsRowPlan.Entry] {
            cache.formEntries(for: .init(groups: key, embedded: true)) {
                formBuilds += 1
                return StudioSettingsRowPlan(groups: groups(key), embedded: true, multilineKeys: []).entries
            }
        }
        let quality = key("quality"), strength = key("strength")
        XCTAssertEqual(form(quality).map(\.id), [.header(group: "quality"), .row(group: "quality", row: "a")])
        _ = form(strength)
        _ = groups(quality) // second panel reads the same page
        _ = form(quality)   // returning to a tab retains its plan
        XCTAssertEqual(groupBuilds, 2); XCTAssertEqual(formBuilds, 2)
        _ = form(key("quality", advanced: true)); _ = form(key("quality", search: "wall"))
        XCTAssertEqual(groupBuilds, 4); XCTAssertEqual(formBuilds, 4)
        for index in 0..<8 { _ = form(key("other-\(index)")) }
        let countBefore = formBuilds
        _ = form(quality)
        XCTAssertEqual(formBuilds, countBefore + 1, "Old pages are evicted to keep the cache bounded")
    }

    func testEveryGroupHeaderAndSettingIsAnIndependentLazyEntry() {
        let groups = [group("first", rows: [row("a"), row("b")]), group("second", rows: [row("c")])]
        let plan = StudioSettingsRowPlan(groups: groups, embedded: true, multilineKeys: [])
        XCTAssertEqual(plan.entries.map(\.id), [.header(group: "first"), .row(group: "first", row: "a"),
            .row(group: "first", row: "b"), .header(group: "second"), .row(group: "second", row: "c")])
        XCTAssertEqual(plan.entries.filter { $0.row != nil }.count, 3)
        XCTAssertTrue(plan.entries.allSatisfy { !$0.standaloneEditor })
    }

    func testFilteringEarlierRowsAndChangingLabelsRetainsSurvivingIdentity() {
        let before = StudioSettingsRowPlan(groups: [group("shared", rows: [row("a"), row("b")])],
                                           embedded: true, multilineKeys: [])
        var source = row("b")
        // Search/dependent filtering can change the represented options while
        // the original source row remains the same logical editor container.
        source.options = [.init(key: "b", index: "1", label: "Updated label", unit: "mm/s")]
        let after = StudioSettingsRowPlan(groups: [group("shared", rows: [source])], embedded: true, multilineKeys: [])
        XCTAssertEqual(before.entries.last?.id, after.entries.last?.id)
        XCTAssertEqual(after.entries.last?.row?.options.first?.id, "b:1")
        XCTAssertEqual(after.entries.count, 2)
    }

    func testRepeatedSourceRowNamesInDifferentGroupsCannotCollide() {
        let groups = [group("a/b", rows: [row("c")]), group("a", rows: [row("b/c")]),
                      group("extruder.0", rows: [row("limit")]), group("extruder.1", rows: [row("limit")])]
        let plan = StudioSettingsRowPlan(groups: groups, embedded: true, multilineKeys: [])
        XCTAssertEqual(Set(plan.entries.map(\.id)).count, plan.entries.count)
    }

    func testStandaloneScriptKeepsOneTitledRowAndEmbeddedKeepsItsHeader() {
        let groups = [group("script", rows: [row("start", key: "start_gcode")])]
        let sheet = StudioSettingsRowPlan(groups: groups, embedded: false, multilineKeys: ["start_gcode"])
        let embedded = StudioSettingsRowPlan(groups: groups, embedded: true, multilineKeys: ["start_gcode"])
        XCTAssertEqual(sheet.entries.count, 1)
        XCTAssertTrue(sheet.entries[0].standaloneEditor)
        XCTAssertEqual(embedded.entries.count, 2)
        XCTAssertFalse(embedded.entries[1].standaloneEditor)
        XCTAssertEqual(sheet.entries[0].id, embedded.entries[1].id)
    }

    func testEmptyFilteredGroupsDoNotLeaveOrphanHeaders() {
        let plan = StudioSettingsRowPlan(groups: [group("empty", rows: []), group("shown", rows: [row("a")])],
                                         embedded: true, multilineKeys: [])
        XCTAssertEqual(plan.entries.map(\.id), [.header(group: "shown"), .row(group: "shown", row: "a")])
    }

    func testBundledRepeatedExtruderPagesHaveUniqueStableEntryIdentities() throws {
        let layout = try XCTUnwrap(StudioDesktopSettingsLayout.bundled)
        let keys = Set(layout.pages.flatMap(\.groups).flatMap(\.rows).flatMap(\.options).map(\.key))
        let pages = layout.pages(scope: .all, availableKeys: keys, nozzleCount: 2, printerModel: "")
        let groups = pages.flatMap(\.groups)
        for row in groups.flatMap(\.rows) {
            XCTAssertEqual(Set(row.options.map(\.id)).count, row.options.count,
                           "Source option identities must distinguish the controls in row \(row.id)")
        }
        for embedded in [false, true] {
            let plan = StudioSettingsRowPlan(groups: groups, embedded: embedded, multilineKeys: [])
            XCTAssertEqual(Set(plan.entries.map(\.id)).count, plan.entries.count)
            XCTAssertEqual(plan.entries.filter { $0.row != nil }.count, groups.reduce(0) { $0 + $1.rows.count })
        }
    }

    @MainActor func testEmbeddedOuterScrollRealizesOnlyNearbySettingControls() async throws {
        try await verifyLazyMount(embedded: true)
    }

    @MainActor func testStandaloneSheetScrollRealizesOnlyNearbySettingControls() async throws {
        try await verifyLazyMount(embedded: false)
    }

    /// A sidebar page within the eager limit is built whole, so scrolling it
    /// builds nothing; a longer one (above) stays lazy.
    @MainActor func testEmbeddedShortPageBuildsEveryRowUpFront() async throws {
        let mounted = try MountedForm(embedded: true, rows: 120)
        defer { mounted.close() }
        await wait { mounted.log.made.contains(.row(group: "fixture", row: "row.119")) }
        XCTAssertTrue(mounted.log.made.contains(.row(group: "fixture", row: "row.119")),
                      "The last row of a short page exists before any scroll")
        XCTAssertEqual(mounted.log.made.count, 121, "Every row of the page (and its group header) is built once")
    }

    @MainActor func testOffscreenSettingCanBeRevealedByStableScrollTarget() async throws {
        let mounted = try MountedForm(embedded: true)
        defer { mounted.close() }
        await wait { mounted.log.made.contains(.row(group: "fixture", row: "edit")) }
        let target = StudioSettingsRowPlan.ID.row(group: "fixture", row: "row.399")
        XCTAssertFalse(mounted.log.made.contains(target))
        mounted.state.scrollTarget = target
        await wait { mounted.log.made.contains(target) }
        XCTAssertTrue(mounted.log.made.contains(target))
        XCTAssertLessThan(mounted.log.made.count, 200, "Revealing one destination must not eagerly construct the entire form")
    }

    @MainActor func testFocusedEditorAndMenuSurviveHeightFilteringAndDynamicTypeChanges() async throws {
        let mounted = try MountedForm(embedded: true)
        defer { mounted.close() }
        await wait { mounted.field != nil && mounted.menu?.menu != nil }
        let field = try XCTUnwrap(mounted.field), button = try XCTUnwrap(mounted.menu)
        let menu = try XCTUnwrap(button.menu)
        mounted.state.focused = true
        await wait { field.isFirstResponder }
        XCTAssertTrue(field.isFirstResponder)
        field.text = "0."
        field.sendActions(for: .editingChanged)
        XCTAssertEqual(mounted.state.value, "0.")

        mounted.state.showError = true
        mounted.state.showDependent = false
        mounted.state.typeSize = .accessibility3
        mounted.state.stamp = 1
        await wait { mounted.log.updated[.row(group: "fixture", row: "edit")] == 1 }
        XCTAssertTrue(mounted.field === field, "A visible UIKit editor must keep its instance when a row changes height")
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertEqual(field.text, "0.")
        XCTAssertEqual(mounted.state.value, "0.", "An incomplete edit belongs to the shared draft, not a recycled row")
        XCTAssertTrue(mounted.menu === button)
        XCTAssertTrue(button.menu === menu, "Unchanged menu entries must retain the active presentation")
        XCTAssertEqual(mounted.log.madeCounts[.row(group: "fixture", row: "edit")], 1)
    }

    @MainActor private func verifyLazyMount(embedded: Bool) async throws {
        let mounted = try MountedForm(embedded: embedded)
        defer { mounted.close() }
        await wait { mounted.log.made.contains(.row(group: "fixture", row: "edit")) }
        XCTAssertTrue(mounted.log.made.contains(.row(group: "fixture", row: "edit")))
        XCTAssertLessThan(mounted.log.made.count, 200,
                          "A viewport must construct a bounded nearby subset of 400 controls, including inside the outer sidebar LazyVStack")
        XCTAssertFalse(mounted.log.made.contains(.row(group: "fixture", row: "row.399")))
    }

    @MainActor private func wait(_ condition: @escaping () -> Bool) async {
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        await fulfillment(of: [shown], timeout: 3)
        XCTAssertTrue(condition())
    }

    @MainActor private final class FormState: ObservableObject {
        @Published var showError = false
        @Published var showDependent = true
        @Published var focused = false
        @Published var value = "0.2"
        @Published var stamp = 0
        @Published var typeSize = DynamicTypeSize.large
        @Published var scrollTarget: StudioSettingsRowPlan.ID?
    }

    @MainActor private final class MountLog {
        var made: Set<StudioSettingsRowPlan.ID> = []
        var madeCounts: [StudioSettingsRowPlan.ID: Int] = [:]
        var updated: [StudioSettingsRowPlan.ID: Int] = [:]
    }

    private struct Witness: UIViewRepresentable {
        let id: StudioSettingsRowPlan.ID
        let stamp: Int
        let log: MountLog
        func makeUIView(context: Context) -> UIView {
            log.made.insert(id)
            log.madeCounts[id, default: 0] += 1
            return UIView()
        }
        func updateUIView(_ view: UIView, context: Context) { log.updated[id] = stamp }
    }

    private struct Host: View {
        @ObservedObject var state: FormState
        let log: MountLog
        let embedded: Bool
        var rows = 400

        private var entries: [StudioSettingsRowPlan.Entry] {
            func row(_ id: String) -> StudioDesktopSettingsLayout.Row {
                .init(id: id, label: id, options: [.init(key: id, index: nil, label: "", unit: "")],
                      mode: "simple", subline: false, fallback: false)
            }
            var rows = [row("edit")]
            if state.showDependent { rows.append(row("dependent")) }
            rows += (2..<self.rows).map { row("row.\($0)") }
            let group = StudioDesktopSettingsLayout.Group(id: "fixture", title: "Fixture", rows: rows,
                                                          scope: "process", pageTitle: "Quality")
            return StudioSettingsRowPlan(groups: [group], embedded: embedded, multilineKeys: []).entries
        }

        var body: some View {
            ScrollViewReader { proxy in
                Group {
                    if embedded {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                                Text("Printer").frame(height: 44)
                                Text("Filament").frame(height: 44)
                                Section { form } header: { Text("Process").frame(height: 44) }
                            }
                        }
                    } else {
                        VStack(spacing: 0) {
                            Text("Settings").frame(height: 44)
                            GeometryReader { geometry in
                                ScrollView { form.frame(width: geometry.size.width) }
                            }
                            Text("Apply").frame(height: 44)
                        }
                    }
                }
                .onChange(of: state.scrollTarget) { _, target in
                    if let target { proxy.scrollTo(target, anchor: .top) }
                }
            }
            .frame(width: 420, height: 640)
            .environment(\.dynamicTypeSize, state.typeSize)
        }

        // Match the production panel's single VStack inside the outer Section.
        private var form: some View {
            VStack(spacing: 0) {
                StudioSettingsLazyRows(entries: entries, eagerLimit: embedded ? 150 : 0) { entry in
                    cell(entry).background(Witness(id: entry.id, stamp: state.stamp, log: log))
                }
                .containerRelativeFrame(.horizontal, alignment: .leading)
            }
        }

        @ViewBuilder private func cell(_ entry: StudioSettingsRowPlan.Entry) -> some View {
            if entry.row?.id == "edit" {
                VStack(spacing: 0) {
                    HStack {
                        StudioTextField(text: $state.value, title: "Layer height", identifier: "settings.virtual.edit",
                                        contextIdentity: "virtual.edit", isFocused: $state.focused)
                            .frame(width: 160, height: 44)
                        StudioNativeMenuButton(sections: [[.init(id: "choice", title: "Choice")]],
                            actions: ["choice": {}], accessibilityLabel: "Choice", identifier: "settings.virtual.menu")
                            .frame(width: 60, height: 44)
                    }
                    if state.showError { Text("Needs fixing").frame(height: 80) }
                }
            } else {
                Text(entry.row?.label ?? entry.group.title).frame(height: 44)
            }
        }
    }

    @MainActor private final class MountedForm {
        let state = FormState()
        let log = MountLog()
        let window: UIWindow
        let previous: UIWindow?

        init(embedded: Bool, rows: Int = 400) throws {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            previous = scene.windows.first(where: \.isKeyWindow)
            window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: Host(state: state, log: log, embedded: embedded, rows: rows))
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
        }

        private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        var field: UITextField? {
            descendants(window).compactMap { $0 as? UITextField }.first { $0.accessibilityIdentifier == "settings.virtual.edit" }
        }
        var menu: UIButton? {
            descendants(window).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "settings.virtual.menu" }
        }
        func close() {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
    }
}
