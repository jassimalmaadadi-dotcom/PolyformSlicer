import Combine
import GameController
import UIKit
import SwiftUI
import XCTest
@testable import Studio

@MainActor final class StudioKeyboardPresenceTests: XCTestCase {
    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    @MainActor private final class MountFocus: ObservableObject { @Published var index = -1 }
    /// Each mounted row owns the observation used to construct its binding.
    /// Read the live observed owner as production's focus binding does;
    /// ordinary production labels stay unchanged during focus handoff.
    private struct MountField: View {
        @ObservedObject var focus: MountFocus
        let presence: StudioKeyboardPresence
        let index: Int
        var body: some View {
            return StudioNumericField(text: .constant("0.18"), title: "Mounted value", identifier: "mount-field-\(index)",
                compactFontSize: index == 8 ? 17 : nil, keyboardPresence: presence,
                isFocused: Binding(get: { focus.index == index }, set: { value in
                    if value { focus.index = index }
                    else if focus.index == index { focus.index = -1 }
                }))
                .frame(width: 120, height: 44)
        }
    }
    private struct MountFields: View {
        @ObservedObject var focus: MountFocus
        let presence: StudioKeyboardPresence
        var body: some View {
            VStack(spacing: 0) {
                ForEach(0..<9) { index in MountField(focus: focus, presence: presence, index: index) }
            }
        }
    }
    @MainActor private final class NativeFocusHistory {
        var events: [String] = []
        func record(_ event: String) { if events.count == 24 { events.removeFirst() }; events.append(event) }
    }

    func testUnfocusedRowsQueueNoFocusWorkAndOnlyFocusedFloatingEditorObservesKeyboard() async throws {
        try await verifyFloatingToCompactHandoff(heldSnapshots: false)
    }
    func testHeldResponderSnapshotsTransferFloatingPadFocusToCompactInput() async throws {
        try await verifyFloatingToCompactHandoff(heldSnapshots: true)
    }
    private func verifyFloatingToCompactHandoff(heldSnapshots: Bool) async throws {
        let center = NotificationCenter(), presence = StudioKeyboardPresence(readConnection: { false }, notifications: center)
        let focus = MountFocus()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first(where: \.isKeyWindow), window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: MountFields(focus: focus, presence: presence))
        window.rootViewController = controller; window.makeKeyAndVisible(); controller.view.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        func fields() -> [UITextField] { descendants(window).compactMap { $0 as? UITextField }.filter { $0.accessibilityIdentifier?.hasPrefix("mount-field-") == true } }
        func coordinators() -> [StudioNumericField.Coordinator] { fields().compactMap { $0.delegate as? StudioNumericField.Coordinator } }
        func keypadVisible() -> Bool { descendants(window).contains { $0.accessibilityIdentifier == "numeric.keypad" } }
        let history = NativeFocusHistory()
        var observations: [AnyCancellable] = []
        for (name, tag) in [(UITextField.textDidBeginEditingNotification, "begin"), (UITextField.textDidEndEditingNotification, "end")] {
            observations.append(NotificationCenter.default.publisher(for: name).sink { notification in
                guard let field = notification.object as? UITextField,
                      let id = field.accessibilityIdentifier, id.hasPrefix("mount-field-") else { return }
                history.record(tag + ":" + id)
            })
        }
        defer { observations.forEach { $0.cancel() } }
        func diagnostic() -> String {
            let values = fields().sorted { ($0.accessibilityIdentifier ?? "") < ($1.accessibilityIdentifier ?? "") }.map { field in
                let coordinator = field.delegate as? StudioNumericField.Coordinator
                return "\(field.accessibilityIdentifier ?? "?"){first=\(field.isFirstResponder),requested=\(coordinator?.parent.isFocused.description ?? "nil"),label=\(field.accessibilityLabel ?? "nil"),attached=\(field.window === window),hidden=\(field.isHidden),enabled=\(field.isEnabled),observe=\(coordinator?.observesKeyboardConnection.description ?? "nil"),dispatch=\(coordinator?.focusDispatchCount ?? -1),revision=\(coordinator?.focusRevision ?? -1)}"
            }
            let pads = descendants(window).filter { $0.accessibilityIdentifier == "numeric.keypad" }
            return "owner=\(focus.index),window(key=\(window.isKeyWindow),hidden=\(window.isHidden),scene=\(scene.activationState.rawValue)),pads=\(pads.count),keyboard=\(presence.isConnected),events=\(history.events); " + values.joined(separator: "; ")
        }
        func check(_ condition: Bool, _ message: String) {
            if !condition {
                let info = diagnostic()
                print("NUMERIC FOCUS FAILURE: \(message): \(info)")
                let attachment = XCTAttachment(string: info); attachment.name = "NumericFocus-" + message
                attachment.lifetime = .keepAlways; add(attachment)
            }
            XCTAssertTrue(condition, message)
        }
        func wait(_ condition: () -> Bool) async throws -> Bool {
            for _ in 0..<200 { if condition() { return true }; try await Task.sleep(for: .milliseconds(10)) }
            return condition()
        }
        let mounted = try await wait { fields().count == 9 }; check(mounted, "all rows mounted")
        check(coordinators().count == 9, "all coordinators mounted")
        check(coordinators().allSatisfy { !$0.observesKeyboardConnection && $0.focusDispatchCount == 0 }, "idle rows create no observation or dispatch")
        let pendingField = try XCTUnwrap(fields().first { $0.accessibilityIdentifier == "mount-field-5" })
        let pending = try XCTUnwrap(pendingField.delegate as? StudioNumericField.Coordinator)
        pending.receiveFocusSnapshot(true); pending.receiveFocusSnapshot(false)
        try await Task.sleep(for: .milliseconds(30))
        check(!pendingField.isFirstResponder, "false snapshot cancels queued true")
        check(pending.focusDispatchCount == 1, "only real focus transition queued")

