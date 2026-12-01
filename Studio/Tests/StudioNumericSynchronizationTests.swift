import Combine
import SwiftUI
import UIKit
import XCTest
@testable import Studio

/// Staged test-only reproduction. Uses the production representable and its real
/// editingChanged target; no copy of the coordinator or text-sync algorithm.
@MainActor final class StudioNumericSynchronizationTests: XCTestCase {
    @MainActor private final class EditState: ObservableObject {
        @Published var values: [String]
        @Published var slot = 0
        @Published var renderRevision = 0
        @Published var usesSharedIdentifier = false
        @Published var focused = true
        private(set) var bindingPublications = 0

        init(_ value: String = "2") { values = [value, value] }
        var value: String { values[slot] }
        var title: String { "Numeric test render \(renderRevision) slot \(slot)" }
        var identifier: String { usesSharedIdentifier ? "numeric.sync.shared" : "numeric.sync.slot.\(slot)" }
        func publishNative(_ value: String) {
            bindingPublications += 1
            values[slot] = value
        }
        func setExternal(_ value: String) { values[slot] = value }
    }

    private struct HostView: View {
        @ObservedObject var state: EditState
        let presence: StudioKeyboardPresence
        let numeric: Bool
        var plainPlaceholder: String? = nil
        var plainDoneAccessoryIdentifier: String? = nil

        var body: some View {
            // The title is presentation-only. Changing it guarantees that the
            // numeric representable itself receives the unrelated render, and
            // lets the test observe completion in the actual UITextField.
            Group {
                if numeric {
                    StudioNumericField(
                text: Binding(get: { state.value }, set: { state.publishNative($0) }),
                title: state.title, identifier: state.identifier,
                integer: false, allowsNegative: true, contextIdentity: "material:\(state.slot)", keyboardPresence: presence,
                isFocused: Binding(get: { state.focused }, set: { state.focused = $0 }))
                } else {
                    StudioTextField(text: Binding(get: { state.value }, set: { state.publishNative($0) }),
                                    title: state.title, identifier: state.identifier,
                                    contextIdentity: "material:\(state.slot)",
                                    placeholderOverride: plainPlaceholder,
                                    doneAccessoryIdentifier: plainDoneAccessoryIdentifier,
                                    isFocused: Binding(get: { state.focused }, set: { state.focused = $0 }))
                }
            }
                .frame(width: 160, height: 44)
                .padding(40)
        }
    }

    @MainActor private final class HostedField {
        let state: EditState
        let window: UIWindow
        let previousWindow: UIWindow?
        let presence: StudioKeyboardPresence
        let numeric: Bool

        init(state: EditState, numeric: Bool = true, plainPlaceholder: String? = nil,
             plainDoneAccessoryIdentifier: String? = nil) throws {
            self.state = state
            self.numeric = numeric
            presence = StudioKeyboardPresence(readConnection: { false }, notifications: NotificationCenter(),
                                              testOverride: false)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            previousWindow = scene.windows.first(where: \.isKeyWindow)
            window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: HostView(
                state: state, presence: presence, numeric: numeric, plainPlaceholder: plainPlaceholder,
                plainDoneAccessoryIdentifier: plainDoneAccessoryIdentifier))
            window.makeKeyAndVisible()
        }

        func close() {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }

        var field: UITextField? {
            descendants(window).compactMap { $0 as? UITextField }.first { $0.accessibilityIdentifier?.hasPrefix("numeric.sync.") == true }
        }

