import AppKit
import CoreImage
import Foundation

/// What the screen's buttons do. The renderer itself holds no state.
@MainActor struct CompanionScreenActions {
    var quit: () -> Void = {}
    var openSettings: () -> Void = {}
    var showCode: () -> Void = {}
    var pairADevice: () -> Void = {}
    var retrySetup: () -> Void = {}
    var refreshStatus: () -> Void = {}
    var done: () -> Void = {}
    var keepAwake: (Bool) -> Void = { _ in }
}

/// The in-window mark has its own artwork, separate from the application icon.
@MainActor final class CompanionHeaderMark: NSImageView {
    private static let bundledLight = Bundle.main.url(forResource: "StudioCompanionMarkLight", withExtension: "png")
        .flatMap(NSImage.init(contentsOf:))
    private static let bundledDark = Bundle.main.url(forResource: "StudioCompanionMarkDark", withExtension: "png")
        .flatMap(NSImage.init(contentsOf:))
    static var hasBundledArtwork: Bool { bundledLight != nil && bundledDark != nil }

    private let light: NSImage?
    private let dark: NSImage?

    static func bundled() -> CompanionHeaderMark {
        CompanionHeaderMark(light: bundledLight, dark: bundledDark)
    }

    init(light: NSImage?, dark: NSImage?) {
        self.light = light
        self.dark = dark
        super.init(frame: .zero)
        imageScaling = .scaleProportionallyUpOrDown
        setAccessibilityElement(false)
        updateImage()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateImage()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateImage()
    }

    private func updateImage() {
        let prefersDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        image = (prefersDark ? dark : light)
            ?? NSImage(systemSymbolName: "printer.fill", accessibilityDescription: nil)
    }
}

/// Draws one `CompanionScreen` into a fixed 480 × 420 area (§1.3: the window never grows).
@MainActor enum CompanionScreenView {
    static let size = NSSize(width: 480, height: 420)

    private final class Target: NSObject {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func fire() { action() }
    }
    private static var targets: [ObjectIdentifier: [Target]] = [:]

    static func make(_ screen: CompanionScreen, actions: CompanionScreenActions) -> NSView {
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        var keep: [Target] = []
        func button(_ title: String, primary: Bool = false, link: Bool = false, id: String, _ action: @escaping () -> Void) -> NSButton {
            let target = Target(action); keep.append(target)
            let button: NSButton = primary ? CompanionBrandButton(title: title, target: target, action: #selector(Target.fire))
                                          : NSButton(title: title, target: target, action: #selector(Target.fire))
            if link { button.isBordered = false; button.contentTintColor = CompanionBrand.link; button.font = .systemFont(ofSize: 13) }
            else { button.bezelStyle = .rounded; button.controlSize = .large }
            if let branded = button as? CompanionBrandButton {
                branded.addPrimaryTitle()
                branded.keyEquivalent = "\r"
                branded.focusRingType = .exterior
            }
            button.setAccessibilityIdentifier(id)
            return button
        }
        func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor, id: String? = nil) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = .systemFont(ofSize: size, weight: weight); field.textColor = color; field.alignment = .center
            field.preferredMaxLayoutWidth = 380
            if let id { field.setAccessibilityIdentifier(id) }
            return field
        }
        func symbol(_ name: String, size: CGFloat, color: NSColor) -> NSImageView {
            let view = NSImageView()
            let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
            view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
            view.contentTintColor = color; view.setAccessibilityElement(false)
            return view
        }
        func spinner() -> NSProgressIndicator {
            let view = NSProgressIndicator(); view.style = .spinning; view.controlSize = .regular
            view.startAnimation(nil); view.setAccessibilityIdentifier("companion.spinner")
            return view
        }
        func digits(_ text: String) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            let font = NSFont.monospacedDigitSystemFont(ofSize: 38, weight: .semibold)
            field.alignment = .center
            field.attributedStringValue = NSAttributedString(string: text, attributes: [.kern: 2, .font: font])
            field.setAccessibilityLabel("Pairing code"); field.setAccessibilityIdentifier("companion.pairingCode")
            return field
        }

