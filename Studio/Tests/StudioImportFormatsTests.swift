import Foundation
import XCTest
@testable import Studio

/// Every model format desktop Bambu Studio opens, through the real engine
/// (Model::read_from_file / read_from_step, then desktop's import steps).
/// The files are written here, small and exact; the import questions are
/// answered through `StudioModel.importAnswerer`.
final class StudioImportFormatsTests: XCTestCase {
    private func folder(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioImportFormatsTests/\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @MainActor private func cubeProject(_ label: String) async throws -> (StudioModel, URL) {
        let root = try folder(label)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start(); XCTAssertNil(model.error)
        let selected = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(selected, model.error ?? "")
        let cube = root.appendingPathComponent("cube.stl")
        try StudioPackageUITestFixture.writeCube(to: cube)
        await model.open(url: cube)
        XCTAssertNil(model.error); XCTAssertEqual(model.objects.count, 1)
        return (model, root)
    }

    @MainActor func testFlipUsesExistingRotationHistoryAndReslices() async throws {
        let (model, root) = try await cubeProject("flip")
        let object = try XCTUnwrap(model.selectedObject)
        let original = try XCTUnwrap(model.editingInstance(for: object))
        await model.transform(object, offset: original.offset, rotation: [12, 19, 36], scale: original.scale)
        XCTAssertNil(model.error)
        let initial = try XCTUnwrap(model.viewportRotationTargets.first).context.pose.rotationMatrix.columns.2
        XCTAssertTrue(model.enterCanvasMode(.rotate))
        for axis in 0...1 {
            var done = false
            model.flipCanvasSelection(axis: axis) { done = true }
            for _ in 0..<300 where !done { try await Task.sleep(for: .milliseconds(30)) }
            XCTAssertTrue(done)
            XCTAssertNil(model.error)
            let changed = try XCTUnwrap(model.viewportRotationTargets.first).context
            XCTAssertEqual(changed.pose.rotationMatrix.columns.2.z, -initial.z, accuracy: 1e-6)
            XCTAssertEqual(try XCTUnwrap(changed.box).min.z, 0, accuracy: 1e-4)
            await model.undo()
            XCTAssertNil(model.error)
            XCTAssertEqual(try XCTUnwrap(model.viewportRotationTargets.first).context.pose.rotationMatrix.columns.2.z,
                           initial.z, accuracy: 1e-6)
            XCTAssertTrue(model.enterCanvasMode(.rotate))
        }
        await model.redo()
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await reopened.start()
        XCTAssertNil(reopened.error)
        let loaded = try XCTUnwrap(reopened.objects.first?.instances.first)
        XCTAssertEqual(StudioPlacementPose(instance: loaded).rotationMatrix.columns.2.z, -initial.z, accuracy: 1e-6)
        await reopened.slice()
        XCTAssertNil(reopened.error)
        XCTAssertNotNil(reopened.preview)
    }

    /// A box as ASCII STL, outward facing.
    private func boxSTL(_ size: Double) -> String {
        let s = size
        let corners = [[0, 0, 0], [s, 0, 0], [0, s, 0], [s, s, 0], [0, 0, s], [s, 0, s], [0, s, s], [s, s, s]]
        let faces = [[0, 2, 3, 1], [4, 5, 7, 6], [0, 1, 5, 4], [2, 6, 7, 3], [0, 4, 6, 2], [1, 3, 7, 5]]
        var text = "solid box\n"
        for face in faces {
            for triangle in [[face[0], face[1], face[2]], [face[0], face[2], face[3]]] {
                text += "facet normal 0 0 0\nouter loop\n"
                for corner in triangle { text += "vertex " + corners[corner].map { String($0) }.joined(separator: " ") + "\n" }
                text += "endloop\nendfacet\n"
            }
        }
        return text + "endsolid box\n"
    }

    /// A 20 mm tetrahedron as OBJ, two faces per material when `materials` is set.
    private func tetrahedronOBJ(mtl: String?) -> String {
        var text = mtl.map { "mtllib \($0)\n" } ?? ""
        text += "v 0 0 0\nv 20 0 0\nv 0 20 0\nv 0 0 20\n"
        if mtl != nil { text += "usemtl Red\n" }
        text += "f 1 3 2\nf 1 2 4\n"
        if mtl != nil { text += "usemtl Blue\n" }
        return text + "f 2 3 4\nf 1 4 3\n"
    }

    /// A box as an AP214 STEP B-rep: six planar faces, twelve shared edges.
    private func boxSTEP(_ size: Double) -> String {
        var lines: [String] = []
        var next = 100
        func add(_ entity: String) -> String { next += 1; lines.append("#\(next)=\(entity);"); return "#\(next)" }
        func number(_ value: Double) -> String { value == value.rounded() ? String(format: "%.1f", value) : String(value) }
        func point(_ p: [Double]) -> String { add("CARTESIAN_POINT('',(" + p.map(number).joined(separator: ",") + "))") }
        func direction(_ d: [Double]) -> String { add("DIRECTION('',(" + d.map(number).joined(separator: ",") + "))") }
        let s = size
        let corners: [[Double]] = [[0, 0, 0], [s, 0, 0], [0, s, 0], [s, s, 0], [0, 0, s], [s, 0, s], [0, s, s], [s, s, s]]
        let vertices = corners.map { add("VERTEX_POINT('',\(point($0)))") }
        var edges: [String: String] = [:]
        func edge(_ a: Int, _ b: Int) -> String {
            let key = "\(min(a, b))-\(max(a, b))"
            let from = min(a, b), to = max(a, b)
            if edges[key] == nil {
                let delta = zip(corners[to], corners[from]).map { $0 - $1 }
                let length = (delta.map { $0 * $0 }.reduce(0, +)).squareRoot()
                let vector = add("VECTOR('',\(direction(delta.map { $0 / length })),\(number(length)))")
                let line = add("LINE('',\(point(corners[from])),\(vector))")
                edges[key] = add("EDGE_CURVE('',\(vertices[from]),\(vertices[to]),\(line),.T.)")
            }
            return add("ORIENTED_EDGE('',*,*,\(edges[key]!),\(a < b ? ".T." : ".F."))")
        }
        // Counter-clockwise seen from outside, with the outward normal.
        let faces: [([Int], [Double])] = [([0, 2, 3, 1], [0, 0, -1]), ([4, 5, 7, 6], [0, 0, 1]), ([0, 1, 5, 4], [0, -1, 0]),
                                          ([2, 6, 7, 3], [0, 1, 0]), ([0, 4, 6, 2], [-1, 0, 0]), ([1, 3, 7, 5], [1, 0, 0])]
        var faceIDs: [String] = []
        for (loop, normal) in faces {
            let oriented = (0..<4).map { edge(loop[$0], loop[($0 + 1) % 4]) }
            let edgeLoop = add("EDGE_LOOP('',(" + oriented.joined(separator: ",") + "))")
            let bound = add("FACE_OUTER_BOUND('',\(edgeLoop),.T.)")
            let first = zip(corners[loop[1]], corners[loop[0]]).map { ($0 - $1) / s }
            let plane = add("PLANE('',\(add("AXIS2_PLACEMENT_3D('',\(point(corners[loop[0]])),\(direction(normal)),\(direction(first)))")))")
            faceIDs.append(add("ADVANCED_FACE('',(\(bound)),\(plane),.T.)"))
        }
        let shell = add("CLOSED_SHELL('',(" + faceIDs.joined(separator: ",") + "))")
        let brep = add("MANIFOLD_SOLID_BREP('Box',\(shell))")
        let origin = add("AXIS2_PLACEMENT_3D('',\(point([0, 0, 0])),\(direction([0, 0, 1])),\(direction([1, 0, 0])))")
        let header = """
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION(('Studio test box'),'2;1');
        FILE_NAME('Box.step','2026-10-22T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('AUTOMOTIVE_DESIGN { 1 0 10303 214 1 1 1 1 }'));
        ENDSEC;
        DATA;
        #1=APPLICATION_CONTEXT('automotive design');
        #2=APPLICATION_PROTOCOL_DEFINITION('international standard','automotive_design',2000,#1);
        #3=PRODUCT_CONTEXT('',#1,'mechanical');
        #4=PRODUCT('Box','Box','',(#3));
        #5=PRODUCT_DEFINITION_FORMATION('','',#4);
        #6=PRODUCT_DEFINITION_CONTEXT('part definition',#1,'design');
        #7=PRODUCT_DEFINITION('design','',#5,#6);
        #8=PRODUCT_DEFINITION_SHAPE('','',#7);
        #9=SHAPE_DEFINITION_REPRESENTATION(#8,#10);
        #10=ADVANCED_BREP_SHAPE_REPRESENTATION('',(\(origin),\(brep)),#11);
        #11=(GEOMETRIC_REPRESENTATION_CONTEXT(3) GLOBAL_UNCERTAINTY_ASSIGNED_CONTEXT((#15)) GLOBAL_UNIT_ASSIGNED_CONTEXT((#12,#13,#14)) REPRESENTATION_CONTEXT('',''));
        #12=(LENGTH_UNIT() NAMED_UNIT(*) SI_UNIT(.MILLI.,.METRE.));
        #13=(NAMED_UNIT(*) PLANE_ANGLE_UNIT() SI_UNIT($,.RADIAN.));
        #14=(NAMED_UNIT(*) SI_UNIT($,.STERADIAN.) SOLID_ANGLE_UNIT());
        #15=UNCERTAINTY_MEASURE_WITH_UNIT(LENGTH_MEASURE(1.E-07),#12,'distance_accuracy_value','');

        """
        return header + lines.joined(separator: "\n") + "\nENDSEC;\nEND-ISO-10303-21;\n"
    }

    // MARK: - Formats

    @MainActor func testDamaged3MFRequiresExplicitRecoveryWithoutApplyingSourceSettings() async throws {
        let (model, root) = try await cubeProject("recover-3mf")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = Bundle.main.bundleURL.appendingPathComponent("Fixtures/painted-two-material-bridge.3mf")
        let file = root.appendingPathComponent("Damaged.3mf")
        var entries: [(name: String, data: Data, deflate: Bool)] = try ["3D/3dmodel.model", "_rels/.rels", "[Content_Types].xml", "Metadata/model_settings.config"].map {
            ($0, try StudioImportFile.zipEntry($0, in: fixture), true)
        }
        let invalid = ##"{"layer_height":{},"filament_settings_id":["foreign 1","foreign 2"],"filament_colour":["#00FF00","#FF0000"]}"##
        entries.append(("Metadata/project_settings.config", Data(invalid.utf8), true))
        entries.append(("Metadata/plate_1.gcode", Data("Untrusted G-code".utf8), true))
        let bytes = StudioStorageZip.archive(entries)
        try bytes.write(to: file)
        let original = model.objects.map(\.id), history = model.undoHistory, filaments = model.selection.filaments
        let printer = model.effectiveSettings["printer_settings_id"]
        var questions: [StudioImportQuestion.Kind] = []
        model.importAnswerer = { questions.append($0.kind); return .cancel }
        for append in [true, false] {
            let result = await model.importFiles([file], append: append)
            XCTAssertEqual(result, .cancelled)
            XCTAssertEqual(model.objects.map(\.id), original)
            XCTAssertEqual(model.undoHistory, history)
            XCTAssertEqual(model.selection.filaments, filaments)
        }
        XCTAssertEqual(questions, [.recoverGeometry(append: true), .recoverGeometry(append: false)])
        let originalSettings = try StudioImportFile.zipEntry("Metadata/project_settings.config", in: fixture)
        for shortRow in ["filament_self_index", "filament_extruder_variant", "extruder_type"] {
            var settings = try XCTUnwrap(JSONSerialization.jsonObject(with: originalSettings) as? [String: Any])
            if shortRow == "extruder_type" { settings["nozzle_diameter"] = ["0.4", "0.4"] }
            else { settings[shortRow] = [shortRow == "filament_self_index" ? "1" : "Direct Drive Standard"] }
            var damaged = Array(entries.prefix(4))
            damaged.append(("Metadata/project_settings.config", try JSONSerialization.data(withJSONObject: settings), true))
            try StudioStorageZip.archive(damaged).write(to: file)
            questions.removeAll()
            let result = await model.importFiles([file], append: false)
            XCTAssertEqual(result, .cancelled, shortRow)
            XCTAssertEqual(questions, [.recoverGeometry(append: false)], shortRow)
            XCTAssertEqual(model.objects.map(\.id), original)
        }
        try bytes.write(to: file)
        model.importAnswerer = { _ in .geometryOnly }
        // The original Bambu fixture includes a fifth mesh with type="other".
        // It controls infill and must never become a solid or disappear silently.
        let unsupported = await model.importFiles([file], append: false)
        XCTAssertEqual(unsupported, .failed)
        XCTAssertTrue(model.error?.contains("non-model objects") == true, model.error ?? "")
        XCTAssertEqual(model.objects.map(\.id), original)
        XCTAssertEqual(model.selection.filaments, filaments)
        XCTAssertEqual(model.undoHistory, history)
        XCTAssertEqual(try Data(contentsOf: file), bytes)

        // Build a separate model-only archive from the four real parts. Keep
        // their original coordinates, paint, transforms and broken settings.
        func remove(_ pattern: String, from index: Int) throws {
            var xml = try XCTUnwrap(String(data: entries[index].data, encoding: .utf8))
            let range = try XCTUnwrap(xml.range(of: pattern, options: .regularExpression))
            xml.removeSubrange(range)
            entries[index].data = Data(xml.utf8)
        }
        try remove(#"(?s)<object id="5" type="other">.*?</object>"#, from: 0)
        try remove(#"<component objectid="5"[^>]*/>"#, from: 0)
        try remove(#"(?s)<part id="5" subtype="modifier_part"[^>]*>.*?</part>"#, from: 3)
        let modelFile = root.appendingPathComponent("Model parts.3mf")
        let modelBytes = StudioStorageZip.archive(entries)
        try modelBytes.write(to: modelFile)
        let appended = await model.importFiles([modelFile], append: true)
        XCTAssertEqual(appended, .success, model.error ?? "")
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertEqual(model.selection.filaments, filaments)
        await model.undo()
        XCTAssertEqual(model.objects.map(\.id), original)
        let recovered = await model.importFiles([modelFile], append: false)
        XCTAssertEqual(recovered, .success, model.error ?? "")
        let parts = try XCTUnwrap(model.objects.first?.volumes)
        XCTAssertEqual(parts.count, 4)
        XCTAssertEqual(parts.map(\.triangleCount), [12, 12, 12, 12])
        XCTAssertTrue(parts.allSatisfy { $0.kind == .part && $0.ownSettings.isEmpty })
        XCTAssertTrue(model.changedSinceExport)
        XCTAssertNil(model.projectFile)
        XCTAssertNil(model.slicedPlate)
        XCTAssertNil(model.gcodeViewer)
        XCTAssertEqual(model.selection.filaments, filaments)
        XCTAssertEqual(model.effectiveSettings["printer_settings_id"], printer)
        XCTAssertTrue(model.notice?.contains("slice again") == true)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try Data(contentsOf: modelFile), modelBytes)
    }

    @MainActor func testASTEPFileImportsWithTheChosenDetail() async throws {
        let (model, root) = try await cubeProject("step")
        let remembered = StudioSTEPOptions.remembered()
        defer { remembered.remember() }
        let step = root.appendingPathComponent("Box.step")
        try boxSTEP(20).write(to: step, atomically: true, encoding: .utf8)
        let original = model.objects.map(\.id), history = model.undoHistory
        model.importAnswerer = { _ in .cancel }
        let canceled = await model.importFiles([step], append: false)
        XCTAssertEqual(canceled, .cancelled)
        XCTAssertEqual(model.objects.map(\.id), original)
        XCTAssertEqual(model.undoHistory, history)
        var asked: [StudioImportQuestion.Kind] = []
        model.importAnswerer = { question in asked.append(question.kind); return .step(StudioSTEPOptions(detail: .draft, split: false)) }
        await model.importFiles([step], append: true)
        XCTAssertNil(model.error)
        XCTAssertEqual(asked, [.step])
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertEqual(StudioSTEPOptions.remembered().detail, .draft, "The choice is remembered")
        let box = try XCTUnwrap(model.selectedObject)
        XCTAssertEqual(box.name, "Box")
        XCTAssertEqual(box.volumes.first?.triangleCount, 12, "Six flat faces")
        await model.undo()
        XCTAssertEqual(model.objects.count, 1, "One undo step")
    }

    @MainActor func testAnASCIIPLYOpensAsTheProject() async throws {
        let (model, root) = try await cubeProject("ply")
        let ply = root.appendingPathComponent("Scan.ply")
        try """
        ply
        format ascii 1.0
        element vertex 4
        property float x
        property float y
        property float z
        element face 4
        property list uchar int vertex_indices
        end_header
        0 0 0
        20 0 0
        0 20 0
        0 0 20
        3 0 2 1
        3 0 1 3
        3 1 2 3
        3 0 3 2
        """.write(to: ply, atomically: true, encoding: .utf8)
        await model.open(url: ply)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.title, "Scan")
        XCTAssertEqual(model.objects.count, 1)
        XCTAssertEqual(model.objects.first?.volumes.first?.triangleCount, 4)
    }

    @MainActor func testAnAMFWithTwoObjectsAddsBoth() async throws {
        let (model, root) = try await cubeProject("amf")
        func object(_ id: Int, x: Double) -> String {
            let points = [[0, 0, 0], [20, 0, 0], [0, 20, 0], [0, 0, 20]].map { p in
                "<vertex><coordinates><x>\(Double(p[0]) + x)</x><y>\(p[1])</y><z>\(p[2])</z></coordinates></vertex>"
            }.joined()
            let triangles = [[0, 2, 1], [0, 1, 3], [1, 2, 3], [0, 3, 2]].map { "<triangle><v1>\($0[0])</v1><v2>\($0[1])</v2><v3>\($0[2])</v3></triangle>" }.joined()
            return "<object id=\"\(id)\"><metadata type=\"name\">Piece \(id + 1)</metadata><mesh><vertices>\(points)</vertices><volume>\(triangles)</volume></mesh></object>"
        }
        let amf = root.appendingPathComponent("Pair.amf")
        try ("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<amf unit=\"millimeter\" version=\"1.1\">" + object(0, x: 0) + object(1, x: 40) + "</amf>\n")
            .write(to: amf, atomically: true, encoding: .utf8)
        await model.addModels([amf])
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 3, "Both of the AMF's objects joined")
    }

    @MainActor func testAGLTFWithItsBufferInsideOpens() async throws {
        let (model, root) = try await cubeProject("gltf")
        var bytes = Data()
        for value: Float in [0, 0, 0, 20, 0, 0, 0, 20, 0, 0, 0, 20] { withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
        for index: UInt16 in [0, 2, 1, 0, 1, 3, 1, 2, 3, 0, 3, 2] { withUnsafeBytes(of: index.littleEndian) { bytes.append(contentsOf: $0) } }
        let json: [String: Any] = [
            "asset": ["version": "2.0"], "scene": 0, "scenes": [["nodes": [0]]], "nodes": [["mesh": 0]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0], "indices": 1]]]],
            "buffers": [["byteLength": bytes.count, "uri": "data:application/octet-stream;base64," + bytes.base64EncodedString()]],
            "bufferViews": [["buffer": 0, "byteOffset": 0, "byteLength": 48], ["buffer": 0, "byteOffset": 48, "byteLength": 24]],
            "accessors": [["bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3", "min": [0, 0, 0], "max": [20, 20, 20]],
                          ["bufferView": 1, "componentType": 5123, "count": 12, "type": "SCALAR"]]]
        let gltf = root.appendingPathComponent("Tetra.gltf")
        try JSONSerialization.data(withJSONObject: json).write(to: gltf)
        model.importAnswerer = { question in XCTFail("No colours to ask about: \(question.kind)"); return .cancel }
        await model.addModels([gltf])
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2)
    }

    @MainActor func testAColouredOBJAsksWhichFilamentsPrintItsColours() async throws {
        let (model, root) = try await cubeProject("obj-colours")
        let picked = try folder("obj-colours-picked")
        let obj = root.appendingPathComponent("Toy.obj"), mtl = picked.appendingPathComponent("Toy.mtl")
        try tetrahedronOBJ(mtl: "Toy.mtl").write(to: obj, atomically: true, encoding: .utf8)
        try "newmtl Red\nKd 1 0 0\nnewmtl Blue\nKd 0 0 1\n".write(to: mtl, atomically: true, encoding: .utf8)
        let filaments = model.selection.filaments.count
        var palette: [String] = []
        model.importAnswerer = { question in
            if case .colors(let colours) = question.kind { palette = colours }
            return .colors([.filament(1), .new])
        }
        await model.importFiles([obj, mtl], append: true)
        XCTAssertNil(model.error)
        XCTAssertEqual(palette.count, 2, "Red and blue")
        XCTAssertEqual(model.selection.filaments.count, filaments + 1, "A new filament for the second colour")
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertTrue(model.notice?.contains("keeps its colors on 2 filaments") == true, model.notice ?? "")
        await model.undo(); await model.undo()
        XCTAssertEqual(model.objects.count, 1)
        XCTAssertEqual(model.selection.filaments.count, filaments, "The new filament was its own undo step")
    }

    @MainActor func testOneColourAndCancelAddNoFilaments() async throws {
        let (model, root) = try await cubeProject("obj-one-colour")
        let obj = root.appendingPathComponent("Toy.obj"), mtl = root.appendingPathComponent("Toy.mtl")
        try tetrahedronOBJ(mtl: "Toy.mtl").write(to: obj, atomically: true, encoding: .utf8)
        try "newmtl Red\nKd 1 0 0\nnewmtl Blue\nKd 0 0 1\n".write(to: mtl, atomically: true, encoding: .utf8)
        let filaments = model.selection.filaments, objects = model.objects.map(\.id), undo = model.undoHistory
        model.importAnswerer = { _ in .cancel }
        let outcome = await model.importFiles([obj, mtl], append: true)
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertFalse(outcome.didOpen)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.map(\.id), objects, "Cancel keeps the project")
        XCTAssertEqual(model.selection.filaments, filaments)
        XCTAssertEqual(model.undoHistory, undo)
        model.importAnswerer = { _ in .oneColor }
        await model.importFiles([obj], append: true)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertEqual(model.selection.filaments, filaments, "One colour adds no filament")
    }

    @MainActor func testAnOBJWithoutItsMaterialIsImportedAndSaysSo() async throws {
        let (model, root) = try await cubeProject("obj-no-mtl")
        let obj = root.appendingPathComponent("Toy.obj")
        try tetrahedronOBJ(mtl: "Toy.mtl").write(to: obj, atomically: true, encoding: .utf8)
        model.importAnswerer = { question in XCTFail("Asked \(question.kind)"); return .cancel }
        await model.importFiles([obj], append: true)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertTrue(model.notice?.contains("uses Toy.mtl, which wasn't chosen with it") == true, model.notice ?? "")
    }

    @MainActor func testAnInchSizedModelIsScaledUpAndSaysSo() async throws {
        let (model, root) = try await cubeProject("inch")
        let stl = root.appendingPathComponent("Bracket.stl")
        try boxSTL(1).write(to: stl, atomically: true, encoding: .utf8)
        await model.addModels([stl])
        XCTAssertNil(model.error)
        XCTAssertEqual(model.notice, "\u{201C}Bracket\u{201D} looked like it was in inches, so it was scaled up 25.4×. Object ⋯ › Tools › Units › Restore to inch undoes it.")
        let instance = try XCTUnwrap(model.selectedObject?.instances.first)
        let low = try XCTUnwrap(instance.boundsMin), high = try XCTUnwrap(instance.boundsMax)
        XCTAssertEqual(high[0] - low[0], 25.4, accuracy: 0.01)
        let bracket = try XCTUnwrap(model.selectedObject)
        XCTAssertTrue(StudioModel.UnitConversion.toInch.applies(to: bracket), "Units › Restore to inch is offered")
    }

    @MainActor func testAnSVGWithNothingSelectedBecomesAnObject() async throws {
        let (model, root) = try await cubeProject("svg")
        model.selectedObjectID = nil
        let svg = root.appendingPathComponent("Logo.svg")
        try """
        <svg xmlns="http://www.w3.org/2000/svg" width="40mm" height="20mm" viewBox="0 0 40 20"><rect x="0" y="0" width="40" height="20"/></svg>
        """.write(to: svg, atomically: true, encoding: .utf8)
        await model.addModels([svg])
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 2)
        let logo = try XCTUnwrap(model.selectedObject)
        XCTAssertEqual(logo.name, "Logo")
    }

    @MainActor func testASlicedProjectShowsItsPrintAndLeavesTheProject() async throws {
        let (model, root) = try await cubeProject("sliced-3mf")
        let prepared = await model.prepareControllerPackage()
        let package = try XCTUnwrap(prepared, model.error ?? "")
        let sliced = root.appendingPathComponent("Cube.gcode.3mf")
        try FileManager.default.copyItem(at: package.url, to: sliced)
        let objects = model.objects.map(\.id), title = model.title
        await model.importFiles([sliced], append: true)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.gcodeViewer?.name, "Cube")
        XCTAssertEqual(model.workspace, .preview)
        XCTAssertEqual(model.objects.map(\.id), objects, "The project is untouched")
        XCTAssertEqual(model.title, title)
        XCTAssertNotNil(model.previewGcodeFile, "The plate's G-code is there for the G-code window")
        model.closeGcode()
        XCTAssertNil(model.gcodeViewer)
    }
}

