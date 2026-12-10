import XCTest
import simd
@testable import Studio

final class StudioViewportNavigationTests: XCTestCase {
    func testClusteredObjectTagsKeepEveryNameInsideViewportWithoutOverlap() {
        let area = CGRect(x: 300,y: 100,width: 700,height: 500)
        var layout = StudioObjectLabelLayout(area: area,obstacles: [])
        let frames = (0..<5).map { index in
            layout.place(center: CGPoint(x: CGFloat(600 + index * 3),y: 350),size: CGSize(width: 180,height: 22))
        }
        XCTAssertEqual(frames.count,5)
        for (index,frame) in frames.enumerated() {
            XCTAssertTrue(area.contains(frame))
            for other in frames.dropFirst(index + 1) { XCTAssertFalse(frame.intersects(other)) }
        }
        XCTAssertEqual(frames[0],CGRect(x: 510,y: 339,width: 180,height: 22),"An unblocked anchor does not move")
    }

    func testObjectTagLayoutAvoidsHandlesAndClippingAndIsRepeatable() {
        let area = CGRect(x: 300,y: 100,width: 700,height: 500)
        let knobs = [CGRect(x: 300,y: 100,width: 70,height: 70),CGRect(x: 900,y: 520,width: 70,height: 70)]
        func render() -> [CGRect] {
            var layout = StudioObjectLabelLayout(area: area,obstacles: knobs)
            return [CGPoint(x: 290,y: 105),CGPoint(x: 990,y: 585),CGPoint(x: 990,y: 585)].map {
                layout.place(center: $0,size: CGSize(width: 160,height: 22))
            }
        }
        let frames = render()
        XCTAssertEqual(frames,render(),"Same ordered identities and inputs produce identical placement")
        for frame in frames {
            XCTAssertTrue(area.contains(frame))
            for knob in knobs { XCTAssertFalse(frame.intersects(knob)) }
        }
        XCTAssertFalse(frames[1].intersects(frames[2]))
    }

    func testCrowdedObjectTagsHaveBoundedWorkWithoutDroppingNames() {
        let area = CGRect(x: 0,y: 0,width: 220,height: 100)
        var layout = StudioObjectLabelLayout(area: area,obstacles: [])
        var count = 0
        for _ in 0..<5000 {
            let frame = layout.place(center: CGPoint(x: 110,y: 50),size: CGSize(width: 200,height: 22))
            XCTAssertTrue(area.contains(frame)); count += 1
        }
        XCTAssertEqual(count,5000,"Capacity exhaustion keeps names; it does not silently cull objects")
        XCTAssertLessThanOrEqual(layout.candidateChecks,5000 * 9,"Search budget depends on screen lanes, never earlier object count")
    }

    // MARK: Pinch filter

    func testTrackpadTuningIsNearlyOneToOneWithoutLag() {
        let pad = StudioPinchTuning.indirect
        XCTAssertGreaterThanOrEqual(pad.exponent, 0.9)
        XCTAssertLessThanOrEqual(pad.exponent, 1)
        XCTAssertEqual(pad.smoothing, 1, "Each event applies at once")
        XCTAssertEqual(pad.deadZone, 0.01, accuracy: 1e-12)
        XCTAssertEqual(pad.perEventLimit ?? 0, 0.35, accuracy: 1e-12, "Only a sanity cap")
        XCTAssertEqual(StudioPinchZoomFilter.damped(1.7, exponent: StudioPinchTuning.direct.exponent), 1.7, accuracy: 1e-9)
        XCTAssertEqual(StudioPinchZoomFilter.damped(1, exponent: pad.exponent), 1, accuracy: 1e-12)
    }

    func testPerEventClampIsSymmetricAndOptional() {
        XCTAssertEqual(StudioPinchZoomFilter.clamped(1.5, limit: 0.08), 1.08, accuracy: 1e-9)
        XCTAssertEqual(StudioPinchZoomFilter.clamped(0.5, limit: 0.08), 1 / 1.08, accuracy: 1e-9)
        XCTAssertEqual(StudioPinchZoomFilter.clamped(1.05, limit: 0.08), 1.05, accuracy: 1e-9)
        XCTAssertEqual(StudioPinchZoomFilter.clamped(3, limit: nil), 3, accuracy: 1e-9)
    }

