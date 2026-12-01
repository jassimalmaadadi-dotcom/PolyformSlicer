import XCTest
import Foundation
@testable import Studio

/// Uses the app's bundled profiles, immutable 3MF, ObjC++ bridge, and real slicer.
/// Each case retains its own storage directory for diagnosis; no user files are touched.
final class StudioModelTests: XCTestCase {
    func testImportedMachineCatalogUsesOnlyTheMatchingDeclaredSystemParent() {
        let parent = "Bambu Lab P1S 0.4 nozzle"
        let stock = ProfileCatalogState(["printers": [[
            "name": parent, "origin": "system", "printer_model": "Bambu Lab P1S",
            "printer_variant": "0.4", "nozzle_diameters": [0.4]
        ]]]).printers
        let settings = [
            "inherits_group": ";\"Generic PLA\";;\"" + parent + "\"",
            "filament_type": "PLA;PLA", "printer_model": "Bambu Lab P1S",
            "printer_variant": "0.4", "nozzle_diameter": "0.4",
            "printer_settings_id": parent + " - custom"
        ]
        XCTAssertEqual(StudioProfileChoice.declaredPrinterParent(in: settings, printers: stock), parent)
        for (key, value) in [
            ("inherits_group", ";;" + parent + ";"),
            ("inherits_group", ";" + parent),
            ("inherits_group", ";;;\"" + parent),
            ("printer_model", "Bambu Lab X1 Carbon"),
            ("printer_variant", "0.6"),
            ("nozzle_diameter", "0.4,0.4"),
            ("nozzle_diameter", "nan")
        ] {
            var invalid = settings
            invalid[key] = value
            XCTAssertNil(StudioProfileChoice.declaredPrinterParent(in: invalid, printers: stock), key)
        }
        XCTAssertNil(StudioProfileChoice.declaredPrinterParent(in: settings, printers: []))
        XCTAssertNil(StudioProfileChoice.declaredPrinterParent(in: settings, printers: stock + stock))
        var userParent = stock
        userParent[0].origin = .user
        XCTAssertNil(StudioProfileChoice.declaredPrinterParent(in: settings, printers: userParent))
    }

    @MainActor
    func testLibraryAppearsBeforeStartupAndCannotOpenUntilReady() async throws {
        let root = try makeStorageRoot("early-library")
        let id = UUID(), archiveID = UUID()
        let folder = root.appendingPathComponent("Library/" + id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let project = StudioLibraryProject(id: id, archiveID: archiveID, title: "Saved project",
            modified: Date(), objectCount: 1, triangles: [], fileBookmark: nil, changedSinceExport: true)
        try JSONEncoder().encode(project).write(to: folder.appendingPathComponent("project.json"))
        try Data("placeholder".utf8).write(to: folder.appendingPathComponent(archiveID.uuidString + ".3mf"))
        let damaged = root.appendingPathComponent("Library/" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: damaged.appendingPathComponent("project.json"))

        let reached = expectation(description: "Library published before profile startup")
        var release: CheckedContinuation<Void, Never>?
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, startupAfterLibrary: {
            await withCheckedContinuation { continuation in
                release = continuation
                reached.fulfill()
            }
        })
        let startup = Task { await model.start() }
        await fulfillment(of: [reached], timeout: 30)
        guard let release else { startup.cancel(); return }
        XCTAssertEqual(model.libraryProjects.map(\.id), [id])
        XCTAssertNotNil(model.libraryIssue, "A damaged tile is reported without hiding the healthy tile")
        XCTAssertFalse(model.initialized)
        let previousID = model.historyProjectID
        let opened = await model.openLibraryProject(project)
        XCTAssertFalse(opened)
        XCTAssertEqual(model.historyProjectID, previousID)
        release.resume()
        await startup.value
        XCTAssertTrue(model.initialized)
        XCTAssertEqual(model.libraryProjects.map(\.id), [id])
    }

