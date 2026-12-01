import XCTest
import CryptoKit
@testable import StudioCoreTestHost

private struct EngineResponse: @unchecked Sendable { let value: [String: Any] }

@MainActor final class EngineTests: XCTestCase {
    private let selection: [String: Any] = [
        "printer": "Bambu Lab X1 Carbon 0.4 nozzle",
        "process": "0.20mm Standard @BBL X1C",
        "filaments": ["Generic PLA", "Generic PETG"],
        "overrides": ["filament_enable_overhang_speed": "1,1", "filament_bridge_speed": "17,23", "curr_bed_type": "Textured PEI Plate"]
    ]

    private func context() throws -> (StudioBridge, URL) {
        let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let output = docs.appendingPathComponent("native-tests/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let resources = Bundle.main.bundleURL.appendingPathComponent("CoreResources")
        return (StudioBridge(resources: resources.path, workspace: output.appendingPathComponent("work").path), output)
    }

    private func command(_ bridge: StudioBridge, _ input: [String: Any],
                         progress: @escaping (Int, String) -> Void = { _, _ in }) async throws -> [String: Any] {
        let response: EngineResponse = try await withCheckedThrowingContinuation { continuation in
            let admitted = bridge.submit(input, progress: progress) { result in continuation.resume(returning: EngineResponse(value: result)) }
            if !admitted { continuation.resume(throwing: NSError(domain: "StudioTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Command admission unexpectedly refused"])) }
        }
        return response.value
    }

    private func success(_ result: [String: Any], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(result["success"] as? Bool, true, String(describing: result["error"] ?? result), file: file, line: line)
        guard result["success"] as? Bool == true else { throw NSError(domain: "StudioTests", code: 2, userInfo: [NSLocalizedDescriptionKey: String(describing: result["error"] ?? "Engine failed")]) }
    }

    private func attach(_ url: URL, name: String) throws {
        let data = try Data(contentsOf: url)
        XCTAssertFalse(data.isEmpty)
        let item = XCTAttachment(data: data, uniformTypeIdentifier: "public.data")
        item.name = name; item.lifetime = .keepAlways; add(item)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let digest = XCTAttachment(string: "\(name) sha256=\(hash) bytes=\(data.count)")
        digest.name = name + ".sha256"; digest.lifetime = .keepAlways; add(digest)
    }

    func testRealCatalogAndH2CComposition() async throws {
        let (bridge, _) = try context()
        let catalog = try await command(bridge, ["command": "catalog"])
        try success(catalog)
        let data = try XCTUnwrap(catalog["catalog"] as? [String: Any])
        let printers = try XCTUnwrap(data["printers"] as? [[String: Any]])
        XCTAssertTrue(printers.contains { $0["name"] as? String == "Bambu Lab H2C 0.4 nozzle" })
        let composed = try await command(bridge, ["command": "profiles", "selection": selection, "mesh": false])
        try success(composed)
        let config = try await command(bridge, ["command": "config"])
        try success(config)
        let values = try XCTUnwrap(config["config"] as? [String: String])
        XCTAssertEqual(values["filament_bridge_speed"], "17,23")
        // H2C tests use the actual compatible choices from the bundle, avoiding
        // invented preset names. Host catalog tests separately validate domains.
        let filtered = try await command(bridge, ["command": "catalog", "printer": "Bambu Lab H2C 0.4 nozzle"])
        try success(filtered)
        let h2c = try XCTUnwrap(filtered["catalog"] as? [String: Any])
        let processes = try XCTUnwrap(h2c["processes"] as? [[String: Any]])
        let process = try XCTUnwrap(processes.first { $0["compatible"] as? Bool == true }?["name"] as? String)
        let materialCatalog = try await command(bridge, ["command": "catalog", "printer": "Bambu Lab H2C 0.4 nozzle", "process": process])
        try success(materialCatalog)
        let materials = try XCTUnwrap((materialCatalog["catalog"] as? [String: Any])?["filaments"] as? [[String: Any]])
        let filament = try XCTUnwrap(materials.first { $0["compatible"] as? Bool == true }?["name"] as? String)
        let result = try await command(bridge, ["command": "profiles", "selection": ["printer": "Bambu Lab H2C 0.4 nozzle", "process": process, "filaments": [filament, filament]], "mesh": false])
        try success(result)
    }

