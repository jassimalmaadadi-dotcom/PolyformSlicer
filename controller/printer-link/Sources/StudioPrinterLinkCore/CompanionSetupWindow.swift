import AppKit
import Foundation

/// What the screen's buttons do. The renderer itself holds no state.
@MainActor struct CompanionScreenActions {
    var quit: () -> Void = {}
    var showApplications: () -> Void = {}
    var updates: () -> Void = {}
    var installUpdate: () -> Void = {}
    var recheckUpdate: () -> Void = {}
    var revealUpdated: () -> Void = {}
    var openSettings: () -> Void = {}
    var showCode: () -> Void = {}
    var pairADevice: () -> Void = {}
    var pairMobile: (CompanionMobileDevice) -> Void = { _ in }
    var cancelDevicePairing: () -> Void = {}
    var pairingAnotherDevice = false
    var retrySetup: () -> Void = {}
    var refreshStatus: () -> Void = {}
    var addPrinter: () -> Void = {}
    var disablePrinting: () -> Void = {}
    var reviewActivity: () -> Void = {}
    var detailsExpanded = false
    var toggleDetails: () -> Void = {}
    var done: () -> Void = {}
    var viewConnections: () -> Void = {}
    var keepAwake: (Bool) -> Void = { _ in }
}

/// A disclosure with a single keyboard stop and a clickable text label.
@MainActor private final class CompanionDetailsButton: NSButton {
    override func keyDown(with event: NSEvent) {
        // Standard disclosure navigation, in addition to NSButton's Space activation.
        if event.keyCode == 123 || event.keyCode == 124 {
            let expand = event.keyCode == 124
            if expand != isAccessibilityExpanded() { performClick(nil) }
        } else {
            super.keyDown(with: event)
        }
    }
}

/// A static NSTextField derives its value from the displayed string even after
/// setAccessibilityValue. Read leading zeros as separate digits for VoiceOver.
@MainActor private final class CompanionCodeDigits: NSTextField {
    override func accessibilityValue() -> String? {
        stringValue.filter(\.isNumber).map(String.init).joined(separator: " ")
    }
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

/// The setup screens use a compact window. Opening details gives the printer list room to grow.
@MainActor enum CompanionScreenView {
    static let size = NSSize(width: 480, height: 420)

    private final class Target: NSObject {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func fire() { action() }
    }
    private static var targets: [ObjectIdentifier: [Target]] = [:]

    static func make(_ screen: CompanionScreen, actions: CompanionScreenActions,
                     maximumHeight: CGFloat = 720) -> NSView {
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
            let field = CompanionCodeDigits(labelWithString: text)
            let font = NSFont.monospacedDigitSystemFont(ofSize: 38, weight: .semibold)
            field.alignment = .center
            field.attributedStringValue = NSAttributedString(string: text, attributes: [.kern: 2, .font: font])
            field.setAccessibilityLabel("Pairing code"); field.setAccessibilityIdentifier("companion.pairingCode")
            return field
        }

        func deviceRows(firstSetup: Bool = false, _ connection: (CompanionMobileDevice) -> CompanionServiceStatus.DeviceRow) -> NSStackView {
            let devices = NSStackView()
            devices.orientation = .vertical; devices.alignment = .leading; devices.spacing = 8
            for device in CompanionMobileDevice.allCases {
                let state = connection(device)
                let value = state.title
                let icon = symbol(device == .ipad ? "ipad" : "iphone", size: 20, color: .labelColor)
                icon.widthAnchor.constraint(equalToConstant: 25).isActive = true
                let name = label(device.rawValue, size: 16, weight: .semibold)
                name.alignment = .left
                name.widthAnchor.constraint(equalToConstant: 56).isActive = true
                let status = label(value, size: 13, weight: .medium, color: state == .connected ? CompanionBrand.connectedText : .secondaryLabelColor,
                                   id: "companion.connection." + device.rawValue)
                status.setAccessibilityLabel(device.rawValue + " connection to this Mac")
                status.setAccessibilityValue(value)
                if state == .checkApp {
                    let help = "Open Polyform Slicer on your " + device.rawValue + " to check its existing pairing with this Mac."
                    status.toolTip = help
                    status.setAccessibilityHelp(help)
                }
                let spacer = NSView()
                let row = NSStackView(views: [icon, name, status, spacer])
                row.spacing = 8; row.alignment = .centerY
                row.widthAnchor.constraint(equalToConstant: 372).isActive = true
                row.heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
                if state == .notPaired {
                    let title = firstSetup ? device.rawValue + " steps" : device.pairTitle
                    let pair = button(title, id: "companion.pair" + device.rawValue) { actions.pairMobile(device) }
                    if firstSetup { pair.setAccessibilityHelp("Show instructions for this device using the same pairing code.") }
                    pair.controlSize = .regular
                    row.addArrangedSubview(pair)
                }
                devices.addArrangedSubview(row)
            }
            return devices
        }