    @MainActor
    func testGroupingQueueRefusesSupersededInventoryWithoutInstallingIt() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("grouping-stale-inventory"))
        await model.start(); try requireSuccess(model, "Start")
        var selection = ProfileSelection(); selection.filamentMapMode = .convenience
        let selected = await model.selectProfiles(selection); XCTAssertTrue(selected)
        let spools: [[[String: Any]]] = [[["type": "PLA", "color": "#FFFFFF", "tray": "Ext"]], []]
        let refused = await model.setMachineFilaments(spools, validate: { false })
        XCTAssertNil(refused)
        XCTAssertFalse(model.routingState.machineContext, "A superseded session must not populate native grouping")
        let accepted = await model.setMachineFilaments(spools, validate: { true })
        XCTAssertEqual(accepted, true)
        XCTAssertTrue(model.routingState.machineContext)
    }

    @MainActor
    func testCurrentMachineReportClearsOnlyItsResolvedConvenienceWarning() async throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("convenience-warning-refresh"))
        await model.start()
        try requireSuccess(model, "Start")
        var selection = ProfileSelection()
        selection.filamentMapMode = .convenience
        let applied = await model.selectProfiles(selection)
        XCTAssertTrue(applied)
        let warning = try XCTUnwrap(model.profileMappingIssue)
        XCTAssertEqual(model.error, warning)

        let spools: [[[String: Any]]] = [[
            ["type": "PLA", "color": "#FFFFFF", "tray": "Ext"]
        ], []]
        let changed = await model.setMachineFilaments(spools)
        XCTAssertEqual(changed, true)
        XCTAssertTrue(model.routingState.machineContext)
        XCTAssertNil(model.profileMappingIssue)
        XCTAssertNil(model.error, "A received report retires the matching startup warning")

        await model.addShape(.cube, size: 5)
        await model.slice()
        try requireSuccess(model, "Convenience slice")
        let previewID = try XCTUnwrap(model.preview).id
        let revision = model.documentRevision

        _ = await model.setMachineFilaments([])
        XCTAssertNotNil(model.profileMappingIssue)
        XCTAssertEqual(model.preview?.id, previewID, "A report gap must keep the completed preview visible")
        XCTAssertEqual(model.documentRevision, revision)
        model.error = "The imported file could not be read."
        _ = await model.setMachineFilaments(spools)
        XCTAssertNil(model.profileMappingIssue)
        XCTAssertEqual(model.preview?.id, previewID, "The same returning inventory must keep the preview")
        XCTAssertEqual(model.error, "The imported file could not be read.", "Unrelated errors must survive a report refresh")
    }

    @MainActor
    func testH2CProjectRecoverySliceExportAndUndo() async throws {
        let root = try makeStorageRoot("h2c-workflow")
        let fixture = Bundle.main.bundleURL.appendingPathComponent("Fixtures/painted-two-material-bridge.3mf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.path), "The app must bundle the authoritative 3MF.")

        var original: StudioModel? = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await original!.start()
        try requireSuccess(original!, "Start")
        XCTAssertTrue(original!.initialized)
        XCTAssertFalse(original!.catalog.printers.isEmpty)
        await original!.openSampleFixture()
        try requireSuccess(original!, "Open bundled fixture")
        XCTAssertTrue(original!.hasObjects)
        XCTAssertFalse(original!.meshes.isEmpty)

        var h2c = ProfileSelection()
        h2c.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        h2c.filamentMap = [1, 2]
        h2c.filamentVolumeMap = [0, 0]
        let applied = await original!.selectProfiles(h2c)
        try requireSuccess(original!, "Apply two-nozzle H2C setup")
        XCTAssertTrue(applied)
        XCTAssertEqual(original!.selection, h2c)
        XCTAssertEqual(original!.effectiveSettings["filament_map"], "1,2")

        // Reopening the setup sheet and applying its unchanged value must retain
        // the physical-nozzle mapping loaded from the effective project settings.
        let unchangedSelection = original!.selection
        let purgeMatrix = try XCTUnwrap(original!.effectiveSettings["flush_volumes_matrix"])
        XCTAssertEqual(purgeMatrix.split(separator: ",").count, 8, "Two nozzles each need a 2×2 material matrix")
        for iteration in 1...12 {
            let reapplied = await original!.selectProfiles(unchangedSelection)
            try requireSuccess(original!, "Reapply current setup \(iteration)")
            XCTAssertTrue(reapplied)
            XCTAssertEqual(original!.selection.filamentMap, [1, 2])
            XCTAssertEqual(original!.effectiveSettings["filament_map"], "1,2")
            XCTAssertEqual(original!.effectiveSettings["flush_volumes_matrix"], purgeMatrix,
                           "Repeated setup composition must preserve every nozzle's purge plane")
        }
        XCTAssertFalse(original!.dirty)
        let savedTitle = original!.title
        let savedObject = try XCTUnwrap(original!.objects.first)
        let savedInstance = try XCTUnwrap(savedObject.instances.first)
        let savedMeshCount = original!.meshes.count
        _ = try recoveryProject(at: root)
        original = nil

        // A fresh model must restore the saved project without the default
        // single-material startup profile replacing its two-material settings.
        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await recovered.start()
        try requireSuccess(recovered, "Relaunch recovery")
        XCTAssertEqual(recovered.title, savedTitle)
        XCTAssertEqual(recovered.selection, h2c)
        XCTAssertEqual(recovered.effectiveSettings["filament_map"], "1,2")
        XCTAssertEqual(recovered.meshes.count, savedMeshCount)
        XCTAssertFalse(recovered.dirty)
        let recoveredObject = try XCTUnwrap(recovered.objects.first { $0.name == savedObject.name })
        let recoveredInstance = try XCTUnwrap(recoveredObject.instances.first)
        assertVector(recoveredObject.dimensions, equals: savedObject.dimensions)
        assertVector(recoveredInstance.offset, equals: savedInstance.offset)

        // Exactly one real slice in this suite: both physical nozzles, painted
        // bridge geometry, adaptive layers, and supports come from the fixture.
        await recovered.slice()
        try requireSuccess(recovered, "Slice recovered H2C project")
        let preview = try XCTUnwrap(recovered.preview)
        let summary = try XCTUnwrap(recovered.summary)
        XCTAssertGreaterThan(summary.layers, 50)
        XCTAssertEqual(summary.layers, preview.layerHeights.count)
        XCTAssertGreaterThan(summary.estimatedSeconds, 0)
        XCTAssertEqual(summary.toolCount, 2)
        XCTAssertEqual(recovered.layerIndex, summary.layers - 1)
        XCTAssertEqual(recovered.workspace, .preview)
        XCTAssertTrue(recovered.canExportGcode)
        XCTAssertFalse((try XCTUnwrap(preview.segments)).isEmpty)
        XCTAssertTrue((try XCTUnwrap(preview.segments)).allSatisfy { $0.count == 20 && $0.allSatisfy(\.isFinite) })
        // Tool indices are zero based; role 10 is bridge and move type 10 is extrusion.
        XCTAssertTrue((try XCTUnwrap(preview.segments)).contains { $0[7] == 1 && $0[8] == 10 && $0[9] == 10 },
                      "The displayed toolpaths must include the second material's real bridge extrusion.")
        XCTAssertTrue(recovered.warnings.contains("not_support_traditional_timelapse"),
                      "The known upstream H2C warning must reach the model.")
        let sliceWarnings = recovered.warnings
        let meshVertexCounts = recovered.meshes.map { $0.vertices.count }

        await recovered.prepareProjectExport()
        try requireSuccess(recovered, "Save project after slicing")
        let projectExport = try XCTUnwrap(recovered.exportItem)
        XCTAssertEqual(projectExport.name, savedTitle + ".3mf")
        assertZip(projectExport.document.data)
        XCTAssertEqual(recovered.warnings, sliceWarnings, "Saving an unchanged revision must preserve slice warnings.")
        XCTAssertEqual(recovered.meshes.map { $0.vertices.count }, meshVertexCounts,
                       "A save response without mesh data must preserve the visible scene.")
        XCTAssertTrue(recovered.canExportGcode)
        XCTAssertNotNil(recovered.preview)

        await recovered.prepareGcodeExport()
        try requireSuccess(recovered, "Prepare generated G-code export")
        let gcodeExport = try XCTUnwrap(recovered.exportItem)
        XCTAssertEqual(gcodeExport.name, savedTitle + ".gcode")
        let gcode = try XCTUnwrap(String(data: gcodeExport.document.data, encoding: .utf8))
        XCTAssertGreaterThan(gcodeExport.document.data.count, 100_000)
        XCTAssertTrue(gcode.contains("G1 "), "The exported file must contain generated motion commands.")
        XCTAssertEqual(recovered.warnings, sliceWarnings)

        var movedOffset = recoveredInstance.offset
        movedOffset[0] += 3
        await recovered.transform(recoveredObject, offset: movedOffset,
                                  rotation: recoveredInstance.rotation, scale: recoveredInstance.scale)
        try requireSuccess(recovered, "Transform sliced object")
        let movedObject = try XCTUnwrap(recovered.objects.first { $0.id == recoveredObject.id })
        assertVector(try XCTUnwrap(movedObject.instances.first).offset, equals: movedOffset)
        XCTAssertEqual(recovered.preview?.id, preview.id)
        XCTAssertNotNil(recovered.summary)
        XCTAssertTrue(recovered.hasStaleLivePreview)
        XCTAssertFalse(recovered.canExportGcode, "G-code for the previous placement must become unavailable.")
        XCTAssertEqual(recovered.workspace, .preview, "Preview stays open with the last completed toolpaths.")
        XCTAssertTrue(recovered.canUndo)
        XCTAssertFalse(recovered.dirty, "A successful recovery save should commit the edit.")

        await recovered.undo()
        try requireSuccess(recovered, "Undo placement")
        let undone = try XCTUnwrap(recovered.objects.first { $0.name == savedObject.name })
        assertVector(try XCTUnwrap(undone.instances.first).offset, equals: recoveredInstance.offset)
        XCTAssertTrue(recovered.canRedo)
        XCTAssertEqual(recovered.preview?.id, preview.id)
        XCTAssertTrue(recovered.hasStaleLivePreview)
        XCTAssertFalse(recovered.canExportGcode, "Undo does not recreate a verified slice for the new revision.")

        let afterUndo = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await afterUndo.start()
        try requireSuccess(afterUndo, "Recover the undone placement")
        XCTAssertEqual(afterUndo.selection.filamentMap, [1, 2])
        let persisted = try XCTUnwrap(afterUndo.objects.first { $0.name == savedObject.name })
        assertVector(try XCTUnwrap(persisted.instances.first).offset, equals: recoveredInstance.offset)
    }

    @MainActor
    func testRecoveryPointerFailureRetainsDirtyEditAndVerifiedProjects() async throws {
        let root = try makeStorageRoot("recovery-pointer-failure")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start")
        await model.openSampleFixture()
        try requireSuccess(model, "Open bundled fixture")
        let previousProject = try recoveryProject(at: root)
        let previousBytes = try Data(contentsOf: previousProject)
        let previousFiles = try projectFiles(at: root)
        let object = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(object.instances.first)
        var movedOffset = instance.offset
        movedOffset[0] += 5

        // Cause the pointer replacement to fail after the native layer has
        // written and reopened its new project successfully.
        let pointer = root.appendingPathComponent("last-project.json")
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.createDirectory(at: pointer, withIntermediateDirectories: false)
        // A nonempty directory cannot be replaced by the atomic file write.
        try Data("test-owned blocker".utf8).write(to: pointer.appendingPathComponent("blocker"))
        await model.transform(object, offset: movedOffset, rotation: instance.rotation, scale: instance.scale)

        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.dirty, "Failure to update recovery must not claim the in-session change is saved.")
        let failure = try XCTUnwrap(model.error)
        XCTAssertTrue(failure.contains("automatic recovery could not be updated"), failure)
        XCTAssertEqual(model.status, "Needs attention")
        let changed = try XCTUnwrap(model.objects.first { $0.id == object.id })
        assertVector(try XCTUnwrap(changed.instances.first).offset, equals: movedOffset)
        XCTAssertTrue(model.canUndo)
        XCTAssertEqual(try Data(contentsOf: previousProject), previousBytes,
                       "The last verified project must remain byte-for-byte intact.")
        let nextFiles = try projectFiles(at: root)
        XCTAssertTrue(previousFiles.isSubset(of: nextFiles))
        let added = nextFiles.subtracting(previousFiles)
        XCTAssertEqual(added.count, 1, "The verified native save should survive the pointer failure for recovery.")
        for path in added { assertZip(try Data(contentsOf: URL(fileURLWithPath: path))) }

        // The recovery error recommends exporting; prove that operation remains
        // available and does not quietly mark the broken recovery pointer saved.
        await model.prepareProjectExport()
        try requireSuccess(model, "Export after recovery failure")
        assertZip(try XCTUnwrap(model.exportItem).document.data)
        XCTAssertTrue(model.dirty)
        XCTAssertEqual(try Data(contentsOf: previousProject), previousBytes)
    }

    @MainActor
    func testRejectedSettingsAndCorruptRecoveryRemainRecoverable() async throws {
        let root = try makeStorageRoot("rejected-settings-corrupt-recovery")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start")
        await model.openSampleFixture()
        try requireSuccess(model, "Open bundled fixture")
        var h2c = ProfileSelection()
        h2c.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        h2c.filamentMap = [1, 2]
        h2c.filamentVolumeMap = [0, 0]
        let applied = await model.selectProfiles(h2c)
        try requireSuccess(model, "Apply two-nozzle H2C setup")
        XCTAssertTrue(applied)
        let savedProject = try recoveryProject(at: root)
        let savedFiles = try projectFiles(at: root)
        let savedVersions = try Dictionary(uniqueKeysWithValues: savedFiles.map {
            ($0, try Data(contentsOf: URL(fileURLWithPath: $0)))
        })
        let pointer = root.appendingPathComponent("last-project.json")
        let savedPointer = try Data(contentsOf: pointer)
        let settings = model.effectiveSettings
        let objectIDs = model.objects.map(\.id)
        let objectNames = model.objects.map(\.name)
        let meshes = model.meshes
        let object = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(object.instances.first)

        await model.updateSettings(["layer_height": "not-a-number"])
        XCTAssertFalse(model.busy)
        XCTAssertFalse(try XCTUnwrap(model.error).isEmpty, "A malformed numeric setting must report a visible error.")
        XCTAssertEqual(model.status, "Needs attention")
        XCTAssertTrue(model.effectiveSettings == settings, "Rejecting a setting must preserve the complete effective configuration.")
        XCTAssertEqual(model.selection, h2c)
        XCTAssertEqual(model.effectiveSettings["filament_map"], "1,2")
        XCTAssertFalse(model.dirty)
        XCTAssertEqual(try Data(contentsOf: pointer), savedPointer)
        XCTAssertEqual(try projectFiles(at: root), savedFiles)

        var fewerMaterials = model.selection
        fewerMaterials.filaments.removeLast()
        fewerMaterials.filamentMap.removeLast()
        let removed = await model.selectProfiles(fewerMaterials)
        XCTAssertFalse(removed, "Removing a filament from a project with objects needs the explicit Delete (removingFilament), which reassigns its geometry.")
        XCTAssertFalse(model.busy)
        let removalError = try XCTUnwrap(model.error)
        XCTAssertTrue(removalError.contains("Remove one filament at a time"), removalError)
        XCTAssertEqual(model.selection, h2c)
        XCTAssertTrue(model.effectiveSettings == settings)
        XCTAssertEqual(model.effectiveSettings["filament_map"], "1,2")
        XCTAssertEqual(model.objects.map(\.id), objectIDs)
        XCTAssertEqual(model.objects.map(\.name), objectNames)
        let retained = try XCTUnwrap(model.objects.first { $0.id == object.id })
        assertVector(try XCTUnwrap(retained.instances.first).offset, equals: instance.offset)
        XCTAssertEqual(model.meshes.count, meshes.count)
        XCTAssertTrue(zip(model.meshes, meshes).allSatisfy {
            $0.id == $1.id && $0.colorIndex == $1.colorIndex && $0.volumeType == $1.volumeType && $0.vertices == $1.vertices
        }, "Rejected changes must preserve the rendered geometry and material assignments.")
        XCTAssertFalse(model.dirty)
        XCTAssertEqual(try Data(contentsOf: pointer), savedPointer)
        XCTAssertEqual(try projectFiles(at: root), savedFiles)

        // A damaged pointer is a startup error, not permission to discard the
        // saved versions or leave the otherwise initialized app unusable.
        let corruptPointer = Data("{ this is deliberately invalid recovery JSON".utf8)
        try corruptPointer.write(to: pointer, options: .atomic)
        let relaunched = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await relaunched.start()
        XCTAssertTrue(relaunched.initialized)
        XCTAssertFalse(relaunched.busy)
        XCTAssertFalse(relaunched.catalog.printers.isEmpty)
        XCTAssertFalse(relaunched.hasObjects)
        let recoveryError = try XCTUnwrap(relaunched.error)
        XCTAssertTrue(recoveryError.contains("The last project couldn't be restored"), recoveryError)
        XCTAssertEqual(relaunched.status, "Needs attention")
        XCTAssertEqual(try Data(contentsOf: pointer), corruptPointer)
        XCTAssertEqual(try projectFiles(at: root), savedFiles)
        for (path, bytes) in savedVersions {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes,
                           "Failed recovery must preserve every saved project version.")
        }

        await relaunched.openSampleFixture()
        try requireSuccess(relaunched, "Open sample after corrupt recovery")
        XCTAssertTrue(relaunched.initialized)
        XCTAssertTrue(relaunched.hasObjects)
        XCTAssertFalse(relaunched.meshes.isEmpty)
        XCTAssertTrue(relaunched.canSlice)
        XCTAssertFalse(relaunched.dirty)
        XCTAssertNotEqual(try recoveryProject(at: root), savedProject)
        let recoveredFiles = try projectFiles(at: root)
        XCTAssertTrue(savedFiles.isSubset(of: recoveredFiles))
        XCTAssertEqual(recoveredFiles.subtracting(savedFiles).count, 1)
        for (path, bytes) in savedVersions {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
        }
    }

    @MainActor
    func testGeneric3MFAssemblyImportRecoverySliceAndExport() async throws {
        let root = try makeStorageRoot("generic-assembly")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start generic import test")
        let selection = model.selection
        let fixture = Bundle.main.bundleURL.appendingPathComponent("Fixtures/generic-components.3mf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.path))
        await model.open(url: fixture)
        try requireSuccess(model, "Import generic core 3MF")
        XCTAssertEqual(model.selection, selection, "Geometry import must retain the active print setup")
        XCTAssertEqual(model.objects.count, 1)
        let object = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(object.name, "Assembly")
        XCTAssertEqual(object.instances.count, 2)
        assertVector(object.dimensions, equals: [120, 40, 10])
        assertVector(object.instances[0].offset, equals: [100, 100, 0])
        assertVector(object.instances[1].offset, equals: [200, 100, 0])
        XCTAssertEqual(model.meshes.reduce(0) { $0 + $1.vertices.count / 18 }, 48)
        // What the import kept or left out is a project note, never a slice warning.
        XCTAssertTrue(model.importNotes.contains { $0.message.contains("Settings from the source file were not imported") })
        XCTAssertTrue(model.pendingImportNotes.contains { $0.message.contains("Settings from the source file were not imported") })
        XCTAssertFalse(model.warnings.contains { $0.contains("Settings from the source file were not imported") })
        _ = try recoveryProject(at: root)

        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await recovered.start()
        try requireSuccess(recovered, "Recover generic assembly as native project")
        XCTAssertEqual(recovered.selection, selection)
        XCTAssertEqual(recovered.objects.first?.instances.count, 2)
        XCTAssertEqual(recovered.meshes.reduce(0) { $0 + $1.vertices.count / 18 }, 48)
        await recovered.slice()
        try requireSuccess(recovered, "Slice both generic assembly instances")
        let preview = try XCTUnwrap(recovered.preview)
        XCTAssertFalse((try XCTUnwrap(preview.segments)).isEmpty)
        XCTAssertGreaterThan(try XCTUnwrap(recovered.summary).layers, 10)
        XCTAssertTrue((try XCTUnwrap(preview.segments)).allSatisfy { $0.count == 20 && $0.allSatisfy(\.isFinite) })
        // Actual extrusion must visit both placements; generated output alone
        // must not hide a dropped repeated-instance plate membership.
        let extrusions = (try XCTUnwrap(preview.segments)).filter { $0[9] == 10 }
        XCTAssertTrue(extrusions.contains { $0[0] > 110 && $0[0] < 130 })
        XCTAssertTrue(extrusions.contains { $0[0] > 210 && $0[0] < 230 })
        await recovered.prepareProjectExport()
        try requireSuccess(recovered, "Export imported assembly")
        let exported = try XCTUnwrap(recovered.exportItem)
        assertZip(exported.document.data)
        let exportedURL = root.appendingPathComponent("exported-generic.3mf")
        try exported.document.data.write(to: exportedURL)
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("generic-export-reopen"))
        await reopened.start()
        await reopened.open(url: exportedURL)
        try requireSuccess(reopened, "Reopen exported assembly")
        XCTAssertEqual(reopened.objects.first?.instances.count, 2)
        XCTAssertEqual(reopened.selection, selection)
        XCTAssertEqual(reopened.meshes.reduce(0) { $0 + $1.vertices.count / 18 }, 48)
    }

    @MainActor
    func testAppendPreservesProjectSelectionHistoryAndRecovery() async throws {
        let root = try makeStorageRoot("append-project-recovery")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start")
        await model.openSampleFixture()
        try requireSuccess(model, "Open append destination")
        XCTAssertEqual(model.objects.count, 1, "The retained single-plate fixture starts with one object")
        let object = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(object.instances.first)
        model.selectObject(object.id)
        let savedTitle = model.title
        let savedSelection = model.selection
        let savedSettings = model.effectiveSettings
        var movedOffset = instance.offset
        movedOffset[0] += 3
        await model.transform(object, offset: movedOffset, rotation: instance.rotation, scale: instance.scale)
        try requireSuccess(model, "Transform before append")
        let priorIDs = model.objects.map(\.id)
        let priorInstanceIDs = model.objects.flatMap { $0.instances.map(\.id) }
        let priorVertices = model.meshes.filter { $0.objectID == object.id }.map(\.vertices)
        let geometry = try makeAppendGeometry(at: root)

        await model.open(url: geometry, append: true)
        try requireSuccess(model, "Append geometry to existing project")
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertEqual(Array(model.objects.prefix(priorIDs.count)).map(\.id), priorIDs,
                       "Append must retain all existing object identities")
        XCTAssertEqual(model.objects.filter { priorIDs.contains($0.id) }.flatMap { $0.instances.map(\.id) }, priorInstanceIDs)
        XCTAssertEqual(model.selectedObjectID, model.objects.first { !priorIDs.contains($0.id) }?.id, "Desktop selects the imported model")
        XCTAssertEqual(model.title, savedTitle, "Import model must not rename the project to the imported filename")
        XCTAssertEqual(model.selection, savedSelection)
        XCTAssertEqual(model.effectiveSettings, savedSettings, "Append retains the complete active print configuration")
        XCTAssertEqual(model.meshes.filter { $0.objectID == object.id }.map(\.vertices), priorVertices,
                       "Existing visible geometry is unchanged")
        let added = try XCTUnwrap(model.objects.first { !priorIDs.contains($0.id) })
        XCTAssertTrue(model.meshes.contains { $0.objectID == added.id && !$0.vertices.isEmpty })
        XCTAssertTrue(model.canUndo)
        XCTAssertFalse(model.canRedo)
        XCTAssertFalse(model.dirty, "A verified recovery save commits the appended project")
        let appendedProject = try recoveryProject(at: root)
        let appendedProjectBytes = try Data(contentsOf: appendedProject)

        await model.undo()
        try requireSuccess(model, "Undo only the append")
        XCTAssertEqual(model.objects.map(\.id), priorIDs)
        let afterAppendUndo = try XCTUnwrap(model.objects.first { $0.id == object.id })
        assertVector(try XCTUnwrap(afterAppendUndo.instances.first).offset, equals: movedOffset)
        XCTAssertNil(model.selectedObjectID, "Undo removed the selected import; an edit never picks another object")
        XCTAssertTrue(model.canUndo, "The transform made before append remains in history")
        XCTAssertTrue(model.canRedo)
        await model.undo()
        try requireSuccess(model, "Undo the earlier transform")
        XCTAssertEqual(model.objects.map(\.id), priorIDs)
        assertVector(try XCTUnwrap(model.objects.first?.instances.first).offset, equals: instance.offset)
        XCTAssertFalse(model.canUndo, "Append contributes exactly one history entry")
        await model.redo()
        try requireSuccess(model, "Redo the earlier transform")
        assertVector(try XCTUnwrap(model.objects.first?.instances.first).offset, equals: movedOffset)
        await model.redo()
        try requireSuccess(model, "Redo append")
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertTrue(model.objects.contains { $0.id == added.id }, "Redo restores the appended object identity")
        XCTAssertNil(model.selectedObjectID, "Redo doesn't pick a selection")
        XCTAssertEqual(model.title, savedTitle)
        XCTAssertEqual(model.selection, savedSelection)
        XCTAssertFalse(model.dirty)
        XCTAssertEqual(try Data(contentsOf: appendedProject), appendedProjectBytes,
                       "Later history saves preserve the earlier verified appended project")
        _ = try recoveryProject(at: root)

        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await recovered.start()
        try requireSuccess(recovered, "Recover appended project")
        XCTAssertEqual(recovered.objects.count, 2)
        XCTAssertEqual(recovered.title, savedTitle)
        XCTAssertEqual(recovered.selection, savedSelection)
        XCTAssertEqual(recovered.effectiveSettings, savedSettings)
        XCTAssertFalse(recovered.dirty)
        // Reopening 3MF allocates runtime IDs; compare durable object content.
        let recoveredOriginal = try XCTUnwrap(recovered.objects.first { $0.name == object.name })
        let recoveredAdded = try XCTUnwrap(recovered.objects.first { $0.name == added.name })
        assertVector(try XCTUnwrap(recoveredOriginal.instances.first).offset, equals: movedOffset)
        assertVector(recoveredOriginal.dimensions, equals: object.dimensions)
        assertVector(recoveredAdded.dimensions, equals: added.dimensions)
        XCTAssertTrue(recovered.meshes.contains { $0.objectID == recoveredAdded.id && !$0.vertices.isEmpty })
    }

    @MainActor
    func testAppendRecoveryPointerFailureKeepsVisibleUndoableEditAndVerifiedProjects() async throws {
        let root = try makeStorageRoot("append-recovery-pointer-failure")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start")
        await model.openSampleFixture()
        try requireSuccess(model, "Open append destination")
        XCTAssertEqual(model.objects.count, 1)
        let object = try XCTUnwrap(model.objects.first)
        model.selectObject(object.id)
        let savedTitle = model.title
        let savedSelection = model.selection
        let savedSettings = model.effectiveSettings
        _ = try recoveryProject(at: root)
        let previousFiles = try projectFiles(at: root)
        let previousVersions = try Dictionary(uniqueKeysWithValues: previousFiles.map {
            ($0, try Data(contentsOf: URL(fileURLWithPath: $0)))
        })
        let geometry = try makeAppendGeometry(at: root)
        let pointer = root.appendingPathComponent("last-project.json")
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.createDirectory(at: pointer, withIntermediateDirectories: false)
        let blocker = pointer.appendingPathComponent("blocker")
        let blockerBytes = Data("test-owned append recovery blocker".utf8)
        try blockerBytes.write(to: blocker)

        await model.open(url: geometry, append: true)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.dirty, "A failed recovery pointer write must leave the committed append visibly dirty")
        let failure = try XCTUnwrap(model.error)
        XCTAssertTrue(failure.contains("automatic recovery could not be updated"), failure)
        XCTAssertEqual(model.status, "Needs attention")
        XCTAssertEqual(model.objects.count, 2, "The committed append is not rolled back or hidden by a recovery failure")
        XCTAssertEqual(model.selectedObjectID, model.objects.first { $0.id != object.id }?.id, "The imported model is selected")
        XCTAssertEqual(model.title, savedTitle)
        XCTAssertEqual(model.selection, savedSelection)
        XCTAssertEqual(model.effectiveSettings, savedSettings)
        let added = try XCTUnwrap(model.objects.first { $0.id != object.id })
        XCTAssertTrue(model.meshes.contains { $0.objectID == added.id && !$0.vertices.isEmpty })
        XCTAssertTrue(model.canUndo)
        let nextFiles = try projectFiles(at: root)
        XCTAssertTrue(previousFiles.isSubset(of: nextFiles))
        let retainedSaves = nextFiles.subtracting(previousFiles)
        XCTAssertEqual(retainedSaves.count, 1, "The verified appended project survives the pointer failure without retrying append")
        for path in retainedSaves { assertZip(try Data(contentsOf: URL(fileURLWithPath: path))) }

        // The pointer remains deliberately broken. Undo/Redo must still commit
        // visibly and report the same recovery warning, rather than lose history.
        await model.undo()
        XCTAssertEqual(model.objects.map(\.id), [object.id])
        XCTAssertTrue(model.canRedo)
        XCTAssertTrue(model.dirty)
        XCTAssertTrue(try XCTUnwrap(model.error).contains("automatic recovery could not be updated"))
        await model.redo()
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertTrue(model.objects.contains { $0.id == added.id })
        XCTAssertTrue(model.canUndo)
        XCTAssertTrue(model.dirty)
        XCTAssertTrue(try XCTUnwrap(model.error).contains("automatic recovery could not be updated"))
        XCTAssertNil(model.selectedObjectID, "Undo and redo of the import never pick an object")
        XCTAssertEqual(try Data(contentsOf: blocker), blockerBytes)
        for (path, bytes) in previousVersions {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes,
                           "Append and failed recovery must preserve every prior verified project")
        }
    }

    private func makeAppendGeometry(at root: URL) throws -> URL {
        let path = root.appendingPathComponent("append-only-cube.obj")
        let obj = """
        o AppendOnlyCube
        v 0 0 0
        v 5 0 0
        v 5 5 0
        v 0 5 0
        v 0 0 5
        v 5 0 5
        v 5 5 5
        v 0 5 5
        f 1 3 2
        f 1 4 3
        f 5 6 7
        f 5 7 8
        f 1 2 6
        f 1 6 5
        f 2 3 7
        f 2 7 6
        f 3 4 8
        f 3 8 7
        f 4 1 5
        f 4 5 8
        """
        try Data((obj + "\n").utf8).write(to: path, options: .withoutOverwriting)
        return path
    }

    /// Engine 2.9.1 checks the nozzle setup as a project opens. A file whose nozzle routing
    /// does not fit (a flow this version does not know, a nozzle group that is off, a flow its
    /// nozzle does not have) is fitted at once: the nozzle setup comes from the project's
    /// presets, and the import note names every replaced setting. On 2.8.4 such a file opened
    /// unchanged and Slice stayed off until the routing was reviewed; a file that fits keeps
    /// its routing on both (checked on the Mac host, 13 Nov 2026).
    @MainActor
    func testImportedRoutingThatDoesNotFitComesFromThePresetsWithANote() async throws {
        for name in ["unknown-flow", "unsafe-inactive-hybrid", "mismatched-flow"] {
            let root = try makeStorageRoot(name)
            let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
            await model.start()
            try requireSuccess(model, "Start malformed import regression")
            let fixture = try XCTUnwrap(Bundle(for: StudioModelTests.self).url(forResource: name, withExtension: "3mf", subdirectory: "RoutingFixtures"))
            await model.open(url: fixture)
            XCTAssertTrue(model.hasObjects)
            // The replacement is never silent: the note lists the nozzle setup's settings.
            let replaced = Set(model.importNotes.flatMap(\.settings).filter { $0.change == .fromPresets }.map(\.key))
            XCTAssertTrue(replaced.isSuperset(of: ["filament_map", "filament_volume_map", "nozzle_volume_type", "extruder_nozzle_stats"]),
                          "\(name): \(replaced.sorted())")
            XCTAssertFalse(model.importNotes.isEmpty, name)
            XCTAssertNil(model.profileMappingIssue, name)
            XCTAssertFalse(model.routingState.globalRequiresRepair, name)
            // What it was fitted to is a nozzle setup that exists: every filament on a nozzle group, one map entry each.
            XCTAssertEqual(model.selection.filamentMap.count, model.selection.filaments.count, name)
            XCTAssertEqual(model.selection.filamentVolumeMap.count, model.selection.filaments.count, name)
            XCTAssertTrue(model.selection.filamentMap.allSatisfy { (1...2).contains($0) }, name)
            XCTAssertTrue(model.canSlice, name)
            let fittedSettings = model.effectiveSettings
            await model.prepareProjectExport()
            XCTAssertNotNil(model.exportItem, "The fitted project can be saved.")
            XCTAssertEqual(model.effectiveSettings, fittedSettings, "Saving changes nothing")
            XCTAssertFalse(model.importNotes.isEmpty, "The note stays until it is dismissed")

            var reviewed = ProfileSelection()
            reviewed.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
            reviewed.filamentMap = [1, 2]; reviewed.filamentVolumeMap = [0, 0]
            let applied = await model.selectProfiles(reviewed)
            XCTAssertTrue(applied)
            try requireSuccess(model, "Apply reviewed concrete routing")
            XCTAssertNil(model.profileMappingIssue)
            XCTAssertTrue(model.canSlice)
        }
    }

    @MainActor
    func testNondefaultFlowSurvivesApplyRecoveryResliceAndRejectedTransactions() async throws {
        let root = try makeStorageRoot("nondefault-flow")
        var original: StudioModel? = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await original!.start()
        await original!.openSampleFixture()
        try requireSuccess(original!, "Open fixture for flow routing")
        var selected = ProfileSelection()
        selected.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        selected.filamentMapMode = .custom
        selected.filamentMap = [1, 2]; selected.filamentVolumeMap = [0, 1]
        selected.nozzleConfiguration[1] = [StudioNozzleCount(volumeType: 1, count: 6)]
        selected.nozzleVolumeTypes = [0, 1]
        let applied = await original!.selectProfiles(selected, expectedRevision: original!.profileRevision)
        XCTAssertTrue(applied)
        try requireSuccess(original!, "Apply Standard/High Flow")
        XCTAssertEqual(original!.selection, selected)
        XCTAssertEqual(original!.effectiveSettings["filament_volume_map"], "0,1")
        XCTAssertEqual(ProfileSelection.parseSerializedStrings(original!.effectiveSettings["filament_extruder_variant"] ?? ""),
                       ["Direct Drive Standard", "Direct Drive High Flow"])
        XCTAssertEqual(ProfileSelection.parseSerializedStrings(original!.effectiveSettings["extruder_nozzle_stats"] ?? ""),
                       ["Standard#1", "High Flow#6"])
        let settings = original!.effectiveSettings
        let pointer = root.appendingPathComponent("last-project.json")
        let savedPointer = try Data(contentsOf: pointer)
        let revision = original!.profileRevision
        for invalidCase in 0..<4 {
            var invalid = selected
            switch invalidCase {
            case 0: invalid.filamentVolumeMap = [0]
            case 1: invalid.filamentVolumeMap = [0, 3]
            case 2: invalid.nozzleConfiguration[1][0].count = 7
            default: invalid.filamentMap = [1, 3]
            }
            let rejected = await original!.selectProfiles(invalid)
            XCTAssertFalse(rejected)
            XCTAssertNotNil(original!.error)
            XCTAssertEqual(original!.selection, selected)
            XCTAssertEqual(original!.effectiveSettings, settings)
            XCTAssertEqual(original!.profileRevision, revision)
            XCTAssertEqual(try Data(contentsOf: pointer), savedPointer)
        }
        let stale = await original!.selectProfiles(selected, expectedRevision: revision &+ 1)
        XCTAssertFalse(stale)
        XCTAssertTrue(original!.error?.contains("project changed") == true)
        XCTAssertEqual(original!.selection, selected)
        XCTAssertEqual(original!.effectiveSettings, settings)
        XCTAssertEqual(try Data(contentsOf: pointer), savedPointer)
        original = nil

        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await recovered.start()
        try requireSuccess(recovered, "Recover nondefault flow project")
        XCTAssertEqual(recovered.selection, selected)
        let exportOnly = Set(["extruder_nozzle_stats_new", "print_host", "print_host_webui", "printhost_apikey",
                              "printhost_cafile", "printhost_password", "printhost_port", "printhost_user"])
        XCTAssertEqual(recovered.effectiveSettings.filter { !exportOnly.contains($0.key) },
                       settings.filter { !exportOnly.contains($0.key) }, "Every persistent effective setting must round-trip.")
        let recoveredRepresentation = recovered.effectiveSettings
        let reapplied = await recovered.selectProfiles(recovered.selection, expectedRevision: recovered.profileRevision)
        XCTAssertTrue(reapplied)
        try requireSuccess(recovered, "Reapply recovered flow assignment")
        XCTAssertEqual(recovered.effectiveSettings, recoveredRepresentation,
                       "Unchanged Apply must preserve the recovered representation, including archive-only compatibility fields.")
        await recovered.slice()
        try requireSuccess(recovered, "Reslice recovered High Flow project")
        XCTAssertTrue(recovered.canExportGcode)
        XCTAssertEqual(recovered.summary?.toolCount, 2)
        XCTAssertEqual(recovered.effectiveSettings["filament_volume_map"], "0,1")
        XCTAssertEqual(recovered.completedRouting?.mode, .custom)
        XCTAssertTrue(recovered.completedRouting?.manualVerified == true)
        let routes = try XCTUnwrap(recovered.completedRouting)
        XCTAssertEqual(routes.materials.map { $0.nozzles.map(\.extruder) }, [[1], [2]])
        XCTAssertEqual(routes.materials.map { $0.nozzles.map(\.flow) }, [[0], [1]])
    }

    @MainActor
    func testManualNozzleGroupsUndoRecoverAndRemainDistinctWhenSliced() async throws {
        let root = try makeStorageRoot("manual-nozzle-groups")
        var model: StudioModel? = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model!.start(); await model!.openSampleFixture()
        var setup = ProfileSelection()
        setup.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        setup.filamentMap = [2, 2]; setup.filamentVolumeMap = [0, 0]
        setup.nozzleConfiguration[1] = [StudioNozzleCount(volumeType: 0, count: 2), StudioNozzleCount(volumeType: 1, count: 4)]
        setup.nozzleVolumeTypes = [0, 2]
        let configured = await model!.selectProfiles(setup)
        XCTAssertTrue(configured); try requireSuccess(model!, "Configure offline manual-group fixture")
        let before = model!.selection
        var manual = before; manual.filamentMapMode = .customNozzles; manual.filamentNozzleMap = [70, 90]
        let applied = await model!.selectProfiles(manual, expectedRevision: model!.profileRevision)
        XCTAssertTrue(applied); try requireSuccess(model!, "Author logical nozzle groups")
        XCTAssertEqual(model!.selection, manual)
        XCTAssertEqual(model!.effectiveSettings["filament_nozzle_map"], "70,90")
        XCTAssertNil(model!.routingState.plateOverrides["filament_nozzle_map"], "IDs use desktop's global field, never custom plate metadata")
        await model!.undo(); try requireSuccess(model!, "Undo nozzle groups")
        XCTAssertEqual(model!.selection, before)
        await model!.redo(); try requireSuccess(model!, "Redo nozzle groups")
        XCTAssertEqual(model!.selection, manual)
        let revision = model!.profileRevision
        let unchanged = await model!.selectProfiles(manual, expectedRevision: revision)
        XCTAssertTrue(unchanged); XCTAssertEqual(model!.profileRevision, revision)
        model = nil
        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await recovered.start(); try requireSuccess(recovered, "Recover nozzle-group authoring")
        XCTAssertEqual(recovered.selection, manual)
        await recovered.slice(); try requireSuccess(recovered, "Slice distinct same-flow groups")
        let actual = try XCTUnwrap(recovered.completedRouting)
        XCTAssertEqual(actual.mode, .customNozzles)
        XCTAssertTrue(actual.manualVerified)
        let one = try XCTUnwrap(actual.materials.first { $0.id == 1 })
        let two = try XCTUnwrap(actual.materials.first { $0.id == 2 })
        XCTAssertFalse(one.nozzles.isEmpty); XCTAssertFalse(two.nozzles.isEmpty)
        XCTAssertTrue(one.nozzles.allSatisfy { $0.extruder == 2 && $0.flow == 0 })
        XCTAssertTrue(two.nozzles.allSatisfy { $0.extruder == 2 && $0.flow == 0 })
        XCTAssertTrue(Set(one.nozzles.map(\.group)).intersection(Set(two.nozzles.map(\.group))).isEmpty,
                       "Distinct manual groups must not collapse when they use the same side and flow")
    }

    @MainActor
    func testCurrentPlateCustomRoutingKeepsGlobalSettingsAndRecoversActualGroups() async throws {
        let root = try makeStorageRoot("plate-custom-routing")
        var model: StudioModel? = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model!.start(); await model!.openSampleFixture()
        var setup = ProfileSelection()
        setup.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Bambu PLA Basic @BBL H2C"]
        setup.filamentMap = [2, 2]; setup.filamentVolumeMap = [0, 0]
        setup.nozzleConfiguration[1] = [StudioNozzleCount(volumeType: 0, count: 2), StudioNozzleCount(volumeType: 1, count: 4)]
        setup.nozzleVolumeTypes = [0, 2]
        let configured = await model!.selectProfiles(setup)
        XCTAssertTrue(configured)
        try requireSuccess(model!, "Configure retained automatic variants")
        let global = model!.effectiveSettings
        let revision = model!.profileRevision
        let unchanged = await model!.selectProfiles(model!.selection, expectedRevision: revision)
        XCTAssertTrue(unchanged)
        XCTAssertEqual(model!.profileRevision, revision, "Unchanged Auto Apply does not rewrite the project.")
        var custom = model!.selection
        custom.filamentMapMode = .custom; custom.filamentVolumeMap = [0, 1]
        let routed = await model!.selectProfiles(custom, expectedRevision: revision)
        XCTAssertTrue(routed)
        try requireSuccess(model!, "Apply current plate Custom routing")
        XCTAssertEqual(model!.effectiveSettings, global, "Global settings remain in their own scope.")
        XCTAssertEqual(model!.routingState.plateOverrides["filament_map_mode"], "Manual")
        XCTAssertEqual(model!.routingState.plateOverrides["filament_volume_map"], "0,1")
        XCTAssertNil(model!.routingState.plateOverrides["filament_extruder_variant"], "Derived variant tables are not plate authoring metadata.")
        XCTAssertEqual(model!.routingState.effective["filament_volume_map"], "0,1")
        model = nil
        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await recovered.start()
        try requireSuccess(recovered, "Recover scoped Custom routes")
        XCTAssertEqual(recovered.selection, custom)
        XCTAssertEqual(recovered.effectiveSettings["filament_map_mode"], "Auto For Flush")
        await recovered.slice()
        try requireSuccess(recovered, "Slice recovered scoped Custom routes")
        let actual = try XCTUnwrap(recovered.completedRouting)
        XCTAssertTrue(actual.manualVerified)
        XCTAssertEqual(actual.materials.map { $0.nozzles.map(\.extruder) }, [[2], [2]])
        XCTAssertEqual(actual.materials.map { $0.nozzles.map(\.flow) }, [[0], [1]])
    }

    /// Presets spec batch 1: Files › Studio › Presets loads at start-up in
    /// Bambu Studio's layout; a broken file is listed and kept; a preset
    /// copied in later appears when Studio returns to the foreground.
    @MainActor
    func testUserPresetsFolderLoadsAtStartAndReloadsWhenFilesChange() async throws {
        let root = try makeStorageRoot("user-presets")
        let process = root.appendingPathComponent("Presets/process", isDirectory: true)
        try FileManager.default.createDirectory(at: process, withIntermediateDirectories: true)
        func preset(_ name: String, wallLoops: Int) -> String {
            #"{"version":"2.5.0.5","name":""# + name + #"","from":"User","inherits":"0.20mm Standard @BBL H2C","print_settings_id":""# +
                name + #"","wall_loops":""# + String(wallLoops) + #""}"#
        }
        try preset("My Standard @BBL H2C", wallLoops: 5).write(to: process.appendingPathComponent("My Standard @BBL H2C.json"), atomically: true, encoding: .utf8)
        let broken = process.appendingPathComponent("bad.json")
        try "{ not json".write(to: broken, atomically: true, encoding: .utf8)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertNil(model.error)
        let mine = try XCTUnwrap(model.catalog.processes.first { $0.name == "My Standard @BBL H2C" })
        XCTAssertEqual(mine.origin, .user)
        XCTAssertEqual(mine.inherits, "0.20mm Standard @BBL H2C")
        XCTAssertEqual(model.presetProblems.map(\.file), ["process/bad.json"])
        XCTAssertEqual(try String(contentsOf: broken, encoding: .utf8), "{ not json", "A file that didn't load is never changed")
        try preset("My Fine @BBL H2C", wallLoops: 4).write(to: process.appendingPathComponent("My Fine @BBL H2C.json"), atomically: true, encoding: .utf8)
        await model.reloadUserPresetsIfChanged()
        XCTAssertNil(model.error)
        XCTAssertTrue(model.catalog.processes.contains { $0.name == "My Fine @BBL H2C" && $0.origin == .user })
        XCTAssertTrue(model.catalog.processes.contains { $0.name == "My Standard @BBL H2C" })
    }

    @MainActor
    func testPurgeVolumesOfTheWrongExtentComeFromThePresetsWithANote() async throws {
        let root = try makeStorageRoot("core-routing-review")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        let fixture = try XCTUnwrap(Bundle(for: StudioModelTests.self).url(forResource: "invalid-purge-extent", withExtension: "3mf", subdirectory: "RoutingFixtures"))
        await model.open(url: fixture)
        // Engine 2.9.1: purge volumes of the wrong extent are found as the project opens and
        // come from the presets, with a note that names them. (On 2.8.4 the project opened
        // with a core-only issue that the next Apply had to repair.)
        let replaced = Set(model.importNotes.flatMap(\.settings).filter { $0.change == .fromPresets }.map(\.key))
        XCTAssertEqual(replaced, ["flush_volumes_matrix"])
        XCTAssertFalse(model.routingState.globalRequiresRepair)
        XCTAssertNil(model.profileMappingIssue)
        XCTAssertTrue(model.canSlice)
        XCTAssertFalse(model.selection.filamentMap.isEmpty)
        // An Apply of the unchanged selection has nothing to repair and changes nothing.
        let revision = model.profileRevision
        let reviewed = model.selection
        let applied = await model.selectProfiles(reviewed, expectedRevision: revision)
        XCTAssertTrue(applied)
        try requireSuccess(model, "Apply the unchanged selection")
        XCTAssertFalse(model.routingState.globalRequiresRepair)
        XCTAssertNil(model.profileMappingIssue)
        XCTAssertTrue(model.canSlice)
        XCTAssertEqual(model.selection, reviewed)
        XCTAssertEqual(model.effectiveSettings["flush_volumes_matrix"]?.split(separator: ",").count, 8)
    }

    @MainActor
    func testUnexportedSTLRecoverySurvivesWorkspaceRelocation() async throws {
        let saved = try await makeSTLRecovery("stl-relocation")
        XCTAssertTrue(saved.record["path"]?.hasPrefix("Projects/") == true)
        XCTAssertFalse(saved.record["path"]?.hasPrefix("/") == true)
        let movedRoot = try makeStorageRoot("stl-relocated-parent").appendingPathComponent("Studio", isDirectory: true)
        try FileManager.default.moveItem(at: saved.root, to: movedRoot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.root.path))
        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: movedRoot)
        await recovered.start()
        try requireSuccess(recovered, "Recover unexported STL after root relocation")
        XCTAssertEqual(recovered.title, saved.record["title"])
        XCTAssertTrue(recovered.hasObjects)
        XCTAssertFalse(recovered.meshes.isEmpty)
        assertVector(try XCTUnwrap(recovered.objects.first).dimensions, equals: [5, 5, 5])
        XCTAssertEqual(recovered.effectiveSettings["layer_height"], "0.28")
        XCTAssertEqual(recovered.selection.filamentMapMode, .custom)
        XCTAssertEqual(recovered.selection.filamentMap, [2])
        XCTAssertFalse(recovered.dirty)
        XCTAssertEqual(try Data(contentsOf: try recoveryProject(at: movedRoot)), saved.bytes)
        XCTAssertNil(recovered.preview, "Recovery must reopen the project, not reuse old slice artifacts.")
        XCTAssertFalse(recovered.hasCurrentPrintPackage)
    }

    @MainActor
    func testLegacyRecoveryRebasesExactOwnedProjectAndMigratesPointer() async throws {
        let saved = try await makeSTLRecovery("legacy-owned-project")
        let filename = saved.project.lastPathComponent
        let oldContainer = "/var/mobile/Containers/Data/Application/7B8988CD-5928-4247-86D0-A75BA9824C20/Documents/Studio/Projects/" + filename
        var paths = [oldContainer, "/private" + oldContainer, saved.project.path]
        #if targetEnvironment(simulator)
        paths.append("/tmp/test-user/Library/Developer/CoreSimulator/Devices/" + UUID().uuidString +
            "/data/Containers/Data/Application/" + UUID().uuidString + "/Documents/Studio/Projects/" + filename)
        #endif
        let versions = try projectFiles(at: saved.root)
        for path in paths {
            var record = saved.record; record["path"] = path
            let pointer = saved.root.appendingPathComponent("last-project.json")
            try JSONSerialization.data(withJSONObject: record).write(to: pointer, options: .atomic)
            let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: saved.root)
            await recovered.start()
            try requireSuccess(recovered, "Recover exact legacy project")
            XCTAssertEqual(recovered.title, record["title"])
            XCTAssertEqual(recovered.effectiveSettings["layer_height"], "0.28")
            XCTAssertEqual(recovered.selection.filamentMapMode, .custom)
            XCTAssertEqual(recovered.selection.filamentMap, [2])
            let migrated = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: pointer)) as? [String: String])
            XCTAssertEqual(migrated["path"], "Projects/" + filename)
            XCTAssertEqual(migrated["title"], saved.record["title"])
            XCTAssertEqual(try Data(contentsOf: saved.project), saved.bytes)
            XCTAssertEqual(try projectFiles(at: saved.root), versions, "Pointer migration must not rewrite or create a project.")
        }
    }

    @MainActor
    func testRecoveryRejectsTraversalAndForeignAbsolutePathsWithoutChangingEvidence() async throws {
        let saved = try await makeSTLRecovery("unsafe-recovery-paths")
        let filename = saved.project.lastPathComponent
        let unsafe = ["../Projects/" + filename, "Projects/../Projects/" + filename, "Projects//" + filename,
            "Projects\\" + filename, "Projects/%2e%2e/" + filename, "Projects/not-a-uuid.3mf",
            saved.root.path + "/Projects/../Projects/" + filename,
            "/tmp/foreign/Documents/Studio/Projects/" + filename, "file://" + saved.project.path,
            "/var/mobile/Containers/Data/Application/not-a-uuid/Documents/Studio/Projects/" + filename]
        let versions = try projectFiles(at: saved.root)
        for path in unsafe {
            try await assertRecoveryRejected(path: path, saved: saved)
            XCTAssertEqual(try projectFiles(at: saved.root), versions)
        }
    }

    @MainActor
    func testRecoveryRejectsMissingDirectoryAndSymlinkTargetsWithoutGuessing() async throws {
        let saved = try await makeSTLRecovery("nonregular-recovery-targets")
        let missing = "Projects/" + UUID().uuidString + ".3mf"
        try await assertRecoveryRejected(path: missing, saved: saved)
        let directory = saved.root.appendingPathComponent("Projects/" + UUID().uuidString + ".3mf")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try await assertRecoveryRejected(path: "Projects/" + directory.lastPathComponent, saved: saved)
        let linked = saved.root.appendingPathComponent("Projects/" + UUID().uuidString + ".3mf")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: saved.project)
        try await assertRecoveryRejected(path: "Projects/" + linked.lastPathComponent, saved: saved)
        // A recognized legacy address is also forbidden from guessing the valid
        // saved version when the exact requested UUID is absent.
        try await assertRecoveryRejected(path: "/var/mobile/Containers/Data/Application/" + UUID().uuidString +
            "/Documents/Studio/" + missing, saved: saved)
    }

    @MainActor
    func testRecoveryRejectsLinkedProjectsDirectoryWithoutChangingPointer() async throws {
        let saved = try await makeSTLRecovery("linked-projects-directory")
        let projects = saved.root.appendingPathComponent("Projects", isDirectory: true)
        let retained = saved.root.appendingPathComponent("RetainedProjects", isDirectory: true)
        try FileManager.default.moveItem(at: projects, to: retained)
        try FileManager.default.createSymbolicLink(at: projects, withDestinationURL: retained)
        try await assertRecoveryRejected(path: try XCTUnwrap(saved.record["path"]), saved: saved)
        XCTAssertEqual(try Data(contentsOf: retained.appendingPathComponent(saved.project.lastPathComponent)), saved.bytes)
    }

    @MainActor
    func testCorruptLegacyRecoveryTargetDoesNotMigratePointerOrGuessSavedVersion() async throws {
        let saved = try await makeSTLRecovery("corrupt-legacy-target")
        let filename = UUID().uuidString + ".3mf"
        let corrupt = saved.root.appendingPathComponent("Projects/" + filename)
        let corruptBytes = Data("This is deliberately not a 3MF archive".utf8)
        try corruptBytes.write(to: corrupt, options: .withoutOverwriting)
        try await assertRecoveryRejected(path: "/var/mobile/Containers/Data/Application/" + UUID().uuidString +
            "/Documents/Studio/Projects/" + filename, saved: saved)
        XCTAssertEqual(try Data(contentsOf: corrupt), corruptBytes)
    }

    @MainActor
    func testLegacyPointerMigrationWriteFailureKeepsRestoredProjectDirtyAndRecordIntact() async throws {
        let saved = try await makeSTLRecovery("migration-write-failure")
        var record = saved.record; record["path"] = saved.project.path
        let pointer = saved.root.appendingPathComponent("last-project.json")
        let oldRecord = try JSONSerialization.data(withJSONObject: record)
        try oldRecord.write(to: pointer, options: .atomic)
        let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: saved.root.path)[.posixPermissions])
        defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: saved.root.path) }
        var blockingError: Error?
        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: saved.root, responseInterceptor: { request, response in
            if request["command"] as? String == "open" {
                // This test-owned root becomes read-only after native open but
                // before the atomic pointer migration. Existing files stay put.
                do { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: saved.root.path) }
                catch { blockingError = error }
            }
            return response
        })
        await recovered.start()
        XCTAssertNil(blockingError)
        XCTAssertTrue(recovered.initialized)
        XCTAssertFalse(recovered.busy)
        XCTAssertTrue(recovered.hasObjects)
        XCTAssertFalse(recovered.meshes.isEmpty)
        XCTAssertEqual(recovered.title, saved.record["title"])
        XCTAssertEqual(recovered.selection.filamentMapMode, .custom)
        XCTAssertEqual(recovered.selection.filamentMap, [2])
        XCTAssertTrue(recovered.dirty)
        let warning = try XCTUnwrap(recovered.error)
        XCTAssertTrue(warning.contains("Your project is back"), warning)
        XCTAssertTrue(warning.contains("recovery record couldn't be updated"), warning)
        XCTAssertFalse(warning.contains("The last project couldn't be restored"), warning)
        XCTAssertEqual(recovered.status, "Needs attention")
        XCTAssertEqual(try Data(contentsOf: pointer), oldRecord)
        XCTAssertEqual(try Data(contentsOf: saved.project), saved.bytes)
    }

    private typealias SavedSTLRecovery = (root: URL, project: URL, record: [String: String], bytes: Data)

    @MainActor
    private func makeSTLRecovery(_ label: String) async throws -> SavedSTLRecovery {
        let root = try makeStorageRoot(label)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        try requireSuccess(model, "Start STL recovery fixture")
        var setup = ProfileSelection()
        setup.filamentMapMode = .custom; setup.filamentMap = [2]; setup.filamentVolumeMap = [0]
        setup.bedType = "Textured PEI Plate"
        let applied = await model.selectProfiles(setup)
        XCTAssertTrue(applied)
        try requireSuccess(model, "Set Custom Right for STL fixture")
        let input = root.appendingPathComponent("Unexported cube.stl")
        try StudioPackageUITestFixture.writeCube(to: input)
        await model.open(url: input)
        try requireSuccess(model, "Import ordinary STL")
        _ = await model.updateSettings(["layer_height": "0.28", "wall_loops": "5"])
        try requireSuccess(model, "Save nondefault STL recovery settings")
        XCTAssertFalse(model.dirty)
        XCTAssertNil(model.exportItem, "This fixture never uses an explicit Files exporter.")
        XCTAssertFalse(model.showExporter)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("last-project.json"))) as? [String: String])
        XCTAssertNil(record["poses"], "Legacy pointer fixtures must use a full checkpoint")
        let project = try recoveryProject(at: root)
        return (root, project, record, try Data(contentsOf: project))
    }

    @MainActor
    private func assertRecoveryRejected(path: String, saved: SavedSTLRecovery,
                                        file: StaticString = #filePath, line: UInt = #line) async throws {
        var record = saved.record; record["path"] = path
        let pointer = saved.root.appendingPathComponent("last-project.json")
        let bytes = try JSONSerialization.data(withJSONObject: record)
        try bytes.write(to: pointer, options: .atomic)
        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: saved.root)
        await recovered.start()
        XCTAssertTrue(recovered.initialized, file: file, line: line)
        XCTAssertFalse(recovered.busy, file: file, line: line)
        XCTAssertFalse(recovered.hasObjects, file: file, line: line)
        XCTAssertTrue(recovered.error?.contains("The last project couldn't be restored") == true, path, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: pointer), bytes, "Failed recovery must preserve the original pointer.", file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: saved.project), saved.bytes, "Failed recovery must preserve verified project bytes.", file: file, line: line)
    }

    /// Speed: a settings change keeps every drawn mesh (nothing re-sent), a
    /// move re-sends geometry but keeps the unmoved instance's identity.
    @MainActor
    func testSettingsChangeKeepsMeshesAndMoveKeepsUnmovedInstance() async throws {
        let root = try makeStorageRoot("known-geometry")
        var included: [String: [Bool]] = [:]
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if let name = request["command"] as? String, let document = response["document"] as? [String: Any],
               let flag = document["mesh_included"] as? Bool { included[name, default: []].append(flag) }
            return response
        })
        await model.start(); try requireSuccess(model, "Start")
        await model.open(url: Bundle.main.bundleURL.appendingPathComponent("Fixtures/generic-components.3mf"))
        try requireSuccess(model, "Open two-instance fixture")
        let before = model.meshes
        XCTAssertEqual(Set(before.map(\.instanceID)).count, 2)
        let edited = await model.updateSettings(["wall_loops": "3"])
        if case .notApplied(let message) = edited { XCTFail(message) }
        XCTAssertEqual(included["settings"], [false], "A setting must not re-send unchanged meshes")
        XCTAssertEqual(model.meshes.map(\.id), before.map(\.id))
        XCTAssertTrue(zip(model.meshes, before).allSatisfy { $0.vertices == $1.vertices && $0.colorIndex == $1.colorIndex })
        await model.undo(); try requireSuccess(model, "Undo the setting")
        XCTAssertEqual(included["undo"], [false], "Undoing a setting must not re-send unchanged meshes")

        let object = try XCTUnwrap(model.objects.first)
        let moved = object.instances[0], kept = object.instances[1]
        var offset = moved.offset; offset[0] += 5
        let applied = await model.transform(StudioViewportTransform(objectID: object.id, instanceID: moved.id,
                                                                    offset: offset, rotation: moved.rotation, scale: moved.scale))
        XCTAssertTrue(applied); try requireSuccess(model, "Move one instance")
        XCTAssertEqual(included["transform"], [false], "A pure move uses authoritative offsets without retransmitting meshes")
        let keptIDs = { (meshes: [SceneMesh]) in Set(meshes.filter { $0.instanceID == kept.id }.map(\.id)) }
        let movedIDs = { (meshes: [SceneMesh]) in Set(meshes.filter { $0.instanceID == moved.id }.map(\.id)) }
        XCTAssertEqual(keptIDs(model.meshes), keptIDs(before), "The unmoved instance keeps its geometry identity")
        XCTAssertTrue(movedIDs(model.meshes).isDisjoint(with: movedIDs(before)), "The moved instance gets new geometry")
        let shift = zip(model.meshes.filter { $0.instanceID == moved.id }, before.filter { $0.instanceID == moved.id })
            .map { $0.vertices[0] - $1.vertices[0] }
        XCTAssertTrue(shift.allSatisfy { abs($0 - 5) < 0.01 }, "\(shift)")
    }

    func testSliceWorkersFollowThermalStateAndLowPowerMode() {
        let threshold: UInt64 = 6 * 1024 * 1024 * 1024
        // Exact threshold and just-below cases stay independent of test-host
        // hardware and any inherited diagnostic environment override.
        let devices: [(cores: Int, bytes: UInt64, nominal: Int)] = [
            (7, 8 * 1024 * 1024 * 1024, 4), (8, threshold - 1, 4),
            (8, threshold, 8), (9, threshold, 9), (9, threshold - 1, 4), (10, threshold, 9), (4, threshold, 4), (8, 0, 4)
        ]
        for device in devices {
            for (thermal, expected) in [(ProcessInfo.ThermalState.nominal, device.nominal),
                                        (.fair, 4), (.serious, 2), (.critical, 2)] {
                XCTAssertEqual(StudioModel.sliceWorkers(thermal: thermal, lowPower: false,
                    activeProcessors: device.cores, physicalMemory: device.bytes, diagnosticsOverride: ""), expected,
                    "cores=\(device.cores), bytes=\(device.bytes), thermal=\(thermal)")
                XCTAssertEqual(StudioModel.sliceWorkers(thermal: thermal, lowPower: true,
                    activeProcessors: device.cores, physicalMemory: device.bytes, diagnosticsOverride: "8"), 2)
            }
        }
    }

    func testDiagnosticWorkerOverrideIsExplicitAndDeviceGuarded() {
        let memory: UInt64 = 8 * 1024 * 1024 * 1024
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        for (requested, expected) in [("4", 4), ("6", 6), ("8", 8)] {
            XCTAssertEqual(StudioModel.sliceWorkers(thermal: .nominal, lowPower: false,
                activeProcessors: 8, physicalMemory: memory, diagnosticsOverride: requested), expected)
        }
        XCTAssertEqual(StudioModel.sliceWorkers(thermal: .nominal, lowPower: false, activeProcessors: 6, physicalMemory: memory, diagnosticsOverride: "6"), 6)
        // Nine is for measuring on a nine-core iPad; a device with fewer cores keeps its normal budget.
        XCTAssertEqual(StudioModel.sliceWorkers(thermal: .nominal, lowPower: false, activeProcessors: 9, physicalMemory: memory, diagnosticsOverride: "9"), 9)
        XCTAssertEqual(StudioModel.sliceWorkers(thermal: .nominal, lowPower: false, activeProcessors: 8, physicalMemory: memory, diagnosticsOverride: "9"), 8)
        #else
        for requested in ["4", "6", "8"] {
            XCTAssertEqual(StudioModel.sliceWorkers(thermal: .nominal, lowPower: false,
                activeProcessors: 8, physicalMemory: memory, diagnosticsOverride: requested), 8)
        }
        #endif
        XCTAssertEqual(StudioModel.sliceWorkers(thermal: .nominal, lowPower: false, activeProcessors: 7, physicalMemory: memory, diagnosticsOverride: "8"), 4)
        XCTAssertEqual(StudioModel.sliceWorkers(thermal: .nominal, lowPower: false, activeProcessors: 8, physicalMemory: 6 * 1024 * 1024 * 1024 - 1, diagnosticsOverride: "8"), 4)
        for value in ["", "2", "5", "10", " 8", "8.0", "999"] {
            XCTAssertEqual(StudioModel.sliceWorkers(thermal: .nominal, lowPower: false, activeProcessors: 8, physicalMemory: memory, diagnosticsOverride: value), 8)
        }
        XCTAssertEqual(StudioModel.sliceWorkers(thermal: .fair, lowPower: false, activeProcessors: 8, physicalMemory: memory, diagnosticsOverride: "8"), 4)
        XCTAssertEqual(StudioModel.sliceWorkers(thermal: .serious, lowPower: false, activeProcessors: 8, physicalMemory: memory, diagnosticsOverride: "8"), 2)
        XCTAssertEqual(StudioModel.sliceWorkers(thermal: .nominal, lowPower: true, activeProcessors: 8, physicalMemory: memory, diagnosticsOverride: "8"), 2)
    }

    func testRecoveryPruningPreservesLegacyCopiesAndThePointedVersion() throws {
        let root = try makeStorageRoot("recovery-pruning")
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        var copies: [URL] = []
        for index in 0..<14 {
            let url = projects.appendingPathComponent(UUID().uuidString + ".3mf")
            try Data("copy \(index)".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000 + Double(index))], ofItemAtPath: url.path)
            copies.append(url)
        }
        let foreign = projects.appendingPathComponent("My project.3mf")
        try Data("owner file".utf8).write(to: foreign)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: foreign.path)
        StudioModel.pruneRecoveryProjects(root: root, keeping: "Projects/" + copies[0].lastPathComponent)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: projects.path))
        XCTAssertEqual(left, Set(copies.map(\.lastPathComponent) + [foreign.lastPathComponent]))
    }

    func testRecoveryPruningPreservesEveryProjectsHistory() throws {
        let root = try makeStorageRoot("project-history-retention")
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let projectA = UUID(), projectB = UUID()
        var versions: [StudioProjectVersion] = []
        for (project, count) in [(projectA, 10), (projectB, 12)] {
            for index in 0..<count {
                let id = UUID()
                let file = projects.appendingPathComponent(id.uuidString + ".3mf")
                try Data("fixture".utf8).write(to: file)
                let version = StudioProjectVersion(id: id, projectID: project, title: "Fixture", created: Date(timeIntervalSince1970: Double(index)), objectCount: 0, checkpoint: index == 0, triangles: [])
                try StudioProjectHistory.write(version, root: root)
                versions.append(version)
            }
        }
        StudioModel.pruneRecoveryProjects(root: root, keeping: "Projects/" + versions[1].id.uuidString + ".3mf", keepingVersionID: versions[11].id)
        for version in versions {
            XCTAssertTrue(FileManager.default.fileExists(atPath: try StudioProjectHistory.archive(version.id, root: root).path))
            XCTAssertNotNil(try StudioProjectHistory.metadata(version.id, root: root))
        }
    }

    private func makeStorageRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StudioModelTests/\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let attachment = XCTAttachment(string: "Retained integration-test storage: \(root.path)")
        attachment.name = "\(label) artifacts"
        attachment.lifetime = .keepAlways
        add(attachment)
        return root
    }

    @MainActor
    private func requireSuccess(_ model: StudioModel, _ operation: String,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(model.busy, "\(operation) did not finish", file: file, line: line)
        _ = try XCTUnwrap(model.error == nil ? true : nil,
                          "\(operation): \(model.error ?? "unknown failure")", file: file, line: line)
    }

    private func recoveryProject(at root: URL) throws -> URL {
        let pointer = try Data(contentsOf: root.appendingPathComponent("last-project.json"))
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: pointer) as? [String: String])
        let path = try XCTUnwrap(record["path"])
        let project = path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
        XCTAssertEqual(project.deletingLastPathComponent().standardizedFileURL,
                       root.appendingPathComponent("Projects").standardizedFileURL)
        assertZip(try Data(contentsOf: project))
        return project
    }

    private func projectFiles(at root: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Projects"),
                                                       includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "3mf" }.map(\.path))
    }

    private func assertZip(_ data: Data, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(data.count, 1_000, file: file, line: line)
        XCTAssertEqual(Array(data.prefix(4)), [0x50, 0x4b, 0x03, 0x04], file: file, line: line)
    }

    private func assertVector(_ actual: [Double], equals expected: [Double],
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, 3, file: file, line: line)
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        for (actual, expected) in zip(actual, expected) {
            XCTAssertEqual(actual, expected, accuracy: 0.0001, file: file, line: line)
        }
    }
}