        var views: [NSView] = []
        var footer: NSView?
        switch screen {
        case .wrongPlace, .anotherCopy, .olderCompanion:
            let text = screen == .wrongPlace ? CompanionWords.wrongPlace : screen == .anotherCopy ? CompanionWords.anotherCopy : CompanionWords.olderCompanion
            views = [symbol("folder", size: 30, color: .secondaryLabelColor), label(text, size: 15, id: "companion.message"),
                     button(CompanionWords.quit, primary: true, id: "companion.quit", actions.quit)]
        case let .gettingReady(problem):
            views = [spinner(), label(CompanionWords.gettingReady, size: 17, weight: .medium, id: "companion.message")]
            if let problem {
                views.append(label(problem == .offline ? CompanionWords.offline : CompanionWords.relayBusy, size: 13,
                                   color: .secondaryLabelColor, id: "companion.detail"))
            }
        case let .code(model):
            views = codeViews(model, label: label, digits: digits, symbol: symbol, spinner: spinner, button: button, actions: actions)
        case .settingUp, .signingOut:
            views = [spinner(),
                     label(screen == .signingOut ? CompanionWords.signingOut : CompanionWords.settingUp,
                           size: 17, weight: .medium, id: "companion.message"),
                     label(CompanionWords.keepOpen, size: 13, color: .secondaryLabelColor, id: "companion.detail")]
        case let .done(awayReady):
            views = [symbol("checkmark.circle.fill", size: 36, color: .systemGreen),
                     label(CompanionWords.allSet, size: 22, weight: .semibold, id: "companion.message"),
                     label(awayReady ? CompanionWords.worksEverywhere : CompanionWords.worksAtHome, size: 13, id: "companion.detail"),
                     label(CompanionWords.keepOn, size: 11, color: .secondaryLabelColor)]
            if !awayReady { views.append(label(CompanionWords.awayLater, size: 11, color: .secondaryLabelColor, id: "companion.awayLater")) }
            views.append(button(CompanionWords.done, primary: true, id: "companion.done", actions.done))
            footer = button(CompanionWords.pairADevice, link: true, id: "companion.pairAnIPad", actions.pairADevice)
        case let .ready(model):
            func accessRow(_ title: String, available: Bool, id: String) -> NSStackView {
                let icon = symbol(available ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                                  size: 15, color: available ? .systemGreen : .systemOrange)
                let name = label(title, size: 13, weight: .medium)
                let status = label(available ? CompanionWords.available : CompanionWords.unavailable,
                                   size: 13, color: .secondaryLabelColor, id: id)
                status.setAccessibilityLabel(title)
                let row = NSStackView(views: [icon, name, status])
                row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 8
                return row
            }
            let local = model.status == .working || model.status == .awayOff
            let access = NSStackView(views: [
                accessRow(CompanionWords.localAccess, available: local, id: "companion.localAccess"),
                accessRow(CompanionWords.nonLocalAccess, available: model.status == .working, id: "companion.nonLocalAccess")
            ])
            access.orientation = .vertical; access.alignment = .leading; access.spacing = 8
            views = [label(model.printerName, size: 22, weight: .semibold, id: "companion.message"),
                     label("Serial ending in \(model.serialSuffix)", size: 12, color: .secondaryLabelColor, id: "companion.printer"),
                     access, button(CompanionWords.pairADevice, primary: true, id: "companion.pairAnIPad", actions.pairADevice)]
            let detail: String?
            switch model.status {
            case .working: detail = nil
            case .printerUnreachable: detail = CompanionWords.connectPrinter
            case .awayOff: detail = CompanionWords.connectMac
            case .serviceUnavailable: detail = CompanionWords.checkService
            }
            if let detail {
                views.insert(label(detail, size: 13, color: .secondaryLabelColor, id: "companion.detail"), at: 3)
                views.append(button(CompanionWords.checkStatus, link: true, id: "companion.refreshStatus", actions.refreshStatus))
            }
            let check = CompanionBrandButton(checkboxWithTitle: CompanionWords.keepAwake, target: nil, action: nil)
            check.rendersCheckbox = true; check.focusRingType = .exterior
            check.state = model.keepAwake ? .on : .off; check.font = .systemFont(ofSize: 12)
            let toggle = Target({ [weak check] in actions.keepAwake(check?.state == .on) }); keep.append(toggle)
            check.target = toggle; check.action = #selector(Target.fire)
            check.setAccessibilityIdentifier("companion.keepAwake")
            footer = check
        case .finishingUpdate:
            views = [spinner(), label(CompanionWords.finishingUpdate, size: 17, weight: .medium, id: "companion.message")]
        case .updateNeedsAttention:
            views = [symbol("exclamationmark.circle", size: 30, color: .systemOrange),
                     label(CompanionWords.updateNeedsAttention, size: 20, weight: .semibold, id: "companion.message"),
                     label(CompanionWords.tryUpdate, size: 13, color: .secondaryLabelColor, id: "companion.detail"),
                     button(CompanionWords.tryAgainAction, primary: true, id: "companion.retrySetup", actions.retrySetup)]
        }
        layout(root, views: views, footer: footer)
        targets[ObjectIdentifier(root)] = keep
        return root
    }

    private static func codeViews(_ model: CompanionCodeScreen, label: (String, CGFloat, NSFont.Weight, NSColor, String?) -> NSTextField,
                                  digits: (String) -> NSTextField, symbol: (String, CGFloat, NSColor) -> NSImageView,
                                  spinner: () -> NSProgressIndicator, button: (String, Bool, Bool, String, @escaping () -> Void) -> NSButton,
                                  actions: CompanionScreenActions) -> [NSView] {
        switch model.line {
        case .starting:
            return [spinner(), label(CompanionWords.startingCode, 17, .medium, .labelColor, "companion.message")]
        case .needsNetwork, .networkUnavailable:
            let denied = model.line == .needsNetwork
            var views: [NSView] = [symbol("wifi.exclamationmark", 30, .secondaryLabelColor),
                    label(denied ? CompanionWords.needsNetwork : CompanionWords.networkUnavailable,
                          15, .regular, .labelColor, "companion.message")]
            if denied {
                views.append(button(CompanionWords.openSettings, true, false, "companion.openSettings", actions.openSettings))
            }
            views.append(button(CompanionWords.tryAgainAction, !denied, denied, "companion.retrySetup", actions.retrySetup))
            return views
        case let .paused(guessing):
            var views: [NSView] = [label(CompanionWords.paused, 20, .semibold, .labelColor, "companion.message")]
            if guessing { views.append(label(CompanionWords.tooManyWrong, 13, .regular, .secondaryLabelColor, "companion.detail")) }
            views.append(button(CompanionWords.showCode, true, false, "companion.showCode", actions.showCode))
            return views
        case .waiting:
            return [label(CompanionWords.paused, 20, .semibold, .labelColor, "companion.message"),
                    label(CompanionWords.newCodeSoon, 13, .regular, .secondaryLabelColor, "companion.detail"), spinner()]
        case .claimed:
            return [spinner(), label(CompanionWords.pairing, 17, .medium, .labelColor, "companion.message")]
        case .pair, .pairAgain, .tryAgain:
            let title: String
            switch model.line {
            case .tryAgain: title = CompanionWords.tryAgain
            case .pairAgain: title = CompanionWords.pairAgain
            default: title = CompanionWords.pairHeading
            }
            let heading = label(title, 22, .semibold, .labelColor, "companion.message")
            let instructions = label(CompanionWords.typeCode, 14, .regular, .secondaryLabelColor, "companion.detail")
            let manual = NSStackView(views: [
                label(CompanionWords.manualCode, 12, .medium, .secondaryLabelColor, nil),
                digits(model.digits ?? "––– –––")
            ])
            manual.orientation = .vertical; manual.alignment = .centerX; manual.spacing = 6
            var views: [NSView] = [heading, instructions]
            if let image = model.scanPayload.flatMap(scanImage) ?? (model.scanPreview ? previewScanImage() : nil) {
                let qr = NSImageView(); qr.image = image; qr.imageScaling = .scaleProportionallyUpOrDown
                qr.wantsLayer = true; qr.layer?.magnificationFilter = .nearest
                qr.setAccessibilityLabel("Pairing scan code"); qr.setAccessibilityIdentifier("companion.scanCode")
                let border = NSView(); border.wantsLayer = true; border.layer?.backgroundColor = NSColor.white.cgColor
                border.layer?.cornerRadius = 8; border.addSubview(qr); qr.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([border.widthAnchor.constraint(equalToConstant: 128), border.heightAnchor.constraint(equalToConstant: 128),
                    qr.centerXAnchor.constraint(equalTo: border.centerXAnchor), qr.centerYAnchor.constraint(equalTo: border.centerYAnchor),
                    qr.widthAnchor.constraint(equalToConstant: 112), qr.heightAnchor.constraint(equalToConstant: 112)])
                let scan = NSStackView(views: [label(CompanionWords.scanCode, 12, .medium, .secondaryLabelColor, nil), border])
                scan.orientation = .vertical; scan.alignment = .centerX; scan.spacing = 8
                let methods = NSStackView(views: [manual, scan])
                methods.orientation = .horizontal; methods.alignment = .centerY; methods.spacing = 38
                views.append(methods)
            } else {
                views.append(manual)
            }
            views.append(label(CompanionWords.sameWiFi, 12, .regular, .secondaryLabelColor, nil))
            if model.firstSetup { views.append(label(CompanionWords.allowPrompt, 12, .regular, .secondaryLabelColor, nil)) }
            return views
        }
    }

    /// The live QR stays in memory only. Its payload is never an accessibility value or a log.
    static func scanImage(_ payload: StudioPairingScanPayload) -> NSImage? {
        scanImage(data: Data(payload.encoded.utf8))
    }

    /// Not a pairing envelope; safe to show in the existing offline whole-window QA captures.
    static func previewScanImage() -> NSImage? {
        scanImage(data: Data("Studio pairing preview".utf8))
    }

    private static func scanImage(data: Data) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let image = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: 128, height: 128))
    }

    /// Header (icon and name) always in the same place; the screen's column centred below it.
    private static func layout(_ root: NSView, views: [NSView], footer: NSView?) {
        let icon = CompanionHeaderMark.bundled()
        let title = NSTextField(labelWithString: CompanionWords.appName); title.font = .systemFont(ofSize: 15, weight: .semibold)
        let header = NSStackView(views: [icon, title]); header.orientation = .horizontal; header.spacing = 10; header.alignment = .centerY
        let column = NSStackView(views: views); column.orientation = .vertical; column.alignment = .centerX; column.spacing = 14
        for view in [header, column] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        var constraints = [icon.widthAnchor.constraint(equalToConstant: 30), icon.heightAnchor.constraint(equalToConstant: 30),
                           header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
                           header.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
                           column.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                           column.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: 14),
                           column.widthAnchor.constraint(lessThanOrEqualToConstant: 400)]
        if let footer {
            footer.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(footer)
            constraints += [footer.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20)]
        }
        NSLayoutConstraint.activate(constraints)
    }

    static func release(_ view: NSView) { targets[ObjectIdentifier(view)] = nil }
}

