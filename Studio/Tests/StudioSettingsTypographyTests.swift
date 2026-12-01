import XCTest
import SwiftUI
import UIKit
@testable import Studio

@MainActor final class StudioSettingsTypographyTests: XCTestCase {
    private typealias Key = StudioSettingsPanelCache.NumericTypographyKey

    func testCachedWidthsExactlyMatchPreviousEmbeddedAndSheetStyleAcrossDynamicType() {
        let cache = StudioSettingsPanelCache()
        let contexts: [(UIContentSizeCategory, DynamicTypeSize)] = [
            (.extraSmall, .xSmall), (.large, .large), (.extraExtraExtraLarge, .xxxLarge),
            (.accessibilityMedium, .accessibility1), (.accessibilityExtraExtraExtraLarge, .accessibility5)
        ]
        for (category, typeSize) in contexts {
            UITraitCollection(preferredContentSizeCategory: category).performAsCurrent {
                let key = Key.current(dynamicTypeSize: typeSize)
                XCTAssertEqual(key.traitCategory, category)
                let cached = cache.numericTypography(for: key)
                let previous = previousWidths(numericSize: key.numericFontSize, unitSize: key.unitFontSize)
                XCTAssertEqual(cached.valueWidth(embedded: true), previous.embedded)
                XCTAssertEqual(cached.valueWidth(embedded: false), previous.sheet)
                XCTAssertEqual(cached.unitWidth, previous.unit)
                XCTAssertGreaterThan(cached.sheetValueWidth, cached.embeddedValueWidth)
                // Presentation-specific painted controls retain the exact
                // previous value and suffix lanes, including full hit targets.
                XCTAssertEqual(StudioSettingsFormMetrics.compactNumericControlWidth(
                    valueWidth: cached.valueWidth(embedded: true), passiveUnitWidth: cached.unitWidth),
                    StudioSettingsFormMetrics.compactNumericControlWidth(
                        valueWidth: previous.embedded, passiveUnitWidth: previous.unit))
                XCTAssertEqual(StudioSettingsFormMetrics.numericControlWidth(
                    valueWidth: cached.valueWidth(embedded: false), passiveUnitWidth: cached.unitWidth),
                    StudioSettingsFormMetrics.numericControlWidth(
                        valueWidth: previous.sheet, passiveUnitWidth: previous.unit))
            }
        }
    }

    func testRepeatedRowReadsReuseOnePanelMeasurementAndOtherPanelsAreIndependent() {
        let cache = StudioSettingsPanelCache()
        let first = cache.numericTypography(for: .current(dynamicTypeSize: .large))
        for _ in 0..<100 {
            XCTAssertTrue(first === cache.numericTypography(for: .current(dynamicTypeSize: .large)),
                          "Repeated row reads must not repeat font shaping and the six-unit measurement")
        }
        let other = StudioSettingsPanelCache().numericTypography(for: .current(dynamicTypeSize: .large))
        XCTAssertFalse(first === other, "Measurement ownership is per panel, with no global cache")
        XCTAssertEqual(first.embeddedValueWidth, other.embeddedValueWidth)
        XCTAssertEqual(first.sheetValueWidth, other.sheetValueWidth)
        XCTAssertEqual(first.unitWidth, other.unitWidth)
    }

