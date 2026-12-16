import Foundation
import UniformTypeIdentifiers
import XCTest
import Combine
@testable import Studio

/// The project action queue (StudioActionLane): nothing is dropped, order is
/// kept, conflicts say why, progress shows only for long work.
@MainActor final class StudioActionQueueTests: XCTestCase {
    /// A gate a running action waits on until the test opens it.
    @MainActor private final class Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var open = false
        func wait() async { if open { return }; await withCheckedContinuation { waiters.append($0) } }
        func release() { open = true; waiters.forEach { $0.resume() }; waiters = [] }
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    func testQuietReadsAndEstimatesDoNotPublishWorkspaceWorkingButEditingStillResumesObservers() async throws {
        let lane = StudioActionLane(progressDelay: .seconds(10))
        var reported: [Bool] = []
        lane.workingChanged = { reported.append($0) }
        try await lane.run(.read, label: "Pick") { XCTAssertTrue(lane.isWorking) }
        try await lane.run(.estimate, label: "Estimate") { XCTAssertTrue(lane.isWorking) }
        XCTAssertTrue(reported.isEmpty)
        let gate = Gate()
        let edit = Task { try await lane.run(.edit, label: "Edit") { await gate.wait() } }
        await settle()
        XCTAssertEqual(reported, [true])
        let read = Task { try await lane.run(.read, label: "Refresh") { XCTAssertTrue(lane.isWorking) } }
        await settle(); gate.release()
        try await edit.value; try await read.value
        XCTAssertEqual(reported, [true, false], "Editor observers still receive the end of user work before a quiet read")
        XCTAssertFalse(lane.isWorking)
    }

    func testActionsAskedDuringARunningActionRunAfterwardsInOrderAndNoneIsDropped() async throws {
        let lane = StudioActionLane(progressDelay: .seconds(10))
        let gate = Gate()
        var order: [String] = []
        let first = Task { try await lane.run(.edit, label: "A") { order.append("A start"); await gate.wait(); order.append("A end") } }
        await settle()
        XCTAssertTrue(lane.isWorking)
        var later: [Task<Void, Error>] = []
        for name in ["B", "C", "D"] {
            later.append(Task { try await lane.run(.edit, label: name) { order.append(name) } })
            await settle()
        }
        XCTAssertEqual(order, ["A start"], "Later actions wait; none runs beside A")
        XCTAssertEqual(lane.waitingKinds, [.edit, .edit, .edit])
        gate.release()
        try await first.value
        for task in later { try await task.value }
        XCTAssertEqual(order, ["A start", "A end", "B", "C", "D"])
        XCTAssertFalse(lane.isWorking)
    }

    func testAnEditStopsARunningSliceAndQueuedSlicesThenRuns() async throws {
        let lane = StudioActionLane(progressDelay: .seconds(10))
        let gate = Gate()
        var stops = 0
        lane.stopRunningSlice = { stops += 1; gate.release() }
        var order: [String] = []
        let slice = Task { try await lane.run(.slice, label: "Slicing…") {
            order.append("slice"); await gate.wait()
            if lane.runningWasStopped { throw CancellationError() }
        } }
        await settle()
        let queuedSlice = Task { try await lane.run(.slice, label: "Slicing again…") { order.append("second slice") } }
        await settle()
        let edit = Task { try await lane.run(.edit, label: "Edit") { order.append("edit") } }
        try await edit.value
        XCTAssertEqual(stops, 1, "The edit stopped the running slice")
        do { try await slice.value; XCTFail("The slice should end canceled") } catch is CancellationError {}
        do { try await queuedSlice.value; XCTFail("The queued slice should be stopped") } catch is StudioActionStopped {}
        XCTAssertEqual(order, ["slice", "edit"], "The stale slice never ran; the edit did")
    }

    func testSlicesAndReadsDoNotStopASlice() async throws {
        let lane = StudioActionLane(progressDelay: .seconds(10))
        var stops = 0
        lane.stopRunningSlice = { stops += 1 }
        let gate = Gate()
        let slice = Task { try await lane.run(.slice, label: "Slice") { await gate.wait() } }
        await settle()
        let read = Task { try await lane.run(.read, label: "Read") { 1 } }
        await settle()
        XCTAssertEqual(stops, 0)
        gate.release()
        try await slice.value
        let value = try await read.value
        XCTAssertEqual(value, 1)
    }

