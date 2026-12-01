import XCTest
@testable import Studio

/// Variable layer height (desktop layer editing): the profile, the brush, the
/// ring on the canvas, and strokes through the real engine.
final class StudioLayerHeightTests: XCTestCase {
    func testProfileDecodesAndReadsBetweenPoints() throws {
        let even = try XCTUnwrap(StudioLayerHeightProfile(json: [
            "profile": [0, 0.2, 10, 0.2], "min": 0.08, "max": 0.28, "base": 0.2, "first_layer": 0.2, "height": 10, "layers": 50,
        ]))
        XCTAssertEqual(even.points.count, 2)
        XCTAssertEqual(even.layers, 50)
        XCTAssertEqual(even.layerHeight(at: 5), 0.2, accuracy: 1e-9)
        XCTAssertEqual(even.rangeText, "0.20 mm")
        let ramp = try XCTUnwrap(StudioLayerHeightProfile(json: [
            "profile": [0, 0.1, 10, 0.3], "min": 0.08, "max": 0.28, "base": 0.2, "height": 10, "layers": 48,
        ]))
        XCTAssertEqual(ramp.layerHeight(at: 5), 0.2, accuracy: 1e-9)
        XCTAssertEqual(ramp.layerHeight(at: -1), 0.1, accuracy: 1e-9)
        XCTAssertEqual(ramp.layerHeight(at: 12), 0.3, accuracy: 1e-9)
        XCTAssertEqual(ramp.firstLayer, 0.2, "A missing first layer falls back to the base height")
        XCTAssertEqual(ramp.rangeText, "0.10–0.30 mm")
        XCTAssertNil(StudioLayerHeightProfile(json: ["profile": [0, 0.2, 10], "min": 0.08, "max": 0.28, "base": 0.2, "height": 10]),
                     "Pairs only")
        XCTAssertNil(StudioLayerHeightProfile(json: ["profile": [0, 0.2, 10, 0.2], "min": 0.2, "max": 0.2, "base": 0.2, "height": 10]))
        XCTAssertNil(StudioLayerHeightProfile(json: ["profile": [0, 0.2, 10, 0.2], "min": 0.08, "max": 0.28, "base": 0.2, "height": 0]))
    }

    func testBrushUsesDesktopActionsAndWords() {
        XCTAssertEqual(StudioLayerHeightBrush.allCases.map(\.title), ["Add detail", "Remove detail", "Reset to base", "Smoothing"])
        // LayerHeightEditActionType: INCREASE 0, DECREASE 1, REDUCE 2, SMOOTH 3.
        XCTAssertEqual(StudioLayerHeightBrush.addDetail.rawValue, 1)
        XCTAssertEqual(StudioLayerHeightBrush.removeDetail.rawValue, 0)
        XCTAssertEqual(StudioLayerHeightBrush.resetToBase.rawValue, 2)
        XCTAssertEqual(StudioLayerHeightBrush.smoothing.rawValue, 3)
        let sample = StudioLayerHeightSample(z: 4, brush: .addDetail).json
        XCTAssertEqual(sample["action"] as? Int, 1)
        XCTAssertEqual(sample["strength"] as? Double, 0.005)
    }

    func testRingFollowsEveryCopyAtTheBrushHeight() {
        let copies = [
            StudioInstance(id: "a", offset: [0, 0, 0], rotation: [0, 0, 0], scale: [1, 1, 1], boundsMin: [0, 0, 0], boundsMax: [10, 20, 30]),
            StudioInstance(id: "b", offset: [50, 0, 0], rotation: [0, 0, 0], scale: [1, 1, 1], boundsMin: [50, 0, 0], boundsMax: [60, 20, 30]),
        ]
        let object = StudioObject(id: "1", name: "Cube", instances: copies, dimensions: [10, 20, 30])
        let ring = StudioLayerHeightSession.markers(cursor: 12, object: object)
        XCTAssertEqual(ring.segments.count, 8, "Four sides round each copy")
        XCTAssertTrue(ring.segments.allSatisfy { $0.0.z == 12 && $0.1.z == 12 })
        XCTAssertTrue(StudioLayerHeightSession.markers(cursor: nil, object: object).isEmpty, "Nothing while no finger is down")
    }