        func button(_ identifier: String) -> UIButton? {
            descendants(window).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == identifier }
        }

        private func descendants(_ view: UIView) -> [UIView] {
            [view] + view.subviews.flatMap(descendants)
        }
    }

    private func ready(_ host: HostedField) async throws -> UITextField {
        let ready = expectation(for: NSPredicate { _, _ in
            guard let field = host.field else { return false }
            return field.window != nil && field.isFirstResponder && field.accessibilityLabel == host.state.title
                && field.text == host.state.value && (!host.numeric || host.button("numeric.key.0") != nil)
        }, evaluatedWith: nil)
        await fulfillment(of: [ready], timeout: 3)
        return try XCTUnwrap(host.field)
    }

    private func renderUnrelatedUpdate(_ host: HostedField,
                                       field: UITextField) async {
        host.state.renderRevision += 1
        let expectedTitle = host.state.title
        let rendered = expectation(for: NSPredicate { _, _ in
            field.accessibilityLabel == expectedTitle && field.placeholder == expectedTitle
        }, evaluatedWith: nil)
        await fulfillment(of: [rendered], timeout: 3)
        XCTAssertTrue(host.field === field, "The test must exercise the retained UITextField, not a replacement")
    }

    private func select(_ start: Int, _ end: Int, in field: UITextField) throws {
        let beginning = field.beginningOfDocument
        let first = try XCTUnwrap(field.position(from: beginning, offset: start))
        let last = try XCTUnwrap(field.position(from: beginning, offset: end))
        field.selectedTextRange = try XCTUnwrap(field.textRange(from: first, to: last))
    }

    private func selectionOffsets(in field: UITextField) throws -> [Int] {
        let selection = try XCTUnwrap(field.selectedTextRange)
        return [field.offset(from: field.beginningOfDocument, to: selection.start),
                field.offset(from: field.beginningOfDocument, to: selection.end)]
    }

    /// Exercise the actual settings panel, including its per-material bindings.
    /// The native notification can arrive after the menu changes material but
    /// before SwiftUI has delivered the next representable update.
    private func checkSettingsMaterialTransition(key: String, edit: String, endPlainEditing: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("settings-context-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.openSampleFixture()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.selection.filaments.count, 2)
        let draft = StudioSettingsDraft()
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions, materialCount: 2)
        let presentation = StudioSettingsPresentation()
        presentation.begin(scope: .filament)
        presentation.search = key
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            StudioSettingsPanel(model: model, draft: draft, presentation: presentation, close: {})
                .frame(width: 760, height: 850))
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true); window.isHidden = true
            window.rootViewController = nil; previous?.makeKeyAndVisible()
        }
        func fields(_ view: UIView) -> [UITextField] {
            (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        func currentField() -> UITextField? {
            fields(window).first { $0.accessibilityIdentifier == "settings." + key }
        }
        let ready = expectation(for: NSPredicate { _, _ in currentField()?.window != nil }, evaluatedWith: nil)
        await fulfillment(of: [ready], timeout: 5)
        let oldField = try XCTUnwrap(currentField())
        let oldValue = draft.materialValue(for: key, index: 0)
        let otherValue = draft.materialValue(for: key, index: 1)
        XCTAssertNotEqual(oldValue, edit)
        var plainCoordinator: StudioTextField.Coordinator? = nil
        if endPlainEditing {
            let coordinator = try XCTUnwrap(oldField.delegate as? StudioTextField.Coordinator)
            plainCoordinator = coordinator
            XCTAssertTrue(oldField.becomeFirstResponder())
            let focused = expectation(for: NSPredicate { _, _ in
                currentField() === oldField && coordinator.isActive && coordinator.field === oldField
                    && oldField.delegate === coordinator && oldField.isFirstResponder && coordinator.parent.isFocused
            }, evaluatedWith: nil)
            await fulfillment(of: [focused], timeout: 3)
        }

        presentation.materialIndex = 1
        // Deliberately do not yield or force a render in this notification gap.
        oldField.text = edit
        if endPlainEditing {
            let coordinator = try XCTUnwrap(plainCoordinator)
            guard coordinator.isActive, coordinator.field === oldField,
                  oldField.delegate === coordinator, oldField.window === window,
                  currentField() === oldField, oldField.isFirstResponder else {
                XCTFail("The queued end callback requires the still-active old material editor before replacement")
                return
            }
            XCTAssertEqual(oldField.text, edit, "The pending native value exists at the delivery boundary")
            XCTAssertEqual(coordinator.parent.text, oldValue, "The old material binding has not received the pending edit")
            // Deliver the queued delegate event in this exact pre-render gap,
            // just as the other path dispatches editingChanged directly. A
            // native resign can itself process layout/teardown; its real UIKit
            // routing is covered by the modal-resign and plain-blur tests.
            coordinator.textFieldDidEndEditing(oldField)
            XCTAssertEqual(draft.materialValue(for: key, index: 0), edit,
                           "The delivered end callback publishes to its captured material synchronously")
            XCTAssertEqual(draft.materialValue(for: key, index: 1), otherValue)
            XCTAssertTrue(oldField.resignFirstResponder())
        } else {
            oldField.sendActions(for: .editingChanged)
        }
        XCTAssertEqual(draft.materialValue(for: key, index: 1), otherValue,
                       "A previous material's queued edit must never enter the newly selected material")
        XCTAssertEqual(draft.materialValue(for: key, index: 0), edit,
                       "The in-flight edit remains attached to its represented material")

        let replaced = expectation(for: NSPredicate { _, _ in
            guard let field = currentField() else { return false }
            return field !== oldField && field.text == otherValue
        }, evaluatedWith: nil)
        await fulfillment(of: [replaced], timeout: 5)
        oldField.text = "stale"
        plainCoordinator?.textFieldDidEndEditing(oldField)
        oldField.sendActions(for: .editingChanged)
        XCTAssertEqual(draft.materialValue(for: key, index: 0), edit,
                       "A dismantled native editor cannot publish another edit")
        XCTAssertEqual(draft.materialValue(for: key, index: 1), otherValue)
    }

    func testActualSettingsTextEditRemainsBoundToMaterialDuringMenuTransition() async throws {
        try await checkSettingsMaterialTransition(key: "filament_type", edit: "PLA-CF")
    }

    func testActualSettingsNumericEditRemainsBoundToMaterialDuringMenuTransition() async throws {
        try await checkSettingsMaterialTransition(key: "filament_diameter", edit: "1.76")
    }

    func testActualSettingsAdvancedFilterDoesNotRestoreRemovedInputFocus() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("settings-advanced-focus-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertNil(model.error)
        let draft = StudioSettingsDraft()
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        let presentation = StudioSettingsPresentation()
        presentation.begin(scope: .process)
        presentation.advanced = true
        presentation.category = "process.quality"
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            StudioSettingsPanel(model: model, draft: draft, presentation: presentation, close: {})
                .frame(width: 760, height: 850))
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true); window.isHidden = true
            window.rootViewController = nil; previous?.makeKeyAndVisible()
        }
        func fields(_ view: UIView) -> [UITextField] {
            (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        func currentField() -> UITextField? {
            fields(window).first { $0.accessibilityIdentifier == "settings.line_width" }
        }
        func visibleField() -> UITextField? {
            fields(window).first { field in
                guard field.accessibilityIdentifier == "settings.line_width", field.window != nil else { return false }
                let center = field.convert(CGPoint(x: field.bounds.midX, y: field.bounds.midY), to: window)
                guard let hit = window.hitTest(center, with: nil) else { return false }
                return hit === field || hit.isDescendant(of: field)
            }
        }
        func hasKeypad(_ view: UIView) -> Bool {
            view.accessibilityIdentifier == "numeric.keypad" || view.subviews.contains(where: hasKeypad)
        }
        func record(_ stage: String) {
            let field = currentField()
            let receipt = XCTAttachment(string:
                "stage=\(stage)\nadvanced=\(presentation.advanced)\nsearch=\(presentation.search)\npendingSearch=\(StudioSettingsPresentation.pendingSearch ?? "nil")\nstoredFocus=\(presentation.focusedKey ?? "nil")\nfieldPresent=\(field != nil)\nisFirstResponder=\(field?.isFirstResponder ?? false)\nfieldHidden=\(field?.isHidden ?? true)\nfieldAlpha=\(field?.alpha ?? 0)\nfieldFrame=\(field.map { String(describing: $0.convert($0.bounds, to: window)) } ?? "nil")\ndraft=\(draft.value(for: "line_width"))")
            receipt.name = "advanced-focus-" + stage; receipt.lifetime = .keepAlways; add(receipt)
            let screenshot = XCTAttachment(image: UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            })
            screenshot.name = "advanced-screen-" + stage; screenshot.lifetime = .keepAlways; add(screenshot)
        }
        let ready = expectation(for: NSPredicate { _, _ in currentField()?.window != nil }, evaluatedWith: nil)
        await fulfillment(of: [ready], timeout: 5)
        let oldField = try XCTUnwrap(currentField())
        XCTAssertTrue(oldField.becomeFirstResponder())
        let focused = expectation(for: NSPredicate { _, _ in
            oldField.isFirstResponder && presentation.focusedKey == "line_width"
        }, evaluatedWith: nil)
        await fulfillment(of: [focused], timeout: 3)
        let edit = "0.43"
        XCTAssertNotEqual(draft.value(for: "line_width"), edit)
        oldField.text = edit
        oldField.sendActions(for: .editingChanged)
        XCTAssertEqual(draft.value(for: "line_width"), edit)
        record("focused")

        // This follows the actual Advanced filter without a compensating
        // resignFirstResponder or focus reset in the test itself.
        presentation.advanced = false
        let removed = expectation(for: NSPredicate { _, _ in
            visibleField() == nil && !oldField.isFirstResponder && !hasKeypad(window)
        }, evaluatedWith: nil)
        // Generous: SwiftUI's removal can lag while builds share the CPU.
        await fulfillment(of: [removed], timeout: 15)
        let focusAfterRemoval = presentation.focusedKey
        record("removed")
        XCTAssertFalse(oldField.isFirstResponder, "Filtering the active setting ends its native editing session")
        XCTAssertFalse(hasKeypad(window), "A filtered setting cannot leave an orphaned keypad")
        presentation.advanced = true
        let recreated = expectation(for: NSPredicate { _, _ in
            // LazyVStack may retain the hidden representable for reuse. Test
            // actual reachability and focus, rather than UIKit allocation.
            visibleField() != nil
        }, evaluatedWith: nil)
        await fulfillment(of: [recreated], timeout: 15)
        // Drain the already-enqueued UIKit/SwiftUI focus callbacks instead of
        // taking a favorable snapshot before scheduled restoration can run.
        let callbacks = expectation(description: "Finish queued field focus callbacks")
        DispatchQueue.main.async { DispatchQueue.main.async { callbacks.fulfill() } }
        await fulfillment(of: [callbacks], timeout: 3)
        let restoredField = try XCTUnwrap(visibleField())
        record("recreated")
        XCTAssertNil(focusAfterRemoval, "Removing an Advanced input must clear the panel's stored focus")
        XCTAssertNil(presentation.focusedKey, "Showing Advanced settings again must not restore focus to the removed input")
        XCTAssertFalse(restoredField.isFirstResponder, "An input must require a fresh user focus action after being filtered out")
        XCTAssertEqual(draft.value(for: "line_width"), edit, "Filtering a field preserves its unapplied edit")
    }

    func testUnchangedModelRenderPreservesNativeEditBeforeEditingChanged() async throws {
        let host = try HostedField(state: EditState("2"))
        defer { host.close() }
        let field = try await ready(host)
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(host.state.bindingPublications, 0)

        // Deterministically open the real UIKit-before-notification window.
        // Assigning UITextField.text does not send editingChanged.
        field.text = "250"
        try select(3, 3, in: field)
        XCTAssertEqual(field.text, "250")
        XCTAssertEqual(host.state.value, "2", "Model must still contain the previous rendered snapshot")
        XCTAssertNil(field.markedTextRange)

        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, "250", "An unchanged model snapshot must not erase unpublished native input")
        XCTAssertEqual(host.state.value, "2", "A render must not publish an edit by itself")
        XCTAssertEqual(host.state.bindingPublications, 0)

        field.sendActions(for: .editingChanged)
        XCTAssertEqual(host.state.value, "250", "The actual editingChanged target must publish the surviving native edit")
        XCTAssertEqual(host.state.bindingPublications, 1)
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, "250")
        XCTAssertEqual(try selectionOffsets(in: field), [3, 3])
    }

    func testPublishedSuccessiveEditsSurviveUnrelatedRendersWithoutExtraPublications() async throws {
        let host = try HostedField(state: EditState("1"))
        defer { host.close() }
        let field = try await ready(host)
        for value in ["2", "25", "250"] {
            field.text = value
            field.sendActions(for: .editingChanged)
            XCTAssertEqual(host.state.value, value)
            await renderUnrelatedUpdate(host, field: field)
            XCTAssertEqual(field.text, value)
        }
        XCTAssertEqual(host.state.bindingPublications, 3, "Rendering must not synthesize extra native edit publications")
    }

    func testExplicitRevertAndNewExternalValueStillApplyAfterAcceptedEdit() async throws {
        let host = try HostedField(state: EditState("2"))
        defer { host.close() }
        let field = try await ready(host)
        field.text = "250"
        field.sendActions(for: .editingChanged)
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, "250")

        host.state.setExternal("2")
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, "2", "Explicit Revert must replace an accepted native edit")
        host.state.setExternal("300")
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, "300", "Focused fields must still accept a genuinely new model value")
        XCTAssertEqual(host.state.bindingPublications, 1)
    }

    func testCoalescedAcceptedEditAndImmediateRevertStillApplies() async throws {
        let host = try HostedField(state: EditState("2"))
        defer { host.close() }
        let field = try await ready(host)
        field.text = "250"
        field.sendActions(for: .editingChanged)
        XCTAssertEqual(host.state.value, "250")
        // Both model writes occur before SwiftUI gets another render turn.
        host.state.setExternal("2")
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, "2")
        XCTAssertEqual(host.state.value, "2")
        XCTAssertEqual(host.state.bindingPublications, 1)
    }

    func testMaterialSwitchEndsOldCompositionWithoutWritingIntoNewSlot() async throws {
        let state = EditState("2")
        state.usesSharedIdentifier = true
        let host = try HostedField(state: state)
        defer { host.close() }
        let field = try await ready(host)
        field.selectAll(nil)
        field.setMarkedText("250", selectedRange: NSRange(location: 3, length: 0))
        _ = try XCTUnwrap(field.markedTextRange)
        let oldSlot = state.values[0]
        state.slot = 1
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertNil(field.markedTextRange, "Composition belongs to the old material context")
        XCTAssertEqual(field.text, "2")
        field.sendActions(for: .editingChanged)
        XCTAssertEqual(state.values, [oldSlot, "2"], "A delayed edit notification must not leak text into the new material")
    }

    func testPlainFieldCoalescedAcceptedEditAndImmediateRevertStillApplies() async throws {
        let host = try HostedField(state: EditState("PLA"), numeric: false)
        defer { host.close() }
        let field = try await ready(host)
        field.text = "PETG"
        field.sendActions(for: .editingChanged)
        XCTAssertEqual(host.state.value, "PETG")
        host.state.setExternal("PLA")
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, "PLA")
        XCTAssertEqual(host.state.value, "PLA")
        XCTAssertEqual(host.state.bindingPublications, 1)
    }

    func testPlainFieldMaterialSwitchEndsOldCompositionWithoutWritingIntoNewSlot() async throws {
        let state = EditState("PLA")
        state.usesSharedIdentifier = true
        let host = try HostedField(state: state, numeric: false)
        defer { host.close() }
        let field = try await ready(host)
        field.selectAll(nil)
        field.setMarkedText("PETG", selectedRange: NSRange(location: 4, length: 0))
        _ = try XCTUnwrap(field.markedTextRange)
        let oldSlot = state.values[0]
        state.slot = 1
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertNil(field.markedTextRange)
        XCTAssertEqual(field.text, "PLA")
        field.sendActions(for: .editingChanged)
        XCTAssertEqual(state.values, [oldSlot, "PLA"])
    }

    func testChangedControlContextAppliesIdenticalModelSnapshotWithoutLeakingUnpublishedText() async throws {
        let host = try HostedField(state: EditState("2"))
        defer { host.close() }
        let field = try await ready(host)
        await renderUnrelatedUpdate(host, field: field)
        field.text = "250"
        host.state.slot = 1
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.accessibilityIdentifier, "numeric.sync.slot.1")
        XCTAssertEqual(field.text, "2", "A different control context must apply even if its model text is identical")
        XCTAssertEqual(host.state.values, ["2", "2"])
        XCTAssertEqual(host.state.bindingPublications, 0)
        field.text = "260"
        field.sendActions(for: .editingChanged)
        XCTAssertEqual(host.state.values, ["2", "260"], "The retained coordinator must publish through the current binding")
    }

    func testSameControlIdentifierResetsPendingTextWhenMaterialChanges() async throws {
        let state = EditState("2")
        state.usesSharedIdentifier = true
        let host = try HostedField(state: state)
        defer { host.close() }
        let field = try await ready(host)
        await renderUnrelatedUpdate(host, field: field)
        field.text = "250"
        state.slot = 1
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.accessibilityIdentifier, "numeric.sync.shared")
        XCTAssertEqual(field.text, "2", "Equal values in distinct material slots must not retain another slot's unpublished text")
        XCTAssertEqual(state.values, ["2", "2"])
        field.text = "260"
        field.sendActions(for: .editingChanged)
        XCTAssertEqual(state.values, ["2", "260"])
    }

    func testSelectionReplacementAndCaretSurviveRender() async throws {
        let host = try HostedField(state: EditState("1234"))
        defer { host.close() }
        let field = try await ready(host)
        await renderUnrelatedUpdate(host, field: field)
        try select(1, 3, in: field)
        field.insertText("9")
        field.sendActions(for: .editingChanged)
        XCTAssertEqual(field.text, "194")
        XCTAssertEqual(host.state.value, "194")
        XCTAssertEqual(try selectionOffsets(in: field), [2, 2])
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, "194")
        XCTAssertEqual(try selectionOffsets(in: field), [2, 2])
        XCTAssertEqual(host.state.bindingPublications, 1,
                       "An OS-generated editingChanged plus the explicit notification must not double-publish the same value")
    }

    func testMarkedTextDefersNewModelWithoutConsumingIt() async throws {
        let host = try HostedField(state: EditState("2"))
        defer { host.close() }
        let field = try await ready(host)
        field.selectAll(nil)
        field.setMarkedText("25", selectedRange: NSRange(location: 2, length: 0))
        _ = try XCTUnwrap(field.markedTextRange, "This fixture requires an actual UIKit marked range")
        let composingText = try XCTUnwrap(field.text)
        host.state.setExternal("260")
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, composingText, "Rendering must leave active composition intact")
        XCTAssertNotNil(field.markedTextRange)
        field.unmarkText()
        XCTAssertNil(field.markedTextRange)
        // Keep the same pending external value, even on an OS that emits an
        // edit callback when composition ends. It was not consumed while marked.
        host.state.setExternal("260")
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, "260")
    }

    func testFloatingPadRapidInsertionDeletionAndSignPublishExactlyOnce() async throws {
        let host = try HostedField(state: EditState("1"))
        defer { host.close() }
        let field = try await ready(host)
        await renderUnrelatedUpdate(host, field: field)
        field.selectAll(nil)
        for key in ["2", "5", "0"] {
            let button = try XCTUnwrap(host.button("numeric.key." + key))
            button.sendActions(for: .touchUpInside)
        }
        XCTAssertEqual(field.text, "250")
        XCTAssertEqual(host.state.value, "250")
        XCTAssertEqual(host.state.bindingPublications, 3)
        await renderUnrelatedUpdate(host, field: field)
        try XCTUnwrap(host.button("numeric.key.delete")).sendActions(for: .touchUpInside)
        XCTAssertEqual(host.state.value, "25")
        try XCTUnwrap(host.button("numeric.sign")).sendActions(for: .touchUpInside)
        XCTAssertEqual(host.state.value, "-25")
        XCTAssertEqual(host.state.bindingPublications, 5)
        await renderUnrelatedUpdate(host, field: field)
        XCTAssertEqual(field.text, "-25")
        XCTAssertTrue(field.isFirstResponder)
    }

    func testFocusTapRestoresWholeSelectionBeforeTyping() async throws {
        let host = try HostedField(state: EditState("0"))
        defer { host.close() }
        let field = try await ready(host)
        let coordinator = try XCTUnwrap(field.delegate as? StudioNumericField.Coordinator)
        // `ready` may take longer than the 0.8-second focus-tap window.
        // Start a fresh real focus transition before simulating the tap's caret.
        XCTAssertTrue(field.resignFirstResponder())
        let blurred = expectation(for: NSPredicate { _, _ in !field.isFirstResponder && !host.state.focused }, evaluatedWith: nil)
        await fulfillment(of: [blurred], timeout: 3)
        XCTAssertTrue(field.becomeFirstResponder())
        // Run the simulated tap in the next main-queue turn, directly after
        // the queued focus publication, without an XCTest polling delay.
        let restored = expectation(description: "Focusing tap selection is restored")
        DispatchQueue.main.async {
            do {
                XCTAssertEqual(try self.selectionOffsets(in: field), [0, 1])
                try self.select(1, 1, in: field)
                coordinator.textFieldDidChangeSelection(field)
                DispatchQueue.main.async {
                    do {
                        let selection = try self.selectionOffsets(in: field)
                        XCTAssertEqual(selection, [0, 1])
                    } catch {
                        XCTFail("Selection unavailable: \(error)")
                    }
                    restored.fulfill()
                }
            } catch {
                XCTFail("Could not simulate the focusing tap: \(error)")
                restored.fulfill()
            }
        }
        await fulfillment(of: [restored], timeout: 3)
    }

    func testRetypedZeroDoesNotReselectWhileEnteringDecimal() async throws {
        let host = try HostedField(state: EditState("0"))
        defer { host.close() }
        let field = try await ready(host)
        let coordinator = try XCTUnwrap(field.delegate as? StudioNumericField.Coordinator)
        field.selectAll(nil)
        XCTAssertTrue(coordinator.textField(field, shouldChangeCharactersIn: NSRange(location: 0, length: 1), replacementString: "0"))
        field.insertText("0"); field.sendActions(for: .editingChanged)
        coordinator.textFieldDidChangeSelection(field)
        let queued = expectation(description: "Queued selection callback finishes")
        DispatchQueue.main.async { DispatchQueue.main.async { queued.fulfill() } }
        await fulfillment(of: [queued], timeout: 3)
        XCTAssertEqual(try selectionOffsets(in: field), [1, 1])
        for character in [".", "0", "2"] {
            let offset = try selectionOffsets(in: field)[0]
            XCTAssertTrue(coordinator.textField(field, shouldChangeCharactersIn: NSRange(location: offset, length: 0), replacementString: character))
            field.insertText(character); field.sendActions(for: .editingChanged)
            coordinator.textFieldDidChangeSelection(field)
        }
        XCTAssertEqual(field.text, "0.02")
        XCTAssertEqual(host.state.value, "0.02")
    }

    func testFinishingNamedEditorLeavesAnUnrelatedNumericFieldFocused() async throws {
        let host = try HostedField(state: EditState("0.02"))
        defer { host.close() }
        let field = try await ready(host)
        XCTAssertTrue(StudioNumericField.finishEditing(identifier: "settings.unrelated"))
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertTrue(StudioNumericField.finishEditing(identifier: host.state.identifier))
        let finished = expectation(for: NSPredicate { _, _ in
            !field.isFirstResponder && !host.state.focused
        }, evaluatedWith: nil)
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(host.state.value, "0.02")
    }

    func testLateFocusPublicationCannotSelectRetypedZero() async throws {
        let host = try HostedField(state: EditState("0"))
        defer { host.close() }
        let field = try await ready(host)
        let coordinator = try XCTUnwrap(field.delegate as? StudioNumericField.Coordinator)
        XCTAssertTrue(field.resignFirstResponder())
        XCTAssertTrue(field.becomeFirstResponder()) // Focus publication is queued.
        field.selectAll(nil)
        XCTAssertTrue(coordinator.textField(field, shouldChangeCharactersIn: NSRange(location: 0, length: 1), replacementString: "0"))
        field.insertText("0"); field.sendActions(for: .editingChanged)
        let queued = expectation(description: "Queued focus publication finishes")
        DispatchQueue.main.async { DispatchQueue.main.async { queued.fulfill() } }
        await fulfillment(of: [queued], timeout: 3)
        XCTAssertEqual(try selectionOffsets(in: field), [1, 1])
        field.insertText(".02"); field.sendActions(for: .editingChanged)
        XCTAssertEqual(field.text, "0.02")
        XCTAssertEqual(host.state.value, "0.02")
    }
}