// MARK: - UX backlog bug fixes (2026-10-18)

extension StudioModelTests {
    @MainActor private func cubeProject(_ label: String) async throws -> (StudioModel, URL) {
        let root = try makeStorageRoot(label)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); try requireSuccess(model, "Start")
        let selected = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(selected)
        let cube = root.appendingPathComponent("cube.stl")
        try StudioPackageUITestFixture.writeCube(to: cube)
        await model.open(url: cube); try requireSuccess(model, "Open cube")
        return (model, root)
    }

    @MainActor
    func testDebouncedFilamentColourKeepsItsProjectAndSlotIdentity() async throws {
        let (model, _) = try await cubeProject("filament-colour-identity")
        var selection = model.selection
        var colours = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        StudioSidebar.addCopyOfLastFilament(&selection, colors: &colours)
        let added = await model.selectProfiles(selection, expectedRevision: model.profileRevision, materialColors: colours)
        XCTAssertTrue(added); try requireSuccess(model, "Add duplicate filament")
        let oldSecond = try XCTUnwrap(StudioFilamentColorTarget(model: model, index: 1))
        var reduced = model.selection
        var reducedColors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        StudioSidebar.removeFilament(0, &reduced, colors: &reducedColors)
        let removed = await model.selectProfiles(reduced, expectedRevision: model.profileRevision,
                                                 materialColors: reducedColors, removingFilament: 0)
        XCTAssertTrue(removed); try requireSuccess(model, "Remove first filament")
        let afterRemoval = model.effectiveSettings["filament_colour"]
        let staleApplied = await oldSecond.apply("#123456", to: model)
        XCTAssertFalse(staleApplied); XCTAssertEqual(model.effectiveSettings["filament_colour"], afterRemoval)
        let current = try XCTUnwrap(StudioFilamentColorTarget(model: model, index: 0))
        let changed = await current.apply("#123456", to: model)
        XCTAssertTrue(changed); try requireSuccess(model, "Change project colour")
        XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)?.first, "#123456")
        XCTAssertEqual(model.effectiveSettings["filament_multi_colour"].flatMap(StudioSettingStringVectorCodec.decode)?.first, "#123456")
        XCTAssertEqual(model.effectiveSettings["filament_colour_type"].flatMap(StudioSettingStringVectorCodec.decode)?.first, "1")
        await model.undo(); try requireSuccess(model, "Undo project colour")
        XCTAssertEqual(model.effectiveSettings["filament_colour"], afterRemoval)
        let previousProject = try XCTUnwrap(StudioFilamentColorTarget(model: model, index: 0))
        await model.newProject(); try requireSuccess(model, "New project")
        let nextColours = model.effectiveSettings["filament_colour"]
        let crossedProject = await previousProject.apply("#ABCDEF", to: model)
        XCTAssertFalse(crossedProject); XCTAssertEqual(model.effectiveSettings["filament_colour"], nextColours)
    }

    @MainActor
    func testOrientAllIncludesSecondImportedInstanceAndUndoesTogether() async throws {
        let root = try makeStorageRoot("orient-all-copies")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        await model.open(url: Bundle.main.bundleURL.appendingPathComponent("Fixtures/generic-components.3mf"))
        try requireSuccess(model, "Import assembly")
        let object = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(object.instances.count, 2)
        for (index, instance) in object.instances.enumerated() {
            model.selectObject(object.id, instanceID: instance.id)
            await model.transform(object, offset: instance.offset, rotation: [23 + Double(index), 17, 0], scale: instance.scale)
            try requireSuccess(model, "Tilt both instances")
        }
        let before = try XCTUnwrap(model.objects.first).instances.map(\.rotation)
        await model.orientAll(); try requireSuccess(model, "Orient all copies")
        let after = try XCTUnwrap(model.objects.first).instances.map(\.rotation)
        XCTAssertEqual(after.count, before.count)
        for (a,b) in zip(after,before) { XCTAssertNotEqual(a,b, "Each tilted copy should be oriented") }
        await model.undo(); try requireSuccess(model, "Undo as one operation")
        let restored = try XCTUnwrap(model.objects.first).instances.map(\.rotation)
        XCTAssertEqual(restored.count, before.count)
        for (a,b) in zip(restored,before) { assertVector(a, equals:b) }
    }

    @MainActor
    func testExportBehindAnEditCannotSaveThePreviousSlice() async throws {
        final class Gate { var release: CheckedContinuation<Void, Never>? }
        let (model, _) = try await cubeProject("gcode-export-behind-edit")
        await model.slice(); try requireSuccess(model, "Slice initial plate")
        XCTAssertTrue(model.canExportGcode)
        let gate = Gate()
        let holder = Task { try await model.lane.run(.read, label: "Hold edit and export") {
            await withCheckedContinuation { gate.release = $0 }
        } }
        let held = expectation(for: NSPredicate { _, _ in gate.release != nil }, evaluatedWith: nil)
        await fulfillment(of: [held], timeout: 3)
        defer { gate.release?.resume(); gate.release = nil }
        let edit = Task { await model.updateSettings(["wall_loops": "7"]) }
        let editing = expectation(for: NSPredicate { _, _ in model.lane.waitingKinds.contains(.edit) }, evaluatedWith: nil)
        await fulfillment(of: [editing], timeout: 3)
        let export = Task { await model.prepareGcodeExport() }
        let queued = expectation(for: NSPredicate { _, _ in model.lane.waitingKinds.contains(.output) }, evaluatedWith: nil)
        await fulfillment(of: [queued], timeout: 3)
        gate.release?.resume(); gate.release = nil
        _ = try await holder.value
        let change = await edit.value; XCTAssertTrue(change.didCommit)
        await export.value
        XCTAssertFalse(model.showExporter)
        XCTAssertNil(model.exportItem)
        XCTAssertEqual(model.error, "The plate changed. Slice it again before exporting.")
    }

    @MainActor
    func testQueuedFilamentColourRefusesAChangedRevision() async throws {
        final class Gate { var continuation: CheckedContinuation<Void, Never>? }
        let (model, _) = try await cubeProject("filament-colour-queued")
        let target = try XCTUnwrap(StudioFilamentColorTarget(model: model, index: 0))
        let oldColors = model.effectiveSettings["filament_colour"], gate = Gate()
        let blocker = Task { try await model.lane.run(.read, label: "Test lane barrier") {
            await withCheckedContinuation { gate.continuation = $0 }
        } }
        let started = expectation(for: NSPredicate { _, _ in gate.continuation != nil }, evaluatedWith: nil)
        await fulfillment(of: [started], timeout: 3)
        guard gate.continuation != nil else { blocker.cancel(); return XCTFail("Lane barrier did not start") }
        defer { gate.continuation?.resume(); gate.continuation = nil }
        let other = Task { await model.updateSettings(["wall_loops": "5"]) }
        let firstQueued = expectation(for: NSPredicate { _, _ in model.lane.waitingKinds.filter { $0 == .edit }.count == 1 }, evaluatedWith: nil)
        await fulfillment(of: [firstQueued], timeout: 3)
        let color = Task { await target.apply("#123456", to: model) }
        let bothQueued = expectation(for: NSPredicate { _, _ in model.lane.waitingKinds.filter { $0 == .edit }.count == 2 }, evaluatedWith: nil)
        await fulfillment(of: [bothQueued], timeout: 3)
        gate.continuation?.resume(); gate.continuation = nil
        _ = try await blocker.value
        let edit = await other.value; XCTAssertTrue(edit.didCommit)
        let accepted = await color.value
        XCTAssertFalse(accepted)
        XCTAssertEqual(model.effectiveSettings["filament_colour"], oldColors)
    }

    @MainActor
    func testReportedSpoolChoiceRejectsStaleReportAndProjectBeforeCommit() async throws {
        let (model, _) = try await cubeProject("reported-spool-context")
        let target = try XCTUnwrap(StudioFilamentColorTarget(model: model, index: 0))
        let known = try XCTUnwrap(model.catalog.filaments.first { $0.compatible && !$0.settingID.isEmpty })
        let slot = StudioPrinterSyncSlot(amsID: 0, trayID: 0, physicalExtruderID: 0,
            filamentID: known.filamentID, presetID: known.settingID, material: known.filamentType, color: "#FF0000FF")
        let preset = try XCTUnwrap(StudioPrinterSync.presets(for: slot, catalog: model.catalog).first,
                                   "An exact compatible preset is needed by this real catalog fixture")
        let binding = StudioH2CObservationBinding(deviceKey: "test", transportSessionID: UUID(),
                                                  selectionGeneration: 1, connectionGeneration: 1)
        let report = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "fixture", slots: [slot])
        let choice = StudioReportedSpoolChoice(target: target, inventory: report, slot: slot, presetName: preset.name)
        XCTAssertNoThrow(try choice.validate(model: model, inventory: report))
        var unrelated = report
        unrelated.slots.append(.init(amsID: 0, trayID: 1, physicalExtruderID: 0, filamentID: "other", presetID: "", material: "PETG", color: "#000000FF"))
        XCTAssertNoThrow(try choice.validate(model: model, inventory: unrelated), "Another slot can change independently")
        var changed = report; changed.slots[0].color = "#000000FF"
        XCTAssertThrowsError(try choice.validate(model: model, inventory: changed))
        var missing = report; missing.slots = []
        XCTAssertThrowsError(try choice.validate(model: model, inventory: missing))
        let before = model.effectiveSettings["filament_colour"]
        var colors = target.colors; colors[0] = "#FF0000"
        // This is the same validator passed through the confirmation into the
        // serialized selectProfiles action; changed reports never alter the model.
        let rejected = await model.selectProfiles(target.selection, expectedRevision: target.revision, materialColors: colors,
            validateContext: { try choice.validate(model: model, inventory: changed) })
        XCTAssertFalse(rejected); XCTAssertEqual(model.effectiveSettings["filament_colour"], before)
        let accepted = await model.selectProfiles(target.selection, expectedRevision: target.revision, materialColors: colors,
            validateContext: { try choice.validate(model: model, inventory: report) })
        XCTAssertTrue(accepted); XCTAssertEqual(model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)?.first, "#FF0000")
        let newTarget = try XCTUnwrap(StudioFilamentColorTarget(model: model, index: 0))
        let newChoice = StudioReportedSpoolChoice(target: newTarget, inventory: report, slot: slot, presetName: preset.name)
        await model.newProject()
        XCTAssertThrowsError(try newChoice.validate(model: model, inventory: report))
    }

    /// Recovery saves on this iPad don't count as saved: opening another
    /// project must still ask until the work is saved to Files.
    @MainActor
    func testEditsStayUnsavedToFilesUntilAProjectCopyIsSaved() async throws {
        let (model, root) = try await cubeProject("changed-since-export")
        XCTAssertFalse(model.changedSinceExport, "A fresh open is the baseline")
        let object = try XCTUnwrap(model.objects.first)
        await model.rename(object, to: "Renamed cube"); try requireSuccess(model, "Rename")
        XCTAssertFalse(model.dirty, "The recovery copy is saved")
        XCTAssertTrue(model.changedSinceExport, "…but the edit isn't in Files")

        // A G-code export or a canceled/failed save doesn't count.
        await model.prepareProjectExport(); try requireSuccess(model, "Prepare project copy")
        model.showExporter = false
        model.exportCompleted(.failure(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)))
        XCTAssertTrue(model.changedSinceExport)

        // The relaunched project remembers it was never saved to Files.
        let relaunched = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await relaunched.start(); try requireSuccess(relaunched, "Relaunch")
        XCTAssertTrue(relaunched.changedSinceExport)

        await model.prepareProjectExport(); try requireSuccess(model, "Prepare project copy again")
        model.showExporter = false
        model.exportCompleted(.success(root.appendingPathComponent("Saved copy.3mf")))
        XCTAssertFalse(model.changedSinceExport, "Saving a copy to Files clears it")
        let afterSave = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await afterSave.start(); try requireSuccess(afterSave, "Relaunch after saving")
        XCTAssertFalse(afterSave.changedSinceExport)

        await model.undo(); try requireSuccess(model, "Undo")
        XCTAssertTrue(model.changedSinceExport, "Every later change counts again")
        await model.open(url: Bundle.main.bundleURL.appendingPathComponent("Fixtures/painted-two-material-bridge.3mf"))
        try requireSuccess(model, "Open another project")
        XCTAssertFalse(model.changedSinceExport, "Opening a project starts clean")
    }

    /// Edits never pick a selection; a delete leaves nothing selected.
    @MainActor
    func testEditsKeepTheSelectionAndDeleteSelectsNothing() async throws {
        let (model, _) = try await cubeProject("selection-kept")
        let cube = try XCTUnwrap(model.objects.first)
        XCTAssertEqual(model.selectedObjectID, cube.id, "An opened model is selected")
        model.selectedObjectID = nil
        await model.rename(cube, to: "Kept"); try requireSuccess(model, "Rename")
        XCTAssertNil(model.selectedObjectID, "Deselected stays deselected after an edit")
        await model.arrangeAll(); try requireSuccess(model, "Arrange")
        XCTAssertNil(model.selectedObjectID)
        await model.addShape(.cylinder, size: 10); try requireSuccess(model, "Add shape")
        let added = try XCTUnwrap(model.selectedObjectID, "A new shape is selected")
        XCTAssertNotEqual(added, cube.id)
        model.selectObject(cube.id)
        await model.arrangeAll(); try requireSuccess(model, "Arrange again")
        XCTAssertEqual(model.selectedObjectID, cube.id, "An edit doesn't jump to another object")
        let shape = try XCTUnwrap(model.objects.first { $0.id == added })
        await model.delete(shape); try requireSuccess(model, "Delete the other object")
        XCTAssertEqual(model.selectedObjectID, cube.id)
        await model.addShape(.cube, size: 10); try requireSuccess(model, "Add another")
        let doomed = try XCTUnwrap(model.selectedObject)
        await model.delete(doomed); try requireSuccess(model, "Delete the selected object")
        XCTAssertNil(model.selectedObjectID, "Delete selects nothing, so a second Delete removes nothing")
    }

    /// Pending Process edits count before slicing; edits with errors block it.
    @MainActor
    func testPendingProcessEditsApplyBeforeSliceAndErrorsBlockIt() async throws {
        let (model, _) = try await cubeProject("draft-before-slice")
        let draft = StudioSettingsDraft()
        model.settingsDraft = draft
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
        XCTAssertNotEqual(model.effectiveSettings["layer_height"], "0.24")
        draft.setValue("0.24", for: "layer_height")
        XCTAssertTrue(draft.hasChanges)
        XCTAssertNil(draft.sliceBlockMessage)
        XCTAssertTrue(model.canSlice, "Clean pending edits don't block Slice")
        await model.slice(); try requireSuccess(model, "Slice with pending edit")
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.24", "The pending edit was applied before slicing")
        XCTAssertFalse(draft.hasChanges)
        XCTAssertNotNil(model.preview)
        XCTAssertTrue(model.canExportGcode)

        draft.setValue("not a number", for: "layer_height")
        XCTAssertEqual(draft.sliceBlockMessage, "Fix 1 setting or Revert to slice")
        XCTAssertEqual(draft.firstErrorKey, "layer_height")
        XCTAssertFalse(model.canSlice)
        XCTAssertFalse(model.canExportSlicedPackage)
        XCTAssertFalse(model.canExportGcode, "G-code no longer matches pending edits")
        let revision = model.profileRevision
        await model.slice()
        XCTAssertEqual(model.profileRevision, revision, "Nothing is sliced or applied with errors pending")
        let applied = await model.applyPendingSettings()
        XCTAssertFalse(applied)
        draft.discardChanges()
        XCTAssertTrue(model.canSlice)
        XCTAssertTrue(model.canExportGcode)
    }

    /// Compare Presets reads like the desktop's: values per nozzle once when
    /// they agree, with their unit, and rows in the desktop's page order.
    func testCompareRowsReadLikeTheDesktop() {
        func definition(_ key: String, _ type: String, unit: String = "") -> StudioSettingDefinition {
            StudioSettingDefinition(key: key, type: type, label: key, category: "Other", description: "", unit: unit,
                                    minimum: nil, maximum: nil, mode: "simple", enumChoices: [], readonly: false,
                                    nullable: false, multiline: false, aliases: [])
        }
        let acceleration = definition("default_acceleration", "floats", unit: "mm/s²")
        XCTAssertEqual(StudioPresetComparison.shown("4000,4000", acceleration), "4000 mm/s²")
        XCTAssertEqual(StudioPresetComparison.shown("4000,5000", acceleration), "4000 / 5000 mm/s²")
        XCTAssertEqual(StudioPresetComparison.shown("1,0", definition("x", "bools")), "On / Off")
        XCTAssertEqual(StudioPresetComparison.shown("G1 X1, Y2", definition("g", "string")), "G1 X1, Y2", "Text is never split")
        XCTAssertEqual(StudioPresetComparison.shown("0.2", definition("layer_height", "float", unit: "mm")), "0.2 mm")
        XCTAssertEqual(StudioPresetComparison.shown("nil", acceleration), "—")
        let comparison = StudioPresetComparison(
            ["rows": [["key": "default_acceleration", "left": "4000,4000", "right": "10000,10000"],
                      ["key": "layer_height", "left": "0.16", "right": "0.2"]]],
            definitions: [acceleration, definition("layer_height", "float", unit: "mm")])
        XCTAssertEqual(comparison.rows.map(\.key), ["layer_height", "default_acceleration"], "Desktop order: Quality before Speed")
        XCTAssertTrue(comparison.rows[0].category.hasPrefix("Quality · "), comparison.rows[0].category)
        XCTAssertEqual(comparison.sections.count, 2)
        XCTAssertEqual(comparison.rows[1].left, "4000 mm/s²")
    }

    /// Switching presets reports applied edits and can carry them over
    /// (desktop UnsavedChangesDialog: transfer or discard).
    @MainActor
    func testPresetSwitchReportsAndKeepsAppliedEdits() async throws {
        let root = try makeStorageRoot("preset-switch")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); try requireSuccess(model, "Start")
        let selected = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(selected)
        var other = model.selection; other.process = "0.16mm Optimal @BBL X1C"
        let untouched = await model.presetEdits(for: other)
        XCTAssertTrue(untouched.isEmpty, "Nothing to lose before any edit")

        let edited = await model.updateSettings(["wall_loops": "5"])
        if case .notApplied(let message) = edited { XCTFail(message) }
        let same = await model.presetEdits(for: model.selection)
        XCTAssertTrue(same.isEmpty, "Same presets: nothing replaced")
        let edits = await model.presetEdits(for: other)
        XCTAssertEqual(edits.edits.map(\.key), ["wall_loops"])
        XCTAssertEqual(edits.keep["wall_loops"], "5")
        XCTAssertEqual(edits.question, "Keep your change?")
        XCTAssertTrue(edits.message.contains(edits.edits[0].title))
        // The switch sheet: both values per setting, and a Keep switch.
        let rows = edits.rows(model.settingDefinitions)
        XCTAssertEqual(rows.map(\.key), ["wall_loops"])
        XCTAssertEqual(rows.first?.values.first?.yours, "5")
        XCTAssertFalse(rows.first?.values.first?.preset.isEmpty ?? true)
        XCTAssertNotEqual(rows.first?.values.first?.preset, "5")
        XCTAssertTrue(rows.first?.movable ?? false)
        XCTAssertEqual(edits.keeping(except: []), edits.keep)
        XCTAssertNil(edits.keeping(except: ["wall_loops"]), "Nothing kept is the preset's values")

        let kept = await model.selectProfiles(other, keeping: edits.keep)
        XCTAssertTrue(kept); try requireSuccess(model, "Keep changes")
        XCTAssertEqual(model.selection.process, other.process)
        XCTAssertEqual(model.effectiveSettings["wall_loops"], "5", "Kept on the new preset")

        var back = model.selection; back.process = StudioPackageUITestFixture.singleNozzleSetup.process
        let again = await model.presetEdits(for: back)
        XCTAssertEqual(again.edits.map(\.key), ["wall_loops"])
        let discarded = await model.selectProfiles(back)
        XCTAssertTrue(discarded); try requireSuccess(model, "Use preset values")
        XCTAssertNotEqual(model.effectiveSettings["wall_loops"], "5", "Use preset values takes the preset's own value")
    }
}

