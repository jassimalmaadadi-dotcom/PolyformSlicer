import XCTest
import simd
@testable import Studio

/// Bambu Studio's placement math (object manipulation panel, Center, Scale to
/// print volume, Lay on face) against synthetic geometry. No engine needed.
final class StudioPlacementToolsTests: XCTestCase {
    // MARK: Fixtures

    /// H2C plate: 330 × 320, 325 high; left head 0…325 / 320 high, right head 25…330 / 325 high.
    private let h2c = StudioPlacementBed(settings: [
        "printable_area": "0x0,330x0,330x320,0x320",
        "printable_height": "325",
        "extruder_printable_area": "0x0,325x0,325x320,0x320#25x0,330x0,330x320,25x320",
        "extruder_printable_height": "320,325"
    ])

    /// Corners of an axis-aligned box centred on the origin.
    private func boxPoints(_ size: SIMD3<Double>) -> [SIMD3<Double>] {
        let h = size / 2
        return [-1.0, 1.0].flatMap { x in [-1.0, 1.0].flatMap { y in [-1.0, 1.0].map { z in SIMD3(x * h.x, y * h.y, z * h.z) } } }
    }

    private func context(local points: [SIMD3<Double>], pose: StudioPlacementPose,
                         bed: StudioPlacementBed? = nil, extruders: Set<Int> = [1]) -> StudioPlacementContext {
        StudioPlacementContext(pose: pose, geometry: StudioPlacementGeometry(localPoints: points),
                               bed: bed ?? h2c, extruders: extruders)
    }

    private func plan(_ value: StudioPlacementPlan?, file: StaticString = #filePath, line: UInt = #line) -> StudioPlacementPlan {
        guard let value else {
            XCTFail("Expected a placement plan", file: file, line: line)
            return StudioPlacementPlan(pose: .identity, issues: [], newIssues: [])
        }
        return value
    }

    private func assertEqual(_ a: SIMD3<Double>, _ b: SIMD3<Double>, accuracy: Double = 1e-6,
                             file: StaticString = #filePath, line: UInt = #line) {
        for axis in 0..<3 { XCTAssertEqual(a[axis], b[axis], accuracy: accuracy, "axis \(axis)", file: file, line: line) }
    }

    private func assertSameRotation(_ a: simd_double3x3, _ b: simd_double3x3, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(StudioPlacementMath.isApproximatelyEqual(a, b, tolerance: 1e-9), "\(a) ≠ \(b)", file: file, line: line)
    }

    // MARK: Scale ↔ size

    func testSizeAndPercentConvertBothWays() throws {
        XCTAssertEqual(StudioPlacementMath.size(unscaled: 20, percent: 150), 30, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(StudioPlacementMath.percent(size: 30, unscaled: 20)), 150, accuracy: 1e-12)
        XCTAssertNil(StudioPlacementMath.percent(size: 30, unscaled: 0))
        for percent in [1.0, 33.33, 100, 250, 4999.5] {
            let size = StudioPlacementMath.size(unscaled: 12.7, percent: percent)
            XCTAssertEqual(try XCTUnwrap(StudioPlacementMath.percent(size: size, unscaled: 12.7)), percent, accuracy: 1e-9)
        }
    }

    func testScaleLimitsFollowBambuAndTheEngine() {
        // limit_scaling_ratio: size ≤ 9999.99 mm; the engine: factor ≤ 1000.
        XCTAssertEqual(StudioPlacementMath.maximumPercent(unscaled: 20), 49_999.95, accuracy: 1e-6)
        XCTAssertEqual(StudioPlacementMath.maximumPercent(unscaled: 1), 100_000, accuracy: 1e-9)
        XCTAssertTrue(StudioPlacementMath.isValidScale(percent: SIMD3(100, 100, 100), unscaledSize: SIMD3(20, 20, 20)))
        XCTAssertFalse(StudioPlacementMath.isValidScale(percent: SIMD3(0, 100, 100), unscaledSize: nil), "Scale must be positive")
        XCTAssertFalse(StudioPlacementMath.isValidScale(percent: SIMD3(100_001, 100, 100), unscaledSize: nil))
        XCTAssertFalse(StudioPlacementMath.isValidScale(percent: SIMD3(50_000, 100, 100), unscaledSize: SIMD3(20, 20, 20)),
                       "20 mm at 50,000% is 10,000 mm, over MAX_NUM")
    }

    func testUniformLockKeepsRatios() throws {
        let scaled = try XCTUnwrap(StudioPlacementMath.proportional(ratios: SIMD3(100, 200, 50), axis: 1, value: 300))
        assertEqual(scaled, SIMD3(150, 300, 75))
        XCTAssertNil(StudioPlacementMath.proportional(ratios: SIMD3(100, 200, 50), axis: 1, value: 0))
    }

    func testObjectAndWorldSizesFromGeometry() throws {
        let points = boxPoints(SIMD3(10, 20, 30))
        let geometry = StudioPlacementGeometry(localPoints: points)
        assertEqual(try XCTUnwrap(geometry.unscaledLocalSize), SIMD3(10, 20, 30))
        // Rotated 90° about Z and scaled 200 % on the object's X: world X measures object Y.
        let pose = StudioPlacementPose(offset: SIMD3(100, 100, 15), rotation: SIMD3(0, 0, 90), scale: SIMD3(2, 1, 1))
        assertEqual(try XCTUnwrap(geometry.worldBox(for: pose)).size, SIMD3(20, 20, 30))
        XCTAssertEqual(StudioPlacementMath.axisPermutation(pose.rotationMatrix), [1, 0, 2])
        XCTAssertNil(StudioPlacementMath.axisPermutation(StudioPlacementMath.rotationMatrix(degrees: SIMD3(0, 0, 30))))
    }

    // MARK: Rotation