/// The Studio Companion window: a fixed-size renderer of `CompanionSetupFlow` (M0-M8).
/// Closing the window quits the app; the services keep running.
@MainActor final class CompanionSetupWindow: NSWindowController, NSWindowDelegate, NSApplicationDelegate, NSMenuItemValidation {
    private let flow: CompanionSetupFlow
    private var content: NSView?
    private var statusTimer: Timer?
    private var activeObserver: NSObjectProtocol?

    static func run(preview: CompanionSetupPreview? = nil) -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let environment: any CompanionSetupEnvironment = preview.map { CompanionPreviewEnvironment(preview: $0) } ?? CompanionLiveEnvironment()
        let owner = CompanionSetupWindow(flow: CompanionSetupFlow(environment: environment))
        app.delegate = owner; app.finishLaunching()
        owner.installMenu(); owner.showWindow(nil)
        owner.flow.open()
        if let window = owner.window { app.runModal(for: window) }
        app.delegate = nil
        return 0
    }

    init(flow: CompanionSetupFlow) {
        self.flow = flow
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: CompanionScreenView.size),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = Self.windowTitle
        window.isReleasedWhenClosed = false
        window.setAccessibilityIdentifier("companion.setup")
        super.init(window: window)
        window.delegate = self
        if let image = Bundle.main.url(forResource: "StudioCompanion", withExtension: "png").flatMap(NSImage.init(contentsOf:)) {
            NSApplication.shared.applicationIconImage = image
        }
        flow.onChange = { [weak self] screen in self?.render(screen) }
        render(flow.screen)
        window.center(); window.makeKeyAndOrderFront(nil); NSApplication.shared.activate(ignoringOtherApps: true)
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flow.becameActive() }
        }
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let flow = self?.flow else { return }
                Task { await flow.refreshStatus() }
            }
        }
        statusTimer = timer
        RunLoop.main.add(timer, forMode: .modalPanel)
    }
    required init?(coder: NSCoder) { fatalError("Not supported") }

    private func render(_ screen: CompanionScreen) {
        guard let window else { return }
        if let old = content { CompanionScreenView.release(old) }
        var actions = CompanionScreenActions()
        actions.quit = { [weak self] in self?.window?.close() }
        actions.done = { [weak self] in self?.window?.close() }
        actions.openSettings = {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") { NSWorkspace.shared.open(url) }
        }
        actions.showCode = { [weak self] in self?.flow.showACode() }
        actions.pairADevice = { [weak self] in self?.flow.pairADevice() }
        actions.retrySetup = { [weak self] in self?.flow.retrySetup() }
        actions.refreshStatus = { [weak self] in
            Task {
                guard let self, let button = self.content?.descendant("companion.refreshStatus") as? NSButton else { return }
                button.isEnabled = false
                defer { button.isEnabled = true }
                await self.flow.refreshStatus()
            }
        }
        actions.keepAwake = { [weak self] value in self?.flow.setKeepAwake(value) }
        let view = CompanionScreenView.make(screen, actions: actions)
        content = view; window.contentView = view
        window.setContentSize(CompanionScreenView.size)
        if let message = view.descendant("companion.message") { NSAccessibility.post(element: message, notification: .valueChanged) }
    }

    func windowWillClose(_ notification: Notification) {
        statusTimer?.invalidate(); statusTimer = nil
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        flow.close(); NSApplication.shared.stopModal()
    }

    @objc private func quit() { window?.close() }
    static var windowTitle: String {
        releaseDisplayVersion.map { "\(CompanionWords.appName) \($0)" } ?? CompanionWords.appName
    }

    private static var releaseDisplayVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "StudioReleaseDisplayVersion") as? String
    }

    @objc private func about() {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        options[.applicationVersion] = Self.releaseDisplayVersion
        NSApplication.shared.orderFrontStandardAboutPanel(options)
    }
    @objc private func signOutAll() {
        let alert = NSAlert()
        alert.messageText = CompanionWords.signOutTitle; alert.informativeText = CompanionWords.signOutMessage
        alert.addButton(withTitle: CompanionWords.signOut); alert.addButton(withTitle: CompanionWords.cancel)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { [weak self] in
            guard let self, !(await self.flow.signOutAll()), let window = self.window, window.isVisible else { return }
            let result = NSAlert()
            result.messageText = CompanionWords.signOutFailure
            _ = await result.beginSheetModal(for: window)
        }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(signOutAll) { if case .ready = flow.screen { return true }; return false }
        return true
    }

    private func installMenu() {
        let menu = NSMenu(), appItem = NSMenuItem(), editItem = NSMenuItem()
        let appMenu = NSMenu(title: CompanionWords.appName)
        let about = NSMenuItem(title: "About \(CompanionWords.appName)", action: #selector(about), keyEquivalent: ""); about.target = self
        let signOut = NSMenuItem(title: CompanionWords.signOutMenu, action: #selector(signOutAll), keyEquivalent: ""); signOut.target = self
        let quit = NSMenuItem(title: "Quit \(CompanionWords.appName)", action: #selector(quit), keyEquivalent: "q"); quit.target = self
        appMenu.addItem(about); appMenu.addItem(.separator()); appMenu.addItem(signOut); appMenu.addItem(.separator()); appMenu.addItem(quit)
        appItem.submenu = appMenu; menu.addItem(appItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: NSSelectorFromString("copy:"), keyEquivalent: "c")
        editItem.submenu = edit; menu.addItem(editItem); NSApplication.shared.mainMenu = menu
    }
}

extension NSView {
    func descendant(_ identifier: String) -> NSView? {
        if accessibilityIdentifier() == identifier { return self }
        for child in subviews { if let found = child.descendant(identifier) { return found } }
        return nil
    }
}