// MARK: - Sample, plain Save, notes and plain-English errors (UX #6, #15, #19)

extension StudioModelTests {
    /// The start page's sample keeps the printer, process and filaments in
    /// use and never shows the fixture's test names.
    @MainActor
    func testSampleKeepsTheSetupAndShowsNoFixtureNames() async throws {
        // The broad simulator session deliberately substitutes the small
        // painted fixture. Run this real bundled-sample contract separately
        // through run-checks.py --real-sample, which allows only this test.
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] != nil {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["STUDIO_UI_TEST_REAL_SAMPLE"] == "1",
                              "Requires the dedicated real-sample test invocation")
        }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("sample-keeps-setup"))
        await model.start(); try requireSuccess(model, "Start")
        let chosen = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(chosen)
        let before = model.selection
        let previousProjects = Set(model.libraryProjects.map(\.id))
        await model.openSample(); try requireSuccess(model, "Open sample")
        XCTAssertTrue(model.hasObjects)
        XCTAssertEqual(model.selection.printer, before.printer, "The sample never switches the printer")
        XCTAssertEqual(model.selection.process, before.process)
        XCTAssertEqual(model.selection.filaments.first, before.filaments.first, "The filament in use is kept")
        XCTAssertGreaterThanOrEqual(model.selection.filaments.count, 2, "A two-colour sample needs two filaments")
        if model.selection.nozzleConfiguration.count >= 2 {
            XCTAssertEqual(model.selection.filamentMapMode, .custom, "On two nozzles the sample keeps each filament where it is, so it can print")
        }
        XCTAssertEqual(model.title, StudioModel.sampleTitle)
        XCTAssertEqual(Set(model.libraryProjects.map(\.id)).subtracting(previousProjects), [model.historyProjectID],
                       "Opening one sample creates one project tile, including its intermediate import saves")
        let plates = (0..<model.plateLayout.count).compactMap { model.plateLayout.plate($0)?.name }
        for name in [model.title] + model.objects.map(\.name) + plates + [model.notice ?? "", model.status] {
            XCTAssertFalse(name.localizedCaseInsensitiveContains("parity"), name)
            XCTAssertFalse(name.contains("painted-two-material"), name)
        }
        XCTAssertFalse(model.changedSinceExport, "A fresh sample has nothing to save")
        XCTAssertFalse(model.canSaveInPlace, "The sample offers Save copy")
        XCTAssertFalse(StudioModel.isFixtureName("Plate 2"))
        XCTAssertFalse(StudioModel.isFixtureName(""))
        XCTAssertTrue(StudioModel.isFixtureName("Painted bridge parity"))
    }

    /// Only a .3mf project outside Studio's own folders can be saved in place.
    func testOnlyProjectFilesOutsideStudiosFoldersCanBeSavedInPlace() {
        let files = URL(fileURLWithPath: "/StudioSaveTest/Files", isDirectory: true)
        let studio = URL(fileURLWithPath: "/StudioSaveTest/Studio/Projects", isDirectory: true)
        XCTAssertTrue(StudioProjectFileLink.isSavable(files.appendingPathComponent("Bridge.3mf"), unsavable: [studio]))
        XCTAssertFalse(StudioProjectFileLink.isSavable(files.appendingPathComponent("Bridge.gcode.3mf"), unsavable: [studio]))
        XCTAssertFalse(StudioProjectFileLink.isSavable(files.appendingPathComponent("Bridge.stl"), unsavable: [studio]))
        XCTAssertFalse(StudioProjectFileLink.isSavable(studio.appendingPathComponent("Recovery.3mf"), unsavable: [studio]))
        XCTAssertTrue(StudioProjectFileLink.isSavable(URL(fileURLWithPath: studio.path + " old/Bridge.3mf"), unsavable: [studio]),
                      "A folder with a similar name isn't Studio's")
    }

    /// Save writes the edited project back over the file it was opened from,
    /// clears the unsaved state and writes nothing else; relaunch keeps it.
    @MainActor
    func testSaveWritesBackToTheOpenedProjectOnly() async throws {
        let root = try makeStorageRoot("save-in-place")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); try requireSuccess(model, "Start")
        // Test files live in the temporary folder: only Studio's own folders stay unsavable here.
        model.unsavableFolders = ["Projects", "Imports", "Exports"].map { root.appendingPathComponent($0, isDirectory: true) }
        XCTAssertFalse(model.canSaveInPlace, "An empty project has no file")
        let refused = await model.saveProject()
        XCTAssertFalse(refused)

        let folder = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let project = folder.appendingPathComponent("My bridge.3mf")
        try FileManager.default.copyItem(at: StudioModel.sampleFixture, to: project)
        let original = try Data(contentsOf: project)
        await model.open(url: project); try requireSuccess(model, "Open the project from Files")
        XCTAssertEqual(model.title, "My bridge")
        XCTAssertTrue(model.canSaveInPlace)
        let object = try XCTUnwrap(model.objects.first)
        await model.rename(object, to: "Saved bridge"); try requireSuccess(model, "Rename")
        XCTAssertTrue(model.changedSinceExport)

        let saved = await model.saveProject()
        try requireSuccess(model, "Save")
        XCTAssertTrue(saved)
        XCTAssertFalse(model.changedSinceExport, "Saved to its file")
        XCTAssertFalse(model.dirty)
        let written = try Data(contentsOf: project)
        assertZip(written)
        XCTAssertNotEqual(written, original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["My bridge.3mf"],
                       "Nothing else is written beside it")

        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("save-in-place-reopen"))
        await reopened.start(); await reopened.open(url: project); try requireSuccess(reopened, "Reopen the saved file")
        XCTAssertTrue(reopened.objects.contains { $0.name == "Saved bridge" }, "The edit is in the file")

        let relaunched = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await relaunched.start(); try requireSuccess(relaunched, "Relaunch")
        XCTAssertTrue(relaunched.canSaveInPlace, "Recovery keeps the project's file")
        XCTAssertFalse(relaunched.changedSinceExport)

        await model.newProject(); try requireSuccess(model, "New project")
        XCTAssertFalse(model.canSaveInPlace, "A new project offers Save copy")
        let cube = folder.appendingPathComponent("Cube.stl")
        try StudioPackageUITestFixture.writeCube(to: cube)
        await model.open(url: cube); try requireSuccess(model, "Open a model")
        XCTAssertFalse(model.canSaveInPlace, "An imported model offers Save copy")
    }

    /// An import note stays with its button until another notice replaces it.
    @MainActor
    func testANewNoticeDropsTheStayingNoteAndItsButton() throws {
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("notice-stays"))
        model.notice = "Bracket looked like it was in inches."
        model.noticeStays = true
        model.noticeAction = StudioNoticeAction(title: "Restore to inches") {}
        model.notice = "Bracket looked like it was in inches."
        XCTAssertTrue(model.noticeStays, "The same note keeps its state")
        XCTAssertNotNil(model.noticeAction)
        model.notice = "Nothing more to undo"
        XCTAssertFalse(model.noticeStays)
        XCTAssertNil(model.noticeAction)
        model.noticeStays = true
        model.notice = nil
        XCTAssertFalse(model.noticeStays, "Dismissed")
    }

    /// "Configuration validation failed" names the settings by their labels.
    @MainActor
    func testValidationFailureNamesTheSettings() {
        let title: (String) -> String = { ["layer_height": "Layer height", "wall_loops": "Wall loops"][$0] ?? $0 }
        let one: [String: Any] = ["success": false, "error": "Configuration validation failed",
                                  "report": ["config_errors": ["layer_height": "invalid value 0.000000"]]]
        XCTAssertEqual(StudioModel.invalidSettingsMessage(one, title: title),
                       "\u{201C}Layer height\u{201D} has a value that can't be used. Change it, then slice again.")
        let all: [String: Any] = ["success": false, "plates": [
            ["plate": 0, "success": true],
            ["plate": 1, "success": false, "report": ["config_errors": ["wall_loops": "invalid value 0", "layer_height": "invalid value 0"]]]]]
        XCTAssertEqual(StudioModel.invalidSettingsMessage(all, title: title),
                       "Plate 2: These settings have values that can't be used: \u{201C}Layer height\u{201D} and \u{201C}Wall loops\u{201D}. "
                       + "Change them, then slice again.")
        XCTAssertNil(StudioModel.invalidSettingsMessage(["success": false, "error": "Busy"], title: title),
                     "No keys: the engine's own words stay")
    }
}


