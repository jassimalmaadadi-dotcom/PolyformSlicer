import XCTest
import simd
@testable import Studio

final class StudioSceneTranslationTests: XCTestCase {
    private var mesh: SceneMesh {
        .init(id: "original", objectID: "object", instanceID: "instance",
              vertices: [0.125,0.25,0,0,0,1, 1.125,0.25,0,0,0,1, 0.125,1.25,0,0,0,1], colorIndex: 2, volumeID: "part")
    }
    func testTranslationsKeepNormalsMaterialsAndUnrelatedMeshUnchanged() throws {
        let other = SceneMesh(id: "other", objectID: "other", instanceID: "instance2", vertices: mesh.vertices, colorIndex: 1)
        let result = try XCTUnwrap(StudioSceneTranslation.apply(meshes: [mesh, other], bases: [:], objectID: "object", instanceID: "instance",
            delta: SIMD3(10, -3, 2), revision: 9))
        XCTAssertEqual(result.meshes[1].id, other.id); XCTAssertEqual(result.meshes[1].vertices, other.vertices)
        XCTAssertEqual(result.meshes[0].colorIndex, 2); XCTAssertEqual(result.meshes[0].volumeID, "part")
        XCTAssertNotEqual(result.meshes[0].id, mesh.id)
        for start in stride(from: 0, to: 18, by: 6) {
            XCTAssertEqual(result.meshes[0].vertices[start], mesh.vertices[start] + 10)
            XCTAssertEqual(Array(result.meshes[0].vertices[(start+3)..<(start+6)]), Array(mesh.vertices[(start+3)..<(start+6)]))
        }
    }
    func testRepeatedSmallMovesAlwaysUseOriginalVerticesWithoutFloatDriftOrIDGrowth() throws {
        var meshes = [mesh], bases: [String: StudioSceneTranslationBase] = [:]
        var total: Double = 0
        for step in 1...10_000 {
            total += 0.0001
            let value = try XCTUnwrap(StudioSceneTranslation.apply(meshes: meshes, bases: bases, objectID: "object", instanceID: "instance",
                delta: SIMD3(0.0001,0,0), revision: UInt64(step)))
            meshes = value.meshes; bases = value.bases
        }
        XCTAssertEqual(meshes[0].vertices[0], Float(Double(mesh.vertices[0]) + total))
        XCTAssertLessThan(meshes[0].id.count, 32)
        XCTAssertEqual(bases.values.first?.vertices, mesh.vertices)
    }
    func testNewDisplayGeometryRetiresOldTranslationBaseAndInvalidDeltaFailsAtomically() throws {
        let first = try XCTUnwrap(StudioSceneTranslation.apply(meshes: [mesh], bases: [:], objectID: "object", instanceID: "instance", delta: SIMD3(10,0,0), revision: 1))
        let replacement = SceneMesh(id: "fresh-engine", objectID: "object", instanceID: "instance", vertices: mesh.vertices.map { $0 * 2 }, colorIndex: 0, volumeID: "part")
        let result = try XCTUnwrap(StudioSceneTranslation.apply(meshes: [replacement], bases: first.bases, objectID: "object", instanceID: "instance", delta: SIMD3(1,0,0), revision: 2))
        XCTAssertEqual(result.meshes[0].vertices[0], replacement.vertices[0] + 1)
        XCTAssertNil(StudioSceneTranslation.apply(meshes: [mesh], bases: [:], objectID: "object", instanceID: "instance", delta: SIMD3(.nan,0,0), revision: 1))
    }
}

@MainActor final class StudioTranslationIntegrationTests: XCTestCase {
    func testTransformScopeUsesPoseTolerancesAndRejectsInvalidComponents() {
        let instance = StudioInstance(id: "i", offset: [0, 0, 0], rotation: [0, 0, 0], scale: [1, 1, 1])
        func scope(rotation: [Double] = [0, 0, 0], scale: [Double] = [1, 1, 1]) -> StudioSliceResourceSampler.Scope {
            StudioModel.transformScope(instance, .init(objectID: "o", instanceID: "i", offset: [1, 0, 0], rotation: rotation, scale: scale))
        }
        XCTAssertEqual(scope(rotation: [0, 0, 0.00005], scale: [1.0000005, 1, 1]), .move)
        XCTAssertEqual(scope(rotation: [0, 0, 0.0002]), .rotate)
        XCTAssertEqual(scope(scale: [1.000002, 1, 1]), .scale)
        XCTAssertEqual(scope(rotation: [0, .nan, 0]), .rotate)
        XCTAssertEqual(scope(scale: [1, 1]), .scale)
        XCTAssertEqual(scope(scale: [1, .infinity, 1]), .scale)
    }

