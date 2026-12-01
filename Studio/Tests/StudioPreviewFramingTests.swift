import XCTest
import UIKit
import simd
@testable import Studio

final class StudioPreviewFramingTests: XCTestCase {
    private func segment(_ a: SIMD3<Double>, _ b: SIMD3<Double>, role: Double = 1, type: Double = 10) -> [Double] {
        [a.x, a.y, a.z, b.x, b.y, b.z, 0, 0, role, type, 0.4, 0.2]
    }

    func testPrintedBoundsExcludeStartupAndTravelButIncludeSupportAndTower() throws {
        let preview = SlicePreview(layerHeights: [0.2], segments: [
            segment([10, 10, 0.2], [20, 20, 0.2]),
            segment([5, 5, 0.2], [8, 8, 0.2], role: 14),
            segment([30, 30, 0.2], [35, 35, 0.2], role: 18),
            segment([0, 0, 0.2], [250, 250, 0.2], role: 19),
            segment([-100, -100, 0.2], [400, 400, 0.2], type: 8)
        ], sampled: false)
        let bounds = try XCTUnwrap(StudioPreviewFraming.printedBounds(in: preview))
        XCTAssertEqual(bounds.minimum.x, 4.8, accuracy: 0.0001)
        XCTAssertEqual(bounds.minimum.y, 4.8, accuracy: 0.0001)
        XCTAssertEqual(bounds.minimum.z, 0, accuracy: 0.0001)
        XCTAssertEqual(bounds.maximum.x, 35.2, accuracy: 0.0001)
        XCTAssertEqual(bounds.maximum.y, 35.2, accuracy: 0.0001)
        XCTAssertEqual(bounds.maximum.z, 0.2, accuracy: 0.0001)
    }

    func testCustomOnlyGcodeHasBoundsAndInvalidOrTravelOnlyDataDoesNot() throws {
        let custom = segment([100, 100, 1], [110, 110, 1], role: 19)
        let preview = SlicePreview(layerHeights: [1], segments: [custom], sampled: false)
        XCTAssertNotNil(StudioPreviewFraming.printedBounds(in: preview))
        var invalid = custom
        invalid[0] = .infinity
        let invalidPreview = SlicePreview(layerHeights: [1], segments: [invalid, segment([0, 0, 1], [20, 20, 1], type: 8)], sampled: false)
        XCTAssertNil(StudioPreviewFraming.printedBounds(in: invalidPreview))
        XCTAssertNil(StudioPreviewFraming.printedBounds(in: nil))
    }

    func testFreeRectAndProjectionCenterUseActualAsymmetricInsets() {
        let size = CGSize(width: 1200, height: 800)
        let insets = UIEdgeInsets(top: 70, left: 400, bottom: 90, right: 120)
        let free = StudioPreviewFraming.freeRect(size: size, insets: insets)
        XCTAssertEqual(free, CGRect(x: 400, y: 70, width: 680, height: 640))
        let offset = StudioPreviewFraming.projectionOffset(size: size, insets: insets)
        XCTAssertEqual(offset.x, -Float(2 * free.midX / size.width - 1), accuracy: 0.00001)
        XCTAssertEqual(offset.y, -Float(1 - 2 * free.midY / size.height), accuracy: 0.00001)
        XCTAssertEqual(StudioPreviewFraming.projectionOffset(size: size, insets: .zero), .zero)
    }

    func testInvalidInsetsCannotInvertCanvasOrProduceNonfiniteFit() throws {
        let size = CGSize(width: 600, height: 400)
        let insets = UIEdgeInsets(top: .infinity, left: 900, bottom: -20, right: 700)
        let free = StudioPreviewFraming.freeRect(size: size, insets: insets)
        XCTAssertGreaterThanOrEqual(free.width, 1)
        XCTAssertGreaterThanOrEqual(free.height, 1)
        XCTAssertGreaterThanOrEqual(free.minX, 0)
        XCTAssertLessThanOrEqual(free.maxX, size.width)
        let fit = try XCTUnwrap(StudioPreviewFraming.fit(bounds: .init(minimum: [0, 0, 0], maximum: [20, 20, 20]),
                                                       size: size, insets: insets, fieldOfView: .pi / 4))
        XCTAssertTrue(fit.distance.isFinite)
        XCTAssertNil(StudioPreviewFraming.fit(bounds: .init(minimum: [0, 0, 0], maximum: [20, 20, 20]),
                                             size: .zero, insets: .zero, fieldOfView: .pi / 4))
    }

