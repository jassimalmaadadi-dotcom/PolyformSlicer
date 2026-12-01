import XCTest
import UIKit

/// One simulator touch journey at Accessibility Large. No hardware keyboard,
/// controller, network, Files provider, or physical-print acceptance is implied.
@MainActor final class StudioSettingsAccessibilityLargeUITests: XCTestCase {
    func testTouchSettingsRemainReadableAndDiscardableAtAccessibilityLarge() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Isolated simulator accessibility qualification only.")
        #else
        continueAfterFailure = false
        let app = XCUIApplication()
        let session = UUID().uuidString
        let started = ProcessInfo.processInfo.systemUptime
        let deadline = started + 300  // A hang guard; large-text scrolling is slow on a busy Mac.
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityLarge)
        let numericFont = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: 15, weight: .regular), compatibleWith: traits)
        let labelFont = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
        let unitFont = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits)
        let keyFont = UIFontMetrics(forTextStyle: .title2).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: 24, weight: .regular), compatibleWith: traits)
        var step = "launch", scrollDrags = 0
        var rowEvidence: [[String: Any]] = []
        var capturedFailure = false
        addTeardownBlock { @MainActor in app.terminate() }

        func capture(_ name: String, tree: Bool = false) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "settings-ax-large-" + name; shot.lifetime = .keepAlways; add(shot)
            if tree {
                let hierarchy = XCTAttachment(string: "Step: \(step)\n" + app.debugDescription)
                hierarchy.name = "settings-ax-large-" + name + "-tree"
                hierarchy.lifetime = .keepAlways; add(hierarchy)
            }
        }
        func check(_ condition: Bool, _ message: String) throws {
            guard condition else {
                if !capturedFailure { capturedFailure = true; capture("failure", tree: true) }
                XCTFail(message)
                throw NSError(domain: "StudioSettingsAccessibilityLarge", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
        func wait(_ predicate: NSPredicate, on element: XCUIElement,
                  timeout: TimeInterval = 8, _ message: String) throws {
            let remaining = min(timeout, deadline - ProcessInfo.processInfo.systemUptime)
            try check(remaining > 0, "The Settings journey exceeded its 300-second interaction budget")
            let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: remaining)
            try check(result == .completed, message)
        }
        func tap(_ element: XCUIElement, timeout: TimeInterval = 8, _ message: String) throws {
            try wait(NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                     on: element, timeout: timeout, message)
            element.tap()
        }
        func textValue(_ element: XCUIElement, _ message: String) throws -> String {
            guard let value = element.value as? String, !value.isEmpty else {
                try check(false, message); return ""
            }
            return value
        }
        func draft(_ value: String) throws {
            try wait(NSPredicate(format: "exists == true AND label == %@", value),
                     on: app.staticTexts["settings.draft-status"], timeout: 15,
                     "The actual draft status must become " + value)
        }
        let panel = app.otherElements["settings.panel"]
        let scroll = app.scrollViews["settings.scroll"]
        let pad = app.otherElements["numeric.keypad"]
        let apply = app.buttons["settings.apply"]
        let discard = app.buttons["settings.discard"]
        let close = app.buttons["settings.close"]
        func returnedToPrepare() throws {
            try wait(NSPredicate(format: "exists == false"), on: close, "Close must dismiss Settings")
            try wait(NSPredicate(format: "exists == false"), on: pad, "No keypad may remain after closing")
            try wait(NSPredicate(format: "exists == false"), on: app.navigationBars["Print setup"],
                     "Closing Settings must dismiss the replaced Setup sheet")
            try wait(NSPredicate(format: "exists == true AND selected == true"), on: app.buttons["workspace.prepare"],
                     "Closing Settings must return to Prepare")
            try wait(NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
                     on: app.buttons["sidebar.toggle"], "Prepare must expose Setup again")
        }
        func openProcessSettingsFromPrepare() throws {
            step = "open Process Settings through the visible Setup sheet"
            try returnedToPrepare()
            try tap(app.buttons["sidebar.toggle"], "Open the actual compact-layout Print setup sheet")
            let navigation = app.navigationBars["Print setup"]
            try wait(NSPredicate(format: "exists == true"), on: navigation, "Setup must present Print setup")
            // Search all settings… sits in the Process options menu of the
            // inspector's fixed Process header (inspector tabs) and opens the
            // full sheet. The header does not scroll, so nothing is revealed.
            let options = app.buttons["process.options"]
            try wait(NSPredicate(format: "exists == true AND hittable == true"), on: options,
                     "The inspector must show its Process options menu without scrolling")
            try check(options.frame.width >= 44 && options.frame.height >= 44,
                      "Process options must keep a 44-point target at Accessibility Large")
            try check(navigation.frame.minX - 1 <= options.frame.minX && options.frame.maxX <= navigation.frame.maxX + 1,
                      "Process options must stay inside the Print setup sheet")
            try check(app.openAllSettingsSearch(timeout: 8), "Open the full Settings sheet from Search all settings…")
            try wait(NSPredicate(format: "exists == true AND hittable == true"), on: close, "The Settings sheet must replace Print setup")
            try wait(NSPredicate(format: "exists == false"), on: navigation, "Setup must not remain as a nested sheet under Settings")
            // The sheet opens on every scope with search focused; choose Process.
            try tap(app.buttons["settings.scope"], "Open the Settings scope menu")
            try tap(app.buttons["settings.scope.process"], "Show Process settings")
            try wait(NSPredicate(format: "exists == true"), on: app.buttons["settings.page.process.quality"],
                     "Process settings open on their Quality page")
        }
        func primaryTargets(enabled: Bool, keypad: Bool) throws {
            for button in [apply, discard, close] {
                try check(button.exists && button.isHittable, "Primary Settings actions must stay reachable: " + button.identifier)
                try check(button.frame.width >= 44 && button.frame.height >= 44,
                          "Primary Settings actions need 44-point targets: " + button.identifier)
                try check(panel.frame.insetBy(dx: -1, dy: -1).contains(button.frame),
                          "The entire primary action must remain inside Settings: " + button.identifier)
                if keypad { try check(!pad.frame.intersects(button.frame), "The floating pad must not obscure " + button.identifier) }
            }
            try check(apply.isEnabled == enabled && discard.isEnabled == enabled,
                      "Apply and Discard must reflect the actual pending edit")
        }
        func reveal(_ key: String) throws -> XCUIElement {
            let rows = app.otherElements.matching(identifier: "settings.desktop-row.process.quality." + key)
            let row = rows.firstMatch
            for _ in 0..<14 {
                try check(ProcessInfo.processInfo.systemUptime < deadline, "Scrolling must stay inside the interaction budget")
                let viewport = scroll.frame.insetBy(dx: 1, dy: 2)
                try check(viewport.height > 60, "Settings needs a usable scroll viewport at Accessibility Large")
                if row.exists && viewport.contains(row.frame) && row.isHittable {
                    try check(rows.count == 1, "Each inspected setting must have one actual native row")
                    return row
                }
                if row.exists { try check(row.frame.height <= viewport.height, "A complete setting row must fit the available viewport: " + key) }
                // These two layer-height rows are at the start of Quality. A
                // lazy row can disappear after Apply or a long scroll; search
                // upward for them rather than repeatedly scrolling away.
                let earlyQualityRow = key == "layer_height" || key == "initial_layer_print_height"
                let delta = row.exists ? row.frame.midY - viewport.midY : viewport.height * (earlyQualityRow ? -0.45 : 0.45)
                let distance = min(viewport.height * 0.45, max(50, abs(delta)))
                let startY: CGFloat = delta < 0 ? 0.28 : 0.72
                let endY = startY + (delta < 0 ? distance : -distance) / scroll.frame.height
                // Begin inside the blank trailing inset, not on a live switch
                // or numeric value. A gesture must inspect, not edit, a row.
                scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: startY))
                    .press(forDuration: 0.05, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: endY)),
                           withVelocity: .slow, thenHoldForDuration: 0.1)
                scrollDrags += 1
            }
            try check(false, "A complete readable Settings row could not be reached: " + key)
            return row
        }
        @discardableResult func inspect(_ key: String, label expectedLabel: String, unit expectedUnit: String) throws -> XCUIElement {
            let row = try reveal(key)
            let label = app.buttons["settings.label." + key]
            let field = app.textFields["settings." + key]
            let control = app.otherElements["settings.value." + key]
            // The value box (StudioValueField) draws its unit and speaks it with
            // the value. Since the calm redesign the box is the value row itself.
            let separateBox = app.otherElements["settings." + key]
            let box = separateBox.exists ? separateBox : control
            let decrease = app.buttons["settings." + key + ".decrease"], increase = app.buttons["settings." + key + ".increase"]
            try check(label.exists && field.exists && control.exists && box.exists && decrease.exists && increase.exists,
                      "Read the actual label, field, value box and −/+ for " + key)
            let actualLabel = try textValue(label, "The visible setting label must be exposed separately from its About action")
            let value = try textValue(field, "The actual numeric setting value must be readable")
            try check(actualLabel.hasPrefix(expectedLabel), "Inspect the expected visible label for " + key)
            for element in [label, field, control, decrease, increase] {
                try check(scroll.frame.insetBy(dx: 1, dy: 2).contains(element.frame), "The whole label/value/unit must be visible for " + key)
                try check(row.frame.insetBy(dx: -1, dy: -1).contains(element.frame), "Setting content must remain inside its native row: " + key)
                try check(element.isHittable, "The displayed setting content must not be obscured: " + key)
            }
            try check(label.frame.maxY <= control.frame.minY + 1, "Accessibility layout must stack each label above its value")
            try check(control.frame.insetBy(dx: -1, dy: -1).contains(field.frame), "The complete numeric field must fit its control")
            try check(!field.frame.intersects(decrease.frame) && !field.frame.intersects(increase.frame),
                      "Numeric text and the −/+ buttons must not overlap")
            try check(decrease.frame.width >= 44 && decrease.frame.height >= 44 && increase.frame.width >= 44 && increase.frame.height >= 44,
                      "−/+ keep 44-point targets at Accessibility Large")
            try check(field.frame.height >= 44 && field.frame.width >= 44, "The numeric field keeps a 44-point target at Accessibility Large")
            let unitLabel = (field.value as? String).map { _ in expectedUnit } ?? expectedUnit
            let numberWidth = ceil((value as NSString).size(withAttributes: [.font: numericFont]).width)
            let unitSize = (expectedUnit as NSString).size(withAttributes: [.font: unitFont])
            let labelBounds = (actualLabel as NSString).boundingRect(with: CGSize(width: label.frame.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: labelFont], context: nil)
            try check(field.frame.width + 1 >= numberWidth && field.frame.height + 1 >= ceil(numericFont.lineHeight),
                      "The full scaled numeric value must fit without shrinking or clipping")
            try check(box.frame.width + 1 >= ceil(numberWidth + unitSize.width) + 2 * 34,
                      "The value box must hold the scaled value, its unit and −/+")
            try check(label.frame.height + 1 >= ceil(labelBounds.height), "The complete scaled setting label must wrap without clipping")
            rowEvidence.append(["key": key, "visible_label": actualLabel, "value": value, "unit": unitLabel,
                "row_y": row.frame.minY, "row_height": row.frame.height, "field_height": field.frame.height,
                "numeric_text_width": numberWidth, "field_width": field.frame.width])
            return field
        }
        func edit(_ field: XCUIElement, key: String, value: String) throws {
            let applyY = apply.frame.minY
            try tap(field, "Focus the visible numeric setting")
            try wait(NSPredicate(format: "exists == true"), on: pad, "The native floating numeric pad must appear")
            try check(!app.keys["q"].exists, "Touch numeric editing must not show an alphabet keyboard")
            let control = app.otherElements["settings.value." + key]
            try check(!pad.frame.intersects(control.frame), "The floating pad must leave the complete current value and unit visible")
            try check(abs(apply.frame.minY - applyY) <= 2, "The floating pad must not reserve keyboard space or push Apply away")
            for id in ["numeric.key.0", "numeric.key.decimal", "numeric.done"] {
                let button = app.buttons[id]
                try check(button.exists && button.isHittable && button.frame.width >= 44 && button.frame.height >= 44,
                          "Numeric primary controls retain visible 44-point targets: " + id)
                try check(app.frame.contains(button.frame), "The complete keypad target must be on screen: " + id)
            }
            let zero = app.buttons["numeric.key.0"]
            let zeroSize = ("0" as NSString).size(withAttributes: [.font: keyFont])
            try check(zero.frame.width + 1 >= ceil(zeroSize.width) && zero.frame.height + 1 >= ceil(keyFont.capHeight),
                      "The scaled keypad digit must fit its button without clipping")
            for character in value {
                try tap(app.buttons["numeric.key." + (character == "." ? "decimal" : String(character))], "Enter a complete replacement through the native touch pad")
            }
            try check(field.value as? String == value, "The actual focused field must contain the complete requested edit")
            try draft("1 change")
            try primaryTargets(enabled: true, keypad: true)
        }

        app.launchEnvironment["STUDIO_UI_TEST_SESSION"] = session
        app.launchEnvironment["STUDIO_DEVICE_STAGE"] = StudioDeviceLayoutChoice.value
        app.launchEnvironment["STUDIO_UI_TEST_KEYBOARD"] = "disconnected"
        app.launchEnvironment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] = "0"
        app.launchEnvironment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] = "0"
        app.launchEnvironment["STUDIO_UI_TEST_DEVICE_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] = ""
        app.launchEnvironment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] = ""
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        try tap(app.buttons["document.actions"], timeout: 45, "Initialize the isolated native workspace")
        try tap(app.buttons["Open sample project"], "Open the real bundled sample")
        try wait(NSPredicate(format: "exists == true AND enabled == true"), on: app.buttons["slice.plate"], timeout: 30, "Finish opening the real model")
        try openProcessSettingsFromPrepare()
        try draft("No changes")
        let profile = try textValue(app.buttons["settings.scope"], "Read the current process profile before editing")
        step = "initial accessible geometry"
        let height = try inspect("layer_height", label: "Layer height", unit: "mm")
        let originalHeight = try textValue(height, "Read original layer height")
        let initial = try inspect("initial_layer_print_height", label: "Initial layer height", unit: "mm")
        let originalInitial = try textValue(initial, "Read original initial-layer height")
        try check(Double(originalHeight) != nil && Double(originalInitial) != nil, "Both original project values must be valid numbers")
        try primaryTargets(enabled: false, keypad: false)
        capture("01-scaled-settings-before-edit")

        step = "apply while keypad is open"
        _ = try inspect("layer_height", label: "Layer height", unit: "mm")
        let appliedHeight = Double(originalHeight) == 0.18 ? "0.16" : "0.18"
        try edit(height, key: "layer_height", value: appliedHeight)
        capture("02-floating-pad-and-apply-visible")
        try tap(apply, "Apply the changed value while the floating pad is still open")
        try draft("No changes")
        try wait(NSPredicate(format: "exists == false"), on: pad, "Apply must dismiss the pad")
        try check(height.value as? String == appliedHeight, "Apply commits the actual edited value")

        step = "scroll a pending edit then discard it"
        _ = try inspect("initial_layer_print_height", label: "Initial layer height", unit: "mm")
        let draftInitial = Double(originalInitial) == 0.24 ? "0.26" : "0.24"
        try edit(initial, key: "initial_layer_print_height", value: draftInitial)
        _ = try inspect("outer_wall_line_width", label: "Outer wall", unit: "mm")
        try wait(NSPredicate(format: "exists == false"), on: pad, "Scrolling away must dismiss the floating pad")
        _ = try inspect("scarf_angle_threshold", label: "Scarf application angle threshold", unit: "°")
        try check(scrollDrags > 0, "The test must inspect real lower rows by scrolling")
        try primaryTargets(enabled: true, keypad: false)
        try draft("1 change")
        capture("03-scrolled-label-value-unit-and-discard-visible")
        try tap(discard, "Discard only the pending initial-layer edit")
        try draft("No changes")
        _ = try inspect("initial_layer_print_height", label: "Initial layer height", unit: "mm")
        try check(initial.value as? String == originalInitial, "Discard restores the original initial-layer setting")
        _ = try inspect("layer_height", label: "Layer height", unit: "mm")
        try check(height.value as? String == appliedHeight, "Discard cannot undo the earlier committed edit")
        try draft("No changes")

        step = "close and discard a fresh draft"
        let closingDraft = appliedHeight == "0.16" ? "0.18" : "0.16"
        try edit(height, key: "layer_height", value: closingDraft)
        try tap(close, "Close Settings while a numeric edit is pending")
        let alert = app.alerts["Keep your settings changes?"]
        try wait(NSPredicate(format: "exists == true"), on: alert, "Closing must offer an explicit draft decision")
        let cancelDraft = alert.buttons["Discard changes"]
        try check(cancelDraft.frame.width >= 44 && cancelDraft.frame.height >= 44, "The native discard decision must remain a 44-point target")
        capture("04-close-discard-decision")
        try tap(cancelDraft, "Discard this draft without applying it")
        try openProcessSettingsFromPrepare()
        try draft("No changes")
        try check(try textValue(app.buttons["settings.scope"], "Read the preserved profile") == profile,
                  "Apply/Discard/Close must preserve the selected process profile")
        _ = try inspect("layer_height", label: "Layer height", unit: "mm")
        try check(height.value as? String == appliedHeight, "Reopening must retain the applied value, not the discarded draft")
        _ = try inspect("initial_layer_print_height", label: "Initial layer height", unit: "mm")
        try check(initial.value as? String == originalInitial, "Reopening must retain the original second setting")
        try primaryTargets(enabled: false, keypad: false)
        capture("05-reopened-preserved-settings")
        try tap(close, "Close the unchanged Settings panel")
        try returnedToPrepare()
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        try check(elapsed <= 310, "The single touch accessibility journey must complete within 310 seconds")
        let receipt: [String: Any] = ["session": session, "content_size_category": "UICTContentSizeCategoryAccessibilityL",
            "orientation": "landscapeLeft", "input": "native touch keypad only", "profile_before_and_after": profile,
            "original_layer_height": originalHeight, "committed_layer_height": appliedHeight,
            "preserved_initial_layer_height": originalInitial, "actual_native_rows": rowEvidence,
            "scroll_drags": scrollDrags, "elapsed_seconds": elapsed]
        let data = try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
        let item = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        item.name = "settings-ax-large-touch-coverage"; item.lifetime = .keepAlways; add(item)
        #endif
    }
}
