import XCTest
import Combine
import SwiftUI
import UIKit
@testable import Studio

@MainActor final class StudioSettingsObservationTests: XCTestCase {
    func testEmbeddedRowsOnlyRecomposeForAReplacementOwner() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = StudioModel(storageRoot: root)
        let draft = StudioSettingsDraft(), presentation = StudioSettingsPresentation()
        let commit = StudioSettingsAutoCommit(), cache = StudioSettingsPanelCache()
        func rows(model owner: StudioModel? = nil, draft edit: StudioSettingsDraft? = nil,
                  presentation shown: StudioSettingsPresentation? = nil,
                  commit committer: StudioSettingsAutoCommit? = nil) -> StudioEmbeddedSettingsRows {
            .init(model: owner ?? model, draft: edit ?? draft,
                  presentation: shown ?? presentation, autoCommit: committer ?? commit, sharedCache: cache)
        }
        let first = rows()
        XCTAssertEqual(first, rows())
        // These are live publications for the inner panel, not snapshots in ==.
        draft.setValue("0.", for: "layer_height")
        presentation.category = "quality"
        model.effectiveSettings["printer_model"] = "Bambu Lab H2C"
        XCTAssertEqual(first, rows())
        XCTAssertNotEqual(first, rows(model: StudioModel(storageRoot: root)))
        XCTAssertNotEqual(first, rows(draft: StudioSettingsDraft()))
        XCTAssertNotEqual(first, rows(presentation: StudioSettingsPresentation()))
        XCTAssertNotEqual(first, rows(commit: StudioSettingsAutoCommit()))
        let signal = StudioSettingsTabsSignal()
        XCTAssertNotEqual(first, StudioEmbeddedSettingsRows(model: model, draft: draft, presentation: presentation,
                                                            autoCommit: commit, sharedCache: cache, tabsSignal: signal))
        XCTAssertEqual(StudioEmbeddedSettingsRows(model: model, draft: draft, presentation: presentation,
                                                  autoCommit: commit, sharedCache: cache, tabsSignal: signal),
                       StudioEmbeddedSettingsRows(model: model, draft: draft, presentation: presentation,
                                                  autoCommit: commit, sharedCache: cache, tabsSignal: signal))
    }

    // MARK: Rows behind their keys, tabs as a value

    private static let keyDraft = StudioSettingsDraft()
    private static let keyModel = NSObject()
    private static let keyPresentation = StudioSettingsPresentation()
    private static let keyCommitter = StudioSettingsAutoCommit()

    private func rowKey(value: String = "0.2", error: String? = nil, focused: Bool = false, modified: Bool = false,
                        material: Int = 0, bounds: CGRect = .zero, width: CGFloat = 380, enabled: Bool = true,
                        choices: [String] = [], unit: String = "mm", draft: StudioSettingsDraft? = nil,
                        model: AnyObject? = nil, presentation: StudioSettingsPresentation? = nil,
                        committer: StudioSettingsAutoCommit? = nil) -> StudioSettingsRowKey {
        let draft = draft ?? Self.keyDraft, model = model ?? Self.keyModel
        let presentation = presentation ?? Self.keyPresentation, committer = committer ?? Self.keyCommitter
        let definition = StudioSettingDefinition(key: "layer_height", type: "float", label: "Layer height", category: "",
            description: "", unit: unit, minimum: 0, maximum: nil, mode: "simple", enumChoices: [], readonly: false,
            nullable: false, multiline: false, aliases: [])
        let item = StudioSettingsRowKey.Item(option: "layer_height:", optionLabel: "", optionUnit: unit,
            definition: definition, issue: nil, value: value, error: error, readOnly: nil, editingIssue: nil,
            presetModified: modified, displayedChanged: false, focused: focused, choices: choices)
        let metrics = StudioSettingsFormMetrics(contentWidth: width, minimumControlWidth: 120, accessibility: false)
        let shared = StudioSettingsRowKey.Shared(draft: ObjectIdentifier(draft), model: ObjectIdentifier(model),
            presentation: ObjectIdentifier(presentation), committer: ObjectIdentifier(committer), session: nil,
            embedded: true, metrics: metrics, numericControlWidth: 120,
            numericUnitWidth: 48, numericValueWidth: 58, containerBounds: bounds, dynamicTypeSize: .large,
            enabled: enabled, materialIndex: material, scope: nil, sheetHasChanges: false)
        return StudioSettingsRowKey(row: "process.quality.layer_height", label: "Layer height", subline: false,
            group: "process.quality.layer-height", title: nil, rule: true, standalone: false, items: [item], shared: shared)
    }

    /// A row redraws for its own inputs only; its content closure never decides.
    func testRowBoundaryComparesOnlyItsKey() {
        let key = rowKey()
        XCTAssertEqual(StudioSettingsRowBoundary(key: key) { Text("old content") },
                       StudioSettingsRowBoundary(key: key) { Text("new content") })
        XCTAssertEqual(key, rowKey(), "An identical read must keep the row")
        let changes: [(String, StudioSettingsRowKey)] = [
            ("value", rowKey(value: "0.16")), ("error", rowKey(error: "Too small")),
            ("focus", rowKey(focused: true)), ("preset mark", rowKey(modified: true)),
            ("filament", rowKey(material: 1)), ("keypad bounds", rowKey(bounds: CGRect(x: 0, y: 0, width: 400, height: 1))),
            ("width", rowKey(width: 300)), ("enabled", rowKey(enabled: false)),
            ("filament menu", rowKey(choices: ["1 · PLA"])), ("unit", rowKey(unit: "%")),
            // A kept row keeps its older actions: a replacement owner redraws it.
            ("draft owner", rowKey(draft: StudioSettingsDraft())), ("model owner", rowKey(model: NSObject())),
            ("presentation owner", rowKey(presentation: StudioSettingsPresentation())),
            ("auto-commit owner", rowKey(committer: StudioSettingsAutoCommit()))
        ]
        for (name, changed) in changes {
            XCTAssertNotEqual(key, changed, name + " must redraw the row")
            XCTAssertNotEqual(StudioSettingsRowBoundary(key: key) { EmptyView() },
                              StudioSettingsRowBoundary(key: changed) { EmptyView() }, name)
        }
    }

    func testTabsSignalPublishesOnlyChangedSnapshotsAndBarComparesOnlyItsValue() {
        let signal = StudioSettingsTabsSignal()
        var publications = 0
        let subscription = signal.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        var snapshot = StudioSettingsTabsSnapshot()
        snapshot.tabs = [.init(id: "process.quality", title: "Quality"), .init(id: "process.strength", title: "Strength")]
        snapshot.current = snapshot.tabs[0]
        signal.publish(snapshot)
        XCTAssertEqual(publications, 1)
        signal.publish(snapshot)
        XCTAssertEqual(publications, 1, "An equal snapshot must not redraw the pinned header")
        var modified = snapshot
        modified.tabs[1].modified = true
        signal.publish(modified)
        XCTAssertEqual(publications, 2)
        XCTAssertEqual(signal.snapshot, modified)

        func bar(_ value: StudioSettingsTabsSnapshot, select: @escaping (String) -> Void = { _ in }) -> StudioSettingsPageTabsBar {
            StudioSettingsPageTabsBar(snapshot: value, embedded: true, showsContext: true,
                                      motionSelection: .constant(0), processSelection: .constant(0),
                                      select: select, clearSearch: {}, extruderChanged: {})
        }
        XCTAssertEqual(bar(snapshot), bar(snapshot, select: { _ in XCTFail("Not called") }))
        XCTAssertNotEqual(bar(snapshot), bar(modified))
        var page = snapshot
        page.current = snapshot.tabs[1]
        XCTAssertNotEqual(bar(snapshot), bar(page))
    }

    func testTabsSignalResetDropsTheValueOnceAndTheNextPublishShowsAgain() {
        let signal = StudioSettingsTabsSignal()
        var publications = 0
        let subscription = signal.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        signal.reset()
        XCTAssertEqual(publications, 0, "Nothing published, nothing to drop")
        var snapshot = StudioSettingsTabsSnapshot()
        snapshot.tabs = [.init(id: "process.quality", title: "Quality")]
        snapshot.current = snapshot.tabs[0]
        signal.publish(snapshot)
        signal.reset()
        XCTAssertNil(signal.snapshot, "Rows that left must not leave a value nothing updates")
        XCTAssertEqual(publications, 2)
        signal.reset()
        XCTAssertEqual(publications, 2)
        signal.publish(snapshot)
        XCTAssertEqual(signal.snapshot, snapshot, "Returning rows publish their tabs again, even unchanged")
        XCTAssertEqual(publications, 3)
    }

    /// Rows that leave (Objects, a collapsed section, the lazy column
    /// unloading them) withdraw their tabs, so the pinned header falls back
    /// to the live tabs panel instead of drawing a stale value; rows that
    /// return publish again.
    func testEmbeddedRowsWithdrawTheirTabsWhileNotShown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("settings-tabs-reset-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSampleFixture()
        XCTAssertNil(model.error)
        let draft = StudioSettingsDraft()
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        let presentation = StudioSettingsPresentation()
        presentation.begin(scope: .process)
        presentation.category = "process.quality"
        let signal = StudioSettingsTabsSignal()
        let rows = RowsShown()
        let committer = StudioSettingsAutoCommit(delay: .seconds(60))
        defer { committer.cancel() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: TabsHost(model: model, draft: draft,
            presentation: presentation, committer: committer, signal: signal, rows: rows))
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true); window.isHidden = true
            window.rootViewController = nil; previous?.makeKeyAndVisible()
        }
        await wait { signal.snapshot?.current?.id == "process.quality" }

        rows.shown = false
        await wait { signal.snapshot == nil }
        // A page change while the rows are away reaches the header through
        // the live panel; the returning rows publish the page they show.
        presentation.category = "process.strength"
        rows.shown = true
        await wait { signal.snapshot?.current?.id == "process.strength" }
    }

    /// The pinned header's nozzle switches and Show all live in another
    /// instance than the rows: they end the rows' field like the sheet's own
    /// controls do, so the edit applies after the short wait and the field
    /// does not take focus back by itself later.
    func testHeaderNozzleSwitchAndShowAllEndTheRowsField() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("settings-rows-focus-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSampleFixture()
        XCTAssertNil(model.error)
        let draft = StudioSettingsDraft()
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        let presentation = StudioSettingsPresentation()
        presentation.begin(scope: .process)
        presentation.category = "process.quality"
        let signal = StudioSettingsTabsSignal()
        let committer = StudioSettingsAutoCommit(delay: .seconds(60))
        defer { committer.cancel() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: TabsHost(model: model, draft: draft,
            presentation: presentation, committer: committer, signal: signal))
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true); window.isHidden = true
            window.rootViewController = nil; previous?.makeKeyAndVisible()
        }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        func field(_ key: String) -> UITextField? {
            views(window).compactMap { $0 as? UITextField }.first { $0.accessibilityIdentifier == "settings." + key }
        }
        func focus() async throws -> UITextField {
            await wait { field("layer_height")?.window != nil }
            let editor = try XCTUnwrap(field("layer_height"))
            XCTAssertTrue(editor.becomeFirstResponder())
            await wait { editor.isFirstResponder && presentation.focusedKey == "layer_height" }
            return editor
        }
        func drain() async {
            let callbacks = expectation(description: "Finish queued focus callbacks")
            DispatchQueue.main.async { DispatchQueue.main.async { callbacks.fulfill() } }
            await fulfillment(of: [callbacks], timeout: 3)
        }

        let editor = try await focus()
        let next = editor.text == "0.16" ? "0.2" : "0.16"
        editor.text = next
        editor.sendActions(for: .editingChanged)
        XCTAssertEqual(draft.value(for: "layer_height"), next)
        XCTAssertFalse(committer.isWaiting, "Typing waits for the field to end")

        // The header writes only the shared presentation.
        presentation.processExtruderIndex = 1
        await wait { presentation.focusedKey == nil && !editor.isFirstResponder && committer.isWaiting }
        presentation.processExtruderIndex = 0
        await drain()
        XCTAssertNil(presentation.focusedKey, "Switching back must not restore the ended field's focus")
        XCTAssertFalse(field("layer_height")?.isFirstResponder ?? false)
        XCTAssertEqual(draft.value(for: "layer_height"), next, "Ending the field keeps its edit for the auto-apply")

        committer.cancel()
        let again = try await focus()
        presentation.motionExtruderIndex = 1
        await wait { presentation.focusedKey == nil && !again.isFirstResponder && committer.isWaiting }
        presentation.motionExtruderIndex = 0

        // Show all clears the search the rows were showing.
        presentation.search = "layer_height"
        await wait { signal.snapshot?.filteredSearch == "layer_height" }
        await drain()
        committer.cancel()
        let result = try await focus()
        presentation.search = ""
        await wait { presentation.focusedKey == nil && !result.isFirstResponder && committer.isWaiting }
        await drain()
        XCTAssertNil(presentation.focusedKey)
    }

    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    /// The real embedded panel over a real project: a draft change redraws
    /// only the row that shows it, keeps every mounted native editor, and
    /// the rows publish the page tabs for the sidebar's pinned header only
    /// when those change.
    func testEmbeddedRowsRedrawOnlyTheChangedRowAndPublishTheirTabs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("settings-rows-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSampleFixture()
        XCTAssertNil(model.error)
        let draft = StudioSettingsDraft()
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        let presentation = StudioSettingsPresentation()
        presentation.begin(scope: .process)
        presentation.category = "process.quality"
        let signal = StudioSettingsTabsSignal()
        var tabPublications = 0
        let tabSubscription = signal.objectWillChange.sink { tabPublications += 1 }
        defer { tabSubscription.cancel() }
        var redrawn: [String: Int] = [:]
        let oldRows = StudioSettingsRowDiagnostics.bodyObserverForTesting
        StudioSettingsRowDiagnostics.bodyObserverForTesting = { row, owner in
            oldRows?(row, owner)
            if owner == ObjectIdentifier(draft) { redrawn[row, default: 0] += 1 }
        }
        defer { StudioSettingsRowDiagnostics.bodyObserverForTesting = oldRows }
        let committer = StudioSettingsAutoCommit(delay: .seconds(60))
        defer { committer.cancel() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: TabsHost(model: model, draft: draft,
            presentation: presentation, committer: committer, signal: signal))
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true); window.isHidden = true
            window.rootViewController = nil; previous?.makeKeyAndVisible()
        }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        func field(_ key: String) -> UITextField? {
            views(window).compactMap { $0 as? UITextField }.first { $0.accessibilityIdentifier == "settings." + key }
        }
        await wait { field("layer_height") != nil && field("initial_layer_print_height") != nil }
        await wait { signal.snapshot?.current?.id == "process.quality" &&
            signal.snapshot?.tabs.contains { $0.id == "process.strength" } == true }
        let snapshot = try XCTUnwrap(signal.snapshot)
        XCTAssertTrue(snapshot.tabs.contains { $0.id == "process.quality" })
        XCTAssertEqual(snapshot.category, "process.quality")
        let editor = try XCTUnwrap(field("layer_height")), neighbour = try XCTUnwrap(field("initial_layer_print_height"))
        // Let the first layout (width and keypad bounds) settle.
        for _ in 0..<5 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }

        redrawn = [:]
        let publicationsBefore = tabPublications
        let next = editor.text == "0.16" ? "0.2" : "0.16"
        draft.setValue(next, for: "layer_height")
        await wait { editor.text == next }
        for _ in 0..<3 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(Set(redrawn.keys), ["process.quality.layer_height"],
                       "Only the edited row may redraw; others keep their editors: \(redrawn)")
        XCTAssertTrue(field("layer_height") === editor)
        XCTAssertTrue(field("initial_layer_print_height") === neighbour)
        XCTAssertEqual(tabPublications, publicationsBefore, "A value edit must not redraw the pinned tabs")

        // A real input change elsewhere still reaches exactly that row.
        redrawn = [:]
        let neighbourNext = neighbour.text == "0.24" ? "0.2" : "0.24"
        draft.setValue(neighbourNext, for: "initial_layer_print_height")
        await wait { neighbour.text == neighbourNext }
        XCTAssertEqual(Set(redrawn.keys), ["process.quality.initial_layer_print_height"], "\(redrawn)")
        XCTAssertEqual(editor.text, next)

        // A page change publishes the new tabs for the pinned header.
        presentation.category = "process.strength"
        await wait { signal.snapshot?.current?.id == "process.strength" }
        XCTAssertGreaterThan(tabPublications, publicationsBefore)
    }
    #endif

    /// The parent deliberately redraws independently of the real panel. This
    /// exercises the production boundary, shared draft, UIKit editor and search
    /// subscriptions, without constructing a printer or contacting a device.
    func testParentPulsesPreserveEditorAndLiveDraftPresentationAndEnvironment() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("settings-observation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSampleFixture()
        XCTAssertNil(model.error)
        let draft = StudioSettingsDraft()
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        let presentation = StudioSettingsPresentation()
        presentation.begin(scope: .process)
        presentation.search = "layer_height"
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        var panelBodies = 0, numericMakes = 0, numericUpdates = 0, otherUpdates = 0
        weak var observedEditor: UITextField?
        let oldNumericObserver = StudioNumericField.observationForTesting
        StudioNumericField.observationForTesting = { identifier,event,field in
            oldNumericObserver?(identifier,event,field)
            guard identifier == "settings.layer_height", let observedEditor else { return }
            guard field === observedEditor else {
                if case .update = event { otherUpdates += 1 }; return
            }
            switch event { case .make: numericMakes += 1; case .update: numericUpdates += 1 }
        }
        defer { StudioNumericField.observationForTesting = oldNumericObserver }
        let oldObserver = StudioSettingsScrollDiagnostics.panelBodyObserverForTesting
        StudioSettingsScrollDiagnostics.panelBodyObserverForTesting = { owner in
            oldObserver?(owner)
            if owner == ObjectIdentifier(draft) { panelBodies += 1 }
        }
        defer { StudioSettingsScrollDiagnostics.panelBodyObserverForTesting = oldObserver }
        #endif
        let committer = StudioSettingsAutoCommit(delay: .seconds(60))
        defer { committer.cancel() }
        let parent = ParentState()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Host(model: model, draft: draft,
            presentation: presentation, committer: committer, parent: parent))
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true); window.isHidden = true
            window.rootViewController = nil; previous?.makeKeyAndVisible()
        }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        func field(_ key: String) -> UITextField? {
            views(window).compactMap { $0 as? UITextField }.first { $0.accessibilityIdentifier == "settings." + key }
        }
        func pulse() -> String? {
            views(window).compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "observation.parent" }?.text
        }
        await wait { field("layer_height") != nil }
        let editor = try XCTUnwrap(field("layer_height"))
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        observedEditor = editor
        let beforeDraft = panelBodies
        #endif
        draft.setValue("0.24", for: "layer_height")
        await wait { editor.text == "0.24" }
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        XCTAssertGreaterThan(panelBodies, beforeDraft, "The real panel must independently observe draft changes")
        #endif
        XCTAssertTrue(editor.becomeFirstResponder())
        await wait { editor.isFirstResponder }
        editor.text = "0."
        editor.sendActions(for: .editingChanged)
        XCTAssertEqual(draft.value(for: "layer_height"), "0.")

        // Wait for this exact native editor's focus and text to make the
        // round trip through the current SwiftUI binding and coordinator.
        // A fixed delay can expire before UIKit publishes first-responder focus.
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        let coordinator = try XCTUnwrap(editor.delegate as? StudioNumericField.Coordinator)
        try await membershipWait {
            window.layoutIfNeeded()
            return coordinator.acknowledgedFocusForTesting && coordinator.acknowledgedTextForTesting == "0."
        }
        XCTAssertTrue(coordinator.acknowledgedFocusForTesting)
        XCTAssertEqual(coordinator.acknowledgedTextForTesting,"0.")
        var signalPulses = 0
        let signalSubscription = model.globalSettingsPanelChanges.objectWillChange.sink { signalPulses += 1 }
        let beforePulses = panelBodies, beforeMakes = numericMakes, beforeUpdates = numericUpdates
        #endif

        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        var pulseDiagnostics: [String] = []
        #endif
        for value in 1...20 {
            // These are actual source publications, not a mirroring parent.
            // The real action lane drives working true/false for each pulse.
            try await model.lane.run(.edit,label: "Observation pulse") {
                XCTAssertTrue(model.working)
                model.progress += 0.01; model.dirty.toggle()
                model.error = value.isMultiple(of: 2) ? nil : "Unrelated operation message"
                model.canUndo.toggle(); model.canRedo.toggle()
                model.effectiveSettings["wall_loops"] = String(2 + value)
                parent.pulse = value
                await wait { pulse() == String(value) }
            }
            XCTAssertFalse(model.working)
            XCTAssertTrue(field("layer_height") === editor,"Pulse must retain the mounted native editor")
            XCTAssertTrue(editor.isFirstResponder)
            XCTAssertEqual(editor.text,"0.")
            XCTAssertEqual(draft.value(for: "layer_height"),"0.")
            #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            pulseDiagnostics.append("pulse=\(value) ownedUpdates=\(numericUpdates) otherUpdates=\(otherUpdates) sameEditor=\(field("layer_height") === editor) focus=\(editor.isFirstResponder) enabled=\(editor.isEnabled) frame=\(editor.frame)")
            #endif
        }
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        if numericUpdates != beforeUpdates || panelBodies != beforePulses {
            print("Settings pulse diagnostics:\n" + pulseDiagnostics.joined(separator: "\n"))
        }
        XCTAssertEqual(panelBodies, beforePulses,
                       "Delivered parent redraws must not evaluate the unchanged embedded panel")
        XCTAssertEqual(numericMakes,beforeMakes)
        // UIKit can independently request UIViewRepresentable updates for
        // layout or environment. Keep the count visible, and test the actual
        // publication/recomposition boundary rather than attributing every
        // native update to these model inputs.
        print("Settings native updates during pulses: \(numericUpdates - beforeUpdates)")
        XCTAssertEqual(signalPulses,0,"Irrelevant publications must not reach the settings signal")
        withExtendedLifetime(signalSubscription) {}
        let beforeModel = panelBodies
        // Catalog is a genuine display input, even when its value is unchanged.
        let unchangedCatalog = model.catalog
        model.catalog = unchangedCatalog
        await wait { panelBodies > beforeModel }
        #endif
        XCTAssertTrue(field("layer_height") === editor)
        XCTAssertTrue(editor.isFirstResponder)
        XCTAssertEqual(editor.text, "0.")
        XCTAssertEqual(draft.value(for: "layer_height"), "0.")

        // Environment updates reach the observed panel through equal owners.
        parent.enabled = false
        await wait { !editor.isEnabled && !editor.isFirstResponder }
        parent.enabled = true
        await wait { editor.isEnabled }

        // An independently published shared presentation change must still
        // replace the displayed rows, even when the parent key stays equal.
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        let beforePresentation = panelBodies
        #endif
        presentation.search = "wall_loops"
        await wait { field("wall_loops") != nil }
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        XCTAssertGreaterThan(panelBodies, beforePresentation)
        #endif
        XCTAssertFalse(editor.isFirstResponder)
        let center = editor.convert(CGPoint(x: editor.bounds.midX, y: editor.bounds.midY), to: window)
        let hit = window.hitTest(center, with: nil)
        XCTAssertFalse(hit === editor || hit?.isDescendant(of: editor) == true,
                       "The previous row must no longer be reachable after changing the search")
        XCTAssertEqual(draft.value(for: "layer_height"), "0.")
    }


    func testAvailableKeyVersionTracksMembershipWithoutChangingExistingVersions() {
        let draft = StudioSettingsDraft()
        draft.begin(values: ["a":"1","b":""],definitions: [])
        let membership = draft.availableKeysVersion, baseline = draft.baselineVersion, values = draft.valuesVersion
        draft.accept(values: ["b":"","a":"2"])
        XCTAssertEqual(draft.availableKeysVersion,membership, "Values and insertion order do not change availability")
        XCTAssertGreaterThan(draft.baselineVersion,baseline)
        XCTAssertGreaterThan(draft.valuesVersion,values)
        draft.accept(values: ["b":"","a":"2"])
        XCTAssertEqual(draft.availableKeysVersion,membership, "An identical refresh remains a layout cache hit")
        draft.accept(values: ["c":"2","b":""])
        XCTAssertEqual(draft.availableKeysVersion,membership + 1, "Same-count key replacement must invalidate")
        draft.accept(values: ["b":""])
        XCTAssertEqual(draft.availableKeysVersion,membership + 2)
        draft.accept(values: ["b":"","c":""])
        XCTAssertEqual(draft.availableKeysVersion,membership + 3, "An empty serialized value is an available key")
        draft.accept(values: [:])
        XCTAssertEqual(draft.availableKeysVersion,membership + 4)
    }

    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    func testActualSidebarReusesWarmProcessPlansAcrossNativeEditAndUndo() async throws {
        let mounted = try await MembershipMount(sidebar: true)
        defer { mounted.close() }
        try await membershipWait { mounted.log.cache?.tabPages.count ?? 0 >= 5 }
        let ownedCache = try XCTUnwrap(mounted.log.cache)
        XCTAssertEqual(ownedCache.definitionsKey?.owner,mounted.draft.cacheIdentity)
        let pages = ownedCache.tabPages.map(\.id)
        XCTAssertTrue(pages.contains("process.quality")); XCTAssertTrue(pages.contains("process.strength"))
        // All genuine native process pages (the cache capacity is eight),
        // through the actual Sidebar's shared tabs/rows/draft/refresh observer.
        for page in pages { try await mounted.show(page) }
        try await mounted.show("process.quality")
        try await membershipWait { mounted.field("layer_height") != nil }
        let field = try XCTUnwrap(mounted.field("layer_height"))
        let model = mounted.model, draft = mounted.draft
        XCTAssertTrue(model.settingsDraft === draft, "The actual Sidebar's pending draft has a strong fixture owner")
        let original = try XCTUnwrap(model.effectiveSettings["layer_height"])
        let next = original == "0.16" ? "0.2" : "0.16"
        let membership = draft.availableKeysVersion, baseline = draft.baselineVersion, values = draft.valuesVersion
        let warm = mounted.log.counts, bodies = mounted.log.bodies
        draft.setValue(next,for: "layer_height")
        let result = await model.updateSettings(draft)
        XCTAssertTrue(result.didCommit); XCTAssertNil(model.error)
        try await membershipWait { draft.baseline["layer_height"] == next && field.text == next && !draft.hasChanges }
        XCTAssertEqual(draft.availableKeysVersion,membership)
        XCTAssertGreaterThan(draft.baselineVersion,baseline); XCTAssertGreaterThan(draft.valuesVersion,values)
        XCTAssertGreaterThan(mounted.log.bodies,bodies, "The actual panel still receives values")
        XCTAssertEqual(mounted.log.counts,warm, "A value edit must not rebuild definition/page/tab/group/form plans")
        XCTAssertTrue(mounted.field("layer_height") === field)
        XCTAssertTrue(model.canUndo)
        await model.undo(); XCTAssertNil(model.error)
        try await membershipWait { model.effectiveSettings["layer_height"] == original &&
            draft.baseline["layer_height"] == original && field.text == original && !draft.hasChanges }
        XCTAssertEqual(draft.availableKeysVersion,membership)
        for page in pages { try await mounted.show(page) }
        XCTAssertEqual(mounted.log.counts,warm, "Undo must retain every warmed page plan, not only the current one")
    }

    func testActualPanelKeepsEightWarmPagesAndInvalidatesRealStructuralInputs() async throws {
        let mounted = try await MembershipMount(sidebar: false)
        defer { mounted.close() }
        try await membershipWait { mounted.log.cache?.tabPages.count ?? 0 >= 8 }
        let cache = try XCTUnwrap(mounted.log.cache)
        let pages = Array(cache.tabPages.prefix(8).map(\.id))
        for page in pages { try await mounted.show(page) }
        let warm = mounted.log.counts, oldMembership = mounted.draft.availableKeysVersion
        var replacement = mounted.draft.baseline
        replacement["layer_height"] = replacement["layer_height"] == "0.16" ? "0.2" : "0.16"
        mounted.draft.accept(values: replacement)
        try await mounted.show(pages[0])
        for page in pages { try await mounted.show(page) }
        XCTAssertEqual(mounted.log.counts,warm, "All eight cached plans survive accepted value-only changes")
        XCTAssertEqual(mounted.draft.availableKeysVersion,oldMembership)

        let definitionsBefore = mounted.log.count(.definitions)
        replacement.removeValue(forKey: "layer_height"); mounted.draft.accept(values: replacement)
        try await membershipWait { mounted.log.count(.definitions) > definitionsBefore && cache.byKey["layer_height"] == nil }
        replacement["layer_height"] = "0.2"
        let removed = mounted.log.count(.definitions); mounted.draft.accept(values: replacement)
        try await membershipWait { mounted.log.count(.definitions) > removed && cache.byKey["layer_height"] != nil }
        XCTAssertEqual(mounted.draft.availableKeysVersion,oldMembership + 2)

        let priorScope = mounted.log.count(.definitions)
        mounted.presentation.scope = .process; mounted.presentation.category = "process.quality"
        try await membershipWait { mounted.log.count(.definitions) > priorScope }
        XCTAssertEqual(cache.definitions.map(\.key),mounted.model.settingDefinitions.filter {
            mounted.draft.baseline[$0.key] != nil && $0.presetScopes.contains("process")
        }.map(\.key), "Schema order and exact scope membership remain authoritative")
        let available = mounted.draft.availableKeysVersion, definitionBuilds = mounted.log.count(.definitions)
        let pageBuilds = mounted.log.count(.pages)
        let flavor = mounted.draft.value(for: "gcode_flavor") == "klipper" ? "marlin2" : "klipper"
        mounted.draft.setValue(flavor,for: "gcode_flavor")
        try await membershipWait { mounted.log.count(.pages) > pageBuilds }
        for key in ["silent_mode","support_chamber_temp_control","periodic_modifier"] {
            let prior = mounted.log.count(.tabs), value = mounted.draft.value(for: key) == "1" ? "0" : "1"
            mounted.draft.setValue(value,for: key)
            try await membershipWait { mounted.log.count(.tabs) > prior }
        }
        XCTAssertEqual(mounted.draft.availableKeysVersion,available)
        XCTAssertEqual(mounted.log.count(.definitions),definitionBuilds,
                       "Visibility values invalidate their existing page/group inputs, not definition availability")

        // A user-preset import may replace metadata under the SAME name.
        // Publish that real model input without altering schema/config keys.
        var catalogue = mounted.model.catalog
        let printerIndex = try XCTUnwrap(catalogue.printers.firstIndex { $0.name == mounted.model.selection.printer })
        let selectedName = catalogue.printers[printerIndex].name
        let originalNozzles = catalogue.printers[printerIndex].nozzleCount
        let beforeNozzles = mounted.log.count(.pages)
        catalogue.printers[printerIndex].nozzleCount = originalNozzles == 2 ? 1 : 2
        mounted.model.catalog = catalogue
        try await membershipWait { mounted.log.count(.pages) > beforeNozzles }
        XCTAssertEqual(cache.pagesKey?.nozzleCount,catalogue.printers[printerIndex].nozzleCount)
        let beforeVendor = mounted.log.count(.pages)
        catalogue.printers[printerIndex].vendor = catalogue.printers[printerIndex].vendor == "BBL" ? "Other vendor" : "BBL"
        mounted.model.catalog = catalogue
        try await membershipWait { mounted.log.count(.pages) > beforeVendor }
        XCTAssertEqual(cache.pagesKey?.vendor,catalogue.printers[printerIndex].vendor)
        XCTAssertEqual(mounted.model.selection.printer,selectedName)
        XCTAssertEqual(mounted.draft.availableKeysVersion,available)
        XCTAssertEqual(mounted.log.count(.definitions),definitionBuilds)

        // The key set remains equal while the real schema owner changes.
        // Alter metadata in the normal native schema response before decoding.
        let secondRoot = mounted.root.appendingPathComponent("second-schema")
        let second = StudioModel(storageRoot: secondRoot,responseInterceptor: { request,response in
            guard request["command"] as? String == "settings_schema",
                  var schema = response["schema"] as? [String: Any],
                  var rows = schema["definitions"] as? [[String: Any]],
                  let index = rows.firstIndex(where: { $0["key"] as? String == "layer_height" }) else { return response }
            rows[index]["full_label"] = "Replacement schema layer height"
            schema["definitions"] = rows
            var next = response; next["schema"] = schema; return next
        })
        await second.start(); XCTAssertTrue(second.initialized); XCTAssertNil(second.error)
        let beforeSchema = mounted.log.count(.definitions)
        mounted.draft.begin(values: mounted.draft.baseline,definitions: second.settingDefinitions,
                            materialCount: mounted.draft.materialCount)
        mounted.holder.model = second
        try await membershipWait { mounted.log.count(.definitions) > beforeSchema &&
            cache.byKey["layer_height"]?.fullLabel == "Replacement schema layer height" }
        XCTAssertEqual(mounted.draft.availableKeysVersion,available)
        XCTAssertEqual(cache.definitions.map(\.key),second.settingDefinitions.filter {
            mounted.draft.baseline[$0.key] != nil && $0.presetScopes.contains("process")
        }.map(\.key))
    }

    func testActualPanelSeparatesReplacementDraftWithSameMembershipGeneration() async throws {
        let mounted = try await MembershipMount(sidebar: false)
        defer { mounted.close() }
        try await membershipWait { mounted.log.cache?.byKey["layer_height"] != nil }
        let cache = try XCTUnwrap(mounted.log.cache)
        weak let retired: StudioSettingsDraft? = mounted.draft
        let retiredToken = mounted.draft.cacheIdentity, generation = mounted.draft.availableKeysVersion
        let materialCount = mounted.draft.materialCount
        var values = mounted.draft.baseline
        values.removeValue(forKey: "layer_height"); values["replacement_only_key"] = ""
        let replacement = StudioSettingsDraft()
        replacement.begin(values: values,definitions: mounted.model.settingDefinitions,materialCount: materialCount)
        XCTAssertEqual(replacement.availableKeysVersion,generation)
        XCTAssertNotEqual(replacement.cacheIdentity,retiredToken)
        let before = mounted.log.count(.definitions)
        // Keep the completed cache while retiring the actual old view graph
        // and its owner. No object-address inequality/reuse is assumed.
        mounted.unmount()
        // The retired SwiftUI graph can outlive rootViewController removal.
        // Give the next graph a distinct holder, so the old one cannot warm
        // the retained cache with the replacement before its owners are set.
        mounted.holder = MembershipModel(mounted.model,draft: replacement)
        try await membershipWait { retired == nil }
        XCTAssertNil(retired, "The cache key must not retain its previous draft")
        XCTAssertEqual(cache.definitionsKey?.owner,retiredToken)
        mounted.log.owners = [replacement.cacheIdentity]
        mounted.log.bodyOwners = [ObjectIdentifier(replacement)]
        mounted.mount(cache: cache)
        try await membershipWait { mounted.log.count(.definitions) > before &&
            cache.definitionsKey?.owner == replacement.cacheIdentity && cache.byKey["layer_height"] == nil }
        XCTAssertEqual(cache.definitions.map(\.key),mounted.model.settingDefinitions.filter {
            replacement.baseline[$0.key] != nil
        }.map(\.key), "Equal generation integers after old-owner deallocation cannot share availability")
    }

    private func membershipWait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(),"Mounted production settings input did not refresh",file: file,line: line)
    }

    /// Count the displayed inputs from the live model publishers. Compare the
    /// total with the panel projection, including rules and nozzle mirrors, and
    /// use the incoming printer_model value for its deduplicated publisher.
    func testActualGlobalPanelForwardsAllSixRealInputsAndReleasesItsOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var owner: StudioModel? = StudioModel(storageRoot: root)
        weak let weakOwner = owner
        let signal = try XCTUnwrap(owner).globalSettingsPanelChanges
        var sourceCounts: [String: Int] = [:]
        var forwarded = 0
        var subscriptions: [AnyCancellable] = []
        let draft = StudioSettingsDraft(), presentation = StudioSettingsPresentation()
        presentation.begin(scope: .process); presentation.search = "layer_height"
        let committer = StudioSettingsAutoCommit(delay: .seconds(60))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.frame = scene.effectiveGeometry.coordinateSpace.bounds
        window.windowLevel = .normal + 1
        var bodies = 0
        let oldBody = StudioSettingsScrollDiagnostics.panelBodyObserverForTesting
        StudioSettingsScrollDiagnostics.panelBodyObserverForTesting = { identifier in
            oldBody?(identifier); if identifier == ObjectIdentifier(draft) { bodies += 1 }
        }
        defer {
            StudioSettingsScrollDiagnostics.panelBodyObserverForTesting = oldBody
            committer.cancel(); window.isHidden = true; window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        func field() -> UITextField? { views(window).compactMap { $0 as? UITextField }
            .first { $0.accessibilityIdentifier == "settings.layer_height" } }
        func track<P: Publisher>(_ publisher: P, _ name: String) where P.Failure == Never {
            subscriptions.append(publisher.sink { _ in sourceCounts[name, default: 0] += 1 })
        }
        do {
            let model = try XCTUnwrap(owner)
            window.rootViewController = UIHostingController(rootView: Host(model: model,draft: draft,
                presentation: presentation,committer: committer,parent: ParentState()))
            window.makeKeyAndVisible()
            try await membershipWait { bodies > 0 }
            let beforeStartup = bodies
            track(model.$settingDefinitions.dropFirst(),"schema")
            track(model.$selection.dropFirst(),"selection")
            track(model.$catalog.dropFirst(),"catalog")
            track(model.$effectiveSettings.map { $0["printer_model"] ?? "" }.removeDuplicates().dropFirst(),"printer_model")
            track(model.$initialized.dropFirst(),"initialized")
            track(model.$presetDifference.dropFirst(),"presetDifference")
            track(model.$settingRules.dropFirst(),"settingRules")
            track(model.$nozzleMirrors.dropFirst(),"nozzleMirrors")
            subscriptions.append(signal.objectWillChange.sink { forwarded += 1 })
            await model.start(); XCTAssertTrue(model.initialized); XCTAssertNil(model.error)
            try await membershipWait { bodies > beforeStartup }
            draft.begin(values: model.effectiveSettings,definitions: model.settingDefinitions,
                        materialCount: model.selection.filaments.count)
            try await membershipWait { field() != nil }
            let editor = try XCTUnwrap(field())
            XCTAssertEqual(editor.accessibilityLabel,model.settingDefinitions.first { $0.key == "layer_height" }?.title)
            let beforeSelection = bodies
            var selected = model.selection
            let matchingCatalog = await model.choices(printer: selected.printer)
            selected.process = try XCTUnwrap(matchingCatalog?.processes.first {
                $0.compatible && $0.name != selected.process
            }, "A different compatible process is required to exercise selection publication").name
            let selectedOK = await model.selectProfiles(selected)
            XCTAssertTrue(selectedOK); XCTAssertNil(model.error)
            try await membershipWait { bodies > beforeSelection }
            draft.accept(values: model.effectiveSettings)
            draft.setValue(model.effectiveSettings["layer_height"] == "0.16" ? "0.2" : "0.16",for: "layer_height")
            let updated = await model.updateSettings(draft)
            XCTAssertTrue(updated.didCommit); XCTAssertNil(model.error)
            try await membershipWait { field()?.text == model.effectiveSettings["layer_height"] }
            let beforeCatalog = bodies, unchangedCatalog = model.catalog
            model.catalog = unchangedCatalog
            try await membershipWait { bodies > beforeCatalog }
            let beforeInitialized = bodies
            model.initialized = false
            try await membershipWait { bodies > beforeInitialized }
            model.initialized = true
            try await membershipWait { bodies > beforeInitialized + 1 }
            XCTAssertEqual(Set(sourceCounts.keys).subtracting(["nozzleMirrors"]),
                           Set(["schema","selection","catalog","printer_model","initialized","presetDifference","settingRules"]))
            let expected = sourceCounts.values.reduce(0, +)
            let counts = sourceCounts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
            print("Settings observation events: \(counts); forwarded=\(forwarded)")
            XCTAssertEqual(forwarded, expected, counts)
            let before = forwarded
            for value in 0..<20 { model.effectiveSettings["wall_loops"] = String(value) }
            XCTAssertEqual(forwarded,before)
            // Incoming values matter: A -> B -> A must all publish. Reading
            // model.effectiveSettings from willSet would lag one value behind.
            let original = model.effectiveSettings["printer_model"] ?? ""
            let beforePrinter = bodies
            model.effectiveSettings["printer_model"] = original + " alternate"
            try await membershipWait { bodies > beforePrinter }
            let alternate = bodies
            model.effectiveSettings["printer_model"] = original
            try await membershipWait { bodies > alternate }
            XCTAssertEqual(forwarded,before + 2)
            XCTAssertTrue(field() === editor)
            window.rootViewController = nil; committer.cancel()
        }
        owner = nil
        try await membershipWait { weakOwner == nil }
        XCTAssertNil(weakOwner,"Retaining a signal/subscriptions must not retain its model")
        withExtendedLifetime((signal,subscriptions)) {}
    }

    func testActualScopedPanelRetainsLiveObjectObservation() async throws {
        let mounted = try await MembershipMount(sidebar: false,scoped: true)
        defer { mounted.close() }
        mounted.presentation.scope = .process
        mounted.presentation.search = "layer_height"
        try await membershipWait { mounted.field("layer_height") != nil }
        let session = try XCTUnwrap(mounted.session)
        let editor = try XCTUnwrap(mounted.field("layer_height"))
        let baseline = session.draft.baseline, before = mounted.log.bodies
        var updates = 0
        let previous = StudioNumericField.observationForTesting
        StudioNumericField.observationForTesting = { identifier,event,field in
            previous?(identifier,event,field)
            if identifier == "settings.layer_height", field === editor, case .update = event { updates += 1 }
        }
        defer { StudioNumericField.observationForTesting = previous }
        let index = try XCTUnwrap(mounted.model.objects.firstIndex { $0.id == session.target.object.id })
        mounted.model.objects[index].ownSettings["layer_height"] = "0.31"
        try await membershipWait { mounted.log.bodies > before && updates > 0 }
        XCTAssertTrue(mounted.model.scopedSettingIsOverridden("layer_height",index: nil,session: session))
        XCTAssertEqual(session.draft.baseline,baseline,"This update is ownership/marks, not a draft publication")
        XCTAssertTrue(mounted.field("layer_height") === editor)
        // Invalidate ownership without changing any of the six global inputs.
        let changed = mounted.log.bodies
        mounted.model.objects.remove(at: index)
        try await membershipWait { mounted.log.bodies > changed }
        XCTAssertNil(mounted.model.liveScopedTarget(session))
    }

    private final class WeakModelBox { weak var model: StudioModel? }

    /// Separate model lifetime from a mounted panel lifetime using the same
    /// startup and edit sequence as MembershipMount. Keep its observation
    /// signal alive just as the replacement test does.
    func testUnMountedEditedModelReleasesWithSignalRetained() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func makeOwner() async -> (WeakModelBox, StudioSettingsModelObservation) {
            let model = StudioModel(storageRoot: root)
            await model.start(); await model.openSampleFixture(); await model.newProject(); await model.addShape(.cube,size: 10)
            XCTAssertTrue(model.initialized); XCTAssertNil(model.error)
            let box = WeakModelBox(); box.model = model
            return (box,model.globalSettingsPanelChanges)
        }
        let (box, signal) = await makeOwner()
        try await membershipWait { box.model == nil }
        XCTAssertNil(box.model,"The edited model must release without a mounted panel")
        withExtendedLifetime(signal) {}
    }

    func testActualPanelRebindsReplacementModelAndReleasesOldOwner() async throws {
        let mounted = try await MembershipMount(sidebar: false)
        defer { mounted.close() }
        mounted.presentation.search = "layer_height"
        try await membershipWait { mounted.field("layer_height") != nil }
        weak let previousOwner = mounted.holder.model
        let previousSignal = mounted.model.globalSettingsPanelChanges
        let next = StudioModel(storageRoot: mounted.root.appendingPathComponent("replacement"))
        await next.start(); XCTAssertTrue(next.initialized); XCTAssertNil(next.error)
        let oldBodies = mounted.log.bodies
        mounted.holder.model = next
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while (mounted.log.bodies <= oldBodies || previousOwner != nil),
              ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Diagnose the two independent conditions before XCTest formats a failure.
        print("Replacement observation: bodies before=\(oldBodies) after=\(mounted.log.bodies); old owner released=\(previousOwner == nil)")
        XCTAssertGreaterThan(mounted.log.bodies,oldBodies,"The replacement panel must refresh")
        XCTAssertNil(previousOwner,"The old model must be released while the replacement remains mounted")
        let editor = try XCTUnwrap(mounted.field("layer_height"))
        let fence = DisplayFence()
        let link = CADisplayLink(target: fence,selector: #selector(DisplayFence.tick))
        link.add(to: .main,forMode: .common)
        defer { link.invalidate() }
        try await membershipWait { mounted.window.layoutIfNeeded(); return fence.count >= 3 }
        let rebound = mounted.log.bodies
        previousSignal.objectWillChange.send()
        let target = fence.count + 3
        try await membershipWait { mounted.window.layoutIfNeeded(); return fence.count >= target }
        XCTAssertEqual(mounted.log.bodies,rebound,"The old owner's signal is no longer observed")
        let nextCatalog = next.catalog
        next.catalog = nextCatalog
        try await membershipWait { mounted.log.bodies > rebound }
        XCTAssertTrue(mounted.field("layer_height") === editor)
        let before = mounted.log.bodies
        next.effectiveSettings["printer_model"] = "Replacement model"
        try await membershipWait { mounted.log.bodies > before }
        XCTAssertEqual(mounted.log.cache?.pagesKey?.printerModel,"Replacement model")
    }

    @MainActor private final class DisplayFence: NSObject {
        var count = 0
        @objc func tick() { count += 1 }
    }

    @MainActor private final class MembershipLog {
        struct Event { let build: StudioSettingsPanelCache.Build; let page: String }
        var events: [Event] = [], cache: StudioSettingsPanelCache?, bodies = 0
        var owners = Set<UUID>()
        var bodyOwners = Set<ObjectIdentifier>()
        var counts: [StudioSettingsPanelCache.Build:Int] {
            Dictionary(grouping: events,by: \.build).mapValues(\.count)
        }
        func count(_ build: StudioSettingsPanelCache.Build) -> Int { events.filter { $0.build == build }.count }
    }
    @MainActor private final class MembershipModel: ObservableObject {
        @Published var model: StudioModel
        @Published var draft: StudioSettingsDraft
        init(_ model: StudioModel, draft: StudioSettingsDraft) { self.model = model; self.draft = draft }
    }
    @MainActor private struct MembershipHost: View {
        @ObservedObject var holder: MembershipModel
        let presentation: StudioSettingsPresentation
        let session: StudioScopedSettingsSession?
        let device: StudioDeviceStore, committer: StudioSettingsAutoCommit, cache: StudioSettingsPanelCache, sidebar: Bool
        var body: some View {
            let draft = holder.draft
            if sidebar {
                StudioSidebar(model: holder.model,device: device,draft: draft,presentation: presentation,
                    actions: .init(openProfiles: { _,_,_,_ in XCTFail("Unexpected profile action") },
                        openSync: { _ in XCTFail("Unexpected device action") },openSettings: { _,_ in },
                        openTransform: { _ in },duplicate: {},importModel: {}))
                    .frame(width: 420)
            } else {
                // The production embedded panel correctly forces Process;
                // use the real standalone All-settings panel for eight pages.
                StudioSettingsPanel(model: holder.model,draft: draft,presentation: presentation,
                    scopedSession: session,close: {},sharedAutoCommit: committer,sharedCache: cache)
                    .frame(width: 720,height: 700)
            }
        }
    }
    @MainActor private final class MembershipMount {
        let root: URL, presentation: StudioSettingsPresentation
        var model: StudioModel { holder.model }
        // The retained holder owns the draft; StudioModel's reference is weak.
        var draft: StudioSettingsDraft { holder.draft }
        var holder: MembershipModel
        let window: UIWindow, log: MembershipLog, committer: StudioSettingsAutoCommit
        let session: StudioScopedSettingsSession?
        private let device: StudioDeviceStore
        private let previous: UIWindow?, defaults: [String: Any], sidebar: Bool
        private let oldBuildObserver: ((StudioSettingsDraft,StudioSettingsPanelCache,StudioSettingsPanelCache.Build) -> Void)?
        private let oldBodyObserver: ((ObjectIdentifier) -> Void)?
        init(sidebar: Bool, scoped: Bool = false) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("membership-cache-" + UUID().uuidString)
            let model = StudioModel(storageRoot: root)
            await model.start(); await model.openSampleFixture(); await model.newProject(); await model.addShape(.cube,size: 10)
            XCTAssertTrue(model.initialized); XCTAssertNil(model.error)
            let session = scoped ? model.scopedSettingsSession(for: .init(object: try XCTUnwrap(model.objects.first),volume: nil)) : nil
            let draft = session?.draft ?? StudioSettingsDraft()
            if sidebar { model.settingsDraft = draft }
            if session == nil {
                draft.begin(values: model.effectiveSettings,definitions: model.settingDefinitions,
                            materialCount: model.selection.filaments.count)
            }
            let presentation = StudioSettingsPresentation(); presentation.begin(scope: sidebar ? .process : .all)
            let holder = MembershipModel(model,draft: draft), log = MembershipLog(), committer = StudioSettingsAutoCommit(delay: .seconds(60))
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive })
            let window = UIWindow(windowScene: scene); window.frame = scene.effectiveGeometry.coordinateSpace.bounds; window.windowLevel = .normal + 1
            let keys = ["sidebar.collapsed.printer","sidebar.collapsed.filament","sidebar.collapsed.process",StudioSettingsPresentation.advancedKey]
            self.defaults = Dictionary(uniqueKeysWithValues: keys.map { ($0,UserDefaults.standard.object(forKey: $0) ?? NSNull()) })
            UserDefaults.standard.set(true,forKey: keys[0]); UserDefaults.standard.set(true,forKey: keys[1]); UserDefaults.standard.set(false,forKey: keys[2])
            presentation.advanced = true
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(),endpoints: StudioPrinterMemoryEndpoint(),
                makeTransport: { XCTFail("Unexpected network action"); return StudioLANConnection() }, modelHistory: .fixture(session: UUID()))
            self.root = root; self.presentation = presentation; self.holder = holder; self.device = device; self.session = session
            self.window = window; self.log = log; self.committer = committer; self.sidebar = sidebar
            self.previous = scene.windows.first(where: \.isKeyWindow)
            let oldBuild = StudioSettingsPanelCache.buildObserverForTesting, oldBody = StudioSettingsScrollDiagnostics.panelBodyObserverForTesting
            self.oldBuildObserver = oldBuild; self.oldBodyObserver = oldBody
            log.owners.insert(draft.cacheIdentity); log.bodyOwners.insert(ObjectIdentifier(draft))
            StudioSettingsPanelCache.buildObserverForTesting = { owner,cache,build in
                oldBuild?(owner,cache,build)
                if log.owners.contains(owner.cacheIdentity) { log.cache = cache; log.events.append(.init(build: build,page: presentation.category)) }
            }
            StudioSettingsScrollDiagnostics.panelBodyObserverForTesting = { owner in
                oldBody?(owner); if log.bodyOwners.contains(owner) { log.bodies += 1 }
            }
            mount(cache: StudioSettingsPanelCache())
        }
        func mount(cache: StudioSettingsPanelCache) {
            window.rootViewController = UIHostingController(rootView: MembershipHost(holder: holder,
                presentation: presentation,session: session,device: device,committer: committer,cache: cache,sidebar: sidebar))
            window.makeKeyAndVisible()
        }
        func unmount() {
            committer.cancel(); window.endEditing(true); window.rootViewController = nil
        }
        func show(_ page: String) async throws {
            if presentation.category == page && log.events.contains(where: { $0.build == .form && $0.page == page }) { return }
            let bodies = log.bodies
            presentation.category = page
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while (!log.events.contains { $0.build == .form && $0.page == page } || log.bodies == bodies),
                  ProcessInfo.processInfo.systemUptime < deadline {
                window.layoutIfNeeded()
                // The fixture owns this entire hierarchy. Reveal the actual
                // sidebar form through its public UIScrollView when needed.
                if sidebar, let scroll = views(window).compactMap({ $0 as? UIScrollView }).first(where: {
                    $0.contentSize.height > $0.bounds.height && $0.contentSize.width <= $0.bounds.width + 1
                }) { scroll.setContentOffset(.zero,animated: false) }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(log.events.contains { $0.build == .form && $0.page == page },"Actual form did not mount: " + page)
            XCTAssertGreaterThan(log.bodies,bodies)
        }
        func field(_ key: String) -> UITextField? {
            views(window).compactMap { $0 as? UITextField }.first { $0.accessibilityIdentifier == "settings." + key }
        }
        private func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        func close() {
            StudioSettingsPanelCache.buildObserverForTesting = oldBuildObserver
            StudioSettingsScrollDiagnostics.panelBodyObserverForTesting = oldBodyObserver
            committer.cancel(); window.endEditing(true); window.isHidden = true; window.rootViewController = nil
            previous?.makeKeyAndVisible()
            // Restore the live shared Advanced preference as well as its exact
            // stored presence, so another mounted owner cannot retain our value.
            presentation.advanced = defaults[StudioSettingsPresentation.advancedKey] as? Bool ?? true
            for (key,value) in defaults {
                if value is NSNull { UserDefaults.standard.removeObject(forKey: key) } else { UserDefaults.standard.set(value,forKey: key) }
            }
            try? FileManager.default.removeItem(at: root)
        }
    }
    #endif

    private func wait(_ condition: @escaping () -> Bool) async {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        await fulfillment(of: [ready], timeout: 4)
        XCTAssertTrue(condition())
    }

    private final class ParentState: ObservableObject {
        @Published var pulse = 0
        @Published var enabled = true
    }

    private struct PulseWitness: UIViewRepresentable {
        let value: Int
        func makeUIView(context: Context) -> UILabel { UILabel() }
        func updateUIView(_ view: UILabel, context: Context) {
            view.accessibilityIdentifier = "observation.parent"
            view.text = String(value)
        }
    }

    private struct Host: View {
        let model: StudioModel
        let draft: StudioSettingsDraft
        let presentation: StudioSettingsPresentation
        let committer: StudioSettingsAutoCommit
        let cache = StudioSettingsPanelCache()
        @ObservedObject var parent: ParentState

        var body: some View {
            VStack(spacing: 0) {
                PulseWitness(value: parent.pulse).frame(height: 30)
                ScrollView {
                    StudioEmbeddedSettingsRows(model: model, draft: draft,
                                               presentation: presentation, autoCommit: committer, sharedCache: cache)
                        .equatable()
                }
                .disabled(!parent.enabled)
            }
            .frame(width: 420, height: 700)
        }
    }

    /// Whether the sidebar shows its Process rows (Global, expanded, loaded).
    private final class RowsShown: ObservableObject {
        @Published var shown = true
    }

    /// The sidebar's rows alone, publishing their tabs like the real sidebar.
    private struct TabsHost: View {
        let model: StudioModel
        let draft: StudioSettingsDraft
        let presentation: StudioSettingsPresentation
        let committer: StudioSettingsAutoCommit
        let signal: StudioSettingsTabsSignal
        @ObservedObject var rows = RowsShown()
        let cache = StudioSettingsPanelCache()

        var body: some View {
            ScrollView {
                if rows.shown {
                    StudioEmbeddedSettingsRows(model: model, draft: draft, presentation: presentation,
                                               autoCommit: committer, sharedCache: cache, tabsSignal: signal)
                        .equatable()
                }
            }
            .frame(width: 420, height: 700)
        }
    }
}

