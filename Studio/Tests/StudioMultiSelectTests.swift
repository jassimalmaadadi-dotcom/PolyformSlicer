import CoreGraphics
import XCTest
import simd
@testable import Studio

/// Multi-select (spec lay-on-face-and-multiselect §2): the selection list,
/// its primary, and group edits through the real engine, each one undo step.
final class StudioMultiSelectTests: XCTestCase {
    @MainActor
    private func modelWithShapes(_ count: Int) async throws -> (StudioModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioMultiSelect-" + UUID().uuidString, isDirectory: true)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        for _ in 0..<count { await model.addShape(.cube, size: 10) }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, count)
        return (model, root)
    }

    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    func testRotationGeometryCacheUsesImmutableBuffersOwnerAndEveryPart() throws {
        var cache = StudioRotationGeometryCache()
        let owner = UUID(), pose = StudioPlacementPose.identity
        let vertices: [Float] = [0,0,0, 0,0,1, 1,0,0, 0,0,1, 0,1,0, 0,0,1]
        let first = StudioRotationGeometryCache.Source(id: "part", volumeID: "volume", vertices: vertices, pose: pose)
        cache.retain(owner: owner, keys: ["object/instance1", "object/instance2"])
        let initial = try XCTUnwrap(cache.geometry(key: "object/instance1", sources: [first], sampled: false))
        let again = try XCTUnwrap(cache.geometry(key: "object/instance1", sources: [first], sampled: false))
        XCTAssertEqual(cache.buildCount, 1)
        XCTAssertTrue(initial.localPoints.withUnsafeBufferPointer { a in again.localPoints.withUnsafeBufferPointer { a.baseAddress == $0.baseAddress } })
        _ = cache.geometry(key: "object/instance2", sources: [first], sampled: false)
        XCTAssertEqual(cache.buildCount, 2, "Instances have separate exact original bases")
        var changed = vertices; changed[0] = 3
        let sameLabelNewGeometry = StudioRotationGeometryCache.Source(id: first.id, volumeID: first.volumeID, vertices: changed, pose: pose)
        let rebuilt = try XCTUnwrap(cache.geometry(key: "object/instance1", sources: [sameLabelNewGeometry], sampled: false))
        XCTAssertEqual(cache.buildCount, 3); XCTAssertNotEqual(rebuilt.localPoints, initial.localPoints)
        _ = cache.geometry(key: "object/instance1", sources: [sameLabelNewGeometry], sampled: true)
        XCTAssertEqual(cache.buildCount, 4)
        let secondPart = StudioRotationGeometryCache.Source(id: "second", volumeID: "volume2", vertices: vertices, pose: pose)
        _ = cache.geometry(key: "object/instance1", sources: [sameLabelNewGeometry, secondPart], sampled: true)
        XCTAssertEqual(cache.buildCount, 5, "Part membership is geometry identity too")
        cache.retain(owner: owner, keys: ["object/instance1"]); XCTAssertEqual(cache.entryCount, 1)
        cache.retain(owner: UUID(), keys: ["object/instance1"]); XCTAssertEqual(cache.entryCount, 0)
        _ = cache.geometry(key: "object/instance1", sources: [first], sampled: false)
        XCTAssertEqual(cache.buildCount, 6, "Equal labels/storage in a new project cannot reuse the prior owner's entry")
        let unrelatedBasis = StudioRotationGeometryCache.Source(id: "other", volumeID: "volume3", vertices: vertices,
            pose: .init(offset: SIMD3(10, 0, 0), rotation: .zero, scale: SIMD3(repeating: 1)))
        XCTAssertNil(cache.geometry(key: "object/instance1", sources: [first, unrelatedBasis], sampled: false),
                     "An unknown mixed basis must not return an old or falsely merged geometry")
    }

    @MainActor func testRealRotationGeometryReusesOriginalPointsAcrossMovesXYZTurnsAndScale() async throws {
        let (model, root) = try await modelWithShapes(2)
        defer { try? FileManager.default.removeItem(at: root) }
        model.selectAllObjects()
        let initial = model.viewportRotationTargets
        XCTAssertEqual(initial.count, 2)
        let builds = model.diagnosticRotationGeometryBuildCount
        XCTAssertEqual(model.diagnosticRotationGeometryEntryCount, 2)
        let moved = await model.moveSelection(by: SIMD2(1, 0)); XCTAssertTrue(moved); XCTAssertNil(model.error)
        let afterGroupMove = model.viewportRotationTargets
        XCTAssertEqual(model.diagnosticRotationGeometryBuildCount, builds, "A group move must not rebuild the vertex Set or handedness")
        for (before, after) in zip(initial, afterGroupMove) {
            XCTAssertEqual(before.key, after.key)
            XCTAssertEqual(before.context.geometry?.localPoints, after.context.geometry?.localPoints)
        }
        let object = try XCTUnwrap(model.objects.first); model.selectObject(object.id)
        let first = try XCTUnwrap(model.viewportRotationTargets.first)
        let originalPoints = try XCTUnwrap(first.context.geometry).localPoints
        XCTAssertEqual(model.diagnosticRotationGeometryEntryCount, 1, "Only the current selection is retained")
        for axis in 0..<3 {
            await model.rotateSelection(byDegrees: 17, axis: axis); XCTAssertNil(model.error)
            let current = try XCTUnwrap(model.viewportRotationTargets.first)
            XCTAssertEqual(model.diagnosticRotationGeometryBuildCount, builds)
            XCTAssertEqual(try XCTUnwrap(current.context.geometry).localPoints, originalPoints)
            XCTAssertEqual(current.context.pose, StudioPlacementPose(instance: model.objects.first(where: { $0.id == object.id })?.instances.first))
            let native = try XCTUnwrap(model.objects.first(where: { $0.id == object.id })?.instances.first?.reportedPlacementBox)
            XCTAssertEqual(try XCTUnwrap(current.context.box), native, "The current authoritative native bounds remain live")
        }
        await model.scaleSelection(by: 1.01); XCTAssertNil(model.error)
        XCTAssertEqual(model.viewportRotationTargets.first?.context.geometry?.localPoints, originalPoints)
        XCTAssertEqual(model.diagnosticRotationGeometryBuildCount, builds)
        let expected = model.meshes.flatMap(\.vertices)
        await model.undo(); XCTAssertNil(model.error)
        let afterUndo = model.viewportRotationTargets
        XCTAssertGreaterThan(model.diagnosticRotationGeometryBuildCount, builds, "A restored full source must invalidate original-buffer identity")
        XCTAssertEqual(afterUndo.count, 1)
        await model.redo(); XCTAssertNil(model.error)
        _ = model.viewportRotationTargets
        let recovered = model.meshes.flatMap(\.vertices)
        XCTAssertEqual(recovered.count, expected.count)
        for (a,b) in zip(recovered,expected) { XCTAssertEqual(a,b,accuracy:0.002) }
        let beforeMirror = model.diagnosticRotationGeometryBuildCount
        await model.mirror(try XCTUnwrap(model.selectedObject), axis: 0); XCTAssertNil(model.error)
        let mirrored = try XCTUnwrap(model.viewportRotationTargets.first)
        XCTAssertGreaterThan(model.diagnosticRotationGeometryBuildCount, beforeMirror)
        XCTAssertTrue(mirrored.context.pose.isMirrored); XCTAssertNil(mirrored.context.blocked)
        await model.newProject(); XCTAssertNil(model.error)
        XCTAssertTrue(model.viewportRotationTargets.isEmpty); XCTAssertEqual(model.diagnosticRotationGeometryEntryCount, 0)
    }
    #endif