    func testDeadZoneHoldsTheCameraUntilScaleMovesOnePercent() {
        XCTAssertTrue(StudioPinchZoomFilter.insideDeadZone(1.02, deadZone: 0.03))
        XCTAssertTrue(StudioPinchZoomFilter.insideDeadZone(1 / 1.02, deadZone: 0.03))
        XCTAssertFalse(StudioPinchZoomFilter.insideDeadZone(1.04, deadZone: 0.03))
        XCTAssertFalse(StudioPinchZoomFilter.insideDeadZone(0.96, deadZone: 0.03))

        // A finger pinch answers after 1 %: a slow pinch used to wait for 3 %.
        XCTAssertEqual(StudioPinchTuning.direct.deadZone, 0.01)
        var filter = StudioPinchZoomFilter(source: .direct)
        for scale in [1.0, 1.004, 0.996, 1.008, 0.992] {
            XCTAssertEqual(filter.distanceFactor(forCumulativeScale: scale), 1)
            XCTAssertFalse(filter.engaged)
        }
        // Crossing the edge starts from the edge, not from 1: no jump.
        let factor = filter.distanceFactor(forCumulativeScale: 1.05)
        XCTAssertTrue(filter.engaged)
        XCTAssertEqual(Double(factor), 1.01 / 1.05, accuracy: 1e-5)
        // Once engaged, going back near 1 zooms back out (no second dead zone).
        XCTAssertLessThan(Double(filter.distanceFactor(forCumulativeScale: 1.07)), 1)
        XCTAssertGreaterThan(Double(filter.distanceFactor(forCumulativeScale: 1.0)), 1)
    }

    func testDirectPinchFollowsFingersOneToOneAfterDeadZone() {
        var filter = StudioPinchZoomFilter(source: .direct)
        var total: Double = 1
        for scale in (0...20).map({ 1 + Double($0) * 0.05 }) {
            total *= Double(filter.distanceFactor(forCumulativeScale: scale))
        }
        // Everything past the dead-zone edge is applied: distance shrinks by 1.01 / 2.
        XCTAssertEqual(total, 1.01 / 2.0, accuracy: 1e-4)
    }

    func testTrackpadPinchFollowsTheGestureAtOnce() {
        var filter = StudioPinchZoomFilter(source: .indirect)
        // Inside the 1 % dead zone nothing moves.
        XCTAssertEqual(filter.distanceFactor(forCumulativeScale: 1.005), 1)
        XCTAssertFalse(filter.engaged)
        // A pinch to 1.5× zooms about 1.5^0.95 in total, applied as it happens.
        var total: Double = 1
        for scale in (0...50).map({ 1 + Double($0) * 0.01 }) { total *= Double(filter.distanceFactor(forCumulativeScale: scale)) }
        let expected = 1 / pow(1.5 / 1.01, StudioPinchTuning.indirect.exponent)
        XCTAssertEqual(total, expected, accuracy: 1e-3)
        // Nothing is left over for later events: no smoothing tail.
        XCTAssertEqual(filter.distanceFactor(forCumulativeScale: 1.5), 1, accuracy: 1e-6)
        // One wild event is held to the sanity cap.
        var wild = StudioPinchZoomFilter(source: .indirect)
        _ = wild.distanceFactor(forCumulativeScale: 1.02)
        XCTAssertGreaterThanOrEqual(Double(wild.distanceFactor(forCumulativeScale: 5)), 1 / 1.35 - 1e-6)
    }

    func testTrackpadDeadZoneIsOnePercent() {
        XCTAssertTrue(StudioPinchZoomFilter.insideDeadZone(1.009, deadZone: StudioPinchTuning.indirect.deadZone))
        XCTAssertFalse(StudioPinchZoomFilter.insideDeadZone(1.011, deadZone: StudioPinchTuning.indirect.deadZone))
        XCTAssertFalse(StudioPinchZoomFilter.insideDeadZone(0.989, deadZone: StudioPinchTuning.indirect.deadZone))
    }

