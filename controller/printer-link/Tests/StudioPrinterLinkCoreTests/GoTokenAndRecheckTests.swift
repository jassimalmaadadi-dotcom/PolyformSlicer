import Foundation
import CryptoKit
import XCTest
@testable import StudioPrinterLinkCore

/// project_file is published only for the job awaiting go, with its one-time
/// token, within 10 s of ready, and after re-checking the same session, a
/// fresh (<5 s) report and an idle printer. Every refusal publishes nothing.
final class GoTokenAndRecheckTests: XCTestCase {
    func testRackReviewBothModelsStartOnceAfterNewFullReportAndGo() throws {
        for model in [RackPrintModel.h3c, .p3c] {
            let h = try Harness()
            h.command(h.startCommand(project: rackProject(model)))
            h.subscribe()
            h.idleReport(rackReport(model))
            XCTAssertEqual(h.uploader.requests.count, 1)
            h.uploader.finish(.success(Fixture.printerFile))
            h.report(["msg": 1, "gcode_state": "IDLE"])
            XCTAssertTrue(h.events("ready").isEmpty, "A delta cannot refresh the pre-upload inventory")
            h.idleReport(rackReport(model))
            XCTAssertEqual(h.events("ready").count, 1)
            XCTAssertEqual(h.channel.projectFileCount(), 0)
            h.go()
            h.go()
            XCTAssertEqual(h.channel.projectFileCount(), 1)
            let command = try XCTUnwrap(h.channel.publishedObjects()
                .compactMap { $0["print"] as? [String: Any] }.first { $0["command"] as? String == "project_file" })
            XCTAssertEqual(command["ams_mapping"] as? [Int], [model.trayBase + rackSlot(model), -1])
            XCTAssertEqual(command["ams_mapping2"] as? [[String: Int]],
                           [["ams_id": rackAMS(model), "slot_id": rackSlot(model)], ["ams_id": 255, "slot_id": 255]])
            XCTAssertNil(command["rack_review"])
            XCTAssertNil(command["nozzle_mapping"])
            h.reply(["result": "success"], sequence: try XCTUnwrap(h.lastProjectFileSequence))
            h.report(["msg": 1, "gcode_state": "RUNNING", "gcode_file": Fixture.printerFile])
            XCTAssertEqual(h.events("result").last?["outcome"] as? String, "sent")
            XCTAssertEqual(h.events("watch").last?["state"] as? String, "printing")
        }
    }

    func testRackReviewBrokenOrIncompleteFeedStopsBeforeUpload() throws {
        for model in [RackPrintModel.h3c, .p3c] {
            let h = try Harness()
            h.command(h.startCommand(project: rackProject(model)))
            h.subscribe()
            // H3C is occupied by another feed. P3C reports a spool but the
            // hotend engagement sensor has not confirmed it.
            h.idleReport(rackReport(model, usable: false))
            XCTAssertTrue(h.uploader.requests.isEmpty)
            XCTAssertEqual(h.events("not_sent").last?["code"] as? String, "rack_review_changed")
        }
        let h = try Harness()
        h.command(h.startCommand(project: rackProject(.p3c)))
        h.subscribe()
        var incomplete = rackReport(.p3c)
        incomplete.removeValue(forKey: "device")
        h.idleReport(incomplete)
        XCTAssertTrue(h.uploader.requests.isEmpty)
        XCTAssertEqual(h.events("not_sent").last?["code"] as? String, "rack_review_changed")
    }

    func testRackReviewCannotReuseReportAfterChangedInventoryOrExpiry() throws {
        for reason in ["inventory", "model", "stale"] {
            let h = try Harness()
            h.command(h.startCommand(project: rackProject(.p3c)))
            h.subscribe()
            h.idleReport(rackReport(.p3c))
            h.uploader.finish(.success(Fixture.printerFile))
            h.idleReport(rackReport(.p3c))
            XCTAssertEqual(h.events("ready").count, 1)
            if reason == "inventory" {
                h.report(["msg": 1, "ams": ["tray_exist_bits": "0"]])
            } else if reason == "model" {
                h.report(["msg": 1, "printer_type": "N10"])
                h.idleReport(rackReport(.p3c))
            } else {
                h.advance(5.1)
                h.report(["msg": 1, "gcode_state": "IDLE"])
            }
            h.go()
            h.go()
            XCTAssertEqual(h.channel.projectFileCount(), 0)
            XCTAssertEqual(h.events("not_sent").last?["code"] as? String, "rack_review_changed")
        }
    }

    func testRackReviewCannotUseAnotherSerialOrDefaultRequest() throws {
        let wrongSerial = try Harness()
        wrongSerial.command(wrongSerial.startCommand(project: rackProject(.h3c, serial: String(repeating: "a", count: 64))))
        XCTAssertTrue(wrongSerial.channels.isEmpty)
        XCTAssertEqual(wrongSerial.events("not_sent").last?["code"] as? String, "rack_review_changed")
        let h = try Harness()
        h.command(h.startCommand())
        h.subscribe()
        h.idleReport(rackReport(.h3c))
        XCTAssertTrue(h.uploader.requests.isEmpty)
        XCTAssertEqual(h.events("not_sent").last?["code"] as? String, "rack_review_required")
    }

    private func rackAMS(_ model: RackPrintModel) -> Int { model == .h3c ? 32 : 33 }
    private func rackSlot(_ model: RackPrintModel) -> Int { model == .h3c ? 6 : 4 }
    private func rackColor(_ model: RackPrintModel) -> String { model == .h3c ? "F7D959FF" : "BB3D43FF" }