// MARK: - Object draft ownership and document boundaries
extension StudioModelTests {
    @MainActor
    private func enterOwnWallLoops(_ raw: String, model: StudioModel, object: StudioObject,
                                   generation: Int? = nil) throws {
        let definition = try XCTUnwrap(model.settingDefinitions.first { $0.key == "wall_loops" })
        model.setOwnSettingsDraft(raw, key: "wall_loops", target: .init(object: object, volume: nil),
                                  definition: definition, percent: false, generation: generation ?? model.lane.generation)
    }

    @MainActor
    func testOwnDraftAppliesBeforeProjectExportAndSliceAfterSelectionChanges() async throws {
        let (model, root) = try await cubeProject("own-before-export-slice")
        let object = try XCTUnwrap(model.selectedObject)
        try enterOwnWallLoops("4", model: model, object: object)
        model.selectedObjectID = nil
        await model.prepareProjectExport()
        try requireSuccess(model, "Export with pending object edit")
        XCTAssertEqual(model.objects.first { $0.id == object.id }?.ownSettings["wall_loops"], "4")
        XCTAssertTrue(model.ownSettingsEdits.isEmpty)
        let exports = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Exports"), includingPropertiesForKeys: nil)
        let exported = try XCTUnwrap(exports.first { $0.pathExtension == "3mf" })
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("own-export-reopened"))
        await reopened.start()
        await reopened.open(url: exported)
        try requireSuccess(reopened, "Reopen exported object edit")
        XCTAssertEqual(reopened.objects.first?.ownSettings["wall_loops"], "4")