    func testPinchFilterIgnoresInvalidScales() {
        var filter = StudioPinchZoomFilter(source: .indirect)
        XCTAssertEqual(filter.distanceFactor(forCumulativeScale: .nan), 1)
        XCTAssertEqual(filter.distanceFactor(forCumulativeScale: 0), 1)
        XCTAssertEqual(filter.distanceFactor(forCumulativeScale: -2), 1)
        XCTAssertFalse(filter.engaged)
    }

    // MARK: Pinch wins over scroll

    func testScrollAndPinchCoexistUntilPinchEngages() {
        var arbiter = StudioPinchScrollArbiter()
        arbiter.scrollBegan()
        arbiter.pinchBegan()
        XCTAssertTrue(arbiter.allowsScroll, "A pinch still inside its dead zone doesn't block scrolling")
        arbiter.pinchEngaged()
        XCTAssertFalse(arbiter.allowsScroll, "Pinch wins once it has started zooming")
        arbiter.pinchEnded()
        XCTAssertFalse(arbiter.allowsScroll, "The rest of the same scroll stays ignored")
        arbiter.scrollEnded()
        XCTAssertTrue(arbiter.allowsScroll, "A fresh scroll pans again")
    }

    func testScrollStartingDuringEngagedPinchIsIgnoredUntilPinchEnds() {
        var arbiter = StudioPinchScrollArbiter()
        arbiter.pinchBegan()
        arbiter.pinchEngaged()
        arbiter.scrollBegan()
        XCTAssertFalse(arbiter.allowsScroll)
        arbiter.scrollEnded()
        XCTAssertFalse(arbiter.allowsScroll, "Still pinching")
        arbiter.pinchEnded()
        XCTAssertTrue(arbiter.allowsScroll)
    }

    func testPinchThatNeverLeavesDeadZoneNeverBlocksScroll() {
        var arbiter = StudioPinchScrollArbiter()
        arbiter.scrollBegan()
        arbiter.pinchBegan()
        arbiter.pinchEnded()
        XCTAssertTrue(arbiter.allowsScroll)
        arbiter.pinchEngaged() // Late, after the pinch ended: ignored.
        XCTAssertTrue(arbiter.allowsScroll)
    }

    // MARK: Zoom to cursor

    /// The anchor keeps its screen spot when the eye-to-anchor direction is unchanged (the view direction never changes in a zoom).
    private func assertStaysUnderCursor(target: SIMD3<Float>, distance: Float, anchor: SIMD3<Float>, factor: Float,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let yaw: Float = -.pi / 3, pitch: Float = .pi / 4
        let before = StudioViewportNavigation.eye(target: target, distance: distance, yaw: yaw, pitch: pitch)
        let next = StudioViewportNavigation.zoomed(target: target, distance: distance, about: anchor, factor: factor)
        let after = StudioViewportNavigation.eye(target: next.target, distance: next.distance, yaw: yaw, pitch: pitch)
        let a = simd_normalize(anchor - before), b = simd_normalize(anchor - after)
        XCTAssertEqual(simd_length(a - b), 0, accuracy: 1e-5, "The point under the cursor stays there", file: file, line: line)
        XCTAssertEqual(next.distance, distance * factor, accuracy: 1e-3, file: file, line: line)
    }

    func testPointUnderTheCursorStaysUnderItWhenZoomingInAndOut() {
        let target = SIMD3<Float>(128, 128, 0)
        for anchor in [SIMD3<Float>(150, 140, 12), SIMD3<Float>(20, 240, 0), SIMD3<Float>(400, -80, 0)] {
            for factor: Float in [0.5, 0.9, 1.1, 2.5] {
                assertStaysUnderCursor(target: target, distance: 300, anchor: anchor, factor: factor)
            }
        }
        // Many small pinch steps about one anchor keep it put too.
        var state = (target: target, distance: Float(300))
        let anchor = SIMD3<Float>(60, 200, 5)
        let yaw: Float = -.pi / 3, pitch: Float = .pi / 4
        let start = simd_normalize(anchor - StudioViewportNavigation.eye(target: target, distance: 300, yaw: yaw, pitch: pitch))
        for _ in 0..<40 { state = StudioViewportNavigation.zoomed(target: state.target, distance: state.distance, about: anchor, factor: 0.97) }
        let end = simd_normalize(anchor - StudioViewportNavigation.eye(target: state.target, distance: state.distance, yaw: yaw, pitch: pitch))
        XCTAssertEqual(simd_length(start - end), 0, accuracy: 1e-4)
    }