    func testPreservedLargeProjectMoveRecordsCompleteAutosaveLatency() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Private simulator fixture only")
        #else
        guard let path = ProcessInfo.processInfo.environment["STUDIO_TEST_SCENE_STRESS_3MF"],
              !path.isEmpty, FileManager.default.fileExists(atPath: path) else { throw XCTSkip("Private large project fixture unavailable") }
        let file = URL(fileURLWithPath: path)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioLargeMove-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var meshTransfer: Bool?, recoverySaves = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if request["command"] as? String == "transform" { meshTransfer = request["mesh"] as? Bool }
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { recoverySaves += 1 }
            return response
        })
        await model.start(); await model.open(url: file)
        XCTAssertNil(model.error)
        let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
        let base = try StudioProjectLibrary.read(model.historyProjectID, root: root), previousSaves = recoverySaves
        var offset = instance.offset; offset[0] += 1
        let start = ProcessInfo.processInfo.systemUptime
        await model.transform(object, offset: offset, rotation: instance.rotation, scale: instance.scale)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertNil(model.error); XCTAssertEqual(meshTransfer, false)
        XCTAssertEqual(model.objects.first?.instances.first?.offset, offset)
        XCTAssertFalse(model.dirty)
        let translated = try StudioProjectLibrary.read(model.historyProjectID, root: root)
        XCTAssertEqual(recoverySaves, previousSaves, "The large document must not recompress on a simple move")
        XCTAssertEqual(translated.archiveID, base.archiveID)
        let poses = try XCTUnwrap(translated.poses)
        XCTAssertNotNil(StudioTranslationRecovery.Journal.decode(poses))
        let metrics: [String: Any] = ["environment": "simulator-process", "move_and_durable_autosave_seconds": elapsed,
            "mesh_transfer": meshTransfer ?? true, "display_meshes": model.meshes.count,
            "recovery_kind": "verified-full-checkpoint-plus-cumulative-translation", "journal_bytes": poses.count,
            "display_vertices": model.meshes.reduce(0) { $0 + $1.vertices.count / 6 }]
        let data = try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "large-move-simulator-metrics"; attachment.lifetime = .keepAlways; add(attachment)
        #endif
    }

    func testMoveSkipsMeshTransferAndMatchesNativeReopenWithUndoRedo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioTranslation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var commands: [[String: Any]] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in commands.append(request); return response })
        await model.start(); await model.openSample()
        let object = try XCTUnwrap(model.selectedObject), instance = try XCTUnwrap(object.instances.first)
        let original = model.meshes.flatMap(\.vertices)
        let offset = [instance.offset[0] + 12.345, instance.offset[1] + 3.456, instance.offset[2]]
        let moved = await model.transform(.init(objectID: object.id, instanceID: instance.id, offset: offset, rotation: instance.rotation, scale: instance.scale))
        XCTAssertTrue(moved); XCTAssertNil(model.error)
        XCTAssertEqual(commands.last(where: { $0["command"] as? String == "transform" })?["mesh"] as? Bool, false)
        await model.undo(); XCTAssertNil(model.error)
        let undone = model.meshes.flatMap(\.vertices)
        XCTAssertEqual(undone.count, original.count)
        for (a, b) in zip(undone, original) { XCTAssertEqual(a, b, accuracy: 0.001) }
        await model.redo(); XCTAssertNil(model.error)
        let projected = model.meshes.flatMap(\.vertices)
        let entry = try XCTUnwrap(model.libraryProjects.first { $0.id == model.historyProjectID })
        let reopened = await model.openLibraryProject(entry)
        XCTAssertTrue(reopened); XCTAssertNil(model.error)
        let native = model.meshes.flatMap(\.vertices)
        XCTAssertEqual(projected.count, native.count)
        for (a,b) in zip(projected, native) { XCTAssertEqual(a, b, accuracy: 0.001) }
    }
}

