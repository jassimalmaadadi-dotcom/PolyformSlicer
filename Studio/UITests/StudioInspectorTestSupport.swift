import XCTest

/// The Prepare inspector shows one tab at a time: Printer & filaments,
/// Process and Objects. Process is open at launch. A test opens the tab that
/// owns a control before it looks for that control. The printer and the
/// project's filaments share one panel (11 Nov 2026), so `.filaments` opens
/// the printer's tab.
enum StudioInspectorTestTab: String {
    case printer, filaments, process, objects
    /// The tab button that shows this content.
    var button: String { "inspector.tab." + (self == .filaments ? StudioInspectorTestTab.printer : self).rawValue }

    /// The tab a sidebar control lives on, from its identifier. Controls of
    /// the sheets and menus opened from the sidebar return nil.
    static func owning(_ identifier: String) -> StudioInspectorTestTab? {
        func has(_ prefixes: [String]) -> Bool { prefixes.contains { identifier == $0 || identifier.hasPrefix($0 + ".") } }
        /// "profiles.nozzle.2" is the sidebar's row; "profiles.nozzle.2.flow" belongs to the nozzle sheet.
        func numbered(_ prefix: String) -> Bool {
            identifier.hasPrefix(prefix + ".") && Int(identifier.dropFirst(prefix.count + 1)) != nil
        }
        if has(["profiles.printer.open", "profiles.printer.sync", "profiles.plate.open",
                "settings.printer.open", "printer.summary", "sync.result"]) || numbered("profiles.nozzle") { return .printer }
        if has(["profiles.filament.open", "profiles.filament.manage", "profiles.filament.add.open", "profiles.filament.remove",
                "profiles.filament.color", "profiles.filament.printerMismatch", "profiles.filament.routingLegend",
                "profiles.purge-mode", "profiles.flushing", "grouping.summary"]) || numbered("profiles.filament.nozzle") { return .filaments }
        if has(["profiles.process.open", "process.search", "process.options", "process.header",
                "settings.preset.reset", "settings.changedOnly"]) { return .process }
        if has(["objects", "project.object", "project.volume", "project.range", "object.filament",
                "object.settings", "object.printable", "object.menu"]) { return .objects }
        return nil
    }
}

