import XCTest
import Combine
import SwiftUI
import UIKit
@testable import Studio

/// Redesign batch 0 (docs/specs/redesign.md §4.1): token contrast, stepping,
/// the filament chip border rule and the type scale.
final class StudioDesignSystemTests: XCTestCase {
    private typealias T = StudioColor.Token

    /// Every claimed pair from the §1.1 table: (foreground, background, threshold).
    /// Text needs 4.5 : 1; control parts and focus rings need 3 : 1.
    private let pairs: [(T, T, Double)] = [
        (.textPrimary, .surface, 4.5), (.textPrimary, .canvas, 4.5), (.textPrimary, .topBar, 4.5),
        (.textPrimary, .app, 4.5), (.textPrimary, .raised, 4.5), (.textPrimary, .surfaceHeader, 4.5),
        (.textPrimary, .hairline, 4.5), (.textPrimary, .dangerSurface, 4.5),
        (.textSecondary, .surface, 4.5), (.textSecondary, .raised, 4.5),
        (.textMuted, .surface, 4.5), (.textMuted, .canvas, 4.5), (.textMuted, .raised, 4.5), (.textMuted, .surfaceHeader, 4.5),
        (.iconOff, .surface, 3),
        (.accent, .surface, 3), (.accent, .raised, 3), (.accent, .canvas, 3), (.accent, .hairline, 3),
        (.onAccent, .accentFill, 4.5), (.onAccent, .accentFillPressed, 4.5),
        (.accentText, .surface, 4.5), (.accentText, .canvas, 4.5), (.accentText, .raised, 4.5),
        (.accentIcon, .surface, 3), (.accentIcon, .surfaceHeader, 3), (.accentIcon, .topBar, 3),
        (.textPrimary, .accentSurface, 4.5), (.accentText, .accentSurface, 4.5), (.successText, .successSurface, 4.5),
        (.modified, .surface, 4.5), (.modified, .surfaceHeader, 4.5), (.window, .modified, 4.5),
        (.dangerText, .dangerSurface, 4.5), (.dangerText, .surface, 4.5), (.onDanger, .dangerFill, 4.5),
        (.liveDot, .window, 3), (.chipLightText, .chipLight, 4.5), (.segmentSelectedText, .segmentSelected, 4.5),
        // Calm text levels: value, secondary and tertiary on every opaque ground they sit on.
        (.textValue, .surface, 4.5), (.textValue, .raised, 4.5), (.textValue, .control, 4.5), (.textValue, .window, 4.5),
        (.textSecondary, .window, 4.5), (.textSecondary, .surfaceHeader, 4.5), (.textSecondary, .control, 4.5),
        (.textTertiary, .surface, 4.5), (.textTertiary, .raised, 4.5), (.textTertiary, .window, 4.5),
        (.textPrimary, .control, 4.5), (.warning, .surface, 4.5), (.warning, .raised, 3), (.danger, .surface, 3),
        (.danger, .raised, 3), (.success, .surface, 3), (.modified, .raised, 3),
    ]

    func testPriceUnitSpeaksPerKilogramWithoutInventingCurrencyUnits() {
        XCTAssertEqual(StudioStepping.spokenUnit("per kg"), "per kilogram")
    }

    @MainActor
    func testEveryTokenPairMeetsItsThresholdInNormalAndIncreaseContrast() {
        for increased in [false, true] {
            for (foreground, background, threshold) in pairs {
                let ratio = StudioContrast.ratio(foreground, on: background, increasedContrast: increased)
                XCTAssertGreaterThanOrEqual(ratio, threshold,
                    "\(foreground) on \(background) is \(String(format: "%.2f", ratio)) : 1 (increased contrast: \(increased))")
            }
        }
    }

    @MainActor
    func testSpecificRedesignContrastDecisions() {
        for increased in [false, true] {
            XCTAssertGreaterThanOrEqual(StudioContrast.ratio(.onAccent, on: .accentFill, increasedContrast: increased), 4.5)
            for background in [T.surface, .raised, .canvas] {
                XCTAssertGreaterThanOrEqual(StudioContrast.ratio(.accent, on: background, increasedContrast: increased), 3)
            }
            XCTAssertGreaterThanOrEqual(StudioContrast.ratio(.modified, on: .surface, increasedContrast: increased), 4.5)
            XCTAssertGreaterThanOrEqual(StudioContrast.ratio(.onDanger, on: .dangerFill, increasedContrast: increased), 4.5)
            XCTAssertGreaterThanOrEqual(StudioContrast.ratio(.textMuted, on: .canvas, increasedContrast: increased), 4.5)
            XCTAssertGreaterThanOrEqual(StudioContrast.ratio(.iconOff, on: .surface, increasedContrast: increased), 3)
        }
        // The primary orange uses a dark label for contrast.
        XCTAssertGreaterThanOrEqual(StudioContrast.ratio(.onAccent, on: .accentFill, increasedContrast: false), 5.5)
        XCTAssertGreaterThanOrEqual(StudioContrast.ratio(.accentFill, on: .surface, increasedContrast: false), 3)
        // White text on this orange fails the contrast check.
        let brandOrange = StudioColor.uiColor(hex: 0xFF8100)
        XCTAssertLessThan(StudioContrast.ratio(.white, on: brandOrange), 3)
    }

    @MainActor
    func testTokensResolveToSpecHexValues() {
        func hex(_ color: UIColor) -> UInt32 {
            let c = StudioContrast.components(color)
            return UInt32((c.red * 255).rounded()) << 16 | UInt32((c.green * 255).rounded()) << 8 | UInt32((c.blue * 255).rounded())
        }
        XCTAssertEqual(hex(StudioColor.resolved(.accentFill, increasedContrast: false)), 0xFF8100)
        XCTAssertEqual(hex(StudioColor.resolved(.accentFill, increasedContrast: true)), 0xFFAD62)
        XCTAssertEqual(hex(StudioColor.resolved(.onAccent, increasedContrast: false)), 0x211008)
        XCTAssertEqual(hex(StudioColor.resolved(.accent, increasedContrast: false)), 0xFF8100)
        XCTAssertEqual(hex(StudioColor.resolved(.textPrimary, increasedContrast: true)), 0xFFFFFF)
        XCTAssertEqual(StudioContrast.components(StudioColor.resolved(.panel, increasedContrast: false)).alpha, 0.94, accuracy: 0.001)
        XCTAssertEqual(StudioContrast.components(StudioColor.resolved(.panel, increasedContrast: true)).alpha, 1, accuracy: 0.001)
        // One ground colour (calm spec): window, app, top bar and canvas.
        for token in [T.window, .app, .topBar, .canvas] {
            XCTAssertEqual(hex(StudioColor.resolved(token, increasedContrast: false)), 0x141518, "\(token)")
        }
        // Calm text levels.
        XCTAssertEqual(hex(StudioColor.resolved(.textValue, increasedContrast: false)), 0xD1D1D6)
        XCTAssertEqual(hex(StudioColor.resolved(.textSecondary, increasedContrast: false)), 0xA1A1A8)
        XCTAssertEqual(hex(StudioColor.resolved(.textTertiary, increasedContrast: false)), 0x9A9AA2)
        XCTAssertEqual(hex(StudioColor.resolved(.modified, increasedContrast: false)), 0xFF9F0A)
        XCTAssertEqual(StudioContrast.components(StudioColor.resolved(.chrome, increasedContrast: false)).alpha, 0.86, accuracy: 0.001)
        XCTAssertEqual(StudioContrast.components(StudioColor.resolved(.selectedRow, increasedContrast: false)).alpha, 0.09, accuracy: 0.001)
        // The legacy palette renders the same tokens (fix 16).
        let traits = UITraitCollection { @MainActor traits in
            traits.userInterfaceStyle = .dark
            traits.accessibilityContrast = .normal
        }
        XCTAssertEqual(hex(UIColor(StudioPalette.accent).resolvedColor(with: traits)), 0xFF8100)
        XCTAssertEqual(hex(StudioPalette.accentForegroundUIColor.resolvedColor(with: traits)), 0xFFAD62)
        XCTAssertEqual(hex(UIColor(StudioPalette.accentOnCard).resolvedColor(with: traits)), 0xFF8100)
        XCTAssertEqual(hex(UIColor(StudioPalette.mutedText).resolvedColor(with: traits)), 0xA1A1A8, "No more bluish muted text")
        XCTAssertEqual(hex(UIColor(StudioPalette.chrome).resolvedColor(with: traits)), 0x141518)
        XCTAssertEqual(hex(UIColor(StudioPalette.card).resolvedColor(with: traits)), 0x222327)
        let phone = traits.modifyingTraits { @MainActor in $0.userInterfaceIdiom = .phone }
        let pad = traits.modifyingTraits { @MainActor in $0.userInterfaceIdiom = .pad }
        XCTAssertEqual(hex(StudioColor.uiColor(.accentFill).resolvedColor(with: phone)), 0xDDA077)
        XCTAssertEqual(hex(StudioColor.uiColor(.accentFill).resolvedColor(with: pad)), 0xFF8100)
        XCTAssertEqual(hex(StudioColor.uiColor(.success).resolvedColor(with: phone)),
                       hex(StudioColor.uiColor(.success).resolvedColor(with: pad)))
    }

    // MARK: StudioStepping

    func testIntegerStepAndClamp() {
        XCTAssertEqual(StudioStepping.step("3", by: 1, minimum: 0, maximum: 5, integer: true, keepsPercent: false), "4")
        XCTAssertEqual(StudioStepping.step("5", by: 1, minimum: 0, maximum: 5, integer: true, keepsPercent: false), "5")
        XCTAssertEqual(StudioStepping.step("0", by: -1, minimum: 0, maximum: 5, integer: true, keepsPercent: false), "0")
        XCTAssertEqual(StudioStepping.step("2.6", by: 1, minimum: nil, maximum: nil, integer: true, keepsPercent: false), "4")
    }

    func testPercentKeepsSuffix() {
        XCTAssertEqual(StudioStepping.step("15%", by: 5, minimum: 0, maximum: 100, integer: false, keepsPercent: true), "20%")
        XCTAssertEqual(StudioStepping.step("100%", by: 5, minimum: 0, maximum: 100, integer: false, keepsPercent: true), "100%")
        XCTAssertEqual(StudioStepping.step("0.4", by: 0.01, minimum: nil, maximum: nil, integer: false, keepsPercent: true), "0.41")
    }

    func testFloatDigitsAreKept() {
        XCTAssertEqual(StudioStepping.step("0.20", by: 0.04, minimum: nil, maximum: nil, integer: false, keepsPercent: false), "0.24")
        XCTAssertEqual(StudioStepping.step("0.2", by: 0.04, minimum: nil, maximum: nil, integer: false, keepsPercent: false), "0.24")
        XCTAssertEqual(StudioStepping.step("1.50", by: 1, minimum: nil, maximum: nil, integer: false, keepsPercent: false), "2.50")
        XCTAssertEqual(StudioStepping.step("0.04", by: -0.04, minimum: nil, maximum: nil, integer: false, keepsPercent: false), "0.00")
    }

    func testInvalidRawReturnsNil() {
        for raw in ["", " ", "abc", "1..2", "-", "1e3", "12mm", "%", "nan"] {
            XCTAssertNil(StudioStepping.step(raw, by: 1, minimum: nil, maximum: nil, integer: false, keepsPercent: true), raw)
        }
        XCTAssertNil(StudioStepping.step("50%", by: 5, minimum: nil, maximum: nil, integer: false, keepsPercent: false))
    }

    func testMinimumAndMaximumAreRespected() {
        XCTAssertEqual(StudioStepping.step("0.10", by: -0.04, minimum: 0.08, maximum: 0.32, integer: false, keepsPercent: false), "0.08")
        XCTAssertEqual(StudioStepping.step("0.30", by: 0.04, minimum: 0.08, maximum: 0.32, integer: false, keepsPercent: false), "0.32")
        XCTAssertEqual(StudioStepping.step("-3", by: -5, minimum: -4, maximum: nil, integer: true, keepsPercent: false), "-4")
    }

    func testDefaultStepPerUnit() {
        XCTAssertEqual(StudioStepping.defaultStep(key: "wall_loops", type: "int", unit: ""), 1)
        XCTAssertEqual(StudioStepping.defaultStep(key: "sparse_infill_density", type: "percent", unit: "%"), 5)
        XCTAssertEqual(StudioStepping.defaultStep(key: "outer_wall_speed", type: "floats", unit: "mm/s"), 10)
        XCTAssertEqual(StudioStepping.defaultStep(key: "nozzle_temperature", type: "ints", unit: "°C"), 5)
        XCTAssertEqual(StudioStepping.defaultStep(key: "layer_height", type: "float", unit: "mm"), 0.04)
        XCTAssertEqual(StudioStepping.defaultStep(key: "initial_layer_print_height", type: "float", unit: "mm"), 0.04)
        XCTAssertEqual(StudioStepping.defaultStep(key: "line_width", type: "float_or_percent", unit: "mm or %"), 0.01)
        XCTAssertEqual(StudioStepping.defaultStep(key: "outer_wall_line_width", type: "float_or_percent", unit: "mm"), 0.01)
        XCTAssertEqual(StudioStepping.defaultStep(key: "support_threshold_angle", type: "int", unit: "°"), 5)
        XCTAssertEqual(StudioStepping.defaultStep(key: "retraction_length", type: "floats", unit: "mm", shown: "0.8"), 0.1, accuracy: 1e-9)
        XCTAssertEqual(StudioStepping.defaultStep(key: "filament_density", type: "floats", unit: "g/cm³", shown: "1.24"), 0.01, accuracy: 1e-9)
        XCTAssertEqual(StudioStepping.defaultStep(key: "anything", type: "float", unit: "s"), 1)
    }

    // MARK: Filament chip and type

    @MainActor
    func testFilamentChipBorderRule() throws {
        let dark = try XCTUnwrap(StudioMaterialColors.Value(hex: "#1C1C1E"))
        let black = try XCTUnwrap(StudioMaterialColors.Value(hex: "#000000"))
        let light = try XCTUnwrap(StudioMaterialColors.Value(hex: "#F2F2EE"))
        let green = try XCTUnwrap(StudioMaterialColors.Value(hex: "#00AE42"))
        // The chip's dark edge is a non-text graphic: at least 3 : 1 on its card.
        XCTAssertGreaterThanOrEqual(StudioContrast.ratio(StudioColor.uiColor(.chipDarkBorder), on: StudioColor.uiColor(.surface)), 3)
        XCTAssertTrue(StudioFilamentChip.needsBorder(dark))
        XCTAssertTrue(StudioFilamentChip.needsBorder(black))
        XCTAssertFalse(StudioFilamentChip.needsBorder(light))
        XCTAssertFalse(StudioFilamentChip.needsBorder(green))
    }