        var views: [NSView] = []
        var footer: NSView?
        switch screen {
        case .wrongPlace, .anotherCopy, .olderCompanion:
            let text = screen == .wrongPlace ? CompanionWords.wrongPlace : screen == .anotherCopy ? CompanionWords.anotherCopy : CompanionWords.olderCompanion
            views = [symbol("folder", size: 30, color: .secondaryLabelColor), label(text, size: 15, id: "companion.message")]
            if screen == .wrongPlace {
                views.append(button("Open Applications", primary: true, id: "companion.openApplications", actions.showApplications))
            }
            views.append(button(CompanionWords.quit, primary: screen != .wrongPlace, link: screen == .wrongPlace,
                                id: "companion.quit", actions.quit))
        case let .gettingReady(problem):
            views = [spinner(), label(CompanionWords.gettingReady, size: 17, weight: .medium, id: "companion.message")]
            if let problem {
                views.append(label(problem == .offline ? CompanionWords.offline : CompanionWords.relayBusy, size: 13,
                                   color: .secondaryLabelColor, id: "companion.detail"))
                views.append(label(CompanionWords.localOnly, size: 13, id: "companion.localOnly"))
            }
        case let .code(model):
            views = codeViews(model, label: label, digits: digits, symbol: symbol, spinner: spinner, button: button, actions: actions)
            if (model.device != nil || actions.pairingAnotherDevice) && model.line != .claimed {
                let back = button(model.firstSetup ? "Back to devices" : CompanionWords.cancel,
                                  link: true, id: "companion.cancelPairing", actions.cancelDevicePairing)
                back.keyEquivalent = "\u{1b}"
                back.keyEquivalentModifierMask = []
                footer = back
            } else if model.firstSetup && model.digits != nil {
                footer = deviceRows(firstSetup: true) { _ in .notPaired }
            }
        case .settingUp, .signingOut:
            views = [spinner(),
                     label(screen == .signingOut ? CompanionWords.signingOut : CompanionWords.settingUp,
                           size: 17, weight: .medium, id: "companion.message"),
                     label(CompanionWords.keepOpen, size: 13, color: .secondaryLabelColor, id: "companion.detail")]
        case let .done(awayReady, receiptConfirmed):
            views = [symbol(receiptConfirmed ? "checkmark.circle.fill" : "questionmark.circle", size: 36,
                            color: receiptConfirmed ? .systemGreen : .secondaryLabelColor),
                     label(receiptConfirmed ? CompanionWords.allSet : "Setup sent", size: 22, weight: .semibold, id: "companion.message"),
                     label(receiptConfirmed ? (awayReady ? CompanionWords.worksEverywhere : CompanionWords.worksAtHome)
                                            : "Open Polyform Slicer on your device to check that it saved the setup.", size: 13, id: "companion.detail"),
                     label(CompanionWords.keepOn, size: 12, color: .secondaryLabelColor)]
            if !awayReady { views.append(label(CompanionWords.awayLater, size: 13, weight: .medium, id: "companion.awayLater")) }
            views.append(label(CompanionWords.backgroundService, size: 13, id: "companion.backgroundService"))
            views.append(label(CompanionWords.reopenStatus, size: 12, color: .secondaryLabelColor, id: "companion.reopenStatus"))
            views.append(button(receiptConfirmed ? CompanionWords.finishSetup : "Close", primary: true,
                                id: "companion.done", actions.done))
            let shortcuts = NSStackView(views: [
                button("View connections", link: true, id: "companion.viewConnections", actions.viewConnections),
                button(CompanionWords.pairADevice, link: true, id: "companion.pairAnIPad", actions.pairADevice)
            ])
            shortcuts.spacing = 24
            footer = shortcuts
        case let .ready(model):
            let target = Target(actions.toggleDetails); keep.append(target)
            let disclosure = CompanionDetailsButton(title: CompanionWords.connectionDetails, target: target, action: #selector(Target.fire))
            disclosure.isBordered = false; disclosure.focusRingType = .exterior
            disclosure.image = NSImage(systemSymbolName: actions.detailsExpanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
            disclosure.imagePosition = .imageLeading
            disclosure.font = .systemFont(ofSize: 13, weight: .medium)
            disclosure.setAccessibilityIdentifier("companion.connectionDetails")
            disclosure.setAccessibilityRole(.disclosureTriangle)
            disclosure.setAccessibilityLabel(CompanionWords.connectionDetails)
            disclosure.setAccessibilityExpanded(actions.detailsExpanded)
            let separator = NSBox(); separator.boxType = .separator
            separator.widthAnchor.constraint(equalToConstant: 372).isActive = true
            let hasPairButton = CompanionMobileDevice.allCases.contains { model.status.row(for: $0) == .notPaired }
            let pairAnother = button("Pair another device…", link: true, id: "companion.pairAnother", actions.pairADevice)
            views = [label(CompanionWords.deviceConnections, size: 20, weight: .semibold, id: "companion.message"),
                     deviceRows(model.status.row(for:))]
            if !hasPairButton { views.append(pairAnother) }
            views.append(separator)
            let relay = model.status.relay
            let value = relay == .connected ? CompanionWords.serviceReady : relay == .disconnected
                ? CompanionWords.serviceNotReady : CompanionWords.unconfirmed
            let name = label(CompanionWords.nonLocalService, size: 13, weight: .medium)
            let state = label(value, size: 13, color: .secondaryLabelColor, id: "companion.nonLocalAccess")
            state.setAccessibilityLabel(CompanionWords.nonLocalService)
            state.setAccessibilityValue(value)
            let refresh = button(CompanionWords.checkStatus, link: true, id: "companion.refreshStatus", actions.refreshStatus)
            refresh.keyEquivalent = "r"
            refresh.keyEquivalentModifierMask = [.command]
            refresh.toolTip = "Check connections again (⌘R)"
            let service = NSStackView(views: [name, NSView(), state])
            service.spacing = 6
            service.widthAnchor.constraint(equalToConstant: 372).isActive = true
            if actions.detailsExpanded {
                let panel = FleetPanel(model: model, maximumHeight: max(70, min(maximumHeight, 720) - 334))
                views.append(panel)
                if hasPairButton { views.append(pairAnother) }
                root.setFrameSize(NSSize(width: size.width, height: max(size.height, panel.visibleHeight + 334)))
            } else {
                let summary = model.printerOverview
                let title = NSTextField(labelWithString: summary.name)
                title.font = .systemFont(ofSize: 13, weight: .medium)
                title.lineBreakMode = .byTruncatingMiddle
                title.setAccessibilityIdentifier("companion.printerOverview")
                title.toolTip = summary.name
                title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                let status = NSTextField(labelWithString: summary.state)
                status.font = .systemFont(ofSize: 13)
                status.textColor = .secondaryLabelColor
                status.setAccessibilityIdentifier("companion.printerOverviewState")
                status.setAccessibilityLabel(summary.name + " status")
                status.setAccessibilityValue(summary.state)
                status.setContentCompressionResistancePriority(.required, for: .horizontal)
                let printer = NSStackView(views: [title, NSView(), status])
                printer.widthAnchor.constraint(equalToConstant: 372).isActive = true
                views.append(printer)
            }
            views.append(service)
            if !actions.detailsExpanded {
                if !model.status.recoveries.isEmpty {
                    views.append(button("Check an earlier print or file…", link: true, id: "companion.reviewActivity", actions.reviewActivity))
                } else if let advice = model.connectionAdvice {
                    views.append(label(advice, size: 13, color: .secondaryLabelColor, id: "companion.connectionAdvice"))
                }
            }
            let add = button("Add printer…", link: true, id: "companion.addPrinter", actions.addPrinter)
            add.setAccessibilityHelp("Enable printing and files for another printer without changing your main printer.")
            let controls = NSStackView(views: [disclosure, NSView(), add, refresh])
            controls.spacing = 12
            controls.widthAnchor.constraint(equalToConstant: 372).isActive = true
            views.append(controls)
            let check = CompanionBrandButton(checkboxWithTitle: CompanionWords.keepAwake, target: nil, action: nil)
            check.rendersCheckbox = true; check.focusRingType = .exterior
            check.state = model.keepAwake ? .on : .off; check.font = .systemFont(ofSize: 12)
            let toggle = Target({ [weak check] in actions.keepAwake(check?.state == .on) }); keep.append(toggle)
            check.target = toggle; check.action = #selector(Target.fire)
            check.setAccessibilityIdentifier("companion.keepAwake")
            if actions.detailsExpanded {
                let disable = button("Disable printing and files…", link: true, id: "companion.disablePrinting", actions.disablePrinting)
                let settings = NSStackView(views: [check, disable])
                settings.spacing = 14
                footer = settings
            } else {
                let updates = button("Updates…", link: true, id: "companion.updates", actions.updates)
                updates.setAccessibilityHelp("Check for updates or change automatic updates.")
                let settings = NSStackView(views: [check, updates])
                settings.spacing = 18
                footer = settings
            }
        case let .upgrade(state):
            func heading(_ text: String) -> NSTextField {
                label(text, size: 20, weight: .semibold, id: "companion.message")
            }
            func guidance(_ text: String) -> NSTextField {
                label(text, size: 14, color: .secondaryLabelColor, id: "companion.detail")
            }
            let quit = button("Quit This Copy", id: "companion.quit", actions.quit)
            quit.keyEquivalent = "\u{1b}"
            quit.keyEquivalentModifierMask = []
            switch state {
            case .checking:
                views = [spinner(), heading("Checking both copies…"), guidance("Your installed Companion will stay in place while we check the update."), quit]
            case let .review(previous, next):
                // No default Return action on an operation that stops services.
                views = [heading("Update Companion to build \(next)?"),
                         guidance("Build \(previous) is installed. Close its window and finish printing first. The update briefly pauses connections, keeps your printers and pairings, and saves the previous app for recovery."),
                         button("Install Update", id: "companion.installUpdate", actions.installUpdate), quit]
            case .applying:
                views = [spinner(), heading("Updating Companion…"),
                         guidance("Keep this window open. Companion will check the updated services and restore the previous copy if startup fails.")]
            case let .installed(build):
                views = [symbol("checkmark.circle.fill", size: 34, color: CompanionBrand.connectedText),
                         heading("Build \(build) is installed"),
                         guidance("The services restarted. Open the updated app at its original location. You can remove only the separate update copy after you quit it."),
                         button("Show Updated App", primary: true, id: "companion.revealUpdated", actions.revealUpdated), quit]
            case let .problem(problem):
                views = [heading("Check your Companion update"), guidance(problem.message)]
                if ![.notNewer, .recovery, .archive, .untrusted, .incomplete].contains(problem) {
                    views.append(button("Check Again", id: "companion.recheckUpdate", actions.recheckUpdate))
                }
                views.append(quit)
            case .replaced:
                views = [heading("Restore your previous Companion"),
                         guidance("This copy does not match the saved installation. Restore the exact original app at this location, then open the new copy separately in Applications. Keep your saved setup. Contact support if the original is missing."), quit]
            }
        case .finishingUpdate:
            views = [spinner(), label(CompanionWords.finishingUpdate, size: 17, weight: .medium, id: "companion.message")]
        case .updateNeedsAttention:
            views = [symbol("exclamationmark.circle", size: 30, color: .systemOrange),
                     label(CompanionWords.updateNeedsAttention, size: 20, weight: .semibold, id: "companion.message"),
                     label(CompanionWords.tryUpdate, size: 13, color: .secondaryLabelColor, id: "companion.detail"),
                     button(CompanionWords.tryAgainAction, primary: true, id: "companion.retrySetup", actions.retrySetup)]
        }
        layout(root, views: views, footer: footer, expanded: views.contains(where: { $0 is FleetPanel }))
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
            let heading = label(model.line == .pair ? model.device?.pairTitle ?? title : title,
                                22, .semibold, .labelColor, "companion.message")
            let message = model.device?.pairingInstructions ?? "Open Polyform Slicer. " + CompanionWords.awayPath
            let code = digits(model.digits ?? "––– –––")
            var views: [NSView] = [heading]
            if let computerName = model.computerName {
                let name = NSTextField(labelWithString: computerName)
                name.font = .systemFont(ofSize: 14, weight: .semibold)
                name.lineBreakMode = .byTruncatingMiddle
                name.widthAnchor.constraint(lessThanOrEqualToConstant: 372).isActive = true
                name.toolTip = computerName
                name.setAccessibilityIdentifier("companion.computerName")
                name.setAccessibilityLabel("Mac to select")
                name.setAccessibilityValue(computerName)
                let offer = NSStackView(views: [name, code])
                offer.orientation = .vertical
                offer.alignment = .centerX
                offer.spacing = 3
                views.append(offer)
            } else {
                views.append(code)
            }
            if let recovery = model.recovery {
                views.append(label(recovery, 13, .medium, .labelColor, "companion.recovery"))
            }
            views.append(label(message, 14, .regular, .labelColor, "companion.detail"))
            let printerStep = model.firstSetup && model.recovery == nil ? CompanionWords.firstPrinter + "\n" : ""
            views.append(label(printerStep + CompanionWords.enterCode, 13, .regular, .labelColor, "companion.codeInstructions"))
            views.append(label(CompanionWords.sameWiFi, 12, .regular, .secondaryLabelColor, "companion.sameNetwork"))
            if model.firstSetup && model.recovery == nil {
                let help = model.device == nil ? CompanionWords.localOnly : CompanionWords.allowPrompt
                views.append(label(help, 12, .regular, .secondaryLabelColor, "companion.setupHint"))
            }
            return views
        }
    }

