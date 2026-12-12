import XCTest
import UIKit
import Metal
import simd
@testable import Studio

final class StudioPrepareFramingTests: XCTestCase {
    private func rotationTarget(_ id: String, offset: SIMD3<Double>, rotation: SIMD3<Double> = SIMD3(24, -31, 40)) -> StudioViewportRotationTarget {
        let points = [-4.0, 8.0].flatMap { x in [-7.0, 3.0].flatMap { y in [-5.0, 17.0].map { z in SIMD3(x, y, z) } } }
        var context = StudioPlacementContext(pose: StudioPlacementPose(offset: offset, rotation: rotation, scale: SIMD3(1.1, 0.7, 1.3)),
            geometry: StudioPlacementGeometry(localPoints: points),
            bed: StudioPlacementBed(area: StudioPlacementRect(min: .zero, max: SIMD2(500, 500)), height: 500))
        context.pose = context.settled(context.pose, rule: .flatten)
        return StudioViewportRotationTarget(objectID: id, instanceID: id + ".instance", context: context)
    }

    func testXYZRingPlansComposeWorldTurnsAndPreviewMatchesSettledPose() throws {
        let target = rotationTarget("tilted", offset: SIMD3(180, 160, 30))
        for axis in 0..<3 {
            let change = try XCTUnwrap(StudioPrepareRotation.plans([target], axis: axis, degrees: 37)?.first)
            let turn = StudioPlacementMath.axisRotation(axis: axis, degrees: 37)
            let expectedRotation = turn * target.context.pose.rotationMatrix
            for column in 0..<3 {
                XCTAssertLessThan(simd_length(change.plan.pose.rotationMatrix[column] - expectedRotation[column]), 1e-9)
            }
            for local in try XCTUnwrap(target.context.geometry).localPoints {
                let before = target.context.pose.world(local), after = change.plan.pose.world(local)
                let preview = change.delta * SIMD4<Float>(SIMD3<Float>(before), 1)
                XCTAssertLessThan(simd_length(SIMD3<Double>(SIMD3(preview.x, preview.y, preview.z)) - after), 0.0001,
                                  "Every displayed vertex must land at the eventual committed pose on every axis.")
            }
            let box = try XCTUnwrap(target.context.geometry?.worldBox(for: change.plan.pose))
            XCTAssertEqual(box.min.z, 0, accuracy: 1e-8)
            let originalNormal = simd_normalize(SIMD3<Float>(0.2, -0.4, 0.7))
            let previewNormal = simd_normalize(StudioPrepareRotation.normalMatrix(change.delta) * originalNormal)
            let expectedNormal = SIMD3<Float>(turn * SIMD3<Double>(originalNormal))
            XCTAssertLessThan(simd_length(previewNormal - expectedNormal), 0.00001,
                              "Lighting must follow X/Y/Z, not just yaw.")
        }
    }

    func testRelativeFlipOnTiltedPartsAndGroupsPreservesBedAndFullTurn() throws {
        let tilted = rotationTarget("a", offset: SIMD3(150, 160, 30))
        let level = rotationTarget("b", offset: SIMD3(240, 180, 30), rotation: .zero)
        for selection in [[tilted], [level], [tilted, level]] {
            for axis in 0..<3 {
                let changes = try XCTUnwrap(StudioPrepareRotation.plans(selection, axis: axis, degrees: 180))
                var reversed: [StudioViewportRotationTarget] = []
                for change in changes {
                    let target = change.target
                    let oldNormal = target.context.pose.rotationMatrix.columns.2
                    let newNormal = change.plan.pose.rotationMatrix.columns.2
                    XCTAssertEqual(newNormal.z, axis == 2 ? oldNormal.z : -oldNormal.z, accuracy: 1e-8)
                    var next = target.context
                    next.pose = change.plan.pose
                    reversed.append(.init(objectID: target.objectID, instanceID: target.instanceID, context: next))
                }
                XCTAssertEqual(try XCTUnwrap(StudioPrepareRotation.bounds(reversed)).min.z, 0, accuracy: 1e-8)
                let restored = try XCTUnwrap(StudioPrepareRotation.plans(reversed, axis: axis, degrees: 180))
                for (original, change) in zip(selection, restored) {
                    for column in 0..<3 {
                        XCTAssertLessThan(simd_length(original.context.pose.rotationMatrix[column] -
                            change.plan.pose.rotationMatrix[column]), 1e-8)
                    }
                    XCTAssertLessThan(simd_length(original.context.pose.offset - change.plan.pose.offset), 1e-7)
                }
            }
        }
    }