    func testThemeNumericAndUnitSizesInvalidateIndependentlyAndPreserveLegacyResults() {
        let cache = StudioSettingsPanelCache()
        let base = Key.current(dynamicTypeSize: .large)
        let original = cache.numericTypography(for: base)
        let numericKey = Key.current(dynamicTypeSize: .large,
                                     numericFontSize: base.numericFontSize * 2, unitFontSize: base.unitFontSize)
        let numeric = cache.numericTypography(for: numericKey)
        XCTAssertFalse(original === numeric)
        let numericPrevious = previousWidths(numericSize: numericKey.numericFontSize, unitSize: numericKey.unitFontSize)
        XCTAssertEqual(numeric.embeddedValueWidth, numericPrevious.embedded)
        XCTAssertEqual(numeric.sheetValueWidth, numericPrevious.sheet)
        XCTAssertEqual(numeric.unitWidth, original.unitWidth)
        XCTAssertGreaterThan(numeric.embeddedValueWidth, original.embeddedValueWidth)

        let unitKey = Key.current(dynamicTypeSize: .large,
                                  numericFontSize: base.numericFontSize, unitFontSize: base.unitFontSize * 2)
        let units = cache.numericTypography(for: unitKey)
        XCTAssertFalse(numeric === units)
        let unitPrevious = previousWidths(numericSize: unitKey.numericFontSize, unitSize: unitKey.unitFontSize)
        XCTAssertEqual(units.unitWidth, unitPrevious.unit)
        XCTAssertEqual(units.embeddedValueWidth, original.embeddedValueWidth)
        XCTAssertGreaterThan(units.unitWidth, original.unitWidth)

        let restored = cache.numericTypography(for: base)
        XCTAssertFalse(restored === original, "Only the latest context is retained")
        XCTAssertEqual(restored.embeddedValueWidth, original.embeddedValueWidth)
        XCTAssertEqual(restored.sheetValueWidth, original.sheetValueWidth)
        XCTAssertEqual(restored.unitWidth, original.unitWidth)
    }

    func testEveryTypographyEnvironmentInputRetiresTheCachedContext() {
        let cache = StudioSettingsPanelCache()
        let base = Key.current(dynamicTypeSize: .large)
        func changed(typeSize: DynamicTypeSize? = nil, trait: UIContentSizeCategory? = nil,
                     preferred: UIContentSizeCategory? = nil, legibility: Int? = nil, bold: Bool? = nil) -> Key {
            .init(dynamicTypeSize: typeSize ?? base.dynamicTypeSize, traitCategory: trait ?? base.traitCategory,
                  preferredCategory: preferred ?? base.preferredCategory, legibility: legibility ?? base.legibility,
                  boldText: bold ?? base.boldText, numericFontSize: base.numericFontSize, unitFontSize: base.unitFontSize)
        }
        let alternateCategory: UIContentSizeCategory = base.traitCategory == .accessibilityExtraExtraExtraLarge ? .large : .accessibilityExtraExtraExtraLarge
        let alternatePreferred: UIContentSizeCategory = base.preferredCategory == .accessibilityExtraExtraExtraLarge ? .large : .accessibilityExtraExtraExtraLarge
        for next in [changed(typeSize: .accessibility5), changed(trait: alternateCategory),
                     changed(preferred: alternatePreferred), changed(legibility: base.legibility + 1),
                     changed(bold: !base.boldText)] {
            let before = cache.numericTypography(for: base)
            XCTAssertNotEqual(next, base)
            XCTAssertFalse(before === cache.numericTypography(for: next))
        }
    }

    // Compatibility oracle copied from the previously uncached production
    // methods. Keep default-trait UIFontMetrics calls, styles and rounding exact.
    private func previousWidths(numericSize: CGFloat, unitSize: CGFloat) -> (embedded: CGFloat, sheet: CGFloat, unit: CGFloat) {
        let valueFont = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: numericSize, weight: .regular))
        let embedded = max(58, ceil(("0000.0" as NSString).size(withAttributes: [.font: valueFont]).width) + 2)
        let sheet = max(84, ceil(("-0000.00" as NSString).size(withAttributes: [.font: valueFont]).width) + 2)
        let metrics = UIFontMetrics(forTextStyle: .caption1)
        let unitFont = metrics.scaledFont(for: .systemFont(ofSize: unitSize))
        let widest = ["mm/s²", "mm³/s", "per kg", "g/cm³", "layers", "∆°C"].map {
            ceil(($0 as NSString).size(withAttributes: [.font: unitFont]).width)
        }.max() ?? 0
        let unit = StudioSettingsFormMetrics.reservedUnitWidth(textWidth: widest, indicatorWidth: metrics.scaledValue(for: 11))
        return (embedded, sheet, unit)
    }
}