    /// Header (icon and name) always in the same place; the screen's column centred below it.
    private static func layout(_ root: NSView, views: [NSView], footer: NSView?, expanded: Bool) {
        let icon = CompanionHeaderMark.bundled()
        let title = NSTextField(labelWithString: CompanionWords.appName); title.font = .systemFont(ofSize: 15, weight: .semibold)
        let header = NSStackView(views: [icon, title]); header.orientation = .horizontal; header.spacing = 10; header.alignment = .centerY
        let column = NSStackView(views: views); column.orientation = .vertical; column.alignment = .centerX
        column.spacing = expanded || views.count >= 6 ? 10 : 14
        for view in [header, column] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        var constraints = [icon.widthAnchor.constraint(equalToConstant: 30), icon.heightAnchor.constraint(equalToConstant: 30),
                           header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
                           header.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
                           column.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                           column.widthAnchor.constraint(lessThanOrEqualToConstant: 400)]
        if let footer {
            footer.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(footer)
            constraints += [footer.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20)]
        }
        if expanded {
            constraints.append(column.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 18))
        } else {
            // Centre in the available space. The two device rows need more room
            // than the single row of shortcuts after pairing.
            let body = NSLayoutGuide()
            root.addLayoutGuide(body)
            constraints += [body.topAnchor.constraint(equalTo: header.bottomAnchor),
                            body.bottomAnchor.constraint(equalTo: footer?.topAnchor ?? root.bottomAnchor),
                            body.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                            body.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                            column.centerYAnchor.constraint(equalTo: body.centerYAnchor)]
        }
        NSLayoutConstraint.activate(constraints)
    }

    static func release(_ view: NSView) { targets[ObjectIdentifier(view)] = nil }
}

