import XCTest
import simd
import UIKit
@testable import Studio

@MainActor private final class StudioColorWellEventSpy: NSObject {
    private(set) var count = 0
    @objc func changed(_ sender: UIColorWell) { count += 1 }
}

/// Painting (docs/specs/painting.md): the overlay, the status line, and a
/// supports stroke through the real engine that Done keeps as one undo step.
final class StudioPaintTests: XCTestCase {
    @MainActor
    func testNativeColorWellProgrammaticUpdatesDoNotEmitUserChange() async {
        let well = UIColorWell(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        let spy = StudioColorWellEventSpy()
        well.addTarget(spy, action: #selector(StudioColorWellEventSpy.changed(_:)), for: .valueChanged)
        well.supportsAlpha = false
        well.selectedColor = .red
        well.selectedColor = .blue
        well.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        well.setNeedsLayout()
        well.layoutIfNeeded()
        well.selectedColor = .green
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(spy.count, 0, "Programmatic setup must not report a user color edit")
        well.sendActions(for: .valueChanged)
        XCTAssertEqual(spy.count, 1, "The registered target must receive a user-change event")
    }

    @MainActor
    func testSectionGeometryIsReadOnlyAndRetiresWithTheSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPaintSection-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); await model.addShape(.cube, size: 20)
        let object = try XCTUnwrap(model.objects.first)
        let session = StudioPaintSession()
        await session.begin(object, kind: .supports, model: model)
        let revision = model.profileRevision
        session.towardCamera = [0, 0, 1]; session.section = 0.5
        for _ in 0..<80 where session.sectionGeometry.triangles.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.sectionGeometry.triangles.isEmpty)
        XCTAssertEqual(model.profileRevision, revision)
        XCTAssertFalse(session.canUndo, "A visible section isn't a paint stroke")
        session.section = 0.7; session.resetSection()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(session.sectionGeometry.triangles.isEmpty, "An older section result cannot reappear after Reset")
        await session.finish(commit: false)
        XCTAssertTrue(session.sectionGeometry.triangles.isEmpty)
        XCTAssertNil(StudioPaintSectionGeometry(json: ["triangles": [true, 0, 0, 0, 0, 0, 0, 0, 0], "bed_contour": []]))
        XCTAssertNil(StudioPaintSectionGeometry(json: ["triangles": [Double.nan, 0, 0, 0, 0, 0, 0, 0, 0], "bed_contour": []]))
    }
    func testOverlayKeepsWholeTrianglesPerState() {
        let overlay = StudioPaintOverlay(json: [["state": 1, "vertices": Array(repeating: 1.0, count: 18)],
                                                ["state": 2, "vertices": [1.0, 2.0]]], kind: .supports)
        XCTAssertEqual(overlay.groups.count, 1, "A group that isn't whole triangles is dropped")
        XCTAssertEqual(overlay.groups.first?.vertices.count, 18)
        XCTAssertFalse(overlay.isEmpty)
        XCTAssertTrue(StudioPaintOverlay().isEmpty)
        XCTAssertEqual(StudioPaintKind.allCases.map(\.undoName), ["Paint Supports", "Paint Color", "Paint Seam", "Paint Fuzzy Skin"])
    }

    /// Fingers paint until a Pencil is first used; after that they start as
    /// view controls (remembered), and the switch still turns them back on.
    @MainActor
    func testFingersPaintUntilAPencilIsUsed() throws {
        let suite = "StudioPaintFingers-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = StudioPaintSession(defaults: defaults)
        XCTAssertTrue(session.fingersPaint, "No Pencil yet: a finger paints")
        XCTAssertEqual(session.viewHint, "Two fingers turn the view, three move it")
        session.pencilTouched()
        XCTAssertFalse(session.fingersPaint, "The first Pencil touch hands fingers back to the view")
        XCTAssertEqual(session.viewHint, "Drag with a finger to move the view")
        session.fingersPaint = true
        session.pencilTouched()
        XCTAssertTrue(session.fingersPaint, "Only the first Pencil touch changes the switch")
        XCTAssertFalse(StudioPaintSession(defaults: defaults).fingersPaint, "Remembered for the next session")
    }

    /// Desktop's tools per kind; a tool the next kind doesn't have falls back
    /// to the circle.
    @MainActor
    func testToolsFollowDesktopPerKind() async throws {
        XCTAssertEqual(StudioPaintTool.tools(for: .supports), [.circle, .sphere, .fill])
        XCTAssertEqual(StudioPaintTool.tools(for: .colour), [.circle, .sphere, .triangle, .height, .fill])
        XCTAssertEqual(StudioPaintTool.tools(for: .seam), [.circle, .sphere])
        XCTAssertEqual(StudioPaintTool.tools(for: .fuzzy), [.circle, .sphere, .triangle, .fill])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPaintTools-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(cube.instances.first)
        let session = StudioPaintSession()
        await session.begin(cube, kind: .colour, model: model)
        session.tool = .fill
        let above = SIMD3(instance.offset[0], instance.offset[1], 100)
        session.stroke(origin: above, direction: SIMD3(0, 0, -1), camera: above, starts: true)
        for _ in 0..<40 where session.overlay.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(session.areas[1] ?? 0, 4, accuracy: 0.05, "Fill paints the whole top of the 20 mm cube")
        await session.begin(cube, kind: .seam, model: model)
        XCTAssertEqual(session.tool, .circle, "Seams have no fill: back to the circle")
        await session.finish(commit: false)
        session.bandHeight = 0
        XCTAssertEqual(session.bandHeight, 0.2)
        session.fillAngle = 120
        XCTAssertEqual(session.fillAngle, 90)
    }

    @MainActor
    func testSupportsStrokeIsKeptAsOneUndoStep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPaint-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(cube.instances.first)
        let session = StudioPaintSession()
        await session.begin(cube, kind: .supports, model: model)
        XCTAssertTrue(session.active)
        XCTAssertTrue(session.overlay.isEmpty)
        XCTAssertTrue(session.status.hasPrefix("Paint where supports go"))

        let above = SIMD3(instance.offset[0], instance.offset[1], 100)
        session.size = 3
        session.state = 1
        session.stroke(origin: above, direction: SIMD3(0, 0, -1), camera: above, starts: true)
        for _ in 0..<40 where session.overlay.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.overlay.isEmpty, "A dab on top paints an enforcer")
        XCTAssertEqual(session.overlay.groups.first?.state, 1)
        XCTAssertTrue(session.status.hasPrefix("Enforced"), session.status)
        XCTAssertTrue(session.canUndo)

        await session.undo()
        XCTAssertTrue(session.overlay.isEmpty, "Undo inside painting removes the stroke")
        await session.redo()
        XCTAssertFalse(session.overlay.isEmpty)

        let before = model.undoHistory.undoTitle
        await session.finish(commit: true)
        XCTAssertFalse(session.active)
        XCTAssertNil(model.error)
        XCTAssertNotEqual(model.undoHistory.undoTitle, before)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Paint Supports")

        // A session that is cancelled keeps nothing.
        let again = try XCTUnwrap(model.objects.first)
        await session.begin(again, kind: .seam, model: model)
        session.stroke(origin: above, direction: SIMD3(0, 0, -1), camera: above, starts: true)
        for _ in 0..<40 where session.overlay.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        await session.finish(commit: false)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Paint Supports", "Cancel adds no undo step")
    }

    /// Desktop's Section view (ObjectClipper::set_position): the plane sweeps
    /// the object's bounding sphere from the camera side (0) to the far side (1).
    @MainActor
    func testSectionViewPlaneSweepsTheObjectFromTheCameraSide() throws {
        let bounds = [0.0, 0, 0, 20, 20, 20]
        let radius = sqrt(3 * 400.0) / 2
        XCTAssertNil(StudioPaintSession.sectionPlane(normal: [0, 0, 1], bounds: bounds, section: 0), "Off at 0")
        XCTAssertNil(StudioPaintSession.sectionPlane(normal: [0, 0, 0], bounds: bounds, section: 0.5), "No direction, no cut")
        let start = try XCTUnwrap(StudioPaintSession.sectionPlane(normal: [0, 0, 2], bounds: bounds, section: 0.000_001))
        XCTAssertEqual(start[2], 1, accuracy: 1e-9, "The direction is unit length")
        XCTAssertEqual(start[3], 10 + radius, accuracy: 0.01, "Nothing is cut at first")
        XCTAssertEqual(try XCTUnwrap(StudioPaintSession.sectionPlane(normal: [0, 0, 1], bounds: bounds, section: 0.5))[3], 10, accuracy: 1e-9,
                       "Half way cuts at the centre")
        XCTAssertEqual(try XCTUnwrap(StudioPaintSession.sectionPlane(normal: [0, 0, 1], bounds: bounds, section: 1))[3], 10 - radius, accuracy: 0.01)
        XCTAssertEqual(StudioPaintBar.percent(0.456), "46 %")
    }

    /// Through a section the brush paints the inside: half the cube cut away
    /// from above, a dab from above lands on the bottom.
    @MainActor
    func testSectionViewPaintsThroughTheCut() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPaintSection-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(cube.instances.first)
        let bottom = try XCTUnwrap(instance.boundsMin?[2])
        let session = StudioPaintSession()
        await session.begin(cube, kind: .supports, model: model)
        XCTAssertFalse(session.paintsAcrossThePlate, "The cube rests on the plate")
        session.towardCamera = [0, 0, 1]
        session.showSection = true
        session.section = 0.5
        XCTAssertEqual(session.sectionNormal ?? [], [0, 0, 1], "The cut faces the camera when it starts")
        session.towardCamera = [1, 0, 0]
        session.section = 0.6
        XCTAssertEqual(session.sectionNormal ?? [], [0, 0, 1], "Turning the camera keeps the cut's direction")
        session.section = 0.5
        let above = SIMD3(instance.offset[0], instance.offset[1], 100)
        session.size = 3
        session.state = 1
        session.stroke(origin: above, direction: SIMD3(0, 0, -1), camera: above, starts: true)
        for _ in 0..<40 where session.overlay.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        let vertices = try XCTUnwrap(session.overlay.groups.first?.vertices)
        let heights = stride(from: 2, to: vertices.count, by: 3).map { Double(vertices[$0]) }
        XCTAssertLessThan(heights.max() ?? 99, bottom + 0.01, "The bottom is painted, not the cut-away top")

        session.resetSection()
        XCTAssertEqual(session.section, 0)
        XCTAssertNil(session.sectionNormal)
        XCTAssertNil(session.sectionPlane)
        session.showSection = false
        await session.finish(commit: false)
        XCTAssertNil(model.error)
    }

    /// Colour paint stays on the canvas after Done (desktop shows it in the
    /// filament colours), and undo and redo take it away and back.
    @MainActor
    func testColourPaintStaysOnTheCanvasAfterDone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioColourPaint-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(cube.instances.first)
        XCTAssertTrue(model.colourPaint.isEmpty)
        XCTAssertEqual(model.colourPaintToken, "")

        let session = StudioPaintSession()
        await session.begin(cube, kind: .colour, model: model)
        let above = SIMD3(instance.offset[0], instance.offset[1], 100)
        session.size = 3
        session.state = 1
        session.stroke(origin: above, direction: SIMD3(0, 0, -1), camera: above, starts: true)
        for _ in 0..<40 where session.overlay.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        await session.finish(commit: true)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.colourPaint.map(\.objectID), [cube.id], "The painted cube's colour paint is kept for the canvas")
        XCTAssertFalse(model.colourPaintToken.isEmpty)
        let group = try XCTUnwrap(model.colourPaint.first?.groups.first)
        XCTAssertEqual(group.state, 1)
        XCTAssertFalse(group.vertices.isEmpty)
        XCTAssertEqual(group.vertices.count % 9, 0, "Whole triangles")

        await model.undo()
        XCTAssertTrue(model.colourPaint.isEmpty, "Undo takes the colour paint off the canvas")
        XCTAssertEqual(model.colourPaintToken, "")
        await model.redo()
        XCTAssertEqual(model.colourPaint.count, 1, "Redo brings it back")
    }

    /// Desktop's Gap fill: a small hole left in the paint is closed.
    @MainActor
    func testGapFillClosesSmallHoles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioGapFill-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(cube.instances.first)
        let session = StudioPaintSession()
        await session.begin(cube, kind: .supports, model: model)
        let above = SIMD3(instance.offset[0], instance.offset[1], 100)
        session.tool = .fill
        session.stroke(origin: above, direction: SIMD3(0, 0, -1), camera: above, starts: true)
        for _ in 0..<40 where (session.areas[1] ?? 0) < 3.9 { try await Task.sleep(for: .milliseconds(50)) }
        session.tool = .circle; session.size = 0.4; session.state = 0
        session.stroke(origin: above, direction: SIMD3(0, 0, -1), camera: above, starts: true)
        for _ in 0..<40 where (session.areas[1] ?? 0) > 3.999 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertLessThan(session.areas[1] ?? 0, 3.999, "The eraser leaves a hole")
        await session.gapFill(1)
        XCTAssertEqual(session.areas[1] ?? 0, 4, accuracy: 0.01, "Gap fill closes it")
        await session.finish(commit: false)
    }
}
