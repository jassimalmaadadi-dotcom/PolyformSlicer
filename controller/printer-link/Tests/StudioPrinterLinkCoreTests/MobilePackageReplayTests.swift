import CryptoKit
import Foundation
import XCTest
@testable import StudioPrinterLinkCore

/// Generated stock cubes with a real shared-controller command. The file
/// resides in a private fixture directory. Channel and uploader stay in memory.
final class MobilePackageReplayTests: XCTestCase {
    func testExternalHolderAloneCannotChooseADualNozzleFeed() {
        for code in ["O1C2", "N6", "O1D", "O1E"] {
            for holder in [254, 255] {
                let feed = StudioFeedReview.Feed(index: 0, ams_id: holder, slot_id: 0, physical: 1,
                                                 material: "PLA", color: "")
                let proof = StudioFeedReview(schema_version: 1, printer_serial_sha256: String(repeating: "b", count: 64),
                    printer_type: code, subscription_id: UUID().uuidString.lowercased(),
                    artifact_sha256: String(repeating: "a", count: 64), plate_index: 1,
                    feeds: [feed], tools: [.init(id: 1, diameter_um: 400)], nozzle_mapping: [])
                let nozzles: [[String: Any]] = [["id": 0, "diameter": 0.6, "stat": 0],
                                                ["id": 1, "diameter": 0.4, "stat": 0]]
                XCTAssertFalse(proof.agrees(with: ["printer_type": code, "gcode_state": "IDLE",
                    "vt_tray": ["id": String(holder), "tray_type": "PLA"],
                    "device": ["nozzle": ["info": nozzles]]], versionModel: nil), code)
            }
        }
    }

    func testStockCubesThroughDesktopHelper() throws {
        guard let path = ProcessInfo.processInfo.environment["STUDIO_TEST_STOCK_REPLAY"] else {
            throw XCTSkip("Needs simulator stock package outputs from tests/replay_mobile_packages.py")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        for code in ["N1", "N2S", "N9", "C11", "C12", "N7", "BL-P001", "BL-P002", "C13",
                     "N6", "O1S", "O1D", "O1E", "O1C2", "N10", "N11"] {
            let data = try Data(contentsOf: folder.appendingPathComponent(code + ".json"))
            let input = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let serial = try XCTUnwrap(input["serial"] as? String)
            var start = try XCTUnwrap(input["start"] as? [String: Any])
            let job = try XCTUnwrap(start["job_id"] as? String)
            let project = try XCTUnwrap(start["project"] as? [String: Any])
            let mapping = try XCTUnwrap(project["mapping"] as? [String: Any])
            let bytes = try Data(contentsOf: folder.appendingPathComponent(code + ".3mf"))
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(start["artifact_sha256"] as? String, digest, code)
            XCTAssertEqual(start["artifact_byte_count"] as? Int, bytes.count, code)

            let h = try Harness(serial: serial)
            let artifact = h.root.appendingPathComponent(digest + "-" + Fixture.jobID + ".3mf")
            try bytes.write(to: artifact, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: artifact.path)
            start["artifact_path"] = artifact.path
            h.command(start)
            let channel = try XCTUnwrap(h.channels.first, code)
            func deliver(_ fields: [String: Any]) {
                channel.deliver(Harness.publish(["print": fields], serial: serial))
            }
            var idle = try XCTUnwrap(input["status"] as? [String: Any])
            idle["printer_type"] = code
            idle["gcode_state"] = "IDLE"
            idle["msg"] = 0
            idle["command"] = "push_status"
            h.subscribe()
            deliver(idle)
            let upload = try XCTUnwrap(h.uploader.requests.first, code)
            XCTAssertEqual(h.uploader.requests.count, 1, code)
            XCTAssertEqual(try Data(contentsOf: upload.artifact), bytes, code)
            XCTAssertEqual(upload.sha256, digest, code)
            h.uploader.finish(.success(Fixture.printerFile))
            deliver(idle)
            XCTAssertEqual(h.events("ready").count, 1, code)
            h.go(jobID: job)
            h.go(jobID: job)
            let commands = try channel.publishedJSON(serial: serial).compactMap { data -> [String: Any]? in
                let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                guard let frame = body?["print"] as? [String: Any],
                      frame["command"] as? String == "project_file" else { return nil }
                return frame
            }
            XCTAssertEqual(commands.count, 1, code)
            let frame = try XCTUnwrap(commands.first, code)
            XCTAssertEqual(frame["param"] as? String, "Metadata/plate_1.gcode", code)
            XCTAssertEqual(frame["ams_mapping"] as? [Int], mapping["ams_mapping"] as? [Int], code)
            XCTAssertEqual(frame["ams_mapping2"] as? [[String: Int]], mapping["ams_mapping2"] as? [[String: Int]], code)
            var running: [String: Any] = ["command": "push_status", "msg": 0, "gcode_state": "RUNNING"]
            if code == "N1" || code == "N2S" {
                running["subtask_id"] = try XCTUnwrap(frame["subtask_id"] as? String)
            } else {
                deliver(["command": "project_file", "result": "success",
                         "sequence_id": try XCTUnwrap(frame["sequence_id"] as? String)])
                running["gcode_file"] = Fixture.printerFile
            }
            deliver(running)
            XCTAssertEqual(h.events("watch").last?["state"] as? String, "printing", code)
        }
    }
}
