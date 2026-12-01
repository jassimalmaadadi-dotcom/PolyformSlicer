import SwiftUI
import UIKit

/// Temporary focus diagnostics for isolated simulator UI-test sessions only.
/// Payloads contain control identities and focus state, never entered text.
private enum StudioTextFocusTrace {
    static let url: URL? = {
        #if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["STUDIO_UI_TEST_FOCUS_TRACE"] == "1",
              let session = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"],
              UUID(uuidString: session) != nil,
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let directory = caches.appendingPathComponent("StudioUITests", isDirectory: true)
            .appendingPathComponent(session, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("input-focus.jsonl")
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else { return nil }
            }
            return url
        } catch { return nil }
        #else
        return nil
        #endif
    }()
    private static let queue = DispatchQueue(label: "org.polyform.Studio.text-focus-trace")

    static func append(_ record: [String: Any]) {
        guard let url, var data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        let payload = data
        queue.async {
            guard let file = try? FileHandle(forWritingTo: url) else { return }
            defer { try? file.close() }
            do {
                try file.seekToEnd()
                try file.write(contentsOf: payload)
            } catch { }
        }
    }
}

/// Ordinary text editing uses UIKit's keyboard and selection behavior. The
/// surrounding settings session owns focus, just as it does for numeric fields.
struct StudioTextField: UIViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    @Binding var text: String
    let title: String
    let identifier: String
    var contextIdentity = ""
    /// Keep an example hint separate from the control's spoken label.
    var placeholderOverride: String? = nil
    /// An opt-in large numeric display. The parent supplies its scaled token size.
    var numericDisplaySize: CGFloat? = nil
    /// Opt-in body token already scaled by the owning SwiftUI view.
    var bodyDisplaySize: CGFloat? = nil
    var doneAccessoryIdentifier: String? = nil
    @Binding var isFocused: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        let field = PlainTextField()
        field.delegate = context.coordinator
        // Calm: entered values in the value colour; a neutral caret.
        field.textColor = StudioColor.uiColor(.textValue)
        field.tintColor = StudioColor.uiColor(.textPrimary)
        field.textAlignment = .left
        field.font = UIFont.preferredFont(forTextStyle: .subheadline)
        field.adjustsFontForContentSizeCategory = true
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.autocapitalizationType = .none
        field.smartQuotesType = .no
        field.smartDashesType = .no
        // Settings values aren't prose: no inline predictions, Writing Tools or
        // math completion. Their animated suggestions over the field never
        // settled while a value was typed, so the app never went idle.
        field.inlinePredictionType = .no
        field.mathExpressionCompletionType = .no
        field.writingToolsBehavior = .none
        field.returnKeyType = .done
        field.keyboardType = .default
        field.inputView = nil
        field.inputAccessoryView = nil
        if numericDisplaySize != nil {
            field.keyboardType = .numbersAndPunctuation
            field.textAlignment = .right
            field.adjustsFontForContentSizeCategory = false // Parent already scales the token.
        }
        if let doneAccessoryIdentifier {
            let toolbar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
            toolbar.tintColor = StudioColor.uiColor(.textPrimary)
            let done = UIBarButtonItem(title: "Done", style: .prominent, target: context.coordinator,
                                       action: #selector(Coordinator.finishEditing))
            done.accessibilityIdentifier = doneAccessoryIdentifier
            toolbar.items = [UIBarButtonItem(systemItem: .flexibleSpace), done]
            field.inputAccessoryView = toolbar
        }
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.setContentCompressionResistancePriority(.required, for: .vertical)
        field.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        context.coordinator.field = field
        field.focusTrace = { [weak coordinator = context.coordinator] event, stack in
            coordinator?.trace(event, stack: stack)
        }
        field.didJoinWindow = { [weak coordinator = context.coordinator] in
            coordinator?.scheduleFocusUpdate()
        }
        context.coordinator.trace("make")
        return field
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: uiView.intrinsicContentSize.height)
    }

    func updateUIView(_ field: UITextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        // Disabling the first responder makes UIKit resign it inside this
        // SwiftUI update pass, which spun the main thread (the settings sheet
        // turns its rows off while the model is busy). End editing on the
        // next turn, then disable.
        if !isEnabled && field.isFirstResponder {
            DispatchQueue.main.async { [weak field] in
                guard let field else { return }
                field.resignFirstResponder()
                field.isEnabled = context.coordinator.parent.isEnabled
            }
        } else if field.isEnabled != isEnabled {
            field.isEnabled = isEnabled
        }
        // Each row updates on every redraw: unchanged values skip their setters
        // (a font or placeholder write rebuilds the attributed text and lays out).
        if coordinator.appliedLabel != title { coordinator.appliedLabel = title; field.accessibilityLabel = title }
        if field.accessibilityIdentifier != identifier { field.accessibilityIdentifier = identifier }
        let placeholder = placeholderOverride ?? title
        // The body display restyles its placeholder after the font (below).
        let styledPlaceholder = numericDisplaySize == nil && bodyDisplaySize != nil
        let placeholderChanged = coordinator.appliedPlaceholder != placeholder || coordinator.appliedPlaceholderStyled != styledPlaceholder
        if placeholderChanged {
            coordinator.appliedPlaceholder = placeholder; coordinator.appliedPlaceholderStyled = styledPlaceholder
            field.placeholder = placeholder
        }
        // Trait colours resolve themselves; only the enabled state picks one.
        let colorChanged = (numericDisplaySize != nil || bodyDisplaySize != nil) && coordinator.appliedTextEnabled != isEnabled
        if colorChanged { coordinator.appliedTextEnabled = isEnabled }
        if let numericDisplaySize {
            let font = UIFont.monospacedDigitSystemFont(ofSize: numericDisplaySize, weight: .bold)
            if field.font != font { field.font = font }
            if colorChanged { field.textColor = StudioColor.uiColor(isEnabled ? .textPrimary : .textDisabled) }
        } else if let bodyDisplaySize {
            if field.adjustsFontForContentSizeCategory { field.adjustsFontForContentSizeCategory = false } // Parent supplies the scaled body token.
            let font = UIFont.systemFont(ofSize: bodyDisplaySize)
            let fontChanged = field.font != font
            if fontChanged { field.font = font }
            if colorChanged { field.textColor = StudioColor.uiColor(isEnabled ? .textPrimary : .textDisabled) }
            if placeholderChanged || fontChanged {
                field.attributedPlaceholder = NSAttributedString(string: placeholder,
                    attributes: [.foregroundColor: StudioColor.uiColor(.textTertiary)])
            }
        }
        coordinator.receiveModelText(text, context: contextIdentity, in: field)
        coordinator.receiveFocusSnapshot(isFocused)
    }

    static func dismantleUIView(_ field: UITextField, coordinator: Coordinator) {
        coordinator.trace("dismantle.begin")
        coordinator.isActive = false
        coordinator.focusRevision += 1
        field.delegate = nil
        field.removeTarget(coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        (field as? PlainTextField)?.didJoinWindow = nil
        field.resignFirstResponder()
        coordinator.trace("dismantle.end")
        (field as? PlainTextField)?.focusTrace = nil
        coordinator.field = nil
    }

    final class PlainTextField: UITextField {
        var didJoinWindow: (() -> Void)?
        var focusTrace: ((String, [String]?) -> Void)?

        override var intrinsicContentSize: CGSize {
            var size = super.intrinsicContentSize
            let lineHeight = font?.lineHeight ?? UIFont.preferredFont(forTextStyle: .subheadline).lineHeight
            size.height = max(StudioTheme.minimumTarget, ceil(lineHeight) + 16)
            return size
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            focusTrace?(window == nil ? "window.left" : "window.joined", nil)
            if window != nil { didJoinWindow?() }
        }

        override func resignFirstResponder() -> Bool {
            let tracing = StudioTextFocusTrace.url != nil
            if tracing { focusTrace?("resign.before", Array(Thread.callStackSymbols.prefix(10))) }
            let result = super.resignFirstResponder()
            if tracing { focusTrace?(result ? "resign.after.accepted" : "resign.after.rejected", nil) }
            return result
        }

        override func selectAll(_ sender: Any?) {
            focusTrace?("selectAll.before", nil)
            super.selectAll(sender)
            focusTrace?("selectAll.after", nil)
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let traceCommand = StudioTextFocusTrace.url != nil && presses.contains { $0.key?.modifierFlags.contains(.command) == true }
            if traceCommand { focusTrace?("commandPress.began.before", nil) }
            super.pressesBegan(presses, with: event)
            if traceCommand { focusTrace?("commandPress.began.after", nil) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let traceCommand = StudioTextFocusTrace.url != nil && presses.contains { $0.key?.modifierFlags.contains(.command) == true }
            if traceCommand { focusTrace?("commandPress.ended.before", nil) }
            super.pressesEnded(presses, with: event)
            if traceCommand { focusTrace?("commandPress.ended.after", nil) }
        }
    }

    @MainActor final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: StudioTextField
        weak var field: UITextField?
        var isActive = true
        var focusRevision = 0
        /// The last label, placeholder and display text colour (enabled) written by an update.
        var appliedLabel: String?
        var appliedPlaceholder: String?
        var appliedPlaceholderStyled = false
        var appliedTextEnabled: Bool?
        private var lastFocusSnapshot: Bool?
        private var lastModelText: String?
        private var lastTextContext: String?
        private var desiredFocus = false
        private var applyingText = false

        init(_ parent: StudioTextField) {
            self.parent = parent
            super.init()
        }

        func trace(_ event: String, stack: [String]? = nil) {
            guard StudioTextFocusTrace.url != nil else { return }
            let nativeIdentifier = field?.accessibilityIdentifier
            var record: [String: Any] = [
                "identifier": parent.identifier,
                "nativeIdentifier": nativeIdentifier as Any? ?? NSNull(),
                "identifiersMatch": nativeIdentifier == parent.identifier,
                "event": event,
                "isFirstResponder": field?.isFirstResponder ?? false,
                "desiredFocus": desiredFocus,
                "lastFocusSnapshot": lastFocusSnapshot as Any? ?? NSNull(),
                "focusRevision": focusRevision,
                "uptime": ProcessInfo.processInfo.systemUptime,
                "nativeLength": field?.text?.utf16.count ?? 0,
                "bindingLength": parent.text.utf16.count,
                "context": parent.contextIdentity
            ]
            if let field, let selection = field.selectedTextRange {
                record["selectionStart"] = field.offset(from: field.beginningOfDocument, to: selection.start)
                record["selectionEnd"] = field.offset(from: field.beginningOfDocument, to: selection.end)
            }
            if let stack { record["resignStack"] = stack }
            StudioTextFocusTrace.append(record)
        }

        @objc func textChanged(_ field: UITextField) {
            guard isActive, !applyingText else { return }
            let value = field.text ?? ""
            if parent.text != value {
                trace("text.edit.publish")
                lastModelText = value
                parent.text = value
            } else { trace("text.edit.equal") }
        }

        func receiveModelText(_ value: String, context: String, in field: UITextField) {
            if lastTextContext != context {
                lastTextContext = context
                lastModelText = nil
                trace("text.context.changed")
                // Finish the old context's composition without publishing it
                // through the new material/control binding.
                if field.markedTextRange != nil {
                    applyingText = true
                    field.unmarkText()
                    applyingText = false
                }
            }
            // A native edit can precede editingChanged. A rerender of the same
            // model snapshot must not write the old value over that input.
            guard lastModelText != value else { trace("text.model.unchanged"); return }
            guard field.markedTextRange == nil else { trace("text.model.deferred-marked"); return }
            lastModelText = value
            if field.text != value {
                trace("text.model.replace")
                replaceText(value, in: field)
            } else { trace("text.model.equal") }
        }

        func replaceText(_ text: String, in field: UITextField) {
            let selection = field.selectedTextRange.map {
                (field.offset(from: field.beginningOfDocument, to: $0.start),
                 field.offset(from: field.beginningOfDocument, to: $0.end))
            }
            applyingText = true
            field.text = text
            if field.isFirstResponder, let selection {
                let length = field.offset(from: field.beginningOfDocument, to: field.endOfDocument)
                let start = min(max(selection.0, 0), length)
                let end = min(max(selection.1, start), length)
                if let startPosition = field.position(from: field.beginningOfDocument, offset: start),
                   let endPosition = field.position(from: field.beginningOfDocument, offset: end) {
                    field.selectedTextRange = field.textRange(from: startPosition, to: endPosition)
                }
            }
            applyingText = false
        }

        func receiveFocusSnapshot(_ focused: Bool) {
            // A repeated SwiftUI snapshot may precede a queued UIKit focus
            // publication. It must not reverse the native tap that just began.
            trace(focused ? "snapshot.true" : "snapshot.false")
            guard lastFocusSnapshot != focused else { trace("snapshot.unchanged"); return }
            lastFocusSnapshot = focused
            desiredFocus = focused
            scheduleFocusUpdate()
        }

        func scheduleFocusUpdate() {
            focusRevision += 1
            let revision = focusRevision
            trace("schedule.enqueued")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.isActive, self.focusRevision == revision,
                      let field = self.field else { self.trace("schedule.discarded"); return }
                if self.desiredFocus {
                    if field.window != nil, !field.isFirstResponder {
                        self.trace("schedule.become.before")
                        field.becomeFirstResponder()
                        self.trace("schedule.become.after")
                    } else { self.trace("schedule.become.unneeded") }
                } else if field.isFirstResponder {
                    self.trace("schedule.resign.before")
                    field.resignFirstResponder()
                    self.trace("schedule.resign.after")
                } else { self.trace("schedule.resign.unneeded") }
            }
        }

        private func publishNativeFocus(_ focused: Bool) {
            desiredFocus = focused
            focusRevision += 1
            let revision = focusRevision
            trace(focused ? "publish.true.enqueued" : "publish.false.enqueued")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.isActive, self.focusRevision == revision,
                      let field = self.field, field.isFirstResponder == focused else { self.trace("publish.discarded"); return }
                self.trace(focused ? "publish.true.apply" : "publish.false.apply")
                self.parent.isFocused = focused
            }
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            trace("delegate.begin")
            publishNativeFocus(true)
        }

        #if targetEnvironment(simulator)
        func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange,
                       replacementString string: String) -> Bool {
            // Isolated simulator diagnostics record lengths/ranges, never text.
            // No edit, retry or selection change is performed by this observer.
            trace("text.proposal.\(string.utf16.count).\(range.location).\(range.length)")
            return true
        }
        #endif

        func textFieldDidEndEditing(_ textField: UITextField) {
            trace("delegate.end")
            textChanged(textField)
            publishNativeFocus(false)
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            trace("delegate.return")
            textChanged(textField)
            textField.resignFirstResponder()
            return true
        }

        @objc func finishEditing() {
            if let field { textChanged(field) }
            field?.resignFirstResponder()
        }
    }
}