    /// Desktop's rectangle selection: objects whose screen box the rectangle touches.
    func testRectangleSelectionTakesTouchedObjectsOnce() {
        let screens: [(id: String, rect: CGRect)] = [("a", CGRect(x: 0, y: 0, width: 50, height: 50)),
                                                     ("b", CGRect(x: 200, y: 0, width: 50, height: 50)),
                                                     ("a", CGRect(x: 60, y: 0, width: 10, height: 10))]
        XCTAssertEqual(StudioBoxSelection.objects(in: CGRect(x: 40, y: 40, width: 30, height: 30), screens: screens), ["a"])
        XCTAssertEqual(StudioBoxSelection.objects(in: CGRect(x: -10, y: -10, width: 400, height: 100), screens: screens), ["a", "b"])
        XCTAssertEqual(StudioBoxSelection.objects(in: CGRect(x: 10, y: 10, width: 2, height: 2), screens: screens), [], "A tiny drag selects nothing")
    }

    @MainActor
    func testAddingToTheSelectionKeepsWhatIsSelected() async throws {
        let (model, root) = try await modelWithShapes(3)
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = model.objects.map(\.id)
        model.selectObject(ids[0])
        model.addToSelection([ids[1], ids[0], "missing"])
        XCTAssertEqual(model.selectedObjectIDs, [ids[0], ids[1]])
        XCTAssertEqual(model.selectedObjectID, ids[1])
    }

    @MainActor
    func testSelectionKeepsAPrimaryAndTogglesMembers() async throws {
        let (model, root) = try await modelWithShapes(3)
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = model.objects.map(\.id)
        model.selectObject(ids[0])
        XCTAssertEqual(model.selectedObjectIDs, [ids[0]])
        model.toggleSelection(ids[1])
        XCTAssertEqual(model.selectedObjectIDs, [ids[0], ids[1]])
        XCTAssertEqual(model.selectedObjectID, ids[1], "The last picked is the primary")
        XCTAssertTrue(model.isMultiSelection)
        XCTAssertEqual(model.selectionTitle, "2 Objects")
        model.toggleSelection(ids[1])
        XCTAssertEqual(model.selectedObjectIDs, [ids[0]])
        XCTAssertEqual(model.selectedObjectID, ids[0], "Removing the primary falls back to the one before")
        model.selectAllObjects()
        XCTAssertEqual(Set(model.selectedObjectIDs), Set(ids))
        XCTAssertEqual(model.selectedObjectIDs.last, ids[0], "Select All keeps the primary")
        model.selectObject(ids[2])
        XCTAssertEqual(model.selectedObjectIDs, [ids[2]], "A plain pick selects only that object")
        model.deselectAll()
        XCTAssertTrue(model.selectedObjectIDs.isEmpty)
        XCTAssertNil(model.selectedObjectID)
        model.toggleSelection("missing")
        XCTAssertTrue(model.selectedObjectIDs.isEmpty, "Unknown ids are ignored")
    }

    @MainActor
    func testGroupMoveCloneAndDeleteAreOneUndoStepEach() async throws {
        let (model, root) = try await modelWithShapes(3)
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = model.objects.map(\.id)
        model.selectObject(ids[0]); model.toggleSelection(ids[1])
        let before = Dictionary(uniqueKeysWithValues: model.objects.map { ($0.id, $0.instances[0].offset) })

        let moved = await model.moveSelection(by: SIMD2(5, -3))
        XCTAssertTrue(moved)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Move 2 Objects")
        for id in ids.prefix(2) {
            let offset = try XCTUnwrap(model.objects.first { $0.id == id }?.instances.first?.offset)
            XCTAssertEqual(offset[0], before[id]![0] + 5, accuracy: 1e-6)
            XCTAssertEqual(offset[1], before[id]![1] - 3, accuracy: 1e-6)
        }
        let third = try XCTUnwrap(model.objects.first { $0.id == ids[2] }?.instances.first?.offset)
        XCTAssertEqual(third, before[ids[2]]!, "An unselected object stays")
        XCTAssertEqual(model.selectedObjectIDs, [ids[0], ids[1]], "The selection survives the move")

        await model.cloneSelection()
        XCTAssertEqual(model.objects.count, 5)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Clone 2 Objects")
        XCTAssertEqual(model.selectedObjectIDs.count, 2, "The copies become the selection")
        XCTAssertTrue(Set(model.selectedObjectIDs).isDisjoint(with: ids), "…and they are new objects")

        await model.deleteSelection()
        XCTAssertEqual(model.objects.count, 3)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Delete 2 Objects")
        XCTAssertTrue(model.selectedObjectIDs.isEmpty, "Deleted objects leave the selection")
        await model.undo()
        XCTAssertEqual(model.objects.count, 5, "One undo brings both back")
    }

    @MainActor
    func testGroupFilamentPrintableAndPlate() async throws {
        let (model, root) = try await modelWithShapes(2)
        defer { try? FileManager.default.removeItem(at: root) }
        model.selectAllObjects()
        await model.setPrintableForSelection(false)
        XCTAssertTrue(model.objects.allSatisfy { !$0.printable })
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Exclude 2 Objects")
        await model.undo()
        XCTAssertTrue(model.objects.allSatisfy(\.printable))
        await model.orientSelection()
        XCTAssertNil(model.error)
        XCTAssertNotNil(model.selectionCenter)
        await model.setFilamentForSelection(99)
        XCTAssertNil(model.error, "A filament number past the project's is ignored")
    }

    @MainActor
    func testRotateToolKeepsGroupAndXYTurnsPreserveSpacingWithOneUndo() async throws {
        let (model, root) = try await modelWithShapes(2)
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = model.objects.map(\.id)
        model.selectObject(ids[0]); model.toggleSelection(ids[1])
        XCTAssertTrue(model.enterCanvasMode(.rotate))
        XCTAssertEqual(Set(model.selectedObjectIDs), Set(ids), "Rotate must keep the complete selection")
        XCTAssertNotNil(studioCanvasModeBlock(.rotate, workspace: .prepare, hasSelection: false, busy: false))
        for axis in [0, 1] {
            let targets = model.viewportRotationTargets
            XCTAssertEqual(targets.count, 2)
            let originals = targets.map { $0.context.pose }
            let spacing = simd_length(originals[0].offset - originals[1].offset)
            await model.rotateSelection(byDegrees: 30, axis: axis)
            XCTAssertNil(model.error)
            XCTAssertEqual(model.undoHistory.undoTitle, "Undo Rotate 2 Objects")
            let changed = model.viewportRotationTargets
            XCTAssertEqual(changed.count, 2)
            XCTAssertEqual(simd_length(changed[0].context.pose.offset - changed[1].context.pose.offset), spacing, accuracy: 0.001)
            let turn = StudioPlacementMath.axisRotation(axis: axis, degrees: 30)
            for index in originals.indices {
                XCTAssertTrue(StudioPlacementMath.isApproximatelyEqual(changed[index].context.pose.rotationMatrix,
                    turn * originals[index].rotationMatrix, tolerance: 0.0001))
            }
            XCTAssertEqual(try XCTUnwrap(StudioPrepareRotation.bounds(changed)).min.z, 0, accuracy: 0.001)
            await model.undo()
            XCTAssertNil(model.error)
            for (restored, original) in zip(model.viewportRotationTargets, originals) {
                XCTAssertLessThan(simd_length(restored.context.pose.offset - original.offset), 0.001)
                XCTAssertTrue(StudioPlacementMath.isApproximatelyEqual(restored.context.pose.rotationMatrix,
                    original.rotationMatrix, tolerance: 0.0001))
            }
        }
    }