    func testAbsoluteXYZFieldsPreserveOtherComponentsAndScaleOnTiltedObject() throws {
        let target = rotationTarget("numeric", offset: SIMD3(180, 160, 30))
        for axis in 0..<3 {
            var rotation = target.context.pose.rotation; rotation[axis] = 52
            let plan = try XCTUnwrap(target.context.applying(StudioPlacementDraftValues(offset: target.context.pose.offset,
                offsetEdited: [false, false, false], rotation: rotation, scale: target.context.pose.scale, translate: .zero)))
            XCTAssertEqual(plan.pose.rotation, rotation)
            XCTAssertEqual(plan.pose.scale, target.context.pose.scale)
            let before = try XCTUnwrap(target.context.box), after = try XCTUnwrap(target.context.geometry?.worldBox(for: plan.pose))
            XCTAssertEqual(after.center.x, before.center.x, accuracy: 1e-8)
            XCTAssertEqual(after.center.y, before.center.y, accuracy: 1e-8)
            XCTAssertEqual(after.min.z, 0, accuracy: 1e-8)
        }
    }

    func testGroupXYZUsesThreeDimensionalPivotAndOneCommonSettlingShift() throws {
        let first = rotationTarget("a", offset: SIMD3(150, 130, 20))
        var elevatedContext = rotationTarget("b", offset: SIMD3(210, 180, 20), rotation: SIMD3(-15, 45, 12)).context
        elevatedContext.pose.offset.z += 23
        let second = StudioViewportRotationTarget(objectID: "b", instanceID: "b.instance", context: elevatedContext)
        let targets = [first, second]
        let before = try XCTUnwrap(StudioPrepareRotation.bounds(targets))
        for axis in 0..<3 {
            let changes = try XCTUnwrap(StudioPrepareRotation.plans(targets, axis: axis, degrees: 41))
            let turn = StudioPlacementMath.axisRotation(axis: axis, degrees: 41)
            let expectedSeparation = turn * (second.context.pose.offset - first.context.pose.offset)
            XCTAssertLessThan(simd_length(changes[1].plan.pose.offset - changes[0].plan.pose.offset - expectedSeparation), 1e-8)
            let shifts = changes.map { change in
                change.plan.pose.offset - (before.center + turn * (change.target.context.pose.offset - before.center))
            }
            XCTAssertLessThan(simd_length(shifts[0] - shifts[1]), 1e-8, "Never settle each object separately.")
            XCTAssertEqual(shifts[0].x, 0, accuracy: 1e-8); XCTAssertEqual(shifts[0].y, 0, accuracy: 1e-8)
            let minimum = changes.compactMap { $0.target.context.geometry?.worldBox(for: $0.plan.pose)?.min.z }.min()
            XCTAssertEqual(try XCTUnwrap(minimum), 0, accuracy: 1e-8)
        }
    }

    func testRingAxesAndSeamKeepRightHandedDragDirections() {
        let center = SIMD3<Float>(12, 24, 36)
        for axis in 0..<3 {
            for angle in [Float(-2), -0.2, 0, 0.7, 2.5] {
                let point = StudioPrepareRotation.ringPoint(axis: axis, angle: angle, center: center, radius: 30)
                XCTAssertEqual(point[axis], center[axis], accuracy: 0.00001)
                XCTAssertEqual(simd_length(point - center), 30, accuracy: 0.00001)
                XCTAssertEqual(StudioPrepareRotation.angle(axis: axis, point: point, center: center), angle, accuracy: 0.00001)
            }
        }
        XCTAssertEqual(StudioPrepareRotation.angularStep(from: .pi - 0.1, to: -.pi + 0.1), 0.2, accuracy: 0.00001)
        XCTAssertEqual(StudioPrepareRotation.angularStep(from: -.pi + 0.1, to: .pi - 0.1), -0.2, accuracy: 0.00001)
        XCTAssertNil(StudioPrepareRotation.plans([], axis: 0, degrees: 30))
        let target = rotationTarget("invalid", offset: SIMD3(100, 100, 10))
        XCTAssertNil(StudioPrepareRotation.plans([target], axis: -1, degrees: 30))
        XCTAssertNil(StudioPrepareRotation.plans([target], axis: 1, degrees: .nan))
    }