// DRAFT: append to Studio/Tests/StudioNumericSynchronizationTests.swift so the
// first extension can reuse its existing private, real-UIKit hosting helpers.
// No device/controller/model is started. These tests only host production views.
import Combine
import SwiftUI
import UIKit
import XCTest
@testable import Studio

@MainActor extension StudioNumericSynchronizationTests {
    func testReturnPublishesPendingNativeDigitBeforeFocusLoss() async throws {
        let host = try HostedField(state: EditState("2"))
        defer { host.close() }
        let field = try await ready(host)
        var textAtBlur: [String] = []
        let observation = host.state.$focused.dropFirst().sink { focused in
            if !focused { textAtBlur.append(host.state.value) }
        }
        defer { observation.cancel() }

        // The actual native field has accepted the last digit, but its real
        // editingChanged target has deliberately not been called yet.
        field.text = "20"
        XCTAssertEqual(host.state.value, "2")
        XCTAssertEqual(host.state.bindingPublications, 0)
        let coordinator = try XCTUnwrap(field.delegate as? StudioNumericField.Coordinator)
        XCTAssertTrue(coordinator.textFieldShouldReturn(field))
        XCTAssertEqual(host.state.value, "20", "Return must synchronously publish native text before resigning")
        let ended = expectation(for: NSPredicate { _, _ in !host.state.focused && !field.isFirstResponder }, evaluatedWith: nil)
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertEqual(textAtBlur, ["20"])
        XCTAssertEqual(host.state.bindingPublications, 1, "Return followed by didEnd must not republish the same edit")
    }