    private func rackProject(_ model: RackPrintModel, serial: String? = nil) -> [String: Any] {
        let sha = SHA256.hash(data: Data(Fixture.serial.utf8)).map { String(format: "%02x", $0) }.joined()
        var project = Harness.defaultProject
        project["rack_review"] = [
            "printer_model": model.rawValue, "printer_serial_sha256": serial ?? sha,
            "feeds": [["ams_id": rackAMS(model), "slot_id": rackSlot(model), "material": "PLA",
                       "color": "#" + rackColor(model), "filament_id": "GFA00", "preset_id": "",
                       "nozzle_diameter_um": 400, "nozzle_flow": 0]]
        ]
        project["mapping"] = [
            "ams_mapping": [model.trayBase + rackSlot(model), -1],
            "ams_mapping2": [["ams_id": rackAMS(model), "slot_id": rackSlot(model)], ["ams_id": 255, "slot_id": 255]]
        ]
        return project
    }

    /// Synthetic status with the published captures' mounted tool addresses,
    /// unit IDs and snow packing. The trimmed captures lack the complete
    /// idle and holder reports, which the project start must still require.
    private func rackReport(_ model: RackPrintModel, usable: Bool = true) -> [String: Any] {
        let slot = rackSlot(model), ams = rackAMS(model)
        let state = model == .h3c ? 168 : usable ? 128 : 0
        let snow = (ams << 8) | (usable ? slot : slot - 1)
        return [
            "printer_type": model == .h3c ? "N10" : "N11-V2",
            "device": [
                "holder": ["stat": 0, "info2": model.holderTypeBits | (1 << (5 + slot))],
                "extruder": ["state": 1, "info": [["id": 0]]],
                "nozzle": ["exist": 1, "hc": 1 << slot, "state": 0,
                           "info": [["id": 0, "addr_id": slot, "diameter": 0.4, "type": "HS01", "stat": state, "snow": snow]]]
            ],
            "ams": [
                "ams_exist_bits": String(1 << model.amsPresenceBit, radix: 16),
                "tray_exist_bits": String(1 << (model.trayBase + slot), radix: 16),
                "ams": [["id": String(ams), "info": model == .h3c ? "240842026" : "140001007",
                         "tray": [["id": String(slot), "tray_type": "PLA", "tray_info_idx": "GFA00", "tray_color": rackColor(model)]]]]
            ]
        ]
    }

    private func h2cProject(alias: Bool = false) throws -> [String: Any] {
        let wire = alias ? 18 : 16
        var project = Harness.defaultProject
        let serial = SHA256.hash(data: Data(Fixture.serial.utf8)).map { String(format: "%02x", $0) }.joined()
        let review = StudioFeedReview(schema_version: 2, printer_serial_sha256: serial, printer_type: nil,
            subscription_id: UUID().uuidString.lowercased(), artifact_sha256: String(repeating: "a", count: 64),
            plate_index: 2, feeds: [.init(index: 0, ams_id: 0, slot_id: 3, physical: 0, material: "PLA", color: "#ABCDEF12")],
            tools: [.init(id: wire, diameter_um: 400, nozzle_type: "HS01", actual_id: alias ? 0 : wire)],
            nozzle_mapping: [wire], product_name: "Bambu Lab H2C")
        project["mapping"] = ["ams_mapping": [3], "ams_mapping2": [["ams_id": 0, "slot_id": 3]],
                              "nozzle_mapping": [wire]] as [String: Any]
        project["feed_review"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(review))
        return project
    }

    private func h2cReport(_ fault: String = "", holder: [String: Any]? = nil) -> [String: Any] {
        let tray = ["id": "3", "tray_type": fault == "material" ? "PETG" : "PLA",
                    "tray_color": fault == "color" ? "000000FF" : "ABCDEF12"]
        let ams: [String: Any] = ["ams_exist_bits": "1", "tray_exist_bits": fault == "removed" ? "0" : "8",
                                  "ams": [["id": "0", "info": fault == "left" ? "103" : "003", "tray": [tray]]]]
        let extruder: [String: Any] = ["state": 2, "info": [["id": 0], ["id": fault == "ids" ? 0 : 1]]]
        let nozzle: [String: Any] = ["id": 16, "type": fault == "flow" ? "HH01" : "HS01", "diameter": fault == "size" ? 0.6 : 0.4,
                                     "stat": fault == "unusable" ? 1 : 0]
        var device: [String: Any] = ["extruder": extruder, "nozzle": ["info": fault == "duplicate" ? [nozzle, nozzle] : [nozzle]]]
        device["holder"] = holder
        var report: [String: Any] = ["fun": fault == "fun" ? "0" : "1000000000000000", "ams": ams, "device": device]
        if fault == "code" { report["printer_type"] = "O1C2" }
        if fault == "firmware" { report["upgrade_state"] = ["consistency_request": true] }
        if fault == "running" { report["gcode_state"] = "RUNNING" }
        return report
    }

    private func h2cVersionReply(_ h: Harness, fault: String = "") throws {
        let sequence = try a1VersionSequence(h)
        let ota = ["name": "ota", "product_name": fault == "wrong" ? "Bambu Lab H2D" : "Bambu Lab H2C"]
        let info: [String: Any] = ["command": "get_version", "sequence_id": fault == "sequence" ? "0" : sequence,
                                   "result": fault == "failure" ? "fail" : "success",
                                   "module": fault == "ambiguous" ? [ota, ota] : [ota]]
        h.channel.deliver(Harness.publish(["info": info]))
    }