    func testCapturedRotationSourceIncludesPoseAndMeshIdentityBeyondRevision() {
        let target = rotationTarget("source", offset: SIMD3(100, 100, 10))
        let base = StudioViewportRotationSource(revision: 9, selectedObjectIDs: ["source"], primaryObjectID: "source",
            poses: [target.key: target.context.pose], meshIDs: ["mesh-original"])
        var moved = target.context.pose; moved.offset.x += 1
        XCTAssertNotEqual(base, StudioViewportRotationSource(revision: 9, selectedObjectIDs: ["source"], primaryObjectID: "source",
            poses: [target.key: moved], meshIDs: ["mesh-original"]))
        XCTAssertNotEqual(base, StudioViewportRotationSource(revision: 9, selectedObjectIDs: ["source"], primaryObjectID: "source",
            poses: base.poses, meshIDs: ["mesh-replaced"]))
        XCTAssertNotEqual(base, StudioViewportRotationSource(revision: 9, selectedObjectIDs: ["source", "other"], primaryObjectID: "other",
            poses: base.poses, meshIDs: base.meshIDs))
        XCTAssertNotEqual(base, StudioViewportRotationSource(revision: 10, selectedObjectIDs: base.selectedObjectIDs,
            primaryObjectID: base.primaryObjectID, poses: base.poses, meshIDs: base.meshIDs))
    }

    private let fov: Float = .pi / 4
    private let yaw: Float = -.pi / 3
    private let pitch: Float = .pi / 4
    private let insets = UIEdgeInsets(top: 132, left: 16, bottom: 84, right: 148)