    func testAnchorIsThePartUnderTheCursorThenThePlateThenTheRay() {
        let eye = SIMD3<Float>(128, -100, 200)
        let ray = simd_normalize(SIMD3<Float>(0, 1, -0.5))
        // A part hit wins, wherever it is (no pull toward the centre).
        let part = SIMD3<Float>(128, 50, 30)
        XCTAssertEqual(StudioViewportNavigation.cursorAnchor(eye: eye, ray: ray, surfaceHit: part, distance: 300), part)
        // Else the plate plane z = 0 on the same ray, even far from the plate.
        let plane = StudioViewportNavigation.cursorAnchor(eye: eye, ray: ray, surfaceHit: nil, distance: 300)!
        XCTAssertEqual(plane.z, 0, accuracy: 1e-3)
        XCTAssertEqual(simd_length(simd_normalize(plane - eye) - ray), 0, accuracy: 1e-5, "On the cursor's ray")
        // A ray at or above the horizon: a point on the ray at the current distance.
        let up = simd_normalize(SIMD3<Float>(0, 1, 0.2))
        let sky = StudioViewportNavigation.cursorAnchor(eye: eye, ray: up, surfaceHit: nil, distance: 300)!
        XCTAssertEqual(simd_length(sky - (eye + up * 300)), 0, accuracy: 1e-3)
        XCTAssertNil(StudioViewportNavigation.cursorAnchor(eye: SIMD3(.nan, 0, 0), ray: ray, surfaceHit: nil, distance: 300))
        XCTAssertNil(StudioViewportNavigation.cursorAnchor(eye: eye, ray: .zero, surfaceHit: nil, distance: 300))
    }

    func testPreviewAnchorIsWhereTheRayEntersThePrintedBounds() {
        let minimum = SIMD3<Float>(100, 100, 0), maximum = SIMD3<Float>(150, 150, 60)
        let eye = SIMD3<Float>(125, 0, 200)
        let ray = simd_normalize(SIMD3<Float>(0, 125, -170))
        let entry = StudioViewportNavigation.boxEntry(eye: eye, ray: ray, minimum: minimum, maximum: maximum)!
        XCTAssertEqual(entry.z, 60, accuracy: 1e-3, "Enters through the top face")
        XCTAssertEqual(simd_length(simd_normalize(entry - eye) - ray), 0, accuracy: 1e-5, "On the finger's ray")
        // In front of the plate-plane fallback, so the print under the fingers stays put.
        let plane = StudioViewportNavigation.cursorAnchor(eye: eye, ray: ray, surfaceHit: nil, distance: 300)!
        XCTAssertLessThan(simd_distance(eye, entry), simd_distance(eye, plane))
        // A miss, or an eye inside the bounds, falls back to the plate plane.
        XCTAssertNil(StudioViewportNavigation.boxEntry(eye: eye, ray: SIMD3(0, -1, 0), minimum: minimum, maximum: maximum))
        XCTAssertNil(StudioViewportNavigation.boxEntry(eye: SIMD3(125, 125, 30), ray: ray, minimum: minimum, maximum: maximum))
        XCTAssertNil(StudioViewportNavigation.boxEntry(eye: eye, ray: .zero, minimum: minimum, maximum: maximum))
    }

    // MARK: Zoom limits

    func testZoomLimitsLetASmallPartBeInspectedAndTheWholePlateSeen() {
        // A 10 mm part fitted on a 256 mm plate.
        let small = StudioZoomLimits(sceneRadius: 10, plateRadius: 181)
        XCTAssertEqual(small.minimum, StudioZoomLimits.closestFloor)
        XCTAssertGreaterThanOrEqual(small.maximum, 181 * 3.4, "Zooming out shows the plate (its fit distance)")
        // The whole plate fitted: you can still get close to a small part.
        let plate = StudioZoomLimits(sceneRadius: 181, plateRadius: 181)
        XCTAssertEqual(plate.minimum, StudioZoomLimits.closestCeiling)
        XCTAssertEqual(plate.maximum, 181 * StudioZoomLimits.farthestMultiple)
        // Garbage radii fall back to something usable.
        let fallback = StudioZoomLimits(sceneRadius: .nan, plateRadius: -1)
        XCTAssertTrue(fallback.minimum > 0 && fallback.maximum > fallback.minimum)
    }

