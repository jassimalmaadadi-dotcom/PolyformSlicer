import SwiftUI
import UIKit
import Combine

/// Native numeric editing, with focus shared by the surrounding settings session.
struct StudioNumericField: UIViewRepresentable {
    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    /// Mounted regression probe. Passes the native editor only to local test observers;
    /// no values are recorded or published.
    enum ObservationEvent { case make, update }
    static var observationForTesting: ((String, ObservationEvent, UITextField) -> Void)?
    #endif
    @Environment(\.isEnabled) private var isEnabled
    @Binding var text: String
    let title: String
    let identifier: String
    var integer = false
    var allowsNegative = false
    var contextIdentity = ""
    /// Canvas bars keep a short placeholder while their spoken label includes units.
    var placeholderOverride: String? = nil
    /// Opt-in compact bar: parent-scaled regular value font, capped at 2×, in a
    /// 44-point editor with the existing system numbers-and-punctuation keyboard.
    /// Ordinary settings retain their font, natural height and floating keypad.
    var compactFontSize: CGFloat? = nil
    // Space occupied by the surrounding value control's suffix and padding.
    // Keep the floating pad clear of units/mode selectors as well as the text.
    var trailingClearance: CGFloat = 12
    /// The editor's own height. The inspector's compact rows pass their row height.
    var minimumHeight: CGFloat = StudioTheme.minimumTarget
    /// Extra context to reveal when focus moves to the field.
    var focusScrollMargin: CGFloat = StudioSize.minimumTarget
    var containerBounds: CGRect? = nil
    var keyboardPresence: StudioKeyboardPresence = .shared
    @Binding var isFocused: Bool
    /// Up/Down arrows on a hardware keyboard step the value while the field
    /// has focus: ±1 step, ±10 with Shift (spec 1.8.2). Nil: arrows move the caret.
    var onStep: ((Double) -> Void)? = nil
    /// Tab and Shift-Tab on a hardware keyboard: move to the next or previous
    /// value. Returns false when there is nowhere to go (the system then decides).
    var onTab: ((Bool) -> Bool)? = nil
    /// Optional owner commit boundary. Receives final native text once, before
    /// a compact editor's owner removes its view. Ordinary settings use bindings.
    var onEditingEnded: ((String) -> Void)? = nil
    /// Called once, with the final text, when editing ends by Return or by the
    /// keypad's Done. A tap elsewhere or Esc ends editing without calling it,
    /// so an owner that must not act on a stray tap (a heater) listens here.
    var onReturn: ((String) -> Void)? = nil
    /// Optional screen-space occlusion report; does not change keypad placement.
    var floatingKeypadFrameChanged: ((CGRect?) -> Void)? = nil

    struct KeypadAction {
        let title: String
        let hint: String
        let accepts: (String) -> Bool
        var unit: String? = nil

        func buttonTitle(_ value: String) -> String {
            guard let unit, accepts(value) else { return title }
            return title + " " + value + unit
        }
    }
    var keypadAction: KeypadAction? = nil

    private static weak var activeCompactField: UITextField?
    private static weak var activeField: UITextField?

    /// A filter can remove a lazy row before it receives a false focus snapshot.
    /// Finish only the named editor; never dismiss a different panel's input.
    @discardableResult static func finishEditing(identifier: String) -> Bool {
        guard let field = activeField, field.accessibilityIdentifier == identifier,
              field.isFirstResponder else { return true }
        return field.resignFirstResponder()
    }

    /// Complete only an active compact canvas editor, before changing its owner.
    /// Dismantling an unrelated/stale context deliberately remains noncommitting.
    @discardableResult static func finishCompactEditing() -> Bool {
        guard let field = activeCompactField, field.isFirstResponder else { return true }
        return field.resignFirstResponder()
    }