/// The sidebar's report-driven displays: the held inventory and the printer line.
@MainActor final class StudioSidebarReportDisplayTests: XCTestCase {
    private typealias Hold = StudioSidebarDisplayHold<Int, String>

    func testHoldShowsNewValuesAtOnceAndBridgesShortGaps() {
        var hold = Hold(grace: 45)
        XCTAssertEqual(hold.update(nil, context: "connected", now: 0), .unchanged, "Nothing shown, nothing to hold")
        XCTAssertNil(hold.shown)
        XCTAssertEqual(hold.update(1, context: "connected", now: 1), .changed)
        XCTAssertEqual(hold.shown, 1)
        XCTAssertEqual(hold.update(1, context: "connected", now: 2), .unchanged, "An equal report must not redraw")
        // The evidence ages out while the printer stays connected: keep showing it.
        XCTAssertEqual(hold.update(nil, context: "connected", now: 10), .holding(until: 55))
        XCTAssertEqual(hold.shown, 1)
        XCTAssertEqual(hold.update(nil, context: "connected", now: 30), .holding(until: 55), "The gap keeps its start")
        // It comes back unchanged inside the grace: nothing redraws.
        XCTAssertEqual(hold.update(1, context: "connected", now: 40), .unchanged)
        XCTAssertEqual(hold.shown, 1)
        // A later gap starts its own grace.
        XCTAssertEqual(hold.update(nil, context: "connected", now: 100), .holding(until: 145))
        // A different value during a gap shows at once.
        XCTAssertEqual(hold.update(2, context: "connected", now: 101), .changed)
        XCTAssertEqual(hold.shown, 2)
    }

