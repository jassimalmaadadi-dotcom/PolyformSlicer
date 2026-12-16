import Foundation
import XCTest
@testable import Studio

/// Every model file desktop Bambu Studio opens: kinds by name, the names
/// shown, the plain problems, companions copied beside their model, the
/// colour matching and Import STEP's presets. The model cases need no
/// format support from the core: they stop before it or use STL and OBJ.
final class StudioImportFileTests: XCTestCase {
    private func folder(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioImportFileTests/\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    // MARK: - Kinds and names

    func testKindsComeFromTheWholeNameInAnyCase() {
        func kind(_ name: String) -> StudioImportFile.Kind? { StudioImportFile.kind(of: URL(fileURLWithPath: "/a/" + name)) }
        XCTAssertEqual(kind("Box.3mf"), .threeMF)
        XCTAssertEqual(kind("Benchy.gcode.3mf"), .slicedProject, "A sliced project is no project to open")
        XCTAssertEqual(kind("Benchy.GCODE.3MF"), .slicedProject)
        XCTAssertEqual(kind("Bracket.STEP"), .step)
        XCTAssertEqual(kind("Bracket.stp"), .step)
        XCTAssertEqual(kind("Part.zip.amf"), .amf)
        XCTAssertEqual(kind("Part.amf.xml"), .amf)
        XCTAssertNil(kind("Part.xml"), "Desktop's FT_MODEL has no .xml")
        XCTAssertEqual(kind("Scan.oltp"), .oltp)
        XCTAssertEqual(kind("Toy.glb"), .glb)
        XCTAssertEqual(kind("Toy.gltf"), .gltf)
        XCTAssertEqual(kind("Toy.FBX"), .fbx)
        for name in ["Scene.usd", "Scene.usda", "Scene.usdc", "Scene.usdz"] { XCTAssertEqual(kind(name), .usd, name) }
        XCTAssertEqual(kind("Cache.abc"), .alembic)
        XCTAssertEqual(kind("Scan.ply"), .ply)
        XCTAssertEqual(kind("Logo.svg"), .svg)
        XCTAssertEqual(kind("Print.gcode"), .gcode)
        XCTAssertNil(kind("Model.mtl"))
        XCTAssertTrue(StudioImportFile.Kind.svg.isModel, "An SVG becomes an object of its own")
        XCTAssertFalse(StudioImportFile.Kind.svg.isPart)
        XCTAssertFalse(StudioImportFile.Kind.slicedProject.isModel)
        XCTAssertFalse(StudioImportFile.Kind.gcode.isModel)
        XCTAssertEqual(StudioImportFile.Kind.allCases.filter(\.mayCarryColors), [.obj, .gltf, .glb, .fbx])
    }

    func testShownNamesDropBothPartsOfADoubleExtension() {
        func name(_ file: String) -> String { StudioImportFile.displayName(URL(fileURLWithPath: "/a/" + file)) }
        XCTAssertEqual(name("Benchy.gcode.3mf"), "Benchy")
        XCTAssertEqual(name("Part.zip.amf"), "Part")
        XCTAssertEqual(name("Part.AMF.XML"), "Part")
        XCTAssertEqual(name("Bracket.step"), "Bracket")
        XCTAssertEqual(name("my.model.stl"), "my.model")
        XCTAssertEqual(name(".gcode.3mf"), ".gcode", "A name that is only the suffix keeps something")
        XCTAssertEqual(StudioImportFile.displayName(fileName: "Toy.glb"), "Toy")
    }

    func testProblemsArePlainAndCompanionsAreFine() {
        func problem(_ name: String) -> String? { StudioImportFile.problem(with: URL(fileURLWithPath: "/a/" + name)) }
        for name in ["a.3mf", "a.stl", "a.step", "a.obj", "a.amf", "a.svg", "a.gltf", "a.glb", "a.fbx", "a.usdz", "a.ply", "a.abc", "a.oltp",
                     "a.gcode.3mf", "a.mtl", "a.bin", "a.png", "a.JPG"] {
            XCTAssertNil(problem(name), name)
        }
        XCTAssertEqual(problem("a.gcode"), "Open G-code files with Open G-code…")
        XCTAssertEqual(problem("a.dwg"), StudioImportFile.supportedFormats)
        XCTAssertNil(StudioImportFile.partProblem(with: URL(fileURLWithPath: "/a/b.step")))
        XCTAssertNil(StudioImportFile.partProblem(with: URL(fileURLWithPath: "/a/b.3mf")))
        XCTAssertNotNil(StudioImportFile.partProblem(with: URL(fileURLWithPath: "/a/b.svg")), "An SVG is added with Add to object › SVG…")
        XCTAssertNotNil(StudioImportFile.partProblem(with: URL(fileURLWithPath: "/a/b.gcode.3mf")))
        XCTAssertNotNil(StudioImportFile.partProblem(with: URL(fileURLWithPath: "/a/b.mtl")))
        XCTAssertNotNil(StudioImportFile.partProblem(with: URL(fileURLWithPath: "/a/b.3MF"), replacing: true), "Replace takes one shape, not a project")
        XCTAssertNil(StudioImportFile.partProblem(with: URL(fileURLWithPath: "/a/b.step"), replacing: true))
        XCTAssertFalse(StudioImportFile.replaceTypes.contains(StudioImportFile.threeMF))
        XCTAssertTrue(StudioImportFile.slicedProjectTypes.contains(StudioImportFile.threeMF), "Open G-code… shows a .gcode.3mf")
        XCTAssertEqual(StudioImportFile.missingBufferProblem(URL(fileURLWithPath: "/a/Gear.gltf"), missing: ["Gear.bin"]),
                       "\u{201C}Gear\u{201D} needs Gear.bin beside it. Choose both files together.")
        XCTAssertNil(StudioImportFile.missingBufferProblem(URL(fileURLWithPath: "/a/Gear.gltf"), missing: ["Gear.png"]))
        XCTAssertNil(StudioImportFile.missingBufferProblem(URL(fileURLWithPath: "/a/Gear.obj"), missing: ["Gear.bin"]))
    }

    func testFilesChosenTogetherAreGrouped() {
        let urls = ["Toy.obj", "Toy.mtl", "Wood.PNG", "Benchy.gcode.3mf", "Bracket.step", "Print.gcode", "Logo.svg", "notes.txt"]
            .map { URL(fileURLWithPath: "/a/" + $0) }
        let batch = StudioImportFile.group(urls)
        XCTAssertEqual(batch.models.map(\.lastPathComponent), ["Toy.obj", "Bracket.step", "Logo.svg"], "Models keep the order chosen")
        XCTAssertEqual(batch.companions.map(\.lastPathComponent), ["Toy.mtl", "Wood.PNG"])
        XCTAssertEqual(batch.slicedProjects.map(\.lastPathComponent), ["Benchy.gcode.3mf"])
        XCTAssertEqual(batch.skipped.map(\.lastPathComponent), ["Print.gcode", "notes.txt"])
    }

    // MARK: - Companions

    func testAnOBJsMaterialAndPicturesAreCopiedBesideItAndOnlyInside() throws {
        let source = try folder("obj-source"), elsewhere = try folder("obj-picked")
        let obj = source.appendingPathComponent("Toy.obj")
        try """
        # exported
        mtllib Toy.mtl
        mtllib ../outside.mtl
        mtllib /etc/absolute.mtl
        v 0 0 0
        v 10 0 0
        v 0 10 0
        usemtl Red
        f 1 2 3
        """.write(to: obj, atomically: true, encoding: .utf8)
        XCTAssertEqual(StudioImportFile.references(in: obj), ["Toy.mtl"], "Only files beside the model are named")
        // The MTL was chosen from somewhere else, in another case; its picture sits beside the OBJ.
        let mtl = elsewhere.appendingPathComponent("TOY.MTL")
        try "newmtl Red\nKd 1 0 0\nmap_Kd -s 1 1 1 textures/wood.png\nnewmtl Blue\nKd 0 0 1\nmap_Kd missing.jpg\n"
            .write(to: mtl, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("textures"), withIntermediateDirectories: true)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: source.appendingPathComponent("textures/wood.png"))
        let staging = try folder("obj-staging").appendingPathComponent("import", isDirectory: true)
        let staged = try StudioImportFile.stage(obj, companions: [mtl], into: staging)
        XCTAssertEqual(staged.url, staging.appendingPathComponent("Toy.obj"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.appendingPathComponent("Toy.mtl").path), "Copied under the name the OBJ uses")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.appendingPathComponent("textures/wood.png").path), "The MTL's picture, in its folder")
        XCTAssertEqual(staged.missing, ["missing.jpg"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: obj.path), "The chosen file is left alone")
    }

    func testAGLTFsBuffersAndPicturesAreNamedButEmbeddedOnesAreNot() throws {
        let source = try folder("gltf")
        let gltf = source.appendingPathComponent("Toy.gltf")
        let json: [String: Any] = ["asset": ["version": "2.0"],
                                   "buffers": [["uri": "Toy%20data.bin", "byteLength": 4], ["uri": "data:application/octet-stream;base64,AAAA"]],
                                   "images": [["uri": "skin.jpg"], ["bufferView": 0]]]
        try JSONSerialization.data(withJSONObject: json).write(to: gltf)
        XCTAssertEqual(StudioImportFile.references(in: gltf), ["Toy data.bin", "skin.jpg"])
        let staged = try StudioImportFile.stage(gltf, companions: [], into: try folder("gltf-staging"))
        XCTAssertEqual(staged.missing, ["Toy data.bin", "skin.jpg"])
        XCTAssertEqual(StudioImportFile.references(in: URL(fileURLWithPath: "/a/Missing.obj")), [], "An unreadable file names nothing")
    }

    // MARK: - Import STEP and Colours

    func testSTEPDetailPresetsMatchDesktopAndAreRemembered() throws {
        XCTAssertEqual(StudioSTEPOptions.Detail.allCases.map(\.title), ["Draft", "Standard", "Fine"])
        XCTAssertEqual(StudioSTEPOptions.Detail.allCases.map(\.linearDeflection), [0.01, 0.003, 0.001])
        XCTAssertEqual(StudioSTEPOptions.Detail.allCases.map(\.angleDeflection), [0.8, 0.5, 0.2])
        for detail in StudioSTEPOptions.Detail.allCases {
            XCTAssertTrue((0.001...0.1).contains(detail.linearDeflection) && (0.01...1.0).contains(detail.angleDeflection), "Within the core's ranges")
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "StudioImportFileTests-" + UUID().uuidString))
        XCTAssertEqual(StudioSTEPOptions.remembered(defaults), StudioSTEPOptions(detail: .standard, split: false), "Desktop's defaults first")
        StudioSTEPOptions(detail: .fine, split: true).remember(defaults)
        XCTAssertEqual(StudioSTEPOptions.remembered(defaults), StudioSTEPOptions(detail: .fine, split: true))
        let wire = StudioSTEPOptions(detail: .draft, split: true).wire
        XCTAssertEqual(wire["linear_deflection"] as? Double, 0.01)
        XCTAssertEqual(wire["angle_deflection"] as? Double, 0.8)
        XCTAssertEqual(wire["split_compound"] as? Bool, true)
    }

    func testColoursMatchTheClosestFilamentElseANewOne() {
        // Sharma's CIEDE2000 test pair 1.
        XCTAssertEqual(StudioImportColorMatch.deltaE((50, 2.6772, -79.7751), (50, 0, -82.7485)), 2.0425, accuracy: 0.0001)
        XCTAssertEqual(StudioImportColorMatch.deltaE((50, 0, 0), (50, 0, 0)), 0)
        XCTAssertEqual(StudioImportColorMatch.lab("#FFFFFF")?.l ?? 0, 100, accuracy: 0.01)
        XCTAssertNil(StudioImportColorMatch.lab("#12"))
        XCTAssertEqual(StudioImportColorMatch.suggest(colors: ["#FEFEFE", "#D01010", "#0A0A0A"], filaments: ["#000000", "#FFFFFF"]),
                       [.filament(2), .new, .filament(1)], "Near-white and near-black match; red needs a new filament")
        XCTAssertEqual(StudioImportColorMatch.suggest(colors: ["#FFFFFF", "#F4F4F4"], filaments: ["#FFFFFF"]),
                       [.filament(1), .filament(1)], "Like desktop, one filament may print several close colours")
        XCTAssertEqual(StudioImportColorMatch.suggest(colors: ["#F0F0F0"], filaments: ["#FFFFFF", "#EEEEEE"]), [.filament(2)], "The closest one")
        XCTAssertEqual(StudioImportColorMatch.suggest(colors: ["#FF0000"], filaments: ["", "not a colour"]), [.new])
        let plan = StudioImportColorMatch.resolve([.filament(2), .new, .filament(1), .new], palette: ["#FFFFFF", "#FF0000", "#000000", "#00FF00"],
                                                  existing: 3)
        XCTAssertEqual(plan.filaments, [2, 4, 1, 5], "New filaments follow the project's three")
        XCTAssertEqual(plan.newColors, ["#FF0000", "#00FF00"])
    }

    func testImportNotesSayWhatChangedInPlainWords() {
        XCTAssertNil(StudioModel.importNote(["objects": 1, "warnings": [String]()], file: "Cube.stl"))
        XCTAssertEqual(StudioModel.importNote(["units_converted": "inch"], file: "Bracket.stl"),
                       "\u{201C}Bracket\u{201D} looked like it was in inches, so it was scaled up 25.4×. Object ⋯ › Tools › Units › Restore to inch undoes it.")
        XCTAssertEqual(StudioModel.importNote(["units_converted": "meter"], file: "Bracket.amf.xml"),
                       "\u{201C}Bracket\u{201D} looked like it was in meters, so it was scaled up 1000×. Object ⋯ › Tools › Units › Restore to meter undoes it.")
        XCTAssertEqual(StudioModel.importNote(["colors_applied": 3], file: "Toy.obj"), "\u{201C}Toy\u{201D} keeps its colors on 3 filaments.")
        XCTAssertEqual(StudioModel.importNote(nil, file: "Toy.obj", missing: ["Toy.mtl"]),
                       "\u{201C}Toy\u{201D} uses Toy.mtl, which wasn't chosen with it, so its colors were left out. Choose the files together to keep them.")
        XCTAssertEqual(StudioModel.importNote(["warnings": ["Some shells aren't closed."], "filament_remap": ["used": 2, "available": 1]], file: "Big.3mf"),
                       "Some shells aren't closed. Big.3mf uses 2 filaments and this project has 1. Its parts on filament 2 now use filament 1.")
    }

    /// Import notes stay on the canvas until dismissed; a short "why that tap didn't run" line clears itself.
    @MainActor
    func testImportNotesStayUntilDismissed() {
        for note in [StudioModel.importNote(["colors_applied": 1], file: "Toy.obj"),
                     StudioModel.importNote(["units_converted": "inch"], file: "Bracket.stl"),
                     StudioModel.importNote(["filament_remap": ["used": 4, "available": 2]], file: "Big.3mf")] {
            guard let note else { XCTFail("Each case makes a note"); continue }
            XCTAssertFalse(StudioCanvasNotice.autoClears(note), note)
        }
        XCTAssertTrue(StudioCanvasNotice.autoClears("Nothing more to undo"))
        XCTAssertTrue(StudioCanvasNotice.autoClears("Busy. Try again in a moment."))
    }

    // MARK: - The model (real engine, STL and OBJ only)

    @MainActor private func cubeProject(_ label: String,
                                        responseInterceptor: (@MainActor ([String: Any], [String: Any]) -> [String: Any])? = nil) async throws -> (StudioModel, URL) {
        let root = try folder(label)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: responseInterceptor)
        await model.start(); XCTAssertNil(model.error)
        let selected = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(selected, model.error ?? "")
        let cube = root.appendingPathComponent("cube.stl")
        try StudioPackageUITestFixture.writeCube(to: cube)
        await model.open(url: cube)
        XCTAssertNil(model.error); XCTAssertEqual(model.objects.count, 1)
        return (model, root)
    }

    @MainActor func testOpeningAProjectSelectsOnlyAnInstanceOnItsActivePlate() async throws {
        let (model, root) = try await cubeProject("initial-plate-selection")
        defer { try? FileManager.default.removeItem(at: root) }
        await model.cloneSelection()
        let first = try XCTUnwrap(model.objects.first)
        await model.addPlate()
        await model.move(first, toPlate: 1)
        await model.selectPlate(0)
        XCTAssertNil(model.error)

        func saveAndReopen(_ name: String) async throws {
            await model.prepareProjectExport()
            let bytes = try XCTUnwrap(model.exportItem).document.data
            model.showExporter = false
            let file = root.appendingPathComponent(name)
            try bytes.write(to: file)
            await model.open(url: file)
            XCTAssertNil(model.error)
            XCTAssertEqual(model.activePlate.index, 0)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }

        try await saveAndReopen("Two plates.3mf")
        let member = try XCTUnwrap(model.activePlate.members.first)
        XCTAssertNotEqual(model.objects.first?.id, member.objectID)
        XCTAssertEqual(model.selectedObjectID, member.objectID)
        XCTAssertEqual(model.selectedInstanceID, member.instanceID)

        let remaining = try XCTUnwrap(model.selectedObject)
        await model.move(remaining, toPlate: 1)
        await model.selectPlate(0)
        try await saveAndReopen("Empty first plate.3mf")
        XCTAssertTrue(model.activePlate.members.isEmpty)
        XCTAssertEqual(model.plateLayout.plate(1)?.members.count, 2)
        XCTAssertNil(model.selectedObjectID)
        XCTAssertNil(model.selectedInstanceID)
    }

    @MainActor func testStopAfterAppendValidationKeepsPaletteAndHistory() async throws {
        var checked = false
        weak var destination: StudioModel?
        let (model, root) = try await cubeProject("append-cancel") { request, response in
            if request["command"] as? String == "validate_3mf_append" {
                checked = (response["import"] as? [String: Any])?["validated_project"] as? Bool == true
                destination?.cancel()
            }
            if checked { XCTAssertNotEqual(request["command"] as? String, "profiles") }
            return response
        }
        defer { try? FileManager.default.removeItem(at: root) }
        destination = model
        let fixture = Bundle.main.bundleURL.appendingPathComponent("Fixtures/painted-two-material-bridge.3mf")
        let filaments = model.selection.filaments, history = model.undoHistory, ids = model.objects.map(\.id)
        let revision = model.documentRevision
        let result = await model.importFiles([fixture], append: true)
        XCTAssertTrue(checked)
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(model.selection.filaments, filaments)
        XCTAssertEqual(model.undoHistory, history)
        XCTAssertEqual(model.objects.map(\.id), ids)
        XCTAssertEqual(model.documentRevision, revision)
    }

    @MainActor func testCancelingOrRefusingAPlatePreservesTheEditedProjectAndOriginalFile() async throws {
        let selected = StudioImportPlate(id: 2, name: "Roof", available: true)
        var offerPlates = false
        let (model, root) = try await cubeProject("choose-plate") { request, response in
            guard offerPlates, request["command"] as? String == "linked_plate_choices" else { return response }
            var choices = response
            choices["plates"] = [["id": selected.id, "name": selected.name, "available": true]]
            return choices
        }
        await model.prepareProjectExport()
        let bytes = try XCTUnwrap(model.exportItem).document.data
        model.showExporter = false
        let current = root.appendingPathComponent("Current.3mf")
        let incoming = root.appendingPathComponent("Download.3mf")
        try bytes.write(to: current)
        try bytes.write(to: incoming)
        await model.open(url: current)
        XCTAssertNil(model.error)
        await model.cloneSelection()
        XCTAssertTrue(model.canUndo)
        let historyID = model.historyProjectID, revision = model.documentRevision
        let objects = model.objects.map(\.id), history = model.undoHistory
        let bookmark = model.projectFile?.bookmark
        var asked = 0
        offerPlates = true
        model.importAnswerer = { prompt in
            XCTAssertEqual(prompt.kind, .plate([selected]))
            asked += 1
            return asked == 1 ? .cancel : .plate(selected)
        }

        // The known-small download has no second plate. Its real importer
        // must also preserve the live document when a previously offered choice fails.
        for attempt in 1...2 {
            let outcome = await model.open(url: incoming)
            XCTAssertEqual(outcome, attempt == 1 ? .cancelled : .failed)
            XCTAssertFalse(outcome.didOpen)
            XCTAssertEqual(asked, attempt)
            if attempt == 1 { XCTAssertNil(model.error) } else { XCTAssertNotNil(model.error) }
            XCTAssertNil(model.importQuestion)
            XCTAssertEqual(model.title, "Current")
            XCTAssertEqual(model.historyProjectID, historyID)
            XCTAssertEqual(model.documentRevision, revision)
            XCTAssertEqual(model.objects.map(\.id), objects)
            XCTAssertEqual(model.undoHistory, history)
            XCTAssertEqual(model.projectFile?.bookmark, bookmark)
            XCTAssertEqual(try Data(contentsOf: current), bytes)
            XCTAssertEqual(try Data(contentsOf: incoming), bytes)
        }
    }

    /// Import STEP asks before anything is read; Cancel leaves the project,
    /// its history and the remembered choice as they were.
    @MainActor func testHomeImportReportsPartialOnlyAfterAProjectActuallyOpened() async throws {
        let (model, root) = try await cubeProject("home-outcome")
        let cube = root.appendingPathComponent("Second.stl")
        try StudioPackageUITestFixture.writeCube(to: cube)
        let step = root.appendingPathComponent("Cancel.step")
        model.importAnswerer = { _ in .cancel }
        let oldID = model.historyProjectID
        let cancelled = await model.importFiles([step, cube], append: false)
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertFalse(cancelled.didOpen)
        XCTAssertEqual(model.historyProjectID, oldID)
        let partial = await model.importFiles([cube, step], append: false)
        XCTAssertEqual(partial, .partial)
        XCTAssertTrue(partial.didOpen)
        XCTAssertNotEqual(model.historyProjectID, oldID)
        XCTAssertEqual(model.title, "Second")
        XCTAssertEqual(model.objects.count, 1)
        let opened = await model.open(url: root.appendingPathComponent("cube.stl"))
        XCTAssertEqual(opened, .success)
        XCTAssertTrue(opened.didOpen)
        let failed = await model.open(url: root.appendingPathComponent("missing.stl"))
        XCTAssertEqual(failed, .failed)
        XCTAssertFalse(failed.didOpen)
        XCTAssertEqual(model.title, "cube")
    }

    @MainActor func testCancelingImportSTEPLeavesTheProjectUnchanged() async throws {
        let (model, root) = try await cubeProject("step-cancel")
        let title = model.title, objects = model.objects.map(\.id), canUndo = model.canUndo, filaments = model.selection.filaments
        let undoNames = model.undoHistory
        let remembered = StudioSTEPOptions.remembered()
        let step = root.appendingPathComponent("Bracket.step")
        try Data("ISO-10303-21;\nEND-ISO-10303-21;\n".utf8).write(to: step)
        var asked: [StudioImportQuestion] = []
        model.importAnswerer = { question in asked.append(question); return .cancel }
        await model.importFiles([step], append: true)
        XCTAssertEqual(asked.map(\.kind), [.step])
        XCTAssertEqual(asked.first?.file, "Bracket")
        XCTAssertNil(model.error, "Cancel is no failure")
        XCTAssertEqual(model.objects.map(\.id), objects)
        XCTAssertEqual(model.title, title)
        XCTAssertEqual(model.canUndo, canUndo)
        XCTAssertEqual(model.undoHistory, undoNames, "No undo step")
        XCTAssertEqual(model.selection.filaments, filaments)
        XCTAssertEqual(StudioSTEPOptions.remembered(), remembered, "A canceled choice isn't remembered")
        // Opening one instead: the project stays too.
        let outcome = await model.open(url: step)
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertFalse(outcome.didOpen)
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(model.title, title)
        XCTAssertEqual(model.objects.map(\.id), objects)
        XCTAssertNil(model.importQuestion)
    }

    /// On the iPad the question is a sheet (no answerer): the import waits
    /// for it, a second answer to the same question is ignored, and Cancel
    /// leaves the project as it was.
    @MainActor func testTheSheetsAnswerIsTakenOnceAndCancelKeepsTheProject() async throws {
        let (model, root) = try await cubeProject("sheet-cancel")
        let objects = model.objects.map(\.id), undoNames = model.undoHistory, title = model.title
        let step = root.appendingPathComponent("Bracket.step")
        try Data("ISO-10303-21;\nEND-ISO-10303-21;\n".utf8).write(to: step)
        XCTAssertNil(model.importAnswerer)
        let importing = Task { await model.importFiles([step], append: true) }
        var question: StudioImportQuestion?
        for _ in 0..<100 where question == nil {
            try await Task.sleep(for: .milliseconds(50))
            question = model.importQuestion
        }
        let asked = try XCTUnwrap(question, "Import STEP is asked on screen")
        XCTAssertEqual(asked.kind, .step)
        model.importQuestionAppeared(asked.id)
        model.answerImport(.cancel, to: asked.id)
        XCTAssertNil(model.importQuestion)
        model.answerImport(.step(StudioSTEPOptions()), to: asked.id)
        let outcome = await importing.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertNil(model.importQuestion)
        XCTAssertNil(model.error, "Cancel is no failure")
        XCTAssertEqual(model.objects.map(\.id), objects)
        XCTAssertEqual(model.undoHistory, undoNames, "The late answer imported nothing")
        XCTAssertEqual(model.title, title)
    }

    /// A question whose sheet never shows (another panel is up) is canceled
    /// after a moment, with a plain reason, instead of blocking every import.
    @MainActor func testAQuestionThatNeverShowsIsCanceled() async throws {
        let (model, root) = try await cubeProject("sheet-hidden")
        let objects = model.objects.map(\.id)
        let step = root.appendingPathComponent("Bracket.step")
        try Data("ISO-10303-21;\nEND-ISO-10303-21;\n".utf8).write(to: step)
        await model.importFiles([step], append: true)
        XCTAssertNil(model.importQuestion)
        XCTAssertEqual(model.error, "Close the open panel, then try again.")
        XCTAssertEqual(model.objects.map(\.id), objects)
    }

    @MainActor func testFilesThatAreNoModelSayWhy() async throws {
        let (model, root) = try await cubeProject("not-models")
        let objects = model.objects.map(\.id)
        model.importAnswerer = { _ in XCTFail("Nothing to ask"); return .cancel }
        await model.importFiles([root.appendingPathComponent("Toy.mtl")], append: true)
        XCTAssertEqual(model.error, "\u{201C}Toy.mtl\u{201D} belongs to a model. Choose it together with its model file.")
        await model.importFiles([root.appendingPathComponent("Print.gcode")], append: true)
        XCTAssertEqual(model.error, "Open G-code files with Open G-code…")
        await model.addModels([root.appendingPathComponent("Gone.stl")])
        XCTAssertEqual(model.error, "Couldn't find “Gone.stl”. Choose it again in Files.")
        XCTAssertEqual(model.objects.map(\.id), objects)
    }

    /// An OBJ without colours asks nothing (the core finds no palette) and is
    /// added like an STL; the MTL chosen with another model doesn't matter.
    @MainActor func testAnUncolouredOBJAndAnSTLAreAddedTogetherWithoutQuestions() async throws {
        let (model, root) = try await cubeProject("plain-obj")
        let obj = root.appendingPathComponent("Wedge.obj")
        try """
        v 0 0 0
        v 20 0 0
        v 0 20 0
        v 0 0 20
        f 1 3 2
        f 1 2 4
        f 2 3 4
        f 1 4 3
        """.write(to: obj, atomically: true, encoding: .utf8)
        let stl = root.appendingPathComponent("second.stl")
        try StudioPackageUITestFixture.writeCube(to: stl)
        model.importAnswerer = { question in XCTFail("Asked \(question.kind)"); return .cancel }
        await model.importFiles([obj, stl], append: true)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 3)
        XCTAssertEqual(model.selection.filaments.count, 1, "No filament added")
        await model.undo(); await model.undo()
        XCTAssertEqual(model.objects.count, 1, "One undo step per file")
    }
}