    func testStudioFontSizesAtDefaultSizeEqualMockupSizes() {
        // Calm scale: 11 / 12 / 13 / 15 / 17 / 20 / 24 only.
        let mockup: [StudioFont: CGFloat] = [
            .toolLabel: 12, .badge: 11, .caption: 12, .groupHeader: 12, .footnote: 13, .sectionHeader: 13,
            .rowLabel: 15, .body: 15, .bodyStrong: 15, .tab: 15, .value: 15,
            .sectionTitle: 17, .statValue: 17, .editValue: 17, .tileValue: 20, .heroValue: 24,
        ]
        XCTAssertEqual(Set(mockup.values), [11, 12, 13, 15, 17, 20, 24])
        XCTAssertEqual(StudioFont.sectionHeader.weight, .semibold)
        XCTAssertEqual(StudioFont.groupHeader.weight, .semibold)
        XCTAssertTrue(StudioFont.value.usesMonospacedDigits, "Numbers use tabular digits")
        XCTAssertEqual(Set(StudioFont.allCases), Set(mockup.keys))
        for token in StudioFont.allCases {
            XCTAssertEqual(token.size, mockup[token])
            XCTAssertEqual(token.scaledSize(for: .large), mockup[token]!, accuracy: 0.01, "\(token)")
            XCTAssertGreaterThan(token.scaledSize(for: .accessibilityExtraExtraExtraLarge), token.size, "\(token) scales")
        }
        XCTAssertEqual(StudioFont.heroValue.weight, .bold)
        XCTAssertEqual(StudioFont.bodyStrong.weight, .semibold)
        XCTAssertEqual(StudioFont.rowLabel.weight, .regular)
    }

    @MainActor
    func testSuccessStatusOnlyAutoClearsWithoutVoiceOverOrSwitchControl() {
        XCTAssertTrue(StudioInlineStatus.autoClears(.success, voiceOverRunning: false, switchControlRunning: false))
        XCTAssertFalse(StudioInlineStatus.autoClears(.success, voiceOverRunning: true, switchControlRunning: false))
        XCTAssertFalse(StudioInlineStatus.autoClears(.success, voiceOverRunning: false, switchControlRunning: true))
        XCTAssertFalse(StudioInlineStatus.autoClears(.failure, voiceOverRunning: false, switchControlRunning: false))
    }

    @MainActor
    func testInfoAndFailureStatusShowTheirCloseButton() {
        XCTAssertTrue(StudioInlineStatus.showsDismiss(.failure))
        XCTAssertTrue(StudioInlineStatus.showsDismiss(.info), "A note can stay until it is read")
        XCTAssertFalse(StudioInlineStatus.showsDismiss(.success), "Success clears itself")
        XCTAssertFalse(StudioInlineStatus.showsDismiss(.working))
    }

    func testSpacingAndRadiiMatchSpec() {
        XCTAssertEqual(StudioSpace.all, [4, 8, 12, 16, 20, 24, 32])
        // Older names resolve to the nearest step; x2 stays for optical nudges only.
        for value in [StudioSpace.x4, StudioSpace.x8, StudioSpace.x8, StudioSpace.x12, StudioSpace.x12, StudioSpace.x16,
                      StudioSpace.x16, StudioSpace.x20, StudioSpace.x24, StudioSpace.x32, StudioSpace.gutter,
                      StudioSpace.cardPaddingDevice, StudioSpace.rowGap, StudioSpace.sidebarInset, StudioCanvasInsets.edge] {
            XCTAssertTrue(StudioSpace.all.contains(value), "\(value) is on the scale")
        }
        XCTAssertEqual([StudioRadius.chip, StudioRadius.swatch, StudioRadius.field, StudioRadius.control, StudioRadius.tile,
                        StudioRadius.panel, StudioRadius.pill],
                       [7, 7, 10, 10, 12, 26, 18], "Calm redesign radii (docs/specs/calm-redesign.md)")
        XCTAssertEqual(StudioSize.minimumTarget, 44)
        XCTAssertGreaterThanOrEqual(StudioSize.settingRow, 44)
        XCTAssertEqual(StudioCanvasInsets.bottomBarHeight, 52)
    }
    @MainActor
    func testNestedMenuRejectsRetargetedAndDuplicateChoicesAndPreservesSubtitles() throws {
        typealias Entry = StudioNativeMenuButton.Entry
        typealias Item = StudioNativeMenuButton.Item
        let coordinator = StudioNativeMenuButton.Coordinator()
        let button = UIButton(type: .custom)
        let old = Item(id: "slot.A1.PLA.black", title: "A1 PLA", subtitle: "Right nozzle")
        let fresh = Item(id: "slot.A1.PETG.red", title: "A1 PETG", subtitle: "Left nozzle")
        var results: [String] = []
        func tree(_ items: [Item]) -> [Entry] {
            [.group(id: "spools", title: "Spools", inline: false, children: items.map(Entry.action))]
        }
        coordinator.update(button, entries: tree([old]), enabled: true, actions: [old.id: { results.append("old") }])
        let group = try XCTUnwrap(button.menu?.children.first as? UIMenu)
        let oldAction = try XCTUnwrap(group.children.first as? UIAction)
        XCTAssertEqual(oldAction.subtitle, "Right nozzle")
        coordinator.update(button, entries: tree([fresh]), enabled: true, actions: [fresh.id: { results.append("new") }])
        button.sendAction(oldAction)
        XCTAssertTrue(results.isEmpty, "A slot's changed filament must not repurpose an already visible action")
        let updated = try XCTUnwrap((button.menu?.children.first as? UIMenu)?.children.first as? UIAction)
        XCTAssertEqual(updated.subtitle, "Left nozzle")
        button.sendAction(updated)
        XCTAssertEqual(results, ["new"])
        coordinator.update(button, entries: tree([fresh]) + tree([fresh]), enabled: true,
                           actions: [fresh.id: { results.append("duplicate") }])
        button.sendAction(updated)
        XCTAssertEqual(results, ["new"], "Duplicate identities across submenus fail closed")
    }

    @MainActor
    func testNestedNativeMenuRetainsSubmenusAndSwatchesAcrossReports() throws {
        typealias Entry = StudioNativeMenuButton.Entry
        typealias Item = StudioNativeMenuButton.Item
        let coordinator = StudioNativeMenuButton.Coordinator()
        let button = UIButton(type: .custom)
        let entries: [Entry] = [
            .group(id: "ams", title: "Right filaments", inline: true, children: [
                .action(Item(id: "slot", title: "A1 PLA", swatchHex: "#123456"))
            ]),
            .group(id: "system", title: "System presets", inline: true, children: [
                .group(id: "vendor", title: "Generic", inline: false, children: [
                    .group(id: "material", title: "PLA", inline: true, children: [
                        .action(Item(id: "preset", title: "Generic PLA", selected: true))
                    ])
                ])
            ])
        ]
        var received = -1
        coordinator.update(button, entries: entries, enabled: true, actions: ["preset": { received = -2 }])
        let root = try XCTUnwrap(button.menu)
        let ams = try XCTUnwrap(root.children.first as? UIMenu)
        let swatch = try XCTUnwrap(ams.children.first as? UIAction)
        let image = try XCTUnwrap(swatch.image)
        let system = try XCTUnwrap(root.children.last as? UIMenu)
        let vendor = try XCTUnwrap(system.children.first as? UIMenu)
        let material = try XCTUnwrap(vendor.children.first as? UIMenu)
        let choice = try XCTUnwrap(material.children.first as? UIAction)
        XCTAssertEqual(ams.title, "Right filaments")
        XCTAssertTrue(ams.options.contains(.displayInline))
        XCTAssertFalse(vendor.options.contains(.displayInline))
        XCTAssertEqual(choice.state, .on)
        for report in 0..<40 {
            coordinator.update(button, entries: entries, enabled: true, actions: ["preset": { received = report }])
            XCTAssertTrue(button.menu === root)
            XCTAssertTrue((button.menu?.children.last as? UIMenu)?.children.first === vendor)
            XCTAssertTrue((ams.children.first as? UIAction)?.image === image)
        }
        button.sendAction(choice)
        XCTAssertEqual(received, 39)
        coordinator.update(button, entries: [entries[0]], enabled: true, actions: ["preset": { received = 100 }])
        button.sendAction(choice)
        XCTAssertEqual(received, 39, "Removing a submenu must retire its previously open choices")
    }

    @MainActor
    func testNativeMenuKeepsItsObjectAndUsesLatestCallback() throws {
        typealias Item = StudioNativeMenuButton.Item
        let coordinator = StudioNativeMenuButton.Coordinator()
        let button = UIButton(type: .custom)
        let items = [[Item(id: "choice", title: "Choice", selected: true)]]
        var received: [Int] = []
        coordinator.update(button, sections: items, enabled: true, actions: ["choice": { received.append(-1) }])
        let original = try XCTUnwrap(button.menu)
        let group = try XCTUnwrap(original.children.first as? UIMenu)
        let oldAction = try XCTUnwrap(group.children.first as? UIAction)
        XCTAssertEqual(oldAction.accessibilityIdentifier, "choice")
        XCTAssertEqual(oldAction.state, .on)
        for revision in 0..<20 {
            coordinator.update(button, sections: items, enabled: true,
                               actions: ["choice": { received.append(revision) }])
            XCTAssertTrue(button.menu === original, "Display-identical reports must retain the native menu")
        }
        button.sendAction(oldAction)
        XCTAssertEqual(received, [19], "An existing native action resolves the latest callback")
    }

    @MainActor
    func testNativeMenuOldActionsRejectRemovedDisabledAndRetiredChoices() throws {
        typealias Item = StudioNativeMenuButton.Item
        let coordinator = StudioNativeMenuButton.Coordinator()
        let button = UIButton(type: .custom)
        let item = Item(id: "choice", title: "Choice")
        var count = 0
        let actions: [String: () -> Void] = ["choice": { count += 1 }]
        coordinator.update(button, sections: [[item]], enabled: true, actions: actions)
        let group = try XCTUnwrap(button.menu?.children.first as? UIMenu)
        let oldAction = try XCTUnwrap(group.children.first as? UIAction)

        var disabled = item; disabled.enabled = false
        coordinator.update(button, sections: [[disabled]], enabled: true, actions: actions)
        button.sendAction(oldAction)
        coordinator.update(button, sections: [[item]], enabled: false, actions: actions)
        button.sendAction(oldAction)
        coordinator.update(button, sections: [], enabled: true, actions: actions)
        button.sendAction(oldAction)
        coordinator.update(button, sections: [[item, item]], enabled: true, actions: actions)
        button.sendAction(oldAction)
        coordinator.update(button, sections: [[item]], enabled: true, actions: [:])
        button.sendAction(oldAction)
        XCTAssertEqual(count, 0, "Disabled, removed, duplicate and missing-handler IDs must not dispatch")

        coordinator.update(button, sections: [[item]], enabled: true, actions: actions)
        button.sendAction(oldAction)
        XCTAssertEqual(count, 1, "The same valid identity can use its current handler")
        coordinator.invalidate()
        button.sendAction(oldAction)
        XCTAssertEqual(count, 1, "An anchor removed from SwiftUI must retire retained popup actions")
    }

    @MainActor
    func testNativeMenuRefreshesChangedPresentationAndKeepsActionIdentityAfterReorder() throws {
        typealias Item = StudioNativeMenuButton.Item
        let coordinator = StudioNativeMenuButton.Coordinator()
        let button = UIButton(type: .custom)
        let first = Item(id: "first", title: "First", selected: true)
        let second = Item(id: "second", title: "Second", selected: false)
        var selected: [String] = []
        let actions: [String: () -> Void] = ["first": { selected.append("first") }, "second": { selected.append("second") }]
        coordinator.update(button, sections: [[first, second]], enabled: true, actions: actions)
        let original = try XCTUnwrap(button.menu)
        let group = try XCTUnwrap(original.children.first as? UIMenu)
        let oldFirst = try XCTUnwrap(group.children.first as? UIAction)
        let changed = Item(id: "first", title: "Updated first", selected: false)
        coordinator.update(button, sections: [[second, changed]], enabled: true, actions: actions)
        XCTAssertFalse(button.menu === original, "Order, text and checkmark changes must be rendered")
        let latestGroup = try XCTUnwrap(button.menu?.children.first as? UIMenu)
        let latest = try XCTUnwrap(latestGroup.children.last as? UIAction)
        XCTAssertEqual(latest.title, "Updated first")
        XCTAssertEqual(latest.state, .off)
        XCTAssertEqual(latest.accessibilityIdentifier, "first")
        button.sendAction(oldFirst)
        XCTAssertEqual(selected, ["first"], "Reordering cannot repurpose an open action ID")
    }

}

@MainActor final class StudioObjectOperationBoundaryTests: XCTestCase {
    private typealias Inputs = StudioObjectOperationInputs
    private typealias Boundary = StudioObjectOperationBoundary<Text>