        model.showExporter = false
        try enterOwnWallLoops("5", model: model, object: object)
        await model.slice()
        try requireSuccess(model, "Slice with pending object edit")
        XCTAssertEqual(model.objects.first { $0.id == object.id }?.ownSettings["wall_loops"], "5")
        XCTAssertTrue(model.ownSettingsEdits.isEmpty)
        XCTAssertTrue(model.canExportGcode)
        try enterOwnWallLoops("6", model: model, object: object)
        XCTAssertFalse(model.canExportGcode, "Existing G-code cannot represent an unapplied object edit")
    }

    @MainActor
    func testInvalidOwnDraftBlocksReplacementAndRetainsItsOriginalTarget() async throws {
        let (model, _) = try await cubeProject("own-invalid-replacement")
        let object = try XCTUnwrap(model.selectedObject)
        let target = StudioOwnSettingsTarget(object: object, volume: nil)
        let generation = model.lane.generation
        try enterOwnWallLoops("invalid", model: model, object: object)
        model.selectedObjectID = nil
        await model.newProject()
        XCTAssertEqual(model.lane.generation, generation)
        XCTAssertTrue(model.hasObjects)
        XCTAssertEqual(model.ownSettingsRaw("wall_loops", target: target), "invalid")
        XCTAssertFalse(model.canSlice)

        try enterOwnWallLoops("4", model: model, object: object)
        await model.newProject()
        try requireSuccess(model, "Replace after correcting own draft")
        XCTAssertFalse(model.hasObjects)
        XCTAssertTrue(model.ownSettingsEdits.isEmpty)
        XCTAssertGreaterThan(model.lane.generation, generation)
        try enterOwnWallLoops("9", model: model, object: object, generation: generation)
        XCTAssertTrue(model.ownSettingsEdits.isEmpty, "Late focus callbacks from the old project are ignored")
    }

    @MainActor
    func testFailedOwnDraftCommitRetainsValuesForRetry() async throws {
        var failNext = false
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("own-failed-retry"), responseInterceptor: { request, response in
            if failNext, request["command"] as? String == "model_settings" {
                failNext = false
                return ["success": false, "error": "Injected object setting failure"]
            }
            return response
        })
        await model.start()
        await model.addShape(.cube, size: 5)
        let object = try XCTUnwrap(model.selectedObject)
        let target = StudioOwnSettingsTarget(object: object, volume: nil)
        try enterOwnWallLoops("4", model: model, object: object)
        failNext = true
        let failed = await model.applyPendingSettings()
        XCTAssertFalse(failed)
        XCTAssertEqual(model.ownSettingsRaw("wall_loops", target: target), "4")
        XCTAssertEqual(model.ownSettingsEdits.count, 1)
        let retried = await model.applyPendingSettings()
        XCTAssertTrue(retried)
        XCTAssertTrue(model.ownSettingsEdits.isEmpty)
        XCTAssertEqual(model.objects.first?.ownSettings["wall_loops"], "4")
    }

    @MainActor
    func testNewerOwnDraftSurvivesInFlightCommitAndStopsDocumentAction() async throws {
        var onCommit: (() -> Void)?
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("own-newer-edit"), responseInterceptor: { request, response in
            if request["command"] as? String == "model_settings", let callback = onCommit {
                onCommit = nil
                callback()
            }
            return response
        })
        await model.start()
        await model.addShape(.cube, size: 5)
        let object = try XCTUnwrap(model.selectedObject)
        let target = StudioOwnSettingsTarget(object: object, volume: nil)
        let definition = try XCTUnwrap(model.settingDefinitions.first { $0.key == "wall_loops" })
        try enterOwnWallLoops("4", model: model, object: object)
        onCommit = { [weak model] in
            guard let model else { return }
            model.setOwnSettingsDraft("5", key: "wall_loops", target: target, definition: definition,
                                      percent: false, generation: model.lane.generation)
        }
        let applied = await model.applyPendingSettings()
        XCTAssertFalse(applied, "Save/Slice must wait for the newer edit too")
        XCTAssertEqual(model.ownSettingsRaw("wall_loops", target: target), "5")
        XCTAssertEqual(model.objects.first?.ownSettings["wall_loops"], "4")
        let retried = await model.applyPendingSettings()
        XCTAssertTrue(retried)
        XCTAssertEqual(model.objects.first?.ownSettings["wall_loops"], "5")
        XCTAssertTrue(model.ownSettingsEdits.isEmpty)
    }

    @MainActor
    func testOwnDraftFromReplacedGenerationNeverReachesEngine() async throws {
        let (model, _) = try await cubeProject("own-stale-generation")
        let object = try XCTUnwrap(model.selectedObject)
        try enterOwnWallLoops("8", model: model, object: object)
        let revision = model.documentRevision
        model.lane.projectReplaced()
        let applied = await model.applyPendingSettings()
        XCTAssertFalse(applied)
        XCTAssertEqual(model.documentRevision, revision)
        XCTAssertEqual(model.error, "An object setting belongs to the previous project and could not be applied.")
        XCTAssertTrue(model.ownSettingsEdits.isEmpty, "Reported once, then dropped so it can't block Slice unseen")
        XCTAssertNotEqual(model.objects.first?.ownSettings["wall_loops"], "8")
        let retried = await model.applyPendingSettings()
        XCTAssertTrue(retried)
    }

    @MainActor
    func testDocumentSnapshotDropsOwnDraftsFromReplacedProject() async throws {
        let (model, _) = try await cubeProject("own-stale-snapshot")
        let object = try XCTUnwrap(model.selectedObject)
        try enterOwnWallLoops("8", model: model, object: object)
        model.lane.projectReplaced()
        XCTAssertNotNil(model.sliceBlockedByDraft)
        await model.addShape(.cube, size: 5)
        try requireSuccess(model, "Snapshot after replacement")
        XCTAssertTrue(model.ownSettingsEdits.isEmpty)
        XCTAssertNil(model.sliceBlockedByDraft)
    }

    @MainActor
    func testInvalidOwnDraftMessageNamesTheSettingAndObject() async throws {
        let (model, _) = try await cubeProject("own-invalid-named")
        let object = try XCTUnwrap(model.selectedObject)
        let label = try XCTUnwrap(model.settingDefinitions.first { $0.key == "wall_loops" }).label
        try enterOwnWallLoops("invalid", model: model, object: object)
        model.selectedObjectID = nil
        let name = object.name.isEmpty ? "Untitled object" : object.name
        XCTAssertEqual(model.sliceBlockedByDraft, "Fix \u{201C}\(label)\u{201D} on \(name) before continuing.")
        XCTAssertFalse(model.canSlice)
    }

    @MainActor
    func testDiscardingOwnDraftsLetsAnInvalidEditBeReplaced() async throws {
        let (model, _) = try await cubeProject("own-discard-replace")
        let object = try XCTUnwrap(model.selectedObject)
        try enterOwnWallLoops("invalid", model: model, object: object)
        model.discardOwnSettingsEdits()
        XCTAssertNil(model.sliceBlockedByDraft)
        await model.newProject()
        try requireSuccess(model, "New project after discarding an invalid object edit")
        XCTAssertFalse(model.hasObjects)
        XCTAssertTrue(model.ownSettingsEdits.isEmpty)
    }
}