    func testAdmissionAndReentrantCompletion() async throws {
        let (bridge, _) = try context()
        let completed = expectation(description: "Both serialized commands complete")
        completed.expectedFulfillmentCount = 2
        var order: [String] = []
        let admitted = bridge.submit(["command": "catalog"], progress: { _, _ in }) { first in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertFalse(bridge.busy)
            XCTAssertEqual(first["success"] as? Bool, true)
            order.append("first"); completed.fulfill()
            XCTAssertTrue(bridge.submit(["command": "snapshot", "mesh": false], progress: { _, _ in }) { second in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertFalse(bridge.busy)
                XCTAssertEqual(second["success"] as? Bool, true)
                order.append("second"); completed.fulfill()
            })
        }
        XCTAssertTrue(admitted)
        XCTAssertFalse(bridge.submit(["command": "snapshot"], progress: { _, _ in }) { _ in XCTFail("Rejected command callback ran") })
        XCTAssertFalse(bridge.submit(["command": "snapshot", "invalid": Date()], progress: { _, _ in }) { _ in XCTFail("Rejected malformed command callback ran") })
        await fulfillment(of: [completed], timeout: 120)
        XCTAssertEqual(order, ["first", "second"])
    }

    func testProjectRoundTripAndRealSlice() async throws {
        let (bridge, output) = try context()
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Fixtures/painted-two-material-bridge.3mf")
        try success(try await command(bridge, ["command": "open", "path": bundled.path, "mesh": false]))
        let project = output.appendingPathComponent("painted-two-material-bridge.3mf")
        let saved = try await command(bridge, ["command": "save", "path": project.path, "mesh": false])
        try success(saved)
        XCTAssertEqual((saved["save"] as? [String: Any])?["semantic_roundtrip_verified"] as? Bool, true)
        try success(try await command(bridge, ["command": "open", "path": project.path, "mesh": true]))
        let sliced = try await command(bridge, ["command": "slice", "output_directory": output.appendingPathComponent("sliced").path, "workers": 2, "mesh": false])
        try success(sliced)
        let report = try XCTUnwrap(sliced["report"] as? [String: Any])
        XCTAssertGreaterThan((report["support_layer_count"] as? NSNumber)?.intValue ?? 0, 0)
        XCTAssertEqual(report["extrusion_tools"] as? [Int], [0, 1])
        for name in ["slice.gcode", "effective-config.json", "preview.json", "report.json"] {
            try attach(output.appendingPathComponent("sliced/\(name)"), name: "native-project-\(name)")
        }
        try attach(project, name: "native-project.3mf")
    }

    func testInvalidOperationPreservesStateAndCancellation() async throws {
        let (bridge, output) = try context()
        try success(try await command(bridge, ["command": "profiles", "selection": selection, "mesh": false]))
        let created = try await command(bridge, ["command": "fixture", "mesh": false]); try success(created)
        let initial = try XCTUnwrap(created["document"] as? [String: Any])
        let objects = try XCTUnwrap(initial["objects"] as? [[String: Any]])
        let object = try XCTUnwrap(objects.first)
        let instance = try XCTUnwrap((object["instances"] as? [[String: Any]])?.first)
        let edited = try await command(bridge, ["command": "transform", "object_id": try XCTUnwrap(object["id"] as? String),
            "instance_id": try XCTUnwrap(instance["id"] as? String), "offset_mm": [90, 100, 0],
            "rotation_degrees": [0, 0, 0], "scale": [1, 1, 1], "mesh": false])
        try success(edited)
        let before = try XCTUnwrap(edited["document"] as? NSDictionary)
        XCTAssertEqual(before["can_undo"] as? Bool, true)
        let malformed = try await command(bridge, ["command": "undo", "mesh": "false"])
        XCTAssertEqual(malformed["success"] as? Bool, false)
        let failed = try await command(bridge, ["command": "open", "path": output.appendingPathComponent("missing.3mf").path, "mesh": false])
        XCTAssertEqual(failed["success"] as? Bool, false)
        let current = try await command(bridge, ["command": "snapshot", "mesh": false]); try success(current)
        XCTAssertEqual((current["document"] as? NSDictionary)?["revision"] as? NSNumber, before["revision"] as? NSNumber)
        XCTAssertEqual((current["document"] as? NSDictionary)?["objects"] as? NSArray, before["objects"] as? NSArray)
        let undone = try await command(bridge, ["command": "undo", "mesh": false]); try success(undone)
        XCTAssertEqual((undone["document"] as? NSDictionary)?["objects"] as? NSArray, initial["objects"] as? NSArray)
        var requested = false
        let result = try await command(bridge, ["command": "slice", "output_directory": output.appendingPathComponent("canceled").path, "workers": 2, "mesh": false]) { percent, _ in
            if percent >= 5 && !requested { requested = true; bridge.cancel() }
        }
        XCTAssertTrue(requested)
        XCTAssertEqual(result["canceled"] as? Bool, true)
        XCTAssertEqual(result["success"] as? Bool, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("canceled/slice.gcode").path))
        let recovered = try await command(bridge, ["command": "slice", "output_directory": output.appendingPathComponent("after-cancel").path, "workers": 2, "mesh": false])
        try success(recovered)
    }
}
