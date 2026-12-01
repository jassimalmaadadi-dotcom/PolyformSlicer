import XCTest
import simd
@testable import Studio

/// Cut by plane (desktop GLGizmoAdvancedCut, planar): the plane, the tool's
/// rules and a cut through the real engine.
final class StudioCutTests: XCTestCase {
    func testPlaneTurnsLikeTheEngine() {
        let flat = StudioCutPlane(center: SIMD3(10, 10, 5))
        XCTAssertEqual(flat.normal.z, 1, accuracy: 1e-12)
        XCTAssertTrue(flat.isHorizontal)
        XCTAssertGreaterThan(flat.side(SIMD3(10, 10, 6)), 0, "Above the plane is the upper part")
        // rotation_transform is Rz · Ry · Rx: 90° about X turns Z to −Y.
        let sideways = StudioCutPlane(center: .zero, rotation: SIMD3(90, 0, 0))
        XCTAssertEqual(sideways.normal.y, -1, accuracy: 1e-9)
        XCTAssertFalse(sideways.isHorizontal)
        let tilted = StudioCutPlane(center: .zero, rotation: SIMD3(0, 90, 0))
        XCTAssertEqual(tilted.normal.x, 1, accuracy: 1e-9)
        let outline = flat.outline(size: 20)
        XCTAssertEqual(outline.count, 4)
        XCTAssertTrue(outline.allSatisfy { $0.0.z == 5 && $0.1.z == 5 }, "A flat plane's outline lies at its height")
    }

    @MainActor
    func testSessionStartsLikeDesktopAndExplainsWhatsMissing() {
        let instance = StudioInstance(id: "i", offset: [0, 0, 0], rotation: [0, 0, 0], scale: [1, 1, 1],
                                      boundsMin: [0, 0, 0], boundsMax: [20, 20, 30])
        let object = StudioObject(id: "o", name: "Cube", instances: [instance], dimensions: [20, 20, 30])
        let session = StudioCutSession()
        XCTAssertEqual(session.blockedReason, "Select an object to cut")
        session.begin(object)
        XCTAssertEqual(session.height, 15, "The plane starts through the middle")
        XCTAssertEqual(session.upper, .placeOnCut, "Desktop places the upper part on its cut face")
        XCTAssertEqual(session.lower, .keep)
        XCTAssertTrue(session.keepUpper && session.keepLower && !session.cutToParts)
        XCTAssertNil(session.blockedReason)
        XCTAssertEqual(session.markers.segments.count, 4)
        XCTAssertEqual(session.tint.info, SIMD4<Float>(3, 1, 1, 0))
        session.keepUpper = false
        XCTAssertEqual(session.tint.info, SIMD4<Float>(3, 0, 1, 0), "A side that isn't kept is drawn dimmed")
        session.keepLower = false
        XCTAssertEqual(session.blockedReason, "Keep at least one part")
        session.cutToParts = true
        XCTAssertNil(session.blockedReason, "Cut to parts keeps both sides")
        session.height = 31
        XCTAssertEqual(session.blockedReason, "Move the plane into the object")
        session.reset()
        XCTAssertEqual(session.height, 15)
        XCTAssertTrue(session.keepUpper && session.keepLower && !session.cutToParts)
        session.begin(object)
        XCTAssertEqual(session.height, 15, "The same object keeps the plane")
    }