    func testZoomClampHasNoJumpWhenAlreadyOutsideTheRange() {
        let limits = StudioZoomLimits(sceneRadius: 100, plateRadius: 100)
        XCTAssertEqual(limits.clamp(1, from: 50), limits.minimum)
        XCTAssertEqual(limits.clamp(5000, from: 50), limits.maximum)
        // Beyond the far limit: zooming out further is held, zooming in is free.
        let far = limits.maximum * 1.2
        XCTAssertEqual(limits.clamp(far * 1.1, from: far), far)
        XCTAssertEqual(limits.clamp(far * 0.9, from: far), far * 0.9)
    }

    // MARK: Framing

    func testFrameObjectCentresTheTargetAndFitsItsSphere() throws {
        let minimum = SIMD3<Float>(100, 100, 0), maximum = SIMD3<Float>(120, 110, 30)
        let fov = Float.pi / 4
        let framing = try XCTUnwrap(StudioViewportNavigation.frame(minimum: minimum, maximum: maximum, fieldOfView: fov, aspect: 1.5))
        XCTAssertEqual(framing.target, SIMD3(110, 105, 15))
        let radius = simd_length(maximum - minimum) / 2
        XCTAssertEqual(framing.distance, radius / sin(fov / 2) * 1.35, accuracy: 1e-3)
        // The bounding sphere fits within the vertical field of view.
        XCTAssertLessThan(asin(radius / framing.distance), fov / 2)
    }

    func testFrameUsesHorizontalFieldInNarrowViewsAndAMinimumRadius() throws {
        let fov = Float.pi / 4
        let narrow = try XCTUnwrap(StudioViewportNavigation.frame(minimum: .zero, maximum: SIMD3(20, 20, 20), fieldOfView: fov, aspect: 0.5))
        let wide = try XCTUnwrap(StudioViewportNavigation.frame(minimum: .zero, maximum: SIMD3(20, 20, 20), fieldOfView: fov, aspect: 1.5))
        XCTAssertGreaterThan(narrow.distance, wide.distance)
        let tiny = try XCTUnwrap(StudioViewportNavigation.frame(minimum: .zero, maximum: SIMD3(0.5, 0.5, 0.5), fieldOfView: fov, aspect: 1.5))
        XCTAssertEqual(tiny.distance, 5 / sin(fov / 2) * 1.35, accuracy: 1e-3)
        XCTAssertNil(StudioViewportNavigation.frame(minimum: SIMD3(1, 1, 1), maximum: .zero, fieldOfView: fov, aspect: 1))
    }

    // MARK: Camera transition

    func testCameraTransitionEasesAndFinishesExactly() {
        let transition = StudioCameraTransition(fromTarget: .zero, toTarget: SIMD3(10, 0, 0), fromDistance: 100, toDistance: 25, duration: 0.3)
        let start = transition.state(at: 0)
        XCTAssertEqual(start.target, .zero)
        XCTAssertEqual(start.distance, 100, accuracy: 1e-3)
        XCTAssertFalse(start.finished)
        let middle = transition.state(at: 0.15)
        XCTAssertGreaterThan(middle.target.x, 5, "Ease-out covers more than half the way by half time")
        XCTAssertLessThan(middle.distance, 100)
        XCTAssertGreaterThan(middle.distance, 25)
        let end = transition.state(at: 0.31)
        XCTAssertTrue(end.finished)
        XCTAssertEqual(end.target, SIMD3(10, 0, 0))
        XCTAssertEqual(end.distance, 25)
        XCTAssertEqual(StudioCameraTransition.ease(0), 0)
        XCTAssertEqual(StudioCameraTransition.ease(1), 1)
        XCTAssertEqual(StudioCameraTransition.ease(2), 1)
    }

    // MARK: Orbit and handles