    func testEulerDecompositionIsCanonical() {
        // The engine reports Eigen's form for a −30° yaw.
        let reported = StudioPlacementMath.rotationMatrix(degrees: SIMD3(180, 180, 150))
        assertEqual(StudioPlacementMath.eulerDegrees(reported), SIMD3(0, 0, -30), accuracy: 1e-9)
        XCTAssertEqual(StudioPlacementMath.yawDegrees(reported), -30, accuracy: 1e-9)
        for angles in [SIMD3<Double>(10, 20, 30), SIMD3(-45, 80, 170), SIMD3(90, 0, -90), SIMD3(0, 90, 45), SIMD3(0, -90, 0)] {
            let matrix = StudioPlacementMath.rotationMatrix(degrees: angles)
            let decomposed = StudioPlacementMath.eulerDegrees(matrix)
            assertSameRotation(StudioPlacementMath.rotationMatrix(degrees: decomposed), matrix)
            XCTAssertLessThanOrEqual(abs(decomposed.y), 90)
        }
    }

    func testQuarterTurnsComposeInWorldAndObjectFrames() {
        let pose = StudioPlacementPose(offset: SIMD3(100, 100, 10), rotation: SIMD3(0, 0, 90), scale: SIMD3(1, 1, 1))
        let points = boxPoints(SIMD3(10, 20, 30))
        let start = context(local: points, pose: pose)
        let rz = StudioPlacementMath.axisRotation(axis: 2, degrees: 90)
        let rx = StudioPlacementMath.axisRotation(axis: 0, degrees: 90)

        // World: the turn applies after the current rotation, Object: before it.
        let world = plan(start.rotated(axis: 0, degrees: 90, frame: .world)).pose
        assertSameRotation(world.rotationMatrix, rx * rz)
        let object = plan(start.rotated(axis: 0, degrees: 90, frame: .object)).pose
        assertSameRotation(object.rotationMatrix, rz * rx)
        assertEqual(object.rotation, SIMD3(90, 0, 90), accuracy: 1e-9)
        XCTAssertFalse(StudioPlacementMath.isApproximatelyEqual(world.rotationMatrix, object.rotationMatrix, tolerance: 1e-6))

        // ±90 cancels; four quarter turns are the identity turn, in either frame.
        for frame in StudioPlacementFrame.allCases {
            var current = start
            current = current.with(pose: plan(current.rotated(axis: 1, degrees: 90, frame: frame)).pose)
            current = current.with(pose: plan(current.rotated(axis: 1, degrees: -90, frame: frame)).pose)
            assertSameRotation(current.pose.rotationMatrix, pose.rotationMatrix)
            for _ in 0..<4 { current = current.with(pose: plan(current.rotated(axis: 0, degrees: 90, frame: frame)).pose) }
            assertSameRotation(current.pose.rotationMatrix, pose.rotationMatrix)
        }
    }

    func testRotationTurnsAboutTheCentreAndKeepsTheObjectOnThePlate() throws {
        // 10 × 20 × 30 box standing on the plate at (100, 100).
        let start = context(local: boxPoints(SIMD3(10, 20, 30)), pose: StudioPlacementPose(
            offset: SIMD3(100, 100, 15), rotation: .zero, scale: SIMD3(1, 1, 1)))
        let result = plan(start.rotated(axis: 0, degrees: 90, frame: .world))
        let box = try XCTUnwrap(start.geometry?.worldBox(for: result.pose))
        XCTAssertEqual(box.center.x, 100, accuracy: 1e-9)
        XCTAssertEqual(box.center.y, 100, accuracy: 1e-9)
        XCTAssertEqual(box.min.z, 0, accuracy: 1e-9, "do_rotate puts an object that was on the plate back on it")
        assertEqual(box.size, SIMD3(10, 30, 20))
        XCTAssertTrue(result.newIssues.isEmpty)
    }

    func testSinkingObjectStaysSinkingAfterRotation() throws {
        // Sunk 5 mm into the plate before a Z turn: Bambu leaves it sinking.
        let start = context(local: boxPoints(SIMD3(10, 10, 10)), pose: StudioPlacementPose(
            offset: SIMD3(100, 100, 0), rotation: .zero, scale: SIMD3(1, 1, 1)))
        let result = plan(start.rotated(axis: 2, degrees: 90, frame: .world))
        XCTAssertEqual(try XCTUnwrap(start.geometry?.worldBox(for: result.pose)).min.z, -5, accuracy: 1e-9)
    }

    func testResetRotationKeepsOffsetThenRestsOnThePlate() throws {
        let start = context(local: boxPoints(SIMD3(10, 20, 30)), pose: StudioPlacementPose(
            offset: SIMD3(60, 70, 10), rotation: SIMD3(90, 0, 0), scale: SIMD3(1, 1, 1)))
        let plan = try XCTUnwrap(start.rotationReset())
        assertEqual(plan.pose.rotation, .zero)
        XCTAssertEqual(plan.pose.offset.x, 60, accuracy: 1e-9)
        XCTAssertEqual(plan.pose.offset.y, 70, accuracy: 1e-9)
        XCTAssertEqual(plan.pose.offset.z, 15, accuracy: 1e-9)
        XCTAssertNil(start.with(pose: plan.pose).rotationReset(), "Nothing to reset at zero")
    }

    func testYawSetsHeadingWhateverTheReportedTriplet() throws {
        let start = context(local: boxPoints(SIMD3(10, 20, 30)), pose: StudioPlacementPose(
            offset: SIMD3(100, 100, 15), rotation: SIMD3(180, 180, 150), scale: SIMD3(1, 1, 1)))
        let plan = try XCTUnwrap(start.yawed(to: 45))
        XCTAssertEqual(StudioPlacementMath.yawDegrees(plan.pose.rotationMatrix), 45, accuracy: 1e-9)
        assertSameRotation(plan.pose.rotationMatrix, StudioPlacementMath.axisRotation(axis: 2, degrees: 45))
    }