    @MainActor
    func testCutThroughTheEngineIsOneUndoStep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioCut-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        XCTAssertNil(model.error)
        let cube = try XCTUnwrap(model.objects.first)
        let session = StudioCutSession()
        session.begin(cube)
        session.height = (session.low.z) + 8
        let didCut = await session.perform(model: model)
        XCTAssertTrue(didCut)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2, "Both sides are kept")
        XCTAssertNotNil(model.selectedObject, "The first part is selected")
        XCTAssertNotEqual(model.selectedObjectID, cube.id)
        let heights = model.objects.compactMap { object -> Double? in
            guard let low = object.instances.first?.boundsMin, let high = object.instances.first?.boundsMax else { return nil }
            return high[2] - low[2]
        }.sorted()
        XCTAssertEqual(heights.count, 2)
        XCTAssertEqual(heights[0], 8, accuracy: 1e-3)
        XCTAssertEqual(heights[1], 12, accuracy: 1e-3)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Cut Cube")
        await model.undo()
        XCTAssertEqual(model.objects.map(\.id), [cube.id], "One undo brings the cube back")

        // A plane above the object is refused before the engine is asked.
        let again = try XCTUnwrap(model.objects.first)
        session.begin(again)
        session.height = session.high.z + 5
        let refused = await session.perform(model: model)
        XCTAssertFalse(refused)
        XCTAssertEqual(model.objects.count, 1)
    }

    /// Connectors: Add connectors, then Add at centre or a tap on the cut
    /// face places one; the engine reads the face; a plug cuts a hole in one
    /// part and leaves a peg on the other.
    @MainActor
    func testPlugConnectorThroughTheEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioCutPlug-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        let session = StudioCutSession()
        session.begin(cube)
        XCTAssertTrue(session.joints.isEmpty)
        XCTAssertFalse(session.tap(origin: SIMD3(0, 0, 100), direction: SIMD3(0, 0, -1)), "Taps place connectors only while editing them")
        session.editConnectors()
        XCTAssertTrue(session.editingConnectors)
        XCTAssertEqual(session.connectorType, .plug, "Desktop starts with a plug")
        let center = session.plane.center
        XCTAssertTrue(session.tap(origin: SIMD3(center.x + 3, center.y, 100), direction: SIMD3(0, 0, -1)))
        XCTAssertEqual(session.placedConnectors.first?.position.x ?? 0, center.x + 3, accuracy: 1e-6)
        XCTAssertFalse(session.tap(origin: SIMD3(center.x + 300, center.y, 100), direction: SIMD3(0, 0, -1)), "Off the object places nothing")

        await session.readSection(model: model)
        let face = try XCTUnwrap(session.currentSection, "The engine reads the cut face")
        XCTAssertEqual(face.islands.count, 1)
        XCTAssertEqual(StudioCutSection.area(face.islands[0].outline), 400, accuracy: 1e-3, "The cube's 20 mm square")
        XCTAssertEqual(session.overlay.face.count, 1, "The canvas shows the cut face")
        session.clearConnectors()
        session.addConnectorAtCentre()
        XCTAssertEqual(session.joints.first?.spot.x ?? 99, 0, accuracy: 1e-6, "The middle of the face")
        XCTAssertEqual(session.overlay.joints.first?.outline.count, 60, "A circle, checked at 60 points like desktop")
        XCTAssertNil(session.jointIssues.message)
        session.confirmConnectors()
        XCTAssertEqual(StudioCutCard.summary(session.joints), "1 plug")
        session.cutToParts = true
        XCTAssertEqual(session.blockedReason, "Turn off Cut to parts to use connectors")
        session.cutToParts = false
        let cut = await session.perform(model: model)
        XCTAssertTrue(cut)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2)
        let kinds = model.objects.flatMap(\.volumes).map(\.kind)
        XCTAssertEqual(kinds.filter { $0 == .negative }.count, 1, "A hole in one part")
        XCTAssertEqual(kinds.filter { $0 == .part }.count, 3, "…and a peg on the other")
    }

    /// Desktop's snap (with its gap and bulge) and thread connectors, and a
    /// frustum plug with tolerances, through the engine.
    @MainActor
    func testSnapAndThreadConnectorsThroughTheEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioCutSnap-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        let session = StudioCutSession()
        session.begin(cube)
        session.editConnectors()
        session.connectorShape = .square
        session.connectorType = .snap
        XCTAssertEqual(session.connectorShape, .circle, "Desktop: a snap is round")
        session.snapGap = 0.4; session.snapBulge = 0.25
        session.connectorSize = 6; session.connectorDepth = 5
        session.addConnectorAtCentre()
        XCTAssertEqual(session.joints.first?.snapBulge, 0.25)
        let snapped = await session.perform(model: model)
        XCTAssertTrue(snapped, model.error ?? "")
        XCTAssertEqual(model.objects.flatMap(\.volumes).filter { $0.kind == .negative }.count, 1, "The snap's hole")
        await model.undo()

        let again = try XCTUnwrap(model.objects.first)
        session.begin(again)
        session.reset()
        session.editConnectors()
        session.connectorType = .thread
        let center = session.plane.center
        _ = session.tap(origin: SIMD3(center.x - 5, center.y, 100), direction: SIMD3(0, 0, -1))
        session.deselect()
        session.connectorType = .plug
        XCTAssertEqual(session.joints.first?.type, .plug, "With none selected, the panel changes every connector")
        session.select(0)
        session.connectorType = .thread
        _ = session.tap(origin: SIMD3(center.x + 5, center.y, 100), direction: SIMD3(0, 0, -1))
        session.select(1)
        session.connectorType = .plug
        session.connectorStyle = .frustum
        session.sizeTolerance = 0.4; session.depthTolerance = 1.5
        XCTAssertEqual(session.joints.map(\.type), [.thread, .plug])
        XCTAssertEqual(session.joints.map(\.style), [.prism, .frustum])
        let threaded = await session.perform(model: model)
        XCTAssertTrue(threaded, model.error ?? "")
        XCTAssertEqual(model.objects.flatMap(\.volumes).filter { $0.kind == .negative }.count, 2, "Two holes")
    }

    /// The connectors panel edits the selected connector (or all when none is
    /// selected); Remove, Select all and Cancel follow desktop.
    @MainActor
    func testConnectorsPanelEditsTheSelection() {
        let session = cubeSession()
        let down = SIMD3<Double>(0, 0, -1)
        session.editConnectors()
        XCTAssertTrue(session.tap(origin: SIMD3(13, 10, 100), direction: down))
        XCTAssertTrue(session.tap(origin: SIMD3(7, 10, 100), direction: down))
        XCTAssertEqual(session.joints.count, 2)
        session.connectorSize = 5
        XCTAssertEqual(session.joints.map(\.size), [5, 5], "None selected: the change is for all")
        XCTAssertTrue(session.tap(origin: SIMD3(13.5, 10, 100), direction: down), "A tap on a connector selects it")
        XCTAssertEqual(session.selected, [0])
        session.connectorType = .dowel
        XCTAssertEqual(session.joints.map(\.type), [.dowel, .plug], "Only the selected one changes")
        XCTAssertTrue(session.tap(origin: SIMD3(13, 10, 100), direction: down), "Tapping it again lets it go")
        XCTAssertTrue(session.selected.isEmpty)
        session.connectorShape = .hexagon
        session.connectorType = .snap
        XCTAssertTrue(session.joints.allSatisfy { $0.type == .snap && $0.shape == .circle && $0.style == .prism })
        session.selectAll()
        XCTAssertEqual(session.selected, [0, 1])
        session.select(1)
        session.removeSelected()
        XCTAssertEqual(session.joints.count, 1)
        XCTAssertEqual(session.joints.first?.spot.x ?? 0, 3, accuracy: 1e-9)
        session.cancelConnectors()
        XCTAssertTrue(session.joints.isEmpty, "Cancel puts back what was there before editing")
        XCTAssertFalse(session.editingConnectors)

        session.keepUpper = false
        XCTAssertFalse(session.canEditConnectors, "Desktop: connectors need both parts kept")
        session.keepUpper = true
        session.dovetail = true
        XCTAssertFalse(session.canEditConnectors)
    }

    /// Desktop's checks: out of the cut contour, out of the object, overlapping.
    @MainActor
    func testConnectorChecksFollowDesktop() throws {
        let session = cubeSession()
        let key = try XCTUnwrap(session.sectionKey)
        let square: [SIMD2<Double>] = [SIMD2(-10, -10), SIMD2(10, -10), SIMD2(10, 10), SIMD2(-10, 10)]
        session.section = StudioCutSection(islands: [.init(outline: square)], key: key)
        session.editConnectors()
        let down = SIMD3<Double>(0, 0, -1)
        XCTAssertTrue(session.tap(origin: SIMD3(19.5, 10, 100), direction: down))
        var issues = session.jointIssues
        XCTAssertEqual(issues.outsideFace, 1, "Its edge pokes out of the face")
        XCTAssertEqual(issues.message, "Invalid connectors detected:\n– 1 connector is out of cut contour")
        XCTAssertEqual(session.blockedReason, "Move or remove the connectors marked in red")
        XCTAssertEqual(session.overlay.joints.first?.mark, .invalid)
        XCTAssertFalse(session.tap(origin: SIMD3(35, 10, 100), direction: down), "Off the face places nothing")
        session.clearConnectors()
        XCTAssertTrue(session.tap(origin: SIMD3(10, 10, 100), direction: down))
        XCTAssertTrue(session.tap(origin: SIMD3(12, 10, 100), direction: down))
        issues = session.jointIssues
        XCTAssertTrue(issues.overlap)
        XCTAssertEqual(issues.invalid, [0, 1])
        session.clearConnectors()
        session.height = session.high.z - 1
        session.section = StudioCutSection(islands: [.init(outline: square)], key: try XCTUnwrap(session.sectionKey))
        session.addConnectorAtCentre()
        XCTAssertEqual(session.jointIssues.outsideObject, 1, "A 3 mm peg 1 mm under the top")
        session.connectorDepth = 1
        XCTAssertNil(session.jointIssues.message)
        XCTAssertNil(session.blockedReason)
        session.height = 15
        XCTAssertNil(session.currentSection, "A face read for another plane isn't used")
    }

    /// Middle of geometry: a tap lands in the middle of its piece of the face.
    @MainActor
    func testMiddleOfGeometryAndTheSection() throws {
        let json: [String: Any] = ["polygons": [
            ["outline": [[-10, -4], [-2, -4], [-2, 4], [-10, 4]], "holes": [Any]()],
            ["outline": [[2, -4], [10, -4], [10, 4], [2, 4]], "holes": [[[5, -1], [7, -1], [7, 1], [5, 1]]]],
        ]]
        let session = cubeSession()
        let section = try XCTUnwrap(StudioCutSection(json: json, key: try XCTUnwrap(session.sectionKey)))
        XCTAssertEqual(section.islands.count, 2)
        XCTAssertEqual(section.island(containing: SIMD2(-5, 0)), 0)
        XCTAssertNil(section.island(containing: SIMD2(6, 0)), "In the hole")
        XCTAssertEqual(section.island(containing: SIMD2(9, 3)), 1)
        let middle = try XCTUnwrap(section.middle(of: 0))
        XCTAssertEqual(middle.x, -6, accuracy: 1e-9); XCTAssertEqual(middle.y, 0, accuracy: 1e-9)
        session.section = section
        session.editConnectors()
        session.middleOfGeometry = true
        XCTAssertTrue(session.tap(origin: SIMD3(10 - 8, 10 + 3, 100), direction: SIMD3(0, 0, -1)))
        XCTAssertEqual(session.joints.first?.spot.x ?? 0, -6, accuracy: 1e-9, "The middle of the piece tapped")
        XCTAssertEqual(session.joints.first?.spot.y ?? 9, 0, accuracy: 1e-9)
    }

    /// Flip turns the plane over and leaves connectors where they are;
    /// Movement slides a tilted plane along its normal.
    @MainActor
    func testFlipAndMovement() {
        let session = cubeSession()
        session.editConnectors()
        session.addConnectorAtCentre()
        _ = session.tap(origin: SIMD3(14, 12, 100), direction: SIMD3(0, 0, -1))
        let before = session.placedConnectors.map(\.position)
        session.flip()
        XCTAssertEqual(session.rotation.x, 180, accuracy: 1e-9)
        XCTAssertEqual(session.plane.normal.z, -1, accuracy: 1e-9, "The upper part is now below")
        for (a, b) in zip(before, session.placedConnectors.map(\.position)) { XCTAssertLessThan(simd_distance(a, b), 1e-9) }

        session.rotation = SIMD3(30, 20, 10)
        let normal = session.plane.normal
        session.flip()
        XCTAssertLessThan(simd_distance(session.plane.normal, -normal), 1e-9)
        let turned = StudioCutPlane(center: .zero, rotation: SIMD3(-35, 50, 120))
        let angles = StudioCutPlane.angles(of: turned.matrix)
        XCTAssertLessThan(simd_distance(StudioCutPlane(center: .zero, rotation: angles).normal, turned.normal), 1e-9)

        session.rotation = SIMD3(90, 0, 0)
        XCTAssertEqual(session.offsetRange.lowerBound, -10, accuracy: 1e-9)
        XCTAssertEqual(session.offsetRange.upperBound, 10, accuracy: 1e-9)
        let middle = session.center
        session.offset = 5
        XCTAssertEqual(session.center.y, middle.y - 5, accuracy: 1e-9, "Along the normal (−Y)")
        XCTAssertEqual(session.offset, 5, accuracy: 1e-9)
    }

    /// Desktop's cut by line: the plane holds the drawn line and the view
    /// direction; a line beside the object changes nothing.
    /// Face: a tap on the front face lays the plane on it, facing out; Movement
    /// then brings it into the object. A point off the object changes nothing.
    @MainActor
    func testFaceLaysThePlaneOnIt() {
        let session = cubeSession()
        session.pickingFace = true
        XCTAssertTrue(session.pickFace(point: SIMD3(10, 0, 15), normal: SIMD3(0, -1, 0)))
        XCTAssertFalse(session.pickingFace, "One face per tap of Face")
        XCTAssertLessThan(simd_distance(session.plane.normal, SIMD3(0, -1, 0)), 1e-9)
        XCTAssertEqual(session.center, SIMD3(10, 0, 15))
        XCTAssertNotNil(session.blockedReason, "Flush with the face it doesn't cross the object yet")
        session.offset -= 5
        XCTAssertNil(session.blockedReason, "Moved 5 mm in, it cuts")
        XCTAssertFalse(session.pickFace(point: SIMD3(100, 100, 100), normal: SIMD3(0, 0, 1)))
    }

    @MainActor
    func testCutByLine() {
        let session = cubeSession()
        let down = SIMD3<Double>(0, 0, -1)
        session.drawingLine = true
        // Looking straight down, a line along Y at x = 5.
        XCTAssertTrue(session.cut(byLineFrom: (SIMD3(5, -5, 100), down), to: (SIMD3(5, 25, 100), down)))
        XCTAssertFalse(session.drawingLine, "One line per tap of By line")
        XCTAssertLessThan(simd_distance(session.plane.normal, SIMD3(-1, 0, 0)), 1e-9)
        XCTAssertEqual(session.center.x, 5, accuracy: 1e-9, "Through the line, level with the object's middle")
        XCTAssertEqual(session.center.z, 15, accuracy: 1e-9)
        XCTAssertNil(session.blockedReason)
        let before = (session.center, session.rotation)
        XCTAssertFalse(session.cut(byLineFrom: (SIMD3(35, -5, 100), down), to: (SIMD3(35, 25, 100), down)))
        XCTAssertEqual(session.message, "The line doesn't cross the object. Draw it across the object.")
        XCTAssertEqual(session.center, before.0); XCTAssertEqual(session.rotation, before.1)
        XCTAssertFalse(session.cut(byLineFrom: (SIMD3(5, 5, 100), down), to: (SIMD3(5, 5, 100), down)), "A dot is no line")
        let tilted = StudioCutSession.rotation(to: simd_normalize(SIMD3(1, 1, 1)))
        XCTAssertLessThan(simd_distance(tilted * SIMD3(0, 0, 1), simd_normalize(SIMD3(1, 1, 1))), 1e-12)
    }

    /// A 20 × 20 × 30 mm box at the origin, picked up by a fresh session.
    @MainActor
    private func cubeSession() -> StudioCutSession {
        let instance = StudioInstance(id: "i", offset: [0, 0, 0], rotation: [0, 0, 0], scale: [1, 1, 1],
                                      boundsMin: [0, 0, 0], boundsMax: [20, 20, 30])
        let session = StudioCutSession()
        session.begin(StudioObject(id: "o", name: "Box", instances: [instance], dimensions: [20, 20, 30]))
        return session
    }

    /// Dovetail: desktop's starting groove from the object's size, and a cut
    /// through the engine whose tongue reaches into the other part.
    @MainActor
    func testDovetailThroughTheEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioCutDovetail-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        let session = StudioCutSession()
        session.begin(cube)
        XCTAssertEqual(session.grooveDepth, 1, "Desktop's depth: half of a thirtieth of the size sum, at least 1 mm")
        XCTAssertEqual(session.grooveWidth, 4)
        session.editConnectors()
        session.addConnectorAtCentre()
        session.dovetail = true
        XCTAssertTrue(session.joints.isEmpty, "Dovetail has no connectors")
        XCTAssertFalse(session.editingConnectors)
        XCTAssertEqual(session.grooveDepthTolerance, 0.1, "Desktop's groove tolerance")
        session.upper = .keep
        session.grooveDepth = 3; session.grooveWidth = 8
        let cut = await session.perform(model: model)
        XCTAssertTrue(cut)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2)
        let heights = model.objects.map { $0.dimensions[2] }
        XCTAssertGreaterThan(heights.reduce(0, +), 21.5, "The tongue reaches into the other part: \(heights)")
    }

    /// Desktop's part selection: pieces read from the engine's JSON, which
    /// side each is on, and a tap picking the piece under the finger.
    func testPiecesFollowDesktopsPartSelection() throws {
        let key = StudioCutSessionKey(objectID: "o", instanceID: "i", low: .zero, high: SIMD3(10, 10, 10), center: SIMD3(5, 5, 5), rotation: .zero)
        // A flat square at z = 10 (upper), one at z = 0 (lower), and a big lower piece sent without triangles.
        let top: [Double] = [0, 0, 10, 10, 0, 10, 10, 10, 10, 0, 0, 10, 10, 10, 10, 0, 10, 10]
        let bottom: [Double] = top.enumerated().map { $0.offset % 3 == 2 ? 0 : $0.element }
        let json: [String: Any] = ["pieces": [
            ["upper": true, "triangles": 2, "volume_mm3": 100, "min": [0, 0, 10], "max": [10, 10, 10], "vertices": top],
            ["upper": false, "triangles": 2, "volume_mm3": 100, "min": [0, 0, 0], "max": [10, 10, 0], "vertices": bottom],
            ["upper": false, "triangles": 50000, "volume_mm3": 9000, "min": [20, 0, 0], "max": [40, 20, 5], "vertices": [Double]()],
            ["upper": true, "modifier": true, "triangles": 12, "volume_mm3": 8, "min": [0, 0, 0], "max": [1, 1, 1], "vertices": [Double]()],
        ]]
        var pieces = try XCTUnwrap(StudioCutPieces(json: json, key: key))
        XCTAssertEqual(pieces.solid, [0, 1, 2], "Modifiers go with their parts")
        XCTAssertTrue(pieces.assignable)
        XCTAssertFalse(pieces.moved)
        // Straight down onto the top square.
        XCTAssertEqual(pieces.piece(origin: SIMD3(5, 5, 50), direction: SIMD3(0, 0, -1), surface: SIMD3(5, 5, 10)), 0)
        // The big piece has no triangles: its box holds the touched point.
        XCTAssertEqual(pieces.piece(origin: SIMD3(30, 10, 50), direction: SIMD3(0, 0, -1), surface: SIMD3(30, 10, 5)), 2)
        pieces.flip(0)
        XCTAssertTrue(pieces.moved)
        XCTAssertTrue(pieces.oneSided, "Everything below now")
        pieces.flip(3)
        XCTAssertEqual(pieces.sides[3], true, "A modifier doesn't move on its own")
        pieces.restore()
        XCTAssertFalse(pieces.moved)
        let pair = StudioCutPieces(pieces: Array(pieces.pieces.prefix(2)), key: key)
        XCTAssertFalse(pair.assignable, "One piece on each side: nothing to move")
    }

    /// Through the engine: a cube with a second cube part beside it, cut at
    /// 8 mm, makes four pieces; moving the small cube's top below keeps that
    /// cube whole in the lower object.
    @MainActor
    func testMovedPieceThroughTheEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioCutPieces-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.addShape(.cube, size: 20)
        let cube = try XCTUnwrap(model.objects.first)
        await model.addVolume(.part, shape: .cube, to: cube)
        XCTAssertNil(model.error)
        let object = try XCTUnwrap(model.objects.first)
        let session = StudioCutSession()
        session.begin(object)
        session.height = session.low.z + 8
        await session.findPieces(model: model)
        let pieces = try XCTUnwrap(session.currentPieces, session.message ?? "")
        XCTAssertEqual(pieces.solid.count, 4)
        XCTAssertTrue(pieces.pieces.allSatisfy { !$0.vertices.isEmpty }, "Small pieces come with their triangles")
        let top = try XCTUnwrap(pieces.solid.filter { pieces.pieces[$0].upper }.min { pieces.pieces[$0].volume < pieces.pieces[$1].volume })
        let piece = pieces.pieces[top], middle = (piece.low + piece.high) / 2
        XCTAssertTrue(session.tapPiece(origin: SIMD3(middle.x, middle.y, piece.high.z + 50), direction: SIMD3(0, 0, -1),
                                       surface: SIMD3(middle.x, middle.y, piece.high.z)))
        XCTAssertEqual(session.currentPieces?.sides[top], false)
        session.cutToParts = true
        XCTAssertEqual(session.blockedReason, "Moving pieces makes two objects. Turn off Cut to parts.")
        session.cutToParts = false
        XCTAssertNil(session.blockedReason)
        let didCut = await session.perform(model: model)
        XCTAssertTrue(didCut, model.error ?? "")
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertTrue(model.objects.contains { abs($0.dimensions[2] - 20) < 1e-3 }, "The small cube stays whole: \(model.objects.map { $0.dimensions })")
        await model.undo()
        XCTAssertEqual(model.objects.count, 1, "One undo brings the object back")
        // Moving the plane leaves the pieces behind.
        session.begin(try XCTUnwrap(model.objects.first))
        session.height += 1
        XCTAssertNil(session.currentPieces)
    }
}