    func testProductOnlyH2CRequiresCorrelatedVersionThenFullA4BeforeAndAfterUpload() throws {
        let legacy: [String: Any] = ["stat": 0, "pos": 1, "info": 1]
        let holders: [String: [String: Any]] = ["legacy": legacy, "uncalibrated": ["info": 0],
            "ab": ["stat": 0, "info2": 129], "decimal": ["stat": "0", "info2": "129"]]
        let changed: [String: [String: Any]] = [
            "empty": [:], "bool": ["info": true], "string": ["info": "1"], "range": ["info": 2],
            "null": ["info": 1, "info2": NSNull()], "malformed": ["info": 1, "info2": false],
            "blank": ["info": 1, "info2": ""], "signed": ["info": 1, "info2": "+1"],
            "unknown": ["info": 1, "info2": 30], "h3c": ["info": 1, "info2": 131],
            "p3c": ["info": 1, "info2": 133], "busy": ["info": 1, "stat": 1]]
        let faults = ["", "wrong", "ambiguous", "sequence", "failure", "left", "material", "color", "removed",
                      "size", "unusable", "ids", "duplicate", "fun", "code", "expired", "delta", "otherProduct",
                      "flow", "firmware", "running", "holderDelta"]
        for fault in faults + holders.keys.sorted() + changed.keys.sorted() {
            let holder = fault.isEmpty ? nil : holders[fault] ?? legacy
            let accepted = fault.isEmpty || holders[fault] != nil
            let h = try Harness()
            h.command(h.startCommand(project: try h2cProject()))
            h.subscribe()
            h.idleReport(h2cReport(holder: holder))
            try h2cVersionReply(h)
            XCTAssertTrue(h.uploader.requests.isEmpty)
            h.idleReport(h2cReport(holder: holder))
            XCTAssertEqual(h.uploader.requests.count, 1)
            h.uploader.finish(.success(Fixture.printerFile))
            let first = try a1VersionSequence(h)
            try h2cVersionReply(h, fault: fault)
            if fault == "expired" { h.advance(5.1) }
            h.idleReport(h2cReport(fault, holder: changed[fault] ?? holder))
            if fault == "delta" { h.report(["msg": 1, "fun": "0"]) }
            if fault == "holderDelta" { h.report(["msg": 1, "device": ["holder": ["stat": 1]]]) }
            if fault == "otherProduct" { try h2cVersionReply(h, fault: "wrong") }
            if !h.events("ready").isEmpty {
                XCTAssertTrue(accepted || ["delta", "holderDelta", "otherProduct"].contains(fault), fault)
                h.go()
                h.go()
            }
            XCTAssertEqual(h.channel.projectFileCount(), accepted ? 1 : 0, fault)
            if accepted {
                let requests = h.channel.publishedObjects().compactMap { $0["info"] as? [String: Any] }
                XCTAssertEqual(requests.count, 2)
                XCTAssertNotEqual(requests.first?["sequence_id"] as? String, first)
                let sent = try XCTUnwrap(h.channel.publishedObjects().compactMap { $0["print"] as? [String: Any] }.first)
                XCTAssertEqual(sent["ams_mapping"] as? [Int], [3])
                XCTAssertEqual(sent["nozzle_mapping"] as? [Int], [16])
                XCTAssertNil(sent["feed_review"])
                XCTAssertNil(sent["printer_type"])
            }
        }
    }

    func testReplacementAliasUsesActualRightToolAndRejectsCollisionOrChange() throws {
        for fault in ["", "collision", "target", "firmware"] {
            let h = try Harness()
            h.command(h.startCommand(project: try h2cProject(alias: true)))
            h.subscribe()
            for after in [false, true] {
                try h2cVersionReply(h)
                var report = h2cReport()
                var device = try XCTUnwrap(report["device"] as? [String: Any])
                let tool: [String: Any] = ["id": 0, "type": "HS01", "diameter": 0.4, "stat": 0]
                var nozzles = [tool]
                if after && fault == "collision" { nozzles.append(tool.merging(["id": 18]) { _, new in new }) }
                device["nozzle"] = ["tar_id": after && fault == "target" ? 17 : 18, "info": nozzles] as [String: Any]
                report["device"] = device
                h.idleReport(report)
                if !after {
                    XCTAssertEqual(h.uploader.requests.count, 1)
                    h.uploader.finish(.success(Fixture.printerFile))
                }
            }
            if fault == "firmware" { h.report(["msg": 1, "upgrade_state": ["consistency_request": true]]) }
            h.go()
            XCTAssertEqual(h.channel.projectFileCount(), fault.isEmpty ? 1 : 0, fault)
        }
    }

    func testRawH2CLegacyAndEnhancedReviewRejectSameDiameterFlowSwap() throws {
        for legacy in [true, false] {
            let h = try Harness()
            var project = try h2cProject()
            var review = try XCTUnwrap(project["feed_review"] as? [String: Any])
            review.removeValue(forKey: "product_name")
            review["schema_version"] = 1
            review["printer_type"] = "O1C2"
            if legacy { review["tools"] = [["id": 16, "diameter_um": 400]] }
            project["feed_review"] = review
            h.command(h.startCommand(project: project))
            h.subscribe()
            h.idleReport(h2cReport("code"))
            XCTAssertEqual(h.uploader.requests.count, 1)
            h.uploader.finish(.success(Fixture.printerFile))
            var changed = h2cReport("flow")
            changed["printer_type"] = "O1C2"
            h.idleReport(changed)
            h.go()
            XCTAssertEqual(h.channel.projectFileCount(), 0)
            XCTAssertEqual(h.events("not_sent").last?["code"] as? String, "feed_review_changed")
        }
    }

