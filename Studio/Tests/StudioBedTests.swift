import XCTest
import simd
@testable import Studio

/// Desktop's bed (Bed3D, PartPlate): the printer's bed model and logo from
/// the bundled profiles, read the way desktop places and draws them.
final class StudioBedTests: XCTestCase {
    private var profiles: URL { Bundle.main.bundleURL.appendingPathComponent("CoreResources/profiles") }

    func testH2CUsesDesktopsBedModelAndLogo() throws {
        let look = StudioBedLook.forPrinter("Bambu Lab H2C", excludeArea: nil, profiles: profiles)
        XCTAssertEqual(look.model?.lastPathComponent, "bbl-3dp-H2C.stl")
        XCTAssertEqual(look.texture?.lastPathComponent, "bbl-3dp-logo.svg")
        XCTAssertTrue(look.excludeArea.isEmpty)

        let model = try XCTUnwrap(StudioBedModel.load(try XCTUnwrap(look.model)))
        XCTAssertEqual(model.vertices.count % 18, 0, "Whole triangles of position and normal")
        // The H2C's bed is a little larger than its 330 × 320 mm printable area.
        XCTAssertEqual(model.minimum.x, -2.5, accuracy: 0.05)
        XCTAssertEqual(model.minimum.y, -18.5, accuracy: 0.05)
        XCTAssertEqual(model.maximum.x, 332.5, accuracy: 0.05)
        XCTAssertEqual(model.maximum.y, 328, accuracy: 0.05)
        XCTAssertEqual(model.maximum.z, 0, accuracy: 0.05)
        XCTAssertEqual(StudioBedLook.modelZ, -0.45, accuracy: 1e-6, "Bed3D: 0.41 mm under the ground at −0.04")

        let logo = try XCTUnwrap(StudioBedLogo.render(try XCTUnwrap(look.texture), longestSide: 512))
        XCTAssertEqual(logo.height, 512)
        XCTAssertEqual(logo.width, 493, "988 × 1026, kept in proportion")
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(logo.pixels[(y * logo.width + x) * 4..<(y * logo.width + x) * 4 + 4]) }
        XCTAssertEqual(pixel(0, 0)[3], 0, "Clear where the logo has nothing")
        // SVG (24, 100), row 50 from the top: the dark strip, #444646.
        for (value, expected) in zip(pixel(12, 50), [0x44, 0x46, 0x46, 0xFF] as [Int]) {
            XCTAssertEqual(Int(value), expected, accuracy: 2, "\(pixel(12, 50))")
        }
    }

    func testOtherPrintersAndTheExcludeArea() {
        let x1 = StudioBedLook.forPrinter("Bambu Lab X1 Carbon", excludeArea: "0x0,18x0,18x28,0x28", profiles: profiles)
        XCTAssertEqual(x1.model?.lastPathComponent, "bbl-3dp-X1.stl")
        XCTAssertEqual(x1.excludeArea, [SIMD2(0, 0), SIMD2(18, 0), SIMD2(18, 28), SIMD2(0, 28)])
        let unknown = StudioBedLook.forPrinter("Some other printer", excludeArea: nil, profiles: profiles)
        XCTAssertNil(unknown.model, "Without a bed model the plate is drawn flat")
        XCTAssertNil(StudioBedLook.forPrinter("../secret", excludeArea: nil, profiles: profiles).model)
        XCTAssertEqual(StudioBedLook.points("0x0,18x0"), [], "Fewer than three corners is no area")
    }

    func testExcludeAreaIsADimHatchNotABrightTile() {
        let square: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(10, 0), SIMD2(10, 10), SIMD2(0, 10)]
        let lines = StudioBedLook.hatch(square, spacing: 5)
        // x − y = −5, 0, 5; the corner touches (−10, 10) are no line.
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].0, SIMD2(0, 5)); XCTAssertEqual(lines[0].1, SIMD2(5, 10))
        XCTAssertEqual(lines[1].0, SIMD2(0, 0)); XCTAssertEqual(lines[1].1, SIMD2(10, 10))
        XCTAssertEqual(lines[2].0, SIMD2(5, 0)); XCTAssertEqual(lines[2].1, SIMD2(10, 5))
        for (a, b) in StudioBedLook.hatch([SIMD2(0, 0), SIMD2(18, 0), SIMD2(18, 28), SIMD2(0, 28)]) {
            for p in [a, b] { XCTAssertTrue((0...18).contains(p.x) && (0...28).contains(p.y), "\(p) stays inside the area") }
        }
        XCTAssertTrue(StudioBedLook.hatch([SIMD2(0, 0), SIMD2(1, 1)]).isEmpty)
        // Dim: no brighter than the hatch, far below desktop's old light tile.
        XCTAssertLessThan(StudioBedLook.excludeColor.x, 0.4)
        XCTAssertLessThan(StudioBedLook.excludeHatchColor.x, 0.55)
    }

    func testLogoPathsCoverDesktopsCommands() {
        let path = CGMutablePath()
        StudioBedLogo.addPath("M1 2H11V12L1 12Z m0.5-0.5h2v2c0 1 1 1 1 1z", to: path)
        XCTAssertEqual(path.boundingBoxOfPath, CGRect(x: 1, y: 1.5, width: 10, height: 10.5))
    }
}