@MainActor final class StudioPosePerformanceTests: XCTestCase {
    private func root() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPosePerformance-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func measure(_ scope: StudioSliceResourceSampler.Scope, _ work: () async throws -> Void) async throws {
        let sampler = StudioSliceResourceSampler(writer: { _ in })
        let token = sampler.begin(scope: scope)
        do { try await work() } catch { sampler.finish(token, outcome: .failed); throw error }
        let summary = try XCTUnwrap(sampler.finish(token, outcome: .succeeded))
        let data = try JSONEncoder().encode(summary)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "operation-resources-" + scope.rawValue; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertNotNil(summary.cpu_seconds); XCTAssertNotNil(summary.phys_footprint_peak_observed_bytes)
    }
    private func vertices(_ model: StudioModel) -> [Float] { model.meshes.flatMap(\.vertices) }
    private func assertVertices(_ a: [Float], _ b: [Float], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, file: file, line: line)
        for (x, y) in zip(a, b) { XCTAssertEqual(x, y, accuracy: 0.002, file: file, line: line) }
    }
    func testScaleAndRotateSettleAuthoritativePoseAndRecoverWithoutRecompressing() async throws {
        let storage = root()
        var fullSaves = 0
        var requests: [[String: Any]] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request, response in
            requests.append(request)
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { fullSaves += 1 }
            return response
        })
        await model.start(); await model.openSampleFixture(); await model.newProject(); await model.addShape(.cube, size: 10)
        XCTAssertNil(model.error)
        let object = try XCTUnwrap(model.objects.first), original = try XCTUnwrap(object.instances.first)
        let originalVertices = vertices(model), baselineSaves = fullSaves
        XCTAssertEqual(try XCTUnwrap(original.boundsMin)[2], 0, accuracy: 1e-7)
        let accepted = await model.transform(.init(objectID: object.id, instanceID: original.id, offset: original.offset,
            rotation: original.rotation, scale: original.scale.map { $0 * 1.01 }))
        XCTAssertTrue(accepted); XCTAssertNil(model.error)
        let scaled = try XCTUnwrap(model.objects.first?.instances.first)
        XCTAssertEqual(try XCTUnwrap(scaled.boundsMin)[2], 0, accuracy: 1e-7)
        XCTAssertGreaterThan(scaled.offset[2], original.offset[2] + 0.01, "The native settled offset must replace the unchanged requested Z")
        XCTAssertEqual(requests.last(where: { $0["command"] as? String == "transform" })?["settle_on_bed"] as? Bool, true)
        XCTAssertEqual(fullSaves, baselineSaves, "Settlement must keep the pose journal fast path")
        let scaledVertices = vertices(model)
        await model.undo(); XCTAssertNil(model.error); assertVertices(vertices(model), originalVertices)
        await model.redo(); XCTAssertNil(model.error); assertVertices(vertices(model), scaledVertices)
        let beforeRotation = try XCTUnwrap(model.objects.first?.instances.first)
        let checkpoint = try StudioProjectLibrary.read(model.historyProjectID, root: storage), savesAfterHistory = fullSaves
        var rotation = beforeRotation.rotation; rotation[0] += 37
        let rotated = await model.transform(.init(objectID: object.id, instanceID: beforeRotation.id, offset: beforeRotation.offset,
            rotation: rotation, scale: beforeRotation.scale))
        XCTAssertTrue(rotated); XCTAssertNil(model.error)
        let settled = try XCTUnwrap(model.objects.first?.instances.first)
        XCTAssertEqual(try XCTUnwrap(settled.boundsMin)[2], 0, accuracy: 1e-7)
        XCTAssertEqual(settled.mirror, beforeRotation.mirror)
        XCTAssertEqual(fullSaves, savesAfterHistory)
        let tile = try StudioProjectLibrary.read(model.historyProjectID, root: storage)
        XCTAssertEqual(tile.archiveID, checkpoint.archiveID)
        XCTAssertNotNil(tile.poses.flatMap(StudioTranslationRecovery.Journal.decode))
        let expected = vertices(model)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: storage); await reopened.start()
        XCTAssertNil(reopened.error); assertVertices(vertices(reopened), expected)
        let recovered = try XCTUnwrap(reopened.objects.first?.instances.first)
        for (actual, value) in zip(recovered.offset, settled.offset) { XCTAssertEqual(actual, value, accuracy: 1e-8) }
        XCTAssertEqual(try XCTUnwrap(recovered.boundsMin)[2], 0, accuracy: 1e-7)
        XCTAssertTrue(reopened.canSlice)
        await reopened.slice()
        XCTAssertNil(reopened.error); XCTAssertNotNil(reopened.summary); XCTAssertNotNil(reopened.printPackage)
    }

    func testExplicitZMoveAndSunkScaleKeepDeliberatePlacement() async throws {
        let storage = root()
        var requests: [[String: Any]] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request, response in
            requests.append(request); return response
        })
        await model.start(); await model.openSampleFixture(); await model.newProject(); await model.addShape(.cube, size: 10)
        let object = try XCTUnwrap(model.objects.first), initial = try XCTUnwrap(object.instances.first)
        var offset = initial.offset; offset[2] -= 1
        let moved = await model.transform(.init(objectID: object.id, instanceID: initial.id, offset: offset,
            rotation: initial.rotation, scale: initial.scale))
        XCTAssertTrue(moved); XCTAssertNil(model.error)
        XCTAssertEqual(requests.last(where: { $0["command"] as? String == "transform" })?["settle_on_bed"] as? Bool, false)
        let sunk = try XCTUnwrap(model.objects.first?.instances.first)
        XCTAssertEqual(sunk.offset, offset); XCTAssertEqual(try XCTUnwrap(sunk.boundsMin)[2], -1, accuracy: 1e-7)
        let scaled = await model.transform(.init(objectID: object.id, instanceID: sunk.id, offset: sunk.offset,
            rotation: sunk.rotation, scale: sunk.scale.map { $0 * 1.01 }))
        XCTAssertTrue(scaled); XCTAssertNil(model.error)
        let stillSunk = try XCTUnwrap(model.objects.first?.instances.first)
        XCTAssertEqual(stillSunk.offset, sunk.offset); XCTAssertLessThan(try XCTUnwrap(stillSunk.boundsMin)[2], -1)
        XCTAssertEqual(requests.last(where: { $0["command"] as? String == "transform" })?["settle_on_bed"] as? Bool, true)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: storage); await reopened.start()
        XCTAssertNil(reopened.error); assertVertices(vertices(reopened), vertices(model))
    }

    func testPlannedGroupXYZRotationScaleAndFitPreserveAuthoritativeOffsetsAndHeight() async throws {
        let storage = root()
        var requests: [[String: Any]] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request, response in
            requests.append(request); return response
        })
        await model.start(); await model.openSampleFixture(); await model.newProject()
        await model.addShape(.cube, size: 10); await model.addShape(.cube, size: 12)
        let raisedObject = try XCTUnwrap(model.objects.last), raisedInstance = try XCTUnwrap(raisedObject.instances.first)
        var offset = raisedInstance.offset; offset[2] += 4
        let raised = await model.transform(.init(objectID: raisedObject.id, instanceID: raisedInstance.id,
            offset: offset, rotation: raisedInstance.rotation, scale: raisedInstance.scale))
        XCTAssertTrue(raised); XCTAssertNil(model.error); model.selectAllObjects()
        func targets() -> [StudioViewportRotationTarget] { model.viewportRotationTargets }
        func poses() -> [String: StudioPlacementPose] { Dictionary(uniqueKeysWithValues: targets().map { ($0.key, $0.context.pose) }) }
        func assertPoses(_ expected: [String: StudioPlacementPose], file: StaticString = #filePath, line: UInt = #line) {
            let actual = poses(); XCTAssertEqual(Set(actual.keys), Set(expected.keys), file: file, line: line)
            for (key, pose) in expected {
                guard let found = actual[key] else { continue }
                XCTAssertLessThan(simd_length(found.offset-pose.offset), 0.001, key, file: file, line: line)
                XCTAssertTrue(StudioPlacementMath.isApproximatelyEqual(found.rotationMatrix, pose.rotationMatrix, tolerance: 0.0001), key, file: file, line: line)
                XCTAssertLessThan(simd_length(found.scale-pose.scale), 0.000001, key, file: file, line: line)
                XCTAssertEqual(found.mirror, pose.mirror, file: file, line: line)
            }
        }
        func requirePlannedBatch(file: StaticString = #filePath, line: UInt = #line) throws {
            let request = try XCTUnwrap(requests.last(where: { $0["command"] as? String == "batch" }), file: file, line: line)
            let ops = try XCTUnwrap(request["ops"] as? [[String: Any]], file: file, line: line)
            XCTAssertEqual(ops.count, 2, file: file, line: line)
            for op in ops {
                XCTAssertEqual(op["command"] as? String, "transform", file: file, line: line)
                XCTAssertFalse(op["settle_on_bed"] as? Bool ?? false, "A planned group cannot be independently dropped", file: file, line: line)
            }
        }
        let original = poses()
        for axis in 0..<3 {
            let before = targets(), planned = try XCTUnwrap(StudioPrepareRotation.plans(before, axis: axis, degrees: 17))
            let expected = Dictionary(uniqueKeysWithValues: planned.map { ($0.target.key, $0.plan.pose) })
            let spacing = simd_length(before[0].context.pose.offset-before[1].context.pose.offset)
            requests.removeAll(); await model.rotateSelection(byDegrees: 17, axis: axis)
            XCTAssertNil(model.error); try requirePlannedBatch(); assertPoses(expected)
            let after = targets()
            XCTAssertEqual(simd_length(after[0].context.pose.offset-after[1].context.pose.offset), spacing, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(StudioPrepareRotation.bounds(after)).min.z, 0, accuracy: 0.001,
                           "The union rests on the bed; elevated members keep their exact relative height")
            await model.undo(); XCTAssertNil(model.error); assertPoses(original)
            await model.redo(); XCTAssertNil(model.error); assertPoses(expected)
            await model.undo(); XCTAssertNil(model.error); assertPoses(original)
        }
        let beforeScale = targets(), center = try XCTUnwrap(model.selectionCenter), factor = 1.01
        let expectedScale = Dictionary(uniqueKeysWithValues: beforeScale.map { target -> (String, StudioPlacementPose) in
            var pose = target.context.pose
            let bottom = target.context.box!.min.z
            pose.offset = SIMD3(center.x+(pose.offset.x-center.x)*factor, center.y+(pose.offset.y-center.y)*factor,
                                bottom+(pose.offset.z-bottom)*factor)
            pose.scale *= factor; return (target.key, pose)
        })
        requests.removeAll(); await model.scaleSelection(by: factor); XCTAssertNil(model.error)
        try requirePlannedBatch(); assertPoses(expectedScale)
        let afterScale = targets()
        for (a,b) in zip(beforeScale,afterScale) {
            XCTAssertEqual(try XCTUnwrap(b.context.box).min.z, try XCTUnwrap(a.context.box).min.z, accuracy: 0.001)
        }
        XCTAssertEqual(try XCTUnwrap(afterScale.first(where: { $0.objectID == raisedObject.id })?.context.box).min.z, 4, accuracy: 0.001)
        await model.undo(); XCTAssertNil(model.error); assertPoses(original)
        await model.redo(); XCTAssertNil(model.error); assertPoses(expectedScale)
        let beforeFit = targets(), union = try XCTUnwrap(StudioPrepareRotation.bounds(beforeFit))
        let plate = model.activePlate, padded = union.size + SIMD3<Double>(repeating: 0.01)
        let fitFactor = min(plate.size.x/padded.x, plate.size.y/padded.y, Double(model.effectiveSettings["printable_height"]!)!/padded.z)
        let targetXY = plate.origin + plate.size/2
        let expectedFit = Dictionary(uniqueKeysWithValues: beforeFit.map { target -> (String, StudioPlacementPose) in
            var pose = target.context.pose
            pose.offset = SIMD3(targetXY.x+(pose.offset.x-union.center.x)*fitFactor,
                                targetXY.y+(pose.offset.y-union.center.y)*fitFactor, union.min.z+(pose.offset.z-union.min.z)*fitFactor)
            pose.scale *= fitFactor; return (target.key, pose)
        })
        requests.removeAll(); await model.scaleSelectionToFit(); XCTAssertNil(model.error)
        try requirePlannedBatch(); assertPoses(expectedFit)
        XCTAssertEqual(try XCTUnwrap(StudioPrepareRotation.bounds(targets())).min.z, 0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(targets().first(where: { $0.objectID == raisedObject.id })?.context.box).min.z, 4*fitFactor, accuracy: 0.002)
        let fittedVertices = vertices(model)
        await model.undo(); XCTAssertNil(model.error); assertPoses(expectedScale)
        await model.redo(); XCTAssertNil(model.error); assertPoses(expectedFit)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: storage); await reopened.start()
        XCTAssertNil(reopened.error); assertVertices(vertices(reopened), fittedVertices)
    }

    /// 13 Nov 2026: one rotated object is put back on the plate by the engine, from its exact shape
    /// (desktop's do_rotate). The plan's own lift comes from this app's single-precision copy of the
    /// mesh and left the owner's panel 0.0013 mm under the plate, which the print file then refused.
    func testPlannedSingleRotationIsSettledByTheEngineExactlyOnThePlate() async throws {
        let storage = root()
        var requests: [[String: Any]] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request,response in
            requests.append(request); return response
        })
        await model.start(); await model.openSampleFixture(); await model.newProject(); await model.addShape(.cube, size: 10)
        let source = model.viewportRotationSource
        let plan = try XCTUnwrap(StudioPrepareRotation.plans(model.viewportRotationTargets, axis: 1, degrees: 23)?.first)
        requests.removeAll()
        let applied = await model.commitViewportRotation(.init(source: source, transforms: [plan.transform]))
        XCTAssertTrue(applied); XCTAssertNil(model.error)
        let request = try XCTUnwrap(requests.last(where: { $0["command"] as? String == "transform" }))
        XCTAssertEqual(request["settle_on_bed"] as? Bool, true)
        let actual = try XCTUnwrap(model.viewportRotationTargets.first)
        // The engine's settle may correct the plan's height by a hair; it never moves the part sideways.
        XCTAssertLessThan(simd_length(actual.context.pose.offset-plan.plan.pose.offset), 0.01)
        XCTAssertEqual(actual.context.pose.offset.x, plan.plan.pose.offset.x, accuracy: 1e-9)
        XCTAssertEqual(actual.context.pose.offset.y, plan.plan.pose.offset.y, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(actual.context.box).min.z, 0, accuracy: 0.0001)
        let instance = try XCTUnwrap(model.objects.first?.instances.first)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(instance.boundsMin?.last), -1e-9, "The engine's own bounds: nothing under the plate")
    }

    /// A slice the nozzle-range check refused: the error says what crossed which line and one tap
    /// moves the parts clear (owner's project, 13 Nov 2026). The engine's reply is stood in for here;
    /// its own numbers are checked against the owner's project on the Mac host.
    func testARefusedSliceOffersOneMoveIntoTheNozzlesReach() async throws {
        let storage = root()
        var requests: [[String: Any]] = []
        var refuse = true
        let sentence = "Filament 1 is placed in the right nozzle, but the generated G-code path exceeds the printable range of the right nozzle."
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request, response in
            requests.append(request)
            guard refuse, ["slice", "slice_package"].contains(request["command"] as? String ?? "") else { return response }
            return ["success": false, "error": sentence, "plate": 0,
                    "report": ["gcode_check": ["error_code": 1, "reach": [["extruder": 2, "filament": 1, "object_label": -1,
                                                                             "min": [19.4, 100.0], "max": [60.0, 140.0]]]]]]
        })
        await model.start(); await model.openSampleFixture()
        var h2c = ProfileSelection()
        h2c.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        h2c.filamentMap = [1, 2]; h2c.filamentVolumeMap = [0, 0]
        let selected = await model.selectProfiles(h2c)
        XCTAssertTrue(selected); XCTAssertNil(model.error)
        XCTAssertNotNil(StudioToolReachability.Profile(settings: model.effectiveSettings), "A two-nozzle printer with its own reach per nozzle")
        let before = try XCTUnwrap(model.objects.first?.instances.first?.offset)
        XCTAssertNil(model.nozzleReachAdvice)
        await model.slice()
        XCTAssertEqual(model.error, sentence)
        let advice = try XCTUnwrap(model.nozzleReachAdvice)
        XCTAssertEqual(advice.button, "Move 7 mm right")
        XCTAssertTrue(advice.text.hasPrefix("The right nozzle can't print in the left 25 mm of the plate."))
        requests.removeAll(); refuse = false
        let moved = await model.moveIntoNozzleReach()
        XCTAssertTrue(moved); XCTAssertNil(model.error); XCTAssertNil(model.nozzleReach)
        XCTAssertEqual(requests.filter { $0["command"] as? String == "batch" }.count, 1, "One step, one undo")
        let after = try XCTUnwrap(model.objects.first?.instances.first?.offset)
        XCTAssertEqual(after[0], before[0] + 7, accuracy: 1e-6); XCTAssertEqual(after[1], before[1], accuracy: 1e-6)
        XCTAssertEqual(after[2], before[2], accuracy: 1e-6)
        await model.undo(); XCTAssertNil(model.error)
        XCTAssertEqual(try XCTUnwrap(model.objects.first?.instances.first?.offset)[0], before[0], accuracy: 1e-6)
        // Any other message retires the numbers: they belong to that one refusal.
        model.error = "Something else"; XCTAssertNil(model.nozzleReachAdvice)
    }

    func testTwoPlateMoveRotateScaleArrangeAndLayerHeightUseDurableJournal() async throws {
        let storage = root()
        var fullSaves = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request, response in
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { fullSaves += 1 }
            return response
        })
        await model.start(); await model.openSample(); await model.addPlate()
        XCTAssertNil(model.error); XCTAssertEqual(model.plateLayout.count, 2)
        let initial = fullSaves
        func transform(_ scope: StudioSliceResourceSampler.Scope, delta: Double = 0, degrees: Double = 0, factor: Double = 1) async throws {
            let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
            var offset = instance.offset; offset[0] += delta
            var rotation = instance.rotation; rotation[2] += degrees
            try await measure(scope) {
                let accepted = await model.transform(.init(objectID: object.id, instanceID: instance.id, offset: offset,
                    rotation: rotation, scale: instance.scale.map { $0 * factor }))
                XCTAssertTrue(accepted); XCTAssertNil(model.error)
            }
            XCTAssertEqual(fullSaves, initial, "Ordinary edits must retain their immutable full checkpoint")
        }
        try await transform(.move, delta: 1)
        try await transform(.rotate, degrees: 17)
        try await transform(.scale, factor: 1.02)
        try await measure(.settings) { _ = await model.updateSettings(["layer_height": "0.16"]) }
        XCTAssertNil(model.error); XCTAssertEqual(fullSaves, initial)
        try await measure(.arrange) { await model.arrangePlate(0) }
        XCTAssertNil(model.error); XCTAssertEqual(fullSaves, initial)
        let tile = try StudioProjectLibrary.read(model.historyProjectID, root: storage)
        let journal = try XCTUnwrap(tile.poses.flatMap(StudioTranslationRecovery.Journal.decode))
        XCTAssertEqual(journal.schemaVersion, 2); XCTAssertEqual(journal.plateCount, 2)
        XCTAssertEqual(journal.settings?["layer_height"], "0.16")
        let expected = vertices(model)
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: storage)
        try await measure(.openProject) { await restarted.start() }
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.plateLayout.count, 2)
        XCTAssertEqual(restarted.effectiveSettings["layer_height"], "0.16")
        assertVertices(expected, vertices(restarted))
        let object = try XCTUnwrap(restarted.objects.first), pose = try XCTUnwrap(object.instances.first)
        var offset = pose.offset; offset[0] += 2
        let accepted = await restarted.transform(.init(objectID: object.id, instanceID: pose.id, offset: offset,
            rotation: pose.rotation, scale: pose.scale))
        XCTAssertTrue(accepted); XCTAssertNil(restarted.error)
        let twice = StudioModel(autosavePolicy: .immediate, storageRoot: storage); await twice.start()
        XCTAssertNil(twice.error); XCTAssertEqual(twice.effectiveSettings["layer_height"], "0.16")
        assertVertices(vertices(restarted), vertices(twice))
    }

    func testProcessDisplayGeometryClassificationFailsClosedWithoutBroadeningRecovery() throws {
        func definition(_ key: String, _ scopes: [String]) -> StudioSettingDefinition {
            .init(key: key, type: "float", label: key, category: "Test", description: "", unit: "", minimum: nil,
                  maximum: nil, mode: "simple", enumChoices: [], readonly: false, nullable: false, multiline: false,
                  aliases: [], presetScopes: scopes)
        }
        let process = definition("outer_wall_speed", ["process"])
        XCTAssertTrue(StudioModel.processSettingsPreserveDisplayGeometry([process.key: "80"], definitions: [process]))
        for scopes in [[String](), ["printer"], ["filament"], ["process", "printer"], ["process", "filament"]] {
            XCTAssertFalse(StudioModel.processSettingsPreserveDisplayGeometry(["printable_area": "0x0,240x0,240x240,0x240"],
                definitions: [definition("printable_area", scopes)]))
        }
        XCTAssertFalse(StudioModel.processSettingsPreserveDisplayGeometry([:], definitions: [process]))
        XCTAssertFalse(StudioModel.processSettingsPreserveDisplayGeometry(["unknown": "1"], definitions: [process]))
        XCTAssertFalse(StudioModel.processSettingsPreserveDisplayGeometry([process.key: "80", "nozzle_diameter": "0.6"],
            definitions: [process, definition("nozzle_diameter", ["printer"])]))
        XCTAssertFalse(StudioModel.processSettingsPreserveDisplayGeometry([process.key: "80"], definitions: [process, process]),
                       "Ambiguous schema must not suppress geometry")
    }

    func testFiveProcessPagesAfterPoseKeepActualMeshStorageAndFullRecoveryRules() async throws {
        let storage = root()
        var observations: [(request: [String: Any], response: [String: Any])] = [], fullSaves = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request,response in
            observations.append((request,response))
            if request["command"] as? String == "save", request["recovery"] as? Bool == true { fullSaves += 1 }
            return response
        })
        await model.start(); await model.openSampleFixture(); await model.newProject(); await model.addShape(.cube, size: 10)
        XCTAssertNil(model.error)
        let representatives: [(String,String,String)] = [("Quality","layer_height","0.16"), ("Strength","wall_loops","3"),
            ("Speed","outer_wall_speed","85"), ("Support","enable_support","1"), ("Others","brim_width","3")]
        var acceptedValues: [String:String] = [:]
        for (page,key,proposed) in representatives {
            // Each setting follows a real accepted pose, which deliberately
            // clears the native known_geometry token in the production path.
            let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
            var offset = instance.offset; offset[0] += 1
            var rotation = instance.rotation; rotation[2] += 7
            let moved = await model.transform(.init(objectID: object.id, instanceID: instance.id,
                offset: offset, rotation: rotation, scale: instance.scale))
            XCTAssertTrue(moved); XCTAssertNil(model.error)
            let old = try XCTUnwrap(model.effectiveSettings[key])
            let value = old == proposed ? (key == "enable_support" ? "0" : key == "layer_height" ? "0.2" : "2") : proposed
            let meshes = model.meshes, instances = model.objects.flatMap(\.instances), plates = model.plateLayout
            let record = try StudioProjectLibrary.read(model.historyProjectID, root: storage), saves = fullSaves
            observations.removeAll()
            let result = await model.updateSettings([key:value])
            guard case .committed = result else { return XCTFail("\(page) was not committed") }
            XCTAssertNil(model.error); XCTAssertEqual(model.effectiveSettings[key], value)
            let seen = try XCTUnwrap(observations.first { $0.request["command"] as? String == "settings" })
            XCTAssertEqual(seen.request["mesh"] as? Bool, false, page)
            XCTAssertNil(seen.request["known_geometry"], "The no-mesh result cannot depend on an already-valid geometry token")
            let document = try XCTUnwrap(seen.response["document"] as? [String:Any])
            XCTAssertEqual(document["mesh_included"] as? Bool, false)
            XCTAssertEqual(try XCTUnwrap(document["meshes"] as? [[String:Any]]).count, 0)
            XCTAssertEqual(model.meshes.map(\.id), meshes.map(\.id))
            for (before,after) in zip(meshes,model.meshes) {
                XCTAssertTrue(before.vertices.withUnsafeBufferPointer { a in after.vertices.withUnsafeBufferPointer { a.baseAddress == $0.baseAddress } },
                              "\(page) must retain the actual GPU source storage, not merely equal decoded rows")
            }
            XCTAssertEqual(model.objects.flatMap(\.instances), instances); XCTAssertEqual(model.plateLayout, plates)
            let persisted = try StudioProjectLibrary.read(model.historyProjectID, root: storage)
            if key == "layer_height" {
                XCTAssertEqual(fullSaves, saves); XCTAssertEqual(persisted.archiveID, record.archiveID)
            } else {
                XCTAssertGreaterThan(fullSaves, saves, "Mesh suppression must NOT broaden the journal codec")
                XCTAssertNotEqual(persisted.archiveID, record.archiveID)
            }
            await model.undo(); XCTAssertNil(model.error); XCTAssertEqual(model.effectiveSettings[key], old)
            XCTAssertEqual(model.objects.flatMap(\.instances), instances)
            await model.redo(); XCTAssertNil(model.error); XCTAssertEqual(model.effectiveSettings[key], value)
            XCTAssertEqual(model.objects.flatMap(\.instances), instances)
            acceptedValues[key] = value
        }
        let expected = vertices(model), expectedPlate = model.plateLayout
        XCTAssertEqual(model.objects.count, 1)
        let priorObject = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(priorObject.instances.count, 1)
        let priorInstance = try XCTUnwrap(priorObject.instances.first)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: storage); await reopened.start()
        XCTAssertNil(reopened.error); assertVertices(vertices(reopened), expected)
        // A 3MF reopen assigns fresh native identifiers. Check the same exact
        // object/instance membership relation and every other plate property;
        // runtime identifier equality across native sessions is not promised.
        XCTAssertEqual(reopened.objects.count, 1)
        let nextObject = try XCTUnwrap(reopened.objects.first)
        XCTAssertEqual(nextObject.instances.count, 1)
        let nextInstance = try XCTUnwrap(nextObject.instances.first)
        var expectedReloadedPlate = expectedPlate
        expectedReloadedPlate.plates = expectedPlate.plates.map { plate in
            XCTAssertEqual(plate.members, [.init(objectID: priorObject.id, instanceID: priorInstance.id)])
            return StudioPlate(index: plate.index, name: plate.name, locked: plate.locked, origin: plate.origin, size: plate.size,
                members: [.init(objectID: nextObject.id, instanceID: nextInstance.id)], objectCount: plate.objectCount,
                settings: plate.settings, hasOverrides: plate.hasOverrides, effectiveBedType: plate.effectiveBedType,
                effectivePrintSequence: plate.effectivePrintSequence, effectiveSpiral: plate.effectiveSpiral)
        }
        XCTAssertEqual(reopened.plateLayout, expectedReloadedPlate)
        for (key,value) in acceptedValues { XCTAssertEqual(reopened.effectiveSettings[key], value) }
    }

    func testPrinterBedChangeAfterPoseStillReturnsNewGeometryAndMovesItsPlate() async throws {
        let storage = root()
        var observations: [(request: [String:Any], response: [String:Any])] = []
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request,response in
            observations.append((request,response)); return response
        })
        await model.start(); await model.openSampleFixture(); await model.newProject(); await model.addShape(.cube, size: 10)
        await model.addPlate(); await model.moveSelection(toPlate: 1); XCTAssertNil(model.error)
        let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
        var offset = instance.offset; offset[0] += 1
        let moved = await model.transform(.init(objectID: object.id, instanceID: instance.id,
            offset: offset, rotation: instance.rotation, scale: instance.scale))
        XCTAssertTrue(moved); XCTAssertNil(model.error)
        let beforeOrigin = try XCTUnwrap(model.plateLayout.plates.last).origin
        let previousArea = try XCTUnwrap(model.effectiveSettings["printable_area"])
        let nextArea = previousArea == "0x0,240x0,240x240,0x240" ? "0x0,220x0,220x220,0x220" : "0x0,240x0,240x240,0x240"
        observations.removeAll()
        let result = await model.updateSettings(["printable_area":nextArea])
        guard case .committed = result else { return XCTFail("Bed change was not committed") }
        XCTAssertNil(model.error)
        let seen = try XCTUnwrap(observations.first { $0.request["command"] as? String == "settings" })
        XCTAssertNotEqual(seen.request["mesh"] as? Bool, false)
        let document = try XCTUnwrap(seen.response["document"] as? [String:Any])
        XCTAssertEqual(document["mesh_included"] as? Bool, true)
        XCTAssertGreaterThan(try XCTUnwrap(document["meshes"] as? [[String:Any]]).count, 0)
        XCTAssertNotEqual(try XCTUnwrap(model.plateLayout.plates.last).origin, beforeOrigin)
        XCTAssertNotEqual(model.objects.first?.instances.first?.offset, instance.offset)
        let expected = vertices(model)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: storage); await reopened.start()
        XCTAssertNil(reopened.error); XCTAssertEqual(reopened.effectiveSettings["printable_area"], nextArea)
        assertVertices(vertices(reopened), expected)
    }

    func testAcceptedLayerHeightWithRefreshFailureCannotDisappearInLaterMoveRecovery() async throws {
        let storage = root()
        final class Failure { var armed = false; var committed = false }
        let failure = Failure()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request, response in
            if failure.armed, request["command"] as? String == "settings", response["success"] as? Bool == true { failure.committed = true }
            if failure.armed, failure.committed, request["command"] as? String == "config" {
                failure.armed = false; return ["success": false, "error": "Injected config read failure"]
            }
            return response
        })
        await model.start(); await model.openSample(); failure.armed = true
        let result = await model.updateSettings(["layer_height": "0.16"])
        guard case .committed(let saved, _) = result else { return XCTFail("Native settings must commit before injected refresh failure") }
        XCTAssertFalse(saved)
        let object = try XCTUnwrap(model.objects.first), pose = try XCTUnwrap(object.instances.first)
        var offset = pose.offset; offset[0] += 1
        _ = await model.transform(.init(objectID: object.id, instanceID: pose.id, offset: offset, rotation: pose.rotation, scale: pose.scale))
        XCTAssertNil(model.error)
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: storage); await restarted.start()
        XCTAssertNil(restarted.error); XCTAssertEqual(restarted.effectiveSettings["layer_height"], "0.16")
    }

    func testAcceptedPoseWithFailedFallbackRefreshReconcilesBeforeNextEdit() async throws {
        let storage = root()
        final class Failure { var armed = false; var needsFallback = false }
        let failure = Failure()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request, response in
            if failure.armed, request["command"] as? String == "transform",
               var document = response["document"] as? [String: Any],
               var objects = document["objects"] as? [[String: Any]], !objects.isEmpty,
               var volumes = objects[0]["volumes"] as? [[String: Any]], !volumes.isEmpty {
                // Simulate an incompatible presentation identity after a real
                // accepted native edit, forcing authoritative mesh refresh.
                failure.armed = false; failure.needsFallback = true
                volumes[0]["id"] = "injected-presentation-identity"
                objects[0]["volumes"] = volumes; document["objects"] = objects
                var changed = response; changed["document"] = document; return changed
            }
            if failure.needsFallback, request["command"] as? String == "snapshot" {
                failure.needsFallback = false
                return ["success": false, "error": "Injected mesh refresh failure"]
            }
            return response
        })
        await model.start(); await model.openSample()
        let object = try XCTUnwrap(model.objects.first), pose = try XCTUnwrap(object.instances.first)
        failure.armed = true
        var offset = pose.offset; offset[0] += 1
        _ = await model.transform(.init(objectID: object.id, instanceID: pose.id, offset: offset, rotation: pose.rotation, scale: pose.scale))
        XCTAssertNotNil(model.error)
        offset[0] += 2
        _ = await model.transform(.init(objectID: object.id, instanceID: pose.id, offset: offset, rotation: pose.rotation, scale: pose.scale))
        XCTAssertNil(model.error)
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: storage); await restarted.start()
        XCTAssertNil(restarted.error); assertVertices(vertices(model), vertices(restarted))
        XCTAssertEqual(restarted.objects.first?.instances.first?.offset[0], offset[0])
    }

    func testPreservedLargeProjectRecordsResourcesAcrossEditingAndSlicing() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Private simulator fixture only")
        #else
        guard let path = ProcessInfo.processInfo.environment["STUDIO_TEST_SCENE_RECOVERY_3MF"],
              !path.isEmpty, FileManager.default.fileExists(atPath: path) else { throw XCTSkip("Preserved model unavailable") }
        let file = URL(fileURLWithPath: path)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root()); await model.start()
        try await measure(.openProject) { await model.open(url: file) }
        XCTAssertNil(model.error)
        if model.plateLayout.count == 1 { await model.addPlate() }
        func change(_ scope: StudioSliceResourceSampler.Scope) async throws {
            let object = try XCTUnwrap(model.objects.max { $0.dimensions.reduce(1, *) < $1.dimensions.reduce(1, *) }), pose = try XCTUnwrap(object.instances.first)
            var offset = pose.offset, rotation = pose.rotation, scale = pose.scale
            if scope == .move { offset[0] += 1 }
            if scope == .rotate { rotation[2] += 5 }
            if scope == .scale { scale = scale.map { $0 * 1.01 } }
            try await measure(scope) {
                _ = await model.transform(.init(objectID: object.id, instanceID: pose.id, offset: offset, rotation: rotation, scale: scale))
            }
            XCTAssertNil(model.error)
        }
        try await change(.move); try await change(.rotate); try await change(.scale)
        try await measure(.settings) { _ = await model.updateSettings(["layer_height": "0.16"]) }
        XCTAssertNil(model.error)
        try await measure(.arrange) { await model.arrangePlate(0) }
        XCTAssertNil(model.error)
        let populated = try XCTUnwrap(model.plateLayout.nonEmptyPlates.first)
        await model.selectPlate(populated.index)
        XCTAssertTrue(model.canSlice)
        try await measure(.slicePlate) { await model.slice() }
        XCTAssertNil(model.error); XCTAssertNotNil(model.summary)
        #endif
    }
}