    @MainActor
    func testBandStaysWithinDesktopLimits() {
        let session = StudioLayerHeightSession()
        XCTAssertEqual(session.band, 2)
        session.band = 40
        XCTAssertEqual(session.band, 10)
        session.band = 0.5
        XCTAssertEqual(session.band, 1.5)
    }

    /// A held stroke previews without storing; lifting stores one undo step;
    /// Smooth and Reset go through the engine too.
    @MainActor
    func testStrokePreviewsThenStoresOneUndoStep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioLayerHeight-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        XCTAssertNil(model.error)
        let object = try XCTUnwrap(model.objects.first)
        let session = StudioLayerHeightSession()
        await session.load(object.id, model: model)
        let original = try XCTUnwrap(session.profile)
        XCTAssertEqual(original.height, 20, accuracy: 0.01)
        XCTAssertGreaterThan(original.layers, 0)
        XCTAssertFalse(object.adaptiveLayers)
        let undoBefore = model.undoHistory.undoTitle

        session.brush = .addDetail
        session.strokeBegan(at: 10)
        XCTAssertTrue(session.stroking)
        XCTAssertEqual(session.cursor, 10)
        XCTAssertEqual(session.markers(for: object).segments.count, 4)
        // Hold still: one brush step every 100 ms, previewed as it goes.
        try await Task.sleep(for: .milliseconds(1500))
        let stored = await model.layerHeightProfile(object.id)
        XCTAssertEqual(stored?.layers, original.layers, "A preview is never stored")
        XCTAssertGreaterThan(session.profile?.layers ?? 0, original.layers, "Add detail adds layers while painting")
        XCTAssertEqual(model.undoHistory.undoTitle, undoBefore, "Nothing new to undo while painting")
        await session.strokeEnded()
        XCTAssertFalse(session.stroking)
        XCTAssertNil(session.cursor)
        let painted = try XCTUnwrap(session.profile)
        XCTAssertGreaterThan(painted.layers, original.layers)
        XCTAssertLessThan(painted.layerHeight(at: 10), original.layerHeight(at: 10))
        XCTAssertEqual(painted.layerHeight(at: 1), original.layerHeight(at: 1), accuracy: 1e-6, "Outside the edit area nothing changes")
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Edit Layer Height")
        XCTAssertEqual(model.objects.first?.adaptiveLayers, true, "The object now has its own heights")

        await session.smooth()
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Smooth Layer Height")
        XCTAssertNotNil(session.profile)

        await model.undo()
        await model.undo()
        await session.load(object.id, model: model)
        XCTAssertEqual(session.profile?.layers, original.layers, "Two undos bring the original heights back")
        XCTAssertEqual(model.objects.first?.adaptiveLayers, false)

        // Leaving the tool mid-stroke drops the stroke.
        session.strokeBegan(at: 5)
        session.clear()
        XCTAssertFalse(session.stroking)
        XCTAssertNil(session.profile)
    }

    @MainActor
    func testRemoveDetailThenResetGoesBackToTheProcessHeight() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioLayerHeight-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let object = try XCTUnwrap(model.objects.first)
        let session = StudioLayerHeightSession()
        await session.load(object.id, model: model)
        let original = try XCTUnwrap(session.profile)
        session.brush = .removeDetail
        session.band = 6
        session.strokeBegan(at: 12)
        try await Task.sleep(for: .milliseconds(800))
        await session.strokeEnded()
        let thicker = try XCTUnwrap(session.profile)
        XCTAssertLessThan(thicker.layers, original.layers, "Remove detail makes fewer, thicker layers")
        XCTAssertLessThanOrEqual(thicker.thickest, thicker.maximum + 1e-9, "Never past the nozzle's limit")
        await session.reset()
        XCTAssertEqual(session.profile?.layers, original.layers)
        XCTAssertEqual(model.objects.first?.adaptiveLayers, false)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Reset Layer Height")
    }
}