    func testProductReviewRejectsExplicitNullMixedAndDowngradeBeforeUpload() throws {
        for (key, value) in [("printer_type", NSNull() as Any), ("printer_type", "O1C2"),
                             ("product_name", "Bambu Lab H2D"), ("schema_version", 1)] {
            let h = try Harness()
            var project = try h2cProject()
            var review = try XCTUnwrap(project["feed_review"] as? [String: Any])
            review[key] = value
            project["feed_review"] = review
            h.command(h.startCommand(project: project))
            XCTAssertEqual(h.events("not_sent").last?["code"] as? String, "invalid_request")
            XCTAssertTrue(h.uploader.requests.isEmpty)
            XCTAssertTrue(h.channels.isEmpty)
        }
    }

    func testOrdinaryReviewIsBoundToActualFeedAndToolThroughGo() throws {
        for (unit, change) in [(0, ""), (254, ""), (255, ""), (0, "removed"), (0, "material"),
                               (0, "diameter"), (0, "delta"), (254, "wrong"), (255, "blank")] {
            let h = try Harness()
            var project = Harness.defaultProject
            let serial = SHA256.hash(data: Data(Fixture.serial.utf8)).map { String(format: "%02x", $0) }.joined()
            let feed = StudioFeedReview.Feed(index: 0, ams_id: unit, slot_id: 0, physical: 0,
                                             material: "PLA", color: unit == 0 ? "#ABCDEF12" : "")
            let review = StudioFeedReview(schema_version: 1, printer_serial_sha256: serial, printer_type: "N1",
                subscription_id: UUID().uuidString.lowercased(), artifact_sha256: String(repeating: "a", count: 64),
                plate_index: 2, feeds: [feed], tools: [.init(id: 0, diameter_um: 400)], nozzle_mapping: [])
            var options = try XCTUnwrap(project["options"] as? [String: Any])
            options["use_ams"] = unit == 0
            project["options"] = options
            project["mapping"] = ["ams_mapping": [unit == 0 ? 0 : -1],
                                  "ams_mapping2": [["ams_id": unit, "slot_id": 0]]] as [String: Any]
            project["feed_review"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(review))
            func status(_ fault: String) -> [String: Any] {
                let tray = ["id": "0", "tray_type": fault == "material" ? "PETG" : "PLA", "tray_color": "ABCDEF12"]
                let ams: [String: Any] = ["ams_exist_bits": "1", "tray_exist_bits": fault == "removed" ? "0" : "1",
                                         "ams": [["id": "0", "info": "002", "tray": [tray]]]]
                return ["printer_type": "N1", "nozzle_diameter": fault == "diameter" ? "0.6" : "0.4",
                        "vt_tray": ["id": fault == "wrong" ? "255" : String(unit), "tray_type": fault == "blank" ? "" : "PLA"],
                        "ams": ams]
            }
            h.command(h.startCommand(project: project))
            h.subscribe()
            h.idleReport(status(""))
            XCTAssertEqual(h.uploader.requests.count, 1)
            h.uploader.finish(.success(Fixture.printerFile))
            h.idleReport(status(""))
            XCTAssertEqual(h.events("ready").count, 1)
            if change == "delta" { h.report(["msg": 1, "ams": [:] as [String: Any]]) }
            else if !change.isEmpty { h.idleReport(status(change)) }
            h.go()
            h.go()
            XCTAssertEqual(h.channel.projectFileCount(), change.isEmpty ? 1 : 0, "\(unit) \(change)")
        }
    }