    /// Independently apply camera coordinates and perspective division rather
    /// than using the fitting helper to estimate the resulting screen bounds.
    private func project(minimum: SIMD3<Float>, maximum: SIMD3<Float>, fit: StudioPrepareFraming.Fit,
                         size: CGSize, yaw: Float, pitch: Float) -> CGRect {
        let eyeDirection = SIMD3<Float>(cos(yaw) * cos(pitch), sin(yaw) * cos(pitch), sin(pitch))
        let eye = fit.target + eyeDirection * fit.distance
        let forward = simd_normalize(fit.target - eye)
        let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 0, 1)))
        let up = simd_cross(right, forward)
        var points: [CGPoint] = []
        for x in [minimum.x, maximum.x] {
            for y in [minimum.y, maximum.y] {
                for z in [minimum.z, maximum.z] {
                    let relative = SIMD3(x, y, z) - eye
                    let depth = simd_dot(relative, forward)
                    let nx = simd_dot(relative, right) / (depth * tan(fov / 2) * Float(size.width / size.height)) - fit.projectionOffset.x
                    let ny = simd_dot(relative, up) / (depth * tan(fov / 2)) - fit.projectionOffset.y
                    points.append(CGPoint(x: CGFloat(nx + 1) * size.width / 2, y: CGFloat(1 - ny) * size.height / 2))
                }
            }
        }
        let xs = points.map(\.x), ys = points.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }

    func testAngledBoxHandlesStayNearActualProjectedCorners() throws {
        // The top-right screen-box corner (400, 100) is empty: the real
        // diamond's nearest corner is 150 pt away. Anchors must follow it.
        let corners = [CGPoint(x: 250, y: 100), CGPoint(x: 400, y: 250),
                       CGPoint(x: 250, y: 400), CGPoint(x: 100, y: 250)]
        let rect = CGRect(x: 100, y: 100, width: 300, height: 300)
        let handles = StudioPrepareFraming.handles(objectRect: rect, projectedCorners: corners,
                                                   size: CGSize(width: 600, height: 600), insets: .zero)
        try verify(handles, object: rect, free: CGRect(x: 0, y: 0, width: 600, height: 600), requireBoth: true)
        for center in [try XCTUnwrap(handles.resize), try XCTUnwrap(handles.rotate)] {
            let nearest = corners.map { hypot(center.x - $0.x, center.y - $0.y) }.min()!
            XCTAssertEqual(nearest, 28, accuracy: 0.01, "The handle sits just outside a real projected corner")
            XCTAssertGreaterThan(hypot(center.x - rect.maxX, center.y - rect.minY), 100,
                                 "Do not return to the empty screen-box corner")
        }
    }

    func testCornerAnchorsStayNearbyAtCanvasEdges() throws {
        let corners = [CGPoint(x: 250, y: 40), CGPoint(x: 430, y: 220),
                       CGPoint(x: 250, y: 400), CGPoint(x: 70, y: 220)]
        let rect = CGRect(x: 70, y: 40, width: 360, height: 360)
        let chrome = UIEdgeInsets(top: 40, left: 16, bottom: 60, right: 60)
        let size = CGSize(width: 500, height: 500)
        let handles = StudioPrepareFraming.handles(objectRect: rect, projectedCorners: corners, size: size, insets: chrome)
        try verify(handles, object: rect, free: StudioPreviewFraming.freeRect(size: size, insets: chrome), requireBoth: false)
        for center in [handles.resize, handles.rotate].compactMap({ $0 }) {
            XCTAssertLessThanOrEqual(corners.map { hypot(center.x - $0.x, center.y - $0.y) }.min()!, 50)
        }
    }

    func testTwentyMillimeterPartOccupiesRequiredHeightWithSidebarShownAndHidden() throws {
        // A 13-inch landscape canvas, with the sidebar consuming 340 points.
        for width in [CGFloat(1036), CGFloat(1376)] {
            let size = CGSize(width: width, height: 920)
            for origin in [SIMD3<Float>(118, 118, 0), SIMD3<Float>(600, -200, 0)] {
                let maximum = origin + SIMD3(repeating: Float(20))
                let fit = try XCTUnwrap(StudioPrepareFraming.fit(minimum: origin, maximum: maximum, size: size,
                    insets: insets, fieldOfView: fov, yaw: yaw, pitch: pitch))
                let rect = project(minimum: origin, maximum: maximum, fit: fit, size: size, yaw: yaw, pitch: pitch)
                let free = StudioPreviewFraming.freeRect(size: size, insets: insets)
                XCTAssertTrue(free.contains(rect), "The entire imported object stays in the free canvas")
                XCTAssertGreaterThanOrEqual(rect.height / free.height, 0.25)
                XCTAssertLessThanOrEqual(rect.height / free.height, 0.60)
                let handles = StudioPrepareFraming.handles(objectRect: rect, size: size, insets: insets)
                try verify(handles, object: rect, free: free, requireBoth: true)
            }
        }
    }

    func testWideTallAndTinyPartsFitAfterRailAndViewportChanges() throws {
        for dimensions in [SIMD3<Float>(200, 5, 5), SIMD3<Float>(5, 5, 200), SIMD3<Float>(0.5, 0.5, 0.5)] {
            for size in [CGSize(width: 600, height: 920), CGSize(width: 1376, height: 920)] {
                for rail in [CGFloat(76), CGFloat(200)] {
                    let chrome = UIEdgeInsets(top: 132, left: 16, bottom: 84, right: rail)
                    let fit = try XCTUnwrap(StudioPrepareFraming.fit(minimum: .zero, maximum: dimensions, size: size,
                        insets: chrome, fieldOfView: fov, yaw: yaw, pitch: pitch))
                    let rect = project(minimum: .zero, maximum: dimensions, fit: fit, size: size, yaw: yaw, pitch: pitch)
                    XCTAssertTrue(StudioPreviewFraming.freeRect(size: size, insets: chrome).contains(rect))
                }
            }
        }
    }

    func testHandlePlacementAtEveryCanvasEdgeAndInNarrowSpace() throws {
        let size = CGSize(width: 500, height: 500)
        let chrome = UIEdgeInsets(top: 40, left: 16, bottom: 60, right: 60)
        let free = StudioPreviewFraming.freeRect(size: size, insets: chrome)
        for rect in [CGRect(x: 16, y: 40, width: 80, height: 80),
                     CGRect(x: 360, y: 40, width: 80, height: 80),
                     CGRect(x: 16, y: 360, width: 80, height: 80),
                     CGRect(x: 360, y: 360, width: 80, height: 80),
                     CGRect(x: 16, y: 40, width: 424, height: 400)] {
            try verify(StudioPrepareFraming.handles(objectRect: rect, size: size, insets: chrome),
                       object: rect, free: free, requireBoth: rect.width < 400)
        }
        let tiny = StudioPrepareFraming.handles(objectRect: CGRect(x: 0, y: 0, width: 10, height: 10),
                                                size: CGSize(width: 30, height: 30), insets: .zero)
        XCTAssertNil(tiny.resize); XCTAssertNil(tiny.rotate)
        let offscreen = StudioPrepareFraming.handles(objectRect: CGRect(x: -500, y: 100, width: 20, height: 20), size: size, insets: chrome)
        XCTAssertNil(offscreen.resize); XCTAssertNil(offscreen.rotate)
    }

    func testRejectsInvalidGeometryWithoutMovingCamera() {
        for maximum in [SIMD3<Float>(.nan, 20, 20), SIMD3<Float>(-1, 20, 20)] {
            XCTAssertNil(StudioPrepareFraming.fit(minimum: .zero, maximum: maximum, size: CGSize(width: 1000, height: 700),
                insets: insets, fieldOfView: fov, yaw: yaw, pitch: pitch))
        }
        XCTAssertNil(StudioPrepareFraming.fit(minimum: .zero, maximum: SIMD3(repeating: 20), size: .zero,
            insets: insets, fieldOfView: fov, yaw: yaw, pitch: pitch))
    }

    @MainActor func testCompactKnobHasFortyFourPointAccessibilityFrameAndSmallerVisual() {
        let knob = StudioViewportKnob(symbol: "arrow.trianglehead.clockwise.rotate.90", label: "Rotate", compact: true)
        XCTAssertEqual(knob.bounds.size, CGSize(width: 44, height: 44))
        XCTAssertEqual(knob.subviews.first?.bounds.size, CGSize(width: 28, height: 28))
        knob.isActive = true
        XCTAssertEqual(knob.bounds.size, CGSize(width: 44, height: 44), "Active appearance must not shrink or move the touch target")
    }

    private func verify(_ handles: StudioPrepareFraming.Handles, object: CGRect, free: CGRect, requireBoth: Bool,
                        file: StaticString = #filePath, line: UInt = #line) throws {
        if requireBoth {
            _ = try XCTUnwrap(handles.resize, file: file, line: line)
            _ = try XCTUnwrap(handles.rotate, file: file, line: line)
        }
        let frames = [handles.resize, handles.rotate].compactMap { $0 }.map { StudioPrepareFraming.hitRect(center: $0) }
        for frame in frames {
            XCTAssertEqual(frame.size, CGSize(width: 44, height: 44), file: file, line: line)
            XCTAssertTrue(free.contains(frame), file: file, line: line)
            XCTAssertFalse(frame.intersects(object), file: file, line: line)
        }
        if frames.count == 2 { XCTAssertFalse(frames[0].intersects(frames[1]), file: file, line: line) }
    }
}