    // MARK: Move, centre, drop

    func testMovesDropFloatingObjectsButKeepSinkingOnes() {
        let points = boxPoints(SIMD3(10, 10, 10))
        let start = context(local: points, pose: StudioPlacementPose(offset: SIMD3(50, 50, 5), rotation: .zero, scale: SIMD3(1, 1, 1)))
        // Typing Z = 20 would float it: do_move drops it back.
        XCTAssertEqual(plan(start.moved(to: SIMD3(80, 50, 20))).pose.offset, SIMD3(80, 50, 5))
        // Typing Z = 2 sinks it by 3 mm: allowed.
        XCTAssertEqual(plan(start.moved(to: SIMD3(80, 50, 2))).pose.offset, SIMD3(80, 50, 2))
        // Never entirely below the plate (ensure_not_below_bed).
        XCTAssertEqual(plan(start.moved(to: SIMD3(80, 50, -20))).pose.offset.z, -5 + 0.05, accuracy: 1e-9)
    }

    func testCenterOnPlateMovesTheBoxCentreOnly() throws {
        // Object origin is not its box centre (box spans x 0…10 around offset).
        let points = boxPoints(SIMD3(10, 20, 30)).map { $0 + SIMD3(5, 0, 0) }
        let start = context(local: points, pose: StudioPlacementPose(offset: SIMD3(20, 30, 15), rotation: .zero, scale: SIMD3(1, 1, 1)))
        let plan = try XCTUnwrap(start.centered())
        let box = try XCTUnwrap(start.geometry?.worldBox(for: plan.pose))
        XCTAssertEqual(box.center.x, 165, accuracy: 1e-9)
        XCTAssertEqual(box.center.y, 160, accuracy: 1e-9)
        XCTAssertEqual(plan.pose.offset.z, 15, accuracy: 1e-9)
        XCTAssertNil(start.with(pose: plan.pose).centered(), "Already centred")
        // An object on no plate is brought back to the (active) plate.
        let offPlate = context(local: points, pose: StudioPlacementPose(offset: SIMD3(500, 30, 15), rotation: .zero, scale: SIMD3(1, 1, 1)))
        let back = try XCTUnwrap(offPlate.centered())
        XCTAssertEqual(try XCTUnwrap(offPlate.geometry?.worldBox(for: back.pose)).center.x, 165, accuracy: 1e-9)
        XCTAssertTrue(back.newIssues.isEmpty)
    }

    func testPlacementUsesTheObjectsPlateOrigin() throws {
        // Plate 2 of a two-column grid sits 363 mm to the right in the world.
        let settings = ["printable_area": "0x0,330x0,330x320,0x320", "printable_height": "325"]
        let second = StudioPlacementBed(settings: settings, origin: SIMD2(363, 0), otherOrigins: [.zero])
        XCTAssertEqual(second.area, StudioPlacementRect(min: SIMD2(363, 0), max: SIMD2(693, 320)))
        let points = boxPoints(SIMD3(10, 10, 10))
        let onSecond = StudioPlacementContext(pose: StudioPlacementPose(offset: SIMD3(400, 50, 5), rotation: .zero, scale: SIMD3(1, 1, 1)),
                                              geometry: StudioPlacementGeometry(localPoints: points), bed: second)
        XCTAssertEqual(onSecond.issues, [])
        let centred = try XCTUnwrap(onSecond.centered())
        XCTAssertEqual(centred.pose.offset.x, 363 + 165, accuracy: 1e-9)
        XCTAssertEqual(centred.pose.offset.y, 160, accuracy: 1e-9)
        let fitted = try XCTUnwrap(onSecond.fittedToPlate())
        XCTAssertEqual(fitted.pose.offset.x, 363 + 165, accuracy: 1e-9, "Fit centres on the object's own plate")
        XCTAssertTrue(fitted.issues.isEmpty)
        // Moving wholly onto plate 1 isn't "off the plate"; between plates is.
        XCTAssertEqual(plan(onSecond.moved(to: SIMD3(100, 50, 5))).newIssues, [])
        XCTAssertEqual(plan(onSecond.moved(to: SIMD3(346, 50, 5))).newIssues, [.offPlate])
        XCTAssertEqual(plan(onSecond.moved(to: SIMD3(360, 50, 5))).newIssues, [.clash])
    }

    func testDropToBedLiftsOrLowers() throws {
        let points = boxPoints(SIMD3(10, 10, 10))
        let sinking = context(local: points, pose: StudioPlacementPose(offset: SIMD3(50, 50, 2), rotation: .zero, scale: SIMD3(1, 1, 1)))
        XCTAssertEqual(try XCTUnwrap(sinking.droppedToBed()).pose.offset.z, 5, accuracy: 1e-12)
        let resting = context(local: points, pose: StudioPlacementPose(offset: SIMD3(50, 50, 5), rotation: .zero, scale: SIMD3(1, 1, 1)))
        XCTAssertNil(resting.droppedToBed())
    }

    // MARK: Scale to fit plate

    func testScaleToFitUsesTheRightHeadAreaAndShorterHeight() throws {
        // 10 × 20 × 30 at 200 %: fit resets to 100 % then scales uniformly.
        let start = context(local: boxPoints(SIMD3(10, 20, 30)), pose: StudioPlacementPose(
            offset: SIMD3(50, 50, 30), rotation: .zero, scale: SIMD3(2, 2, 2)), extruders: [1])
        let plan = try XCTUnwrap(start.fittedToPlate())
        let expected = min(305 / 10.02, 320 / 20.02, 320 / 30.0)
        assertEqual(plan.pose.scale, SIMD3(repeating: expected), accuracy: 1e-9)
        let box = try XCTUnwrap(start.geometry?.worldBox(for: plan.pose))
        XCTAssertEqual(box.center.x, (25 + 330) / 2, accuracy: 1e-9, "Right head reaches 25…330")
        XCTAssertEqual(box.center.y, 160, accuracy: 1e-9)
        XCTAssertEqual(box.min.z, 0, accuracy: 1e-9)
        XCTAssertEqual(box.max.z, 320, accuracy: 1e-6, "Shorter head (left, 320 mm) limits the height")
        XCTAssertTrue(plan.newIssues.isEmpty)
    }