extension XCUIApplication {
    /// Opens an inspector tab unless it is already showing. False when the
    /// inspector is not on screen (Preview, Device, or a sheet covers it).
    @discardableResult
    func showInspector(_ tab: StudioInspectorTestTab, timeout: TimeInterval = 30) -> Bool {
        let button = buttons[tab.button]
        guard button.waitForExistence(timeout: timeout) else { return false }
        if !button.isSelected {
            // Right after launch the tabs can exist before they take taps (settings still loading).
            let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: button)
            guard XCTWaiter.wait(for: [hittable], timeout: timeout) == .completed else { return false }
            button.tap()
        }
        return true
    }

    /// Opens the tab that owns a sidebar control, unless the control is
    /// already on screen or belongs to no tab.
    func revealInspectorControl(_ identifier: String, timeout: TimeInterval = 60) {
        guard let tab = StudioInspectorTestTab.owning(identifier),
              !descendants(matching: .any).matching(identifier: identifier).firstMatch.exists else { return }
        showInspector(tab, timeout: timeout)
    }

    /// Opens the tab that owns a sidebar control, then returns the control.
    func inspectorButton(_ identifier: String, timeout: TimeInterval = 60) -> XCUIElement {
        revealInspectorControl(identifier, timeout: timeout)
        return buttons[identifier]
    }

    /// The Process tab's own search field. It stays hidden until the
    /// magnifier in the Process header is tapped.
    func processSearchField(timeout: TimeInterval = 30) -> XCUIElement {
        let field = textFields["process.search"]
        if !field.exists, showInspector(.process, timeout: timeout) {
            let toggle = buttons["process.search.toggle"]
            if toggle.waitForExistence(timeout: timeout) { toggle.tap() }
            _ = field.waitForExistence(timeout: 10)
        }
        return field
    }

    /// Opens the Process options menu (Advanced settings, Changed settings
    /// only, Search all settings…).
    @discardableResult
    func openProcessOptions(timeout: TimeInterval = 30) -> Bool {
        guard showInspector(.process, timeout: timeout) else { return false }
        let options = buttons["process.options"]
        guard options.waitForExistence(timeout: timeout) else { return false }
        options.tap()
        return true
    }

    /// An item of the open Process options menu, by identifier or by title.
    private func processOption(_ identifier: String, title: String) -> XCUIElement {
        let byIdentifier = descendants(matching: .any).matching(identifier: identifier).firstMatch
        if byIdentifier.waitForExistence(timeout: 3) { return byIdentifier }
        return buttons[title].firstMatch
    }

    /// Whether Advanced settings is on, read from the menu's check mark.
    /// Leaves the menu closed.
    func advancedSettingsOn(timeout: TimeInterval = 30) -> Bool? {
        guard openProcessOptions(timeout: timeout) else { return nil }
        let item = processOption("settings.advanced", title: "Advanced settings")
        guard item.waitForExistence(timeout: 10) else { return nil }
        let on = item.isSelected || (item.value as? String) == "1"
        closeProcessOptions()
        return on
    }

    /// Turns Advanced settings on or off through the Process options menu.
    @discardableResult
    func setAdvancedSettings(_ on: Bool, timeout: TimeInterval = 30) -> Bool {
        guard openProcessOptions(timeout: timeout) else { return false }
        let item = processOption("settings.advanced", title: "Advanced settings")
        guard item.waitForExistence(timeout: 10) else { return false }
        let isOn = item.isSelected || (item.value as? String) == "1"
        if isOn == on { closeProcessOptions() } else { item.tap() }
        return true
    }

    /// Opens Search all settings… from the Process options menu.
    @discardableResult
    func openAllSettingsSearch(timeout: TimeInterval = 30) -> Bool {
        guard openProcessOptions(timeout: timeout) else { return false }
        let item = processOption("settings.open", title: "Search all settings…")
        guard item.waitForExistence(timeout: 10) else { return false }
        item.tap()
        return true
    }

    /// Dismisses the open Process options menu without choosing anything.
    func closeProcessOptions() {
        let options = buttons["process.options"]
        // A tap outside a menu only closes it; the canvas does not receive it.
        coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.55)).tap()
        _ = options.waitForExistence(timeout: 5)
    }
}

extension XCUIApplication {
    /// Hidden keyboards can remain in AX below the window. Only positive,
    /// nonzero intersection with the app is evidence of a visible keyboard.
    func studioIntersectsVisibleApp(_ frame: CGRect) -> Bool {
        let viewport = self.frame
        guard frame.width > 0, frame.height > 0, viewport.width > 0, viewport.height > 0 else { return false }
        let intersection = frame.intersection(viewport)
        return !intersection.isNull && intersection.width > 0 && intersection.height > 0
    }

    var studioVisibleKeyboard: XCUIElement? {
        keyboards.allElementsBoundByIndex.first { keyboard in
            keyboard.exists && studioIntersectsVisibleApp(keyboard.frame)
        }
    }

    func studioWaitForKeyboard(visible: Bool, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (self.studioVisibleKeyboard != nil) == visible
        }, object: nil)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Use the keyboard's own dismiss action, never Return/Go. A visible
    /// keyboard without an on-screen, hittable dismiss button is a failure.
    func studioHideVisibleKeyboard(timeout: TimeInterval) -> Bool {
        guard let keyboard = studioVisibleKeyboard else { return true }
        let hide = ["Hide keyboard", "dismiss", "Dismiss"].map { keyboard.buttons[$0] }.first {
            $0.exists && $0.isHittable && studioIntersectsVisibleApp($0.frame)
        }
        guard let hide else { return false }
        hide.tap()
        return studioWaitForKeyboard(visible: false, timeout: timeout)
    }
}