    /// Selection/workspace teardown cancels the old owner rather than applying
    /// its draft through a model context that has already changed.
    static func cancelCompactEditing() {
        guard let field = activeCompactField else { return }
        activeCompactField = nil
        (field.delegate as? Coordinator)?.discardCompactEditing()
        field.resignFirstResponder()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        let started = CACurrentMediaTime()
        defer { StudioSettingsScrollDiagnostics.recordNumericMake(seconds: CACurrentMediaTime() - started) }
        #endif
        let field = NumericTextField()
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        Self.observationForTesting?(identifier, .make, field)
        #endif
        field.keyboardPresence = keyboardPresence
        field.focusScrollMargin = focusScrollMargin
        field.delegate = context.coordinator
        // Calm: numbers in SF Pro with tabular digits, in the value colour (not SF Mono).
        field.textColor = StudioColor.uiColor(.textValue)
        field.tintColor = StudioColor.uiColor(.textPrimary)
        field.textAlignment = .right
        field.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: StudioTheme.numericFontSize, weight: .regular)
        )
        field.adjustsFontForContentSizeCategory = true
        if let compactFontSize {
            field.font = .monospacedDigitSystemFont(ofSize: min(compactFontSize, StudioFont.value.size * 2), weight: .regular)
            field.adjustsFontForContentSizeCategory = false
        }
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
        field.keyboardType = compactFontSize == nil ? .default : .numbersAndPunctuation
        // Built when the field takes focus, not for every visible row.
        field.usesFloatingKeypad = compactFontSize == nil
        field.inputAccessoryView = nil
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.setContentCompressionResistancePriority(.required, for: .vertical)
        field.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        context.coordinator.field = field
        field.didJoinWindow = { [weak coordinator = context.coordinator] in
            coordinator?.scheduleFocusUpdate()
            coordinator?.showFloatingKeypad()
        }
        field.geometryDidChange = { [weak coordinator = context.coordinator] in
            coordinator?.positionFloatingKeypad()
        }
        field.tabHandler = { [weak coordinator = context.coordinator] forward in
            coordinator?.parent.onTab?(forward) ?? false
        }
        field.cancelHandler = { [weak coordinator = context.coordinator] in
            coordinator?.cancelEditing() ?? false
        }
        field.stepHandler = { [weak coordinator = context.coordinator] multiple in
            guard let step = coordinator?.parent.onStep else { return false }
            step(multiple)
            return true
        }
        field.didLeaveWindow = { [weak coordinator = context.coordinator] in
            coordinator?.removeFloatingKeypad()
        }
        return field
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        if compactFontSize != nil { return CGSize(width: width, height: StudioSize.minimumTarget) }
        // A native input must not absorb the height of its sibling's Revert
        // button or error message. Grow only when the user's text size needs it.
        let lineHeight = uiView.font?.lineHeight ?? UIFont.preferredFont(forTextStyle: .body).lineHeight
        return CGSize(width: width, height: max(minimumHeight, ceil(lineHeight) + (minimumHeight < StudioTheme.minimumTarget ? 8 : 16)))
    }

    func updateUIView(_ field: UITextField, context: Context) {
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        Self.observationForTesting?(identifier, .update, field)
        #endif
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        let started = CACurrentMediaTime()
        defer { StudioSettingsScrollDiagnostics.recordNumericUpdate(seconds: CACurrentMediaTime() - started) }
        #endif
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.reconcileKeyboardObservation()
        if let numericField = field as? NumericTextField {
            numericField.keyboardPresence = keyboardPresence
            numericField.focusScrollMargin = focusScrollMargin
        }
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
        // (a placeholder write rebuilds the attributed text and lays out).
        if coordinator.appliedLabel != title { coordinator.appliedLabel = title; field.accessibilityLabel = title }
        if field.accessibilityIdentifier != identifier { field.accessibilityIdentifier = identifier }
        let placeholder = placeholderOverride ?? title
        if field.placeholder != placeholder { field.placeholder = placeholder }
        if let compactFontSize {
            let font = UIFont.monospacedDigitSystemFont(ofSize: min(compactFontSize, StudioFont.value.size * 2), weight: .regular)
            if field.font != font { field.font = font }
            if field.adjustsFontForContentSizeCategory { field.adjustsFontForContentSizeCategory = false }
            // Trait colours resolve themselves; only the enabled state picks one.
            if coordinator.appliedTextEnabled != isEnabled {
                coordinator.appliedTextEnabled = isEnabled
                field.textColor = StudioColor.uiColor(isEnabled ? .textValue : .textDisabled)
            }
        }

        if coordinator.keypadInteger != integer || coordinator.toolbarAllowsNegative != allowsNegative {
            coordinator.keypadInteger = integer
            coordinator.toolbarAllowsNegative = allowsNegative
            coordinator.removeFloatingKeypad()
            coordinator.showFloatingKeypad()
        }

        coordinator.receiveModelText(text, context: identifier + ":" + contextIdentity, in: field)
        coordinator.receiveFocusSnapshot(isFocused)
        coordinator.positionFloatingKeypad()
    }

    static func dismantleUIView(_ field: UITextField, coordinator: Coordinator) {
        coordinator.cancelEditingEndCallback()
        if activeField === field { activeField = nil }
        if activeCompactField === field { activeCompactField = nil }
        coordinator.isActive = false
        coordinator.stopKeyboardObservation()
        coordinator.focusRevision += 1
        coordinator.removeFloatingKeypad()
        field.delegate = nil
        field.removeTarget(coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        (field as? NumericTextField)?.didJoinWindow = nil
        (field as? NumericTextField)?.geometryDidChange = nil
        (field as? NumericTextField)?.didLeaveWindow = nil
        (field as? NumericTextField)?.stepHandler = nil
        (field as? NumericTextField)?.tabHandler = nil
        (field as? NumericTextField)?.cancelHandler = nil
        field.resignFirstResponder()
        coordinator.field = nil
    }

    final class NumericTextField: UITextField {
        weak var keyboardPresence: StudioKeyboardPresence?
        var focusScrollMargin: CGFloat = StudioSize.minimumTarget
        /// The floating keypad replaces the system keyboard and its shortcut bar.
        var usesFloatingKeypad = false
        private lazy var emptyInputView = EmptyInputView()
        private var clearedAssistantBar = false
        var didJoinWindow: (() -> Void)?
        var geometryDidChange: (() -> Void)?
        var didLeaveWindow: (() -> Void)?
        /// Returns true when an arrow key stepped the value.
        var stepHandler: ((Double) -> Bool)?
        /// Tab (true) or Shift-Tab (false); returns whether it moved the focus.
        var tabHandler: ((Bool) -> Bool)?
        /// Esc: put back the value the field had when editing began.
        var cancelHandler: (() -> Bool)?


        override var inputView: UIView? {
            get { usesFloatingKeypad ? emptyInputView : super.inputView }
            set { super.inputView = newValue }
        }

        override func becomeFirstResponder() -> Bool {
            if usesFloatingKeypad && !clearedAssistantBar {
                clearedAssistantBar = true
                inputAssistantItem.leadingBarButtonGroups = []
                inputAssistantItem.trailingBarButtonGroups = []
            }
            let became = super.becomeFirstResponder()
            // A newly focused field may be outside the visible rows.
            if became {
                var ancestor = superview
                while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
                if let scroll = ancestor as? UIScrollView {
                    let field = convert(bounds, to: scroll).insetBy(dx: 0, dy: -focusScrollMargin)
                    scroll.scrollRectToVisible(field, animated: true)
                }
            }
            return became
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { didJoinWindow?() } else { didLeaveWindow?() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            geometryDidChange?()
        }

        // ⌘A, ⌘C, ⌘X and ⌘V are menu commands: UIKit runs them before pressesBegan, so they
        // count as a hardware key here (the sender is the key command only when typed).
        override func selectAll(_ sender: Any?) { noteKeyCommand(sender); super.selectAll(sender) }
        override func copy(_ sender: Any?) { noteKeyCommand(sender); super.copy(sender) }
        override func cut(_ sender: Any?) { noteKeyCommand(sender); super.cut(sender) }
        override func paste(_ sender: Any?) { noteKeyCommand(sender); super.paste(sender) }
        private func noteKeyCommand(_ sender: Any?) {
            if sender is UIKeyCommand { keyboardPresence?.hardwareKeyPressed() }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if presses.contains(where: { $0.key != nil }) {
                keyboardPresence?.hardwareKeyPressed()
            }
            if let key = presses.first?.key, presses.count == 1,
               key.modifierFlags.isDisjoint(with: [.command, .alternate, .control]) {
                if key.keyCode == .keyboardTab, tabHandler?(!key.modifierFlags.contains(.shift)) == true { return }
                if key.keyCode == .keyboardEscape, !key.modifierFlags.contains(.shift), cancelHandler?() == true { return }
            }
            if let key = presses.first?.key, presses.count == 1,
               key.keyCode == .keyboardUpArrow || key.keyCode == .keyboardDownArrow,
               key.modifierFlags.isDisjoint(with: [.command, .alternate, .control]) {
                let factor: Double = key.modifierFlags.contains(.shift) ? 10 : 1
                if stepHandler?(key.keyCode == .keyboardUpArrow ? factor : -factor) == true { return }
            }
            super.pressesBegan(presses, with: event)
        }
    }

    /// Keep a nondegenerate native input surface; visible keys live in the overlay.
    /// Canvas and footer geometry are checked with this host active.
    final class EmptyInputView: UIInputView {
        init() {
            super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 1), inputViewStyle: .default)
            allowsSelfSizing = true
            heightAnchor.constraint(equalToConstant: 1).isActive = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var intrinsicContentSize: CGSize {
            CGSize(width: UIView.noIntrinsicMetric, height: 1)
        }
    }

    /// Observes window layout while letting every touch outside the pad pass through.
    final class KeypadOverlay: UIView {
        var geometryDidChange: (() -> Void)?

        override func layoutSubviews() {
            super.layoutSubviews()
            geometryDidChange?()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            setNeedsLayout()
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let hit = super.hitTest(point, with: event)
            return hit === self ? nil : hit
        }
    }

    /// A small window subview leaves the rest of the application interactive.
    final class NumericKeypad: UIView {
        /// A floating panel: the calm panel radius.
        static let radius: CGFloat = StudioRadius.panel

        let done = UIButton(type: .system)
        let usesStackedHeader: Bool

        init(title: String, integer: Bool, allowsNegative: Bool, target: Coordinator) {
            usesStackedHeader = target.parent.keypadAction != nil &&
                target.field?.traitCollection.preferredContentSizeCategory.isAccessibilityCategory == true
            super.init(frame: CGRect(x: 0, y: 0, width: usesStackedHeader ? 376 : 288,
                                     height: usesStackedHeader ? 376 : 300))
            accessibilityIdentifier = "numeric.keypad"
            tintColor = StudioColor.uiColor(.textPrimary)
            layer.cornerRadius = Self.radius
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 0.35
            layer.shadowRadius = StudioShadow.radius
            layer.shadowOffset = CGSize(width: 0, height: StudioShadow.y)

            let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
            material.layer.cornerRadius = Self.radius
            material.layer.cornerCurve = .continuous
            material.clipsToBounds = true
            material.frame = bounds
            material.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(material)

            let content = UIStackView()
            content.axis = .vertical
            content.spacing = 8
            content.translatesAutoresizingMaskIntoConstraints = false
            material.contentView.addSubview(content)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: material.contentView.leadingAnchor, constant: 12),
                content.trailingAnchor.constraint(equalTo: material.contentView.trailingAnchor, constant: -12),
                content.topAnchor.constraint(equalTo: material.contentView.topAnchor, constant: 8),
                content.bottomAnchor.constraint(equalTo: material.contentView.bottomAnchor, constant: -12)
            ])

            let header = UIStackView()
            header.axis = usesStackedHeader ? .vertical : .horizontal
            header.spacing = usesStackedHeader ? 0 : 6
            header.heightAnchor.constraint(equalToConstant: usesStackedHeader ? 120 : 44).isActive = true
            content.addArrangedSubview(header)
            if allowsNegative {
                let sign = UIButton(type: .system)
                sign.setTitle("±", for: .normal)
                sign.titleLabel?.font = .preferredFont(forTextStyle: .title2)
                sign.accessibilityLabel = "Toggle sign"
                sign.accessibilityIdentifier = "numeric.sign"
                sign.widthAnchor.constraint(equalToConstant: 44).isActive = true
                sign.addTarget(target, action: #selector(Coordinator.toggleSign), for: .touchUpInside)
                header.addArrangedSubview(sign)
            }
            let label = UILabel()
            label.text = title
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = StudioColor.uiColor(.textSecondary)
            label.adjustsFontForContentSizeCategory = true
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            header.addArrangedSubview(label)
            let action = target.parent.keypadAction
            let currentValue = target.field?.text ?? ""
            done.setTitle(action?.buttonTitle(currentValue) ?? "Done", for: .normal)
            if let action {
                label.text = action.hint
                label.numberOfLines = 2
                label.adjustsFontSizeToFitWidth = true
                label.minimumScaleFactor = 0.75
                done.accessibilityLabel = action.buttonTitle(currentValue) + ", " + title
                done.isEnabled = action.accepts(target.field?.text ?? "")
            }
            done.titleLabel?.font = .preferredFont(forTextStyle: .headline)
            done.accessibilityIdentifier = "numeric.done"
            done.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
            done.addTarget(target, action: #selector(Coordinator.finishEditing), for: .touchUpInside)
            header.addArrangedSubview(done)

            let grid = UIStackView()
            grid.axis = .vertical
            grid.spacing = 8
            grid.distribution = .fillEqually
            content.addArrangedSubview(grid)

            for rowValues in [[1, 2, 3], [4, 5, 6], [7, 8, 9], [-2, 0, -1]] {
                let row = UIStackView()
                row.axis = .horizontal
                row.spacing = 8
                row.distribution = .fillEqually
                row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
                grid.addArrangedSubview(row)
                for value in rowValues {
                    if integer && value == -2 {
                        row.addArrangedSubview(UIView())
                        continue
                    }
                    let button = UIButton(type: .system)
                    button.tag = value
                    button.backgroundColor = StudioColor.uiColor(.control)
                    button.layer.cornerRadius = StudioRadius.field
                    button.layer.cornerCurve = .continuous
                    button.tintColor = StudioColor.uiColor(.textPrimary)
                    button.titleLabel?.font = UIFontMetrics(forTextStyle: .title2).scaledFont(
                        for: .monospacedDigitSystemFont(ofSize: 24, weight: .regular)
                    )
                    button.titleLabel?.adjustsFontForContentSizeCategory = true
                    if value == -1 {
                        button.setImage(UIImage(systemName: "delete.left"), for: .normal)
                        button.accessibilityLabel = "Delete"
                        button.accessibilityIdentifier = "numeric.key.delete"
                    } else if value == -2 {
                        button.setTitle(".", for: .normal)
                        button.accessibilityLabel = "Decimal point"
                        button.accessibilityIdentifier = "numeric.key.decimal"
                    } else {
                        button.setTitle(String(value), for: .normal)
                        button.accessibilityLabel = String(value)
                        button.accessibilityIdentifier = "numeric.key.\(value)"
                    }
                    button.addTarget(target, action: #selector(Coordinator.keyPressed(_:)), for: .touchUpInside)
                    row.addArrangedSubview(button)
                }
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: Self.radius).cgPath
        }
    }

    @MainActor final class Coordinator: NSObject, UITextFieldDelegate, UIGestureRecognizerDelegate {
        var parent: StudioNumericField
        weak var field: UITextField?
        var toolbarAllowsNegative: Bool?
        var keypadInteger: Bool?
        var isActive = true
        var focusRevision = 0
        /// The last label and compact text colour (enabled) written by an update.
        var appliedLabel: String?
        var appliedTextEnabled: Bool?
        private var lastFocusSnapshot: Bool?
        /// Focusing selects the whole number so typing replaces it. Until this
        /// time, with nothing typed yet, a caret the focusing tap drops (its touch
        /// ends after editing begins) is turned back into the whole selection.
        private var keepWholeSelectionUntil = Date.distantPast
        private var textWhenFocused: String?
        /// The model's text when editing began, for Esc.
        private var textAtFocus: String?
        private var hasEditedInFocus = false
        private var selectionSession: UInt64 = 0
        private var lastModelText: String?
        private var lastTextContext: String?
        private var desiredFocus = false
        private var editingEndContext: String?
        private var discardNextNativeEnd = false
        /// This end of editing was asked for by Return or Done.
        private var endedByReturn = false

        func cancelEditingEndCallback() { editingEndContext = nil }
        func discardCompactEditing() {
            cancelEditingEndCallback()
            discardNextNativeEnd = true
        }
        private var applyingText = false
        private var floatingKeypad: NumericKeypad?
        private var keypadOverlay: KeypadOverlay?
        private var reportedKeypadFrame: CGRect?
        private weak var keypadWindow: UIWindow?
        private var outsideTap: UITapGestureRecognizer?
        private weak var enclosingScrollPan: UIPanGestureRecognizer?
        private var keyboardObservation: AnyCancellable?
        private weak var observedKeyboardPresence: StudioKeyboardPresence?
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        var observesKeyboardConnection: Bool { keyboardObservation != nil }
        /// Test-only readback of the actual coordinator's delivered snapshots.
        var acknowledgedFocusForTesting: Bool {
            isActive && parent.isFocused && lastFocusSnapshot == true && desiredFocus && field?.isFirstResponder == true
        }
        var acknowledgedTextForTesting: String? {
            guard lastModelText == parent.text, field?.text == parent.text else { return nil }
            return lastModelText
        }
        private(set) var focusDispatchCount = 0
        #endif

        init(_ parent: StudioNumericField) {
            self.parent = parent
            super.init()
        }

        /// Only a focused floating-pad editor reacts to keyboard attachment.
        /// Ordinary lazy rows and compact system-keyboard fields need no sink
        /// or queued initial publisher delivery when they mount.
        func reconcileKeyboardObservation() {
            guard isActive, parent.compactFontSize == nil, field?.isFirstResponder == true else {
                stopKeyboardObservation(); return
            }
            let presence = parent.keyboardPresence
            guard keyboardObservation == nil || observedKeyboardPresence !== presence else { return }
            stopKeyboardObservation(); observedKeyboardPresence = presence
            keyboardObservation = presence.$isConnected
                .removeDuplicates()
                // @Published emits before assigning its stored value. Reconcile
                // after that assignment, so disconnect can restore the pad while
                // the same field remains focused.
                .receive(on: RunLoop.main).sink { [weak self, weak presence] connected in
                    guard let self, let presence, self.isActive, self.field?.isFirstResponder == true,
                          self.observedKeyboardPresence === presence else { return }
                    if connected { self.removeFloatingKeypad() }
                    else { self.showFloatingKeypad() }
                }
        }

        func stopKeyboardObservation() {
            keyboardObservation = nil; observedKeyboardPresence = nil
        }

        @objc func textChanged(_ field: UITextField) {
            guard isActive, !applyingText else { return }
            let value = field.text ?? ""
            if let action = parent.keypadAction, let done = floatingKeypad?.done {
                let title = action.buttonTitle(value)
                if done.currentTitle != title { done.setTitle(title, for: .normal) }
                done.accessibilityLabel = title + ", " + parent.title
                done.isEnabled = action.accepts(value)
            }
            if parent.text != value {
                if field.isFirstResponder { disarmFocusSelection() }
                // Remember accepted native input even if SwiftUI coalesces its
                // render with a subsequent explicit Revert to the prior value.
                lastModelText = value
                parent.text = value
            }
        }

        func receiveModelText(_ value: String, context: String, in field: UITextField) {
            if lastTextContext != context {
                cancelEditingEndCallback()
                disarmFocusSelection()
                lastTextContext = context
                lastModelText = nil
                // Composition belongs to the old control/material. Prevent
                // ending it from publishing through the newly supplied binding.
                if field.markedTextRange != nil {
                    applyingText = true
                    field.unmarkText()
                    applyingText = false
                }
            }
            // UIKit can accept input before editingChanged publishes it. A
            // repeated model snapshot must not erase that pending native edit.
            // A different material/control context still applies immediately.
            guard lastModelText != value, field.markedTextRange == nil else { return }
            lastModelText = value
            if field.text != value { replaceText(value, in: field) }
        }

        @objc func keyPressed(_ button: UIButton) {
            guard isActive, let field, field.isEnabled, field.isFirstResponder else { return }
            disarmFocusSelection()
            // insertText/deleteBackward retain UIKit selection and replacement rules.
            // Publish once whether this OS also emits editingChanged for these calls.
            applyingText = true
            if button.tag == -1 {
                field.deleteBackward()
            } else if button.tag == -2 {
                if !parent.integer { field.insertText(".") }
            } else {
                field.insertText(String(button.tag))
            }
            applyingText = false
            textChanged(field)
        }

        func replaceText(_ text: String, in field: UITextField, selectionShift: Int = 0) {
            let selection = field.selectedTextRange.map {
                (field.offset(from: field.beginningOfDocument, to: $0.start),
                 field.offset(from: field.beginningOfDocument, to: $0.end))
            }
            applyingText = true
            field.text = text
            if field.isFirstResponder, let selection {
                let length = field.offset(from: field.beginningOfDocument, to: field.endOfDocument)
                let start = min(max(selection.0 + selectionShift, 0), length)
                let end = min(max(selection.1 + selectionShift, start), length)
                if let startPosition = field.position(from: field.beginningOfDocument, offset: start),
                   let endPosition = field.position(from: field.beginningOfDocument, offset: end) {
                    field.selectedTextRange = field.textRange(from: startPosition, to: endPosition)
                }
            }
            applyingText = false
        }

        func receiveFocusSnapshot(_ focused: Bool) {
            // An unchanged snapshot can predate a UIKit focus event whose binding
            // publication is queued. It must not immediately undo that event.
            guard lastFocusSnapshot != focused else { return }
            lastFocusSnapshot = focused
            desiredFocus = focused
            scheduleFocusUpdate()
        }

        func scheduleFocusUpdate() {
            focusRevision += 1
            // Advance the revision even on a no-op so an older queued focus
            // request cannot run after a newer false snapshot.
            guard isActive, let field, desiredFocus != field.isFirstResponder,
                  !desiredFocus || field.window != nil else { return }
            let revision = focusRevision
            #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            focusDispatchCount += 1
            #endif
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isActive, self.focusRevision == revision,
                      let field = self.field else { return }
                if self.desiredFocus {
                    if field.window != nil, !field.isFirstResponder { field.becomeFirstResponder() }
                } else if field.isFirstResponder {
                    field.resignFirstResponder()
                }
            }
        }

        private func publishNativeFocus(_ focused: Bool, selectAll: Bool = false) {
            desiredFocus = focused
            focusRevision += 1
            let revision = focusRevision
            let bindingAtBegin = parent.isFocused
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isActive, self.focusRevision == revision,
                      let field = self.field, field.isFirstResponder == focused else { return }
                // A newer explicit focus change may arrive before SwiftUI has
                // delivered its snapshot. Do not resurrect that old begin.
                if focused && self.parent.isFocused != bindingAtBegin {
                    if !self.parent.isFocused { field.resignFirstResponder() }
                    return
                }
                // Read the current coordinator binding, never a captured view value.
                // Each delegate transition publishes even if its old snapshot agrees.
                self.parent.isFocused = focused
                if selectAll && !self.hasEditedInFocus {
                    self.textWhenFocused = field.text
                    self.keepWholeSelectionUntil = Date().addingTimeInterval(0.8)
                    field.selectAll(nil)
                }
            }
        }

        /// Esc: the value goes back to what it was when editing began, and editing ends.
        func cancelEditing() -> Bool {
            guard let field, let original = textAtFocus else { return false }
            if parent.text != original { parent.text = original }
            if field.text != original { field.text = original }
            field.resignFirstResponder()
            return true
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            textAtFocus = parent.text
            StudioNumericField.activeField = textField
            reconcileKeyboardObservation()
            selectionSession &+= 1
            hasEditedInFocus = false
            keepWholeSelectionUntil = .distantPast
            textWhenFocused = nil
            discardNextNativeEnd = false
            endedByReturn = false
            editingEndContext = parent.identifier + ":" + parent.contextIdentity
            if parent.compactFontSize != nil { StudioNumericField.activeCompactField = textField }
            showFloatingKeypad()
            publishNativeFocus(true, selectAll: true)
        }

        func textFieldDidChangeSelection(_ textField: UITextField) {
            // The focusing tap's caret lands after selectAll: take the whole number back,
            // unless typing has started or the moment has passed.
            guard !hasEditedInFocus, Date() < keepWholeSelectionUntil, textField.text == textWhenFocused,
                  let range = textField.selectedTextRange, range.isEmpty, !(textField.text ?? "").isEmpty else { return }
            keepWholeSelectionUntil = .distantPast
            let session = selectionSession
            DispatchQueue.main.async { [weak self, weak textField] in
                guard let self, let textField, self.isActive, !self.hasEditedInFocus,
                      self.selectionSession == session, textField.isFirstResponder,
                      textField.text == self.textWhenFocused else { return }
                textField.selectAll(nil)
            }
        }

        private func disarmFocusSelection() {
            hasEditedInFocus = true
            selectionSession &+= 1
            keepWholeSelectionUntil = .distantPast
            textWhenFocused = nil
        }

        func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
            if isActive && !applyingText && (range.length > 0 || !string.isEmpty) { disarmFocusSelection() }
            return true
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            stopKeyboardObservation()
            if StudioNumericField.activeField === textField { StudioNumericField.activeField = nil }
            guard isActive else { return }
            disarmFocusSelection()
            // A context switch cancels the old session. Consume its callback
            // before invoking it, so Return/end/dismantle cannot commit twice.
            let discarded = discardNextNativeEnd
            discardNextNativeEnd = false
            let returned = endedByReturn
            endedByReturn = false
            let end = !discarded && editingEndContext == parent.identifier + ":" + parent.contextIdentity
                ? parent.onEditingEnded : nil
            cancelEditingEndCallback()
            // UIKit may hold a final edit before editingChanged has published it.
            // A selection-driven cancellation must not flush an obsolete owner.
            if !discarded { textChanged(textField) }
            if StudioNumericField.activeCompactField === textField { StudioNumericField.activeCompactField = nil }
            removeFloatingKeypad()
            publishNativeFocus(false)
            end?(textField.text ?? "")
            if returned, !discarded { parent.onReturn?(textField.text ?? "") }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textChanged(textField)
            if let action = parent.keypadAction, !action.accepts(textField.text ?? "") { return false }
            endedByReturn = true
            textField.resignFirstResponder()
            return true
        }

        func showFloatingKeypad() {
            guard parent.compactFontSize == nil,
                  isActive, let field, field.isFirstResponder, let window = field.window else { return }
            guard !parent.keyboardPresence.isConnected else {
                removeFloatingKeypad()
                return
            }
            if floatingKeypad != nil, keypadWindow === window {
                positionFloatingKeypad()
                return
            }
            removeFloatingKeypad()
            let pad = NumericKeypad(title: parent.title, integer: parent.integer,
                                    allowsNegative: parent.allowsNegative, target: self)
            floatingKeypad = pad
            keypadWindow = window
            let overlay = KeypadOverlay(frame: window.bounds)
            overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.geometryDidChange = { [weak self] in self?.positionFloatingKeypad() }
            keypadOverlay = overlay
            overlay.addSubview(pad)
            window.addSubview(overlay)

            let tap = UITapGestureRecognizer(target: self, action: #selector(tappedOutside))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            outsideTap = tap
            window.addGestureRecognizer(tap)
            var ancestor = field.superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    enclosingScrollPan = scroll.panGestureRecognizer
                    scroll.panGestureRecognizer.addTarget(self, action: #selector(scrolledSettings(_:)))
                    break
                }
                ancestor = view.superview
            }
            positionFloatingKeypad()
        }

        func positionFloatingKeypad() {
            guard let pad = floatingKeypad, let overlay = keypadOverlay,
                  let field, let window = keypadWindow,
                  field.window === window else { return }
            let safe = overlay.convert(window.bounds.inset(by: window.safeAreaInsets), from: window)
                .insetBy(dx: 12, dy: 12)
            var anchor = field.convert(field.bounds, to: overlay)
            anchor.origin.x -= 9
            anchor.size.width += 9 + max(0, parent.trailingClearance)
            let size = CGSize(width: min(pad.usesStackedHeader ? 376 : 288, safe.width),
                              height: min(pad.usesStackedHeader ? 376 : 300, safe.height))
            var x: CGFloat
            var y = anchor.minY - 8
            // In the landscape workspace there is usually room beside the
            // complete inspector. Keep its Apply/Close controls visible too.
            let container = parent.containerBounds.flatMap { bounds -> CGRect? in
                guard !bounds.isEmpty, !bounds.isInfinite, !bounds.isNull else { return nil }
                return overlay.convert(bounds, from: window)
            }
            if let container, container.maxX + 12 + size.width <= safe.maxX {
                x = container.maxX + 12
            } else if let container, container.minX - 12 - size.width >= safe.minX {
                x = container.minX - 12 - size.width
            } else if anchor.maxX + 12 + size.width <= safe.maxX {
                x = anchor.maxX + 12
            } else if anchor.minX - 12 - size.width >= safe.minX {
                x = anchor.minX - 12 - size.width
            } else {
                x = anchor.midX - size.width / 2
                y = anchor.maxY + 12
                if y + size.height > safe.maxY { y = anchor.minY - 12 - size.height }
            }
            x = min(max(x, safe.minX), safe.maxX - size.width)
            y = min(max(y, safe.minY), safe.maxY - size.height)
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            if pad.frame != frame { pad.frame = frame }
            reportKeypadFrame(window.convert(overlay.convert(frame, to: window), to: nil))
        }

        private func reportKeypadFrame(_ frame: CGRect?) {
            guard let changed = parent.floatingKeypadFrameChanged, reportedKeypadFrame != frame else { return }
            reportedKeypadFrame = frame
            // UIKit can lay out during updateUIView. Deliver the value after
            // that update and retire superseded reports before publishing it.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reportedKeypadFrame == frame else { return }
                changed(frame)
            }
        }

        func removeFloatingKeypad() {
            reportKeypadFrame(nil)
            enclosingScrollPan?.removeTarget(self, action: #selector(scrolledSettings(_:)))
            enclosingScrollPan = nil
            floatingKeypad?.removeFromSuperview()
            floatingKeypad = nil
            keypadOverlay?.geometryDidChange = nil
            keypadOverlay?.removeFromSuperview()
            keypadOverlay = nil
            if let outsideTap { keypadWindow?.removeGestureRecognizer(outsideTap) }
            outsideTap = nil
            keypadWindow = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let touchedView = touch.view, let field, let pad = floatingKeypad else { return false }
            return !touchedView.isDescendant(of: field) && !touchedView.isDescendant(of: pad)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func tappedOutside() { field?.resignFirstResponder() }

        @objc private func scrolledSettings(_ gesture: UIPanGestureRecognizer) {
            // A window overlay must never remain attached to a scrolled-away row.
            if gesture.state == .began { field?.resignFirstResponder() }
        }

        @objc func toggleSign() {
            guard let field, parent.allowsNegative else { return }
            disarmFocusSelection()
            let value = field.text ?? ""
            if value.hasPrefix("-") {
                replaceText(String(value.dropFirst()), in: field, selectionShift: -1)
            } else if value.hasPrefix("+") {
                replaceText("-" + value.dropFirst(), in: field)
            } else {
                replaceText("-" + value, in: field, selectionShift: 1)
            }
            field.sendActions(for: .editingChanged)
        }

        @objc func finishEditing() { endedByReturn = true; field?.resignFirstResponder() }
    }
}