    @MainActor
    private final class RotationQueueGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() { released = true; continuation?.resume(); continuation = nil }
    }

    @MainActor
    func testCapturedSingleAndGroupRotationRejectsEditAheadOfItInsideSerialLane() async throws {
        for count in [1, 2] {
            let (model, root) = try await modelWithShapes(count)
            defer { try? FileManager.default.removeItem(at: root) }
            model.selectAllObjects()
            let source = model.viewportRotationSource
            let changes = try XCTUnwrap(StudioPrepareRotation.plans(model.viewportRotationTargets, axis: 0, degrees: 35))
            let commit = StudioViewportRotationCommit(source: source, transforms: changes.map(\.transform))
            let gate = RotationQueueGate()
            var moved = false
            var afterMove: StudioViewportRotationSource?
            var recoveryAfterMove: Data?
            var undoAfterMove = ""
            // Hold the real lane before a real native edit. At rotation release
            // the old revision/pose are still published, so prequeue checks pass.
            let ahead = Task { try await model.lane.run(.edit, label: "Delayed move before rotation") {
                await gate.wait()
                moved = await model.moveSelection(by: SIMD2(17, 9))
                afterMove = model.viewportRotationSource
                recoveryAfterMove = try Data(contentsOf: root.appendingPathComponent("last-project.json"))
                undoAfterMove = model.undoHistory.undoTitle
            } }
            for _ in 0..<40 { await Task.yield() }
            XCTAssertTrue(model.lane.isWorking)
            let stale = Task { await model.commitViewportRotation(commit) }
            for _ in 0..<40 { await Task.yield() }
            XCTAssertEqual(model.lane.waitingKinds, [.edit], "The rotation must wait behind the unchanged, published source.")
            XCTAssertEqual(model.viewportRotationSource, source)
            gate.release()
            try await ahead.value
            let applied = await stale.value
            XCTAssertTrue(moved)
            XCTAssertFalse(applied, "A stale rotation cannot overwrite the edit that ran first.")
            XCTAssertEqual(model.viewportRotationSource, try XCTUnwrap(afterMove), "Neither revision nor any pose may be overwritten.")
            XCTAssertEqual(model.undoHistory.undoTitle, undoAfterMove, "Rejection must not add an undo step.")
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("last-project.json")), recoveryAfterMove)
            XCTAssertTrue(model.notice?.contains("selection changed") == true)
            await model.undo()
            XCTAssertNil(model.error)
            for (key, pose) in model.viewportRotationSource.poses {
                let original = try XCTUnwrap(source.poses[key])
                XCTAssertLessThan(simd_length(pose.offset - original.offset), 0.001,
                                  "One Undo still restores the real preceding move.")
            }
        }
    }

    @MainActor
    func testCapturedRotationRejectsSelectionChangeWithoutRevisionChange() async throws {
        let (model, root) = try await modelWithShapes(2)
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = model.objects.map(\.id)
        model.selectObject(ids[0])
        let source = model.viewportRotationSource
        let changes = try XCTUnwrap(StudioPrepareRotation.plans(model.viewportRotationTargets, axis: 1, degrees: 28))
        let commit = StudioViewportRotationCommit(source: source, transforms: changes.map(\.transform))
        model.selectObject(ids[1])
        let current = model.viewportRotationSource
        XCTAssertEqual(current.revision, source.revision)
        let applied = await model.commitViewportRotation(commit)
        XCTAssertFalse(applied)
        XCTAssertEqual(model.viewportRotationSource, current)
    }

    @MainActor
    func testCurrentCapturedSingleAndGroupRotationCommitsExactPreviewOnce() async throws {
        for count in [1, 2] {
            let (model, root) = try await modelWithShapes(count)
            defer { try? FileManager.default.removeItem(at: root) }
            model.selectAllObjects()
            let source = model.viewportRotationSource
            let changes = try XCTUnwrap(StudioPrepareRotation.plans(model.viewportRotationTargets, axis: 1, degrees: 32))
            let commit = StudioViewportRotationCommit(source: source, transforms: changes.map(\.transform))
            let applied = await model.commitViewportRotation(commit)
            XCTAssertTrue(applied, model.error ?? "")
            let after = model.viewportRotationSource
            for expected in changes {
                let actual = try XCTUnwrap(after.poses[expected.target.key])
                XCTAssertLessThan(simd_length(actual.offset - expected.plan.pose.offset), 0.001)
                XCTAssertTrue(StudioPlacementMath.isApproximatelyEqual(actual.rotationMatrix, expected.plan.pose.rotationMatrix, tolerance: 0.0001))
            }
            let replayed = await model.commitViewportRotation(commit)
            XCTAssertFalse(replayed, "A consumed source cannot apply the same captured gesture again.")
            XCTAssertEqual(model.viewportRotationSource, after)
            await model.undo()
            for (key, pose) in model.viewportRotationSource.poses {
                let original = try XCTUnwrap(source.poses[key])
                XCTAssertLessThan(simd_length(pose.offset - original.offset), 0.001)
                XCTAssertTrue(StudioPlacementMath.isApproximatelyEqual(pose.rotationMatrix, original.rotationMatrix, tolerance: 0.0001))
            }
        }
    }

    /// Turn by and Scale act on the group about its centre, one undo step each.
    @MainActor
    func testGroupTurnAndScaleAboutTheCentre() async throws {
        let (model, root) = try await modelWithShapes(2)
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = model.objects.map(\.id)
        model.selectObject(ids[0]); model.toggleSelection(ids[1])
        let center = try XCTUnwrap(model.selectionCenter)
        func offset(_ id: String) throws -> SIMD3<Double> {
            let value = try XCTUnwrap(model.objects.first { $0.id == id }?.instances.first?.offset)
            return SIMD3(value[0], value[1], value[2])
        }
        let before = try ids.map(offset)

        await model.rotateSelection(byDegrees: 90)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Rotate 2 Objects")
        for (index, id) in ids.enumerated() {
            let now = try offset(id)
            // A quarter turn: (x, y) − centre → (−y, x).
            XCTAssertEqual(now.x - center.x, -(before[index].y - center.y), accuracy: 1e-4)
            XCTAssertEqual(now.y - center.y, before[index].x - center.x, accuracy: 1e-4)
            let yaw = StudioPlacementMath.yawDegrees(StudioPlacementPose(instance: model.objects.first { $0.id == id }?.instances.first).rotationMatrix)
            XCTAssertEqual(yaw, 90, accuracy: 1e-4, "Each object turns as well")
        }
        let centered = try XCTUnwrap(model.selectionCenter)
        XCTAssertEqual(centered.x, center.x, accuracy: 0.01, "The group turns about its centre")

        let turned = try ids.map(offset)
        await model.scaleSelection(by: 2)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.undoHistory.undoTitle, "Undo Scale 2 Objects")
        for (index, id) in ids.enumerated() {
            let object = try XCTUnwrap(model.objects.first { $0.id == id })
            XCTAssertEqual(object.instances[0].scale[0], 2, accuracy: 1e-6)
            XCTAssertEqual(try offset(id).x - centered.x, (turned[index].x - centered.x) * 2, accuracy: 1e-4, "Gaps grow too")
            XCTAssertEqual(object.instances[0].boundsMin?[2] ?? -1, 0, accuracy: 1e-3, "Each stays on the plate")
        }
        await model.undo()
        XCTAssertEqual(try XCTUnwrap(model.objects.first { $0.id == ids[0] }).instances[0].scale[0], 1, accuracy: 1e-6, "One undo")
    }

    @MainActor
    /// Desktop's Delete all: every object can go, as one undo step.
    func testDeletingEveryObjectIsOneUndoStep() async throws {
        let (model, root) = try await modelWithShapes(2)
        defer { try? FileManager.default.removeItem(at: root) }
        model.selectAllObjects()
        await model.deleteSelection()
        XCTAssertNil(model.error)
        XCTAssertTrue(model.objects.isEmpty, "Every object is deleted")
        await model.undo()
        XCTAssertEqual(model.objects.count, 2, "One undo brings them all back")
    }
}

// DRAFT ONLY. Add as a new file in Studio/Tests after the source freeze is lifted.
// No source, project, build, simulator, or device changes were made for this draft.
// These tests host the production panel: they do not copy its field commit closure.
// Requires the paired boundary fix's read-only canvasFieldCommits.hasPending.
import SwiftUI
import UIKit
import XCTest
import simd
@testable import Studio