    func testFittedBoundsProjectInsideFreeCanvasAtAllStandardCameraAngles() throws {
        let bounds = StudioPreviewFraming.Bounds(minimum: [20, 30, 0], maximum: [110, 75, 150])
        let sizes = [CGSize(width: 1200, height: 800), CGSize(width: 800, height: 1200)]
        let angles: [(Float, Float)] = [(-.pi / 3, .pi / 4), (-.pi / 2, .pi / 2 - 0.001), (-.pi / 2, 0.03)]
        for size in sizes {
            let insets = UIEdgeInsets(top: 80, left: 380, bottom: 100, right: 110)
            let free = StudioPreviewFraming.freeRect(size: size, insets: insets)
            let fit = try XCTUnwrap(StudioPreviewFraming.fit(bounds: bounds, size: size, insets: insets, fieldOfView: .pi / 4))
            let offset = StudioPreviewFraming.projectionOffset(size: size, insets: insets)
            let sy: Float = 1 / tan(Float.pi / 8), sx = sy / Float(size.width / size.height)
            for (yaw, pitch) in angles {
                let eye = fit.target + fit.distance * SIMD3(cos(yaw) * cos(pitch), sin(yaw) * cos(pitch), sin(pitch))
                let forward = simd_normalize(fit.target - eye)
                let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 0, 1)))
                let up = simd_cross(right, forward)
                for x in [bounds.minimum.x, bounds.maximum.x] {
                    for y in [bounds.minimum.y, bounds.maximum.y] {
                        for z in [bounds.minimum.z, bounds.maximum.z] {
                            let v = SIMD3(x, y, z) - eye
                            let depth = simd_dot(v, forward)
                            XCTAssertGreaterThan(depth, 0)
                            let ndc = SIMD2(sx * simd_dot(v, right) / depth - offset.x,
                                            sy * simd_dot(v, up) / depth - offset.y)
                            let pixel = CGPoint(x: CGFloat(ndc.x + 1) * size.width / 2,
                                                y: CGFloat(1 - ndc.y) * size.height / 2)
                            XCTAssertTrue(free.insetBy(dx: -0.001, dy: -0.001).contains(pixel), "\(pixel) outside \(free)")
                        }
                    }
                }
            }
        }
    }

    func testProjectedFitContainsFlatTallSmallAndLongPartsWithAsymmetricChrome() throws {
        let bounds: [StudioPreviewFraming.Bounds] = [
            .init(minimum: [0, 0, 0], maximum: [200, 200, 2]),
            .init(minimum: [-5, -8, 0], maximum: [5, 8, 300]),
            .init(minimum: [4, 6, 0], maximum: [4.4, 6.2, 0.1]),
            .init(minimum: [0, 0, 0], maximum: [200_000, 0.1, 0.1])
        ]
        for box in bounds {
            for size in [CGSize(width: 1200, height: 800), CGSize(width: 800, height: 1200)] {
                let insets = UIEdgeInsets(top: 75, left: 330, bottom: 110, right: 85)
                let free = StudioPreviewFraming.freeRect(size: size, insets: insets)
                for (yaw, pitch): (Float, Float) in [(-.pi / 3, .pi / 4), (-.pi / 2, .pi / 2 - 0.001), (0, 0.0001)] {
                    let fit = try XCTUnwrap(StudioPreviewFraming.fit(bounds: box, size: size, insets: insets,
                        fieldOfView: .pi / 4, yaw: yaw, pitch: pitch))
                    let towardEye = SIMD3<Float>(cos(yaw) * cos(pitch), sin(yaw) * cos(pitch), sin(pitch))
                    let right = SIMD3<Float>(-sin(yaw), cos(yaw), 0), up = simd_cross(towardEye, right)
                    let sy: Float = 1 / tan(.pi / 8), sx = sy / Float(size.width / size.height)
                    for x in [box.minimum.x, box.maximum.x] {
                        for y in [box.minimum.y, box.maximum.y] {
                            for z in [box.minimum.z, box.maximum.z] {
                                let corner = SIMD3(x, y, z) - fit.target
                                let depth = fit.distance - simd_dot(corner, towardEye)
                                XCTAssertGreaterThan(depth, max(0.02, fit.distance / 1000))
                                let point = CGPoint(x: free.midX + CGFloat(sx * simd_dot(corner, right) / depth) * size.width / 2,
                                    y: free.midY - CGFloat(sy * simd_dot(corner, up) / depth) * size.height / 2)
                                XCTAssertTrue(free.contains(point), "\(point) must remain inside unobscured \(free)")
                            }
                        }
                    }
                }
            }
        }
    }

    func testProjectedFitShowsFlatPrintLargerWithoutChangingItsBounds() throws {
        let bounds = StudioPreviewFraming.Bounds(minimum: [0, 0, 0], maximum: [200, 200, 2])
        let size = CGSize(width: 1200, height: 800), insets = UIEdgeInsets(top: 70, left: 300, bottom: 90, right: 80)
        let old = try XCTUnwrap(StudioPreviewFraming.fit(bounds: bounds, size: size, insets: insets, fieldOfView: .pi / 4))
        let fitted = try XCTUnwrap(StudioPreviewFraming.fit(bounds: bounds, size: size, insets: insets,
            fieldOfView: .pi / 4, yaw: -.pi / 2, pitch: .pi / 2 - 0.001))
        XCTAssertLessThan(fitted.distance, old.distance * 0.85, "A flat print must visibly use more of the available canvas")
        XCTAssertEqual(fitted.target, old.target); XCTAssertEqual(fitted.radius, old.radius)
        XCTAssertNil(StudioPreviewFraming.fit(bounds: bounds, size: size, insets: insets,
            fieldOfView: .pi / 4, yaw: .nan, pitch: 0))
    }

    func testMoveSteppingMatchesDrawRoundingAndWholeLayerSentinel() {
        let layers = Array(repeating: 0, count: 3) + Array(repeating: 1, count: 17)
        let moves = StudioPreviewDraw.count(layers, through: 1) - StudioPreviewDraw.count(layers, through: 0)
        XCTAssertEqual(moves, 17)
        let previous = StudioPreviewFraming.steppedMoveFraction(nil, by: -1, moves: moves)
        XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 1, lowest: 1, moveFraction: previous).count, 16)
        XCTAssertNil(StudioPreviewFraming.steppedMoveFraction(previous, by: 1, moves: moves))
        for fraction in [0.0, 0.12, 0.5, 0.81, 0.99] {
            let before = StudioPreviewDraw.range(layers: layers, top: 1, lowest: 1, moveFraction: fraction).count
            let after = StudioPreviewFraming.steppedMoveFraction(fraction, by: -1, moves: moves)
            XCTAssertEqual(StudioPreviewDraw.range(layers: layers, top: 1, lowest: 1, moveFraction: after).count, max(0, before - 1))
        }
        XCTAssertEqual(StudioPreviewFraming.steppedMoveFraction(nil, by: -10, moves: moves), 7.0 / 17)
        XCTAssertEqual(StudioPreviewFraming.steppedMoveFraction(0, by: -10, moves: moves), 0)
        XCTAssertNil(StudioPreviewFraming.steppedMoveFraction(nil, by: 10, moves: moves))
        XCTAssertNil(StudioPreviewFraming.steppedMoveFraction(nil, by: -1, moves: 0))
    }
}
