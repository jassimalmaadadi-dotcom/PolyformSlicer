import XCTest
@testable import Studio

final class StudioDisplayFormatTests: XCTestCase {
    private let locale = Locale(identifier: "en_US_POSIX")

    func testPointSummariesKeepEveryCoordinateAndItsPrecision() {
        let raw = "0x0,0x0,-12.500x3.125"
        XCTAssertEqual(StudioDisplayFormat.pointSummary(raw, type: "points"),
                       "Point 1: X 0 · Y 0\nPoint 2: X 0 · Y 0\nPoint 3: X -12.500 · Y 3.125")
        XCTAssertEqual(StudioDisplayFormat.pointSummary("0x0", type: "points"), "X 0 · Y 0")
        XCTAssertEqual(StudioDisplayFormat.pointSummary("1,2,3", type: "point3"), "X 1 · Y 2 · Z 3")
        XCTAssertEqual(raw, "0x0,0x0,-12.500x3.125", "Display never rewrites the editor's serialized coordinates")
        for bad in ["", "0x0,", "0xnan", "0x1x2", "0x0,badx3"] {
            XCTAssertNil(StudioDisplayFormat.pointSummary(bad, type: "points"), bad)
        }
        XCTAssertNil(StudioDisplayFormat.pointSummary("0x0", type: "string"))
    }

    func testAnglesAndPercentAttachWhileLengthsKeepTheirSpace() {
        XCTAssertEqual(StudioDisplayFormat.value(0, unit: "°", locale: locale), "0°")
        XCTAssertEqual(StudioDisplayFormat.value(100, unit: "%", locale: locale), "100%")
        XCTAssertEqual(StudioDisplayFormat.value(0.2, unit: "mm", locale: locale), "0.2 mm")
        XCTAssertEqual(StudioDisplayFormat.value(-0.0001, unit: "°", locale: locale), "0°")
        XCTAssertEqual(StudioDisplayFormat.value(12.5, unit: "%", locale: Locale(identifier: "de_DE")), "12,5%")
        XCTAssertEqual(StudioDisplayFormat.value(.infinity, unit: "°", locale: locale), "—")
    }

    func testFilenamesLoseOnlyRecognisedSuffixes() {
        XCTAssertEqual(StudioDisplayFormat.objectTitle("Pipe clip Ø32.stl"), "Pipe clip Ø32")
        XCTAssertEqual(StudioDisplayFormat.objectTitle("Bracket.v2.STEP"), "Bracket.v2")
        XCTAssertEqual(StudioDisplayFormat.objectTitle("Plate.gcode.3mf"), "Plate")
        XCTAssertEqual(StudioDisplayFormat.objectTitle("Bracket v1.2"), "Bracket v1.2")
        XCTAssertEqual(StudioDisplayFormat.objectTitle(".stl"), ".stl")
        XCTAssertEqual(StudioDisplayFormat.objectTitle("Cube.stl_2"), "Cube 2")
        XCTAssertEqual(StudioDisplayFormat.objectTitle("part_2"), "part_2")
        XCTAssertEqual(StudioDisplayFormat.objectTitle(""), "Untitled object")
    }

    func testRectangularAreasUseDimensionsRegardlessOfOriginOrWinding() {
        XCTAssertEqual(StudioDisplayFormat.areaSummary("0x0,330x0,330x320,0x320", locale: locale), "330 × 320 mm")
        XCTAssertEqual(StudioDisplayFormat.areaSummary("-10x-20,-10x300,320x300,320x-20,-10x-20", locale: locale), "330 × 320 mm")
        XCTAssertEqual(StudioDisplayFormat.areaSummary("0x0,1.5x0,1.5x2.25,0x2.25", locale: locale), "1.5 × 2.25 mm")
    }

    func testMultipleNozzleAreasStaySeparate() {
        XCTAssertEqual(StudioDisplayFormat.areaSummary("0x0,325x0,325x320,0x320#25x0,330x0,330x320,25x320", locale: locale),
                       "Area 1: 325 × 320 mm\nArea 2: 305 × 320 mm")
        XCTAssertNil(StudioDisplayFormat.areaSummary("0x0,1x0,1x1#", locale: locale))
    }

    func testOtherOutlinesSayBoundsAndMalformedCoordinatesStayUnformatted() {
        XCTAssertEqual(StudioDisplayFormat.areaSummary("0x0,100x0,50x80", locale: locale), "Bounds: 100 × 80 mm")
        XCTAssertEqual(StudioDisplayFormat.areaSummary("0x0,100x100,0x100,100x0", locale: locale), "Bounds: 100 × 100 mm")
        for raw in ["", "0x0,330x0", "0x0,0x1,0x2", "0x0,1x0,nanx1", "0x0,1x0,1xinf", "0x0,,1x1", "0x0,1x0,1x1x2"] {
            XCTAssertNil(StudioDisplayFormat.areaSummary(raw, locale: locale), raw)
        }
    }
}