@MainActor final class StudioGroupRotationFieldBoundaryTests: XCTestCase {
    @MainActor private final class PanelHost {
        let window: UIWindow
        let previousWindow: UIWindow?
        let controller = StudioCanvasModeController()
        let measure = StudioMeasureSession()
        let layerHeight = StudioLayerHeightSession()
        let cut = StudioCutSession()
        let brimEars = StudioBrimEarsSession()

        init(model: StudioModel) throws {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            previousWindow = scene.windows.first(where: \.isKeyWindow)
            window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView:
                StudioCanvasModePanel(model: model, controller: controller, measure: measure,
                                      layerHeight: layerHeight, cut: cut, brimEars: brimEars)
                    .frame(maxWidth: .infinity, maxHeight: .infinity))
            window.makeKeyAndVisible()
        }

        func field(_ identifier: String) -> UITextField? {
            descendants(window).compactMap { $0 as? UITextField }.first { $0.accessibilityIdentifier == identifier }
        }

        func close() {
            // A failed assertion must not turn teardown into an extra edit.
            StudioNumericField.cancelCompactEditing()
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }

        private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
    }

    @MainActor private final class LaneGate {
        let entered: XCTestExpectation
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        init(entered: XCTestExpectation) { self.entered = entered }
        func wait() async {
            entered.fulfill()
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() { released = true; continuation?.resume(); continuation = nil }
    }

    private func group() async throws -> (StudioModel, URL) {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioGroupFieldBoundary-" + UUID().uuidString)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        for _ in 0..<2 { await model.addShape(.cube, size: 10) }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2)
        // X rotation must move the group members about the group centre, not
        // merely turn two coincident cubes or two centres on the X axis.
        let second = try XCTUnwrap(model.objects.last)
        model.selectObject(second.id)
        let moved = await model.moveSelection(by: SIMD2(17, 29))
        XCTAssertTrue(moved)
        model.selectAllObjects()
        let targets = model.viewportRotationTargets
        XCTAssertEqual(targets.count, 2)
        XCTAssertGreaterThan(abs(targets[0].context.pose.offset.y - targets[1].context.pose.offset.y), 1)
        XCTAssertTrue(model.enterCanvasMode(.rotate))
        return (model, root)
    }

    private func focusWithPendingTwenty(_ host: PanelHost) async throws -> UITextField {
        let shown = expectation(for: NSPredicate { _, _ in
            guard let field = host.field("mode.rotate.x") else { return false }
            return field.window != nil && field.bounds.height > 0 && field.text == "0"
        }, evaluatedWith: nil)
        await fulfillment(of: [shown], timeout: 5)
        let field = try XCTUnwrap(host.field("mode.rotate.x"))
        let coordinator = try XCTUnwrap(field.delegate as? StudioNumericField.Coordinator)
        XCTAssertTrue(field.becomeFirstResponder())
        let focused = expectation(for: NSPredicate { _, _ in
            field.isFirstResponder && coordinator.parent.isFocused
        }, evaluatedWith: nil)
        await fulfillment(of: [focused], timeout: 3)
        field.text = "2"
        field.sendActions(for: .editingChanged)
        XCTAssertEqual(coordinator.parent.text, "2")
        field.text = "20" // Final native digit is pending; do not send Return or blur.
        XCTAssertEqual(coordinator.parent.text, "2")
        return field
    }

    private func poses(_ model: StudioModel) -> [String: StudioPlacementPose] {
        // Reading only the current selection would hide the lost-group bug.
        Dictionary(uniqueKeysWithValues: model.objects.flatMap { object in
            object.instances.map { (object.id + "\u{1}" + $0.id, StudioPlacementPose(instance: $0)) }
        })
    }

    private func assertPoses(_ actual: [String: StudioPlacementPose], equal expected: [String: StudioPlacementPose],
                             file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(Set(actual.keys), Set(expected.keys), file: file, line: line)
        for (key, before) in expected {
            let after = try XCTUnwrap(actual[key], file: file, line: line)
            XCTAssertLessThan(simd_length(after.offset - before.offset), 0.001, key + " position", file: file, line: line)
            XCTAssertTrue(StudioPlacementMath.isApproximatelyEqual(after.rotationMatrix, before.rotationMatrix, tolerance: 0.0001),
                          key + " rotation", file: file, line: line)
            XCTAssertLessThan(simd_length(after.scale - before.scale), 0.0001, key + " scale", file: file, line: line)
        }
    }

    private func drainNativeCallbacks() async {
        let drained = expectation(description: "Already queued native focus and view callbacks drain")
        DispatchQueue.main.async { DispatchQueue.main.async { drained.fulfill() } }
        await fulfillment(of: [drained], timeout: 3)
    }

    func testGroupRotateDoneCommitsPendingNativeX20OnceAndOneUndoRestoresBoth() async throws {
        try await checkBoundary(destination: .select)
    }

    func testGroupRotateToMoveCommitsPendingNativeX20BeforeNarrowingAndOneUndoRestoresBoth() async throws {
        try await checkBoundary(destination: .move)
    }

    private func checkBoundary(destination: StudioCanvasMode) async throws {
        let (model, root) = try await group()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = poses(model)
        let originalIDs = Set(model.selectedObjectIDs)
        let primary = try XCTUnwrap(model.selectedObjectID)
        let targets = model.viewportRotationTargets
        let beforeBounds = try XCTUnwrap(StudioPrepareRotation.bounds(targets))
        let plans = try XCTUnwrap(StudioPrepareRotation.plans(targets, axis: 0, degrees: 20))
        let expected = Dictionary(uniqueKeysWithValues: plans.map { ($0.target.key, $0.plan.pose) })
        let oldHistory = model.undoHistory.undoNames
        let oldRevision = model.documentRevision
        let host = try PanelHost(model: model)
        defer { host.close() }
        let field = try await focusWithPendingTwenty(host)
        XCTAssertEqual(poses(model), original, "Typing alone cannot edit either engine object")
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)

        if destination == .select { model.exitCanvasMode() } // Actual mode.done action.
        else { XCTAssertTrue(model.toggleCanvasMode(destination)) } // Actual tool.move action.
        XCTAssertFalse(field.isFirstResponder, "The mode action must finish the real native editor")
        let finished = expectation(for: NSPredicate { _, _ in
            model.documentRevision != oldRevision && !model.lane.isWorking &&
            !model.canvasFieldCommits.hasPending && model.canvasMode == destination
        }, evaluatedWith: nil)
        await fulfillment(of: [finished], timeout: 15)
        await drainNativeCallbacks()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.canvasMode, destination)
        XCTAssertEqual(Set(model.selectedObjectIDs), destination == .move ? Set([primary]) : originalIDs)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory + ["Rotate 2 Objects"], "Exactly one batch, after both targets were captured")
        let changed = poses(model)
        try assertPoses(changed, equal: expected)

        let turn = StudioPlacementMath.axisRotation(axis: 0, degrees: 20)
        let first = try XCTUnwrap(changed[targets[0].key])
        let second = try XCTUnwrap(changed[targets[1].key])
        let initialDelta = targets[1].context.pose.offset - targets[0].context.pose.offset
        XCTAssertLessThan(simd_length((second.offset - first.offset) - turn * initialDelta), 0.001,
                          "The full group remains rigid around its original centre")
        for target in targets {
            let actual = try XCTUnwrap(changed[target.key])
            XCTAssertTrue(StudioPlacementMath.isApproximatelyEqual(actual.rotationMatrix,
                turn * target.context.pose.rotationMatrix, tolerance: 0.0001), "Each member receives X20 once")
        }
        let boxes = try targets.map { target in
            let pose = try XCTUnwrap(changed[target.key])
            return try XCTUnwrap(target.context.geometry?.worldBox(for: pose))
        }
        let afterBounds = try XCTUnwrap(StudioPlacementBox.enclosing(boxes.flatMap { [$0.min, $0.max] }))
        XCTAssertEqual(afterBounds.center.x, beforeBounds.center.x, accuracy: 0.001)
        XCTAssertEqual(afterBounds.center.y, beforeBounds.center.y, accuracy: 0.001)
        XCTAssertEqual(afterBounds.min.z, 0, accuracy: 0.001, "Settle the complete group once")

        await model.undo() // Exactly one Undo, regardless of which object Move now selects.
        XCTAssertNil(model.error)
        try assertPoses(poses(model), equal: original)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)
        XCTAssertEqual(model.undoHistory.redoName, "Rotate 2 Objects")
    }

    func testSelectionChangeWhileGroupFieldCommitWaitsRejectsRotationAndDeferredMove() async throws {
        let (model, root) = try await group()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = poses(model), oldHistory = model.undoHistory.undoNames
        let originalRevision = model.documentRevision
        let ids = model.selectedObjectIDs
        let host = try PanelHost(model: model)
        defer { host.close() }
        _ = try await focusWithPendingTwenty(host)

        let gate = LaneGate(entered: expectation(description: "The real edit lane is held"))
        let ahead = Task { try await model.lane.run(.edit, label: "Hold before native group rotation") { await gate.wait() } }
        defer { gate.release() }
        await fulfillment(of: [gate.entered], timeout: 3)
        XCTAssertTrue(model.toggleCanvasMode(.move))
        let queued = expectation(for: NSPredicate { _, _ in model.lane.waitingKinds.contains(.edit) }, evaluatedWith: nil)
        await fulfillment(of: [queued], timeout: 3)
        XCTAssertEqual(model.canvasMode, .rotate, "Move is deferred until the field batch commits")
        XCTAssertEqual(model.selectedObjectIDs, ids, "Pending navigation cannot narrow the captured group")
        XCTAssertTrue(model.canvasFieldCommits.hasPending)

        model.selectObject(ids[0]) // A real selection change, with no revision change.
        XCTAssertEqual(model.documentRevision, originalRevision)
        gate.release()
        try await ahead.value
        let rejected = expectation(for: NSPredicate { _, _ in
            !model.lane.isWorking && !model.canvasFieldCommits.hasPending &&
            model.notice?.contains("selection changed") == true
        }, evaluatedWith: nil)
        await fulfillment(of: [rejected], timeout: 15)
        await drainNativeCallbacks()
        XCTAssertNotEqual(model.canvasMode, .move, "A rejected old commit cannot navigate the new selection")
        XCTAssertEqual(model.selectedObjectIDs, [ids[0]])
        XCTAssertEqual(model.documentRevision, originalRevision)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)
        try assertPoses(poses(model), equal: original)
    }

    func testAutomaticMultiselectExitCannotReopenDeferredMoveAfterAcceptedGroupRotation() async throws {
        let (model, root) = try await group()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = poses(model), oldHistory = model.undoHistory.undoNames
        let originalRevision = model.documentRevision
        let ids = model.selectedObjectIDs
        let plans = try XCTUnwrap(StudioPrepareRotation.plans(model.viewportRotationTargets, axis: 0, degrees: 20))
        let expected = Dictionary(uniqueKeysWithValues: plans.map { ($0.target.key, $0.plan.pose) })
        let host = try PanelHost(model: model)
        defer { host.close() }
        _ = try await focusWithPendingTwenty(host)

        let gate = LaneGate(entered: expectation(description: "The real edit lane is held before automatic exit"))
        let ahead = Task { try await model.lane.run(.edit, label: "Hold before native group rotation and automatic exit") {
            await gate.wait()
        } }
        defer { gate.release() }
        await fulfillment(of: [gate.entered], timeout: 3)
        XCTAssertTrue(model.toggleCanvasMode(.move))
        let queued = expectation(for: NSPredicate { _, _ in model.lane.waitingKinds.contains(.edit) }, evaluatedWith: nil)
        await fulfillment(of: [queued], timeout: 3)
        XCTAssertEqual(model.canvasMode, .rotate)
        XCTAssertEqual(model.selectedObjectIDs, ids)
        XCTAssertTrue(model.canvasFieldCommits.hasPending)

        // The production Select toggle performs exitCanvasMode(commitEditing: false).
        // It cancels obsolete navigation; the already accepted edit may finish
        // because its captured selection, revision, geometry and poses remain valid.
        model.toggleMultiSelectMode()
        XCTAssertEqual(model.canvasMode, .select)
        XCTAssertTrue(model.multiSelectMode)
        XCTAssertEqual(model.selectedObjectIDs, ids)
        gate.release()
        try await ahead.value
        let finished = expectation(for: NSPredicate { _, _ in
            model.documentRevision != originalRevision && !model.lane.isWorking && !model.canvasFieldCommits.hasPending
        }, evaluatedWith: nil)
        await fulfillment(of: [finished], timeout: 15)
        await drainNativeCallbacks()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.canvasMode, .select, "The old Move request cannot reopen after an automatic exit")
        XCTAssertTrue(model.multiSelectMode, "The user's later Select action remains authoritative")
        XCTAssertEqual(model.selectedObjectIDs, ids, "The canceled Move must not narrow the group later")
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory + ["Rotate 2 Objects"])
        try assertPoses(poses(model), equal: expected)

        await model.undo()
        try assertPoses(poses(model), equal: original)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)
    }
}