    func testHoldEndsAfterGraceOrOnAContextChange() {
        var hold = Hold(grace: 45)
        _ = hold.update(1, context: "connected", now: 0)
        XCTAssertEqual(hold.update(nil, context: "connected", now: 5), .holding(until: 50))
        XCTAssertEqual(hold.update(nil, context: "connected", now: 49.9), .holding(until: 50))
        XCTAssertEqual(hold.update(nil, context: "connected", now: 50), .changed, "The grace ended")
        XCTAssertNil(hold.shown)
        XCTAssertEqual(hold.update(nil, context: "connected", now: 51), .unchanged)

        // A phase change (stale, reconnecting, disconnected…) is shown at once.
        XCTAssertEqual(hold.update(3, context: "connected", now: 60), .changed)
        XCTAssertEqual(hold.update(nil, context: "stale", now: 61), .changed)
        XCTAssertNil(hold.shown)

        // So is a catalog change during a gap.
        XCTAssertEqual(hold.update(4, context: "connected/1", now: 70), .changed)
        XCTAssertEqual(hold.update(nil, context: "connected/1", now: 71), .holding(until: 116))
        XCTAssertEqual(hold.update(nil, context: "connected/2", now: 72), .changed)
        XCTAssertNil(hold.shown)

        // The context of the latest value counts, not of the first one.
        XCTAssertEqual(hold.update(5, context: "connected/2", now: 80), .changed)
        XCTAssertEqual(hold.update(5, context: "connected/3", now: 81), .unchanged)
        XCTAssertEqual(hold.update(nil, context: "connected/3", now: 82), .holding(until: 127))

        var immediate = Hold(grace: 0)
        _ = immediate.update(1, context: "connected", now: 0)
        XCTAssertEqual(immediate.update(nil, context: "connected", now: 0), .changed, "No grace: no hold")
    }