/// A flipped document keeps the beginning of the list at the top, including on refresh.
@MainActor private final class FleetDocument: NSView {
    override var isFlipped: Bool { true }
}

@MainActor private final class FleetPanel: NSScrollView {
    let visibleHeight: CGFloat

    init(model: CompanionReadyScreen, maximumHeight: CGFloat) {
        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 6

        func text(_ value: String, size: CGFloat, weight: NSFont.Weight = .regular,
                  color: NSColor = .labelColor, id: String? = nil) -> NSTextField {
            let field = NSTextField(labelWithString: value)
            field.font = .systemFont(ofSize: size, weight: weight)
            field.textColor = color
            field.lineBreakMode = .byTruncatingTail
            field.toolTip = value
            if let id { field.setAccessibilityIdentifier(id) }
            return field
        }
        func section(_ title: String) {
            let field = text(title, size: 12, weight: .semibold, color: .secondaryLabelColor)
            rows.addArrangedSubview(field)
        }
        func row(_ leading: NSView, value: String, id: String, description: String,
                 color: NSColor = .secondaryLabelColor, printerStatus: Bool = false) {
            let trailing = text(value, size: 13, weight: .medium, color: color, id: id)
            trailing.alignment = .right
            // Duplicate selections end with their LAN address. Preserve both ends
            // even when the printer has a long name.
            if !printerStatus { trailing.lineBreakMode = .byTruncatingMiddle }
            trailing.setAccessibilityLabel(description)
            trailing.setAccessibilityValue(value)
            let line = NSStackView(views: [leading, NSView(), trailing])
            line.spacing = 8
            line.alignment = .centerY
            line.widthAnchor.constraint(equalToConstant: 344).isActive = true
            line.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
            leading.setContentCompressionResistancePriority(printerStatus ? .defaultLow : .required, for: .horizontal)
            trailing.setContentCompressionResistancePriority(printerStatus ? .required : .defaultLow, for: .horizontal)
            rows.addArrangedSubview(line)
        }
        func printer(name: String, address: String, status: String, nameID: String, stateID: String,
                     color: NSColor = .secondaryLabelColor) {
            let heading = text(name, size: 14, weight: .semibold, id: nameID)
            let subtitle = text(address, size: 11, color: .secondaryLabelColor)
            let identity = NSStackView(views: [heading, subtitle])
            identity.orientation = .vertical
            identity.alignment = .leading
            identity.spacing = 1
            heading.widthAnchor.constraint(lessThanOrEqualTo: identity.widthAnchor).isActive = true
            row(identity, value: status, id: stateID, description: name + " status", color: color, printerStatus: true)
        }

        section(model.status.fleet?.lastKnown == true ? "Last known printers" : "Printers")
        if let fleet = model.status.fleet {
            for (index, member) in fleet.printers.enumerated() {
                let color: NSColor
                switch member.state {
                case .connected, .idle, .finished, .printing, .preparing: color = CompanionBrand.connectedText
                case .failed, .paused: color = .labelColor
                case .offline, .unknown: color = .secondaryLabelColor
                }
                let availability = member.printFilesEnabled.map { $0 ? " · Printing and files enabled" : " · Monitoring only" } ?? ""
                printer(name: member.name, address: member.host + availability, status: member.state.title,
                        nameID: "companion.printer." + String(index), stateID: "companion.printerStatus." + String(index),
                        color: color)
            }
            if fleet.printers.isEmpty { rows.addArrangedSubview(text("No linked printers", size: 13)) }
        } else {
            let status: String
            switch model.status.printer {
            case .unknown: status = CompanionWords.unconfirmed
            case .receivingUpdates: status = CompanionWords.receiving
            case .waitingForUpdate: status = CompanionWords.waitingForUpdate
            }
            printer(name: model.printerName, address: "Serial ending in " + model.serialSuffix, status: status,
                    nameID: "companion.printer", stateID: "companion.localAccess")
            if model.status.printer == .waitingForUpdate {
                rows.addArrangedSubview(text(CompanionWords.directConnection, size: 12, color: .secondaryLabelColor,
                                             id: "companion.detail"))
            }
        }

        let divider = NSBox()
        divider.boxType = .separator
        divider.widthAnchor.constraint(equalToConstant: 344).isActive = true
        rows.addArrangedSubview(divider)
        rows.setCustomSpacing(10, after: divider)
        section("Selected printer")
        for kind in CompanionMobileDevice.allCases {
            let selections = model.status.fleet?.devices.filter { $0.kind == kind } ?? []
            let baseID = "companion.selection." + kind.rawValue
            if let fleet = model.status.fleet, !selections.isEmpty {
                for (index, device) in selections.enumerated() {
                    let title = selections.count == 1 ? kind.rawValue : kind.rawValue + " " + String(index + 1)
                    row(text(title, size: 13), value: fleet.selectionLabel(for: device), id: baseID + "." + String(index),
                        description: title + " selected printer")
                }
            } else {
                let value = model.status.row(for: kind) == .pairedOffline ? "Offline" : "Selection not reported"
                row(text(kind.rawValue, size: 13), value: value, id: baseID, description: kind.rawValue + " selected printer")
            }
        }
        let height = ceil(rows.fittingSize.height) + 24
        visibleHeight = min(height, maximumHeight)
        super.init(frame: NSRect(x: 0, y: 0, width: 372, height: visibleHeight))
        setAccessibilityIdentifier("companion.fleetScroll")
        setAccessibilityLabel("Printer status and device selections")
        hasVerticalScroller = height > visibleHeight
        autohidesScrollers = true
        scrollerStyle = .overlay
        drawsBackground = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        let document = FleetDocument(frame: NSRect(x: 0, y: 0, width: 372, height: height))
        rows.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(rows)
        NSLayoutConstraint.activate([rows.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 14),
                                     rows.topAnchor.constraint(equalTo: document.topAnchor, constant: 12),
                                     widthAnchor.constraint(equalToConstant: 372),
                                     heightAnchor.constraint(equalToConstant: visibleHeight)])
        documentView = document
        updateColor()
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { hasVerticalScroller }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.06).cgColor
        }
    }
}