    func testDirectBlurPublishesPendingNativeDigitBeforeFocusLoss() async throws {
        let host = try HostedField(state: EditState("2"))
        defer { host.close() }
        let field = try await ready(host)
        var textAtBlur: [String] = []
        let observation = host.state.$focused.dropFirst().sink { focused in
            if !focused { textAtBlur.append(host.state.value) }
        }
        defer { observation.cancel() }

        field.text = "20"
        XCTAssertEqual(host.state.value, "2")
        XCTAssertTrue(field.resignFirstResponder(), "Use the actual native end-editing delegate path")
        let ended = expectation(for: NSPredicate { _, _ in !host.state.focused && !field.isFirstResponder }, evaluatedWith: nil)
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertEqual(host.state.value, "20")
        XCTAssertEqual(textAtBlur, ["20"])
        XCTAssertEqual(host.state.bindingPublications, 1)
    }
}

@MainActor final class StudioBarFieldCommitTests: XCTestCase {
    @MainActor private final class State: ObservableObject {
        @Published var value: Double
        @Published var resetToken = 0
        @Published var enabled = true
        @Published var commits: [Double] = []
        @Published var refusals: [String] = []
        init(_ value: Double = 0) { self.value = value }
    }

    private struct BarHostView: View {
        @ObservedObject var state: State
        let size: DynamicTypeSize
        var body: some View {
            StudioBarField(label: "X", unit: "°", value: state.value,
                           digits: 0...1, minimum: -360, limit: 360, width: 64,
                           identifier: "bar.commit.x", resetToken: state.resetToken,
                           rejected: { state.refusals.append($0) }) { state.commits.append($0) }
                .frame(width: 360, height: 80)
                .disabled(!state.enabled)
                .environment(\.dynamicTypeSize, size)
        }
    }