    private func model() -> StudioModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ObjectBoundary-" + UUID().uuidString)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        model.objects = [
            StudioObject(id: "a", name: "A", instances: [], dimensions: [10, 10, 10]),
            StudioObject(id: "b", name: "B", instances: [], dimensions: [20, 20, 20])
        ]
        model.initialized = true
        model.selectedObjectID = "a"
        return model
    }

    func testCapturedInputsDoNotReadLiveStoresFromEquality() {
        let model = model()
        let before = Inputs(model: model, object: model.objects[0])
        let same = Inputs(model: model, object: model.objects[0])
        model.selectedObjectID = "b"
        model.effectiveSettings["filament_colour"] = "changed"
        XCTAssertEqual(before, same, "Captured values remain equal after the live store changes")
        XCTAssertEqual(before.selectedID, "a")
        XCTAssertNotEqual(before, Inputs(model: model, object: model.objects[0]))
    }

    func testProjectSelectionBusyFilamentAndCapabilityChangesInvalidateInputs() {
        let model = model()
        let original = Inputs(model: model, object: model.objects[0])
        let changes: [(String, (inout Inputs) -> Void)] = [
            ("project identity", { $0.projectID = UUID() }),
            ("document edit", { $0.revision += 1 }),
            ("actual object metadata", { $0.object.filament = 2 }),
            ("primary selection", { $0.selectedID = "b" }),
            ("selection membership", { $0.selectedIDs = ["a", "b"] }),
            ("part focus", { $0.focusedVolumeID = "part" }),
            ("range focus", { $0.focusedRangeID = "range" }),
            ("opening/busy", { $0.busy = true }),
            ("initialization", { $0.initialized = false }),
            ("project filaments", { $0.profiles.filaments.append("Added filament") }),
            ("plate destinations", { $0.plates.plates.append(StudioPlate(index: 1)) }),
            ("displayed filament alias", { $0.filamentTitles = ["New visible title"] }),
            ("project color/settings", { $0.settings["filament_colour"] = "changed" }),
            ("settings clipboard", { $0.settingsClipboard["layer_height"] = "0.16" }),
            ("Cut capability", { $0.canCut.toggle() }),
            ("Paste capability", { $0.canPaste.toggle() })
        ]
        for (name, change) in changes {
            var updated = original
            change(&updated)
            XCTAssertNotEqual(updated, original, name + " must refresh current content")
        }
        let replacement = self.model()
        XCTAssertNotEqual(Inputs(model: replacement, object: replacement.objects[0]).modelOwner, original.modelOwner)
    }

    func testParentOnlyPaletteEnablementAndStateOwnerArePartOfBoundary() {
        let model = model()
        let inputs = Inputs(model: model, object: model.objects[0])
        let owner = NSObject(), otherOwner = NSObject()
        let red = StudioMaterialColors(hexValues: ["#FF0000"])
        let blue = StudioMaterialColors(hexValues: ["#0000FF"])
        let parent = Boundary.Parent.canvas(owner: ObjectIdentifier(owner), colors: red,
                                             settingsOpen: false, severalFilaments: false)
        func view(_ parent: Boundary.Parent, _ text: String = "same") -> Boundary {
            Boundary(inputs: inputs, parent: parent) { Text(text) }
        }
        let original = view(parent)
        XCTAssertTrue(Boundary.hasSameCapturedInputsAndParent(original, view(parent, "unrelated parent recomputation")))
        for changed in [
            Boundary.Parent.canvas(owner: ObjectIdentifier(otherOwner), colors: red, settingsOpen: false, severalFilaments: false),
            .canvas(owner: ObjectIdentifier(owner), colors: blue, settingsOpen: false, severalFilaments: false),
            .canvas(owner: ObjectIdentifier(owner), colors: red, settingsOpen: true, severalFilaments: false),
            .canvas(owner: ObjectIdentifier(owner), colors: red, settingsOpen: false, severalFilaments: true),
            .sidebar(owner: ObjectIdentifier(owner), enabled: true)
        ] { XCTAssertFalse(Boundary.hasSameCapturedInputsAndParent(original, view(changed))) }
        XCTAssertFalse(Boundary.hasSameCapturedInputsAndParent(
            view(.sidebar(owner: ObjectIdentifier(owner), enabled: true)),
            view(.sidebar(owner: ObjectIdentifier(owner), enabled: false))))
    }

    private final class Refresh: ObservableObject {
        @Published var pulse = 0
        @Published var busyOverride: Bool?
        @Published var projectOverride: UUID?
        @Published var palette = StudioMaterialColors(hexValues: ["#FF0000"])
        @Published var settingsOpen = false
    }
    private enum WitnessID {
        static let parent = "object-boundary.mounted-parent"
        static let child = "object-boundary.mounted-child"
        static let menu = "object-boundary.mounted-menu"
        static let choice = "object-boundary.mounted-choice"
    }
    private struct Seen: Equatable {
        let pulse: Int
        let selectedID: String?
        let progress: Double
        let busy: Bool
        let projectID: UUID
        let red: Float
        let settingsOpen: Bool
        var text: String {
            ["pulse=\(pulse)", "selected=\(selectedID ?? "none")", "progress=\(progress)",
             "busy=\(busy)", "project=\(projectID.uuidString)", "red=\(red)",
             "settingsOpen=\(settingsOpen)"].joined(separator: "\n")
        }
        var menuTitle: String { "Selected " + (selectedID ?? "none") }
        // Pulse/progress are intentionally absent: these reports must leave
        // the real native menu's displayed entries and menu object unchanged.
        var menuSubtitle: String {
            "project=\(projectID.uuidString) red=\(red) settingsOpen=\(settingsOpen)"
        }
    }
    private final class MountedLabel: UILabel {
        var seen: Seen?
    }
    private struct MountedWitness: UIViewRepresentable {
        let seen: Seen
        let identifier: String
        func makeUIView(context: Context) -> MountedLabel {
            let label = MountedLabel(frame: .zero)
            label.numberOfLines = 0
            label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            label.accessibilityIdentifier = identifier
            return label
        }
        func updateUIView(_ label: MountedLabel, context: Context) {
            // This mutates the actual UIKit view, never an evaluation log.
            label.seen = seen
            label.text = seen.text
        }
    }
    private struct HostKey {
        let pulse: Int
        let inputs: Inputs
        let parent: StudioObjectOperationBoundary<Probe>.Parent
    }
    private final class Log {
        // Parent body evaluations are key diagnostics only, not display proof.
        var hostPulses: [Int] = []
        var hostKeys: [HostKey] = []
    }
    private struct Probe: View {
        @ObservedObject var model: StudioModel
        let inputs: Inputs
        let pulse: Int
        let palette: StudioMaterialColors
        let settingsOpen: Bool
        var body: some View {
            let seen = Seen(pulse: pulse, selectedID: inputs.selectedID, progress: model.canUndo ? 1 : 0,
                            busy: inputs.busy, projectID: inputs.projectID,
                            red: palette.value(at: 0).rgba.x, settingsOpen: settingsOpen)
            VStack {
                MountedWitness(seen: seen, identifier: WitnessID.child).frame(height: 140)
                ZStack {
                    Text("Fixture object menu")
                    StudioNativeMenuButton(sections: [[.init(id: WitnessID.choice, title: seen.menuTitle,
                        selected: seen.selectedID == "b", enabled: !seen.busy, subtitle: seen.menuSubtitle)]],
                        enabled: !seen.settingsOpen, actions: [WitnessID.choice: {}],
                        accessibilityLabel: "Fixture object menu", accessibilityValue: seen.text,
                        identifier: WitnessID.menu)
                }.frame(width: 240, height: 44)
            }
        }
    }
    private struct Host: View {
        @ObservedObject var model: StudioModel
        @ObservedObject var refresh: Refresh
        let log: Log
        var body: some View {
            let capturedModel = model
            let capturedPalette = refresh.palette
            let capturedSettingsOpen = refresh.settingsOpen
            let capturedLog = log
            let pulse = refresh.pulse
            capturedLog.hostPulses.append(pulse)
            var inputs = Inputs(model: capturedModel, object: capturedModel.selectedObject ?? capturedModel.objects[0])
            if let value = refresh.busyOverride { inputs.busy = value }
            if let value = refresh.projectOverride { inputs.projectID = value }
            let parent = StudioObjectOperationBoundary<Probe>.Parent.canvas(
                owner: ObjectIdentifier(refresh), colors: capturedPalette,
                settingsOpen: capturedSettingsOpen, severalFilaments: false)
            capturedLog.hostKeys.append(HostKey(pulse: pulse, inputs: inputs, parent: parent))
            let parentSeen = Seen(pulse: pulse, selectedID: inputs.selectedID, progress: capturedModel.canUndo ? 1 : 0,
                                  busy: inputs.busy, projectID: inputs.projectID,
                                  red: capturedPalette.value(at: 0).rgba.x, settingsOpen: capturedSettingsOpen)
            return VStack {
                // A separate mounted sibling proves the new parent transaction
                // reached UIKit before we inspect the equal boundary's child.
                MountedWitness(seen: parentSeen, identifier: WitnessID.parent).frame(height: 140)
                StudioObjectOperationBoundary(inputs: inputs, parent: parent) {
                    Probe(model: capturedModel, inputs: inputs, pulse: pulse, palette: capturedPalette,
                          settingsOpen: capturedSettingsOpen)
                }
            }.frame(maxWidth: 600).padding(16)
        }
    }

    func testUnrelatedParentRefreshIsFilteredWhileObservedModelAndSemanticUpdatesStillRender() async throws {
        let model = model(), refresh = Refresh(), log = Log()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Host(model: model, refresh: refresh, log: log))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        func wait(_ message: String, _ condition: @escaping () -> Bool) async {
            let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
            await fulfillment(of: [done], timeout: 3)
            if !condition() {
                let diagnostic = descendants(window).compactMap { view -> String? in
                    guard let id = view.accessibilityIdentifier,
                          [WitnessID.parent, WitnessID.child, WitnessID.menu].contains(id) else { return nil }
                    let location = "id=\(id) type=\(type(of: view)) frame=\(view.convert(view.bounds, to: window)) " +
                        "hidden=\(view.isHidden) alpha=\(view.alpha) window=\(view.window === window)"
                    if let label = view as? MountedLabel { return location + " text=\(label.text ?? "nil")" }
                    if let button = view as? UIButton {
                        let entries = button.menu.map(actions) ?? []
                        return location + " enabled=\(button.isEnabled) value=\(button.accessibilityValue ?? "nil") " +
                            "menu=\(button.menu.map { String(describing: ObjectIdentifier($0)) } ?? "nil") " +
                            entries.map { "action=\($0.identifier.rawValue) title=\($0.title) subtitle=\($0.subtitle ?? "nil") state=\($0.state.rawValue) attributes=\($0.attributes.rawValue)" }.joined(separator: " | ")
                    }
                    return location
                }.joined(separator: "\n")
                let attachment = XCTAttachment(string: message + "\n" + diagnostic)
                attachment.name = "object-boundary-mounted-failure"; attachment.lifetime = .keepAlways; add(attachment)
                print("OBJECT-BOUNDARY-MOUNTED-FAILURE " + message + "\n" + diagnostic)
            }
            XCTAssertTrue(condition(), message)
        }
        func descendants(_ view: UIView) -> [UIView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        func visible(_ view: UIView) -> Bool {
            guard view.window === window, !view.bounds.isEmpty,
                  window.bounds.contains(view.convert(view.bounds, to: window)) else { return false }
            var ancestor: UIView? = view
            while let node = ancestor {
                if node.isHidden || node.alpha <= 0.01 { return false }
                ancestor = node.superview
            }
            return true
        }
        func oneView<T: UIView>(_ type: T.Type, _ identifier: String) -> T? {
            window.layoutIfNeeded()
            let matches = descendants(window).compactMap { $0 as? T }.filter {
                $0.accessibilityIdentifier == identifier && visible($0)
            }
            return matches.count == 1 ? matches[0] : nil
        }
        func state(_ identifier: String) -> Seen? {
            guard let label = oneView(MountedLabel.self, identifier), let seen = label.seen,
                  label.text == seen.text else { return nil }
            return seen
        }
        func actions(_ menu: UIMenu) -> [UIAction] {
            menu.children.flatMap { element -> [UIAction] in
                if let action = element as? UIAction { return [action] }
                if let submenu = element as? UIMenu { return actions(submenu) }
                return []
            }
        }
        typealias Mounted = (seen: Seen, label: MountedLabel, button: UIButton, menu: UIMenu, action: UIAction)
        func mounted() -> Mounted? {
            guard let label = oneView(MountedLabel.self, WitnessID.child), let seen = label.seen,
                  label.text == seen.text, let button = oneView(UIButton.self, WitnessID.menu),
                  button.accessibilityValue == seen.text, let menu = button.menu else { return nil }
            let matches = actions(menu).filter { $0.identifier.rawValue == WitnessID.choice }
            guard matches.count == 1 else { return nil }
            let action = matches[0]
            guard action.title == seen.menuTitle, action.subtitle == seen.menuSubtitle,
                  action.state == (seen.selectedID == "b" ? .on : .off),
                  action.attributes.contains(.disabled) == (seen.busy || seen.settingsOpen),
                  button.isEnabled == !seen.settingsOpen else { return nil }
            return (seen, label, button, menu, action)
        }
        func receipt(_ name: String, _ sample: Mounted) {
            let parent = state(WitnessID.parent)?.text ?? "NO_MOUNTED_PARENT"
            let text = "mounted_parent:\n\(parent)\nmounted_child:\n\(sample.label.text ?? "nil")\n" +
                "label=\(ObjectIdentifier(sample.label)) button=\(ObjectIdentifier(sample.button)) " +
                "menu=\(ObjectIdentifier(sample.menu)) action=\(ObjectIdentifier(sample.action))"
            let attachment = XCTAttachment(string: text)
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        await wait("Initial mounted label and real native menu", {
            state(WitnessID.parent)?.pulse == 0 && mounted()?.seen.selectedID == "a"
        })
        let initial = try XCTUnwrap(mounted())
        XCTAssertEqual(initial.seen.pulse, 0)
        refresh.pulse = 1
        await wait("Unrelated parent publication reached mounted UIKit sibling", {
            state(WitnessID.parent)?.pulse == 1 && log.hostPulses.last == 1
        })
        let initialKey = try XCTUnwrap(log.hostKeys.first(where: { $0.pulse == 0 }))
        let refreshedKey = try XCTUnwrap(log.hostKeys.last(where: { $0.pulse == 1 }))
        XCTAssertEqual(initialKey.inputs, refreshedKey.inputs, "Unrelated fixture pulse must keep the actual captured input key equal")
        XCTAssertEqual(initialKey.parent, refreshedKey.parent, "Unrelated fixture pulse must keep the actual parent key equal")
        let unrelated = try XCTUnwrap(mounted())
        receipt("object-boundary-mounted-after-unrelated-refresh", unrelated)
        XCTAssertEqual(unrelated.seen.pulse, 0, "An equal value boundary must retain rendered pulse0 after the parent commits pulse1")
        XCTAssertTrue(unrelated.label === initial.label, "The mounted child label must survive an unrelated report")
        XCTAssertTrue(unrelated.button === initial.button, "The mounted native anchor must survive an unrelated report")
        XCTAssertTrue(unrelated.menu === initial.menu, "Display-identical reports must retain the real UIMenu")
        XCTAssertTrue(unrelated.action === initial.action, "Display-identical reports must retain the real menu action")

        // A live model value (Undo availability; slice progress and the preview
        // layer have their own publishers) is deliberately absent from the key.
        // The actual mounted child must update through its own StudioModel
        // observation.
        model.canUndo = true
        await wait("Observed child and parent commit the live value to actual UILabels", {
            state(WitnessID.parent)?.progress == 1 && mounted()?.seen.progress == 1
        })
        let progressKey = try XCTUnwrap(log.hostKeys.last)
        XCTAssertEqual(initialKey.inputs, progressKey.inputs, "Observed child progress is deliberately outside the semantic parent key")
        XCTAssertEqual(initialKey.parent, progressKey.parent)
        let progress = try XCTUnwrap(mounted())
        receipt("object-boundary-mounted-after-live-model-progress", progress)
        XCTAssertEqual(progress.seen.pulse, 0, "Live child progress must not install unrelated parent captures")
        XCTAssertTrue(progress.label === initial.label)
        XCTAssertTrue(progress.button === initial.button)
        XCTAssertTrue(progress.menu === initial.menu)
        XCTAssertTrue(progress.action === initial.action)
        model.selectedObjectID = "b"
        await wait("Real selection updates mounted label and real native menu", {
            mounted()?.seen.selectedID == "b" && mounted()?.seen.pulse == 1
        })
        let selected = try XCTUnwrap(mounted())
        XCTAssertEqual(selected.action.title, "Selected b")
        XCTAssertEqual(selected.action.state, .on)
        XCTAssertFalse(selected.menu === initial.menu, "A meaningful displayed menu change must replace the old menu")
        refresh.busyOverride = true
        await wait("Busy updates mounted content and action enablement", { mounted()?.seen.busy == true })
        XCTAssertTrue(try XCTUnwrap(mounted()).action.attributes.contains(.disabled))
        let nextProject = UUID(); refresh.projectOverride = nextProject
        await wait("Project identity updates mounted content and menu subtitle", { mounted()?.seen.projectID == nextProject })
        refresh.palette = StudioMaterialColors(hexValues: ["#0000FF"])
        await wait("Actual palette updates mounted content and menu subtitle", { mounted()?.seen.red == 0 })
        refresh.settingsOpen = true
        await wait("Presentation state updates mounted content and native anchor enablement", {
            mounted()?.seen.settingsOpen == true && mounted()?.button.isEnabled == false
        })
        receipt("object-boundary-mounted-after-semantic-updates", try XCTUnwrap(mounted()))
    }
}