// MARK: - Object draft reset and target removal
extension StudioModelTests {
    @MainActor
    func testOwnResetCancelsInvalidAndPreviouslyCapturedDrafts() async throws {
        let (model, _) = try await cubeProject("own-reset-cancels")
        let object = try XCTUnwrap(model.selectedObject)
        let target = StudioOwnSettingsTarget(object: object, volume: nil)
        _ = await model.setObjectSettings(object, set: ["wall_loops": "3"])
        try enterOwnWallLoops("5", model: model, object: object)
        let captured = try XCTUnwrap(model.ownSettingsEdits.values.first)
        let reset = await model.setObjectSettings(object, remove: ["wall_loops"])
        XCTAssertTrue(reset)
        XCTAssertNil(model.ownSettingsRaw("wall_loops", target: target))
        // Exercise the exact submission a commit captured before the reset.
        let retired = await model.setObjectSettings(object, set: ["wall_loops": captured.value],
            expectedGeneration: captured.generation, draftTokens: ["wall_loops": captured.token])
        XCTAssertTrue(retired)
        XCTAssertNil(model.objects.first?.ownSettings["wall_loops"], "A canceled submission must not restore the override")
        _ = await model.setObjectSettings(object, set: ["wall_loops": "3"])
        try enterOwnWallLoops("invalid", model: model, object: object)
        _ = await model.setObjectSettings(object, remove: ["wall_loops"])
        XCTAssertTrue(model.ownSettingsEdits.isEmpty)
        let applied = await model.applyPendingSettings()
        XCTAssertTrue(applied, "Use Global is a way to resolve an invalid own value")
        await model.prepareProjectExport()
        XCTAssertTrue(model.showExporter)
    }

    @MainActor
    func testOwnResetFailureRetainsDraftAndSuccessPreservesNewerToken() async throws {
        var failReset = false
        var onReset: (() -> Void)?
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("own-reset-failure-newer"), responseInterceptor: { request, response in
            if request["command"] as? String == "model_settings", !(request["erase"] as? [String] ?? []).isEmpty {
                if failReset { return ["success": false, "error": "Injected erase failure"] }
                if let callback = onReset { onReset = nil; callback() }
            }
            return response
        })
        await model.start()
        await model.addShape(.cube, size: 5)
        let object = try XCTUnwrap(model.selectedObject)
        let target = StudioOwnSettingsTarget(object: object, volume: nil)
        let definition = try XCTUnwrap(model.settingDefinitions.first { $0.key == "wall_loops" })
        _ = await model.setObjectSettings(object, set: ["wall_loops": "3"])
        try enterOwnWallLoops("invalid", model: model, object: object)
        failReset = true
        let failed = await model.setObjectSettings(object, remove: ["wall_loops"])
        XCTAssertFalse(failed)
        XCTAssertEqual(model.ownSettingsRaw("wall_loops", target: target), "invalid")
        failReset = false
        onReset = { [weak model] in
            guard let model else { return }
            model.setOwnSettingsDraft("new invalid value", key: "wall_loops", target: target, definition: definition,
                                      percent: false, generation: model.lane.generation)
        }
        let reset = await model.setObjectSettings(object, remove: ["wall_loops"])
        XCTAssertTrue(reset)
        XCTAssertEqual(model.ownSettingsRaw("wall_loops", target: target), "new invalid value")
        let current = StudioOwnSettingsTarget(object: try XCTUnwrap(model.objects.first), volume: nil)
        XCTAssertNil(current.object.ownSettings["wall_loops"])
        XCTAssertTrue(model.ownSettingsKeys(current).contains("wall_loops"), "A preserved invalid draft must stay visible for correction")
        try enterOwnWallLoops("7", model: model, object: object)
        let applied = await model.applyPendingSettings()
        XCTAssertTrue(applied)
        XCTAssertEqual(model.objects.first?.ownSettings["wall_loops"], "7")
    }

    @MainActor
    func testDeletingInvalidDraftTargetsKeepsOtherDraftsAndAllowsNewProject() async throws {
        let (model, _) = try await cubeProject("own-delete-invalid")
        let first = try XCTUnwrap(model.selectedObject)
        await model.addShape(.cube, size: 5)
        let second = try XCTUnwrap(model.selectedObject)
        try enterOwnWallLoops("invalid", model: model, object: first)
        try enterOwnWallLoops("also invalid", model: model, object: second)
        await model.delete(first)
        XCTAssertEqual(model.ownSettingsEdits.count, 1)
        XCTAssertEqual(model.ownSettingsRaw("wall_loops", target: .init(object: second, volume: nil)), "also invalid")
        model.selectObject(second.id)
        await model.deleteSelection()
        XCTAssertTrue(model.ownSettingsEdits.isEmpty)
        await model.newProject()
        try requireSuccess(model, "New project after deleting invalid drafts")
        XCTAssertFalse(model.hasObjects)
        try enterOwnWallLoops("late callback", model: model, object: second)
        XCTAssertTrue(model.ownSettingsEdits.isEmpty, "A deleted field cannot recreate an orphan draft")
    }

    @MainActor
    func testDeletingPartAndRangeRetiresOnlyTheirInvalidDrafts() async throws {
        let (model, _) = try await cubeProject("own-delete-part-range")
        let object = try XCTUnwrap(model.selectedObject)
        await model.addVolume(.modifier, shape: .cube, to: object)
        let volume = try XCTUnwrap(model.focusedVolume)
        await model.addLayerRange(object)
        let range = try XCTUnwrap(model.selectedObject?.layerRanges.first)
        let definition = try XCTUnwrap(model.settingDefinitions.first { $0.key == "wall_loops" })
        for target in [StudioOwnSettingsTarget(object: object, volume: volume),
                       StudioOwnSettingsTarget(object: object, volume: nil, range: range)] {
            model.setOwnSettingsDraft("invalid", key: "wall_loops", target: target, definition: definition,
                                      percent: false, generation: model.lane.generation)
        }
        try enterOwnWallLoops("4", model: model, object: object)
        await model.deleteVolumes([volume.id], of: object)
        XCTAssertEqual(model.ownSettingsEdits.count, 2)
        await model.deleteLayerRange(range, of: object)
        XCTAssertEqual(model.ownSettingsEdits.count, 1)
        let applied = await model.applyPendingSettings()
        XCTAssertTrue(applied)
        XCTAssertEqual(model.objects.first?.ownSettings["wall_loops"], "4")
    }

    @MainActor
    func testUndoAndRedoDoNotRestoreOrphanOwnDrafts() async throws {
        let (model, _) = try await cubeProject("own-undo-removes-target")
        let kept = try XCTUnwrap(model.selectedObject)
        await model.addShape(.cube, size: 5)
        let added = try XCTUnwrap(model.selectedObject)
        try enterOwnWallLoops("invalid", model: model, object: added)
        try enterOwnWallLoops("4", model: model, object: kept)
        await model.undo()
        XCTAssertFalse(model.objects.contains { $0.id == added.id })
        XCTAssertEqual(model.ownSettingsEdits.count, 1)
        await model.redo()
        XCTAssertTrue(model.objects.contains { $0.id == added.id })
        XCTAssertNil(model.ownSettingsRaw("wall_loops", target: .init(object: added, volume: nil)))
        XCTAssertEqual(model.ownSettingsRaw("wall_loops", target: .init(object: kept, volume: nil)), "4")
        let applied = await model.applyPendingSettings()
        XCTAssertTrue(applied)
    }
}


extension StudioModelTests {
    @MainActor
    func testMovingLayerRangeCommitsOwnDraftAndInvalidDraftKeepsOriginalRange() async throws {
        let (model, _) = try await cubeProject("own-range-move")
        let object = try XCTUnwrap(model.selectedObject)
        await model.addLayerRange(object)
        let original = try XCTUnwrap(model.focusedRange)
        let definition = try XCTUnwrap(model.settingDefinitions.first { $0.key == "wall_loops" })
        model.setOwnSettingsDraft("4", key: "wall_loops", target: .init(object: object, volume: nil, range: original),
                                  definition: definition, percent: false, generation: model.lane.generation)
        let moved = await model.moveLayerRange(original, of: object, from: 2, to: 6)
        XCTAssertTrue(moved)
        try requireSuccess(model, "Move range with pending own value")
        let updated = try XCTUnwrap(model.focusedRange)
        XCTAssertNotEqual(updated.id, original.id)
        XCTAssertEqual(updated.ownSettings["wall_loops"], "4", "The moved range inherits the pending value")
        XCTAssertTrue(model.ownSettingsEdits.isEmpty)

        let target = StudioOwnSettingsTarget(object: object, volume: nil, range: updated)
        model.setOwnSettingsDraft("invalid", key: "wall_loops", target: target, definition: definition,
                                  percent: false, generation: model.lane.generation)
        let blocked = await model.moveLayerRange(updated, of: object, from: 4, to: 8)
        XCTAssertFalse(blocked)
        XCTAssertEqual(model.focusedRange?.id, updated.id)
        XCTAssertEqual(model.ownSettingsRaw("wall_loops", target: target), "invalid")
        XCTAssertTrue(model.ownSettingsKeys(target).contains("wall_loops"))
    }
}

