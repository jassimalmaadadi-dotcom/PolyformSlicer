import XCTest
@testable import Studio

final class StudioPresetComparisonPresentationTests: XCTestCase {
    func testComparisonPointValuesRetainRepeatedNozzleOffsets() {
        let definition = StudioSettingDefinition(key: "extruder_offset", type: "points", label: "Extruder offset",
            category: "Other", description: "", unit: "mm", minimum: nil, maximum: nil, mode: "simple",
            enumChoices: [], readonly: false, nullable: false, multiline: false, aliases: [])
        XCTAssertEqual(StudioPresetComparison.shown("0x0,0x0", definition), "Point 1: X 0 · Y 0\nPoint 2: X 0 · Y 0")
        XCTAssertEqual(StudioPresetComparison.shown("-12.50x2", definition), "X -12.50 · Y 2")
    }

    func testComparisonPriceUsesPlainUnitWithoutChangingSchemaOrValues() {
        let definition = StudioSettingDefinition(key: "filament_cost", type: "floats", label: "Price",
            category: "Other", description: "", unit: "money/kg", minimum: nil, maximum: nil, mode: "simple",
            enumChoices: [], readonly: false, nullable: false, multiline: false, aliases: [])
        XCTAssertEqual(StudioPresetComparison.shown("20,20", definition), "20 per kg")
        XCTAssertEqual(StudioPresetComparison.shown("20,30", definition), "20 / 30 per kg")
        XCTAssertEqual(StudioPresetComparison.shown("nil", definition), "—")
        XCTAssertEqual(definition.unit, "money/kg")
    }
    func testComparisonDecodesOnlyStringVectorsWithoutChangingSource() {
        func definition(_ type: String) -> StudioSettingDefinition {
            StudioSettingDefinition(key: "filament_vendor", type: type, label: "Vendor",
                category: "Other", description: "", unit: "", minimum: nil, maximum: nil, mode: "simple",
                enumChoices: [], readonly: false, nullable: false, multiline: false, aliases: [])
        }
        let vector = definition("strings"), scalar = definition("string")
        XCTAssertEqual(StudioPresetComparison.shown(#""Bambu Lab""#,vector), "Bambu Lab")
        XCTAssertEqual(StudioPresetComparison.shown(#""Bambu Lab";"Bambu Lab""#,vector), "Bambu Lab")
        XCTAssertEqual(StudioPresetComparison.shown(#""Maker \"Qatar\"";"Name,Company""#,vector),
                       "Maker \"Qatar\" / Name,Company")
        XCTAssertEqual(StudioPresetComparison.shown(#""";Generic"#,vector), "“” / Generic")
        let gcode = #"G1 X0 ; say "Bambu Lab""#
        XCTAssertEqual(StudioPresetComparison.shown(gcode,scalar),gcode)
        let malformed = #""Bambu Lab" invalid"#
        XCTAssertNil(StudioSettingStringVectorCodec.decode(malformed))
        XCTAssertEqual(StudioPresetComparison.shown(malformed,vector),malformed)
    }

}