/// A real mounted representable must agree with SwiftUI's disabled environment,
/// not merely mark UIActions disabled in a direct coordinator-only test.
@MainActor final class StudioNativeMenuMountedEnablementTests: XCTestCase {
    private static let buttonID = "native-menu.enabled.mounted"
    private static let actionID = "native-menu.enabled.choice"
    private final class State: ObservableObject {
        @Published var explicitEnabled = true
        @Published var inheritedDisabled = false
        @Published var revision = 0
        var received: [Int] = []
        var marker: String {
            "explicit=\(explicitEnabled) inheritedDisabled=\(inheritedDisabled) revision=\(revision)"
        }
    }
    private struct Host: View {
        @ObservedObject var state: State
        var body: some View {
            let target = state
            let revision = state.revision
            StudioNativeMenuButton(sections: [[.init(id: StudioNativeMenuMountedEnablementTests.actionID,
                title: "Choice", selected: true)]], enabled: state.explicitEnabled,
                actions: [StudioNativeMenuMountedEnablementTests.actionID: { target.received.append(revision) }],
                accessibilityLabel: "Mounted enabled state", accessibilityValue: state.marker,
                identifier: StudioNativeMenuMountedEnablementTests.buttonID)
                .disabled(state.inheritedDisabled)
                .frame(width: 180, height: 44)
        }
    }

    func testMountedExplicitAndInheritedDisableRetainsAnchorAndGuardsOldActions() async throws {
        let state = State()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Host(state: state))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
        func actions(_ menu: UIMenu) -> [UIAction] {
            menu.children.flatMap { element -> [UIAction] in
                if let action = element as? UIAction { return [action] }
                if let child = element as? UIMenu { return actions(child) }
                return []
            }
        }
        typealias Sample = (button: UIButton, menu: UIMenu, action: UIAction)
        func sample() -> Sample? {
            window.layoutIfNeeded()
            let buttons = descendants(window).compactMap { $0 as? UIButton }.filter {
                $0.accessibilityIdentifier == Self.buttonID && $0.window === window &&
                !$0.isHidden && $0.alpha > 0.01 && !$0.bounds.isEmpty &&
                window.bounds.contains($0.convert($0.bounds, to: window))
            }
            guard buttons.count == 1, let menu = buttons[0].menu else { return nil }
            let matches = actions(menu).filter { $0.identifier.rawValue == Self.actionID }
            guard matches.count == 1 else { return nil }
            return (buttons[0], menu, matches[0])
        }
        var anchor: UIButton?
        var trace: [String] = []
        func require(_ name: String, enabled: Bool) async throws -> Sample {
            let marker = state.marker
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let current = sample() else { return false }
                return current.button.accessibilityValue == marker && current.button.isEnabled == enabled &&
                    current.action.attributes.contains(.disabled) == !enabled
            }, object: nil)
            await fulfillment(of: [ready], timeout: 3)
            let current = try XCTUnwrap(sample(), name + " must keep one mounted native button/menu/action")
            XCTAssertEqual(current.button.accessibilityValue, marker, name)
            XCTAssertEqual(current.button.isEnabled, enabled, name + " actual mounted UIButton state")
            XCTAssertEqual(current.action.attributes.contains(.disabled), !enabled, name + " action state")
            if let anchor { XCTAssertTrue(current.button === anchor, name + " retains the native anchor") }
            else { anchor = current.button }
            trace.append("\(name) \(marker) enabled=\(current.button.isEnabled) attributes=\(current.action.attributes.rawValue) " +
                "button=\(ObjectIdentifier(current.button)) menu=\(ObjectIdentifier(current.menu)) action=\(ObjectIdentifier(current.action))")
            return current
        }
        defer {
            let attachment = XCTAttachment(string: trace.joined(separator: "\n"))
            attachment.name = "native-menu-mounted-enabled-transitions"; attachment.lifetime = .keepAlways; add(attachment)
        }
        let initial = try await require("initial", enabled: true)
        initial.button.sendAction(initial.action)
        XCTAssertEqual(state.received, [0])
        state.revision = 1
        let callback = try await require("callback-only refresh", enabled: true)
        XCTAssertTrue(callback.menu === initial.menu, "Callback-only changes preserve the real menu")
        XCTAssertTrue(callback.action === initial.action)
        callback.button.sendAction(initial.action)
        XCTAssertEqual(state.received, [0, 1], "Retained action resolves the latest callback")

        state.explicitEnabled = false
        let explicitOff = try await require("explicit disabled", enabled: false)
        explicitOff.button.sendAction(initial.action)
        explicitOff.button.sendAction(explicitOff.action)
        XCTAssertEqual(state.received, [0, 1], "Retained/current actions cannot dispatch while explicit disabled")
        state.explicitEnabled = true
        let explicitOn = try await require("explicit re-enabled", enabled: true)
        explicitOn.button.sendAction(initial.action)
        XCTAssertEqual(state.received, [0, 1, 1])

        state.inheritedDisabled = true
        let inheritedOff = try await require("inherited disabled", enabled: false)
        inheritedOff.button.sendAction(initial.action)
        inheritedOff.button.sendAction(inheritedOff.action)
        XCTAssertEqual(state.received, [0, 1, 1], "Inherited disabled also blocks retained/current actions")
        state.inheritedDisabled = false
        let inheritedOn = try await require("inherited re-enabled", enabled: true)
        inheritedOn.button.sendAction(initial.action)
        XCTAssertEqual(state.received, [0, 1, 1, 1])

        state.explicitEnabled = false
        let firstOff = try await require("explicit disabled before crossing flags", enabled: false)
        state.inheritedDisabled = true
        let bothOff = try await require("both disabled", enabled: false)
        XCTAssertTrue(bothOff.menu === firstOff.menu, "Identical effective availability retains menu cache")
        state.inheritedDisabled = false
        let stillOff = try await require("inherited enabled cannot override explicit disabled", enabled: false)
        XCTAssertTrue(stillOff.menu === bothOff.menu)
        stillOff.button.sendAction(initial.action)
        stillOff.button.sendAction(stillOff.action)
        XCTAssertEqual(state.received, [0, 1, 1, 1])
        state.explicitEnabled = true
        let final = try await require("final re-enabled", enabled: true)
        final.button.sendAction(initial.action)
        XCTAssertEqual(state.received, [0, 1, 1, 1, 1])
    }
}

@MainActor final class StudioSidebarObjectNativeMenuTests: XCTestCase {
    private typealias Descriptor = StudioSidebarObjectMenuDescriptor
    private typealias Entry = StudioNativeMenuButton.Entry
    private typealias Item = StudioNativeMenuButton.Item

    private func volume(_ id: String, kind: StudioVolumeKind = .part, triangles: Int = 100) -> StudioVolume {
        StudioVolume(json: ["id": id, "name": id, "type": kind.rawValue, "triangle_count": triangles])!
    }
    private func object(parts: Int = 1) -> StudioObject {
        var value = StudioObject(id: "10", name: "Cube", instances: [], dimensions: [20, 20, 20])
        value.volumes = (0..<parts).map { volume("part\($0)") }
        value.filament = 2
        return value
    }
    private var filaments: [Descriptor.Filament] {
        [.init(number: 1, title: "1 · PLA alias", color: "#123456"),
         .init(number: 2, title: "2 · PETG alias", color: "#654321")]
    }
    private func plates(_ object: StudioObject) -> StudioPlateLayout {
        var layout = StudioPlateLayout()
        layout.plates = [StudioPlate(index: 0, members: [.init(objectID: object.id, instanceID: "i")]),
                         StudioPlate(index: 1, name: "Destination")]
        return layout
    }
    private func context(_ object: StudioObject, project: UUID = UUID(uuidString: "B3FDF8B8-2725-48BC-B2A2-B53D03A31515")!,
                         generation: Int = 0, documentRevision: UInt64 = 0) -> Descriptor.Context {
        .init(projectID: project, generation: generation, documentRevision: documentRevision, objects: [object], initialized: true, busy: false,
              plates: plates(object), filaments: filaments)
    }
    private func group(_ id: String, in entries: [Entry]) -> (title: String, inline: Bool, children: [Entry], image: String?)? {
        for entry in entries {
            if case let .group(key, title, inline, children, image, _) = entry {
                if key == id { return (title, inline, children, image) }
                if let nested = group(id, in: children) { return nested }
            }
        }
        return nil
    }
    private func title(_ entry: Entry) -> String {
        switch entry { case .action(let item): return item.title; case .group(_, let title, _, _, _, _): return title }
    }
    private func actions(_ menu: UIMenu) -> [UIAction] {
        menu.children.flatMap { element -> [UIAction] in
            if let action = element as? UIAction { return [action] }
            if let child = element as? UIMenu { return actions(child) }
            return []
        }
    }

    func testFullHierarchyPreservesComplexChoicesOrderingIconsAndIntents() throws {
        let value = object(parts: 2)
        let menu = Descriptor(object: value, plates: plates(value), filaments: filaments)
        XCTAssertEqual(menu.entries.map(title), ["", "Add to object", "Tools", "", "Layer height", "Move to plate", ""])
        XCTAssertEqual(try XCTUnwrap(group("object.actions", in: menu.entries)).children.map(title), ["Rename…", "Clone", "Delete"])
        XCTAssertEqual(try XCTUnwrap(group("object.tools", in: menu.entries)).children.map(title),
                       ["Center on plate", "Split", "Simplify", "Subdivision mesh (loses paint)", "Repair", "Brim ears…", "Export as STL…"])
        XCTAssertEqual(try XCTUnwrap(group("object.transforms", in: menu.entries)).children.map(title),
                       ["Move", "Rotate", "Scale", "Auto orient", "Mirror"])
        XCTAssertEqual(try XCTUnwrap(group("volume.add", in: menu.entries)).image, "plus.square.on.square")
        XCTAssertEqual(try XCTUnwrap(group("object.tools", in: menu.entries)).image, "wrench.and.screwdriver")
        XCTAssertEqual(try XCTUnwrap(group("object.moveToPlate", in: menu.entries)).image, "arrow.right.square")
        for kind in StudioVolumeKind.allCases {
            let prefix = "volume.add." + kind.wire
            let kindMenu = try XCTUnwrap(group(prefix, in: menu.entries))
            XCTAssertEqual(kindMenu.title, kind.addTitle)
            XCTAssertEqual(kindMenu.image, kind.symbol)
            let shapes = try XCTUnwrap(group(prefix + ".shapes", in: kindMenu.children))
            XCTAssertEqual(shapes.title, kind.subtitle); XCTAssertTrue(shapes.inline)
            XCTAssertEqual(shapes.children.map(title), StudioVolumeShape.allCases.map(\.title))
            for shape in StudioVolumeShape.allCases {
                XCTAssertEqual(menu.intents[prefix + "." + shape.rawValue], .addVolume(kind, shape))
            }
            XCTAssertEqual(menu.intents[prefix + ".file"], .file(kind, svg: false))
        }
        XCTAssertEqual(menu.intents["svg.open"], .file(.part, svg: true))
        XCTAssertEqual(menu.intents["text.open"], .text)
        XCTAssertEqual(menu.intents["range.add"], .addRange)
        XCTAssertEqual(menu.intents["subdivide"], .subdivide)
        XCTAssertEqual(menu.intents["export.stl"], .exportSTL)
        XCTAssertEqual(menu.intents["brim.open"], .brimEars)
        for percent in [75, 50, 25, 10] { XCTAssertEqual(menu.intents["simplify.\(percent)"], .simplify(percent: percent)) }
        XCTAssertEqual(menu.intents["simplify.custom"], .simplifyPanel, "Any amount, with the result on the canvas")
        XCTAssertEqual(menu.intents["repair"], .repair)
        let leaves = menu.entries.flatMap(\.items)
        XCTAssertEqual(leaves.first { $0.id == "repair" }?.enabled, false, "A model without mesh errors has nothing to repair")
        XCTAssertEqual(leaves.count, Set(leaves.map(\.id)).count, "No duplicate dispatch identities")
        XCTAssertEqual(Set(leaves.map(\.id)), Set(menu.intents.keys), "Every visible operation has exactly one intent")
        XCTAssertEqual(leaves.first { $0.id == "object.delete" }?.destructive, true)
    }

    func testCurrentChoicesAndDisabledDestinationsMatchObjectState() throws {
        let value = object(parts: 2)
        let menu = Descriptor(object: value, plates: plates(value), filaments: filaments)
        let items = Dictionary(uniqueKeysWithValues: menu.entries.flatMap(\.items).map { ($0.id, $0) })
        XCTAssertEqual(items["split.parts"]?.enabled, false)
        XCTAssertEqual(items["object.adaptive.reset"]?.enabled, false)
        XCTAssertEqual(items["object.moveToPlate.0"]?.enabled, false)
        XCTAssertEqual(items["object.moveToPlate.1"]?.enabled, true)
        XCTAssertEqual(items["object.filament.2"]?.selected, true)
        XCTAssertNil(items["object.filament.2"]?.swatchHex)
        XCTAssertEqual(items["object.filament.1"]?.selected, false)
        XCTAssertEqual(items["object.filament.1"]?.swatchHex, "#123456")
        XCTAssertEqual(items["object.printable"]?.title, "Don't print")
        XCTAssertEqual(menu.intents["object.printable"], .printable(false))
        var changed = object(); changed.adaptiveLayers = true; changed.printable = false
        let other = Descriptor(object: changed, plates: StudioPlateLayout(), filaments: filaments)
        XCTAssertNil(group("object.moveToPlate", in: other.entries))
        XCTAssertEqual(other.entries.flatMap(\.items).first { $0.id == "split.parts" }?.enabled, true)
        XCTAssertEqual(other.entries.flatMap(\.items).first { $0.id == "object.adaptive.reset" }?.enabled, true)
        XCTAssertEqual(other.entries.flatMap(\.items).first { $0.id == "object.printable" }?.title, "Print")
        XCTAssertEqual(other.intents["object.printable"], .printable(true))
    }

    func testNestedMenuRetainsIdentityFreshCallbacksAndDisabledAncestorGuards() throws {
        let value = object()
        let descriptor = Descriptor(object: value, plates: plates(value), filaments: filaments)
        let coordinator = StudioNativeMenuButton.Coordinator(), button = UIButton(type: .custom)
        let id = "object.filament.1"
        var received: [Int] = []
        coordinator.update(button, entries: descriptor.entries, enabled: true, actions: [id: { received.append(-1) }])
        let initial = try XCTUnwrap(button.menu)
        let add = try XCTUnwrap(initial.children.first { $0.accessibilityIdentifier == "volume.add" } as? UIMenu)
        XCTAssertEqual(add.identifier.rawValue, "volume.add"); XCTAssertNotNil(add.image)
        let old = try XCTUnwrap(actions(initial).first { $0.identifier.rawValue == id })
        for refresh in 0..<20 {
            coordinator.update(button, entries: descriptor.entries, enabled: true, actions: [id: { received.append(refresh) }])
            XCTAssertTrue(button.menu === initial)
            XCTAssertTrue(button.menu?.children.first { $0.accessibilityIdentifier == "volume.add" } === add)
        }
        button.sendAction(old); XCTAssertEqual(received, [19])
        coordinator.update(button, entries: descriptor.entries, enabled: false, actions: [id: { received.append(100) }])
        XCTAssertTrue(try XCTUnwrap(button.menu).children.count > 0)
        XCTAssertTrue(actions(try XCTUnwrap(button.menu)).allSatisfy { $0.attributes.contains(.disabled) })
        button.sendAction(old); XCTAssertEqual(received, [19], "A disabled anchor blocks retained nested choices")
        coordinator.update(button, entries: descriptor.entries, enabled: true, actions: [id: { received.append(20) }])
        let oldSplit = try XCTUnwrap(actions(try XCTUnwrap(button.menu)).first { $0.identifier.rawValue == "split.parts" })
        let twoParts = object(parts: 2)
        let disabled = Descriptor(object: twoParts, plates: plates(twoParts), filaments: filaments)
        coordinator.update(button, entries: disabled.entries, enabled: true, actions: ["split.parts": { received.append(99) }])
        XCTAssertTrue(try XCTUnwrap(actions(try XCTUnwrap(button.menu)).first { $0.identifier.rawValue == "split.parts" }).attributes.contains(.disabled))
        button.sendAction(oldSplit); XCTAssertEqual(received, [19])
        coordinator.update(button, entries: descriptor.entries + descriptor.entries, enabled: true, actions: [id: { received.append(99) }])
        button.sendAction(old); XCTAssertEqual(received, [19], "Duplicates across nested groups fail closed")
        coordinator.invalidate(); button.sendAction(old); XCTAssertEqual(received, [19])
    }