// An obsolete field completion cannot block the current selection’s Done.

@MainActor final class StudioCanvasFieldCommitCohortTests: XCTestCase {
    private typealias Context = StudioCanvasFieldCommitBoundary.Context

    private func contexts() -> (old: Context, current: Context) {
        let project = UUID()
        return (
            Context(workspace: .prepare, project: project, generation: 7, revision: 41,
                    selection: ["left", "right"], primary: "right"),
            Context(workspace: .prepare, project: project, generation: 7, revision: 41,
                    selection: ["right", "left"], primary: "left")
        )
    }

    func testSupersededFailureBeforeCurrentSuccessCannotDropCurrentDone() {
        checkSupersededFailure(oldFinishesFirst: true)
    }

    func testCurrentSuccessBeforeSupersededFailureCompletesDoneOnce() {
        checkSupersededFailure(oldFinishesFirst: false)
    }

    private func checkSupersededFailure(oldFinishesFirst: Bool) {
        let boundary = StudioCanvasFieldCommitBoundary()
        let source = contexts()
        XCTAssertEqual(Set(source.old.selection), Set(source.current.selection))
        XCTAssertEqual(source.old.revision, source.current.revision)
        XCTAssertNotEqual(source.old.primary, source.current.primary,
                          "The same two objects acquire a different primary without a document edit")
        var oldMoveRevisions: [UInt64] = []
        var currentDoneRevisions: [UInt64] = []

        let oldToken = boundary.begin(context: source.old)
        XCTAssertTrue(boundary.deferTransition(context: source.old) { oldMoveRevisions.append($0) })
        // The real selection change cancels the old destination while its
        // already accepted rotation remains outstanding under engine guards.
        boundary.cancelTransition()
        let currentToken = boundary.begin(context: source.current)
        XCTAssertTrue(boundary.deferTransition(context: source.current) { currentDoneRevisions.append($0) })
        XCTAssertTrue(boundary.hasPending)

        if oldFinishesFirst {
            boundary.finish(oldToken, applied: false, revision: 41)
            XCTAssertTrue(boundary.hasPending, "The valid current edit is still outstanding")
            XCTAssertTrue(oldMoveRevisions.isEmpty)
            XCTAssertTrue(currentDoneRevisions.isEmpty, "Done still waits for its own edit")
            boundary.finish(currentToken, applied: true, revision: 42)
        } else {
            boundary.finish(currentToken, applied: true, revision: 42)
            XCTAssertEqual(currentDoneRevisions, [42], "Done completes with its valid current edit")
            XCTAssertTrue(boundary.hasPending, "The old engine request is still tracked until it finishes")
            boundary.finish(oldToken, applied: false, revision: 41)
        }

        XCTAssertFalse(boundary.hasPending)
        XCTAssertTrue(oldMoveRevisions.isEmpty, "The canceled old Move never reopens")
        XCTAssertEqual(currentDoneRevisions, [42], "An obsolete rejection cannot suppress or repeat the current Done")
    }