#if targetEnvironment(simulator)
/// Executes the shipping Metal source with its default compiler options and
/// production buffer layouts. A missing device/allocation is a failure, not a skip.
@MainActor final class StudioThickLineRendererTests: XCTestCase {
    private static var sharedRenderer: Renderer?
    private let red = SIMD4<Float>(1, 0, 0, 1)
    private let blue = SIMD4<Float>(0, 0, 1, 1)

    private func renderer() throws -> Renderer {
        if let value = Self.sharedRenderer { return value }
        let value = try Renderer()
        Self.sharedRenderer = value
        let details = XCTAttachment(string: "Metal device: \(value.device.name)\n" +
                                    "Production shaderSource; makeLibrary options:nil; 1x BGRA8 + depth32Float_stencil8.\n" +
                                    "Default fast-math behavior is preserved; nonfinite guards require the actual GPU tests to pass.")
        details.name = "thick-line-metal-environment"; details.lifetime = .keepAlways; add(details)
        return value
    }

    func testEyeCrossingRetainsVisibleSegmentInBothEndpointOrders() throws {
        let gpu = try renderer()
        let a = SIMD4<Float>(0, 0, -1.0200204, -1), b = SIMD4<Float>(0.5, 0, 0.9800196, 1)
        let forward = try gpu.draw(start: a, end: b, color: red)
        let reverse = try gpu.draw(start: b, end: a, color: red)
        XCTAssertEqual(forward.bgra, reverse.bgra, "Clipping must not depend on endpoint order")
        for x in 104...120 {
            assertRed(forward, x: x, y: 63); assertRed(forward, x: x, y: 64)
            assertBlack(forward, x: x, y: 62); assertBlack(forward, x: x, y: 65)
        }
        assertBlack(forward, x: 90, y: 64)
        XCTAssertGreaterThan(forward.coloredPixels, 0, "The pre-fix endpoint-w guard rejects this whole line")
    }