    func testScopeAndSubdivisionIntentDoNotCrossProjectOrTargetLifetime() {
        let a = UUID(uuidString: "B3FDF8B8-2725-48BC-B2A2-B53D03A31515")!
        let b = UUID(uuidString: "2012AC58-B0D8-472B-BD2E-0DC1EDE7382F")!
        var value = object(); value.volumes = [volume("part", triangles: 250_000)]
        let below = StudioSubdivisionIntent(object: value)
        XCTAssertEqual(below.after, 1_000_000); XCTAssertFalse(below.requiresConfirmation)
        value.volumes = [volume("part", triangles: 250_001)]
        let above = StudioSubdivisionIntent(object: value)
        XCTAssertEqual(above.after, 1_000_004); XCTAssertTrue(above.requiresConfirmation)
        XCTAssertEqual(above.title, "Subdivide “Cube”?")
        let negative = volume("negative", kind: .negative, triangles: 100)
        value.volumes.append(negative)
        XCTAssertEqual(StudioSubdivisionIntent(object: value).after, 1_000_404, "Existing threshold counts all volume kinds")
        XCTAssertEqual(StudioSubdivisionIntent(object: value, volume: negative).after, 400)
        let scope = Descriptor.Scope(projectID: a, generation: 0, documentRevision: 0, objectID: value.id)
        XCTAssertTrue(scope.allows(projectID: a, generation: 0, documentRevision: 0, objects: [value], initialized: true, busy: false))
        XCTAssertFalse(scope.allows(projectID: b, generation: 0, documentRevision: 0, objects: [value], initialized: true, busy: false), "Reused object ID cannot cross documents")
        XCTAssertFalse(scope.allows(projectID: a, generation: 0, documentRevision: 0, objects: [], initialized: true, busy: false))
        XCTAssertFalse(scope.allows(projectID: a, generation: 0, documentRevision: 0, objects: [value], initialized: false, busy: false))
        XCTAssertFalse(scope.allows(projectID: a, generation: 0, documentRevision: 0, objects: [value], initialized: true, busy: true))
        XCTAssertFalse(scope.allows(projectID: a, generation: 1, documentRevision: 0, objects: [value], initialized: true, busy: false),
                       "Restoring the same project and object IDs retires the previous generation")
        XCTAssertFalse(scope.allows(projectID: a, generation: 0, documentRevision: 0, objects: [value, value], initialized: true, busy: false))
        let pending = StudioSidebarSubdivisionConfirmation(scope: scope, intent: above)
        XCTAssertFalse(pending.scope.allows(projectID: b, generation: 0, documentRevision: 0, objects: [value], initialized: true, busy: false))
        let sameTarget = context(above.object, project: a)
        XCTAssertEqual(pending.liveIntent(in: sameTarget), above)
        var restored = sameTarget; restored.generation += 1
        XCTAssertNil(pending.liveIntent(in: restored), "Same UUID/IDs after restore cannot confirm the prior mesh")
        var edited = sameTarget; edited.documentRevision += 1
        XCTAssertNil(pending.liveIntent(in: edited), "A real edit retires a pending modal even with equal target IDs")
        var changed = sameTarget; changed.objects = [value]
        XCTAssertNil(pending.liveIntent(in: changed), "A same-generation changed target must not reuse a frozen confirmation")
        XCTAssertEqual(pending.liveIntent(in: sameTarget), above, "Unchanged target/context keeps its confirmation")
    }

    func testRetainedActionsValidateLiveLeavesIntentAndSnapshotBeforeUICommit() throws {
        var initial = object(); initial.adaptiveLayers = true
        var live = context(initial)
        let scope = Descriptor.Scope(projectID: live.projectID, generation: live.generation, documentRevision: live.documentRevision, objectID: initial.id)
        let displayed = Descriptor(object: initial, plates: live.plates, filaments: live.filaments)
        let coordinator = StudioNativeMenuButton.Coordinator(), button = UIButton(type: .custom)
        var received: [Descriptor.Resolution] = []
        func handlers(_ description: Descriptor) -> [String: () -> Void] {
            description.intents.map { id, expected in
                (id, {
                    if let resolved = Descriptor.resolve(id: id, expected: expected, scope: scope, context: live) {
                        received.append(resolved)
                    }
                })
            }.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        coordinator.update(button, entries: displayed.entries, enabled: true, actions: handlers(displayed))
        let menu = try XCTUnwrap(button.menu)
        func old(_ id: String) throws -> UIAction { try XCTUnwrap(actions(menu).first { $0.identifier.rawValue == id }) }
        let split = try old("split.parts"), destination = try old("object.moveToPlate.1")
        let reset = try old("object.adaptive.reset"), printAction = try old("object.printable")
        let rename = try old("object.rename"), subdivision = try old("subdivide"), filament = try old("object.filament.1")

        // No coordinator/representable update occurs during these mutations.
        live.objects[0].volumes.append(volume("new-part"))
        button.sendAction(split)
        live.objects = [initial]; live.plates = StudioPlateLayout()
        button.sendAction(destination) // Removed nested destination.
        live.plates = plates(initial)
        live.plates.plates[1] = StudioPlate(index: 1, members: [.init(objectID: initial.id, instanceID: "i")])
        button.sendAction(destination) // Still exists but now disabled.
        live.objects[0].adaptiveLayers = false
        button.sendAction(reset)
        live.filaments.append(filaments[0])
        button.sendAction(filament) // Duplicate current leaf IDs fail closed.
        live.filaments = filaments
        live.objects[0].printable = false
        button.sendAction(printAction) // Old Don't print is not the new Print intent.
        XCTAssertTrue(received.isEmpty, "Live disabled/removed/duplicate/changed-intent actions are rejected before UI commit")

        var renamed = StudioObject(id: initial.id, name: "Current live name", instances: [], dimensions: [20, 20, 20])
        renamed.volumes = [volume("current-mesh", triangles: 250_001)]
        renamed.printable = false
        live.objects = [renamed]; live.plates = plates(renamed)
        button.sendAction(rename)
        XCTAssertEqual(received.last?.object.name, "Current live name")
        button.sendAction(subdivision)
        XCTAssertTrue(StudioSubdivisionIntent(object: try XCTUnwrap(received.last).object).requiresConfirmation,
                      "Subdivide uses the live mesh snapshot, not the originally displayed object")

        let count = received.count
        let refreshed = Descriptor(object: renamed, plates: live.plates, filaments: live.filaments)
        coordinator.update(button, entries: refreshed.entries, enabled: true, actions: handlers(refreshed))
        button.sendAction(printAction)
        XCTAssertEqual(received.count, count, "After commit an old UIAction token still cannot become the opposite intent")
        let currentPrint = try XCTUnwrap(actions(try XCTUnwrap(button.menu)).first { $0.identifier.rawValue == "object.printable" })
        button.sendAction(currentPrint)
        XCTAssertEqual(received.last?.intent, .printable(true))
        let beforeRestore = received.count
        live.generation += 1
        button.sendAction(rename); button.sendAction(subdivision)
        XCTAssertEqual(received.count, beforeRestore, "Same UUID/ID after restore rejects retained actions before another UI commit")
    }

    func testRetainedActionsRejectDeleteThenUndoWithSameIDsBeforeUICommit() throws {
        var original = object()
        original.volumes = [volume("same-part", triangles: 250_001)]
        var live = context(original, documentRevision: 41)
        let scope = Descriptor.Scope(projectID: live.projectID, generation: live.generation,
                                     documentRevision: live.documentRevision, objectID: original.id)
        let displayed = Descriptor(object: original, plates: live.plates, filaments: live.filaments)
        let pending = StudioSidebarSubdivisionConfirmation(scope: scope, intent: .init(object: original))
        let coordinator = StudioNativeMenuButton.Coordinator(), button = UIButton(type: .custom)
        var invoked = 0
        coordinator.update(button, entries: displayed.entries, enabled: true, actions: ["object.rename": {
            guard Descriptor.resolve(id: "object.rename", expected: .rename, scope: scope, context: live) != nil else { return }
            invoked += 1
        }])
        let old = try XCTUnwrap(actions(try XCTUnwrap(button.menu)).first { $0.identifier.rawValue == "object.rename" })
        // Core changed()/restore() each increment revision. UIKit has not seen
        // either snapshot; final object values and IDs intentionally equal the original.
        live.objects = []; live.documentRevision += 1
        live.objects = [original]; live.documentRevision += 1
        XCTAssertEqual(live.projectID, scope.projectID); XCTAssertEqual(live.generation, scope.generation)
        XCTAssertEqual(live.objects, [original])
        button.sendAction(old)
        XCTAssertEqual(invoked, 0, "Delete→Undo cannot resurrect a previously displayed operation")
        XCTAssertNil(pending.liveIntent(in: live), "Equal mesh values after Undo cannot resurrect the old confirmation")
    }

    private final class OwnerState: ObservableObject {
        @Published var project = UUID(uuidString: "B3FDF8B8-2725-48BC-B2A2-B53D03A31515")!
        @Published var generation = 0
        @Published var present = true
        @Published var callbackStamp = 0
        @Published var documentRevision: UInt64 = 0
        @Published var inheritedDisabled = false
        var received: [String] = []
        var stamp: String { project.uuidString + ":\(generation):\(documentRevision):\(callbackStamp)" }
        let object = StudioObject(id: "10", name: "Cube", instances: [], dimensions: [20, 20, 20])
    }
    private struct OwnerHost: View {
        @ObservedObject var state: OwnerState
        var body: some View {
            let target = state
            let scope = Descriptor.Scope(projectID: state.project, generation: state.generation, documentRevision: state.documentRevision, objectID: state.object.id)
            let stamp = state.stamp
            Group {
                if state.present {
                    StudioSidebarObjectMenuPresenter(scope: scope,
                        entries: [.group(id: "tools", title: "Tools", inline: false,
                                         children: [.action(.init(id: "same-action", title: "Choice"))], systemImage: "wrench.and.screwdriver")],
                        actions: ["same-action": {
                            guard scope.allows(projectID: target.project, generation: target.generation, documentRevision: target.documentRevision, objects: target.present ? [target.object] : [],
                                               initialized: true, busy: false) else { return }
                            target.received.append(stamp)
                        }], name: "callback\(state.callbackStamp)", enabled: true)
                        .disabled(state.inheritedDisabled)
                        .frame(width: 44, height: 44)
                }
            }
        }
    }

    func testMountedPresenterRetiresOldActionsOnRestoreProjectReuseAndRemoval() async throws {
        let state = OwnerState()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: OwnerHost(state: state))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
        func buttons() -> [UIButton] {
            window.layoutIfNeeded()
            return descendants(window).compactMap { $0 as? UIButton }.filter {
                $0.accessibilityIdentifier == "object.menu.10" && $0.window === window && !$0.isHidden &&
                $0.alpha > 0.01 && !$0.bounds.isEmpty && window.bounds.contains($0.convert($0.bounds, to: window))
            }
        }
        typealias Sample = (button: UIButton, menu: UIMenu, action: UIAction)
        func sample() -> Sample? {
            let current = buttons()
            guard current.count == 1, let menu = current[0].menu,
                  let action = actions(menu).first(where: { $0.identifier.rawValue == "same-action" }) else { return nil }
            return (current[0], menu, action)
        }
        func require(_ message: String, _ ready: @escaping () -> Bool) async {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in ready() }, object: nil)
            await fulfillment(of: [expectation], timeout: 3)
            XCTAssertTrue(ready(), message)
        }
        await require("initial presenter") { sample()?.button.accessibilityLabel == "More for callback0" }
        let first = try XCTUnwrap(sample())
        first.button.sendAction(first.action)
        XCTAssertEqual(state.received, [state.stamp])
        state.callbackStamp = 1
        await require("callback refresh") { sample()?.button.accessibilityLabel == "More for callback1" }
        let refresh = try XCTUnwrap(sample())
        XCTAssertTrue(refresh.button === first.button); XCTAssertTrue(refresh.menu === first.menu)
        refresh.button.sendAction(first.action)
        XCTAssertEqual(state.received.last, state.stamp)

        // Simulate committed Delete→Undo coalescing before any UI render.
        state.present = false; state.documentRevision += 1
        state.present = true; state.documentRevision += 1
        let beforeUndo = state.received.count
        first.button.sendAction(first.action)
        XCTAssertEqual(state.received.count, beforeUndo, "Existing revision rejects same-ID resurrection before commit")
        await require("same owner after Delete→Undo revision") { sample().map { $0.button !== first.button } ?? false }
        let undone = try XCTUnwrap(sample())
        undone.button.sendAction(first.action)
        XCTAssertEqual(state.received.count, beforeUndo, "Old UIAction stays retired after native refresh")
        undone.button.sendAction(undone.action)
        XCTAssertEqual(state.received.last, state.stamp)

        state.generation += 1
        let beforeRestore = state.received.count
        undone.button.sendAction(undone.action)
        XCTAssertEqual(state.received.count, beforeRestore, "Same-project restore is rejected before UI commit")
        await require("same UUID/ID after restore generation") { sample().map { $0.button !== undone.button } ?? false }
        let restored = try XCTUnwrap(sample())
        restored.button.sendAction(undone.action)
        XCTAssertEqual(state.received.count, beforeRestore)
        restored.button.sendAction(restored.action)
        XCTAssertEqual(state.received.last, state.stamp)

        state.project = UUID(uuidString: "2012AC58-B0D8-472B-BD2E-0DC1EDE7382F")!
        let count = state.received.count
        restored.button.sendAction(restored.action)
        XCTAssertEqual(state.received.count, count, "Captured scope rejects the old project before a UI commit")
        await require("new project with same object/action IDs") { sample().map { $0.button !== restored.button } ?? false }
        let replacement = try XCTUnwrap(sample())
        replacement.button.sendAction(restored.action)
        XCTAssertEqual(state.received.count, count, "Retired coordinator cannot retarget its old action")
        replacement.button.sendAction(replacement.action)
        XCTAssertEqual(state.received.last, state.stamp)

        state.present = false
        let afterReplacement = state.received.count
        replacement.button.sendAction(replacement.action)
        XCTAssertEqual(state.received.count, afterReplacement, "Removed target is rejected before retirement")
        await require("owner removed") { buttons().isEmpty }
        state.present = true
        await require("same scope reinserted") { sample().map { $0.button !== replacement.button } ?? false }
        let reinserted = try XCTUnwrap(sample())
        reinserted.button.sendAction(replacement.action)
        XCTAssertEqual(state.received.count, afterReplacement, "Retired action cannot attach to a new coordinator")
        state.inheritedDisabled = true
        await require("inherited disabled") {
            sample().map { !$0.button.isEnabled && $0.action.attributes.contains(.disabled) } ?? false
        }
        reinserted.button.sendAction(reinserted.action)
        XCTAssertEqual(state.received.count, afterReplacement)
    }
}