    func testFailureWithinCurrentContextStillBlocksItsTransitionInEitherCompletionOrder() {
        for failureFinishesFirst in [true, false] {
            let boundary = StudioCanvasFieldCommitBoundary()
            let context = contexts().current
            var transitionRevisions: [UInt64] = []
            let failedToken = boundary.begin(context: context)
            let successfulToken = boundary.begin(context: context)
            XCTAssertTrue(boundary.deferTransition(context: context) { transitionRevisions.append($0) })

            if failureFinishesFirst {
                boundary.finish(failedToken, applied: false, revision: 41)
            } else {
                boundary.finish(successfulToken, applied: true, revision: 42)
            }
            XCTAssertTrue(boundary.hasPending)
            XCTAssertTrue(transitionRevisions.isEmpty, "One outstanding edit still owns this destination")

            if failureFinishesFirst {
                boundary.finish(successfulToken, applied: true, revision: 42)
            } else {
                boundary.finish(failedToken, applied: false, revision: 42)
            }
            XCTAssertFalse(boundary.hasPending)
            XCTAssertTrue(transitionRevisions.isEmpty, "A failure belonging to the current context must still block navigation")
        }
    }
}

@MainActor
extension StudioGroupRotationFieldBoundaryTests {
    func testSingleSelectionChangeDiscardsPendingNativeRotationBeforePanelRenders() async throws {
        try await checkSelectionOwnerCancellation(removingNonPrimary: false, lateEndAfterRender: false)
    }

    func testSingleSelectionChangeDiscardsLateNativeRotationAfterPanelRenders() async throws {
        try await checkSelectionOwnerCancellation(removingNonPrimary: false, lateEndAfterRender: true)
    }

    func testGroupMembershipChangeDiscardsPendingRotationBeforePanelRenders() async throws {
        try await checkSelectionOwnerCancellation(removingNonPrimary: true, lateEndAfterRender: false)
    }

    func testGroupMembershipChangeDiscardsLateRotationAfterPanelRenders() async throws {
        try await checkSelectionOwnerCancellation(removingNonPrimary: true, lateEndAfterRender: true)
    }

    private func checkSelectionOwnerCancellation(removingNonPrimary: Bool, lateEndAfterRender: Bool) async throws {
        let (model, root) = try await group()
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = model.objects.map(\.id)
        XCTAssertEqual(ids.count, 2)
        let first = ids[0], next = ids[1]
        if removingNonPrimary {
            XCTAssertEqual(Set(model.selectedObjectIDs), Set(ids))
            XCTAssertEqual(model.selectedObjectID, next)
        } else {
            model.selectObject(first)
            XCTAssertEqual(model.selectedObjectIDs, [first])
            XCTAssertEqual(model.selectedObjectID, first)
        }
        XCTAssertTrue(model.enterCanvasMode(.rotate))
        let original = poses(model)
        XCTAssertEqual(original.count, 2, "Both separated cube instances are checked, including the unselected one")
        let oldHistory = model.undoHistory.undoNames
        let oldRedo = model.undoHistory.redoName
        let oldRevision = model.documentRevision
        let host = try PanelHost(model: model)
        defer { host.close() }
        let oldField = try await focusWithPendingTwenty(host)
        let oldCoordinator = try XCTUnwrap(oldField.delegate as? StudioNumericField.Coordinator)
        XCTAssertEqual(oldField.text, "20")
        XCTAssertEqual(oldCoordinator.parent.text, "2", "The final native digit has not reached the binding")
        XCTAssertTrue(oldField.isFirstResponder)
        XCTAssertTrue(oldCoordinator.parent.isFocused)
        XCTAssertFalse(model.canvasFieldCommits.hasPending)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)
        try assertPoses(poses(model), equal: original)

        if removingNonPrimary {
            // Keep the primary unchanged: a primary-only observer or panel key
            // cannot protect this change of group membership.
            model.toggleSelection(first)
        } else {
            model.selectObject(next)
        }
        XCTAssertEqual(model.selectedObjectIDs, [next])
        XCTAssertEqual(model.selectedObjectID, next)
        XCTAssertEqual(model.canvasMode, .rotate)
        XCTAssertFalse(oldField.isFirstResponder, "The owner change must cancel native editing synchronously")
        XCTAssertFalse(model.canvasFieldCommits.hasPending)

        if !lateEndAfterRender {
            // No await between selection mutation and this late delegate event.
            // Cancellation must protect the render gap, before dismantling can.
            oldCoordinator.textFieldDidEndEditing(oldField)
        }

        let replacementShown = expectation(for: NSPredicate { _, _ in
            guard let field = host.field("mode.rotate.x"), field !== oldField,
                  let coordinator = field.delegate as? StudioNumericField.Coordinator else { return false }
            return field.window != nil && field.bounds.height > 0 && field.text == "0" &&
                coordinator.parent.text == "0" && !field.isFirstResponder &&
                !coordinator.parent.isFocused && !oldCoordinator.isActive
        }, evaluatedWith: nil)
        await fulfillment(of: [replacementShown], timeout: 5)
        let nextField = try XCTUnwrap(host.field("mode.rotate.x"))
        XCTAssertFalse(nextField === oldField, "Production selection identity must create a new native editor")
        XCTAssertFalse(oldCoordinator.isActive)
        if lateEndAfterRender {
            oldCoordinator.textFieldDidEndEditing(oldField)
        }
        await drainNativeCallbacks()

        // Do not assert the obsolete binding still holds "2": a redundant end
        // before dismantle may update old State, but must never commit it or
        // carry that State/focus into the new selection's editor.
        for axis in ["x", "y", "z"] {
            let field = try XCTUnwrap(host.field("mode.rotate." + axis))
            let coordinator = try XCTUnwrap(field.delegate as? StudioNumericField.Coordinator)
            XCTAssertEqual(field.text, "0", "The new owner's absolute " + axis + " rotation")
            XCTAssertEqual(coordinator.parent.text, "0")
            XCTAssertFalse(field.isFirstResponder)
            XCTAssertFalse(coordinator.parent.isFocused)
        }
        XCTAssertEqual(model.documentRevision, oldRevision)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)
        try assertPoses(poses(model), equal: original)

        // The production Done action must close the replacement panel without
        // turning the discarded old native text into a fresh edit of B.
        model.exitCanvasMode()
        let closed = expectation(for: NSPredicate { _, _ in
            model.canvasMode == .select && host.field("mode.rotate.x") == nil
        }, evaluatedWith: nil)
        await fulfillment(of: [closed], timeout: 5)
        await drainNativeCallbacks()
        let settled = expectation(for: NSPredicate { _, _ in
            !model.lane.isWorking && !model.canvasFieldCommits.hasPending
        }, evaluatedWith: nil)
        await fulfillment(of: [settled], timeout: 15)
        await drainNativeCallbacks()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.canvasMode, .select)
        XCTAssertEqual(model.selectedObjectIDs, [next])
        XCTAssertEqual(model.selectedObjectID, next)
        XCTAssertFalse(model.canvasFieldCommits.hasPending)
        XCTAssertEqual(model.documentRevision, oldRevision)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory, "Neither old A nor new B gains an Undo step")
        XCTAssertEqual(model.undoHistory.redoName, oldRedo)
        try assertPoses(poses(model), equal: original)
    }
}