        focus.index = 2
        let focused = try await wait { fields().contains { $0.accessibilityIdentifier == "mount-field-2" && $0.isFirstResponder } && keypadVisible() }
        check(focused, "floating focus"); check(coordinators().filter(\.observesKeyboardConnection).count == 1, "one keyboard observer")
        center.post(name: .GCKeyboardDidConnect, object: nil)
        let connected = try await wait { presence.isConnected && !keypadVisible() }; check(connected, "keyboard connection")
        check(fields().contains { $0.accessibilityIdentifier == "mount-field-2" && $0.isFirstResponder && $0.text == "0.18" }, "connected focus and text")
        center.post(name: .GCKeyboardDidDisconnect, object: nil)
        let disconnected = try await wait { !presence.isConnected && keypadVisible() }; check(disconnected, "keyboard disconnect")
        check(coordinators().filter(\.observesKeyboardConnection).count == 1, "focused observer retained")

        focus.index = 8
        if heldSnapshots {
            // Both requests enter the actual coordinator on one main-actor
            // turn. Its real queued responder operations cannot run until the
            // next suspension; no fake delegate callback or forced focus.
            let old = try XCTUnwrap(fields().first { $0.accessibilityIdentifier == "mount-field-2" }?.delegate as? StudioNumericField.Coordinator)
            let next = try XCTUnwrap(fields().first { $0.accessibilityIdentifier == "mount-field-8" }?.delegate as? StudioNumericField.Coordinator)
            old.receiveFocusSnapshot(false); next.receiveFocusSnapshot(true)
            check(fields().contains { $0.accessibilityIdentifier == "mount-field-2" && $0.isFirstResponder }, "old responder held")
            check(!fields().contains { $0.accessibilityIdentifier == "mount-field-8" && $0.isFirstResponder }, "new responder held")
        }
        let compact = try await wait { fields().contains { $0.accessibilityIdentifier == "mount-field-8" && $0.isFirstResponder } && !keypadVisible() }
        check(compact, "compact handoff"); check(focus.index == 8, "compact focus owner")
        check(coordinators().allSatisfy { !$0.observesKeyboardConnection }, "compact field has no observer")
        focus.index = -1
        let blurred = try await wait { fields().allSatisfy { !$0.isFirstResponder } }; check(blurred, "final blur")
        center.post(name: .GCKeyboardDidConnect, object: nil); center.post(name: .GCKeyboardDidDisconnect, object: nil)
        try await Task.sleep(for: .milliseconds(30))
        check(!keypadVisible(), "keypad hidden after blur"); check(coordinators().allSatisfy { !$0.observesKeyboardConnection }, "observers removed after blur")
        check(fields().allSatisfy { $0.text == "0.18" }, "editing text preserved")
        // Stay on one main-actor turn: UIKit actually calls didBegin and queues
        // publication; the explicit blur wins before that callback can run.
        let compactField = try XCTUnwrap(fields().first { $0.accessibilityIdentifier == "mount-field-8" })
        focus.index = 8
        let began = compactField.becomeFirstResponder()
        check(began && compactField.isFirstResponder, "actual immediate compact begin")
        focus.index = -1
        let immediateBlur = try await wait { focus.index == -1 && fields().allSatisfy { !$0.isFirstResponder } }
        check(immediateBlur, "held begin cannot resurrect explicit blur")
        // A genuine native tap from no focused binding still publishes focus.
        let native = try XCTUnwrap(fields().first { $0.accessibilityIdentifier == "mount-field-2" })
        check(native.becomeFirstResponder(), "native begin from nil")
        let nativePublished = try await wait { focus.index == 2 && native.isFirstResponder && keypadVisible() }
        check(nativePublished, "native focus publishes from nil")
        check(native.resignFirstResponder(), "native end from focused field")
        let nativeBlur = try await wait { focus.index == -1 && fields().allSatisfy { !$0.isFirstResponder } }
        check(nativeBlur, "native focus blurs")
    }
    #endif

    func testFocusedNumericFieldRestoresPadAfterKeyboardDisconnects() async throws {
        let center = NotificationCenter()
        let presence = StudioKeyboardPresence(readConnection: { false }, notifications: center)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            StudioNumericField(text: .constant("0.18"), title: "Layer height", identifier: "keyboard-restoration-field",
                               keyboardPresence: presence, isFocused: .constant(true))
                .frame(width: 100, height: 44))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previousWindow?.makeKeyAndVisible() }

        func descendants(_ view: UIView) -> [UIView] {
            [view] + view.subviews.flatMap(descendants)
        }
        func keypadVisible() -> Bool { descendants(window).contains { $0.accessibilityIdentifier == "numeric.keypad" } }
        let initialPad = expectation(for: NSPredicate { _, _ in keypadVisible() }, evaluatedWith: nil)
        await fulfillment(of: [initialPad], timeout: 3)
        let field = try XCTUnwrap(descendants(window).compactMap { $0 as? UITextField }.first)
        XCTAssertTrue(field.isFirstResponder)
        field.selectAll(nil)

        center.post(name: .GCKeyboardDidConnect, object: nil)
        let hidden = expectation(for: NSPredicate { _, _ in !keypadVisible() }, evaluatedWith: nil)
        await fulfillment(of: [hidden], timeout: 3)
        XCTAssertTrue(field.isFirstResponder, "Attaching a keyboard must preserve input focus")
        XCTAssertEqual(field.text, "0.18")

        center.post(name: .GCKeyboardDidDisconnect, object: nil)
        let restored = expectation(for: NSPredicate { _, _ in keypadVisible() }, evaluatedWith: nil)
        await fulfillment(of: [restored], timeout: 3)
        XCTAssertTrue(field.isFirstResponder, "Detaching a keyboard must not require another tap")
        XCTAssertEqual(field.text, "0.18")
        let selection = try XCTUnwrap(field.selectedTextRange)
        XCTAssertEqual(field.offset(from: selection.start, to: selection.end), 4,
                       "Switching input hardware preserves the current text selection")
    }

    func testSidebarToggleTargetsOnlyActualKeyWindowEditor() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene), controller = UIViewController()
        let other = UIWindow(windowScene: scene), otherController = UIViewController()
        window.rootViewController = controller; other.rootViewController = otherController
        let canvas = StudioViewportHost(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let field = UITextField(frame: CGRect(x: 0, y: 120, width: 100, height: 44))
        let otherField = UITextField(frame: CGRect(x: 0, y: 0, width: 100, height: 44))
        controller.view.addSubview(canvas); controller.view.addSubview(field); otherController.view.addSubview(otherField)
        other.isHidden = false; window.makeKeyAndVisible(); controller.view.layoutIfNeeded()
        let shared = StudioTextEditingMonitor.shared, local = StudioTextEditingMonitor()
        let staleEditor = NSObject(); shared.changed(ObjectIdentifier(staleEditor), begins: true)
        defer {
            shared.changed(ObjectIdentifier(staleEditor), begins: false)
            window.isHidden = true; other.isHidden = true
            window.rootViewController = nil; other.rootViewController = nil; previous?.makeKeyAndVisible()
        }
        XCTAssertTrue(shared.isEditing, "Fixture must reproduce stale global editing evidence")
        XCTAssertTrue(canvas.becomeFirstResponder()); XCTAssertTrue(canvas.isFirstResponder)
        StudioView.dismissSidebarEditorIfNeeded(in: [other, window])
        XCTAssertTrue(canvas.isFirstResponder, "Unrelated editor notifications must not resign the canvas")
        XCTAssertFalse(other.isKeyWindow)
        XCTAssertTrue(field.becomeFirstResponder()); XCTAssertTrue(local.isEditing)
        StudioView.dismissSidebarEditorIfNeeded(in: [other, window])
        XCTAssertFalse(field.isFirstResponder, "The actual key-window editor must still dismiss")
        XCTAssertFalse(local.isEditing, "The local monitor must observe this editor ending")
        XCTAssertTrue(shared.isEditing, "Unrelated stale editor evidence is not used as the responder")
    }

    func testKeyboardAlreadyConnectedAtLaunchIsDetected() {
        let presence = StudioKeyboardPresence(readConnection: { true }, notifications: NotificationCenter())
        XCTAssertTrue(presence.isConnected)
    }

    func testAccessoryConnectAndDisconnectUpdatePresentation() async {
        let center = NotificationCenter()
        let presence = StudioKeyboardPresence(readConnection: { false }, notifications: center)
        XCTAssertFalse(presence.isConnected)
        let connected = expectation(description: "Connected keyboard suppresses touch pad")
        var observation = presence.$isConnected.dropFirst().sink { if $0 { connected.fulfill() } }
        center.post(name: .GCKeyboardDidConnect, object: nil)
        await fulfillment(of: [connected], timeout: 2)
        observation.cancel()
        let disconnected = expectation(description: "Disconnect restores touch input availability")
        observation = presence.$isConnected.dropFirst().sink { if !$0 { disconnected.fulfill() } }
        center.post(name: .GCKeyboardDidDisconnect, object: nil)
        await fulfillment(of: [disconnected], timeout: 2)
        observation.cancel()
        XCTAssertFalse(presence.isConnected)
    }

    func testHardwareKeyEventSuppressesPadBeforeConnectionNotification() {
        let presence = StudioKeyboardPresence(readConnection: { false }, notifications: NotificationCenter())
        presence.hardwareKeyPressed()
        XCTAssertTrue(presence.isConnected)
        presence.refresh()
        XCTAssertFalse(presence.isConnected, "Returning to a disconnected device restores touch presentation")
    }

    func testForegroundRefreshRechecksTheDevice() async {
        let center = NotificationCenter()
        var connected = true
        let presence = StudioKeyboardPresence(readConnection: { connected }, notifications: center)
        let refreshed = expectation(description: "Foreground refresh sees detached accessory")
        let observation = presence.$isConnected.dropFirst().sink { if !$0 { refreshed.fulfill() } }
        connected = false
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await fulfillment(of: [refreshed], timeout: 2)
        observation.cancel()
    }

    func testSimulatorPolicyOverrideRequiresAnIsolatedTestSession() {
        XCTAssertNil(StudioKeyboardPresence.simulatorOverride(environment: ["STUDIO_UI_TEST_KEYBOARD": "connected"]))
        XCTAssertNil(StudioKeyboardPresence.simulatorOverride(environment: ["STUDIO_UI_TEST_KEYBOARD": "connected", "STUDIO_UI_TEST_SESSION": "invalid"]))
        #if targetEnvironment(simulator)
        XCTAssertEqual(StudioKeyboardPresence.simulatorOverride(environment: ["STUDIO_UI_TEST_KEYBOARD": "connected", "STUDIO_UI_TEST_SESSION": UUID().uuidString]), true)
        XCTAssertEqual(StudioKeyboardPresence.simulatorOverride(environment: ["STUDIO_UI_TEST_KEYBOARD": "disconnected", "STUDIO_UI_TEST_SESSION": UUID().uuidString]), false)
        #endif
        let touch = StudioKeyboardPresence(readConnection: { true }, notifications: NotificationCenter(), testOverride: false)
        touch.hardwareKeyPressed()
        touch.refresh()
        XCTAssertFalse(touch.isConnected, "Synthetic UI-test keystrokes must not change an explicitly simulated touch-only device")
    }
}