@MainActor final class StudioBarObjectNativeMenuTests: XCTestCase {
    private typealias D = StudioBarObjectMenuDescriptor
    private typealias Entry = StudioNativeMenuButton.Entry
    private typealias Group = (title: String, children: [Entry], image: String?, presentation: StudioNativeMenuButton.GroupPresentation)

    private func object(parts: Int = 1, triangles: Int = 100) -> StudioObject {
        var object = StudioObject(id: "bar-10", name: "Bar object", instances: [], dimensions: [20, 20, 20])
        object.volumes = (0..<parts).map { StudioVolume(json: ["id": "v\($0)", "type": StudioVolumeKind.part.rawValue,
                                                             "triangle_count": triangles])! }
        object.bottom = 2
        object.ownSettings = ["wall_loops": "3"]
        return object
    }
    private func renamed(_ object: StudioObject, _ name: String) -> StudioObject {
        StudioObject(id: object.id, name: name, instances: object.instances, dimensions: object.dimensions,
            bottom: object.bottom, filament: object.filament, partFilaments: object.partFilaments,
            printable: object.printable, adaptiveLayers: object.adaptiveLayers, partCount: object.partCount,
            volumes: object.volumes, layerRanges: object.layerRanges, brimEars: object.brimEars,
            ownSettings: object.ownSettings, cutLinked: object.cutLinked)
    }
    private func context(_ object: StudioObject) -> D.Context {
        .init(shared: .init(projectID: UUID(uuidString: "533A6427-517C-473A-9920-C98D6E451C7B")!, generation: 2,
                           documentRevision: 7, objects: [object], initialized: true, busy: false,
                           plates: StudioPlateLayout(), filaments: []), selectedID: object.id, multiple: false,
              mirrored: false, measuring: false, hasCut: true, hasPaste: true, canCut: true, canPaste: true,
              severalFilaments: true, primeTower: true, flush: [.infill: false, .object: true, .support: false],
              hasSettingsClipboard: true)
    }
    private func scope(_ c: D.Context) -> D.Scope {
        .init(projectID: c.shared.projectID, generation: c.shared.generation,
              documentRevision: c.shared.documentRevision, objectID: "bar-10")
    }
    private func descriptor(_ c: D.Context) -> D { D(object: c.shared.objects[0], context: c) }
    private func group(_ id: String, _ entries: [Entry]) -> Group? {
        for entry in entries {
            if case let .group(key, title, _, children, image, presentation) = entry {
                if key == id { return (title, children, image, presentation) }
                if let nested = group(id, children) { return nested }
            }
        }
        return nil
    }
    private func title(_ entry: Entry) -> String {
        switch entry { case .action(let item): return item.title; case .group(_, let title, _, _, _, _): return title }
    }
    private func actions(_ menu: UIMenu) -> [UIAction] {
        menu.children.flatMap { child -> [UIAction] in
            if let action = child as? UIAction { return [action] }
            if let nested = child as? UIMenu { return actions(nested) }
            return []
        }
    }
    private func menus(_ menu: UIMenu) -> [UIMenu] { [menu] + menu.children.compactMap { $0 as? UIMenu }.flatMap(menus) }

    func testCompleteBarTreeOrderCommonChoicesAndClipboardPalette() throws {
        let c = context(object(parts: 2)), menu = descriptor(c)
        XCTAssertEqual(menu.entries.map(title), ["", "Rename…", "", "", "Add to object", "Tools"])
        // Bambu Studio's Clone with a count and Fill bed with copies: reachable from the bar's menu.
        XCTAssertEqual(try XCTUnwrap(group("selection.copies", menu.entries)).children.map(title),
                       ["Clone several…", "Fill the plate with copies"])
        XCTAssertEqual(menu.intents["selection.clone.several"], .cloneSeveral)
        XCTAssertEqual(menu.intents["selection.clone.fillPlate"], .fillPlate)
        let clipboard = try XCTUnwrap(group("selection.clipboard", menu.entries))
        XCTAssertTrue(clipboard.presentation.palette)
        XCTAssertEqual(clipboard.children.map(title), ["Copy", "Cut", "Paste"])
        XCTAssertEqual(try XCTUnwrap(group("selection.placement", menu.entries)).children.map(title),
                       ["Auto orient", "Lay on largest face", "Mirror", "Place on plate", "Exact position & size…"])
        XCTAssertEqual(try XCTUnwrap(group("selection.place", menu.entries)).children.map(title),
                       ["Center on plate", "Drop to plate", "Scale to fit plate"])
        XCTAssertEqual(try XCTUnwrap(group("selection.tools", menu.entries)).children.map(title),
                       ["Split", "Simplify", "Subdivision mesh (loses paint)", "Mesh boolean…", "Brim ears…", "Layer height",
                        "Export as STL…", "Units", "Flush options", ""])
        XCTAssertEqual(try XCTUnwrap(group("selection.layers", menu.entries)).children.map(title),
                       ["Variable layer height", "Adaptive layer height", "Reset layer height"])
        XCTAssertEqual(try XCTUnwrap(group("selection.processSettings", menu.entries)).children.map(title),
                       ["Copy process settings", "Paste process settings"])
        let common = D.Shared(object: c.shared.objects[0], plates: c.shared.plates, filaments: c.shared.filaments)
        let imported = [common.shared.addVolume, common.shared.split, common.shared.simplify,
                        common.shared.subdivide, common.shared.brim, common.shared.exportSTL]
        let leaves = menu.entries.flatMap(\.items)
        for leaf in imported.flatMap(\.items) {
            XCTAssertEqual(leaves.first { $0.id == leaf.id }, leaf, "Common labels, icons, choices and token stay identical")
            XCTAssertEqual(menu.intents[leaf.id], common.intents[leaf.id].map(D.Intent.common))
        }
        var supported: Set<D.Shared.Intent> = [.file(.part, svg: true), .text, .addRange,
            .split(toParts: true), .split(toParts: false), .subdivide, .brimEars, .exportSTL]
        for kind in StudioVolumeKind.allCases {
            supported.insert(.file(kind, svg: false))
            for shape in StudioVolumeShape.allCases { supported.insert(.addVolume(kind, shape)) }
        }
        for percent in [75, 50, 25, 10] { supported.insert(.simplify(percent: percent)) }
        supported.insert(.simplifyPanel)
        XCTAssertEqual(Set(imported.flatMap(\.items).compactMap { common.intents[$0.id] }), supported)
        XCTAssertEqual(leaves.count, Set(leaves.map(\.id)).count)
        XCTAssertEqual(Set(leaves.map(\.id)), Set(menu.intents.keys))
        XCTAssertNil(menu.intents["object.delete"]); XCTAssertNil(menu.intents["object.rename"])
        XCTAssertEqual(menu.intents["selection.rename"], .rename, "The bar's own Rename… opens its rename alert")
        XCTAssertNil(menu.intents["object.clone"]); XCTAssertNil(menu.intents["selection.clearSettings"])
        XCTAssertEqual(menu.intents["selection.flush.flush_into_objects"], .flush(.object, on: false))
        XCTAssertEqual(leaves.first { $0.id == "selection.flush.flush_into_objects" }?.selected, true)
        XCTAssertEqual(group("volume.add", menu.entries)?.image, "plus.square.on.square")
        XCTAssertEqual(group("selection.tools", menu.entries)?.image, "wrench.and.screwdriver")
    }

    func testLiveAvailabilityAndOppositeIntentRejectOldChoicesBeforeUICommit() throws {
        let initial = context(object()), owner = scope(initial)
        func rejects(_ id: String, _ change: (inout D.Context) -> Void) throws {
            let expected = try XCTUnwrap(descriptor(initial).intents[id])
            XCTAssertNotNil(D.resolve(id: id, expected: expected, scope: owner, context: initial))
            var live = initial; change(&live)
            XCTAssertNil(D.resolve(id: id, expected: expected, scope: owner, context: live), id)
        }
        try rejects("placement.bar.center") { $0.mirrored = true }
        try rejects("placement.bar.drop") { $0.shared.objects[0].bottom = 0 }
        try rejects("selection.copy") { $0.measuring = true }
        try rejects("selection.copy") { $0.shared.busy = true }
        try rejects("selection.copy") { $0.selectedID = "another" }
        try rejects("selection.copy") { $0.multiple = true }
        try rejects("selection.copy") { $0.shared.objects.append($0.shared.objects[0]) }
        try rejects("selection.cut") { $0.canCut = false }
        try rejects("selection.cut") { $0.hasCut = false }
        try rejects("selection.paste") { $0.canPaste = false }
        try rejects("selection.paste") { $0.hasPaste = false }
        try rejects("split.parts") { $0.shared.objects[0].volumes.append($0.shared.objects[0].volumes[0]) }
        try rejects("selection.units.from_inch") { $0.shared.objects[0].volumes[0].units = "inch" }
        try rejects("selection.units.from_inch") { $0.shared.objects[0].cutLinked = true }
        try rejects("selection.flush.flush_into_infill") { $0.primeTower = false }
        try rejects("selection.flush.flush_into_infill") { $0.severalFilaments = false }
        try rejects("selection.flush.flush_into_infill") { $0.flush[.infill] = true }
        try rejects("selection.copySettings") { $0.shared.objects[0].ownSettings = [:] }
        try rejects("selection.pasteSettings") { $0.hasSettingsClipboard = false }
        try rejects("selection.copy") { $0.shared.generation += 1 }
        try rejects("selection.copy") { $0.shared.documentRevision += 2 }
        try rejects("selection.copy") { $0.shared.projectID = UUID() }
        var c = initial; c.mirrored = true
        let leaves = descriptor(c).entries.flatMap(\.items)
        for id in ["placement.bar.center", "placement.bar.drop", "placement.bar.fit", "placement.bar.layOnFace"] {
            XCTAssertEqual(leaves.first { $0.id == id }?.enabled, false)
        }
        XCTAssertEqual(leaves.first { $0.id == "selection.boolean" }?.enabled, false)
        c.shared.objects[0].cutLinked = true
        XCTAssertEqual(descriptor(c).intents["selection.unlinkCut"], .unlink)
        XCTAssertNil(group("selection.units", descriptor(c).entries))
        c.hasCut = false; c.hasPaste = false
        XCTAssertEqual(try XCTUnwrap(group("selection.clipboard", descriptor(c).entries)).children.map(title), ["Copy"])
        var fresh = initial
        fresh.shared.objects[0] = renamed(fresh.shared.objects[0], "Latest object")
        fresh.shared.objects[0].volumes[0].triangleCount = 900
        let result = try XCTUnwrap(D.resolve(id: "simplify.50", expected: .common(.simplify(percent: 50)),
                                             scope: owner, context: fresh))
        XCTAssertEqual(result.object, fresh.shared.objects[0], "Consistent intent dispatches the live target, not a frozen mesh/name")
    }

    func testNativePaletteAndDisabledFlushAncestorBlockRetainedDescendant() throws {
        var live = context(object()), received = 0
        let owner = scope(live), id = "selection.flush.flush_into_infill"
        let initial = descriptor(live), expected = try XCTUnwrap(initial.intents[id])
        let callback = {
            if D.resolve(id: id, expected: expected, scope: owner, context: live) != nil { received += 1 }
        }
        let coordinator = StudioNativeMenuButton.Coordinator(), button = UIButton(type: .custom)
        coordinator.update(button, entries: initial.entries, enabled: true, actions: [id: callback])
        let original = try XCTUnwrap(button.menu)
        let palette = try XCTUnwrap(menus(original).first { $0.identifier.rawValue == "selection.clipboard" })
        XCTAssertTrue(palette.options.contains(.displayAsPalette)); XCTAssertTrue(palette.options.contains(.displayInline))
        let flush = try XCTUnwrap(menus(original).first { $0.identifier.rawValue == "selection.flush" })
        XCTAssertNotNil(flush.image)
        let old = try XCTUnwrap(actions(original).first { $0.identifier.rawValue == id })
        button.sendAction(old); XCTAssertEqual(received, 1)
        live.primeTower = false
        button.sendAction(old); XCTAssertEqual(received, 1, "Live leaf policy rejects even before native update")
        let disabled = descriptor(live)
        XCTAssertTrue(disabled.entries.flatMap(\.items).filter { $0.id.hasPrefix("selection.flush.") }.allSatisfy { !$0.enabled })
        coordinator.update(button, entries: disabled.entries, enabled: true, actions: [id: callback])
        let row = try XCTUnwrap(actions(try XCTUnwrap(button.menu)).first { $0.identifier.rawValue == "selection.flush" })
        XCTAssertEqual(row.title, "Flush options"); XCTAssertNotNil(row.image); XCTAssertTrue(row.attributes.contains(.disabled))
        button.sendAction(old); XCTAssertEqual(received, 1)
        // Group-level currentItems protection also guards callbacks with no model-side resolver.
        coordinator.update(button, entries: disabled.entries, enabled: true, actions: [id: { received += 100 }])
        button.sendAction(old); XCTAssertEqual(received, 1)
        live.primeTower = true; live.flush[.infill] = true
        let opposite = descriptor(live)
        coordinator.update(button, entries: opposite.entries, enabled: true, actions: [id: { received += 100 }])
        button.sendAction(old); XCTAssertEqual(received, 1, "Same ID now means the opposite toggle intent")
        let duplicate = try XCTUnwrap(initial.entries.flatMap(\.items).first { $0.id == id })
        coordinator.update(button, entries: initial.entries + [.action(duplicate)], enabled: true,
                           actions: [id: { received += 100 }])
        XCTAssertTrue(actions(try XCTUnwrap(button.menu)).filter { $0.identifier.rawValue == id }
            .allSatisfy { $0.attributes.contains(.disabled) })
        button.sendAction(old); XCTAssertEqual(received, 1, "Duplicate membership remains rejected across nested groups")
        coordinator.invalidate(); button.sendAction(old); XCTAssertEqual(received, 1)
    }