@MainActor
extension StudioGroupRotationFieldBoundaryTests {
    func testAcceptedSingleRotationRetainsOriginalOwnerAcrossImmediateSelectionChange() async throws {
        let (model, root) = try await group()
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = model.objects.map(\.id)
        XCTAssertEqual(ids.count, 2)
        model.selectObject(ids[0])
        XCTAssertTrue(model.enterCanvasMode(.rotate))
        let source = try XCTUnwrap(model.selectedObject)
        let instance = try XCTUnwrap(source.instances.first)
        let sourceKey = source.id + "\u{1}" + instance.id
        let original = poses(model)
        XCTAssertEqual(original.count, 2)
        let oldHistory = model.undoHistory.undoNames
        let oldRevision = model.documentRevision
        let host = try PanelHost(model: model)
        defer { host.close() }
        let field = try await focusWithPendingTwenty(host)
        let coordinator = try XCTUnwrap(field.delegate as? StudioNumericField.Coordinator)
        let context = try XCTUnwrap(host.controller.context(model))
        var rotation = context.pose.rotation
        rotation.x = 20
        let plan = try XCTUnwrap(context.applying(StudioPlacementDraftValues(
            offset: context.pose.offset, offsetEdited: [false, false, false],
            rotation: rotation, scale: context.pose.scale, translate: .zero)))
        var expected = original
        expected[sourceKey] = plan.pose
        XCTAssertEqual(field.text, "20")
        XCTAssertEqual(coordinator.parent.text, "2", "The accepted end must consume the final native digit")
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.selectedObjectID, source.id)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)
        try assertPoses(poses(model), equal: original)

        // MainActor, with no await between these calls: the native end accepts
        // A's plan synchronously, but its unstructured apply Task cannot start
        // until after B is selected. Cancellation must not discard an accepted
        // edit, and the apply Task must not resolve B as that edit's target.
        let accepted = StudioNumericField.finishCompactEditing()
        model.selectObject(ids[1])
        XCTAssertTrue(accepted)
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertEqual(model.selectedObjectIDs, [ids[1]])
        XCTAssertEqual(model.documentRevision, oldRevision)

        let applied = expectation(for: NSPredicate { _, _ in
            model.documentRevision != oldRevision && !model.lane.isWorking &&
                !model.canvasFieldCommits.hasPending
        }, evaluatedWith: nil)
        await fulfillment(of: [applied], timeout: 15)
        await drainNativeCallbacks()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.selectedObjectIDs, [ids[1]])
        XCTAssertEqual(model.selectedObjectID, ids[1])
        XCTAssertEqual(model.undoHistory.undoNames.count, oldHistory.count + 1)
        XCTAssertEqual(Array(model.undoHistory.undoNames.prefix(oldHistory.count)), oldHistory)
        let editName = try XCTUnwrap(model.undoHistory.undoNames.last)
        try assertPoses(poses(model), equal: expected) // A's full plan; B's complete original pose.
        let changedSource = try XCTUnwrap(poses(model)[sourceKey])
        XCTAssertTrue(StudioPlacementMath.isApproximatelyEqual(changedSource.rotationMatrix,
            StudioPlacementMath.axisRotation(axis: 0, degrees: 20), tolerance: 0.0001),
            "A receives the native X20 exactly once")

        let nextOwnerShown = expectation(for: NSPredicate { _, _ in
            guard let nextField = host.field("mode.rotate.x"), nextField !== field,
                  let nextCoordinator = nextField.delegate as? StudioNumericField.Coordinator else { return false }
            return nextField.window != nil && nextField.bounds.height > 0 && nextField.text == "0" &&
                nextCoordinator.parent.text == "0" && !nextField.isFirstResponder && !nextCoordinator.parent.isFocused
        }, evaluatedWith: nil)
        await fulfillment(of: [nextOwnerShown], timeout: 5)

        await model.undo() // One Undo restores both, while B remains selected.
        await drainNativeCallbacks()
        XCTAssertNil(model.error)
        try assertPoses(poses(model), equal: original)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)
        XCTAssertEqual(model.undoHistory.redoName, editName)
    }
}

@MainActor
extension StudioGroupRotationFieldBoundaryTests {
    func testQueuedAcceptedRotationCannotPublishOldWarningIntoNewOwnersFocusedDraft() async throws {
        let (model, root) = try await group()
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = model.objects.map(\.id)
        XCTAssertEqual(ids.count, 2)
        model.selectObject(ids[0])
        XCTAssertTrue(model.enterCanvasMode(.rotate))
        let host = try PanelHost(model: model)
        defer { host.close() }

        // A natural warning makes stale publication observable. A 10 mm cube
        // just inside the front edge fits before rotation, but X20 increases
        // its Y extent. Use the actual controller geometry and printable bed.
        let initial = try XCTUnwrap(host.controller.context(model))
        let initialBox = try XCTUnwrap(initial.checkedBox(for: initial.pose))
        let deltaY = initial.bed.area.min.y + 0.5 - initialBox.min.y
        let positioned = await model.moveSelection(by: SIMD2(0, deltaY))
        XCTAssertTrue(positioned)
        XCTAssertNil(model.error)
        let context = try XCTUnwrap(host.controller.context(model))
        XCTAssertFalse(context.issues.contains(.clash), "A must fit before the accepted turn")
        var rotation = context.pose.rotation
        rotation.x = 20
        let plan = try XCTUnwrap(context.applying(StudioPlacementDraftValues(
            offset: context.pose.offset, offsetEdited: [false, false, false],
            rotation: rotation, scale: context.pose.scale, translate: .zero)))
        XCTAssertTrue(plan.newIssues.contains(.clash), "A's completion must have a real new warning to suppress")
        let source = try XCTUnwrap(model.selectedObject)
        let instance = try XCTUnwrap(source.instances.first)
        let sourceKey = source.id + "\u{1}" + instance.id
        let original = poses(model)
        XCTAssertEqual(original.count, 2)
        var expected = original
        expected[sourceKey] = plan.pose
        let oldHistory = model.undoHistory.undoNames
        let oldRevision = model.documentRevision
        let oldField = try await focusWithPendingTwenty(host)

        let gate = LaneGate(entered: expectation(description: "Hold the lane before A's accepted rotation"))
        let ahead = Task { try await model.lane.run(.edit, label: "Hold before accepted owner completion") {
            await gate.wait()
        } }
        defer { gate.release() }
        await fulfillment(of: [gate.entered], timeout: 3)
        XCTAssertFalse(model.busy, "An ordinary queued edit must leave B's fields usable")
        XCTAssertTrue(StudioNumericField.finishCompactEditing())
        let queued = expectation(for: NSPredicate { _, _ in
            model.lane.waitingKinds.contains(.edit)
        }, evaluatedWith: nil)
        await fulfillment(of: [queued], timeout: 3)
        XCTAssertFalse(oldField.isFirstResponder)
        XCTAssertEqual(model.documentRevision, oldRevision)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)

        model.selectObject(ids[1])
        let replacementShown = expectation(for: NSPredicate { _, _ in
            guard let field = host.field("mode.rotate.x"), field !== oldField,
                  let coordinator = field.delegate as? StudioNumericField.Coordinator else { return false }
            return field.window != nil && field.bounds.height > 0 && field.isEnabled &&
                field.text == "0" && coordinator.parent.text == "0" && !field.isFirstResponder
        }, evaluatedWith: nil)
        await fulfillment(of: [replacementShown], timeout: 5)
        let nextField = try XCTUnwrap(host.field("mode.rotate.x"))
        let nextCoordinator = try XCTUnwrap(nextField.delegate as? StudioNumericField.Coordinator)
        XCTAssertTrue(nextField.becomeFirstResponder())
        let focused = expectation(for: NSPredicate { _, _ in
            nextField.isFirstResponder && nextCoordinator.parent.isFocused
        }, evaluatedWith: nil)
        await fulfillment(of: [focused], timeout: 3)
        nextField.text = "3"
        nextField.sendActions(for: .editingChanged)
        XCTAssertEqual(nextCoordinator.parent.text, "3")
        nextField.text = "30" // B's final native digit stays pending throughout A's completion.
        XCTAssertEqual(nextCoordinator.parent.text, "3")
        XCTAssertNil(host.controller.notice)
        XCTAssertEqual(model.selectedObjectIDs, [ids[1]])
        XCTAssertEqual(model.documentRevision, oldRevision)
        try assertPoses(poses(model), equal: original)