    @MainActor private final class Host {
        let state: State
        let window: UIWindow
        let previousWindow: UIWindow?
        init(state: State, size: DynamicTypeSize = .large) throws {
            self.state = state
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            previousWindow = scene.windows.first(where: \.isKeyWindow)
            window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: BarHostView(state: state, size: size))
            window.makeKeyAndVisible()
        }
        func close() {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        var field: UITextField? {
            descendants(window).compactMap { $0 as? UITextField }.first { $0.accessibilityIdentifier == "bar.commit.x" }
        }
        private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
    }

    private func ready(_ host: Host) async throws -> UITextField {
        let shown = expectation(for: NSPredicate { _, _ in
            guard let field = host.field else { return false }
            return field.window != nil && field.bounds.height > 0 && field.text != nil && field.text != ""
        }, evaluatedWith: nil)
        await fulfillment(of: [shown], timeout: 3)
        return try XCTUnwrap(host.field)
    }

    private func focus(_ host: Host) async throws -> (UITextField, StudioNumericField.Coordinator) {
        let field = try await ready(host)
        let coordinator = try XCTUnwrap(field.delegate as? StudioNumericField.Coordinator)
        XCTAssertTrue(field.becomeFirstResponder())
        let focused = expectation(for: NSPredicate { _, _ in field.isFirstResponder && coordinator.parent.isFocused }, evaluatedWith: nil)
        await fulfillment(of: [focused], timeout: 3)
        return (field, coordinator)
    }

    private func end(_ field: UITextField, coordinator: StudioNumericField.Coordinator, byReturn: Bool) async {
        if byReturn { XCTAssertTrue(coordinator.textFieldShouldReturn(field)) }
        else { XCTAssertTrue(field.resignFirstResponder()) }
        let ended = expectation(for: NSPredicate { _, _ in !field.isFirstResponder && !coordinator.parent.isFocused }, evaluatedWith: nil)
        await fulfillment(of: [ended], timeout: 3)
        // Drain already queued focus/render callbacks; no sleeps or input repair.
        let callbacks = expectation(description: "Queued native focus callbacks complete")
        DispatchQueue.main.async { DispatchQueue.main.async { callbacks.fulfill() } }
        await fulfillment(of: [callbacks], timeout: 3)
    }

    func testReturnCommitsFinalNativeDigitOnceWhileModelUpdateIsDelayed() async throws {
        let state = State(), host = try Host(state: state)
        defer { host.close() }
        let (field, coordinator) = try await focus(host)
        field.text = "2"; field.sendActions(for: .editingChanged)
        XCTAssertEqual(coordinator.parent.text, "2")
        field.text = "20" // No editingChanged: reproduce the native/binding gap.
        XCTAssertEqual(coordinator.parent.text, "2")
        await end(field, coordinator: coordinator, byReturn: true)
        let committed = expectation(for: NSPredicate { _, _ in !state.commits.isEmpty }, evaluatedWith: nil)
        await fulfillment(of: [committed], timeout: 3)
        XCTAssertEqual(state.commits, [20], "Return/end editing is exactly one callback even before model.value updates")
        XCTAssertEqual(state.value, 0, "The host deliberately delays the owner's async model update")
        XCTAssertEqual(coordinator.parent.text, "20")
        XCTAssertEqual(field.text, "20")
    }

    func testRelativeZeroModelResetsAndAcceptsTheSameAngleOnNextEdit() async throws {
        let state = State(), host = try Host(state: state)
        defer { host.close() }
        for index in 0..<2 {
            let (field, coordinator) = try await focus(host)
            field.text = "20"
            await end(field, coordinator: coordinator, byReturn: index == 0)
            let committed = expectation(for: NSPredicate { _, _ in state.commits.count >= index + 1 }, evaluatedWith: nil)
            await fulfillment(of: [committed], timeout: 3)
            XCTAssertEqual(state.commits, Array(repeating: 20, count: index + 1))
            XCTAssertEqual(state.value, 0, "Relative group input keeps a zero model baseline")
            state.resetToken += 1
            let reset = expectation(for: NSPredicate { _, _ in field.text == "0" && coordinator.parent.text == "0" }, evaluatedWith: nil)
            await fulfillment(of: [reset], timeout: 3)
        }
    }

    func testRoundedNoOpInvalidDraftAndRangeRefusalPreservePolicy() async throws {
        let state = State(20.04), host = try Host(state: state)
        defer { host.close() }
        var (field, coordinator) = try await focus(host)
        XCTAssertEqual(field.text, "20")
        await end(field, coordinator: coordinator, byReturn: true)
        XCTAssertTrue(state.commits.isEmpty, "An untouched rounded display must not round the underlying pose")
        XCTAssertEqual(state.value, 20.04)
        for invalid in ["-", "361"] {
            (field, coordinator) = try await focus(host)
            let previous = state.refusals.count
            field.text = invalid
            await end(field, coordinator: coordinator, byReturn: true)
            let refused = expectation(for: NSPredicate { _, _ in state.refusals.count > previous }, evaluatedWith: nil)
            await fulfillment(of: [refused], timeout: 3)
            XCTAssertEqual(state.refusals.count, previous + 1)
            XCTAssertEqual(field.text, "20")
            XCTAssertTrue(state.commits.isEmpty)
        }
        (field, coordinator) = try await focus(host)
        field.text = "-360"
        await end(field, coordinator: coordinator, byReturn: true)
        let committed = expectation(for: NSPredicate { _, _ in !state.commits.isEmpty }, evaluatedWith: nil)
        await fulfillment(of: [committed], timeout: 3)
        XCTAssertEqual(state.commits, [-360], "The inclusive negative boundary is retained")
    }

    func testCompactGeometryAndSpokenUnitsAtNormalAndLargestText() async throws {
        for size in [DynamicTypeSize.large, .accessibility5] {
            let host = try Host(state: State(), size: size)
            defer { host.close() }
            let field = try await ready(host)
            XCTAssertEqual(field.bounds.height, 44, accuracy: 0.5)
            XCTAssertEqual(field.bounds.width, size == .large ? 64 : 128, accuracy: 0.5)
            XCTAssertEqual(field.accessibilityLabel, "X in degrees")
            XCTAssertEqual(field.placeholder, "X", "The short axis placeholder stays distinct from its spoken units")
            XCTAssertEqual(field.textAlignment, .right)
            let font = try XCTUnwrap(field.font)
            XCTAssertEqual(font.pointSize, size == .large ? 15 : 30, accuracy: 0.5)
            XCTAssertLessThanOrEqual(font.lineHeight, field.bounds.height)
            XCTAssertFalse(field.adjustsFontForContentSizeCategory, "Parent scaling must not be applied a second time")
            XCTAssertFalse(font.fontDescriptor.symbolicTraits.contains(.traitBold), "Compact values keep their regular weight")
            XCTAssertEqual(field.keyboardType, .numbersAndPunctuation)
            XCTAssertNil(field.inputView, "Compact bars keep the system keyboard instead of a floating keypad")
            XCTAssertEqual(field.textColor?.resolvedColor(with: field.traitCollection),
                           StudioColor.uiColor(.textValue).resolvedColor(with: field.traitCollection))
            XCTAssertEqual(field.autocorrectionType, .no)
            XCTAssertEqual(field.inlinePredictionType, .no)
            XCTAssertEqual(field.mathExpressionCompletionType, .no)
            XCTAssertEqual(field.writingToolsBehavior, .none)
            host.state.enabled = false
            let disabled = expectation(for: NSPredicate { _, _ in !field.isEnabled }, evaluatedWith: nil)
            await fulfillment(of: [disabled], timeout: 3)
            XCTAssertEqual(field.textColor?.resolvedColor(with: field.traitCollection),
                           StudioColor.uiColor(.textDisabled).resolvedColor(with: field.traitCollection))
        }
    }
}

// DRAFT: append to Studio/Tests/StudioNumericSynchronizationTests.swift for
// same-file access to the existing private hosted-field helpers and Bar State.
import SwiftUI
import UIKit
import XCTest
@testable import Studio