    func testAnActionAskedForBeforeAnotherProjectOpenedSaysWhy() async throws {
        let lane = StudioActionLane(progressDelay: .seconds(10))
        let gate = Gate()
        let open = Task { try await lane.run(.document, label: "Opening…") { await gate.wait(); lane.projectReplaced() } }
        await settle()
        let edit = Task { try await lane.run(.edit, label: "Arranging the plate…") { XCTFail("Must not run on the new project") } }
        let append = Task { try await lane.run(.importEdit, label: "Adding a model…") { XCTFail("Must not import into the new project") } }
        let read = Task { try await lane.run(.read, label: "Catalog") { "ok" } }
        await settle()
        gate.release()
        try await open.value
        do { try await edit.value; XCTFail("Expected a conflict") }
        catch let conflict as StudioActionConflict {
            XCTAssertEqual(conflict.message, "Another project was opened before \"Arranging the plate\" could run, so it was skipped.")
        }
        do { try await append.value; XCTFail("Expected an import conflict") }
        catch is StudioActionConflict {}
        let value = try await read.value
        XCTAssertEqual(value, "ok", "Reads don't belong to a project")
        // After the open, new edits run normally.
        try await lane.run(.edit, label: "Edit") {}
    }

    func testProgressShowsOnlyForWorkLongerThanTheDelayAndNeverFlickersBetweenLongActions() async throws {
        let lane = StudioActionLane(progressDelay: .milliseconds(80))
        var shown: [String?] = []
        lane.progressChanged = { shown.append($0) }
        try await lane.run(.edit, label: "Quick") {}
        try await lane.run(.edit, label: "Quick too") { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(shown, [], "Quick actions never show progress")
        try await lane.run(.read, label: "Long read") { try await Task.sleep(for: .milliseconds(200)) }
        XCTAssertEqual(shown, [], "Quiet reads never show progress")
        let gate = Gate()
        let long = Task { try await lane.run(.slice, label: "Slicing…") { await gate.wait() } }
        let next = Task { try await lane.run(.output, label: "Saving…") { try await Task.sleep(for: .milliseconds(10)) } }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(shown, ["Slicing…"])
        gate.release()
        try await long.value; try await next.value
        XCTAssertEqual(shown, ["Slicing…", "Saving…", nil], "Handed straight to the next action, then cleared once")
    }

    func testLongEditsStayQuietAndLongDocumentAndSliceStillShowProgress() async throws {
        let lane = StudioActionLane(progressDelay: .milliseconds(40))
        XCTAssertTrue(StudioActionKind.edit.showsProgress, "Quiet edits still clear and report status")
        XCTAssertTrue(StudioActionKind.importEdit.stopsSlices, "Adding a model remains a project edit")
        var shown: [String?] = [], working: [Bool] = []
        lane.progressChanged = { shown.append($0) }
        lane.workingChanged = { working.append($0) }
        let editGate = Gate()
        let edit = Task { try await lane.run(.edit, label: "Updating…") { await editGate.wait() } }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(lane.isWorking); XCTAssertEqual(working, [true])
        XCTAssertNil(lane.visibleLabel); XCTAssertTrue(shown.isEmpty)
        editGate.release(); try await edit.value
        XCTAssertEqual(working, [true, false])
        for kind in [StudioActionKind.document, .importEdit, .slice, .output] {
            let gate = Gate(), label = "Long \(kind)"
            let action = Task { try await lane.run(kind, label: label) { await gate.wait() } }
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertEqual(lane.visibleLabel, label)
            gate.release(); try await action.value
            XCTAssertNil(lane.visibleLabel)
        }
    }

    func testVisibleDocumentProgressClearsBeforeQueuedEdit() async throws {
        let lane = StudioActionLane(progressDelay: .milliseconds(40))
        var shown: [String?] = []
        lane.progressChanged = { shown.append($0) }
        let documentGate = Gate(), editGate = Gate()
        let document = Task { try await lane.run(.document, label: "Opening…") { await documentGate.wait() } }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(lane.visibleLabel, "Opening…")
        let edit = Task { try await lane.run(.edit, label: "Updating…") { await editGate.wait() } }
        await settle(); documentGate.release(); try await document.value
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(lane.running?.kind, .edit); XCTAssertNil(lane.visibleLabel)
        XCTAssertEqual(shown, ["Opening…", nil])
        editGate.release(); try await edit.value
    }

    func testAnActionCallingAnotherLaneMethodRunsInsideItAndATaskItSpawnsQueues() async throws {
        let lane = StudioActionLane(progressDelay: .seconds(10))
        var order: [String] = []
        var spawned: Task<Void, Error>?
        try await lane.run(.edit, label: "Outer") {
            order.append("outer")
            try await lane.run(.read, label: "Inner") { order.append("inner") }
            spawned = Task { try await StudioActionLane.$owner.withValue(nil) { try await lane.run(.edit, label: "Later") { order.append("later") } } }
            await settle()
            order.append("outer end")
        }
        try await spawned?.value
        XCTAssertEqual(order, ["outer", "inner", "outer end", "later"])
    }

    func testUserActionsStopBackgroundEstimates() async throws {
        let lane = StudioActionLane(progressDelay: .seconds(10))
        let gate = Gate()
        var stops = 0
        lane.stopRunningEstimate = { stops += 1; gate.release() }
        let estimate = Task { try await lane.run(.estimate, label: "Estimate") { await gate.wait(); if lane.runningWasStopped { throw CancellationError() } } }
        await settle()
        let waitingEstimate = Task { try await lane.run(.estimate, label: "Estimate again") {} }
        await settle()
        try await lane.run(.edit, label: "Edit") {}
        XCTAssertEqual(stops, 1)
        do { try await estimate.value; XCTFail() } catch is CancellationError {}
        do { try await waitingEstimate.value; XCTFail() } catch is StudioActionStopped {}
    }

    // MARK: - The model through the queue (real engine)

    private func storage(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioActionQueueTests/\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func cubeProject(_ label: String, filaments: [String] = ["Generic PLA"], progressDelay: Duration = .milliseconds(400)) async throws -> StudioModel {
        let root = try storage(label)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, progressDelay: progressDelay)
        await model.start(); XCTAssertNil(model.error)
        var setup = StudioPackageUITestFixture.singleNozzleSetup
        setup.filaments = filaments; setup.filamentMap = filaments.map { _ in 1 }; setup.filamentVolumeMap = filaments.map { _ in 0 }
        let selected = await model.selectProfiles(setup)
        XCTAssertTrue(selected, model.error ?? "")
        let cube = root.appendingPathComponent("cube.stl")
        try StudioPackageUITestFixture.writeCube(to: cube)
        await model.open(url: cube)
        XCTAssertNil(model.error); XCTAssertEqual(model.objects.count, 1)
        return model
    }

    func testRealRoutineEditsNeverPublishAnUpdatingOverlay() async throws {
        let model = try await cubeProject("quiet-real-edits", progressDelay: .zero)
        var appearances = 0
        let observation = model.$activityVisible.dropFirst().sink { visible in
            if visible { appearances += 1 }
        }
        defer { observation.cancel() }
        let settings = await model.updateSettings(["wall_loops": "5"])
        XCTAssertTrue(settings.didCommit)
        await model.addShape(.cube, size: 8)
        await model.arrangeAll()
        await model.undo()
        XCTAssertNil(model.error)
        XCTAssertEqual(appearances, 0, "Native progress callbacks and queue work must stay quiet for routine edits")
        XCTAssertFalse(model.activityVisible)
        XCTAssertTrue(model.canUndo)
    }

    func testThreeQuickUndosAllApplyInOrder() async throws {
        let model = try await cubeProject("three-undos")
        let original = model.objects.map(\.id)
        for shape in [StudioModel.Shape.cube, .cylinder, .sphere] { await model.addShape(shape, size: 10) }
        XCTAssertEqual(model.objects.count, 4)
        // Three taps before the first finishes: all three run, one after another.
        let taps = (0..<3).map { _ in Task { await model.undo() } }
        for tap in taps { await tap.value }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.map(\.id), original, "Three undos removed the three shapes")
        XCTAssertTrue(model.canRedo)
        // Opening the cube started the history: one more tap says why.
        await model.undo()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.notice, "Nothing more to undo.", "A tap with nothing left says why instead of failing")
        XCTAssertFalse(model.working)
    }

    func testEditsQueuedWhileWorkingAllApplyAndControlsAreNotBusy() async throws {
        let model = try await cubeProject("queued-edits")
        let first = Task { await model.addShape(.cube, size: 8) }
        await Task.yield()
        XCTAssertFalse(model.busy, "Ordinary work never makes the project busy (nothing is greyed out)")
        let second = Task { await model.addShape(.cone, size: 8) }
        let third = Task { await model.arrangeAll() }
        await first.value; await second.value; await third.value
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 3, "No tap was dropped")
        XCTAssertFalse(model.activityVisible)
        XCTAssertEqual(model.status, "Ready")
    }

    func testAnActionOnADeletedObjectSaysWhyOnce() async throws {
        let model = try await cubeProject("deleted-object")
        await model.addShape(.cube, size: 8)
        let shape = try XCTUnwrap(model.selectedObject)
        let delete = Task { await model.delete(shape) }
        let rename = Task { await model.rename(shape, to: "Too late") }
        let orient = Task { await model.orient(shape) }
        await delete.value; await rename.value; await orient.value
        XCTAssertNil(model.error, "A conflict is a note, not an error")
        XCTAssertEqual(model.notice, "\u{201C}\(shape.name)\u{201D} was removed before this could run.")
        XCTAssertFalse(model.objects.contains { $0.id == shape.id })
    }

    func testAnEditDuringASliceStopsTheSliceAndApplies() async throws {
        let model = try await cubeProject("edit-during-slice")
        let slice = Task { await model.slice() }
        for _ in 0..<400 where !model.slicing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(model.slicing, "The slice started")
        let result = await model.updateSettings(["layer_height": "0.24"])
        XCTAssertTrue(result.didCommit)
        await slice.value
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.24")
        XCTAssertNil(model.error)
        XCTAssertNotEqual(model.status, "Slicing canceled", "A slice an edit replaced isn't reported as canceled")
        XCTAssertNil(model.preview, "The stopped slice left no stale result")
        // Slicing again works and describes the edited project.
        await model.slice()
        XCTAssertNil(model.error)
        XCTAssertNotNil(model.preview)
    }

    func testQuickFilamentChipChangesShowAtOnceAndBothApply() async throws {
        let model = try await cubeProject("chips", filaments: ["Generic PLA", "Generic PLA"])
        let colors = try XCTUnwrap(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode))
        func recolor(_ index: Int, _ hex: String) -> Task<Bool, Never> {
            var next = colors; next[index] = hex
            let revision = model.profileRevision
            return Task {
                await model.selectProfiles(model.selection, expectedRevision: revision, materialColors: next,
                                           rebase: StudioSelectionEdit { _, current in current?[index] = hex })
            }
        }
        let red = recolor(0, "#FF0000"), blue = recolor(1, "#0000FF")
        await settle()
        let shown = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        XCTAssertEqual(shown?.map { $0.uppercased() }, ["#FF0000", "#0000FF"], "Both chips show their new colour at once")
        let first = await red.value, second = await blue.value
        XCTAssertTrue(first, model.error ?? ""); XCTAssertTrue(second, model.error ?? "")
        let applied = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        XCTAssertEqual(applied?.map { String($0.uppercased().prefix(7)) }, ["#FF0000", "#0000FF"], "The second change didn't undo the first")
    }

    // MARK: - Filament removal (desktop delete filament)

    func testRemovingTheLastFilamentMovesItsObjectsToFilamentOneAndUndoesInOneStep() async throws {
        let model = try await cubeProject("remove-filament", filaments: ["Generic PLA", "Generic PETG"])
        let cube = try XCTUnwrap(model.objects.first)
        await model.setFilament(2, for: cube)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.first?.filament, 2)
        let text = StudioSidebar.removalText(selection: model.selection, objects: model.objects, catalog: model.catalog)
        XCTAssertTrue(text.hasPrefix("Removed filament 2"), text)
        XCTAssertTrue(text.hasSuffix("1 object now uses filament 1."), text)
        var proposed = model.selection
        var colors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        StudioSidebar.removeLastFilament(&proposed, colors: &colors)
        XCTAssertEqual(proposed.filaments, ["Generic PLA"])
        let removed = await model.selectProfiles(proposed, expectedRevision: model.profileRevision, materialColors: colors,
                                                 removingFilament: 1)
        XCTAssertTrue(removed, model.error ?? "")
        XCTAssertEqual(model.selection.filaments, ["Generic PLA"])
        XCTAssertEqual(model.objects.first?.filament, 1, "The object on the removed filament now prints with filament 1")
        await model.undo()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.selection.filaments, ["Generic PLA", "Generic PETG"], "One undo brings the filament back")
        XCTAssertEqual(model.objects.first?.filament, 2, "…and the object's assignment")
        // The named filament must be the one that leaves.
        var other = model.selection; other.filaments = ["Generic PETG"]; other.filamentMap = [1]; other.filamentVolumeMap = [0]
        let refused = await model.selectProfiles(other, removingFilament: 1)
        XCTAssertFalse(refused)
        XCTAssertEqual(model.selection.filaments, ["Generic PLA", "Generic PETG"])
    }

    /// Desktop's Merge with: filament 1 leaves and its cube uses filament 2
    /// (now filament 1); the engine is told the target.
    func testMergingAFilamentMovesItsObjectsToTheChosenOne() async throws {
        let model = try await cubeProject("merge-filament", filaments: ["Generic PLA", "Generic PETG"])
        XCTAssertEqual(model.objects.first?.filament, 1)
        var proposed = model.selection
        var colors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        StudioSidebar.removeFilament(0, &proposed, colors: &colors)
        let merged = await model.selectProfiles(proposed, expectedRevision: model.profileRevision, materialColors: colors,
                                                removingFilament: 0, mergingInto: 1)
        XCTAssertTrue(merged, model.error ?? "")
        XCTAssertEqual(model.selection.filaments, ["Generic PETG"])
        XCTAssertEqual(model.objects.first?.filament, 1, "The cube now prints with the merged-into filament")
        await model.undo()
        XCTAssertEqual(model.selection.filaments, ["Generic PLA", "Generic PETG"])
    }

    /// Desktop deletes any filament: filament 1 here, so the cube on filament 2
    /// becomes filament 1 (it shifts down) and nothing is lost.
    func testRemovingTheFirstFilamentShiftsTheOthersDown() async throws {
        let model = try await cubeProject("remove-first-filament", filaments: ["Generic PLA", "Generic PETG"])
        let cube = try XCTUnwrap(model.objects.first)
        await model.setFilament(2, for: cube)
        let text = StudioSidebar.removalText(selection: model.selection, objects: model.objects, catalog: model.catalog, index: 0)
        XCTAssertTrue(text.hasPrefix("Removed filament 1"), text)
        var proposed = model.selection
        var colors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        StudioSidebar.removeFilament(0, &proposed, colors: &colors)
        XCTAssertEqual(proposed.filaments, ["Generic PETG"])
        let removed = await model.selectProfiles(proposed, expectedRevision: model.profileRevision, materialColors: colors, removingFilament: 0)
        XCTAssertTrue(removed, model.error ?? "")
        XCTAssertEqual(model.selection.filaments, ["Generic PETG"])
        XCTAssertEqual(model.objects.first?.filament, 1, "Filament 2 is now filament 1")
        await model.undo()
        XCTAssertEqual(model.selection.filaments, ["Generic PLA", "Generic PETG"])
        XCTAssertEqual(model.objects.first?.filament, 2)
    }

    // MARK: - Import

    func testImportTypesAreDeclaredAndAcceptEveryDesktopModelFormat() throws {
        XCTAssertEqual(StudioImportFile.threeMF.identifier, "com.bambulab.3mf")
        XCTAssertEqual(StudioImportFile.stl.identifier, "public.standard-tesselated-geometry-format")
        XCTAssertEqual(StudioImportFile.step.identifier, "com.bambulab.step")
        XCTAssertEqual(StudioImportFile.amf.identifier, "com.bambulab.amf")
        XCTAssertEqual(StudioImportFile.oltp.identifier, "com.bambulab.oltp")
        XCTAssertEqual(StudioImportFile.objMaterial.identifier, "org.polyform.studio.obj-material")
        // Desktop FT_MODEL on macOS, every extension offered by the picker.
        let types = StudioImportFile.contentTypes
        for ext in ["3mf", "stl", "oltp", "stp", "step", "svg", "amf", "obj", "gltf", "glb", "fbx", "usd", "usda", "usdc", "usdz", "abc", "ply"] {
            XCTAssertTrue(types.contains { $0.tags[.filenameExtension]?.contains(ext) == true || $0.preferredFilenameExtension == ext },
                          "\(ext) is offered")
        }
        XCTAssertFalse(types.contains { $0.isDynamic && $0.preferredFilenameExtension == "step" }, "STEP uses the declared type")
        XCTAssertTrue(StudioImportFile.importTypes.contains(StudioImportFile.objMaterial), "An MTL can be chosen with its OBJ")
        XCTAssertFalse(StudioImportFile.partTypes.contains { $0.conforms(to: .svg) }, "An SVG is no part file")
        XCTAssertTrue(StudioImportFile.isSupported(URL(fileURLWithPath: "/a/Model.3MF")))
        XCTAssertNil(StudioImportFile.problem(with: URL(fileURLWithPath: "/a/b.stl")))
        XCTAssertNil(StudioImportFile.problem(with: URL(fileURLWithPath: "/a/Bracket.step")), "STEP opens")
        XCTAssertNil(StudioImportFile.problem(with: URL(fileURLWithPath: "/a/Bracket.STP")))
        XCTAssertEqual(StudioImportFile.problem(with: URL(fileURLWithPath: "/a/notes.txt")),
                       "Polyform Slicer opens 3MF, STL, STEP, OBJ, AMF, SVG, glTF, FBX, USD, PLY and Alembic files.")
        XCTAssertEqual(UTType.studioProject.identifier, "com.bambulab.3mf")
        let declared = Bundle.main.object(forInfoDictionaryKey: "UTImportedTypeDeclarations") as? [[String: Any]] ?? []
        let identifiers = declared.compactMap { $0["UTTypeIdentifier"] as? String }
        for identifier in ["com.bambulab.3mf", "public.standard-tesselated-geometry-format", "com.bambulab.step", "com.bambulab.amf",
                           "com.bambulab.oltp", "org.polyform.studio.obj-material"] {
            XCTAssertTrue(identifiers.contains(identifier), identifier)
        }
        // "Open in Studio" from Files and Safari: every model format but SVG,
        // as an alternate handler (other apps own these formats).
        let documents = Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]] ?? []
        let opened = documents.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        XCTAssertEqual(Set(opened), ["com.bambulab.3mf", "public.standard-tesselated-geometry-format", "public.geometry-definition-format",
                                     "com.bambulab.step", "com.bambulab.amf", "com.bambulab.oltp", "org.khronos.gltf", "org.khronos.glb",
                                     "com.autodesk.mac.fbx", "com.pixar.universal-scene-description",
                                     "com.pixar.universal-scene-description-utf8", "com.pixar.universal-scene-description-binary",
                                     "com.pixar.universal-scene-description-mobile", "public.alembic", "public.polygon-file-format"])
        XCTAssertTrue(documents.allSatisfy { $0["LSHandlerRank"] as? String == "Alternate" })
    }

    func testA3MFProjectIsRecognisedByItsSettingsWithoutReadingModels() throws {
        let sample = Bundle.main.bundleURL.appendingPathComponent("Fixtures/painted-two-material-bridge.3mf")
        let names = try StudioImportFile.zipEntryNames(sample)
        XCTAssertTrue(names.contains("3D/3dmodel.model"))
        XCTAssertTrue(StudioImportFile.carriesProjectSettings(sample))
        let filaments = try XCTUnwrap(StudioImportFile.projectFilaments(sample), "The project's settings are readable (deflate)")
        XCTAssertEqual(filaments.names.count, 2)
        let stl = try storage("zip").appendingPathComponent("cube.stl")
        try StudioPackageUITestFixture.writeCube(to: stl)
        XCTAssertFalse(StudioImportFile.carriesProjectSettings(stl))
    }

    func testAdding3MFAndSeveralFilesKeepsTheProjectAndUndoesEachFile() async throws {
        let model = try await cubeProject("add-3mf")
        let title = model.title, settings = model.effectiveSettings["print_settings_id"]
        let sample = Bundle.main.bundleURL.appendingPathComponent("Fixtures/painted-two-material-bridge.3mf")
        let stl = try storage("add-3mf-stl").appendingPathComponent("second.stl")
        try StudioPackageUITestFixture.writeCube(to: stl)
        await model.addModels([sample, stl])
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 3, "The 3MF's object and the STL joined the project")
        XCTAssertEqual(model.title, title, "Adding models doesn't open another project")
        XCTAssertEqual(model.effectiveSettings["print_settings_id"], settings, "The project's own settings are kept")
        // Desktop adds the filaments the project file brings, so its parts keep filament 2.
        XCTAssertEqual(model.notice, "Added 1 filament for painted-two-material-bridge.3mf.")
        XCTAssertEqual(model.selection.filaments.count, 2)
        XCTAssertTrue(model.objects.contains { $0.partFilaments.contains(2) }, "The 3MF's second-filament parts kept filament 2")
        await model.undo()
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertEqual(model.selection.filaments.count, 2)
        await model.undo()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 1)
        XCTAssertEqual(model.selection.filaments.count, 1, "One undo removes the 3MF and its palette")
        XCTAssertEqual(StudioModel.importNote(["filament_remap": ["used": 4, "available": 2]], file: "Big.3mf"),
                       "Big.3mf uses 4 filaments and this project has 2. Its parts on filaments 3–4 now use filament 1.")
    }

    // MARK: - One-tap sync

    func testSyncSummaryAndNozzleSides() {
        XCTAssertEqual(StudioPrinterSyncAction.summary(filaments: 6, nozzleSides: [0, 1], substitutes: 0), "Synced 6 filaments and both nozzles.")
        XCTAssertEqual(StudioPrinterSyncAction.summary(filaments: 1, nozzleSides: nil, substitutes: 1), "Synced 1 filament. 1 spool uses a generic preset.")
        XCTAssertEqual(StudioPrinterSyncAction.summary(filaments: 0, nozzleSides: [1], substitutes: 0), "Synced the right nozzle.")
        let binding = StudioH2CObservationBinding(deviceKey: "SYNC", transportSessionID: UUID(), selectionGeneration: 1, connectionGeneration: 1)
        let nozzles: [StudioPrinterNozzle] = [
            .init(id: 1, position: nil, location: nil, diameter: 0.4, type: "HS01", status: 0, filamentID: nil, color: nil, wear: nil),
            .init(id: 0, position: nil, location: nil, diameter: 0.6, type: "HS01", status: 0, filamentID: nil, color: nil, wear: nil),
            .init(id: 16, position: nil, location: nil, diameter: 0.4, type: "HS01", status: 0, filamentID: nil, color: nil, wear: nil)]
        let inventory = StudioPrinterSyncInventory(kind: .printer, binding: binding, model: "Bambu Lab H2C", nozzles: nozzles)
        XCTAssertEqual(StudioPrinterSyncAction.sizes(inventory), [0.4, 0.6], "Mixed sizes are a real choice")
        XCTAssertEqual(StudioPrinterSyncAction.sides(inventory, diameter: 0.4), [0, 1])
        XCTAssertEqual(StudioPrinterSyncAction.sides(inventory, diameter: 0.6), [1])
    }

    func testSyncPicksEachSpoolsPresetLikeDesktop() {
        var catalog = ProfileCatalogState()
        catalog.filaments = [
            StudioPreset(name: "Bambu PLA Basic", alias: "PLA Basic", compatible: true, system: true, filamentType: "PLA",
                         filamentID: "GFA00", settingID: "GFSA00"),
            StudioPreset(name: "Generic PETG", alias: "Generic PETG", compatible: true, system: true, filamentType: "PETG", filamentID: "GFG99")]
        let binding = StudioH2CObservationBinding(deviceKey: "SYNC", transportSessionID: UUID(), selectionGeneration: 1, connectionGeneration: 1)
        let slots: [StudioPrinterSyncSlot] = [
            .init(amsID: 0, trayID: 0, physicalExtruderID: 0, filamentID: "GFA00", presetID: "GFSA00", material: "PLA", color: "#218959FF"),
            .init(amsID: 0, trayID: 1, physicalExtruderID: 0, filamentID: "", presetID: "", material: "PETG", color: "#20242AFF")]
        let inventory = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: slots)
        let picked = StudioPrinterSyncAction.presets(for: inventory, catalog: catalog, current: ProfileSelection())
        XCTAssertEqual(picked.selected["0:0"], "Bambu PLA Basic")
        XCTAssertEqual(picked.selected["0:1"], "Generic PETG", "An unknown spool gets Generic <type>")
        XCTAssertEqual(picked.substitutes, 1)
    }

    func testSyncWithoutAConnectedPrinterAsksToConnect() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try storage("sync-offline"))
        await model.start()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), modelHistory: .fixture(session: UUID()))
        let outcome = await StudioPrinterSyncAction.run(model: model, device: device, nozzles: true)
        XCTAssertEqual(outcome, .needsConnection)
        XCTAssertEqual(StudioPrinterSyncAction.connectText, "Connect to your printer to sync.")
    }

    /// A field committing the same value twice must not add a second undo step.
    func testAMoveToWhereTheObjectAlreadyIsIsANoOp() {
        let instance = StudioInstance(id: "i", offset: [80, 100, 0], rotation: [0, 0, 0], scale: [1, 1, 1])
        let same = StudioViewportTransform(objectID: "o", instanceID: "i", offset: [80.0004, 100, 0], rotation: [0, 0, 0], scale: [1, 1, 1])
        let moved = StudioViewportTransform(objectID: "o", instanceID: "i", offset: [600, 100, 0], rotation: [0, 0, 0], scale: [1, 1, 1])
        XCTAssertTrue(StudioModel.samePose(instance, same))
        XCTAssertFalse(StudioModel.samePose(instance, moved))
    }

    /// Several edits sent as one core "batch" are one named undo step.
    func testABatchIsOneNamedUndoStep() {
        let op: [String: Any] = ["command": "duplicate", "object_id": "o", "instance_id": "i", "translation_mm": [10, 0, 0]]
        XCTAssertEqual(StudioUndoHistory.name(for: ["command": "batch", "ops": [op, op, op]], objects: []), "Clone ×3")
        XCTAssertEqual(StudioUndoHistory.name(for: ["command": "batch", "ops": [op], "label": "Auto Orient All"], objects: []),
                       "Auto Orient All")
        var history = StudioUndoHistory()
        history.record(["command": "batch", "ops": [op, op]], objects: [], plates: StudioPlateLayout())
        XCTAssertEqual(history.undoTitle, "Undo Clone ×2")
    }

    /// Layer markers come from the snapshot per plate and land on preview layers.
    func testLayerMarkersParsePerPlateAndFindTheirLayer() {
        let json: [[String: Any]] = [["plate": 1, "mode": 2, "items": [
            ["z": 2.0, "type": "pause", "filament": NSNull(), "color": "", "gcode": ""],
            ["z": 3.0, "type": "filament_change", "filament": 2, "color": "#FF0000", "gcode": ""],
            ["z": 4.0, "type": "custom", "filament": NSNull(), "color": "", "gcode": "M117 Hi"]]]]
        let plates = StudioLayerMarker.plates(from: json)
        XCTAssertEqual(plates.keys.sorted(), [1])
        XCTAssertEqual(plates[1]?.map(\.title), ["Pause", "Filament 2", "G-code"])
        XCTAssertEqual(plates[1]?.last?.gcode, "M117 Hi")
        XCTAssertEqual(StudioLayerMarker.layer(for: 3.0, in: [0.2, 1.0, 2.0, 3.0, 4.0]), 3)
        XCTAssertNil(StudioLayerMarker.layer(for: 3.05, in: [0.2, 1.0, 2.0, 3.0, 4.0]), "Only an exact layer height counts")
        XCTAssertEqual(StudioUndoHistory.name(for: ["command": "custom_gcode_set", "type": "pause"], objects: []), "Add Pause")
    }

    /// The flushing table parses per nozzle, clamps on Done and writes two settings.
    func testFlushingTableParsesClampsAndWritesSettings() throws {
        let json: [String: Any] = ["filaments": 2, "nozzle_labels": ["Left nozzle", "Right nozzle"],
                                   "colors": ["#FF0000", "#FFFFFF"], "types": ["PLA", "PETG"],
                                   "matrices": [[0, 280, 300, 0], [0, 150, 160, 0]], "multipliers": [1, 2],
                                   "auto": [[0, 250, 310, 0], [0, 140, 170, 0]], "max_volume": 900]
        var table = try XCTUnwrap(StudioFlushMatrix(json: json))
        XCTAssertEqual(table.nozzleLabels, ["Left nozzle", "Right nozzle"])
        table.matrices[1][1] = 2000
        table.matrices[0][0] = 55
        table.normalise()
        XCTAssertEqual(table.matrices[1][1], 450, "Clamped to 900 ÷ multiplier 2")
        XCTAssertEqual(table.matrices[0][0], 0, "The diagonal is always 0")
        XCTAssertEqual(table.settingValues["flush_volumes_matrix"], "0,280,300,0,0,450,160,0")
        XCTAssertEqual(table.settingValues["flush_multiplier"], "1,2")
        XCTAssertNil(StudioFlushMatrix(json: ["filaments": 1, "matrices": [[0]]]), "One filament has no table")
    }
}