    func testNearCrossingWithPositiveWRetainsOnlyVisiblePart() throws {
        let image = try renderer().draw(start: [-0.5, 0, -0.2, 1], end: [0.5, 0, 0.5, 1], color: red)
        // Homogeneous z=0 occurs at x=-3/14, screen x=50.2857 on y=64.
        for x in 56...88 {
            assertRed(image, x: x, y: 63); assertRed(image, x: x, y: 64)
        }
        assertBlack(image, x: 48, y: 64); assertBlack(image, x: 98, y: 64)
        XCTAssertEqual(image.coloredPixels, 92, "46 columns by2 rows, no exploded quad")
    }

    func testFullyBehindEyeAndBeforeNearAreHidden() throws {
        let gpu = try renderer()
        for (a, b) in [(SIMD4<Float>(0, 0, -1.02, -1), SIMD4<Float>(0.5, 0, -2.02, -2)),
                       (SIMD4<Float>(-0.5, 0, -0.2, 1), SIMD4<Float>(0.5, 0, -0.1, 1))] {
            let image = try gpu.draw(start: a, end: b, color: red)
            XCTAssertEqual(image.coloredPixels, 0)
            XCTAssertTrue(image.depth.allSatisfy { $0 == 1 })
        }
    }

    func testFrontLineKeepsPixelWidthConstantFirstEndpointColorAndNoDepthWrites() throws {
        let gpu = try renderer()
        for width in [Float(1), 2, 4] {
            // At2x scale these are0.5pt,1pt and2pt; renderer receives pixel width.
            // Use an odd width at half-pixel y, so all edge samples are unambiguous.
            let centerY: Float = width == 1 ? 1.0 / 128 : 0
            let image = try gpu.draw(start: [-0.5, centerY, 0.25, 1], end: [0.5, centerY, 0.75, 1],
                                     color: red, endColor: blue, width: width)
            XCTAssertEqual(image.coloredPixels, 64 * Int(width), "Exact screen-space width in a front line")
            let rows = width == 1 ? [63] : width == 2 ? [63, 64] : [62, 63, 64, 65]
            for y in rows { for x in [40, 64, 88] { assertRed(image, x: x, y: y) } }
            assertBlack(image, x: 31, y: 63); assertBlack(image, x: 96, y: 63)
            XCTAssertTrue(image.depth.allSatisfy { $0 == 1 }, "Production line depth state does not write depth")
        }
    }

    func testProductionDepthComparisonAndExistingDepthBias() throws {
        let gpu = try renderer()
        let inFront = try gpu.draw(start: [-0.5, 0, 0.25, 1], end: [0.5, 0, 0.25, 1], color: red, clearDepth: 0.5)
        let behind = try gpu.draw(start: [-0.5, 0, 0.75, 1], end: [0.5, 0, 0.75, 1], color: red, clearDepth: 0.5)
        assertRed(inFront, x: 64, y: 64); XCTAssertEqual(behind.coloredPixels, 0)
        // The unchanged -0.0000002*w bias brings the first line before the0.5
        // depth surface; the second line stays behind it at Float precision.
        let biasVisible = try gpu.draw(start: [-0.5, 0, 0.5000001, 1], end: [0.5, 0, 0.5000001, 1], color: red, clearDepth: 0.5)
        let biasHidden = try gpu.draw(start: [-0.5, 0, 0.5000004, 1], end: [0.5, 0, 0.5000004, 1], color: red, clearDepth: 0.5)
        assertRed(biasVisible, x: 64, y: 64); XCTAssertEqual(biasHidden.coloredPixels, 0)
        for image in [inFront, behind, biasVisible, biasHidden] {
            XCTAssertTrue(image.depth.allSatisfy { $0 == 0.5 }, "Depth testing remains enabled; line writes remain disabled")
        }
    }