    func testScaleToFitPlacementForLeftAndBothHeads() throws {
        let points = boxPoints(SIMD3(40, 10, 10))
        let pose = StudioPlacementPose(offset: SIMD3(50, 50, 5), rotation: .zero, scale: SIMD3(1, 1, 1))
        let left = try XCTUnwrap(context(local: points, pose: pose, extruders: [0]).fittedToPlate())
        let leftBox = try XCTUnwrap(StudioPlacementGeometry(localPoints: points).worldBox(for: left.pose))
        XCTAssertEqual(leftBox.center.x, 162.5, accuracy: 1e-9, "Left head reaches 0…325")
        XCTAssertEqual(left.pose.scale.x, 325 / 40.02, accuracy: 1e-9)
        let both = try XCTUnwrap(context(local: points, pose: pose, extruders: [0, 1]).fittedToPlate())
        XCTAssertEqual(both.pose.scale.x, 300 / 40.02, accuracy: 1e-9, "Both heads: only 25…325 is shared")
        XCTAssertTrue(both.issues.isEmpty)
    }

    // MARK: Plate checks

    func testPlateIssuesMatchBambuWarnings() {
        func box(_ min: SIMD3<Double>, _ max: SIMD3<Double>) -> StudioPlacementBox { StudioPlacementBox(min: min, max: max) }
        XCTAssertEqual(h2c.issues(for: box(SIMD3(100, 100, 0), SIMD3(120, 120, 20)), extruders: [0, 1]), [])
        XCTAssertEqual(h2c.issues(for: box(SIMD3(320, 100, 0), SIMD3(340, 120, 20)), extruders: [1]), [.clash])
        XCTAssertEqual(h2c.issues(for: box(SIMD3(400, 100, 0), SIMD3(420, 120, 20)), extruders: [1]), [.offPlate])
        XCTAssertEqual(h2c.issues(for: box(SIMD3(100, 100, 0), SIMD3(120, 120, 330)), extruders: [1]), [.clash])
        // Inside the plate but in the right-only strip with the left head.
        XCTAssertEqual(h2c.issues(for: box(SIMD3(310, 100, 0), SIMD3(328, 120, 20)), extruders: [0]), [.nozzleArea])
        XCTAssertEqual(h2c.issues(for: box(SIMD3(5, 100, 0), SIMD3(20, 120, 20)), extruders: [1]), [.nozzleArea])
        // 322 mm is fine for the right head (325) but not the left (320).
        XCTAssertEqual(h2c.issues(for: box(SIMD3(100, 100, 0), SIMD3(120, 120, 322)), extruders: [1]), [])
        XCTAssertEqual(h2c.issues(for: box(SIMD3(100, 100, 0), SIMD3(120, 120, 322)), extruders: [0]), [.nozzleArea])
        XCTAssertTrue(StudioPlacementIssue.clash.message.hasPrefix("An object is over the plate edge"))
    }

    func testBedParsingAndExtruderMapping() {
        XCTAssertEqual(h2c.area, StudioPlacementRect(min: SIMD2(0, 0), max: SIMD2(330, 320)))
        XCTAssertEqual(h2c.extruderAreas.count, 2)
        XCTAssertEqual(h2c.fitHeight, 320)
        let plain = StudioPlacementBed(settings: ["printable_area": "0x0,256x0,256x256,0x256"])
        XCTAssertEqual(plain.height, .infinity)
        XCTAssertEqual(plain.fitVolume(extruders: [0]).max.x, 256)
        XCTAssertEqual(StudioPlacementBed.extruders(filaments: [1, 3], filamentMap: [1, 2, 2]), [0, 1])
        XCTAssertEqual(StudioPlacementBed.extruders(filaments: [2], filamentMap: [1, 2]), [1])
    }

    func testMovingOffThePlateIsFlaggedNotSilent() {
        let start = context(local: boxPoints(SIMD3(10, 10, 10)), pose: StudioPlacementPose(
            offset: SIMD3(100, 100, 5), rotation: .zero, scale: SIMD3(1, 1, 1)))
        XCTAssertEqual(plan(start.moved(to: SIMD3(328, 100, 5))).newIssues, [.clash])
        XCTAssertEqual(plan(start.moved(to: SIMD3(600, 100, 5))).newIssues, [.offPlate])
        // Already over the edge: moving along it isn't a new problem.
        let over = context(local: boxPoints(SIMD3(10, 10, 10)), pose: plan(start.moved(to: SIMD3(328, 100, 5))).pose)
        XCTAssertEqual(over.issues, [.clash])
        XCTAssertEqual(plan(over.moved(to: SIMD3(328, 120, 5))).newIssues, [])
        // Folding typed values keeps the issues of what's on screen as the reference.
        XCTAssertEqual(plan(start.with(pose: over.pose).moved(to: SIMD3(328, 120, 5))).newIssues, [.clash])
    }

    // MARK: Typed values