        gate.release()
        try await ahead.value
        let applied = expectation(for: NSPredicate { _, _ in
            model.documentRevision != oldRevision && !model.lane.isWorking &&
                !model.canvasFieldCommits.hasPending
        }, evaluatedWith: nil)
        await fulfillment(of: [applied], timeout: 15)
        await drainNativeCallbacks()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.canvasMode, .rotate)
        XCTAssertEqual(model.selectedObjectIDs, [ids[1]])
        XCTAssertEqual(model.selectedObjectID, ids[1])
        XCTAssertEqual(model.undoHistory.undoNames.count, oldHistory.count + 1)
        XCTAssertEqual(Array(model.undoHistory.undoNames.prefix(oldHistory.count)), oldHistory)
        let editName = try XCTUnwrap(model.undoHistory.undoNames.last)
        try assertPoses(poses(model), equal: expected) // A receives its full plan once; B never changes.
        XCTAssertTrue(host.field("mode.rotate.x") === nextField)
        XCTAssertTrue(nextCoordinator.isActive)
        XCTAssertTrue(nextField.isFirstResponder)
        XCTAssertTrue(nextCoordinator.parent.isFocused)
        XCTAssertEqual(nextField.text, "30")
        XCTAssertEqual(nextCoordinator.parent.text, "3")
        XCTAssertNil(host.controller.notice, "A's known plate warning must not enter B's panel")

        // BarField already skips value/reset normalization while focused; draft
        // preservation alone would not prove the completion guard. The known
        // new clash above makes the notice assertion the guard-specific check.
        // Explicitly discard B before Undo so the history proof cannot finish
        // its native edit as a side effect of another action or test teardown.
        StudioNumericField.cancelCompactEditing()
        XCTAssertFalse(nextField.isFirstResponder)
        await drainNativeCallbacks()
        XCTAssertEqual(model.undoHistory.undoNames.count, oldHistory.count + 1)
        try assertPoses(poses(model), equal: expected)
        await model.undo()
        await drainNativeCallbacks()
        XCTAssertNil(model.error)
        try assertPoses(poses(model), equal: original)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)
        XCTAssertEqual(model.undoHistory.redoName, editName)
    }
}

@MainActor
extension StudioGroupRotationFieldBoundaryTests {
    func testAcceptedOldGenerationRotationIsRejectedWhileNewGenerationEditStillApplies() async throws {
        let (model, root) = try await group()
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = model.objects.map(\.id)
        XCTAssertEqual(ids.count, 2)
        model.selectObject(ids[0])
        XCTAssertTrue(model.enterCanvasMode(.rotate))
        let original = poses(model)
        XCTAssertEqual(original.count, 2)
        let oldHistory = model.undoHistory.undoNames
        let oldRevision = model.documentRevision
        let oldGeneration = model.lane.generation
        let project = model.historyProjectID
        let host = try PanelHost(model: model)
        defer { host.close() }
        let oldField = try await focusWithPendingTwenty(host)
        let oldCoordinator = try XCTUnwrap(oldField.delegate as? StudioNumericField.Coordinator)
        XCTAssertEqual(oldField.text, "20")
        XCTAssertEqual(oldCoordinator.parent.text, "2")
        XCTAssertTrue(oldField.isFirstResponder)

        // No await: native end accepts A's edit, then replacement advances the
        // generation before the unstructured apply Task can reach the lane.
        let accepted = StudioNumericField.finishCompactEditing()
        model.lane.projectReplaced()
        XCTAssertTrue(accepted)
        XCTAssertFalse(oldField.isFirstResponder)
        XCTAssertEqual(model.lane.generation, oldGeneration + 1)
        XCTAssertEqual(model.historyProjectID, project)
        XCTAssertEqual(model.objects.map(\.id), ids, "IDs intentionally repeat across this boundary")
        XCTAssertEqual(model.selectedObjectIDs, [ids[0]])
        XCTAssertEqual(model.selectedObjectID, ids[0])
        XCTAssertEqual(model.documentRevision, oldRevision)
        model.selectObject(ids[1])

        let replacementShown = expectation(for: NSPredicate { _, _ in
            guard let field = host.field("mode.rotate.x"), field !== oldField else { return false }
            return field.window != nil && field.bounds.height > 0 && field.text == "0" && !oldCoordinator.isActive
        }, evaluatedWith: nil)
        await fulfillment(of: [replacementShown], timeout: 5)
        // Reuse the real-focus helper, then replace its unaccepted draft with
        // a distinct 30 (binding 3 / final native 30) before ending the session.
        let nextField = try await focusWithPendingTwenty(host)
        let nextCoordinator = try XCTUnwrap(nextField.delegate as? StudioNumericField.Coordinator)
        nextField.text = "3"
        nextField.sendActions(for: .editingChanged)
        XCTAssertEqual(nextCoordinator.parent.text, "3")
        nextField.text = "30"
        let context = try XCTUnwrap(host.controller.context(model))
        var rotation = context.pose.rotation
        rotation.x = 30
        let plan = try XCTUnwrap(context.applying(StudioPlacementDraftValues(
            offset: context.pose.offset, offsetEdited: [false, false, false],
            rotation: rotation, scale: context.pose.scale, translate: .zero)))
        let nextObject = try XCTUnwrap(model.selectedObject)
        let nextInstance = try XCTUnwrap(nextObject.instances.first)
        let nextKey = nextObject.id + "\u{1}" + nextInstance.id
        var expected = original
        expected[nextKey] = plan.pose
        XCTAssertEqual(nextObject.id, ids[1])
        XCTAssertTrue(nextField.isFirstResponder)
        XCTAssertEqual(nextField.text, "30")
        XCTAssertEqual(nextCoordinator.parent.text, "3")
        XCTAssertFalse(model.busy)
        XCTAssertTrue(StudioNumericField.finishCompactEditing())
        XCTAssertFalse(nextField.isFirstResponder)

        // A revision change alone could come from the obsolete A edit. Require
        // the valid new-generation B30 itself, then all admitted work to settle.
        let currentApplied = expectation(for: NSPredicate { _, _ in
            guard let instance = model.objects.first(where: { $0.id == ids[1] })?.instances.first else { return false }
            return StudioPlacementMath.isApproximatelyEqual(StudioPlacementPose(instance: instance).rotationMatrix,
                plan.pose.rotationMatrix, tolerance: 0.0001) && model.documentRevision != oldRevision &&
                !model.lane.isWorking && !model.canvasFieldCommits.hasPending
        }, evaluatedWith: nil)
        await fulfillment(of: [currentApplied], timeout: 15)
        await drainNativeCallbacks()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.lane.generation, oldGeneration + 1)
        XCTAssertEqual(model.selectedObjectIDs, [ids[1]])
        XCTAssertEqual(model.undoHistory.undoNames.count, oldHistory.count + 1,
                       "Only new-generation B30 adds history; accepted old A20 is rejected")
        XCTAssertEqual(Array(model.undoHistory.undoNames.prefix(oldHistory.count)), oldHistory)
        let editName = try XCTUnwrap(model.undoHistory.undoNames.last)
        try assertPoses(poses(model), equal: expected) // A unchanged; B's complete X30 plan applied once.

        await model.undo()
        await drainNativeCallbacks()
        XCTAssertNil(model.error)
        try assertPoses(poses(model), equal: original)
        XCTAssertEqual(model.undoHistory.undoNames, oldHistory)
        XCTAssertEqual(model.undoHistory.redoName, editName)
    }
}