/// The Studio Companion window renders `CompanionSetupFlow` (M0-M8).
/// Closing the window quits the app; the services keep running.
@MainActor final class CompanionSetupWindow: NSWindowController, NSWindowDelegate, NSApplicationDelegate, NSMenuItemValidation {
    private let flow: CompanionSetupFlow
    private var content: NSView?
    private var detailsExpanded = false
    private var pairingReturnID: String?
    static let statusRefreshInterval: TimeInterval = 3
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
        let timer = Timer(timeInterval: Self.statusRefreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshVisibleStatus() }
        }
        statusTimer = timer
        RunLoop.main.add(timer, forMode: .modalPanel)
    }
    required init?(coder: NSCoder) { fatalError("Not supported") }

    func refreshVisibleStatus() {
        guard let window, window.isVisible, !window.isMiniaturized, case .ready = flow.screen else { return }
        Task { await flow.refreshStatus() }
    }

    private func render(_ screen: CompanionScreen) {
        guard let window else { return }
        let focusedID = (window.firstResponder as? NSView)?.accessibilityIdentifier()
        let oldScroll = (content?.descendant("companion.fleetScroll") as? NSScrollView)?.contentView.bounds.origin
        let oldHeading = (content?.descendant("companion.message") as? NSTextField)?.stringValue
        if let old = content { CompanionScreenView.release(old) }
        var actions = CompanionScreenActions()
        actions.quit = { [weak self] in self?.quit() }
        actions.updates = { [weak self] in self?.showUpdates(check: false) }
        actions.installUpdate = { [weak self] in self?.flow.installReviewedUpdate() }
        actions.recheckUpdate = { [weak self] in self?.flow.checkUpdateAgain() }
        actions.revealUpdated = { [weak self] in
            guard let self, let location = flow.updatedLocation else { return }
            NSWorkspace.shared.activateFileViewerSelecting([location])
        }
        window.standardWindowButton(.closeButton)?.isEnabled = !flow.installingUpdate
        actions.done = { [weak self] in self?.window?.close() }
        actions.viewConnections = { [weak self] in Task { await self?.flow.viewConnections() } }
        actions.showApplications = { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true)) }
        actions.openSettings = {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") { NSWorkspace.shared.open(url) }
        }
        actions.showCode = { [weak self] in self?.flow.showACode() }
        actions.pairADevice = { [weak self] in
            self?.pairingReturnID = "companion.pairAnother"
            self?.flow.pairADevice()
        }
        actions.pairMobile = { [weak self] device in
            self?.pairingReturnID = "companion.pair" + device.rawValue
            self?.flow.pairADevice(device)
        }
        actions.pairingAnotherDevice = flow.pairingAnotherDevice
        actions.cancelDevicePairing = { [weak self] in self?.flow.cancelDevicePairing() }
        actions.detailsExpanded = detailsExpanded
        actions.toggleDetails = { [weak self] in
            guard let self, case .ready = self.flow.screen else { return }
            self.detailsExpanded.toggle()
            self.render(self.flow.screen)
        }
        actions.retrySetup = { [weak self] in self?.flow.retrySetup() }
        actions.addPrinter = { [weak self] in Task { await self?.addPrinter() } }
        actions.disablePrinting = { [weak self] in Task { await self?.disablePrinting() } }
        actions.reviewActivity = { [weak self] in Task { await self?.reviewActivity() } }
        actions.refreshStatus = { [weak self] in
            Task {
                guard let self, let button = self.content?.descendant("companion.refreshStatus") as? NSButton,
                      button.title == CompanionWords.checkStatus else { return }
                // Disabling a focused NSButton moves keyboard focus away before
                // the status refresh can restore it. The flow coalesces requests.
                button.title = "Checking…"
                defer { button.title = CompanionWords.checkStatus }
                await self.flow.refreshStatus()
            }
        }
        actions.keepAwake = { [weak self] value in self?.flow.setKeepAwake(value) }
        let display = window.screen ?? NSScreen.main
        let maximumHeight = display.map { window.contentRect(forFrameRect: $0.visibleFrame).height } ?? 720
        let view = CompanionScreenView.make(screen, actions: actions, maximumHeight: maximumHeight)
        let desiredSize = view.frame.size
        let previousFrame = window.frame
        content = view; window.contentView = view
        if window.contentLayoutRect.size != desiredSize {
            let height = window.frameRect(forContentRect: NSRect(origin: .zero, size: desiredSize)).height
            var target = NSRect(x: previousFrame.minX, y: previousFrame.maxY - height, width: desiredSize.width, height: height)
            if let visible = display?.visibleFrame {
                target.origin.y = min(max(target.minY, visible.minY), visible.maxY - target.height)
            }
            window.setFrame(window.constrainFrameRect(target, to: display), display: true)
        }
        if let oldScroll, let scroll = view.descendant("companion.fleetScroll") as? NSScrollView {
            view.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(
                NSRect(origin: oldScroll, size: scroll.contentView.bounds.size)).origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        // The offer may disappear while returning from pairing. Prefer the
        // originating control, then the disclosure if that device connected.
        var focus = focusedID
        switch screen {
        case .done:
            pairingReturnID = nil
        case .ready:
            focus = pairingReturnID ?? focus
            pairingReturnID = nil
        case .code where view.descendant("companion.cancelPairing") != nil:
            if focus.flatMap(view.descendant) == nil { focus = "companion.cancelPairing" }
        case .code(let model) where model.firstSetup && model.digits != nil:
            focus = pairingReturnID ?? focus
            pairingReturnID = nil
        default: break
        }
        if let focus {
            let next = view.descendant(focus) ?? view.descendant("companion.connectionDetails")
            if let next, next.acceptsFirstResponder { window.makeFirstResponder(next) }
        }
        if let message = view.descendant("companion.message") as? NSTextField, message.stringValue != oldHeading {
            NSAccessibility.post(element: message, notification: .valueChanged)
        }
    }

    func windowWillClose(_ notification: Notification) {
        statusTimer?.invalidate(); statusTimer = nil
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        flow.close(); NSApplication.shared.stopModal()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !flow.installingUpdate }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        flow.installingUpdate ? .terminateCancel : .terminateNow
    }
    @objc private func quit() {
        guard !flow.installingUpdate else { return }
        window?.close()
    }
    static var windowTitle: String {
        let name = releaseDisplayVersion.map { "\(CompanionWords.appName) \($0)" } ?? CompanionWords.appName
        guard releaseDisplayVersion != nil, let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return name }
        return name + " · Build " + build
    }

    private static var releaseDisplayVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "StudioReleaseDisplayVersion") as? String
    }

    @objc private func checkForUpdates() { showUpdates(check: true) }

    private func showUpdates(check: Bool) {
        guard let window, window.attachedSheet == nil else { return }
        guard let client = flow.updates else {
            let alert = NSAlert()
            alert.messageText = "Open the installed Companion to manage updates."
            alert.beginSheetModal(for: window)
            return
        }
        let sheet = CompanionUpdatesSheet(client)
        sheet.submit(check ? .check : .settings)
        sheet.alert.beginSheetModal(for: window) { [sheet] _ in _ = sheet }
    }

    @objc private func about() {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        options[.applicationVersion] = Self.releaseDisplayVersion
        NSApplication.shared.orderFrontStandardAboutPanel(options)
    }
    private func addPrinter() async {
        guard let window, window.attachedSheet == nil, case let .ready(model) = flow.screen else { return }
        let members = model.status.fleet?.printers.filter {
            CompanionAdditionalPrinter.matches($0, fleet: model.status.fleet)
        } ?? []
        guard !members.isEmpty else {
            let help = NSAlert()
            help.messageText = "Add a printer in Slicer"
            help.informativeText = "On the same network, open Settings on iPad or Tools on iPhone. Under Printers, choose Add printer. Keep Slicer open, then check again here to enable printing and files."
            help.addButton(withTitle: "Check connection")
            help.addButton(withTitle: "Cancel")
            if await help.beginSheetModal(for: window) == .alertFirstButtonReturn { await flow.refreshStatus() }
            return
        }
        let form = CompanionAdditionalPrinterForm(members: members)
        while window.isVisible {
            guard await form.alert.beginSheetModal(for: window) == .alertFirstButtonReturn,
                  let member = form.selected else { return }
            let serial = form.serial.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            var code = Data(form.code.stringValue.utf8)
            form.code.stringValue = ""
            defer { code.resetBytes(in: 0..<code.count) }
            let action = content?.descendant("companion.addPrinter") as? NSButton
            action?.title = "Checking…"
            action?.isEnabled = false
            defer {
                action?.title = "Add printer…"
                action?.isEnabled = true
            }
            do {
                try await flow.enablePrinting(member: member, serial: serial, code: code)
                guard window.isVisible else { return }
                let result = NSAlert()
                result.messageText = "Printer verified"
                result.informativeText = "Printing and files are enabled for " + member.name + ". Your main printer and device pairings are unchanged."
                _ = await result.beginSheetModal(for: window)
                return
            } catch {
                let problem = error as? CompanionAdditionalPrinter.Failure ?? .storage
                if problem == .selection || problem == .conflict {
                    let changed = NSAlert()
                    changed.messageText = "Check the printer list"
                    changed.informativeText = problem.rawValue
                    if window.isVisible { _ = await changed.beginSheetModal(for: window) }
                    await flow.refreshStatus()
                    return
                }
                form.alert.informativeText = problem.rawValue
                form.alert.window.initialFirstResponder = problem == .serial ? form.serial : form.code
            }
        }
    }

    private func reviewActivity() async {
        guard let window, window.attachedSheet == nil, case let .ready(model) = flow.screen,
              !model.status.recoveries.isEmpty else { return }
        let items = model.status.recoveries
        let alert = NSAlert()
        alert.messageText = "Check the earlier operation"
        alert.informativeText = "The original device is unavailable. First check the printer’s screen and files. Confirm only if you know what happened. This clears the warning without sending, deleting or starting anything."
        let list = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 350, height: 30), pullsDown: false)
        list.setAccessibilityLabel("Earlier operation")
        list.setAccessibilityIdentifier("companion.reviewActivity.operation")
        for item in items {
            // Different operations can have identical display names or short IDs.
            list.menu?.addItem(withTitle: item.title, action: nil, keyEquivalent: "")
        }
        list.selectItem(at: 0)
        alert.accessoryView = list
        alert.addButton(withTitle: "Cancel")
        let confirm = alert.addButton(withTitle: "I checked the printer")
        confirm.keyEquivalent = ""
        guard await alert.beginSheetModal(for: window) == .alertSecondButtonReturn,
              items.indices.contains(list.indexOfSelectedItem) else { return }
        let accepted = await flow.acknowledgeDetached(items[list.indexOfSelectedItem])
        guard window.isVisible else { return }
        let result = NSAlert()
        result.messageText = accepted ? "Warning cleared" : "Couldn’t confirm the check"
        result.informativeText = accepted
            ? "The original result stays in history. No print or file was sent again."
            : "Check the current printer status in Companion. The operation may have changed."
        _ = await result.beginSheetModal(for: window)
    }

    private func disablePrinting() async {
        guard let window, window.attachedSheet == nil else { return }
        let result = NSAlert()
        do {
            let grants = try flow.printingGrants()
            if grants.isEmpty {
                result.messageText = "No additional printers enabled"
                result.informativeText = "Use Add printer to enable printing and files for another printer."
            } else {
                let confirm = NSAlert()
                confirm.messageText = "Disable printing and files?"
                confirm.informativeText = "All devices will lose access to printing and files through this Mac for the selected printer. Your main printer and pairings stay saved."
                let list = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 318, height: 30), pullsDown: false)
                list.setAccessibilityLabel("Additional printer")
                list.setAccessibilityIdentifier("companion.disablePrinting.printer")
                for grant in grants { list.addItem(withTitle: grant.printer.name + " · " + grant.printer.host) }
                confirm.accessoryView = list
                confirm.addButton(withTitle: "Cancel")
                let disable = confirm.addButton(withTitle: "Disable")
                disable.hasDestructiveAction = true
                disable.keyEquivalent = ""
                guard await confirm.beginSheetModal(for: window) == .alertSecondButtonReturn,
                      grants.indices.contains(list.indexOfSelectedItem) else { return }
                try await flow.disablePrinting(grants[list.indexOfSelectedItem])
                result.messageText = "Printing and files disabled"
                result.informativeText = "The printer stays in Slicer. Local printing and your other printers are unchanged."
            }
        } catch {
            result.messageText = "Couldn’t disable printing and files"
            result.informativeText = "Check the printer list and try again."
        }
        if window.isVisible { _ = await result.beginSheetModal(for: window) }
    }

    static func signOutConfirmation() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = CompanionWords.signOutTitle; alert.informativeText = CompanionWords.signOutMessage
        alert.addButton(withTitle: CompanionWords.cancel)
        let signOut = alert.addButton(withTitle: CompanionWords.signOut)
        signOut.hasDestructiveAction = true
        signOut.keyEquivalent = ""
        return alert
    }
    @objc private func signOutAll() {
        guard Self.signOutConfirmation().runModal() == .alertSecondButtonReturn else { return }
        Task { [weak self] in
            guard let self, !(await self.flow.signOutAll()), let window = self.window, window.isVisible else { return }
            let result = NSAlert()
            result.messageText = CompanionWords.signOutFailure
            _ = await result.beginSheetModal(for: window)
        }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(checkForUpdates) { return flow.updates != nil && window?.attachedSheet == nil }
        if item.action == #selector(signOutAll) { if case .ready = flow.screen { return true }; return false }
        return true
    }

    private func installMenu() {
        let menu = NSMenu(), appItem = NSMenuItem(), editItem = NSMenuItem()
        let appMenu = NSMenu(title: CompanionWords.appName)
        let about = NSMenuItem(title: "About \(CompanionWords.appName)", action: #selector(about), keyEquivalent: ""); about.target = self
        let signOut = NSMenuItem(title: CompanionWords.signOutMenu, action: #selector(signOutAll), keyEquivalent: ""); signOut.target = self
        let quit = NSMenuItem(title: "Quit \(CompanionWords.appName)", action: #selector(quit), keyEquivalent: "q"); quit.target = self
        let updates = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updates.target = self
        appMenu.addItem(about); appMenu.addItem(updates); appMenu.addItem(.separator()); appMenu.addItem(signOut); appMenu.addItem(.separator()); appMenu.addItem(quit)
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

/// An additional printer is selected by its reported identity, never its name
/// alone. The current main printer is not offered by this sheet.
@MainActor final class CompanionAdditionalPrinterForm: NSObject {
    let alert = NSAlert()
    let list = NSPopUpButton(frame: NSRect(x: 0, y: 104, width: 318, height: 28), pullsDown: false)
    let serial = NSTextField(frame: NSRect(x: 0, y: 54, width: 318, height: 24))
    let code = NSSecureTextField(frame: NSRect(x: 0, y: 2, width: 318, height: 24))
    let members: [CompanionServiceStatus.Fleet.Member]

    var selected: CompanionServiceStatus.Fleet.Member? {
        members.indices.contains(list.indexOfSelectedItem) ? members[list.indexOfSelectedItem] : nil
    }

    init(members: [CompanionServiceStatus.Fleet.Member]) {
        self.members = members
        super.init()
        alert.messageText = "Enable printing and files"
        alert.informativeText = "Use the serial number and LAN access code on this printer. Your main printer and device pairings stay saved."
        let fields = NSView(frame: NSRect(x: 0, y: 0, width: 318, height: 136))
        for member in members {
            list.addItem(withTitle: member.name + " · " + member.host + (member.printFilesEnabled == true ? " · Enabled" : ""))
        }
        list.setAccessibilityIdentifier("companion.additional.printer")
        list.setAccessibilityLabel("Additional printer")
        list.target = self
        list.action = #selector(clearFields)
        fields.addSubview(list)
        for (field, title, id) in [(serial, "Serial number", "serial"), (code, "LAN access code", "code")] {
            let label = NSTextField(labelWithString: title)
            label.frame = NSRect(x: 0, y: field.frame.maxY + 2, width: fields.frame.width, height: 19)
            fields.addSubview(label)
            field.setAccessibilityLabel(title)
            field.setAccessibilityIdentifier("companion.additional." + id)
            fields.addSubview(field)
        }
        alert.accessoryView = fields
        alert.addButton(withTitle: "Verify and enable")
        alert.addButton(withTitle: "Cancel")
        list.nextKeyView = serial
        serial.nextKeyView = code
        alert.window.initialFirstResponder = members.count == 1 ? serial : list
    }

    @objc func clearFields() {
        serial.stringValue = ""
        code.stringValue = ""
        alert.window.makeFirstResponder(serial)
    }
}