    func testInventorySignalWithoutAPrinterShowsNothing() {
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), modelHistory: .fixture(session: UUID()))
        let model = StudioModel(storageRoot: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let signal = StudioSidebarInventorySignal()
        var publications = 0
        let subscription = signal.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        signal.bind(device: device, model: model)
        signal.refresh()
        XCTAssertNil(signal.inventory)
        XCTAssertEqual(publications, 0, "A disconnected printer's repeated reads must not redraw the filament rows")
        XCTAssertGreaterThan(StudioSidebarInventorySignal.holdSeconds, 30)
        XCTAssertFalse(signal.holding)
    }

    /// A held inventory still shows, but its spools are not offered as
    /// choices: each one would fail validation against the live report.
    func testHeldInventoryIsDisplayOnlyUntilTheLiveReportReturns() {
        var now: TimeInterval = 0
        let signal = StudioSidebarInventorySignal(uptime: { now })
        let binding = StudioH2CObservationBinding(deviceKey: "HOLD", transportSessionID: UUID(), selectionGeneration: 1, connectionGeneration: 1)
        let slot = StudioPrinterSyncSlot(amsID: 0, trayID: 0, physicalExtruderID: 0, filamentID: "GFA00", presetID: "GFSA00",
                                         material: "PLA", color: "#218959FF")
        let inventory = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: [slot])
        let context = StudioSidebarInventorySignal.Context(phase: .connected, catalog: 0)
        var publications = 0
        let subscription = signal.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }

        signal.show(inventory, context: context)
        XCTAssertEqual(signal.inventory, inventory)
        XCTAssertFalse(signal.holding, "A live inventory offers its spools")
        // The AMS evidence ages out while the printer stays connected.
        now = 31
        signal.show(nil, context: context)
        XCTAssertEqual(signal.inventory, inventory, "Still shown through the gap")
        XCTAssertTrue(signal.holding, "Display only while held")
        let held = publications
        now = 40
        signal.show(nil, context: context)
        XCTAssertEqual(publications, held, "Reports during the gap must not redraw the filament rows")
        // The same inventory returns: its spools are choices again.
        signal.show(inventory, context: context)
        XCTAssertFalse(signal.holding)
        XCTAssertEqual(signal.inventory, inventory)
        // A gap that outlasts the grace shows nothing and holds nothing.
        now = 50
        signal.show(nil, context: context)
        XCTAssertTrue(signal.holding)
        now = 50 + StudioSidebarInventorySignal.holdSeconds
        signal.show(nil, context: context)
        XCTAssertNil(signal.inventory)
        XCTAssertFalse(signal.holding)
        // So does a phase change during a gap.
        signal.show(inventory, context: context)
        signal.show(nil, context: context)
        XCTAssertTrue(signal.holding)
        signal.show(nil, context: .init(phase: .stale, catalog: 0))
        XCTAssertNil(signal.inventory)
        XCTAssertFalse(signal.holding)
    }

    func testPrinterLineTextAndToneFollowTheConnectionOnly() {
        typealias Signal = StudioSidebarPrinterStatusSignal
        // The same four words as the Device screen's chip; never the session's inner state.
        XCTAssertEqual(Signal.status(endpointName: nil, level: .connected), .init(tone: .neutral, text: "No printer connected"))
        XCTAssertEqual(Signal.status(endpointName: "H2C", level: .connected), .init(tone: .success, text: "H2C · Connected"))
        XCTAssertEqual(Signal.status(endpointName: "H2C", level: .connecting), .init(tone: .warning, text: "H2C · Connecting…"))
        XCTAssertEqual(Signal.status(endpointName: "H2C", level: .attention), .init(tone: .warning, text: "H2C · Needs attention"))
        XCTAssertEqual(Signal.status(endpointName: "H2C", level: .disconnected), .init(tone: .danger, text: "H2C · Not connected"))
        for phase in [StudioDeviceStore.Phase.authenticating, .awaitingStatus, .reconnecting, .stale] {
            let level = StudioPrinterConnectionAction.presentation(.init(devicePhase: phase)).level
            XCTAssertFalse(Signal.status(endpointName: "H2C", level: level).text.contains(phase.title), "No inner state on the line")
        }

        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), modelHistory: .fixture(session: UUID()))
        let signal = Signal()
        var publications = 0
        let subscription = signal.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        signal.bind(device: device)
        signal.refresh(); signal.refresh()
        XCTAssertEqual(signal.status, .init(tone: .neutral, text: "No printer connected"))
        XCTAssertEqual(publications, 0, "Unchanged status must not redraw the printer line")
    }
}