@MainActor extension StudioBarFieldCommitTests {
    func testCompactBoundaryCommitsPendingTextBeforeImmediateRemoval() async throws {
        let state = State(), host = try Host(state: state)
        var closed = false
        defer { if !closed { host.close() } }
        let (field, coordinator) = try await focus(host)
        field.text = "2"; field.sendActions(for: .editingChanged)
        field.text = "20" // The last native digit has not published editingChanged.
        XCTAssertEqual(coordinator.parent.text, "2")

        XCTAssertTrue(StudioNumericField.finishCompactEditing())
        // No yield before these assertions: the owner must commit before the
        // caller changes mode or destroys the old view, not on a later render.
        XCTAssertEqual(state.commits, [20])
        XCTAssertFalse(coordinator.parent.isFocused)
        host.close(); closed = true
        let callbacks = expectation(description: "Old queued native focus publication drains")
        DispatchQueue.main.async { DispatchQueue.main.async { callbacks.fulfill() } }
        await fulfillment(of: [callbacks], timeout: 3)
        XCTAssertEqual(state.commits, [20], "Dismantle and a late focus publication must not commit twice")
    }

    func testDismantleWithoutExplicitBoundaryDoesNotCommitAStaleEditor() async throws {
        let state = State(), host = try Host(state: state)
        defer { host.close() }
        let (field, coordinator) = try await focus(host)
        field.text = "20"
        XCTAssertEqual(coordinator.parent.text, "0")
        StudioNumericField.dismantleUIView(field, coordinator: coordinator)
        // Model/context removal is not permission to apply the obsolete editor.
        coordinator.textFieldDidEndEditing(field)
        XCTAssertTrue(StudioNumericField.finishCompactEditing())
        XCTAssertEqual(coordinator.parent.text, "0")
        XCTAssertTrue(state.commits.isEmpty)
        XCTAssertEqual(state.value, 0)
    }

    func testAutomaticSelectionAndMultiselectExitsCancelOldCompactEditor() async throws {
        for selectionDriven in [true, false] {
            let state = State(), host = try Host(state: state)
            defer { host.close() }
            let (field, coordinator) = try await focus(host)
            field.text = "20" // A pending native value owned by the old context.
            XCTAssertEqual(coordinator.parent.text, "0")
            // Unstarted model: this exercises only the real mode-exit methods,
            // without engine startup, file import, controller or device work.
            let model = StudioModel(autosavePolicy: .immediate, storageRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("bar-cancel-" + UUID().uuidString))
            model.canvasMode = .rotate
            if selectionDriven {
                XCTAssertNil(model.selectedObject)
                model.canvasModeSelectionChanged()
            } else {
                model.toggleMultiSelectMode()
                XCTAssertTrue(model.multiSelectMode)
            }
            XCTAssertEqual(model.canvasMode, .select)
            XCTAssertTrue(state.commits.isEmpty, "Automatic teardown cannot commit through the changed context")
            XCTAssertEqual(coordinator.parent.text, "0", "Cancellation does not publish the obsolete pending native draft")
            let ended = expectation(for: NSPredicate { _, _ in !coordinator.parent.isFocused }, evaluatedWith: nil)
            await fulfillment(of: [ended], timeout: 3)
            XCTAssertTrue(state.commits.isEmpty)
            XCTAssertEqual(state.value, 0)
        }
    }

    private struct NativeEndZeroResetHost: View {
        @ObservedObject var state: State
        var body: some View {
            StudioBarField(label: "X", unit: "°", value: state.value,
                           digits: 0...1, minimum: -360, limit: 360, width: 64,
                           identifier: "bar.commit.x", resetToken: state.resetToken) { value in
                state.commits.append(value)
                // The real relative controls reuse one zero-valued field and
                // explicitly reset it. Exercise a synchronous reset as well.
                state.value = 0
                state.resetToken += 1
            }
            .frame(width: 360, height: 80)
        }
    }

    func testNativeEndKeepsSynchronousSameContextZeroResetAndNextEdit() async throws {
        let state = State(), host = try Host(state: state)
        defer { host.close() }
        host.window.rootViewController = UIHostingController(rootView: NativeEndZeroResetHost(state: state))
        for count in 1...2 {
            let (field, coordinator) = try await focus(host)
            field.text = "20"
            XCTAssertTrue(StudioNumericField.finishCompactEditing())
            XCTAssertEqual(state.commits, Array(repeating: 20, count: count))
            XCTAssertEqual(state.resetToken, count)
            XCTAssertFalse(coordinator.parent.isFocused)
            let reset = expectation(for: NSPredicate { _, _ in
                field.text == "0" && coordinator.parent.text == "0"
            }, evaluatedWith: nil)
            await fulfillment(of: [reset], timeout: 3)
        }
    }
}

@MainActor extension StudioNumericSynchronizationTests {
    /// Esc on a hardware keyboard puts back the value the field had when
    /// editing began, whatever was typed since, and ends editing.
    func testEscapeRestoresTheValueFromWhenEditingBegan() {
        var text = "0.42"
        let source = StudioNumericField(text: Binding(get: { text }, set: { text = $0 }),
                                        title: "Outer wall", identifier: "escape.value", isFocused: .constant(true))
        let coordinator = source.makeCoordinator()
        let field = StudioNumericField.NumericTextField()
        field.delegate = coordinator; coordinator.field = field
        defer { StudioNumericField.dismantleUIView(field, coordinator: coordinator) }
        XCTAssertFalse(coordinator.cancelEditing(), "Nothing to restore before editing begins")

        coordinator.receiveModelText(text, context: "escape.value:", in: field)
        coordinator.textFieldDidBeginEditing(field)
        field.text = "0.6"; text = "0.6"   // typed, and already written through the binding
        XCTAssertTrue(coordinator.cancelEditing())
        XCTAssertEqual(text, "0.42")
        XCTAssertEqual(field.text, "0.42")

        // A later edit starts from the value shown then, not from the first one.
        text = "0.5"; field.text = "0.5"
        coordinator.textFieldDidBeginEditing(field)
        field.text = "9"; text = "9"
        XCTAssertTrue(coordinator.cancelEditing())
        XCTAssertEqual(text, "0.5")
    }

    func testChangedContextCancelsOldNativeEndCallbackWithoutLeakingText() {
        var oldText = "2", newText = "7"
        var oldCommits: [String] = [], newCommits: [String] = []
        let old = StudioNumericField(text: Binding(get: { oldText }, set: { oldText = $0 }),
                                     title: "X", identifier: "end.context", contextIdentity: "old",
                                     compactFontSize: 15, isFocused: .constant(false),
                                     onEditingEnded: { oldCommits.append($0) })
        let coordinator = old.makeCoordinator()
        let field = StudioNumericField.NumericTextField()
        field.delegate = coordinator; coordinator.field = field
        defer { StudioNumericField.dismantleUIView(field, coordinator: coordinator) }
        coordinator.receiveModelText(oldText, context: "end.context:old", in: field)
        coordinator.textFieldDidBeginEditing(field)
        field.text = "20"

        coordinator.parent = StudioNumericField(text: Binding(get: { newText }, set: { newText = $0 }),
                                               title: "X", identifier: "end.context", contextIdentity: "new",
                                               compactFontSize: 15, isFocused: .constant(false),
                                               onEditingEnded: { newCommits.append($0) })
        coordinator.receiveModelText(newText, context: "end.context:new", in: field)
        coordinator.textFieldDidEndEditing(field)
        XCTAssertEqual(oldText, "2"); XCTAssertEqual(newText, "7")
        XCTAssertTrue(oldCommits.isEmpty); XCTAssertTrue(newCommits.isEmpty)

        coordinator.textFieldDidBeginEditing(field)
        field.text = "9"
        coordinator.textFieldDidEndEditing(field)
        coordinator.textFieldDidEndEditing(field) // Repeated end notification is not a second commit.
        XCTAssertEqual(newText, "9")
        XCTAssertEqual(newCommits, ["9"])
        XCTAssertTrue(oldCommits.isEmpty)
    }
}