    func testApplyingTypedPositionKeepsItExactly() {
        let start = context(local: boxPoints(SIMD3(10, 10, 10)), pose: StudioPlacementPose(
            offset: SIMD3(100, 100, 5), rotation: SIMD3(0, 0, 30), scale: SIMD3(1, 1, 1)))
        let draft = StudioPlacementDraftValues(offset: SIMD3(130, 100, 5), offsetEdited: [true, false, false],
                                               rotation: SIMD3(0, 0, 30), scale: SIMD3(1, 1, 1), translate: .zero)
        let result = plan(start.applying(draft))
        XCTAssertEqual(result.pose.offset, SIMD3(130, 100, 5))
        assertEqual(result.pose.rotation, SIMD3(0, 0, 30))
    }

    func testApplyingObjectFrameTranslationFollowsTheObjectAxes() {
        let start = context(local: boxPoints(SIMD3(10, 10, 10)), pose: StudioPlacementPose(
            offset: SIMD3(100, 100, 5), rotation: SIMD3(0, 0, 90), scale: SIMD3(1, 1, 1)))
        let draft = StudioPlacementDraftValues(offset: SIMD3(100, 100, 5), offsetEdited: [false, false, false],
                                               rotation: SIMD3(0, 0, 90), scale: SIMD3(1, 1, 1), translate: SIMD3(10, 0, 0))
        assertEqual(plan(start.applying(draft)).pose.offset, SIMD3(100, 110, 5), accuracy: 1e-9)
    }

    func testApplyingScaleKeepsCentreAndRestsOnPlate() throws {
        let start = context(local: boxPoints(SIMD3(10, 10, 10)), pose: StudioPlacementPose(
            offset: SIMD3(100, 100, 5), rotation: .zero, scale: SIMD3(1, 1, 1)))
        let draft = StudioPlacementDraftValues(offset: SIMD3(100, 100, 5), offsetEdited: [false, false, false],
                                               rotation: .zero, scale: SIMD3(2, 2, 2), translate: .zero)
        let box = try XCTUnwrap(start.geometry?.worldBox(for: plan(start.applying(draft)).pose))
        XCTAssertEqual(box.center.x, 100, accuracy: 1e-9)
        XCTAssertEqual(box.min.z, 0, accuracy: 1e-9)
        XCTAssertEqual(box.size.z, 20, accuracy: 1e-9)
    }

    // MARK: Lay on face

    func testHullOfABoxHasSixRankedFaces() throws {
        // Box corners plus interior and on-face points the hull must ignore.
        var points = boxPoints(SIMD3(10, 20, 30))
        points += [SIMD3(0, 0, 0), SIMD3(1, 2, 3), SIMD3(5, 0, 0), SIMD3(0, 10, 4), SIMD3(-2, -10, 7)]
        let analysis = StudioPlacementAnalysis.compute(key: "box", worldPoints: points, pose: .identity, sampled: false)
        XCTAssertTrue(analysis.hullAvailable)
        XCTAssertEqual(analysis.faces.map { ($0.area * 100).rounded() / 100 }, [600, 600, 300, 300, 200, 200])
        // Largest are the ±X faces; ties ordered the same way every time.
        assertEqual(analysis.faces[0].normal, SIMD3(-1, 0, 0))
        assertEqual(analysis.faces[1].normal, SIMD3(1, 0, 0))
        XCTAssertEqual(analysis.geometry.localPoints.count, 8, "Bounds keep only hull vertices")
    }

    func testHullContainsEveryPoint() throws {
        var generator = SystemRandomNumberGenerator()
        let points = (0..<400).map { _ in
            SIMD3(Double.random(in: -20...20, using: &generator), Double.random(in: -10...10, using: &generator),
                  Double.random(in: 0...15, using: &generator))
        }
        let hull = try XCTUnwrap(StudioPlacementHull.build(points))
        for (index, triangle) in hull.triangles.enumerated() {
            let normal = hull.normals[index], anchor = hull.vertices[triangle[0]]
            for point in points { XCTAssertLessThanOrEqual(simd_dot(normal, point - anchor), 1e-4) }
            XCTAssertTrue((0..<3).allSatisfy { hull.neighbors[index][$0] >= 0 }, "Closed surface")
        }
        // Euler characteristic of a closed convex surface: V − E + F = 2.
        XCTAssertEqual(hull.vertices.count - hull.triangles.count * 3 / 2 + hull.triangles.count, 2)
        XCTAssertNil(StudioPlacementHull.build([SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(1, 1, 0)]),
                     "Flat input has no volume")
    }

    func testFlattenFindsTheFaceSpanningATablesLegs() {
        // A 40 × 40 top on four 2 × 2 legs: the hull's bottom spans the leg tips
        // although no mesh triangle lies there (Bambu's Convex hull mode).
        var points: [SIMD3<Double>] = []
        for corner in [SIMD2<Double>(-20, -20), SIMD2(18, -20), SIMD2(-20, 18), SIMD2(18, 18)] {
            for dx in [0.0, 2] { for dy in [0.0, 2] { for z in [0.0, 20] {
                points.append(SIMD3(corner.x + dx, corner.y + dy, z))
            } } }
        }
        points += boxPoints(SIMD3(40, 40, 2)).map { $0 + SIMD3(0, 0, 21) }
        let analysis = StudioPlacementAnalysis.compute(key: "table", worldPoints: points, pose: .identity, sampled: false)
        let bottom = analysis.faces.first { simd_dot($0.normal, SIMD3(0, 0, -1)) > 0.9999 }
        XCTAssertEqual(bottom?.area ?? 0, 1600, accuracy: 1e-6)
        XCTAssertEqual(analysis.faces.first?.area ?? 0, 1600, accuracy: 1e-6)
    }

    func testFlattenDropsTinyAndSliverFaces() {
        // A 10 mm cube with one corner cut 0.5 mm deep: the cut is a lone triangle
        // with sides under 1 mm, so Bambu discards it; the six big faces stay.
        let s = 5.0, cut = 0.5
        var points = boxPoints(SIMD3(10, 10, 10)).filter { $0 != SIMD3(s, s, s) }
        points += [SIMD3(s - cut, s, s), SIMD3(s, s - cut, s), SIMD3(s, s, s - cut)]
        let analysis = StudioPlacementAnalysis.compute(key: "chamfer", worldPoints: points, pose: .identity, sampled: false)
        XCTAssertEqual(analysis.faces.count, 6)
        XCTAssertTrue(analysis.faces.allSatisfy { $0.area > 99 })
    }

