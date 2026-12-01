import XCTest
@testable import Studio

/// The geometry behind the Device screen's drawn pieces.
final class StudioDeviceStageAtomsTests: XCTestCase {
    func testWindingShrinksFromFullToTheHub() {
        XCTAssertEqual(StudioSpoolGeometry.windingRadius(remaining: 1), StudioSpoolGeometry.full, accuracy: 0.0001)
        XCTAssertEqual(StudioSpoolGeometry.windingRadius(remaining: 0), StudioSpoolGeometry.hub, accuracy: 0.0001)
        // Out-of-range reports are clamped, never drawn outside the rim or inside the hub.
        XCTAssertEqual(StudioSpoolGeometry.windingRadius(remaining: 1.7), StudioSpoolGeometry.full, accuracy: 0.0001)
        XCTAssertEqual(StudioSpoolGeometry.windingRadius(remaining: -3), StudioSpoolGeometry.hub, accuracy: 0.0001)
        XCTAssertLessThan(StudioSpoolGeometry.full, StudioSpoolGeometry.rim, "A full spool stays inside its rim")
    }

    func testWindingAreaFollowsWhatIsLeft() {
        // Half the filament is half the wound area, not half the radius.
        let hub = StudioSpoolGeometry.hub, full = StudioSpoolGeometry.full
        for left in [0.1, 0.28, 0.5, 0.82] {
            let radius = StudioSpoolGeometry.windingRadius(remaining: left)
            let area = (radius * radius - hub * hub) / (full * full - hub * hub)
            XCTAssertEqual(Double(area), left, accuracy: 0.0001)
        }
        XCTAssertGreaterThan(StudioSpoolGeometry.windingRadius(remaining: 0.5), (hub + full) / 2,
                             "A half-used spool still looks more than half wound, as a real one does")
    }
}