    func testSubdivisionConfirmationRequiresSameLiveTargetAndOwner() throws {
        var live = context(object(triangles: 250_001))
        let request = StudioBarSubdivisionConfirmation(scope: scope(live), intent: .init(object: live.shared.objects[0]))
        XCTAssertTrue(request.intent.requiresConfirmation)
        XCTAssertEqual(request.intent.after, 1_000_004)
        XCTAssertNotNil(request.liveIntent(in: live))
        live.shared.objects[0].volumes[0].triangleCount += 1
        XCTAssertNil(request.liveIntent(in: live), "Same-generation changed mesh cannot use frozen confirmation")
        live.shared.objects[0] = renamed(request.intent.object, "Renamed")
        XCTAssertNil(request.liveIntent(in: live), "Prompt title is also part of expected target snapshot")
        live.shared.objects[0] = request.intent.object; live.shared.documentRevision += 1
        XCTAssertNil(request.liveIntent(in: live))
        live.shared.documentRevision = request.scope.documentRevision; live.shared.generation += 1
        XCTAssertNil(request.liveIntent(in: live))
        live.shared.generation = request.scope.generation; live.selectedID = "another"
        XCTAssertNil(request.liveIntent(in: live))
    }

    private final class MountedState: ObservableObject {
        @Published var context: D.Context
        @Published var callbackStamp = 0
        var received: [Int] = []
        init(_ context: D.Context) { self.context = context }
    }
    private struct MountedHost: View {
        @ObservedObject var state: MountedState
        var body: some View {
            let target = state, c = state.context, stamp = state.callbackStamp
            let owner = D.Scope(projectID: c.shared.projectID, generation: c.shared.generation,
                                documentRevision: c.shared.documentRevision, objectID: "bar-10")
            if let object = c.shared.objects.first(where: { $0.id == owner.objectID }) {
                let menu = D(object: object, context: c)
                let expected = menu.intents["selection.copy"]!
                StudioBarObjectMenuPresenter(scope: owner, entries: menu.entries, actions: ["selection.copy": {
                    if D.resolve(id: "selection.copy", expected: expected, scope: owner, context: target.context) != nil {
                        target.received.append(stamp)
                    }
                }], enabled: true)
            }
        }
    }
    func testMountedSingleBarAnchorKeepsFreshCallbacksAndRetiresRevisionOwner() async throws {
        let state = MountedState(context(object()))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow), window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MountedHost(state: state))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
        func sample() -> (UIButton, UIMenu, UIAction)? {
            window.layoutIfNeeded()
            let buttons = descendants(window).compactMap { $0 as? UIButton }.filter {
                $0.accessibilityIdentifier == "selection.more" && $0.window === window && !$0.isHidden && $0.alpha > 0.01
            }
            guard buttons.count == 1, let menu = buttons[0].menu,
                  let action = actions(menu).first(where: { $0.identifier.rawValue == "selection.copy" }) else { return nil }
            return (buttons[0], menu, action)
        }
        func require(_ message: String, _ ready: @escaping () -> Bool) async {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in ready() }, object: nil)
            await fulfillment(of: [expectation], timeout: 3)
            XCTAssertTrue(ready(), message)
        }
        await require("one actual mounted anchor") { sample() != nil }
        let first = try XCTUnwrap(sample())
        XCTAssertEqual(first.0.bounds.width, 44, accuracy: 0.5); XCTAssertEqual(first.0.bounds.height, 44, accuracy: 0.5)
        XCTAssertTrue(window.bounds.contains(first.0.convert(first.0.bounds, to: window)))
        state.callbackStamp = 9
        await require("unchanged owner receives latest callback") {
            first.0.sendAction(first.2); return state.received.last == 9
        }
        let refreshed = try XCTUnwrap(sample())
        XCTAssertTrue(refreshed.0 === first.0); XCTAssertTrue(refreshed.1 === first.1)
        let sameID = state.context.shared.objects[0]
        state.context.shared.objects = []; state.context.shared.documentRevision += 1
        state.context.shared.objects = [sameID]; state.context.shared.documentRevision += 1
        let count = state.received.count
        first.0.sendAction(first.2); XCTAssertEqual(state.received.count, count, "Delete→Undo revision retires before UI commit")
        await require("revision changes native owner") { sample().map { $0.0 !== first.0 } ?? false }
        let replacement = try XCTUnwrap(sample())
        replacement.0.sendAction(first.2); XCTAssertEqual(state.received.count, count)
        replacement.0.sendAction(replacement.2); XCTAssertEqual(state.received.last, 9)
        state.context.shared.generation += 1
        let beforeRestore = state.received.count
        replacement.0.sendAction(replacement.2); XCTAssertEqual(state.received.count, beforeRestore)
        await require("restore changes native owner") { sample().map { $0.0 !== replacement.0 } ?? false }
        let restored = try XCTUnwrap(sample())
        restored.0.sendAction(replacement.2); XCTAssertEqual(state.received.count, beforeRestore)
        restored.0.sendAction(restored.2); XCTAssertEqual(state.received.last, 9)
    }
}

@MainActor final class StudioGroupMoreNativeMenuTests: XCTestCase {
    private typealias D = StudioGroupMoreMenuDescriptor
    private typealias Entry = StudioNativeMenuButton.Entry
    private func object(_ id: String) -> StudioObject {
        StudioObject(id: id, name: id, instances: [], dimensions: [10, 10, 10])
    }
    private func context(count: Int = 2) -> D.Context {
        let ids = Array(["a", "b", "c"].prefix(count))
        var plates = StudioPlateLayout()
        plates.plates = [.init(index: 0, name: "Original", members: [.init(objectID: "a", instanceID: "i")]),
                         .init(index: 1, name: "Destination")]
        return .init(projectID: UUID(uuidString: "6A992BD0-4AAA-4A0F-80F8-D7B1EF927F27")!, generation: 3,
            documentRevision: 8, objects: ids.map(object), selectedIDs: ids, primaryID: ids.last,
            initialized: true, busy: false, canCut: true, plates: plates)
    }
    private func group(_ id: String, _ entries: [Entry]) -> (title: String, image: String?, children: [Entry], palette: Bool)? {
        for entry in entries {
            if case let .group(key, title, _, children, image, presentation) = entry {
                if key == id { return (title, image, children, presentation.palette) }
                if let nested = group(id, children) { return nested }
            }
        }
        return nil
    }
    private func title(_ entry: Entry) -> String {
        switch entry { case .action(let item): return item.title; case .group(_, let title, _, _, _, _): return title }
    }
    private func actions(_ menu: UIMenu) -> [UIAction] {
        menu.children.flatMap { child -> [UIAction] in
            if let action = child as? UIAction { return [action] }
            if let nested = child as? UIMenu { return actions(nested) }
            return []
        }
    }

    func testExactGroupTreeOrderIconsChoicesAndEnablement() throws {
        let c = context(), menu = D(c)
        let operations = try XCTUnwrap(group("group.operations", menu.entries))
        XCTAssertEqual(operations.children.map(title), ["Auto orient", "Merge into one object", "Mesh boolean…", "Center on plate",
            "Scale to fit plate", "Align/Distribute", "Mirror", "Move to plate", "Don't print"])
        let clipboard = try XCTUnwrap(group("group.clipboard", menu.entries))
        XCTAssertEqual(clipboard.children.map(title), ["Copy", "Cut"]); XCTAssertFalse(clipboard.palette, "Original buttons are vertical rows")
        XCTAssertEqual(try XCTUnwrap(group("group.selection", menu.entries)).children.map(title), ["Select only b", "Deselect all"])
        XCTAssertEqual(menu.entries.count, 3, "Two original dividers remain three inline sections")
        XCTAssertEqual(group("group.align", menu.entries)?.image, "align.horizontal.left")
        XCTAssertEqual(group("group.mirror", menu.entries)?.image, "arrow.left.and.right.righttriangle.left.righttriangle.right")
        XCTAssertEqual(group("group.moveToPlate", menu.entries)?.image, "arrow.right.square")
        let leaves = Dictionary(uniqueKeysWithValues: menu.entries.flatMap(\.items).map { ($0.id, $0) })
        let images = ["group.orient": "rotate.3d", "group.assemble": "square.stack.3d.up",
            "group.boolean": "square.on.square.intersection.dashed", "group.center": "dot.scope",
            "group.fit": "arrow.up.left.and.down.right.and.arrow.up.right.and.down.left", "group.printable": "eye.slash",
            "group.copy": "doc.on.doc", "group.cut": StudioCanvasContextMenu.clipboardCutSymbol,
            "group.selectOnly": "cursorarrow", "group.deselect": "xmark.circle"]
        for (id, image) in images { XCTAssertEqual(leaves[id]?.systemImage, image, id) }
        let align = try XCTUnwrap(group("group.align", menu.entries))
        XCTAssertEqual(align.children.map(title), StudioAlignment.allCases.map(\.title))
        for alignment in StudioAlignment.allCases {
            let id = "group.align." + alignment.rawValue
            XCTAssertEqual(menu.intents[id], .align(alignment))
            XCTAssertEqual(leaves[id]?.systemImage, alignment.symbol)
            XCTAssertEqual(leaves[id]?.enabled, alignment.applies(toCount: 2))
        }
        XCTAssertEqual(try XCTUnwrap(group("group.mirror", menu.entries)).children.map(title), ["Along X", "Along Y", "Along Z"])
        for (axis, name) in ["X", "Y", "Z"].enumerated() { XCTAssertEqual(menu.intents["group.mirror." + name], .mirror(axis)) }
        XCTAssertEqual(try XCTUnwrap(group("group.moveToPlate", menu.entries)).children.map(title), ["Original", "Destination"])
        XCTAssertEqual(leaves["group.moveToPlate.0"]?.enabled, true, "Original Group menu keeps current plate selectable")
        XCTAssertEqual(menu.intents["group.selectOnly"], .selectOnly("b")); XCTAssertEqual(menu.intents["group.printable"], .printable(false))
        var expected: [String: D.Intent] = ["group.orient": .orient, "group.assemble": .assemble, "group.boolean": .boolean,
            "group.center": .center, "group.fit": .fit, "group.printable": .printable(false), "group.copy": .copy,
            "group.cut": .cut, "group.selectOnly": .selectOnly("b"), "group.deselect": .deselect,
            "group.moveToPlate.0": .moveToPlate(0), "group.moveToPlate.1": .moveToPlate(1)]
        for alignment in StudioAlignment.allCases { expected["group.align." + alignment.rawValue] = .align(alignment) }
        for (axis, name) in ["X", "Y", "Z"].enumerated() { expected["group.mirror." + name] = .mirror(axis) }
        XCTAssertEqual(menu.intents, expected, "Every original action maps to its exact operation")
        XCTAssertEqual(Set(leaves.keys), Set(menu.intents.keys))
        XCTAssertTrue(menu.entries.flatMap(\.items).allSatisfy { $0.selected == nil && !$0.destructive })
    }

    func testScopeRequiresOrderedCohortPrimaryAndEveryUniqueLiveMember() throws {
        let original = context(count: 3), scope = D.Scope(original)
        XCTAssertTrue(scope.allows(original))
        let changes: [(String, (inout D.Context) -> Void)] = [
            ("project", { $0.projectID = UUID() }), ("restore generation", { $0.generation += 1 }),
            ("Delete Undo revision", { $0.documentRevision += 2 }), ("busy", { $0.busy = true }),
            ("uninitialized", { $0.initialized = false }), ("missing primary", { $0.primaryID = nil }),
            ("primary change", { $0.primaryID = "a" }), ("new cohort", { $0.selectedIDs = ["a", "c"] }),
            ("nonprimary order", { $0.selectedIDs = ["b", "a", "c"] }),
            ("duplicate selection", { $0.selectedIDs = ["a", "a", "c"] }),
            ("missing nonprimary", { $0.objects.removeAll { $0.id == "a" } }),
            ("duplicate nonprimary", { $0.objects.append($0.objects[0]) })]
        for (reason, change) in changes {
            var live = original; change(&live)
            XCTAssertFalse(scope.allows(live), reason)
            XCTAssertNil(D.resolve(id: "group.copy", expected: .copy, scope: scope, context: live), reason)
        }
        var duplicated = original; duplicated.selectedIDs = ["a", "a", "c"]
        XCTAssertFalse(D.Scope(duplicated).allows(duplicated), "Even a freshly constructed owner cannot contain duplicate IDs")
        var inconsistent = original; inconsistent.primaryID = "a"
        XCTAssertFalse(D.Scope(inconsistent).allows(inconsistent), "Model primary must be the last selected member")
        var fresh = original; fresh.objects[0].filament = 4
        XCTAssertEqual(try XCTUnwrap(D.resolve(id: "group.copy", expected: .copy, scope: scope, context: fresh)).members,
                       fresh.objects, "Consistent requests receive fresh live members")
    }

    func testLiveCutAlignmentPrintableAndPlateAvailabilityBeforeUICommit() throws {
        let initial = context(), owner = D.Scope(initial)
        func rejects(_ id: String, _ change: (inout D.Context) -> Void) throws {
            let expected = try XCTUnwrap(D(initial).intents[id])
            XCTAssertNotNil(D.resolve(id: id, expected: expected, scope: owner, context: initial))
            var live = initial; change(&live)
            XCTAssertNil(D.resolve(id: id, expected: expected, scope: owner, context: live), id)
        }
        try rejects("group.cut") { $0.canCut = false }
        try rejects("group.printable") { $0.objects[1].printable = false }
        try rejects("group.moveToPlate.1") { $0.plates.plates.removeLast() }
        try rejects("group.moveToPlate.1") { $0.plates.plates.append($0.plates.plates[1]) }
        try rejects("group.selectOnly") { $0.primaryID = "a"; $0.selectedIDs = ["b", "a"] }
        XCTAssertNil(D.resolve(id: "group.align.distributeX", expected: .align(.distributeX), scope: owner, context: initial))
        let three = context(count: 3)
        XCTAssertNotNil(D.resolve(id: "group.align.distributeX", expected: .align(.distributeX), scope: D.Scope(three), context: three))
        XCTAssertNil(D.resolve(id: "group.align.distributeX", expected: .align(.distributeX), scope: owner, context: three))
        var mixed = initial; mixed.objects[1].printable = false
        XCTAssertEqual(D(mixed).intents["group.printable"], .printable(true))
        XCTAssertEqual(D(mixed).entries.flatMap(\.items).first { $0.id == "group.printable" }?.title, "Print")
        var onePlate = initial; onePlate.plates.plates.removeLast()
        XCTAssertNil(group("group.moveToPlate", D(onePlate).entries))
    }