    func testReviewedTwoColorPermutationAndCorrectNozzleAcrossNonRackModels() throws {
        for model in ["N1", "N2S", "N9", "C11", "C12", "N7", "BL-P001", "BL-P002", "C13", "N6",
                      "O1S", "O1D", "O1E", "O1C2"] {
            let h = try Harness()
            var project = Harness.defaultProject
            let serial = SHA256.hash(data: Data(Fixture.serial.utf8)).map { String(format: "%02x", $0) }.joined()
            let unit = model == "N9" ? 16 : 0
            let info = model == "N9" ? "005" : (["N1", "N2S"].contains(model) ? "002" : "003")
            let first = StudioFeedReview.Feed(index: 0, ams_id: unit, slot_id: 2, physical: 0, material: "PETG", color: "#ABCDEF12")
            let second = StudioFeedReview.Feed(index: 1, ams_id: unit, slot_id: 0, physical: 0, material: "PLA", color: "#112233FF")
            let review = StudioFeedReview(schema_version: 1, printer_serial_sha256: serial, printer_type: model,
                subscription_id: UUID().uuidString.lowercased(), artifact_sha256: String(repeating: "a", count: 64),
                plate_index: 2, feeds: [first, second], tools: [.init(id: 0, diameter_um: 400)], nozzle_mapping: [])
            let slots = [["ams_id": unit, "slot_id": 2], ["ams_id": unit, "slot_id": 0]]
            project["mapping"] = ["ams_mapping": [unit * 4 + 2, unit * 4], "ams_mapping2": slots] as [String: Any]
            project["feed_review"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(review))
            let trays = [["id": "0", "tray_type": "PLA", "tray_color": "112233FF"],
                         ["id": "2", "tray_type": "PETG", "tray_color": "ABCDEF12"]]
            let ams: [String: Any] = ["ams_exist_bits": unit == 0 ? "1" : "1000", "tray_exist_bits": unit == 0 ? "5" : "5000000",
                                    "ams": [["id": String(unit), "info": info, "tray": trays]]]
            var status: [String: Any] = ["printer_type": model, "nozzle_diameter": "0.4", "ams": ams]
            if ["N6", "O1D", "O1E", "O1C2"].contains(model) {
                status["device"] = ["nozzle": ["info": [["id": 0, "diameter": 0.4, "stat": 0, "type": "HS01"], ["id": 1, "diameter": 0.6, "stat": 0]]]]
            }
            h.command(h.startCommand(project: project))
            h.subscribe()
            h.idleReport(status)
            h.uploader.finish(.success(Fixture.printerFile))
            h.idleReport(status)
            h.go()
            h.go()
            XCTAssertEqual(h.channel.projectFileCount(), 1, model)
            let command = try XCTUnwrap(h.channel.publishedObjects().compactMap { $0["print"] as? [String: Any] }
                .first { $0["command"] as? String == "project_file" })
            XCTAssertEqual(command["ams_mapping2"] as? [[String: Int]], slots)
            XCTAssertNil(command["feed_review"])
            if ["N1", "N2S"].contains(model) {
                h.report(["gcode_state": "RUNNING", "subtask_id": try XCTUnwrap(command["subtask_id"] as? String)])
            } else {
                h.reply(["result": "success"], sequence: try XCTUnwrap(command["sequence_id"] as? String))
                h.report(["gcode_state": "RUNNING", "gcode_file": Fixture.printerFile])
            }
            XCTAssertEqual(h.events("watch").last?["state"] as? String, "printing", model)
        }
    }