extension StudioModelTests {
    @MainActor
    func testObjectOperationInputsCaptureActualProjectOpeningBusyAndNewProjectIdentity() async throws {
        final class Reference {
            weak var model: StudioModel?
            var target: StudioObject?
            var recording = false
            var duringOpening: [StudioObjectOperationInputs] = []
        }
        let reference = Reference()
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: try makeStorageRoot("object-operation-busy-inputs"),
                                responseInterceptor: { request, response in
            if reference.recording, request["command"] as? String == "new_project",
               let model = reference.model, let object = reference.target {
                reference.duringOpening.append(.init(model: model, object: object))
            }
            return response
        })
        reference.model = model
        await model.start()
        try requireSuccess(model, "Start object-boundary fixture")
        await model.addShape(.cube, size: 5)
        try requireSuccess(model, "Add object-boundary fixture")
        let object = try XCTUnwrap(model.objects.first)
        reference.target = object
        let before = StudioObjectOperationInputs(model: model, object: object)
        XCTAssertFalse(before.busy)
        reference.recording = true
        await model.newProject()
        try requireSuccess(model, "Replace object-boundary project")
        let opening = try XCTUnwrap(reference.duringOpening.first)
        XCTAssertTrue(opening.busy, "Capture the real replacingProject state during its command response")
        XCTAssertNotEqual(opening, before, "Busy must invalidate the previous operation content")
        let after = StudioObjectOperationInputs(model: model, object: object)
        XCTAssertFalse(after.busy)
        XCTAssertNotEqual(after.projectID, before.projectID)
        XCTAssertNil(after.selectedID)
        XCTAssertNotEqual(after, before, "A new project cannot inherit callbacks from the previous owner context")
    }
}

extension StudioModelTests {
    @MainActor
    func testFloatingPreviewFixtureProducesRealSlicerWarning() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Offline simulator fixture only")
        #else
        let root = try makeStorageRoot("preview-floating-warning")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); try requireSuccess(model, "Start warning fixture")
        let applied = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(applied)
        let file = root.appendingPathComponent("TestFixtures/Floating regions.stl")
        try StudioPackageUITestFixture.writeFloatingRegions(to: file)
        await model.open(url: file); try requireSuccess(model, "Open warning fixture")
        let configured = await model.updateSettings(["enable_support": "0", "enable_prime_tower": "0", "brim_type": "no_brim"])
        XCTAssertTrue(configured.didCommit)
        await model.slice(); try requireSuccess(model, "Slice warning fixture")
        XCTAssertNotNil(model.preview); XCTAssertNotNil(model.summary)
        XCTAssertTrue(model.warnings.contains { $0.localizedCaseInsensitiveContains("floating") },
                      "The real slicer must report floating regions; never substitute synthetic warnings")
        #endif
    }
}


extension StudioModelTests {
    @MainActor func testPaintedCutoutKeepsPreviewAndVerifiedPackageFromOneSlice() async throws {
        var sliceCommands: [String] = []
        let root = try makeStorageRoot("preview-only-thumbnail")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            if let command = request["command"] as? String, command == "slice" || command == "slice_package" {
                sliceCommands.append(command)
            }
            return response
        })
        await model.start(); try requireSuccess(model, "Start")
        let selected = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(selected)
        await model.addShape(.cube, size: 50); try requireSuccess(model, "Add cube")
        let object = try XCTUnwrap(model.objects.first)
        await model.addVolume(.negative, shape: .cube, to: object); try requireSuccess(model, "Add negative volume")
        // Exercise the verified thumbnail fallback for an intersecting
        // negative volume with color paint on the source part.
        let current = try XCTUnwrap(model.objects.first)
        let instance = try XCTUnwrap(current.instances.first)
        let low = try XCTUnwrap(instance.boundsMin), high = try XCTUnwrap(instance.boundsMax)
        let camera = SIMD3<Double>((low[0] + high[0]) / 2, (low[1] + high[1]) / 2, high[2] + 50)
        let painting = await model.paintBegin(current, instanceID: instance.id, kind: .colour)
        XCTAssertNotNil(painting)
        let stroke = await model.paintStroke(rays: [(camera, SIMD3<Double>(0, 0, -1))], camera: camera,
                                             tool: .circle, radius: 3, state: 1, startsStroke: true)
        XCTAssertNotNil(stroke)
        let committed = await model.paintEnd(commit: true, kind: .colour)
        XCTAssertTrue(committed)
        XCTAssertTrue(model.objects.first?.volumes.contains { $0.materialPainted == true } == true)
        await model.slice(); try requireSuccess(model, "Slice preview")
        XCTAssertEqual(sliceCommands, ["slice_package"], "The verified fallback should use the original slice")
        XCTAssertNotNil(model.preview)
        XCTAssertTrue(model.canExportGcode)
        XCTAssertTrue(model.hasCurrentPrintPackage)
        XCTAssertFalse(model.warnings.contains { $0.contains("Print package unavailable") })
    }
}

extension StudioModelTests {
    @MainActor func testFailedReplacementSceneKeepsLiveProjectAndAllowsNextOpen() async throws {
        let root = try makeStorageRoot("replacement-scene-failure")
        let refused = root.appendingPathComponent("Refused.stl")
        let next = root.appendingPathComponent("Next.stl")
        try StudioPackageUITestFixture.writeCube(to: refused)
        try StudioPackageUITestFixture.writeCube(to: next)
        var discarded = 0, committed = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            switch request["command"] as? String {
            case "open_discard":
                discarded += 1
            case "open_commit":
                committed += 1
            case "open" where (request["path"] as? String)?.hasSuffix("/Refused.stl") == true:
                guard var document = response["document"] as? [String: Any],
                      var meshes = document["meshes"] as? [[String: Any]], !meshes.isEmpty else { return response }
                // The core parsed and prepared this real project successfully.
                // The app cannot decode the scene it received from the bridge.
                meshes[0].removeValue(forKey: "object_id")
                document["meshes"] = meshes
                var altered = response
                altered["document"] = document
                return altered
            default:
                break
            }
            return response
        })
        await model.start(); try requireSuccess(model, "Start")
        await model.addShape(.cube, size: 20); try requireSuccess(model, "Add cube")
        await model.addShape(.cylinder, size: 10); try requireSuccess(model, "Add cylinder")
        let previousTitle = model.title, previousID = model.historyProjectID, previousRevision = model.documentRevision
        let previousObjects = model.objects.map(\.id), previousMeshes = model.meshes.map(\.id)
        let recovery = try recoveryProject(at: root)
        XCTAssertTrue(model.canUndo)

        await model.open(url: refused)

        XCTAssertNotNil(model.error)
        XCTAssertEqual(discarded, 1)
        XCTAssertEqual(committed, 0)
        XCTAssertEqual(model.title, previousTitle)
        XCTAssertEqual(model.historyProjectID, previousID)
        XCTAssertEqual(model.documentRevision, previousRevision)
        XCTAssertEqual(model.objects.map(\.id), previousObjects)
        XCTAssertEqual(model.meshes.map(\.id), previousMeshes)
        XCTAssertEqual(try recoveryProject(at: root), recovery)
        XCTAssertFalse(model.needsDocumentRefresh)
        XCTAssertTrue(model.canUndo)
        await model.undo()
        XCTAssertEqual(model.objects.count, 1)
        await model.redo()
        XCTAssertEqual(model.objects.map(\.id), previousObjects)

        await model.open(url: next); try requireSuccess(model, "Open next source")

        XCTAssertEqual(committed, 1)
        XCTAssertEqual(model.title, "Next")
        XCTAssertNotEqual(model.historyProjectID, previousID)
        XCTAssertEqual(model.objects.count, 1)
        XCTAssertEqual(Set(model.meshes.map(\.objectID)), Set(model.objects.map(\.id)))
        XCTAssertFalse(model.canUndo)
        let restarted = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await restarted.start(); try requireSuccess(restarted, "Recover next source")
        XCTAssertEqual(restarted.title, "Next")
        XCTAssertEqual(restarted.historyProjectID, model.historyProjectID)
        XCTAssertEqual(restarted.objects.count, 1)
    }

    @MainActor func testApproximateDisplayBlocksPickedFaceAndPaintingButKeepsLiveTransforms() async throws {
        let root = try makeStorageRoot("approximate-display-edit")
        let file = root.appendingPathComponent("Approximate.stl")
        try StudioPackageUITestFixture.writeCube(to: file)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            guard request["command"] as? String == "open",
                  var document = response["document"] as? [String: Any],
                  var meshes = document["meshes"] as? [[String: Any]], !meshes.isEmpty else { return response }
            meshes[0]["display_proxy"] = true
            document["meshes"] = meshes
            document["display_mesh_sampled"] = true
            var changed = response
            changed["document"] = document
            return changed
        })
        await model.start(); try requireSuccess(model, "Start")
        await model.open(url: file); try requireSuccess(model, "Open")
        let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(model.objects.first?.instances.first)
        let revision = model.documentRevision
        XCTAssertTrue(model.usesDisplayProxy(objectID: object.id, instanceID: instance.id))
        let face = await model.layOnFace(objectID: object.id, instanceID: instance.id, normal: SIMD3(0, 0, -1))
        XCTAssertNil(face)
        let paint = await model.paintBegin(object, instanceID: instance.id, kind: .colour)
        XCTAssertNil(paint)
        let spot = StudioSurfacePoint(position: [0, 0, 10], normal: [0, 0, 1])
        model.pendingText = StudioPendingText(text: "Test", font: .helvetica, size: 8, depth: 1, style: .raised, rotation: 0, charGap: 0)
        await model.placePendingText(objectID: object.id, at: spot)
        XCTAssertEqual(model.pendingPlacementName, "Test")
        XCTAssertEqual(model.error, "Tap a model shown in detail to place text or an SVG.")
        model.cancelPendingPlacement()
        let text = await model.addText("Test", font: .helvetica, size: 8, depth: 1, style: .raised,
                                       placement: "top", surface: spot, to: object)
        XCTAssertFalse(text)
        XCTAssertEqual(model.documentRevision, revision)
        XCTAssertFalse(model.canUndo)

        var offset = instance.offset
        offset[0] += 3
        await model.transform(object, offset: offset, rotation: instance.rotation, scale: instance.scale)
        try requireSuccess(model, "Move approximate display")
        XCTAssertGreaterThan(model.documentRevision, revision)
        XCTAssertEqual(model.objects.first?.instances.first?.offset[0], offset[0])
        XCTAssertTrue(model.usesDisplayProxy(objectID: object.id, instanceID: instance.id))
        XCTAssertTrue(model.canUndo)
    }

    @MainActor func testProjectWithUninstalledProcessKeepsItsSavedSettingsAndCanLeave() async throws {
        let root = try makeStorageRoot("project-saved-process")
        let custom = "Grid bins custom process"
        var injecting = false, checkedSavedProcess = false, composedProfiles = false
        let intercept: @MainActor ([String: Any], [String: Any]) -> [String: Any] = { request, response in
            guard injecting else { return response }
            switch request["command"] as? String {
            case "config":
                guard var values = response["config"] as? [String: String] else { return response }
                values["print_settings_id"] = custom
                values["layer_height"] = "0.28"
                var changed = response
                changed["config"] = values
                return changed
            case "catalog":
                if request["process"] as? String == custom { checkedSavedProcess = true }
                return response
            case "profiles":
                composedProfiles = true
                return response
            default:
                return response
            }
        }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: intercept)
        await model.start(); try requireSuccess(model, "Start")
        let cube = root.appendingPathComponent("Bins.stl")
        try StudioPackageUITestFixture.writeCube(to: cube)
        injecting = true
        await model.open(url: cube); try requireSuccess(model, "Open project-saved process")
        XCTAssertEqual(model.selection.process, custom)
        XCTAssertEqual(model.effectiveSettings["layer_height"], "0.28")
        XCTAssertTrue(checkedSavedProcess)
        XCTAssertFalse(composedProfiles)
        XCTAssertNil(model.profileMappingIssue)
        XCTAssertTrue(model.canSlice)
        XCTAssertFalse(model.dirty, "Recovery completed after the catalog refresh.")
        let previous = model.historyProjectID
        checkedSavedProcess = false
        let relaunched = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: intercept)
        await relaunched.start(); try requireSuccess(relaunched, "Restore project-saved process on launch")
        XCTAssertTrue(checkedSavedProcess)
        XCTAssertTrue(relaunched.initialized)
        XCTAssertEqual(relaunched.historyProjectID, previous)
        XCTAssertEqual(relaunched.selection.process, custom)
        XCTAssertEqual(relaunched.effectiveSettings["layer_height"], "0.28")
        injecting = false
        await relaunched.newProject(); try requireSuccess(relaunched, "Leave project")
        XCTAssertNotEqual(relaunched.historyProjectID, previous)
    }

    @MainActor func testPreservedSettingsAreExplainedAndSavedSliceRemainsInProjectNotes() async throws {
        let version = "Made with a different Bambu Studio version. 1 setting are preserved in the project archive but are not interpreted by this engine."
        let saved = "The slice saved in this project will be redone when you slice."
        let notes: [[String: Any]] = [
            ["message": version, "settings": [["key": "future_only_option", "was": "", "now": ""]]],
            ["message": saved, "parts": ["Metadata/plate_1.gcode"]]
        ]
        let model = StudioModel(storageRoot: try makeStorageRoot("preserved-setting-note"),
                                responseInterceptor: { _, response in
            guard var document = response["document"] as? [String: Any] else { return response }
            document["warnings"] = notes
            var changed = response
            changed["document"] = document
            return changed
        })
        await model.start(); try requireSuccess(model, "Start")
        await model.addShape(.cube, size: 20); try requireSuccess(model, "Add cube")
        XCTAssertEqual(model.pendingImportNotes.map(\.message), ["One saved setting isn't applied when slicing."])
        XCTAssertEqual(model.pendingImportNotes.first?.settings.first?.change, .preservedUnapplied)
        XCTAssertEqual(model.pendingImportNotes.first?.settings.first?.changeText, "Kept in the project file")
        model.showImportNotes()
        XCTAssertEqual(model.pendingImportNotes.map(\.message), ["One saved setting isn't applied when slicing.", saved])
    }

    /// The core's document notes (written while it read the project) are
    /// import notes: never Preview's slice warnings, shown once per project
    /// (remembered across relaunch), and back from the project menu.
    @MainActor func testImportNotesShowOncePerProjectAndNeverJoinSliceWarnings() async throws {
        let version = "Made with a different Bambu Studio version. 2 settings this version can't use were left out or set to the default."
        let presets = "1 setting didn't fit this version's nozzle layout and came from the project's presets."
        let notes: [[String: Any]] = [
            ["message": version, "settings": [["key": "layer_height", "was": "0.2", "now": "0.2"] as [String: Any],
                                              ["key": "future_only_option", "was": "", "now": ""]] as [Any]],
            ["message": "The slice saved in this project will be redone when you slice.",
             "parts": ["Metadata/plate_1.png", "Metadata/plate_1.json"]],
            ["message": presets, "settings": ["plate 2: nozzle_diameter"] as [Any]]]
        // Every snapshot carries the project's notes, as the core's do.
        let inject: @MainActor ([String: Any], [String: Any]) -> [String: Any] = { _, response in
            guard var document = response["document"] as? [String: Any] else { return response }
            document["warnings"] = notes
            var changed = response
            changed["document"] = document
            return changed
        }
        let root = try makeStorageRoot("import-notes-once")
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: inject)
        await model.start(); try requireSuccess(model, "Start")
        await model.addShape(.cube, size: 20); try requireSuccess(model, "Add cube")
        XCTAssertEqual(model.importNotes.map(\.message), [version, presets], "Plate pictures alone have no saved slice to redo")
        XCTAssertEqual(model.importNotes.first?.settings.map(\.change) ?? [], [.setToDefault, .leftOut])
        XCTAssertEqual(model.importNotes.last?.settings ?? [],
                       [StudioImportNote.Setting(key: "nozzle_diameter", plate: 2, change: .fromPresets)])
        XCTAssertTrue(model.warnings.isEmpty, "Import notes never join the slice warnings")
        XCTAssertEqual(model.pendingImportNotes, model.importNotes)
        XCTAssertFalse(model.importNotesRequested)

        model.dismissImportNotes()
        XCTAssertTrue(model.pendingImportNotes.isEmpty)
        XCTAssertEqual(model.importNotes.count, 2, "Put away, still in the project menu")
        await model.addShape(.cube, size: 10); try requireSuccess(model, "Edit after putting the notes away")
        XCTAssertTrue(model.pendingImportNotes.isEmpty, "The same notes on a later refresh stay put away")
        XCTAssertTrue(model.warnings.isEmpty)

        model.showImportNotes()
        XCTAssertEqual(model.pendingImportNotes, model.importNotes, "Project menu › Project notes shows them again")
        XCTAssertTrue(model.importNotesRequested)
        model.dismissImportNotes()
        XCTAssertFalse(model.importNotesRequested)
        XCTAssertTrue(model.pendingImportNotes.isEmpty)

        // Relaunch: the recovered project is the same project; its notes stay put away.
        _ = try recoveryProject(at: root)
        let recovered = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: inject)
        await recovered.start(); try requireSuccess(recovered, "Recover the project")
        XCTAssertEqual(recovered.historyProjectID, model.historyProjectID)
        XCTAssertEqual(recovered.importNotes, model.importNotes)
        XCTAssertTrue(recovered.pendingImportNotes.isEmpty, "Each project's notes show once")
    }
}