    func testOrbitCrossesBothPolesAndReturnsAfterAFullTurn() {
        let yaw: Float = -0.9, start: Float = .pi / 4
        var pitch = start
        var visitedUnderside = false
        for _ in 0..<360 {
            let before = StudioViewportNavigation.orbitBasis(yaw: yaw, pitch: pitch)
            pitch = StudioViewportNavigation.orbitPitch(pitch, by: .pi / 180)
            let after = StudioViewportNavigation.orbitBasis(yaw: yaw, pitch: pitch)
            XCTAssertGreaterThan(simd_dot(before.up, after.up), 0.99)
            XCTAssertEqual(simd_dot(after.towardEye, after.right), 0, accuracy: 1e-6)
            if after.towardEye.z < -0.99 { visitedUnderside = true }
        }
        XCTAssertTrue(visitedUnderside)
        XCTAssertEqual(pitch, start, accuracy: 1e-4)
        XCTAssertEqual(StudioViewportNavigation.orbitPitch(0.03, by: -0.5), -0.47, accuracy: 1e-6)
        XCTAssertEqual(StudioViewportNavigation.orbitPitch(.nan, by: 0.1), .pi / 4)
    }

    @MainActor
    func testHandlesShowOnlyWhileTheObjectIsOnScreen() {
        let size = CGSize(width: 1000, height: 700), insets = StudioViewport.defaultChromeInsets
        XCTAssertTrue(StudioViewportPlacement.showsHandles(objectRect: CGRect(x: 400, y: 300, width: 80, height: 60), size: size, insets: insets))
        // Panned off to the left, or hidden under the top chrome: no floating handles.
        XCTAssertFalse(StudioViewportPlacement.showsHandles(objectRect: CGRect(x: -300, y: 300, width: 80, height: 60), size: size, insets: insets))
        XCTAssertFalse(StudioViewportPlacement.showsHandles(objectRect: CGRect(x: 400, y: 20, width: 80, height: 60), size: size, insets: insets))
        // Only a sliver on screen is not enough; a small object wholly on screen is.
        XCTAssertFalse(StudioViewportPlacement.showsHandles(objectRect: CGRect(x: -80, y: 300, width: 100, height: 60), size: size, insets: insets))
        XCTAssertTrue(StudioViewportPlacement.showsHandles(objectRect: CGRect(x: 500, y: 400, width: 4, height: 4), size: size, insets: insets))
    }
    /// Preview pinches anchor on the nearest visible bead under the fingers,
    /// skipping travel moves and hidden line types (preview_vertex's rules).
    func testPreviewZoomAnchorsOnNearestVisibleBead() {
        // 96-byte records: start, end, materialSlot, feature, info(width, _, isExtrusion, height), values.
        func record(_ a: SIMD3<Float>, _ b: SIMD3<Float>, role: Float = 1, extrusion: Float = 1) -> [SIMD4<Float>] {
            [SIMD4(a, 1), SIMD4(b, 1), SIMD4(0, role, 0, 0), .zero, SIMD4(0.4, 0, extrusion, 0.2), .zero]
        }
        let records = record([-5, 10, 0], [5, 10, 0], extrusion: 0)   // travel at y = 10: skipped
            + record([-5, 20, 0], [5, 20, 0], role: 3)                 // hidden role 3 at y = 20: skipped
            + record([-5, 30, 0], [5, 30, 0])                          // first visible bead at y = 30
            + record([-5, 40, 0], [5, 40, 0])
        let origin = SIMD3<Float>(0, 0, 0), direction = SIMD3<Float>(0, 1, 0)
        let distance = records.withUnsafeBytes { raw in
            StudioPreviewStreamRenderer.nearestBead(raw.baseAddress!, segments: 0..<4, hidden: SIMD4(1 << 3, 0, 0, 0),
                                                    origin: origin, direction: direction)
        }
        // Mean half-size of a 0.4 x 0.2 bead is 0.15 mm.
        XCTAssertEqual(try XCTUnwrap(distance), 29.85, accuracy: 0.001)
        let miss = records.withUnsafeBytes { raw in
            StudioPreviewStreamRenderer.nearestBead(raw.baseAddress!, segments: 0..<4, hidden: .zero,
                                                    origin: [0, 0, 5], direction: direction)
        }
        XCTAssertNil(miss)
    }
}

