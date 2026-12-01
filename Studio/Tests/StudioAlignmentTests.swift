import XCTest
import simd
@testable import Studio

/// Desktop's Align/Distribute (GLGizmoAlignment) and Center for objects.
final class StudioAlignmentTests: XCTestCase {
    private let boxes: [(min: SIMD2<Double>, max: SIMD2<Double>)] = [
        (SIMD2(10, 10), SIMD2(30, 20)),   // centre x 20
        (SIMD2(50, 40), SIMD2(60, 70)),   // centre x 55
        (SIMD2(100, 0), SIMD2(140, 10)),  // centre x 120
    ]

    func testAlignToTheSharedEdgeOrMiddle() throws {
        XCTAssertEqual(try XCTUnwrap(StudioAlignment.left.offsets(boxes)).map(\.x), [0, -40, -90], "Every left edge to the leftmost")
        XCTAssertEqual(try XCTUnwrap(StudioAlignment.right.offsets(boxes)).map(\.x), [110, 80, 0])
        XCTAssertEqual(try XCTUnwrap(StudioAlignment.centerX.offsets(boxes)).map(\.x), [55, 20, -45], "To the middle of them all (75)")
        XCTAssertEqual(try XCTUnwrap(StudioAlignment.front.offsets(boxes)).map(\.y), [-10, -40, 0], "Front is −Y")
        XCTAssertEqual(try XCTUnwrap(StudioAlignment.back.offsets(boxes)).map(\.y), [50, 0, 60])
        XCTAssertTrue(try XCTUnwrap(StudioAlignment.left.offsets(boxes)).allSatisfy { $0.y == 0 }, "Only one axis moves")
        XCTAssertNil(StudioAlignment.left.offsets(Array(boxes.prefix(1))), "Aligning needs two")
    }

    func testDistributeKeepsTheOuterTwo() throws {
        let offsets = try XCTUnwrap(StudioAlignment.distributeX.offsets(boxes))
        XCTAssertEqual(offsets[0].x, 0); XCTAssertEqual(offsets[2].x, 0)
        XCTAssertEqual(offsets[1].x, 70 - 55, accuracy: 1e-9, "The middle one's centre halfway between 20 and 120")
        XCTAssertNil(StudioAlignment.distributeY.offsets(Array(boxes.prefix(2))), "Distributing needs three")
        XCTAssertFalse(StudioAlignment.distributeX.applies(toCount: 2))
        XCTAssertTrue(StudioAlignment.centerY.applies(toCount: 2))
    }

    func testCenterMovesThemTogether() {
        let delta = StudioAlignment.centering(boxes, on: SIMD2(165, 160))
        XCTAssertEqual(delta, SIMD2(165 - 75, 160 - 35), "The middle of (10,0)–(140,70) onto the plate's")
        XCTAssertEqual(StudioAlignment.centering([], on: SIMD2(1, 1)), .zero)
        XCTAssertEqual(StudioAlignment.left.title, "Align left")
        XCTAssertEqual(StudioAlignment.distributeY.title, "Distribute front-back")
    }

    /// Through the engine: three cubes distributed and then centred, one undo each.
    @MainActor
    func testAlignThroughTheEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioAlign-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        for _ in 0..<3 { await model.addShape(.cube, size: 10) }
        XCTAssertEqual(model.objects.count, 3)
        model.selectAllObjects()
        XCTAssertEqual(model.selectedObjectIDs.count, 3)
        await model.alignSelection(.front)
        XCTAssertNil(model.error)
        let fronts = model.objects.compactMap { $0.instances.first?.boundsMin?[1] }
        XCTAssertEqual(fronts.count, 3)
        XCTAssertLessThan((fronts.max() ?? 0) - (fronts.min() ?? 0), 1e-3, "Every front edge in line: \(fronts)")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Align front")
        await model.centerSelection()
        let lows = model.objects.compactMap { $0.instances.first?.boundsMin }, highs = model.objects.compactMap { $0.instances.first?.boundsMax }
        let middle = (lows.map { $0[0] }.min()! + highs.map { $0[0] }.max()!) / 2
        let plate = model.activePlate
        XCTAssertEqual(middle, plate.origin.x + plate.size.x / 2, accuracy: 1e-3, "Centred on the plate")
    }

    /// Desktop's Scale to fit build volume: a small cube fills the plate's
    /// smallest dimension, centred, one undo step.
    @MainActor
    func testScaleToFitThroughTheEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioFit-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 10)
        model.selectAllObjects()
        await model.scaleSelectionToFit()
        XCTAssertNil(model.error)
        let instance = try XCTUnwrap(model.objects.first?.instances.first)
        let low = try XCTUnwrap(instance.boundsMin), high = try XCTUnwrap(instance.boundsMax)
        let plate = model.activePlate
        let height = Double(model.effectiveSettings["printable_height"] ?? "") ?? 0
        let side = high[0] - low[0]
        XCTAssertEqual(side, min(plate.size.x, plate.size.y, height), accuracy: 0.5, "The cube fills the tightest dimension")
        XCTAssertEqual((low[0] + high[0]) / 2, plate.origin.x + plate.size.x / 2, accuracy: 0.1, "Centred")
        XCTAssertEqual(low[2], 0, accuracy: 0.01, "On the plate")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Scale to Fit")
    }
}