    func testFlattenKeepsAtMostThirtySmallPlanesAndTheWarningWhenNoneSurvive() {
        let large = [Double](repeating: 50, count: 40)
        XCTAssertEqual(StudioPlacementFlatten.keepCount(sortedAreas: large), 40)
        XCTAssertEqual(StudioPlacementFlatten.keepCount(sortedAreas: large + [4]), 30)
        XCTAssertEqual(StudioPlacementFlatten.keepCount(sortedAreas: [20, 4, 3]), 3)
        XCTAssertEqual(StudioPlacementFlatten.keepCount(sortedAreas: [Double](repeating: 9, count: 300)), 254)
        // A tiny 0.5 mm tetrahedron: every face is under 1 mm².
        let tiny = [SIMD3<Double>(0, 0, 0), SIMD3(0.5, 0, 0), SIMD3(0, 0.5, 0), SIMD3(0, 0, 0.5)]
        let analysis = StudioPlacementAnalysis.compute(key: "tiny", worldPoints: tiny, pose: .identity, sampled: false)
        XCTAssertTrue(analysis.hullAvailable)
        XCTAssertTrue(analysis.faces.isEmpty, "The panel shows: " + StudioPlacementFlatten.tooSmallWarning)
    }

    func testLayOnFaceRestsThatFaceOnThePlateAndCycles() throws {
        // A square pyramid (base 20 × 20, height 10) lying on its side.
        let local = [SIMD3<Double>(-10, -10, 0), SIMD3(10, -10, 0), SIMD3(10, 10, 0), SIMD3(-10, 10, 0), SIMD3(0, 0, 10)]
        let pose = StudioPlacementPose(offset: SIMD3(150, 150, 10), rotation: SIMD3(90, 0, 0), scale: SIMD3(1, 1, 1))
        let world = local.map(pose.world)
        let analysis = StudioPlacementAnalysis.compute(key: "pyramid", worldPoints: world, pose: pose, sampled: false)
        XCTAssertEqual(analysis.faces.count, 5)
        XCTAssertEqual(analysis.faces[0].area, 400, accuracy: 1e-9)
        XCTAssertEqual(analysis.faces[1].area, 0.5 * 20 * (200.0).squareRoot(), accuracy: 1e-9)
        // In the object frame the base faces −Z whatever the current rotation.
        assertEqual(analysis.faces[0].normal, SIMD3(0, 0, -1))

        var current = StudioPlacementContext(pose: pose, geometry: analysis.geometry, bed: h2c, extruders: [1])
        let startBox = try XCTUnwrap(current.box)
        XCTAssertNotEqual(current.restingFace(in: analysis.faces), 0)
        let largest = plan(current.laidOnFace(analysis.faces[0]))
        let box = try XCTUnwrap(analysis.geometry.worldBox(for: largest.pose))
        XCTAssertEqual(box.min.z, 0, accuracy: 1e-9)
        XCTAssertEqual(box.size.z, 10, accuracy: 1e-9)
        XCTAssertEqual(box.center.x, startBox.center.x, accuracy: 1e-9, "Footprint stays where it was")
        current = current.with(pose: largest.pose)
        XCTAssertEqual(current.restingFace(in: analysis.faces), 0)

        // "Next face" visits every candidate once and comes back.
        var visited: [Int] = []
        for _ in 0..<analysis.faces.count {
            let next = ((current.restingFace(in: analysis.faces) ?? -1) + 1) % analysis.faces.count
            let result = plan(current.laidOnFace(analysis.faces[next]))
            current = current.with(pose: result.pose)
            XCTAssertEqual(current.restingFace(in: analysis.faces), next)
            XCTAssertEqual(try XCTUnwrap(current.box).min.z, 0, accuracy: 1e-9)
            visited.append(next)
        }
        XCTAssertEqual(visited, [1, 2, 3, 4, 0])
    }

    func testFaceRankingIsTheSameInAnyOrientation() {
        let local = boxPoints(SIMD3(10, 10, 10))
        func ranking(_ rotation: SIMD3<Double>) -> [SIMD3<Double>] {
            let pose = StudioPlacementPose(offset: SIMD3(100, 100, 50), rotation: rotation, scale: SIMD3(1, 1, 1))
            return StudioPlacementAnalysis.compute(key: "cube", worldPoints: local.map(pose.world), pose: pose, sampled: false)
                .faces.map(\.normal)
        }
        let reference = ranking(.zero)
        XCTAssertEqual(reference.count, 6)
        for rotation in [SIMD3<Double>(90, 0, 0), SIMD3(0, 0, 37), SIMD3(15, 25, 35)] {
            let other = ranking(rotation)
            XCTAssertEqual(other.count, 6)
            for (a, b) in zip(reference, other) { assertEqual(a, b, accuracy: 1e-5) }
        }
    }

    func testGeometryReadsOnlyModelPartsOfTheInstance() {
        func triangle(_ z: Float) -> [Float] { [0, 0, z, 0, 0, 1, 1, 0, z, 0, 0, 1, 0, 1, z, 0, 0, 1] }
        let meshes = [
            SceneMesh(id: "a", objectID: "o", instanceID: "i", vertices: triangle(0) + triangle(0), colorIndex: 0),
            SceneMesh(id: "b", objectID: "o", instanceID: "i", vertices: triangle(5), colorIndex: 0, volumeType: 2),
            SceneMesh(id: "c", objectID: "o", instanceID: "j", vertices: triangle(9), colorIndex: 0)
        ]
        let buffers = StudioPlacementGeometry.buffers(meshes: meshes, objectID: "o", instanceID: "i")
        XCTAssertEqual(buffers.count, 1, "Modifiers and other instances don't count")
        XCTAssertEqual(StudioPlacementGeometry.worldPoints(buffers).count, 3, "Repeated vertices are merged")
    }