extension StudioImportFormatsTests {
    /// An editable, synthetic JSCAD-style mesh, without a default XML namespace.
    @MainActor func testNamespaceFreeMeshOpensAndSlicesOnIPad() async throws {
        let root = try folder("bare-3mf")
        defer { try? FileManager.default.removeItem(at: root) }
        let vertices = [(0,0,0), (20,0,0), (20,20,0), (0,20,0),
                        (0,0,10), (20,0,10), (20,20,10), (0,20,10)]
        let faces = [(0,2,1),(0,3,2),(4,5,6),(4,6,7),(0,1,5),(0,5,4),
                     (1,2,6),(1,6,5),(2,3,7),(2,7,6),(3,0,4),(3,4,7)]
        let points = vertices.map { "<vertex x=\"\($0.0)\" y=\"\($0.1)\" z=\"\($0.2)\"/>" }.joined()
        let triangles = faces.map { "<triangle v1=\"\($0.0)\" v2=\"\($0.1)\" v3=\"\($0.2)\"/>" }.joined()
        let xml = """
        <model unit="millimeter"><metadata name="Application">JSCAD</metadata><resources>
        <basematerials id="0"><base name="mat0" displaycolor="#FFA000FF"/></basematerials>
        <object id="1" type="model" pid="0" pindex="0"><mesh>
        <vertices>\(points)</vertices><triangles>\(triangles)</triangles></mesh></object>
        </resources><build><item objectid="1"/></build></model>
        """
        let rels = #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="model" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel" Target="/3D/3dmodel.model"/></Relationships>"#
        let types = #"<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/></Types>"#
        let file = root.appendingPathComponent("baseplate.3mf")
        try StudioStorageZip.archive([("3D/3dmodel.model", Data(xml.utf8), true),
                                      ("_rels/.rels", Data(rels.utf8), true),
                                      ("[Content_Types].xml", Data(types.utf8), true)]).write(to: file)
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        let selected = await model.selectProfiles(StudioPackageUITestFixture.singleNozzleSetup)
        XCTAssertTrue(selected)
        await model.open(url: file)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.objects.count, 1)
        // This mesh explicitly starts at the plate origin. Exercise Prepare's
        // Arrange action before slicing so the printer exclusion stays intact.
        let original = try XCTUnwrap(model.objects.first?.instances.first)
        // The return value indicates adaptive packing, not success.
        await model.arrangePlate()
        XCTAssertNil(model.error)
        let arranged = try XCTUnwrap(model.objects.first?.instances.first)
        XCTAssertNotEqual(Array(arranged.offset.prefix(2)), Array(original.offset.prefix(2)))
        XCTAssertTrue(arranged.printable)
        await model.slice()
        XCTAssertNil(model.error)
        XCTAssertNotNil(model.slicedPlate)
    }
}