    func testDegenerateProjectedSegmentIsHidden() throws {
        let image = try renderer().draw(start: [0.25, 0.25, 0.5, 1], end: [0.5, 0.5, 1, 2], color: red)
        XCTAssertEqual(image.coloredPixels, 0)
    }

    func testSideAndFarHardwareClippingRemainCorrect() throws {
        let gpu = try renderer()
        for (a, b) in [(SIMD4<Float>(1.2, -0.5, 0.5, 1), SIMD4<Float>(1.2, 0.5, 0.5, 1)),
                       (SIMD4<Float>(-0.5, 0, 1.2, 1), SIMD4<Float>(0.5, 0, 1.2, 1))] {
            XCTAssertEqual(try gpu.draw(start: a, end: b, color: red).coloredPixels, 0)
        }
        let crossing = try gpu.draw(start: [-2, 0, 0.5, 1], end: [0.5, 0, 0.5, 1], color: red)
        XCTAssertEqual(crossing.coloredPixels, 96 * 2)
        for x in [8, 64, 88] {
            assertRed(crossing, x: x, y: 63); assertRed(crossing, x: x, y: 64)
            assertBlack(crossing, x: x, y: 62); assertBlack(crossing, x: x, y: 65)
        }
        assertBlack(crossing, x: 104, y: 64)
        let farCrossing = try gpu.draw(start: [-0.5, 0, 0.5, 1], end: [0.5, 0, 1.5, 1], color: red)
        // Far clipping retains the front half; a hidden endpoint must not
        // suppress the entire instance. Samples avoid the clipping boundary.
        assertRed(farCrossing, x: 48, y: 64); assertBlack(farCrossing, x: 80, y: 64)
        XCTAssertEqual(farCrossing.coloredPixels, 32 * 2)
    }

    func testNonfiniteAndInvalidInputsUnderUnmodifiedProductionCompilerOptions() throws {
        let gpu = try renderer()
        // These are real assertions, never expected failures or skip=pass. If
        // they fail, inspect production default fast-math behavior before claiming
        // finite-input guards are guaranteed. Do not change options only in tests.
        for a in [SIMD4<Float>(.nan, 0, 0.5, 1), SIMD4<Float>(0, .infinity, 0.5, 1),
                  SIMD4<Float>(0, 0, .infinity, 1), SIMD4<Float>(0, 0, 0.5, -.infinity)] {
            XCTAssertEqual(try gpu.draw(start: a, end: [0.5, 0, 0.5, 1], color: red).coloredPixels, 0)
        }
        for width in [Float(0), -1, .nan, .infinity] {
            XCTAssertEqual(try gpu.draw(start: [-0.5, 0, 0.5, 1], end: [0.5, 0, 0.5, 1], color: red, width: width).coloredPixels, 0)
        }
        for viewport in [SIMD2<Float>(0, 128), SIMD2<Float>(128, -1), SIMD2<Float>(.nan, 128)] {
            XCTAssertEqual(try gpu.draw(start: [-0.5, 0, 0.5, 1], end: [0.5, 0, 0.5, 1], color: red, viewport: viewport).coloredPixels, 0)
        }
    }

    private func assertRed(_ image: Snapshot, x: Int, y: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(image.pixel(x, y), [0, 0, 255, 255], file: file, line: line)
    }
    private func assertBlack(_ image: Snapshot, x: Int, y: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(image.pixel(x, y), [0, 0, 0, 255], file: file, line: line)
    }

