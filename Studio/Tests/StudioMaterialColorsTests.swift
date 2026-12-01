import XCTest
@testable import Studio

final class StudioMaterialColorsTests: XCTestCase {
    func testPinnedHexFormsPreserveRGBAAndRejectMalformedValues() throws {
        let rgb = try XCTUnwrap(StudioMaterialColors.Value(hex: "#00aE42"))
        XCTAssertEqual(rgb.rgba, SIMD4(0, Float(174) / 255, Float(66) / 255, 1))
        let rgba = try XCTUnwrap(StudioMaterialColors.Value(hex: "#12345678"))
        XCTAssertEqual(rgba.rgba, SIMD4(Float(18) / 255, Float(52) / 255, Float(86) / 255, Float(120) / 255))
        for invalid in ["", "#FFF", "FFFFFF", "#1234567", "#GG0000", "#00000GFF", "#000000GG", " #123456", "#123456 ", "#１２３４５６"] {
            XCTAssertNil(StudioMaterialColors.Value(hex: invalid), invalid)
        }
    }

    func testSerializedVectorKeepsMissingAndInvalidSlotsInPlace() throws {
        let colors = StudioMaterialColors(serialized: ##""#FF0000";;"#00FF00";invalid;#0000FF"##)
        XCTAssertEqual(colors.slotCount, 5)
        XCTAssertEqual(colors.configuredValue(at: 0)?.rgba, SIMD4(1, 0, 0, 1))
        XCTAssertNil(colors.configuredValue(at: 1))
        XCTAssertEqual(colors.configuredValue(at: 2)?.rgba, SIMD4(0, 1, 0, 1))
        XCTAssertNil(colors.configuredValue(at: 3))
        XCTAssertEqual(colors.configuredValue(at: 4)?.rgba, SIMD4(0, 0, 1, 1))
        XCTAssertEqual(colors.renderPalette[1], StudioMaterialColors.unavailable.renderRGBA)
        XCTAssertEqual(colors.renderPalette[3], StudioMaterialColors.unavailable.renderRGBA)
    }

    func testAbsentOrMalformedVectorsDoNotInventDefaultProjectColors() {
        for serialized in [nil, "", "\"#FF0000", "\"#FF0000\" trailing;#00FF00"] as [String?] {
            let colors = StudioMaterialColors(serialized: serialized)
            XCTAssertEqual(colors.slotCount, 0)
            XCTAssertNil(colors.configuredValue(at: 0))
            XCTAssertEqual(colors.renderPalette, [StudioMaterialColors.unavailable.renderRGBA])
        }
    }

    func testSlotsBeyondOldEightColorCycleAndVirtualSlotsKeepTheirOwnColors() {
        let serialized = Array(repeating: "#FF0000", count: 8).joined(separator: ";") + ";#00FF00;#0000FF"
        let colors = StudioMaterialColors(serialized: serialized)
        XCTAssertEqual(colors.slotCount, 10)
        XCTAssertEqual(colors.value(at: 8).rgba, SIMD4(0, 1, 0, 1))
        XCTAssertEqual(colors.value(at: 9).rgba, SIMD4(0, 0, 1, 1))
        // Slot count is not truncated to physical filament, nozzle or AMS counts.
        for index in [-1, Int.min, 10, 100, Int.max] {
            XCTAssertNil(colors.configuredValue(at: index))
            XCTAssertEqual(colors.value(at: index), StudioMaterialColors.unavailable)
        }
    }

    func testPaletteCacheKeyChangesForColorsAndSlotIdentityButNotSerialization() {
        let original = StudioMaterialColors(serialized: "#FF0000;#00FF00")
        let equivalent = StudioMaterialColors(serialized: ##""#ff0000";"#00ff00FF""##)
        XCTAssertEqual(original.renderPalette, equivalent.renderPalette)
        XCTAssertNotEqual(original.renderPalette, StudioMaterialColors(serialized: "#0000FF;#00FF00").renderPalette)
        XCTAssertNotEqual(original.renderPalette, StudioMaterialColors(serialized: "#00FF00;#FF0000").renderPalette)
        XCTAssertNotEqual(original.renderPalette, StudioMaterialColors(serialized: "#FF0000;#00FF00;").renderPalette)
        XCTAssertEqual(StudioMaterialColors(serialized: "invalid").renderPalette,
                       StudioMaterialColors(serialized: #""""#).renderPalette)
        XCTAssertEqual(original.renderPalette.last, StudioMaterialColors.unavailable.renderRGBA,
                       "The shader must always have a safe sentinel for unmapped slots.")
    }

    func testRenderVisibilityFollowsPinnedDarkAndTransparentMaterialRules() throws {
        let black = try XCTUnwrap(StudioMaterialColors.Value(hex: "#000000"))
        XCTAssertEqual(black.rgba, SIMD4(0, 0, 0, 1))
        XCTAssertEqual(black.renderRGBA, SIMD4(0.2, 0.2, 0.2, 1))
        let clear = try XCTUnwrap(StudioMaterialColors.Value(hex: "#12345600"))
        XCTAssertEqual(clear.renderRGBA, SIMD4(1, 1, 1, 0.3))
        XCTAssertEqual(clear.rgba.w, 0, "Rendering adjustments must not overwrite configured RGBA.")
        let translucent = try XCTUnwrap(StudioMaterialColors.Value(hex: "#12345680"))
        XCTAssertEqual(translucent.renderRGBA, translucent.rgba)
        let atBlackThreshold = try XCTUnwrap(StudioMaterialColors.Value(hex: "#330000"))
        XCTAssertEqual(atBlackThreshold.renderRGBA, atBlackThreshold.rgba)
    }

    func testChipNumeralsChooseContrastIncludingTransparentDarkFilament() throws {
        for hex in ["#FFFFFF", "#FFFF00", "#00FF00", "#AAAAAA", "#00000000", "#00000040"] {
            XCTAssertTrue(try XCTUnwrap(StudioMaterialColors.Value(hex: hex)).usesDarkForeground, hex)
        }
        for hex in ["#000000", "#101010", "#0000FF", "#330000"] {
            XCTAssertFalse(try XCTUnwrap(StudioMaterialColors.Value(hex: hex)).usesDarkForeground, hex)
        }
    }
}