// Ordinary-text end boundaries use the production UIKit field and coordinator.
// These fixtures open the native-text/binding gap deterministically; they do not
// claim that the historical missing final character had this exact OS cause.
@MainActor extension StudioNumericSynchronizationTests {
    private enum PlainTextEndBoundary { case returnKey, directBlur, accessory }

    private func assertPlainTextFinalNativePublication(_ boundary: PlainTextEndBoundary) async throws {
        let expected = "Capture PLA draft"
        let example = boundary == .accessory ? "For example, eSUN PLA+" : nil
        let accessoryID = boundary == .accessory ? "numeric.sync.plain.done" : nil
        let host = try HostedField(state: EditState("Capture PLA draf"), numeric: false,
                                   plainPlaceholder: example, plainDoneAccessoryIdentifier: accessoryID)
        defer { host.close() }
        let field = try await ready(host)
        let coordinator = try XCTUnwrap(field.delegate as? StudioTextField.Coordinator)
        XCTAssertNil(coordinator.parent.numericDisplaySize, "Exercise ordinary text, not the pre-existing numeric display flush")
        XCTAssertEqual(field.placeholder, example ?? host.state.title)
        XCTAssertEqual(field.accessibilityLabel, host.state.title)
        XCTAssertEqual(field.accessibilityIdentifier, host.state.identifier)
        XCTAssertEqual(field.font?.pointSize, UIFont.preferredFont(forTextStyle: .subheadline).pointSize)
        XCTAssertTrue(field.adjustsFontForContentSizeCategory)
        XCTAssertGreaterThanOrEqual(field.intrinsicContentSize.height, 44)
        XCTAssertEqual(field.keyboardType, .default)
        XCTAssertNil(field.inputView)
        XCTAssertEqual(field.inlinePredictionType, .no)

        var textAtBlur: [String] = []
        let observation = host.state.$focused.dropFirst().sink { focused in
            if !focused { textAtBlur.append(host.state.value) }
        }
        defer { observation.cancel() }

        field.text = expected // Deliberately no editingChanged notification yet.
        XCTAssertEqual(host.state.value, "Capture PLA draf")
        XCTAssertEqual(host.state.bindingPublications, 0)
        host.state.renderRevision += 1
        let title = host.state.title
        let rendered = expectation(for: NSPredicate { _, _ in field.accessibilityLabel == title }, evaluatedWith: nil)
        await fulfillment(of: [rendered], timeout: 3)
        XCTAssertTrue(host.field === field)
        XCTAssertEqual(field.text, expected, "An unrelated render cannot erase the pending native suffix")
        XCTAssertEqual(field.placeholder, example ?? title)
        XCTAssertEqual(host.state.bindingPublications, 0)

        switch boundary {
        case .returnKey:
            XCTAssertTrue(coordinator.textFieldShouldReturn(field))
        case .directBlur:
            XCTAssertTrue(field.resignFirstResponder(), "Use UIKit's real didEndEditing callback")
        case .accessory:
            let toolbar = try XCTUnwrap(field.inputAccessoryView as? UIToolbar)
            let done = try XCTUnwrap(toolbar.items?.first { $0.accessibilityIdentifier == accessoryID })
            let action = try XCTUnwrap(done.action)
            XCTAssertTrue(UIApplication.shared.sendAction(action, to: done.target, from: done, for: nil),
                          "Exercise the actual accessory target/action wiring")
        }
        XCTAssertEqual(host.state.value, expected, "The end boundary synchronously publishes the native text")
        let ended = expectation(for: NSPredicate { _, _ in !field.isFirstResponder && !host.state.focused }, evaluatedWith: nil)
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertEqual(textAtBlur, [expected], "The focus owner sees the complete name when editing ends")
        XCTAssertEqual(host.state.bindingPublications, 1)

        // UIKit may notify editingChanged and didEnd after Return/accessory Done.
        field.sendActions(for: .editingChanged)
        coordinator.textFieldDidEndEditing(field)
        XCTAssertEqual(host.state.value, expected)
        XCTAssertEqual(host.state.bindingPublications, 1, "Unchanged final text publishes once for a synchronous binding")
    }

    func testPlainReturnPublishesPendingNativeSuffixBeforeFocusLoss() async throws {
        try await assertPlainTextFinalNativePublication(.returnKey)
    }

    func testPlainNativeBlurPublishesPendingNativeSuffixBeforeFocusLoss() async throws {
        try await assertPlainTextFinalNativePublication(.directBlur)
    }

    func testPlainAccessoryPublishesPendingNativeSuffixAndPreservesExamplePlaceholder() async throws {
        try await assertPlainTextFinalNativePublication(.accessory)
    }

    func testPlainEndAfterContextRenderDoesNotPublishOldPendingOrMarkedText() async throws {
        for marked in [false, true] {
            let state = EditState("PLA")
            state.values[1] = "PETG"
            state.usesSharedIdentifier = true
            let host = try HostedField(state: state, numeric: false)
            defer { host.close() }
            let field = try await ready(host)
            let coordinator = try XCTUnwrap(field.delegate as? StudioTextField.Coordinator)
            if marked {
                field.selectAll(nil)
                field.setMarkedText("Old material draft", selectedRange: NSRange(location: 18, length: 0))
                _ = try XCTUnwrap(field.markedTextRange)
            } else {
                field.text = "Old material draft"
            }
            let preservedValues = state.values // A real marked edit may publish to its old context.
            state.slot = 1
            await renderUnrelatedUpdate(host, field: field)
            XCTAssertNil(field.markedTextRange)
            XCTAssertEqual(field.text, "PETG")
            XCTAssertEqual(state.values, preservedValues)
            let publications = state.bindingPublications

            XCTAssertTrue(coordinator.textFieldShouldReturn(field))
            coordinator.finishEditing()
            coordinator.textFieldDidEndEditing(field)
            field.sendActions(for: .editingChanged)
            XCTAssertEqual(state.values, preservedValues)
            XCTAssertEqual(state.bindingPublications, publications,
                           "End callbacks after a context render cannot revive the old pending draft")
        }
    }

    func testPlainDismantleRejectsEveryLateEndBoundary() async throws {
        let host = try HostedField(state: EditState("PLA"), numeric: false)
        defer { host.close() }
        let field = try await ready(host)
        let coordinator = try XCTUnwrap(field.delegate as? StudioTextField.Coordinator)
        field.text = "Obsolete draft"
        StudioTextField.dismantleUIView(field, coordinator: coordinator)
        coordinator.textFieldDidEndEditing(field)
        XCTAssertTrue(coordinator.textFieldShouldReturn(field))
        coordinator.finishEditing()
        field.sendActions(for: .editingChanged)
        let callbacks = expectation(description: "Inactive queued focus callbacks drain")
        DispatchQueue.main.async { DispatchQueue.main.async { callbacks.fulfill() } }
        await fulfillment(of: [callbacks], timeout: 3)
        XCTAssertEqual(host.state.value, "PLA")
        XCTAssertEqual(host.state.bindingPublications, 0)
        XCTAssertTrue(host.state.focused, "The inactive coordinator cannot publish a delayed focus update")
        XCTAssertNil(field.delegate)
        XCTAssertNil(coordinator.field)
    }

    func testActualSettingsPlainEndRemainsBoundToMaterialBeforeTransitionRenders() async throws {
        try await checkSettingsMaterialTransition(key: "filament_type", edit: "PLA-CF", endPlainEditing: true)
    }
}