    // MARK: Review fixes

    /// Triangle soup of an axis-aligned box (outward winding), optionally
    /// pushed through a linear map, in the snapshot's 6-floats-per-vertex layout.
    private func boxBuffer(_ size: SIMD3<Double>, transform: simd_double3x3 = matrix_identity_double3x3,
                           offset: SIMD3<Double> = .zero) -> [Float] {
        let h = size / 2
        let corners = (0..<8).map { i in SIMD3(i & 1 == 0 ? -h.x : h.x, i & 2 == 0 ? -h.y : h.y, i & 4 == 0 ? -h.z : h.z) }
        // Outward-facing quads (counter-clockwise seen from outside).
        let quads = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]
        var buffer: [Float] = []
        for quad in quads {
            for triangle in [[quad[0], quad[1], quad[2]], [quad[0], quad[2], quad[3]]] {
                for corner in triangle {
                    let p = transform * corners[corner] + offset
                    buffer += [Float(p.x), Float(p.y), Float(p.z), 0, 0, 1]
                }
            }
        }
        return buffer
    }

    func testOffPlateConsentNeverSaysItIsSafe() {
        XCTAssertEqual(StudioPlacementIssue.offPlate.message, "This object is outside the plate. Slicing will refuse or skip it.")
        XCTAssertFalse(StudioPlacementIssue.offPlate.message.contains("won't be printed"))
    }

    func testPlacementIsBlockedUntilMeasured() {
        let unmeasured = StudioPlacementContext(pose: StudioPlacementPose(offset: SIMD3(100, 100, 1), rotation: .zero, scale: SIMD3(1, 1, 1)),
                                                geometry: nil, bed: h2c)
        XCTAssertEqual(unmeasured.blocked, .unmeasured)
        XCTAssertNil(unmeasured.rotated(axis: 0, degrees: 90, frame: .world), "No turn without the plate rules")
        XCTAssertNil(unmeasured.rotationReset())
        XCTAssertNil(unmeasured.moved(to: SIMD3(120, 100, 1)))
        XCTAssertNil(unmeasured.centered())
        XCTAssertNil(unmeasured.fittedToPlate())
        let draft = StudioPlacementDraftValues(offset: SIMD3(100, 100, 1), offsetEdited: [false, false, false],
                                               rotation: SIMD3(90, 0, 0), scale: SIMD3(1, 1, 1), translate: .zero)
        XCTAssertNil(unmeasured.applying(draft))
    }

    func testMirroredMeshIsDetectedAndBlocksPlacement() throws {
        let plain = boxBuffer(SIMD3(10, 20, 30), offset: SIMD3(100, 100, 15))
        XCTAssertEqual(StudioPlacementGeometry.handedness([plain]), false)
        let mirror = simd_double3x3(diagonal: SIMD3(-1, 1, 1))
        let mirrored = boxBuffer(SIMD3(10, 20, 30), transform: StudioPlacementMath.axisRotation(axis: 2, degrees: 30) * mirror,
                                 offset: SIMD3(100, 100, 15))
        XCTAssertEqual(StudioPlacementGeometry.handedness([mirrored]), true)
        XCTAssertNil(StudioPlacementGeometry.handedness([Array(plain.prefix(18))]), "A lone triangle can't tell")

        // The engine reports nonsense rotation / scale for this instance, so placement stays off.
        let reported = StudioPlacementPose(offset: SIMD3(100, 100, 15), rotation: .zero, scale: SIMD3(0.866, 0.866, 1))
        let geometry = try XCTUnwrap(StudioPlacementGeometry.make(
            meshes: [SceneMesh(id: "m", objectID: "o", instanceID: "i", vertices: mirrored, colorIndex: 0)],
            objectID: "o", instanceID: "i", pose: reported, sampled: false))
        let context = StudioPlacementContext(pose: reported, geometry: geometry, bed: h2c)
        XCTAssertEqual(context.blocked, .mirrored)
        XCTAssertNil(context.moved(to: SIMD3(120, 100, 15)))
        XCTAssertNil(context.rotated(axis: 2, degrees: 90, frame: .world))
        XCTAssertNil(context.centered())
    }

    func testPoseFromTheInstanceMatrixKeepsMirrorThroughEveryAction() throws {
        let rotation = StudioPlacementMath.axisRotation(axis: 2, degrees: 30)
        let linear = rotation * simd_double3x3(diagonal: SIMD3(2, 1, 1)) * simd_double3x3(diagonal: SIMD3(-1, 1, 1))
        let rows = (0..<3).flatMap { row in (0..<3).map { column in linear[column][row] } }
        let pose = try XCTUnwrap(StudioPlacementPose(offset: SIMD3(100, 100, 15), linear: rows, mirror: SIMD3(-1, 1, 1)))
        assertEqual(pose.rotation, SIMD3(0, 0, 30), accuracy: 1e-9)
        assertEqual(pose.scale, SIMD3(2, 1, 1), accuracy: 1e-12)
        XCTAssertTrue(pose.isMirrored && pose.fromMatrix)
        XCTAssertTrue(StudioPlacementMath.isApproximatelyEqual(pose.linear, linear, tolerance: 1e-12))
        let point = SIMD3<Double>(3, -4, 5)
        assertEqual(pose.local(pose.world(point)), point, accuracy: 1e-12)
        XCTAssertNil(StudioPlacementPose(offset: .zero, linear: [1, 0.5, 0, 0, 1, 0, 0, 0, 1], mirror: SIMD3(1, 1, 1)), "Skewed")

        let mirrored = boxBuffer(SIMD3(10, 20, 30), transform: linear, offset: SIMD3(100, 100, 15))
        let geometry = try XCTUnwrap(StudioPlacementGeometry.make(
            meshes: [SceneMesh(id: "m", objectID: "o", instanceID: "i", vertices: mirrored, colorIndex: 0)],
            objectID: "o", instanceID: "i", pose: pose, sampled: false))
        XCTAssertEqual(geometry.leftHanded, true)
        assertEqual(try XCTUnwrap(geometry.unscaledLocalSize), SIMD3(10, 20, 30), accuracy: 1e-4)
        let context = StudioPlacementContext(pose: pose, geometry: geometry, bed: h2c)
        XCTAssertNil(context.blocked, "An exact pose may be edited even when mirrored")
        for result in [plan(context.moved(to: SIMD3(150, 120, 15))), plan(context.rotated(axis: 0, degrees: 90, frame: .world)),
                       plan(context.centered()), plan(context.scaled(to: SIMD3(1, 1, 1)))] {
            XCTAssertEqual(result.pose.mirror, SIMD3(-1, 1, 1), "Mirror is kept")
            XCTAssertEqual(try XCTUnwrap(geometry.worldBox(for: result.pose)).min.z, 0, accuracy: 1e-4)
        }
        // The object bar's X, Y, rotation and scale stay editable after Mirror.
        XCTAssertFalse(StudioObjectBar.blocksEdits(leftHanded: true, pose: pose), "Mirror keeps the bar's fields editable")
        let reported = StudioPlacementPose(offset: SIMD3(100, 100, 15), rotation: .zero, scale: SIMD3(1, 1, 1))
        XCTAssertTrue(StudioObjectBar.blocksEdits(leftHanded: true, pose: reported), "Only without the engine's matrix")
        XCTAssertFalse(StudioObjectBar.blocksEdits(leftHanded: false, pose: reported))
    }

    func testSimplifiedMeshKeepsASafetyMargin() throws {
        let points = boxPoints(SIMD3(10, 20, 30))
        let pose = StudioPlacementPose(offset: SIMD3(50, 50, 15), rotation: .zero, scale: SIMD3(1, 1, 1))
        let exact = StudioPlacementContext(pose: pose, geometry: StudioPlacementGeometry(localPoints: points), bed: h2c, extruders: [1])
        let sampled = StudioPlacementContext(pose: pose, geometry: StudioPlacementGeometry(localPoints: points, sampled: true),
                                             bed: h2c, extruders: [1])
        XCTAssertEqual(sampled.samplingRatio, 0.02)
        let exactFit = try XCTUnwrap(exact.fittedToPlate()), sampledFit = try XCTUnwrap(sampled.fittedToPlate())
        XCTAssertLessThan(sampledFit.pose.scale.x, exactFit.pose.scale.x * 0.98, "Smaller, so the real surface still fits")
        XCTAssertTrue(sampledFit.approximate)
        XCTAssertFalse(exactFit.approximate)
        // The checks see a padded box (2 % of 30 mm + 0.1 mm = 0.7 mm a side):
        // 0.5 mm from the edge is too close for a simplified part.
        XCTAssertEqual(plan(exact.moved(to: SIMD3(324.5, 100, 15))).newIssues, [])
        XCTAssertEqual(plan(sampled.moved(to: SIMD3(324.5, 100, 15))).newIssues, [.clash])

        // With the engine's exact bounds known, a pure move is exact again.
        var known = sampled
        known.reportedBounds = StudioPlacementBox(min: SIMD3(45, 40, 0), max: SIMD3(55, 60, 30))
        let moved = plan(known.moved(to: SIMD3(324.5, 100, 15)))
        XCTAssertEqual(moved.newIssues, [])
        XCTAssertFalse(moved.approximate)
        XCTAssertEqual(known.samplingRatio, 0.005, accuracy: 1e-12, "Measured box matches the exact one")
    }

    func testPaintedColoursCountWhenUnknown() {
        // Base filament 1 on the left head; filaments 2 and 3 on the right one may be painted on.
        XCTAssertEqual(StudioPlacementBed.extruders(filaments: [1], paintedFilaments: nil, projectFilamentCount: 3, filamentMap: [1, 2, 2]), [0, 1])
        XCTAssertEqual(StudioPlacementBed.extruders(filaments: [1], paintedFilaments: [], projectFilamentCount: 3, filamentMap: [1, 2, 2]), [0])
        XCTAssertEqual(StudioPlacementBed.extruders(filaments: [1], paintedFilaments: [3], projectFilamentCount: 3, filamentMap: [1, 2, 2]), [0, 1])
        XCTAssertEqual(StudioPlacementBed.extruders(filaments: [1], paintedFilaments: nil, projectFilamentCount: 2, filamentMap: [1, 1]), [0],
                       "One head for the whole project: nothing to be conservative about")
    }

    func testInstancePlateIsFoundByInstanceNotObject() {
        var layout = StudioPlateLayout()
        layout.plates = [
            StudioPlate(index: 0, origin: .zero, members: [StudioPlate.Member(objectID: "o", instanceID: "second")]),
            StudioPlate(index: 1, origin: SIMD2(363, 0), members: [StudioPlate.Member(objectID: "o", instanceID: "first")])
        ]
        XCTAssertEqual(layout.placementPlate(objectID: "o", instanceID: "first")?.index, 1)
        XCTAssertEqual(layout.placementPlate(objectID: "o", instanceID: "second")?.index, 0)
        XCTAssertNil(layout.placementPlate(objectID: "o", instanceID: "missing"))
        XCTAssertEqual(layout.plate(containing: "o")?.index, 0, "The object-only lookup would pick another instance's plate")
    }
}