    func testNativeRetainedActionsKeepFreshCallbacksButRejectStalePolicyAndDuplicates() throws {
        var live = context(), received: [Int] = []
        let owner = D.Scope(live), initial = D(live)
        let coordinator = StudioNativeMenuButton.Coordinator(), button = UIButton(type: .custom)
        coordinator.update(button, entries: initial.entries, enabled: true, actions: ["group.copy": { received.append(0) }])
        let original = try XCTUnwrap(button.menu)
        let copy = try XCTUnwrap(actions(original).first { $0.identifier.rawValue == "group.copy" })
        coordinator.update(button, entries: initial.entries, enabled: true, actions: ["group.copy": { received.append(7) }])
        XCTAssertTrue(button.menu === original); button.sendAction(copy); XCTAssertEqual(received, [7])
        let cut = try XCTUnwrap(actions(original).first { $0.identifier.rawValue == "group.cut" })
        coordinator.update(button, entries: initial.entries, enabled: true, actions: ["group.cut": {
            if D.resolve(id: "group.cut", expected: .cut, scope: owner, context: live) != nil { received.append(9) }
        }])
        live.canCut = false
        button.sendAction(cut); XCTAssertEqual(received, [7], "Fresh policy guards before native update")
        coordinator.update(button, entries: D(live).entries, enabled: true, actions: ["group.cut": { received.append(100) }])
        button.sendAction(cut); XCTAssertEqual(received, [7])
        let printable = try XCTUnwrap(actions(original).first { $0.identifier.rawValue == "group.printable" })
        live.objects[1].printable = false
        coordinator.update(button, entries: D(live).entries, enabled: true, actions: ["group.printable": { received.append(100) }])
        button.sendAction(printable); XCTAssertEqual(received, [7], "Old Don't print action must not become Print")
        let duplicate = try XCTUnwrap(initial.entries.flatMap(\.items).first { $0.id == "group.copy" })
        coordinator.update(button, entries: initial.entries + [.action(duplicate)], enabled: true,
                           actions: ["group.copy": { received.append(100) }])
        XCTAssertTrue(actions(try XCTUnwrap(button.menu)).filter { $0.identifier.rawValue == "group.copy" }.allSatisfy { $0.attributes.contains(.disabled) })
        button.sendAction(copy); XCTAssertEqual(received, [7])
        coordinator.invalidate(); button.sendAction(copy); XCTAssertEqual(received, [7])
    }

    private final class MountedState: ObservableObject {
        @Published var context: D.Context
        @Published var stamp = 0
        @Published var inheritedDisabled = false
        var received: [Int] = []
        init(_ context: D.Context) { self.context = context }
    }
    private struct MountedHost: View {
        @ObservedObject var state: MountedState
        var body: some View {
            let target = state, c = state.context, stamp = state.stamp
            let owner = D.Scope(c), menu = D(c)
            if c.selectedIDs.count > 1 {
                StudioGroupMoreMenuPresenter(scope: owner, entries: menu.entries, actions: ["group.copy": {
                    if D.resolve(id: "group.copy", expected: .copy, scope: owner, context: target.context) != nil {
                        target.received.append(stamp)
                    }
                }], enabled: owner.allows(c))
                .disabled(state.inheritedDisabled)
            }
        }
    }
    func testMountedAnchorRetainsEqualOwnerAndRetiresCohortPrimaryRevisionAndGeneration() async throws {
        let state = MountedState(context())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow), window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MountedHost(state: state)); window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        func descendants(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants($0) } }
        func sample() -> (UIButton, UIMenu, UIAction)? {
            window.layoutIfNeeded()
            let buttons = descendants(window).compactMap { $0 as? UIButton }.filter {
                $0.accessibilityIdentifier == "group.more" && $0.window === window && !$0.isHidden && $0.alpha > 0.01
            }
            guard buttons.count == 1, let menu = buttons[0].menu,
                  let action = actions(menu).first(where: { $0.identifier.rawValue == "group.copy" }) else { return nil }
            return (buttons[0], menu, action)
        }
        func require(_ message: String, _ ready: @escaping () -> Bool) async {
            let expected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in ready() }, object: nil)
            await fulfillment(of: [expected], timeout: 3); XCTAssertTrue(ready(), message)
        }
        await require("one mounted Group More") { sample() != nil }
        let first = try XCTUnwrap(sample())
        XCTAssertEqual(first.0.bounds.width, 44, accuracy: 0.5); XCTAssertEqual(first.0.bounds.height, 44, accuracy: 0.5)
        XCTAssertTrue(window.bounds.contains(first.0.convert(first.0.bounds, to: window)))
        state.stamp = 9
        await require("fresh callback with retained owner") { first.0.sendAction(first.2); return state.received.last == 9 }
        XCTAssertTrue(try XCTUnwrap(sample()).0 === first.0); XCTAssertTrue(try XCTUnwrap(sample()).1 === first.1)
        state.context.selectedIDs = ["b", "a"]; state.context.primaryID = "a"
        let count = state.received.count
        first.0.sendAction(first.2); XCTAssertEqual(state.received.count, count, "Old primary/cohort request rejected before UI commit")
        await require("primary/cohort retires native anchor") { sample().map { $0.0 !== first.0 } ?? false }
        let reordered = try XCTUnwrap(sample())
        reordered.0.sendAction(first.2); XCTAssertEqual(state.received.count, count)
        reordered.0.sendAction(reordered.2); XCTAssertEqual(state.received.last, 9)
        let sameIDs = state.context.objects
        state.context.objects = []; state.context.documentRevision += 1
        state.context.objects = sameIDs; state.context.documentRevision += 1
        let afterReorder = state.received.count
        reordered.0.sendAction(reordered.2); XCTAssertEqual(state.received.count, afterReorder)
        await require("Delete Undo retires native anchor") { sample().map { $0.0 !== reordered.0 } ?? false }
        let undone = try XCTUnwrap(sample())
        undone.0.sendAction(reordered.2); XCTAssertEqual(state.received.count, afterReorder)
        state.context.generation += 1
        undone.0.sendAction(undone.2); XCTAssertEqual(state.received.count, afterReorder)
        await require("same-project restore retires anchor") { sample().map { $0.0 !== undone.0 } ?? false }
        let restored = try XCTUnwrap(sample())
        restored.0.sendAction(undone.2); XCTAssertEqual(state.received.count, afterReorder)
        state.context.busy = true
        restored.0.sendAction(restored.2); XCTAssertEqual(state.received.count, afterReorder)
        await require("busy updates actual native enablement") { sample().map { !$0.0.isEnabled && $0.2.attributes.contains(.disabled) } ?? false }
        state.context.busy = false
        await require("ready enables actual native control") { sample()?.0.isEnabled == true }
        let enabled = try XCTUnwrap(sample())
        enabled.0.sendAction(enabled.2); XCTAssertEqual(state.received.last, 9)
        state.context.selectedIDs = ["a"]; state.context.primaryID = "a"
        let beforeSingle = state.received.count
        enabled.0.sendAction(enabled.2); XCTAssertEqual(state.received.count, beforeSingle)
        await require("single selection removes group presenter") { sample() == nil }
        state.context.selectedIDs = ["b", "a"]
        await require("reinserted group has fresh anchor") { sample().map { $0.0 !== enabled.0 } ?? false }
        let reinserted = try XCTUnwrap(sample())
        reinserted.0.sendAction(enabled.2); XCTAssertEqual(state.received.count, beforeSingle)
        reinserted.0.sendAction(reinserted.2); XCTAssertEqual(state.received.last, 9)
        state.context.projectID = UUID()
        let beforeProject = state.received.count
        reinserted.0.sendAction(reinserted.2); XCTAssertEqual(state.received.count, beforeProject)
        await require("project switch with reused cohort IDs retires anchor") { sample().map { $0.0 !== reinserted.0 } ?? false }
        let replacement = try XCTUnwrap(sample())
        replacement.0.sendAction(reinserted.2); XCTAssertEqual(state.received.count, beforeProject)
        state.inheritedDisabled = true
        await require("inherited parent disabled reaches UIButton and actions") {
            sample().map { !$0.0.isEnabled && $0.2.attributes.contains(.disabled) } ?? false
        }
        replacement.0.sendAction(replacement.2); XCTAssertEqual(state.received.count, beforeProject)
    }
}


@MainActor final class StudioSidebarLongPressNativeTests: XCTestCase {
    private func actions(_ menu: UIMenu) -> [UIAction] {
        menu.children.flatMap { element -> [UIAction] in
            if let action = element as? UIAction { return [action] }
            if let nested = element as? UIMenu { return actions(nested) }
            return []
        }
    }

    func testRetainedInteractionRetiresOldActionAndRemovesItself() throws {
        let row = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 52))
        let interaction = StudioNativeContextMenu()
        var received = 0
        var enabled = true
        interaction.content = {
            .init(entries: [.action(.init(id: "object.rename", title: "Rename…"))],
                  actions: ["object.rename": { received += 1 }], enabled: enabled, owner: AnyHashable("owner"))
        }
        interaction.install(on: row)
        let installed = try XCTUnwrap(interaction.interaction)
        XCTAssertTrue(installed.view === row)
        interaction.install(on: row)
        XCTAssertEqual(row.interactions.filter { $0 is UIContextMenuInteraction }.count, 1)
        let first = try XCTUnwrap(actions(try XCTUnwrap(interaction.makeMenu())).first)
        let sender = UIButton(type: .custom)
        sender.sendAction(first)
        XCTAssertEqual(received, 1)
        let second = try XCTUnwrap(actions(try XCTUnwrap(interaction.makeMenu())).first)
        sender.sendAction(first)
        XCTAssertEqual(received, 1, "An old presentation cannot dispatch into a later owner")
        sender.sendAction(second)
        XCTAssertEqual(received, 2)
        interaction.setInheritedEnabled(false)
        sender.sendAction(second)
        XCTAssertEqual(received, 2, "Inherited disable immediately invalidates an open presentation")
        XCTAssertNil(interaction.makeMenu())
        interaction.setInheritedEnabled(true)
        let third = try XCTUnwrap(actions(try XCTUnwrap(interaction.makeMenu())).first)
        enabled = false
        XCTAssertNil(interaction.makeMenu())
        sender.sendAction(third)
        XCTAssertEqual(received, 2)
        interaction.invalidate()
        XCTAssertNil(installed.view)
        XCTAssertTrue(row.interactions.filter { $0 is UIContextMenuInteraction }.isEmpty)
    }

    func testDelayedActionProviderRejectsRetiredPresentations() throws {
        let row = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 52))
        let interaction = StudioNativeContextMenu()
        var owner = "a", stamp = 0, received: [Int] = []
        interaction.content = {
            let currentStamp = stamp
            return .init(entries: [.action(.init(id: "object.rename", title: "Rename…"))],
                         actions: ["object.rename": { received.append(currentStamp) }],
                         enabled: true, owner: AnyHashable(owner))
        }
        interaction.install(on: row)
        let firstMenu = try XCTUnwrap(interaction.makeMenu())
        let firstProvider = try XCTUnwrap(interaction.actionProviderForCurrentPresentation())
        XCTAssertTrue(firstProvider([]) === firstMenu)
        stamp = 1; interaction.refresh()
        XCTAssertTrue(firstProvider([]) === firstMenu, "Same owner refresh keeps the pending provider valid")
        let firstAction = try XCTUnwrap(actions(firstMenu).first)
        UIButton(type: .custom).sendAction(firstAction)
        XCTAssertEqual(received, [1])
        owner = "b"
        XCTAssertNil(firstProvider([]), "A changed live owner is rejected even before refresh")
        interaction.refresh()
        XCTAssertNil(firstProvider([]))
        let secondMenu = try XCTUnwrap(interaction.makeMenu())
        let secondProvider = try XCTUnwrap(interaction.actionProviderForCurrentPresentation())
        XCTAssertTrue(secondProvider([]) === secondMenu)
        interaction.setInheritedEnabled(false)
        XCTAssertNil(secondProvider([]), "Disabled presentations cannot appear later")
        interaction.setInheritedEnabled(true)
        _ = try XCTUnwrap(interaction.makeMenu())
        let thirdProvider = try XCTUnwrap(interaction.actionProviderForCurrentPresentation())
        let replacement = try XCTUnwrap(interaction.makeMenu())
        let fourthProvider = try XCTUnwrap(interaction.actionProviderForCurrentPresentation())
        XCTAssertNil(thirdProvider([]), "A newer configuration retires even an equal-owner provider")
        XCTAssertTrue(fourthProvider([]) === replacement)
        interaction.invalidate()
        XCTAssertNil(fourthProvider([]), "A torn-down interaction cannot present later")
    }

    func testBoundaryRefreshKeepsPresentationAndDismantles() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: FileManager.default.temporaryDirectory.appendingPathComponent("context-mount-" + UUID().uuidString))
        let object = StudioObject(id: "context-row", name: "Cube", instances: [], dimensions: [20, 20, 20])
        model.objects = [object]; model.initialized = true
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        var observed = -1
        var received: [Int] = []
        func row(stamp: Int, owner: String, enabled: Bool = true) -> AnyView {
            AnyView(StudioObjectOperationBoundary(
                inputs: .init(model: model, object: object),
                parent: .sidebar(owner: ObjectIdentifier(model), enabled: true),
                contextMenu: {
                    observed = stamp
                    return .init(entries: [.action(.init(id: "object.rename", title: "Rename…"))],
                                 actions: ["object.rename": { received.append(stamp) }],
                                 enabled: true, owner: AnyHashable(owner))
                }) { Text("Cube").accessibilityIdentifier("context.row.content") }
                .frame(width: 300, height: 52).disabled(!enabled))
        }
        let root = UIHostingController(rootView: row(stamp: 0, owner: "scope-a"))
        window.rootViewController = root; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        func all(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(all) }
        func current() -> UIContextMenuInteraction? {
            all(window).flatMap(\.interactions).compactMap { $0 as? UIContextMenuInteraction }.first
        }
        let shown = expectation(for: NSPredicate { _, _ in current() != nil }, evaluatedWith: nil)
        await fulfillment(of: [shown], timeout: 3)
        let interaction = try XCTUnwrap(current())
        let host = try XCTUnwrap(interaction.view)
        let coordinator = try XCTUnwrap(interaction.delegate as? StudioNativeContextMenu)
        XCTAssertTrue(host.window === window)
        XCTAssertNotNil(host.hitTest(CGPoint(x: host.bounds.midX, y: host.bounds.midY), with: nil))
        let menu = try XCTUnwrap(coordinator.makeMenu())
        let first = try XCTUnwrap(actions(menu).first)
        root.rootView = row(stamp: 1, owner: "scope-a")
        let refreshed = expectation(for: NSPredicate { _, _ in observed == 1 }, evaluatedWith: nil)
        await fulfillment(of: [refreshed], timeout: 3)
        XCTAssertTrue(current() === interaction)
        XCTAssertTrue(interaction.view === host)
        XCTAssertTrue(coordinator.currentMenu === menu)
        let sender = UIButton(type: .custom)
        sender.sendAction(first)
        XCTAssertEqual(received, [1], "The retained action uses the refreshed callback")
        root.rootView = row(stamp: 2, owner: "scope-b")
        let changed = expectation(for: NSPredicate { _, _ in observed == 2 }, evaluatedWith: nil)
        await fulfillment(of: [changed], timeout: 3)
        sender.sendAction(first)
        XCTAssertEqual(received, [1], "An action cannot retarget a different owner")
        XCTAssertNil(coordinator.currentMenu)
        let second = try XCTUnwrap(actions(try XCTUnwrap(coordinator.makeMenu())).first)
        root.rootView = row(stamp: 3, owner: "scope-b", enabled: false)
        let disabled = expectation(for: NSPredicate { _, _ in coordinator.currentMenu == nil }, evaluatedWith: nil)
        await fulfillment(of: [disabled], timeout: 3)
        sender.sendAction(second)
        XCTAssertEqual(received, [1], "An inherited disable retires the displayed action")
        root.rootView = AnyView(EmptyView())
        let removed = expectation(for: NSPredicate { _, _ in interaction.view == nil }, evaluatedWith: nil)
        await fulfillment(of: [removed], timeout: 3)
        XCTAssertNil(interaction.view)
    }
}