    func testA1IdentifiedTerminalStateIsNotRunning() throws {
        for (raw, expected) in [("PAUSE", "attention"), ("FAILED", "attention"), ("FINISH", "completed")] {
            let h = try a1Ready("N1")
            h.go()
            let command = try XCTUnwrap(h.channel.publishedObjects()
                .compactMap { $0["print"] as? [String: Any] }.first { $0["command"] as? String == "project_file" })
            let task = try XCTUnwrap(command["subtask_id"] as? String)
            h.report(["gcode_state": "RUNNING", "subtask_id": "0" + task])
            h.report(["gcode_state": "RUNNING", "subtask_id": true])
            XCTAssertTrue(h.events("watch").isEmpty)
            h.report(["gcode_state": raw, "subtask_id": try XCTUnwrap(Int(task))])
            h.go()
            XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, [expected])
            XCTAssertEqual(h.channel.projectFileCount(), 1)
        }
    }

    func testA1FamilyUsesLocalTaskIDAndConfirmsStartWithoutACommandReply() throws {
        for model in ["N1", "N2S"] {
            let h = try a1Ready(model)
            h.go()
            let command = try XCTUnwrap(h.channel.publishedObjects()
                .compactMap { $0["print"] as? [String: Any] }.first { $0["command"] as? String == "project_file" })
            let taskID = try XCTUnwrap(command["subtask_id"] as? String)
            XCTAssertEqual(command["url"] as? String, "ftp://" + Fixture.printerFile)
            XCTAssertEqual(command["project_id"] as? String, taskID)
            XCTAssertEqual(command["task_id"] as? String, taskID)
            XCTAssertNotEqual(taskID, "0")
            h.report(["gcode_state": "PREPARE", "subtask_id": taskID])
            h.report(["gcode_state": "RUNNING", "subtask_id": "0", "gcode_file": Fixture.printerFile])
            h.report(["gcode_state": "RUNNING"])
            XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["preparing"])
            h.report(["gcode_state": "RUNNING", "subtask_id": taskID])
            h.go()
            XCTAssertEqual(h.events("result").map { $0["outcome"] as? String }, ["sent"])
            XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["preparing", "printing"])
            XCTAssertEqual(h.channel.projectFileCount(), 1)
        }
    }

    func testA1VersionOnlyUsesMatchedVersionOnSameCommandSubscription() throws {
        for (model, projectsOnly) in [("N1", false), ("N1", true), ("N2S", true)] {
            let h = try Harness()
            var project = Harness.defaultProject
            project["a1_version_printer_type"] = model
            h.command(h.startCommand(project: project))
            h.subscribe()
            h.idleReport()
            let first = try a1VersionSequence(h)
            a1VersionReply(h, model: model, sequence: "9900123", projectsOnly: projectsOnly)
            XCTAssertTrue(h.uploader.requests.isEmpty, "Wrong sequence cannot prove a model")
            a1VersionReply(h, model: model, sequence: first, projectsOnly: projectsOnly)
            XCTAssertEqual(h.uploader.requests.count, 1)
            h.uploader.finish(.success(Fixture.printerFile))
            let second = try a1VersionSequence(h)
            XCTAssertNotEqual(first, second)
            a1VersionReply(h, model: model, sequence: second, projectsOnly: projectsOnly)
            XCTAssertTrue(h.events("ready").isEmpty, "Need a new idle report on the same subscription")
            h.idleReport()
            XCTAssertEqual(h.events("ready").count, 1)
            h.go()
            let command = try XCTUnwrap(h.channel.publishedObjects()
                .compactMap { $0["print"] as? [String: Any] }.first { $0["command"] as? String == "project_file" })
            XCTAssertEqual(command["url"] as? String, "ftp://" + Fixture.printerFile)
            XCTAssertNil(command["a1_version_printer_type"])
            let taskID = try XCTUnwrap(command["subtask_id"] as? String)
            h.report(["msg": 1, "gcode_state": "RUNNING", "subtask_id": taskID])
            h.go()
            XCTAssertEqual(h.channel.projectFileCount(), 1)
            XCTAssertEqual(h.events("result").last?["outcome"] as? String, "sent")
        }
    }

    func testA1VersionOnlyRejectsDifferentBoardOrExplicitModel() throws {
        for variant in ["board", "model"] {
            let h = try Harness()
            var project = Harness.defaultProject
            project["a1_version_printer_type"] = "N1"
            h.command(h.startCommand(project: project))
            h.subscribe()
            a1VersionReply(h, model: "N1", sequence: try a1VersionSequence(h), board: variant == "board" ? "AP04" : "AP05")
            h.idleReport(variant == "model" ? ["printer_type": "N2S"] : [:])
            XCTAssertTrue(h.uploader.requests.isEmpty)
            XCTAssertEqual(h.events("not_sent").last?["code"] as? String, "printer_identity_unavailable")
        }
    }

    func testA1VersionOnlyRejectsUncorroboratedMiniProjects() throws {
        let ota = ["name": "ota", "project_name": "N1"]
        let board = ["name": "esp32", "hw_ver": "AP05", "project_name": "N1"]
        for modules in [
            [ota, ["name": "esp32", "hw_ver": "AP05"]],
            [["name": "ota"], board],
            [ota, ["name": "esp32", "hw_ver": "AP05", "project_name": "N2S"]],
            [ota, ["name": "esp32", "hw_ver": "AP04", "project_name": "N1"]],
            [ota, ["name": "esp32", "hw_ver": "AP05", "project_name": "N1", "product_name": "Bambu Lab A1"]],
            [["name": "ota", "project_name": "N1", "product_name": "Bambu Lab A1"], board],
            [ota, ota, board], [ota, board, board]
        ] {
            let h = try Harness()
            var project = Harness.defaultProject
            project["a1_version_printer_type"] = "N1"
            h.command(h.startCommand(project: project))
            h.subscribe()
            let sequence = try a1VersionSequence(h)
            h.channel.deliver(Harness.publish(["info": ["command": "get_version", "sequence_id": sequence,
                "result": "success", "module": modules]]))
            h.idleReport()
            XCTAssertTrue(h.uploader.requests.isEmpty)
            XCTAssertEqual(h.events("not_sent").last?["code"] as? String, "printer_identity_unavailable")
        }
    }

    private func a1VersionSequence(_ h: Harness) throws -> String {
        try XCTUnwrap(h.channel.publishedObjects().compactMap { $0["info"] as? [String: Any] }
            .last(where: { $0["command"] as? String == "get_version" })?["sequence_id"] as? String)
    }

    private func a1VersionReply(_ h: Harness, model: String, sequence: String, board: String = "AP05", projectsOnly: Bool = false) {
        let ota = model == "N1" && !projectsOnly ? ["name": "ota", "product_name": "Bambu Lab A1 mini"] : ["name": "ota", "project_name": model]
        h.channel.deliver(Harness.publish(["info": ["command": "get_version", "sequence_id": sequence, "result": "success",
            "module": [ota, ["name": "esp32", "hw_ver": board, "project_name": model]]]]))
    }

    func testA1FamilyIgnoresAnotherTaskAndLeavesMissingConfirmationUnknown() throws {
        let h = try a1Ready("N1")
        h.go()
        let command = try XCTUnwrap(h.channel.publishedObjects()
            .compactMap { $0["print"] as? [String: Any] }.first { $0["command"] as? String == "project_file" })
        let taskID = try XCTUnwrap(command["subtask_id"] as? String)
        h.report(["gcode_state": "RUNNING", "subtask_id": taskID, "result": "success"])
        h.report(["gcode_state": "RUNNING", "subtask_id": taskID, "msg": 2])
        h.report(["gcode_state": "RUNNING", "subtask_id": "0", "gcode_file": Fixture.printerFile])
        h.advance(21)
        h.report(["gcode_state": "RUNNING", "subtask_id": taskID])
        h.go()
        XCTAssertEqual(h.events("result").map { $0["outcome"] as? String }, ["unknown"])
        XCTAssertTrue(h.events("watch").isEmpty)
        XCTAssertEqual(h.channel.projectFileCount(), 1)
    }

    func testA1ReplyDoesNotLetAnotherTaskOrSubscriptionConfirmTheStart() throws {
        let h = try a1Ready("N2S")
        h.go()
        h.reply(["result": "success"], sequence: try XCTUnwrap(h.lastProjectFileSequence))
        h.report(["gcode_state": "RUNNING", "subtask_id": "0", "gcode_file": Fixture.printerFile])
        XCTAssertTrue(h.events("watch").isEmpty)
        h.channel.drop()
        h.advance(11)
        XCTAssertEqual(h.events("result").map { $0["outcome"] as? String }, ["sent"])
        XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["unconfirmed"])
        XCTAssertEqual(h.channels.count, 1, "A new subscription cannot confirm the A1 start")
        XCTAssertEqual(h.channel.projectFileCount(), 1)
    }

    private func a1Ready(_ model: String) throws -> Harness {
        let h = try Harness()
        h.command(h.startCommand())
        h.subscribe()
        h.idleReport(["printer_type": model])
        h.uploader.finish(.success(Fixture.printerFile))
        h.idleReport(["printer_type": model])
        XCTAssertEqual(h.events("ready").count, 1)
        return h
    }

    func testHappyPathPublishesOnceThenWatchesTheStart() throws {
        let h = try Harness()
        h.engine.announce()
        XCTAssertEqual(h.events("started").first?["credential"] as? String, "ok")
        h.command(h.startCommand())
        XCTAssertEqual(h.channels.count, 1)
        XCTAssertTrue(h.channel.started)
        h.subscribe()
        let pushall = { h.channel.publishedObjects().filter { ($0["pushing"] as? [String: Any])?["command"] as? String == "pushall" }.count }
        XCTAssertEqual(pushall(), 1, "Preflight asks for a full report")
        XCTAssertTrue(h.uploader.requests.isEmpty, "No upload before a fresh idle report")
        h.idleReport()
        let upload = try XCTUnwrap(h.uploader.requests.first)
        XCTAssertEqual(upload.chain, Fixture.chain, "Upload is bound to the chain this MQTT session verified")
        XCTAssertEqual(upload.session, h.engine.session?.id)
        XCTAssertEqual(upload.host, "192.168.1.20")
        XCTAssertEqual(upload.serial, Fixture.serial)
        XCTAssertEqual(upload.byteCount, h.artifactBytes.count)
        XCTAssertEqual(upload.sha256, String(repeating: "a", count: 64))
        XCTAssertEqual(upload.artifact.path, h.artifact.path)
        h.uploader.report(1024)
        h.uploader.report(2048) // within 0.5 s: coalesced
        h.now += 1
        h.uploader.report(h.artifactBytes.count)
        XCTAssertEqual(h.events("upload_progress").map { $0["confirmed_bytes"] as? Int }, [1024, 4096])
        h.uploader.finish(.success(Fixture.printerFile))
        XCTAssertEqual(pushall(), 2, "Re-check after the upload asks for a fresh report")
        XCTAssertTrue(h.events("ready").isEmpty)
        h.idleReport()
        let ready = try XCTUnwrap(h.events("ready").first)
        XCTAssertEqual(Set(ready.keys), ["event", "job_id", "token", "printer_file", "report_age_ms"])
        XCTAssertEqual(ready["token"] as? String, Fixture.token)
        XCTAssertEqual(ready["printer_file"] as? String, Fixture.printerFile)
        XCTAssertEqual(ready["report_age_ms"] as? Int, 0)
        XCTAssertEqual(h.channel.projectFileCount(), 0, "Nothing is published before go")

        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
        let sequence = try XCTUnwrap(h.lastProjectFileSequence)
        h.reply(["result": "success", "err_code": 0], sequence: sequence)
        let result = try XCTUnwrap(h.events("result").first)
        XCTAssertEqual(result["outcome"] as? String, "sent")
        XCTAssertEqual(result["err_code"] as? Int, 0)
        h.report(["gcode_state": "PREPARE", "gcode_file": Fixture.printerFile])
        h.report(["gcode_state": "PREPARE"])
        h.report(["gcode_state": "RUNNING"])
        XCTAssertEqual(h.events("watch").map { $0["state"] as? String }, ["preparing", "printing"])
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1, "Published exactly once")
        XCTAssertEqual(h.events.map { $0["event"] as? String },
                       ["started", "upload_progress", "upload_progress", "ready", "result", "watch", "watch"])
    }

    func testBrokerPubackIsNotPrinterAcceptanceAndNeverTriggersRetry() throws {
        let h = try Harness()
        h.runToReady(); h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
        h.channel.deliver(Data([0x40, 0x02, 0x00, 0x07]))
        XCTAssertTrue(h.events("result").isEmpty)
        XCTAssertTrue(h.events("watch").isEmpty)
        XCTAssertTrue(h.engine.session?.isSubscribed == true)
        h.now += 21; h.engine.tick()
        XCTAssertEqual(h.events("result").last?["outcome"] as? String, "unknown")
        XCTAssertEqual(h.channel.projectFileCount(), 1)
    }

    func testWrongTokenEndsTheJobWithoutPublishing() throws {
        let h = try Harness()
        h.runToReady()
        h.go(token: String(repeating: "cd", count: 32))
        XCTAssertEqual(h.lastEvent?["event"] as? String, "not_sent")
        XCTAssertEqual(h.lastEvent?["stage"] as? String, "command")
        XCTAssertEqual(h.lastEvent?["code"] as? String, "go_rejected")
        let count = h.lines.count
        h.go() // the right token afterwards is still refused: one attempt only
        XCTAssertEqual(h.channel.projectFileCount(), 0)
        XCTAssertEqual(h.lines.count, count)
    }

    func testLateTokenNeverPublishes() throws {
        let h = try Harness()
        h.runToReady()
        h.advance(10.5)
        XCTAssertEqual(h.lastEvent?["code"] as? String, "go_expired")
        XCTAssertEqual(h.lastEvent?["stage"] as? String, "command")
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 0)

        let late = try Harness()
        late.runToReady()
        late.now += 10.5 // before any tick noticed the deadline
        late.go()
        XCTAssertEqual(late.lastEvent?["code"] as? String, "go_expired")
        XCTAssertEqual(late.channel.projectFileCount(), 0)
    }

    func testDuplicateTokenPublishesOnce() throws {
        let h = try Harness()
        h.runToReady()
        h.go()
        let count = h.lines.count
        h.go()
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
        XCTAssertEqual(h.lines.count, count, "A repeated go produces no event")
        let sequence = try XCTUnwrap(h.lastProjectFileSequence)
        h.reply(["result": "success", "err_code": 0], sequence: sequence)
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
    }

    func testGoForAnotherJobOrBeforeReadyIsIgnored() throws {
        let h = try Harness()
        h.command(h.startCommand())
        h.subscribe()
        h.idleReport()
        h.go() // during the upload
        XCTAssertEqual(h.channel.projectFileCount(), 0)
        XCTAssertTrue(h.lines.isEmpty)
        h.uploader.finish(.success(Fixture.printerFile))
        h.idleReport()
        h.go(jobID: Fixture.otherJobID)
        XCTAssertEqual(h.channel.projectFileCount(), 0)
        h.go()
        XCTAssertEqual(h.channel.projectFileCount(), 1)
    }

    func testRecheckRefusesWhenThePrinterBecameBusy() throws {
        let h = try Harness()
        h.runToReady()
        h.report(["gcode_state": "RUNNING"])
        h.go()
        XCTAssertEqual(h.lastEvent?["event"] as? String, "not_sent")
        XCTAssertEqual(h.lastEvent?["code"] as? String, "printer_busy")
        XCTAssertEqual(h.lastEvent?["stage"] as? String, "command")
        XCTAssertEqual(h.channel.projectFileCount(), 0)
    }

    func testRecheckRefusesAStaleReport() throws {
        let h = try Harness()
        h.runToReady()
        h.now += 6 // inside the 10 s go window, outside the 5 s freshness
        h.go()
        XCTAssertEqual(h.lastEvent?["code"] as? String, "printer_status_stale")
        XCTAssertEqual(h.channel.projectFileCount(), 0)

        let fresh = try Harness()
        fresh.runToReady()
        fresh.now += 4.9
        fresh.go()
        XCTAssertEqual(fresh.channel.projectFileCount(), 1)
    }

    func testRecheckRefusesAnotherSession() throws {
        let h = try Harness()
        h.runToReady()
        h.channel.drop()
        XCTAssertEqual(h.lastEvent?["code"] as? String, "session_changed")
        XCTAssertEqual(h.lastEvent?["stage"] as? String, "command")
        h.go()
        XCTAssertEqual(h.channels.count, 1, "No reconnect is made to publish")
        XCTAssertEqual(h.channels.flatMap { $0.publishedObjects() }.filter {
            ($0["print"] as? [String: Any])?["command"] as? String == "project_file" }.count, 0)
    }

    func testSessionLostDuringUploadFailsAfterTheUpload() throws {
        let h = try Harness()
        h.command(h.startCommand())
        h.subscribe()
        h.idleReport()
        h.channel.drop()
        XCTAssertTrue(h.lines.isEmpty, "The upload is left to finish; no partial cancel")
        h.uploader.finish(.success(Fixture.printerFile))
        XCTAssertEqual(h.lastEvent?["code"] as? String, "session_changed")
        XCTAssertEqual(h.lastEvent?["stage"] as? String, "command")
        XCTAssertTrue(h.events("ready").isEmpty)
    }

    func testPostUploadBusyOrSilentPrinterGetsNoReady() throws {
        let busy = try Harness()
        busy.command(busy.startCommand())
        busy.subscribe()
        busy.idleReport()
        busy.uploader.finish(.success(Fixture.printerFile))
        busy.report(["gcode_state": "PREPARE"])
        XCTAssertEqual(busy.lastEvent?["code"] as? String, "printer_busy")
        XCTAssertTrue(busy.events("ready").isEmpty)

        let silent = try Harness()
        silent.command(silent.startCommand())
        silent.subscribe()
        silent.idleReport()
        silent.uploader.finish(.success(Fixture.printerFile))
        silent.advance(10)
        XCTAssertEqual(silent.lastEvent?["code"] as? String, "printer_status_stale")
        XCTAssertEqual(silent.lastEvent?["stage"] as? String, "command")
        XCTAssertTrue(silent.events("ready").isEmpty)
    }

    func testTokenFailureEndsWithoutReady() throws {
        let h = try Harness()
        h.tokens = []
        h.runToReady()
        XCTAssertTrue(h.events("ready").isEmpty)
        XCTAssertEqual(h.lastEvent?["code"] as? String, "token_unavailable")
    }

    func testTokenComparison() {
        XCTAssertTrue(PrintLinkEngine.equal(Fixture.token, Fixture.token))
        XCTAssertFalse(PrintLinkEngine.equal(Fixture.token, String(Fixture.token.dropLast()) + "c"))
        XCTAssertFalse(PrintLinkEngine.equal(Fixture.token, String(Fixture.token.dropLast())))
        let random = try? XCTUnwrap(PrintLinkEngine.randomToken())
        XCTAssertEqual(random?.count, 64)
        XCTAssertNotEqual(PrintLinkEngine.randomToken(), PrintLinkEngine.randomToken())
    }
}
