import XCTest
import simd
@testable import Studio

final class StudioUniformScaleImportTests: XCTestCase {
    // Nine-significant-digit 3MF matrix from the preserved regression fixture.
    // Its axis lengths differ by only three parts per billion after import.
    private let roundedRotation = [
        -0.404695384, -1.52014204, 0.397658375,
        -1.09255781, -0.0228888449, -1.1993898,
        1.12928359, -0.566909726, -1.01787734
    ]

    func testRoundedUniformImportKeepsPercentageFieldAvailableAtDifferentSizes() throws {
        for multiplier in [0.01, 0.1, 1, 10, 100] {
            let pose = try XCTUnwrap(StudioPlacementPose(offset: .zero,
                linear: roundedRotation.map { $0 * multiplier }, mirror: SIMD3(repeating: 1)))
            XCTAssertTrue(pose.fromMatrix)
            XCTAssertTrue(pose.isUniformScale,
                          "Decimal matrix round-off must not disable the percentage field: \(multiplier)")
        }
    }

    func testActualUnevenScaleStillRequiresAxisControls() throws {
        for multiplier in [0.01, 0.1, 1, 10, 100] {
            let imported = try XCTUnwrap(StudioPlacementPose(offset: .zero,
                linear: roundedRotation.map { $0 * multiplier }, mirror: SIMD3(repeating: 1)))
            var uneven = imported
            uneven.scale.z *= 1.000001
            XCTAssertFalse(uneven.isUniformScale,
                           "A real axis difference must retain the Mixed safety treatment")
        }
    }

    func testInvalidScaleCannotEnablePercentageEditing() {
        for invalid in [Double.infinity, -Double.infinity, Double.nan] {
            let pose = StudioPlacementPose(offset: .zero, rotation: .zero,
                                           scale: SIMD3(1, invalid, invalid))
            XCTAssertFalse(pose.isUniformScale)
        }
    }
}