@MainActor extension StudioNumericSynchronizationTests {
    func testApplicationResignActionSynchronouslyFlushesNameInPresentedFilamentSheet() async throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent("filament-name-modal-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        // Unstarted model: this hosts only the actual name form. No engine,
        // controller, device, library creation or Create callback is invoked.
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let presenter = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        let sheet = UIHostingController(rootView: StudioNewFilamentSheet(
            model: model, printer: "Test printer", process: "Test process", presets: [], close: {},
            created: { _ in XCTFail("The hosted boundary test cannot create a preset") }))
        sheet.modalPresentationStyle = .formSheet
        presenter.present(sheet, animated: false)
        defer {
            window.endEditing(true)
            presenter.dismiss(animated: false)
            window.isHidden = true; window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        func fields(_ view: UIView) -> [UITextField] {
            (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        func currentName() -> UITextField? {
            fields(window).first { $0.accessibilityIdentifier == "filament.create.name" }
        }
        let shown = expectation(for: NSPredicate { _, _ in
            currentName()?.window === window && presenter.presentedViewController === sheet
        }, evaluatedWith: nil)
        await fulfillment(of: [shown], timeout: 3)
        let field = try XCTUnwrap(currentName())
        let coordinator = try XCTUnwrap(field.delegate as? StudioTextField.Coordinator)
        XCTAssertEqual(field.accessibilityLabel, "Filament name")
        XCTAssertEqual(field.placeholder, "For example, eSUN PLA+")
        XCTAssertTrue(field.becomeFirstResponder())
        let focused = expectation(for: NSPredicate { _, _ in
            field.isFirstResponder && coordinator.parent.isFocused
        }, evaluatedWith: nil)
        await fulfillment(of: [focused], timeout: 3)
        field.text = "Capture PLA draf"
        field.sendActions(for: .editingChanged)
        field.text = "Capture PLA draft" // Final native character has not published yet.
        XCTAssertEqual(coordinator.parent.text, "Capture PLA draf")

        XCTAssertTrue(UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                     to: nil, from: nil, for: nil),
                      "The standard responder-chain action reaches the active field in this modal")
        // No await: Create's next statement must see the completed State binding.
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertEqual(coordinator.parent.text, "Capture PLA draft")
        let capturedName = coordinator.parent.text
        let ended = expectation(for: NSPredicate { _, _ in !coordinator.parent.isFocused }, evaluatedWith: nil)
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertEqual(capturedName, "Capture PLA draft")
        // Repeating the action with no active name editor must not damage data.
        _ = UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                            to: nil, from: nil, for: nil)
        XCTAssertEqual(coordinator.parent.text, capturedName)
        XCTAssertEqual(field.text, capturedName)
    }
}

/// Uses the real local core schema, production settings panel, UIKit fields
/// and StudioSettingsDraft. No surrogate menu state or unit-selection model.
@MainActor final class StudioNumericUnitMenuControlTests: XCTestCase {
    func testActualNullableSpeedHasNoModeMenuAndNativeEditingPreservesNilUntilTyped() async throws {
        try await withActualControl(key: "initial_layer_speed", raw: "nil") { draft, field, menu, definition in
            XCTAssertTrue(definition.nullable)
            XCTAssertEqual(definition.unit, "mm/s")
            XCTAssertNil(menu, "An ordinary nullable speed paints a passive unit without a mode chevron")
            XCTAssertEqual(field.text, "N/A")
            XCTAssertEqual(draft.indexedValue(for: definition.key, index: 0), "nil")
            XCTAssertTrue(field.resignFirstResponder())
            XCTAssertEqual(draft.indexedValue(for: definition.key, index: 0), "nil",
                           "Focus and dismissal cannot manufacture zero")
            XCTAssertTrue(field.becomeFirstResponder())
            field.text = "125"; field.sendActions(for: .editingChanged)
            XCTAssertEqual(draft.indexedValue(for: definition.key, index: 0), "125",
                           "The actual native field replaces N/A directly")
        }
    }

    func testActualPercentSpeedMenuHasTwoRealModesAndNativeEditKeepsRawPercentSuffix() async throws {
        try await withActualControl(key: "small_perimeter_speed", raw: "25%") { draft, field, menu, definition in
            XCTAssertEqual(definition.indexedElementDefinition(at: 0)?.type, "float_or_percent")
            XCTAssertEqual(definition.unit, "mm/s or %", "Bind this test to the pinned real speed schema")
            let button = try XCTUnwrap(menu)
            let menu = try XCTUnwrap(button.menu)
            @MainActor func leaves(_ elements: [UIMenuElement]) -> [UIAction] {
                elements.flatMap { element -> [UIAction] in
                    if let action = element as? UIAction { return [action] }
                    if let group = element as? UIMenu { return leaves(group.children) }
                    return []
                }
            }
            let actions = leaves(menu.children)
            let modeID = try XCTUnwrap(button.accessibilityIdentifier)
            XCTAssertEqual(actions.map { $0.identifier.rawValue }, [modeID + ".absolute", modeID + ".percent"])
            XCTAssertEqual(actions.map(\.title), ["mm/s", "%"])
            XCTAssertEqual(actions.map(\.state), [.off, .on])
            XCTAssertTrue(actions.allSatisfy { !$0.attributes.contains(.disabled) })
            XCTAssertEqual(field.text, "25", "The native editor omits the displayed unit suffix")
            field.text = "37"; field.sendActions(for: .editingChanged)
            XCTAssertEqual(draft.indexedValue(for: definition.key, index: 0), "37%")
            XCTAssertEqual(draft.changedValues[definition.key]?.split(separator: ",").first.map(String.init), "37%",
                           "The real settings serializer retains the percent mode for the edited slot")
        }
    }

    func testActualNilFloatOrPercentMenuDoesNotOfferSentinelActionsOrInventANumber() async throws {
        try await withActualControl(key: "small_perimeter_speed", raw: "nil") { draft, field, menu, definition in
            let button = try XCTUnwrap(menu)
            @MainActor func leaves(_ elements: [UIMenuElement]) -> [UIAction] {
                elements.flatMap { element -> [UIAction] in
                    if let action = element as? UIAction { return [action] }
                    if let group = element as? UIMenu { return leaves(group.children) }
                    return []
                }
            }
            let actions = leaves(try XCTUnwrap(button.menu).children)
            XCTAssertEqual(actions.map(\.title), ["mm/s", "%"])
            XCTAssertTrue(actions.allSatisfy { $0.attributes.contains(.disabled) })
            XCTAssertEqual(field.text, "N/A")
            XCTAssertTrue(field.resignFirstResponder())
            XCTAssertEqual(draft.indexedValue(for: definition.key, index: 0), "nil")
        }
    }

    private func withActualControl(key: String, raw: String,
        inspect: (StudioSettingsDraft, UITextField, UIButton?, StudioSettingDefinition) throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("numeric-unit-control-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertNil(model.error)
        let definition = try XCTUnwrap(model.settingDefinitions.first { $0.key == key })
        let draft = StudioSettingsDraft()
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        draft.setIndexedValue(raw, for: key, index: 0)
        XCTAssertEqual(draft.indexedValue(for: key, index: 0), raw)
        let presentation = StudioSettingsPresentation()
        presentation.begin(scope: .process); presentation.advanced = true; presentation.search = key
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            StudioSettingsPanel(model: model, draft: draft, presentation: presentation, close: {})
                .frame(width: 760, height: 850))
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true); window.isHidden = true
            window.rootViewController = nil; previous?.makeKeyAndVisible()
        }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        func currentField() -> UITextField? {
            descendants(window).compactMap { $0 as? UITextField }.first {
                $0.accessibilityIdentifier == "settings." + key || $0.accessibilityIdentifier == "settings." + key + ".0"
            }
        }
        let ready = expectation(for: NSPredicate { _, _ in currentField()?.window != nil }, evaluatedWith: nil)
        await fulfillment(of: [ready], timeout: 5)
        let field = try XCTUnwrap(currentField())
        XCTAssertTrue(field.becomeFirstResponder())
        let focused = expectation(for: NSPredicate { _, _ in field.isFirstResponder }, evaluatedWith: nil)
        await fulfillment(of: [focused], timeout: 3)
        let modeID = "settings.mode." + String(try XCTUnwrap(field.accessibilityIdentifier).dropFirst("settings.".count))
        let menu = descendants(window).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == modeID }
        try inspect(draft, field, menu, definition)
    }
}