    private struct Snapshot {
        let bgra: [UInt8]
        let depth: [Float]
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(bgra[((y * 128 + x) * 4)..<((y * 128 + x) * 4 + 4)]) }
        var coloredPixels: Int {
            stride(from: 0, to: bgra.count, by: 4).reduce(0) { $0 + (bgra[$1] != 0 || bgra[$1 + 1] != 0 || bgra[$1 + 2] != 0 ? 1 : 0) }
        }
    }

    @MainActor private final class Renderer {
        let device: MTLDevice
        private let queue: MTLCommandQueue
        private let pipeline: MTLRenderPipelineState
        private let depthState: MTLDepthStencilState

        init() throws {
            let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), "Metal is required; absence is a failing acceptance gate")
            self.device = device
            queue = try XCTUnwrap(device.makeCommandQueue())
            let library = try device.makeLibrary(source: StudioViewport.Coordinator.thickLineTestShaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = try XCTUnwrap(library.makeFunction(name: "thick_vertex"))
            descriptor.fragmentFunction = try XCTUnwrap(library.makeFunction(name: "line_fragment"))
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.depthAttachmentPixelFormat = .depth32Float_stencil8
            descriptor.stencilAttachmentPixelFormat = .depth32Float_stencil8
            descriptor.rasterSampleCount = 1
            let color = descriptor.colorAttachments[0]!
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .sourceAlpha; color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one; color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            let depth = MTLDepthStencilDescriptor()
            depth.depthCompareFunction = .lessEqual; depth.isDepthWriteEnabled = false
            depthState = try XCTUnwrap(device.makeDepthStencilState(descriptor: depth))
        }

        func draw(start: SIMD4<Float>, end: SIMD4<Float>, color: SIMD4<Float>, endColor: SIMD4<Float>? = nil,
                  width: Float = 2, clearDepth: Double = 1, viewport: SIMD2<Float> = SIMD2(128, 128)) throws -> Snapshot {
            let buffers = try XCTUnwrap(StudioViewport.Coordinator.thickLineTestBuffers(
                device: device, start: start, end: end, color: color, endColor: endColor,
                mvp: matrix_identity_float4x4, viewport: viewport, width: width))
            func texture(_ format: MTLPixelFormat) throws -> MTLTexture {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 128, height: 128, mipmapped: false)
                descriptor.usage = .renderTarget; descriptor.storageMode = .private
                return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            }
            let colorTarget = try texture(.bgra8Unorm), depthTarget = try texture(.depth32Float_stencil8)
            // 512-byte rows meet256-byte blit alignment. Color/depth are4 bytes per pixel.
            let rowBytes = 128 * 4, byteCount = rowBytes * 128
            let colorReadback = try XCTUnwrap(device.makeBuffer(length: byteCount, options: .storageModeShared))
            let depthReadback = try XCTUnwrap(device.makeBuffer(length: byteCount, options: .storageModeShared))
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = colorTarget
            pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            pass.depthAttachment.texture = depthTarget
            pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .store
            pass.depthAttachment.clearDepth = clearDepth
            pass.stencilAttachment.texture = depthTarget
            pass.stencilAttachment.loadAction = .clear; pass.stencilAttachment.storeAction = .dontCare
            pass.stencilAttachment.clearStencil = 0
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.setRenderPipelineState(pipeline); encoder.setDepthStencilState(depthState); encoder.setCullMode(.none)
            encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: 128, height: 128, znear: 0, zfar: 1))
            encoder.setVertexBuffer(buffers.vertices, offset: 0, index: 0)
            encoder.setVertexBuffer(buffers.uniforms, offset: 0, index: 1)
            encoder.setVertexBuffer(buffers.width, offset: 0, index: 2)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            encoder.endEncoding()
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            let origin = MTLOrigin(x: 0, y: 0, z: 0), size = MTLSize(width: 128, height: 128, depth: 1)
            blit.copy(from: colorTarget, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
                      to: colorReadback, destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: byteCount)
            blit.copy(from: depthTarget, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
                      to: depthReadback, destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: byteCount,
                      options: .depthFromDepthStencil)
            blit.endEncoding(); command.commit(); command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed, "\(String(describing: command.error))")
            guard command.status == .completed else {
                throw NSError(domain: "StudioThickLineRendererTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: command.error?.localizedDescription ?? "Metal command did not complete"])
            }
            return Snapshot(bgra: Array(UnsafeBufferPointer(start: colorReadback.contents().assumingMemoryBound(to: UInt8.self), count: byteCount)),
                            depth: Array(UnsafeBufferPointer(start: depthReadback.contents().assumingMemoryBound(to: Float.self), count: 128 * 128)))
        }
    }
}
#endif
