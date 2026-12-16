import CryptoKit
import Foundation
import XCTest
@testable import Studio

/// Printing through the Mac (spec §5 and the iPad tests in §6): the job
/// record's route and states, the record written before the PUT and before
/// the POST, a lost POST answer settled only by GET and an owner-confirmed
/// void, the shared print gate, and the /v1/status.lan_print and
/// /v1/lan-prints wire shapes. Synthetic transports only: no network, no
/// controller and no printer.
@MainActor final class StudioRemotePrintTests: XCTestCase {

    private func motionBlockerJSON(code: String = "printer_action_unresolved") -> String {
        """
        {"code":"\(code)","motion_review":{"job_id":"11111111-1111-4111-8111-111111111111","kind":"home",
        "created_at":"2026-10-16T18:02:07.593770Z","printer_serial_sha256":"\(printerSHA)",
        "record_sha256":"\(String(repeating: "b", count: 64))","binding_sha256":"\(String(repeating: "c", count: 64))"}}
        """
    }
    private func admissionStatus(_ blocker: String) throws -> StudioControllerLanPrintStatus {
        try XCTUnwrap(try status("""
            {"enabled":true,"helper":"ready","blocking_job_id":null,"active":null,
            "printer_serial_sha256":"\(printerSHA)","admission_blocker":\(blocker)}
            """).lan_print)
    }

    func testLegacyAndNullAdmissionRemainCompatibleWhileMalformedBlockersFailClosed() throws {
        XCTAssertFalse(try admissionStatus("null").blocks)
        let valid = motionBlockerJSON()
        let malformed = ["42", "true", "[]", "{}", "{\"code\":7}", "{\"code\":\"\"}",
            valid.replacingOccurrences(of: "\"home\"", with: "\"print\""),
            valid.replacingOccurrences(of: "2026-10-16T18:02:07.593770Z", with: "yesterday"),
            valid.replacingOccurrences(of: String(repeating: "b", count: 64), with: "bad-digest"),
            valid.replacingOccurrences(of: "11111111-1111-4111-8111-111111111111", with: "not-a-uuid")]
        for value in malformed {
            let lan = try admissionStatus(value), link = FakeMacLink(lan: try admissionStatus(value))
            XCTAssertTrue(lan.blocks, value)
            XCTAssertNil(lan.admission_blocker?.review, value)
            XCTAssertFalse(link.remotePrintReadiness.isReady, value)
            XCTAssertNil(link.remoteMotionReviewForPrinter(printerSHA), value)
        }
        let unknown = try admissionStatus(motionBlockerJSON(code: "future_blocker"))
        XCTAssertTrue(unknown.blocks)
        XCTAssertNil(unknown.admission_blocker?.review, "Unknown codes never acquire a resolution action")
    }

    func testMovementReviewNeedsFreshMatchingPrinterAndPreservesConnectionWhileBlockingBothRoutes() throws {
        let lan = try admissionStatus(motionBlockerJSON()), link = FakeMacLink(lan: lan)
        XCTAssertNotNil(link.remotePrintAPI, "Admission trouble is distinct from a disconnected Mac")
        XCTAssertTrue(link.remotePrintStatusIsFresh)
        XCTAssertFalse(link.remotePrintReadiness.isReady)
        XCTAssertTrue(link.remotePrintReadiness.reason?.contains("Home") == true)
        let context = try XCTUnwrap(link.remoteMotionReviewForPrinter(printerSHA))
        XCTAssertEqual(context.controllerID, link.controllerID)
        XCTAssertEqual(context.sessionID, link.sessionID)
        XCTAssertNil(link.remoteMotionReviewForPrinter(String(repeating: "d", count: 64)))
        XCTAssertNil(link.remoteMotionReviewForPrinter(nil))
        for local in [true, false] {
            let gate = StudioPrintRouteGate(canSendLocal: local, mac: link.remotePrintReadiness,
                ledgerBlocking: false, watching: false, controllerAttemptUnresolved: false,
                macPrintBlocks: lan.blocks, bridgePrintBlocks: false, packageBytes: 1)
            XCTAssertFalse(gate.allowsPrint, "The visible historical blocker gates the direct path too")
        }
        link.remotePrintStatusIsFresh = false
        XCTAssertNil(link.remoteMotionReviewForPrinter(printerSHA))
        link.remotePrintStatusIsFresh = true; link.connected = false
        XCTAssertNil(link.remoteMotionReviewForPrinter(printerSHA))
        XCTAssertEqual(StudioRemotePrintText.printerStatus(connected: true, needsAttention: true, printerIdle: true), "Needs attention")
        XCTAssertEqual(StudioRemotePrintText.printerStatus(connected: true, needsAttention: false, printerIdle: true), "Idle")
        XCTAssertEqual(StudioRemotePrintText.printerStatus(connected: false, needsAttention: false, printerIdle: true), "Not connected")
    }

    func testHistoricalMotionBlocksBeforeMacUploadAndIfItAppearsDuringUpload() async throws {
        let (root, folder, package) = try fixture(); defer { cleanUp(root, folder) }
        let blocked = FakeMacLink(lan: try admissionStatus(motionBlockerJSON()))
        let printer = StudioLANPrinter(storageRoot: root)
        do { try await printer.startViaMac(request(package), link: blocked); XCTFail("Must refuse before upload") } catch {}
        XCTAssertEqual(blocked.fake.uploads + blocked.fake.submits, 0)
        XCTAssertTrue(printer.jobs.isEmpty)
        let link = FakeMacLink(), blockedStatus = try admissionStatus(motionBlockerJSON())
        link.fake.onUpload = { _, _, _, _ in
            link.remotePrintStatus = .init(api_version: 1, controller_id: link.controllerID, session_id: link.sessionID,
                worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: [:], printer: nil, lan_print: blockedStatus)
        }
        try await printer.startViaMac(request(package), link: link)
        XCTAssertEqual(link.fake.uploads, 1)
        XCTAssertEqual(link.fake.submits, 0)
        XCTAssertEqual(printer.jobs.last?.state, .failed)
    }

    func testExactProjectPrinterCanStartThroughCompanionWithoutHardwareQualification() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        for (model, code) in StudioPrinterAcceptanceCases.catalog where StudioRackPrinter(code: code) == nil {
            let printer = StudioLANPrinter(storageRoot: root.appendingPathComponent(code))
            let link = FakeMacLink()
            link.proofModel = code
            link.fake.onSubmit = { submission in
                StudioLanPrintReceipt(job: self.macJob(submission.jobID, "printing"), created: true)
            }
            var reviewed = request(package)
            reviewed.printerModel = model == "Bambu Lab A1" ? "Bambu Lab A1 mini" : "Bambu Lab A1"
            do {
                try await printer.startViaMac(reviewed, link: link)
                XCTFail("Mismatched Companion start: " + code)
            } catch StudioLANPrintError.otherLedger(let message) {
                XCTAssertTrue(message.contains("Choose it in Prepare"))
            }
            XCTAssertEqual(link.fake.uploads, 0, code)
            XCTAssertEqual(link.fake.submits, 0, code)
            reviewed.printerModel = model
            try await printer.startViaMac(reviewed, link: link)
            XCTAssertEqual(link.fake.uploads, 1, code)
            XCTAssertEqual(link.fake.submits, 1, code)
            XCTAssertEqual(printer.jobs.last?.state, .printing, code)
            print("SIM_START \(code) companion accepted oneSubmit")
        }
    }

    func testRackReviewIsRequiredAndBoundToTheSelectedCompanionForBothModels() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        for rack in StudioRackPrinter.allCases {
            let station = rack == .h3c ? 32 : 33
            let binding = StudioH2CObservationBinding(deviceKey: printerSHA, transportSessionID: UUID(),
                                                       selectionGeneration: 1, connectionGeneration: 1)
            let spool = StudioPrinterSyncSlot(amsID: station, trayID: 2, physicalExtruderID: 0,
                filamentID: "GFA00", presetID: "", material: "PLA", color: "#EBEBEB",
                logicalExtruderID: 1, legacyTrayID: rack.trayBase + 2)
            let mapping = [["ams_id": station, "slot_id": 2]]
            let review = StudioRackPrintReview(printer: rack, binding: binding, archiveSHA256: package.archiveSHA256,
                plate: 1, feeds: [.init(spool: spool, nozzleDiameter: 0.4, nozzleFlow: 0)], v0: [rack.trayBase + 2], v1: mapping)
            let reviewed = StudioLANPrinter.Request(package: package, taskName: "Benchy", plateIndex: 1,
                amsMapping: review.v0, amsMapping2: mapping, nozzleMapping: nil, useAMS: true, bedLeveling: 0,
                flowCalibration: 0, nozzleOffsetCalibration: 0, timelapse: false,
                printerSerialSHA256: printerSHA, printerModel: rack.model, rackPrintReview: review)
            let link = FakeMacLink()
            link.proofModel = rack == .h3c ? "N10" : "N11"
            let printer = StudioLANPrinter(storageRoot: root.appendingPathComponent(rack.name))
            do {
                try await printer.startViaMac(reviewed, link: link)
                XCTFail("A Companion without rack verification accepted a rack job")
            } catch StudioLANPrintError.otherLedger {}
            XCTAssertEqual(link.fake.uploads, 0)
            link.verifiedRack = rack
            var withoutReview = reviewed
            withoutReview.rackPrintReview = nil
            do {
                try await printer.startViaMac(withoutReview, link: link)
                XCTFail("An unreviewed rack job started")
            } catch StudioLANCommandError.identityMonitoring {}
            XCTAssertEqual(link.fake.uploads, 0)

            link.fake.onSubmit = { submission in
                let body = try submission.body()
                let wire = try XCTUnwrap(body["rack_review"] as? [String: Any])
                let feeds = try XCTUnwrap(wire["feeds"] as? [[String: Any]])
                XCTAssertEqual(wire["printer_model"] as? String, rack.model)
                XCTAssertEqual(wire["printer_serial_sha256"] as? String, printerSHA)
                XCTAssertEqual(feeds.first?["ams_id"] as? Int, station)
                XCTAssertEqual(feeds.first?["nozzle_diameter_um"] as? Int, 400)
                return StudioLanPrintReceipt(job: self.macJob(submission.jobID, "printing"), created: true)
            }
            try await printer.startViaMac(reviewed, link: link)
            XCTAssertEqual(link.fake.uploads, 1)
            XCTAssertEqual(link.fake.submits, 1)
            XCTAssertEqual(printer.jobs.last?.state, .printing)

            link.fake.onUpload = { _, _, _, _ in link.verifiedRack = nil }
            let stale = StudioLANPrinter(storageRoot: root.appendingPathComponent(rack.name + "-changed"))
            try await stale.startViaMac(reviewed, link: link)
            XCTAssertEqual(link.fake.uploads, 2)
            XCTAssertEqual(link.fake.submits, 1)
            XCTAssertEqual(stale.jobs.last?.state, .failed)
        }
    }

    func testUnknownAndUnsupportedIdentitiesNeverUploadThroughCompanion() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let printer = StudioLANPrinter(storageRoot: root)
        for code in ["N10", "N8", "FUTURE"] {
            let link = FakeMacLink()
            link.proofModel = code
            do {
                try await printer.startViaMac(request(package), link: link)
                XCTFail("Unknown or unsupported Companion start: " + code)
            } catch StudioLANCommandError.identityMonitoring {}
            XCTAssertEqual(link.fake.uploads, 0, code)
            XCTAssertEqual(link.fake.submits, 0, code)
            XCTAssertTrue(printer.jobs.isEmpty, code)
        }
    }

    func testModelProofMissingNeverStartsMacUpload() async throws {
        let (root, folder, package) = try fixture(); defer { cleanUp(root, folder) }
        let link = FakeMacLink(), printer = StudioLANPrinter(storageRoot: root)
        link.proofAllowed = false
        do { try await printer.startViaMac(request(package), link: link) } catch {}
        XCTAssertEqual(link.fake.uploads, 0)
        XCTAssertEqual(link.fake.submits, 0)
        XCTAssertTrue(printer.jobs.isEmpty)
    }

    func testChangedPrinterSubscriptionDuringUploadNeverStartsPrint() async throws {
        let (root, folder, package) = try fixture(); defer { cleanUp(root, folder) }
        let link = FakeMacLink(), printer = StudioLANPrinter(storageRoot: root)
        link.fake.onUpload = { _, _, _, _ in link.proofSubscription = UUID() }
        try await printer.startViaMac(request(package), link: link)
        XCTAssertEqual(link.fake.uploads, 1)
        XCTAssertEqual(link.fake.submits, 0)
        XCTAssertEqual(printer.jobs.last?.state, .failed)
    }

    func testChangedPrinterSerialDuringUploadNeverStartsPrint() async throws {
        let (root, folder, package) = try fixture(); defer { cleanUp(root, folder) }
        let link = FakeMacLink(), printer = StudioLANPrinter(storageRoot: root)
        link.fake.onUpload = { _, _, _, _ in link.proofSerial = String(repeating: "d", count: 64) }
        try await printer.startViaMac(request(package), link: link)
        XCTAssertEqual(link.fake.uploads, 1)
        XCTAssertEqual(link.fake.submits, 0)
        XCTAssertEqual(printer.jobs.last?.state, .failed)
    }

    func testH2CProductPreflightRequiresOneFreshCompleteDualReport() throws {
        let epoch = Date(timeIntervalSince1970: 1_800_000_000)
        let binding = StudioH2CObservationBinding(deviceKey: printerSHA, transportSessionID: UUID(), selectionGeneration: 1, connectionGeneration: 1)
        let full = StudioH2CObservationReceipt(receivedAt: epoch, receivedUptime: 100)
        let raw = StudioDeviceUIFixture.sync.replacingOccurrences(of: #""printer_type":"O1C2""#, with: #""fun":"1000000000000000""#)
        for variant in ["complete", "single", "duplicate", "noRack", "noAMS", "delta", "expired"] {
            var reducer = StudioPrinterTelemetryReducer()
            var inventory = StudioH2CObservedInventory(binding: binding)
            var text = raw
            if variant == "single" { text = text.replacingOccurrences(of: #""state":2"#, with: #""state":1"#) }
            if variant == "duplicate" { text = text.replacingOccurrences(of: #"{"id":1}"#, with: #"{"id":0}"#) }
            if variant == "noRack" { text = text.replacingOccurrences(of: "1000000000000000", with: "0") }
            if variant == "noAMS" { text = text.replacingOccurrences(of: #""tray_exist_bits":"1""#, with: #""tray_exist_bits":"0""#) }
            _ = try reducer.consume(Data(text.utf8))
            try inventory.consume(XCTUnwrap(reducer.latestH2CEvent), receipt: full, binding: binding)
            if variant == "delta" {
                _ = try reducer.consume(Data(#"{"print":{"command":"push_status","msg":1,"fun":"1000000000000000"}}"#.utf8))
                try inventory.consume(XCTUnwrap(reducer.latestH2CEvent), receipt: .init(receivedAt: epoch, receivedUptime: 101), binding: binding)
            }
            let now = StudioH2CObservationReceipt(receivedAt: epoch, receivedUptime: variant == "expired" ? 131 : 102)
            XCTAssertEqual(inventory.verifiesH2CProduct(full: full, now: now), variant == "complete", variant)
        }
    }

    func testH2CProductA4ASAFencesProofAndHardwareThroughUpload() async throws {
        let (root, folder, package) = try fixture(); defer { cleanUp(root, folder) }
        let reviewed = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1, amsMapping: [3],
            amsMapping2: [["ams_id": 0, "slot_id": 3]], nozzleMapping: [0], useAMS: true, bedLeveling: 2,
            flowCalibration: 2, nozzleOffsetCalibration: 0, timelapse: false, printerSerialSHA256: printerSHA,
            printerModel: "Bambu Lab H2C", feedEvidence: .init(feeds: [
                .init(index: 0, ams_id: 0, slot_id: 3, physical: 0, material: "ASA", color: "#123456")
            ], tools: [.init(id: 0, diameter_um: 400, nozzle_type: "HS01", actual_id: 0)]))
        for variant in ["verified", "old", "noTool", "incomplete", "blank", "noHardware", "subscription", "expired", "codeAppeared", "deviceChanged", "capabilityLost"] {
            let printer = StudioLANPrinter(storageRoot: root.appendingPathComponent(variant))
            var lan = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
                blocking_state: nil, active: nil, printer_serial_sha256: printerSHA, feed_review: 1,
                h2c_product_review: variant == "old" ? nil : 1, h2c_tool_review: variant == "noTool" ? nil : 1)
            let link = FakeMacLink(lan: lan)
            link.proofModel = variant == "blank" ? "" : nil
            link.proofProduct = "Bambu Lab H2C"
            link.verifiedProduct = variant != "incomplete"
            var binding: StudioH2CObservationBinding? = variant == "noHardware" ? nil :
                .init(deviceKey: printerSHA, transportSessionID: UUID(), selectionGeneration: 1, connectionGeneration: 1)
            link.fake.onUpload = { _, _, _, _ in
                if variant == "subscription" { link.proofSubscription = UUID() }
                if variant == "expired" { link.verifiedProduct = false }
                if variant == "codeAppeared" { link.proofModel = "O1C2" }
                if variant == "deviceChanged" { binding?.transportSessionID = UUID() }
                if variant == "capabilityLost" {
                    lan.h2c_product_review = nil
                    link.remotePrintStatus = StudioControllerStatus(api_version: 1, controller_id: link.controllerID,
                        session_id: link.sessionID, worker: .init(connected: true, heartbeat_age_seconds: 0),
                        capabilities: [:], printer: nil, lan_print: lan)
                }
            }
            defer { link.fake.onUpload = { _, _, _, _ in } }
            link.fake.onSubmit = { submission in
                let proof = try XCTUnwrap(try submission.body()["feed_review"] as? [String: Any])
                XCTAssertEqual(proof["schema_version"] as? Int, 2)
                XCTAssertNil(proof["printer_type"])
                XCTAssertEqual(proof["product_name"] as? String, "Bambu Lab H2C")
                XCTAssertEqual((proof["feeds"] as? [[String: Any]])?.first?["material"] as? String, "ASA")
                XCTAssertEqual((proof["feeds"] as? [[String: Any]])?.first?["slot_id"] as? Int, 3)
                XCTAssertEqual(proof["nozzle_mapping"] as? [Int], [0])
                return StudioLanPrintReceipt(job: self.macJob(submission.jobID, "printing"), created: true)
            }
            let refused = ["old", "noTool", "incomplete", "blank", "noHardware"].contains(variant)
            do {
                try await printer.startViaMac(reviewed, link: link, h2cProductBinding: { binding })
                XCTAssertFalse(refused, variant)
            } catch StudioLANPrintError.otherLedger { XCTAssertTrue(refused, variant) }
            XCTAssertEqual(link.fake.uploads, refused ? 0 : 1, variant)
            XCTAssertEqual(link.fake.submits, variant == "verified" ? 1 : 0, variant)
        }
    }

    func testH2CReplacementTargetBindsActualNozzleAndFlowBeforeHandoff() async throws {
        let (root, folder, package) = try fixture(); defer { cleanUp(root, folder) }
        func nozzle(_ id: Int = 0, _ type: String = "HS01") -> StudioPrinterNozzle {
            .init(id: id, position: nil, location: nil, diameter: 0.4, type: type, status: 0,
                  filamentID: nil, color: nil, wear: nil)
        }
        let tool = try XCTUnwrap(StudioPrintHotendChoice.h2cTool(wireID: 18, nozzles: [nozzle()], replacementTarget: 18))
        XCTAssertEqual(tool.actual_id, 0)
        XCTAssertEqual(tool.id, 18)
        XCTAssertEqual(tool.nozzle_type, "HS01")
        XCTAssertNil(StudioPrintHotendChoice.h2cTool(wireID: 18, nozzles: [nozzle(), nozzle(18)], replacementTarget: 18))
        XCTAssertNil(StudioPrintHotendChoice.h2cTool(wireID: 18, nozzles: [nozzle()], replacementTarget: nil))
        let reviewed = StudioLANPrinter.Request(package: package, taskName: "Fixture", plateIndex: 1, amsMapping: [3],
            amsMapping2: [["ams_id": 0, "slot_id": 3]], nozzleMapping: [18], useAMS: true, bedLeveling: 2,
            flowCalibration: 2, nozzleOffsetCalibration: 0, timelapse: false, printerSerialSHA256: printerSHA,
            printerModel: "Bambu Lab H2C", feedEvidence: .init(feeds: [
                .init(index: 0, ams_id: 0, slot_id: 3, physical: 0, material: "ASA", color: "#123456")
            ], tools: [tool]))
        for variant in ["ok", "old", "flow", "firmware", "capabilityLost"] {
            var lan = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
                blocking_state: nil, active: nil, printer_serial_sha256: printerSHA, feed_review: 1,
                h2c_tool_review: variant == "old" ? nil : 1)
            let link = FakeMacLink(lan: lan)
            let printer = StudioLANPrinter(storageRoot: root.appendingPathComponent(variant))
            var current = nozzle(), firmware = StudioFirmwareUpgradeState()
            link.fake.onUpload = { _, _, _, _ in
                if variant == "flow" { current = nozzle(0, "HH01") }
                if variant == "firmware" { firmware.consistencyRequest = true }
                if variant == "capabilityLost" {
                    lan.h2c_tool_review = nil
                    link.remotePrintStatus = StudioControllerStatus(api_version: 1, controller_id: link.controllerID,
                        session_id: link.sessionID, worker: .init(connected: true, heartbeat_age_seconds: 0),
                        capabilities: [:], printer: nil, lan_print: lan)
                }
            }
            defer { link.fake.onUpload = { _, _, _, _ in } }
            link.fake.onSubmit = { submission in
                let proof = try XCTUnwrap(try submission.body()["feed_review"] as? [String: Any])
                let actual = try XCTUnwrap((proof["tools"] as? [[String: Any]])?.first)
                XCTAssertEqual(actual["actual_id"] as? Int, 0)
                XCTAssertEqual(actual["id"] as? Int, 18)
                XCTAssertEqual(actual["nozzle_type"] as? String, "HS01")
                XCTAssertEqual(proof["schema_version"] as? Int, 1)
                return StudioLanPrintReceipt(job: self.macJob(submission.jobID, "printing"), created: true)
            }
            do {
                try await printer.startViaMac(reviewed, link: link, reviewProblem: {
                    if let reason = StudioPrintSheet.firmwareBlock(firmware) { return reason }
                    return StudioPrintHotendChoice.h2cTool(wireID: 18, nozzles: [current], replacementTarget: 18) == tool
                        ? nil : "The nozzle changed"
                })
                XCTAssertNotEqual(variant, "old")
            } catch StudioLANPrintError.otherLedger { XCTAssertEqual(variant, "old") }
            XCTAssertEqual(link.fake.uploads, variant == "old" ? 0 : 1, variant)
            XCTAssertEqual(link.fake.submits, variant == "ok" ? 1 : 0, variant)
        }
    }

    func testOrdinaryFeedProofRequiresUpdatedHostBeforeUpload() async throws {
        let (root, folder, package) = try fixture(); defer { cleanUp(root, folder) }
        let old = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
            blocking_state: nil, active: nil, printer_serial_sha256: printerSHA)
        let link = FakeMacLink(lan: old)
        let printer = StudioLANPrinter(storageRoot: root)
        do {
            try await printer.startViaMac(request(package), link: link)
            XCTFail("An unreviewed request reached a legacy host")
        } catch StudioLANPrintError.otherLedger(let reason) {
            XCTAssertTrue(reason.contains("Update Companion"))
        }
        XCTAssertEqual(link.fake.uploads, 0)
        XCTAssertEqual(link.fake.submits, 0)
    }

    func testVerifiedFeedIsSentWithItsPlateDigestAndSubscription() async throws {
        let (root, folder, package) = try fixture(); defer { cleanUp(root, folder) }
        let printer = StudioLANPrinter(storageRoot: root)
        let link = FakeMacLink()
        link.fake.onSubmit = { submission in
            let body = try submission.body()
            let proof = try XCTUnwrap(body["feed_review"] as? [String: Any])
            XCTAssertEqual(proof["artifact_sha256"] as? String, submission.artifactSHA256)
            XCTAssertEqual(proof["plate_index"] as? Int, submission.plateIndex)
            XCTAssertEqual(proof["subscription_id"] as? String, link.proofSubscription.uuidString.lowercased())
            XCTAssertEqual(proof["printer_serial_sha256"] as? String, printerSHA)
            XCTAssertEqual((proof["feeds"] as? [[String: Any]])?.first?["material"] as? String, "PLA")
            XCTAssertEqual((proof["tools"] as? [[String: Any]])?.first?["diameter_um"] as? Int, 400)
            return StudioLanPrintReceipt(job: self.macJob(submission.jobID, "completed"), created: true)
        }
        defer { link.fake.onSubmit = { _ in throw URLError(.cancelled) } }
        try await printer.startViaMac(request(package), link: link)
        XCTAssertEqual(printer.jobs.last?.state, .completed)
        XCTAssertEqual(printer.jobs.last?.headline, "Print completed")
        XCTAssertEqual(link.fake.submits, 1)
    }

    func testValidModelProofKeepsExistingMacSubmission() async throws {
        let (root, folder, package) = try fixture(); defer { cleanUp(root, folder) }
        let link = FakeMacLink(), printer = StudioLANPrinter(storageRoot: root)
        try await printer.startViaMac(request(package), link: link)
        XCTAssertEqual(link.fake.uploads, 1)
        XCTAssertEqual(link.fake.submits, 1)
    }

    // MARK: Ledger: route, record order, recovery

    func testChangedHotendReviewPreventsMacSubmissionBeforeAndAfterUpload() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), printer = StudioLANPrinter(storageRoot: root)
        var issue: String? = "Hotend inventory changed. Review again."
        do {
            try await printer.startViaMac(request(package), link: link, reviewProblem: { issue })
            XCTFail("A stale choice must fail before upload")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Hotend inventory changed"))
        }
        XCTAssertEqual(link.fake.uploads, 0)
        XCTAssertTrue(printer.jobs.isEmpty)
        issue = nil
        link.fake.onUpload = { _, _, _, _ in issue = "Hotend inventory changed. Review again." }
        try await printer.startViaMac(request(package), link: link, reviewProblem: { issue })
        XCTAssertEqual(link.fake.uploads, 1)
        XCTAssertEqual(link.fake.submits, 0, "No print handoff after the review changed")
        XCTAssertEqual(printer.jobs.last?.state, .failed)
        XCTAssertTrue(printer.jobs.last?.reason?.contains("Nothing was sent to the printer") == true)
    }

    func testUnreadableHistoryAlsoBlocksMacSubmissionWithoutOverwritingIt() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let ledger = root.appendingPathComponent("StudioLANPrint/jobs.json")
        try FileManager.default.createDirectory(at: ledger.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("not a print ledger".utf8)
        try original.write(to: ledger)
        let printer = StudioLANPrinter(storageRoot: root), link = FakeMacLink()
        do {
            try await printer.startViaMac(request(package), link: link)
            XCTFail("Unreadable history must block both routes")
        } catch {
            XCTAssertEqual(error.localizedDescription, StudioLANPrintError.historyUnavailable.localizedDescription)
        }
        XCTAssertEqual(link.fake.uploads + link.fake.submits + link.fake.lookups, 0)
        XCTAssertEqual(try Data(contentsOf: ledger), original)
    }

    func testMacRouteRecordsTheJobBeforeTheUploadAndBeforeThePOSTThenFollowsTheMac() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        var atUpload: StudioLANPrintJob?, uploadedArtifact: UUID?, atSubmit: StudioLANPrintJob?, sent: StudioLanPrintSubmission?
        api.onUpload = { _, id, sha, count in
            atUpload = try self.saved(root).last; uploadedArtifact = id
            XCTAssertEqual(sha, package.archiveSHA256)
            XCTAssertEqual(count, Int64(Self.packageBytes.count))
        }
        api.onSubmit = { submission in
            atSubmit = try self.saved(root).last; sent = submission
            return StudioLanPrintReceipt(job: self.macJob(submission.jobID, "uploading"), created: true)
        }
        api.onLookup = { id in self.macJob(id, "printing", file: "studio-x.gcode.3mf") }
        var created: UUID?
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })

        let id = try XCTUnwrap(created)
        XCTAssertEqual(atUpload?.id, id)
        XCTAssertEqual(atUpload?.state, .uploadingToMac, "Recorded before the PUT")
        XCTAssertEqual(atUpload?.route, .viaMac)
        XCTAssertEqual(atUpload?.artifactID, uploadedArtifact, "The artifact ID is chosen and recorded before the PUT")
        XCTAssertEqual(atSubmit?.state, .submitting, "Recorded before the POST")
        XCTAssertEqual(atSubmit?.uploadedBytes, Self.packageBytes.count)
        XCTAssertEqual(sent?.jobID, id, "The Mac's job ID is the iPad's ledger ID")
        XCTAssertEqual(sent?.artifactID, uploadedArtifact)
        XCTAssertEqual(sent?.controllerID, link.controllerID)
        XCTAssertEqual(sent?.sessionID, link.sessionID)
        XCTAssertEqual(printer.jobs.last?.state, .uploading, "Mirrors the Mac: it is uploading to the printer")
        XCTAssertEqual(printer.blockingJob?.id, id, "In flight on the Mac blocks the next print")

        await settle("Follows the Mac's record") { printer.jobs.last?.state == .printing }
        XCTAssertEqual(printer.jobs.last?.remoteFile, "studio-x.gcode.3mf")
        XCTAssertNil(printer.blockingJob)
        XCTAssertEqual(api.submits, 1, "One POST")
        XCTAssertEqual(api.uploads, 1)
        print("SIM_START O1C2 companion accepted matchingJob oneUpload oneSubmit")
    }

    func testUsageRecordsOnlyTheSubmittedTransportAndOneTerminalResult() async throws {
        for scenario in ["local", "unknown", "duplicate", "finished", "unconfirmed", "pause", "disabled", "revoked"] {
            let (root, folder, package) = try fixture()
            defer { cleanUp(root, folder) }
            let link = FakeMacLink(), api = link.fake, usage = StudioPrintUsageSpy()
            usage.enabled = scenario != "disabled"
            let printer = StudioLANPrinter(storageRoot: root, usage: usage)
            api.printSubmissionRoute = .relay
            api.onUpload = { _, _, _, _ in
                XCTAssertTrue(usage.events.isEmpty)
                api.printSubmissionRoute = scenario == "unknown" ? .unknown : .local
            }
            defer { api.onUpload = { _, _, _, _ in } }
            let state = ["finished": "completed", "unconfirmed": "unconfirmed", "pause": "attention"][scenario] ?? "printing"
            api.onSubmit = { submission in
                usage.enabled = scenario != "revoked"
                return StudioLanPrintReceipt(job: self.macJob(submission.jobID, state), created: scenario != "duplicate")
            }
            try await printer.startViaMac(request(package), link: link)
            let id = try XCTUnwrap(printer.jobs.last?.id)
            api.printSubmissionRoute = .relay
            api.onLookup = { id in self.macJob(id, state) }
            _ = await printer.checkWithMac(id, link: link)
            let restored = StudioLANPrinter(storageRoot: root, usage: usage)
            _ = await restored.checkWithMac(id, link: link)
            XCTAssertEqual(api.submits, 1)
            if ["duplicate", "disabled", "revoked"].contains(scenario) {
                XCTAssertTrue(usage.events.isEmpty, scenario)
            } else {
                XCTAssertEqual(usage.events, [state == "printing" ? .printStarted : .printUnconfirmed], scenario)
                XCTAssertEqual(usage.routes, [scenario == "unknown" ? .unknown : .local], scenario)
                XCTAssertEqual(usage.keys, [id.uuidString])
            }
        }
    }

    func testOnlyKnownCompanionFailureCategoriesAreReported() {
        let id = UUID()
        XCTAssertEqual(StudioLANPrinter.companionReason(macJob(id, "failed", error: "feed_review_changed")), .printPreflightFailed)
        XCTAssertEqual(StudioLANPrinter.companionReason(macJob(id, "failed", error: "upload_failed")), .printTransferFailed)
        XCTAssertEqual(StudioLANPrinter.companionReason(macJob(id, "failed", error: "printer_refused")), .printCommandFailed)
        XCTAssertEqual(StudioLANPrinter.companionReason(macJob(id, "unconfirmed", error: "watch_timeout")), .printTimeout)
        XCTAssertEqual(StudioLANPrinter.companionReason(macJob(id, "unconfirmed", error: "connection_lost")), .printConnectionLost)
        XCTAssertNil(StudioLANPrinter.companionReason(macJob(id, "failed", error: "unknown error")))
        XCTAssertNil(StudioLANPrinter.companionReason(macJob(id, "printing", error: "watch_timeout")))
    }

    func testSameCompanionJobCanConfirmAfterAttentionWithoutResubmission() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), usage = StudioPrintUsageSpy()
        link.fake.printSubmissionRoute = .relay
        link.fake.onSubmit = { submission in
            StudioLanPrintReceipt(job: self.macJob(submission.jobID, "attention"), created: true)
        }
        let printer = StudioLANPrinter(storageRoot: root, usage: usage)
        try await printer.startViaMac(request(package), link: link)
        let id = try XCTUnwrap(printer.latest?.id)
        XCTAssertEqual(usage.events, [.printUnconfirmed])
        XCTAssertEqual(usage.milestones, [.printAttempt, .printUploaded, .printAccepted])
        link.fake.onLookup = { _ in self.macJob(UUID(), "printing") }
        _ = await printer.checkWithMac(id, link: link)
        XCTAssertTrue(usage.recovered.isEmpty)
        link.fake.onLookup = { id in self.macJob(id, "printing") }
        _ = await printer.checkWithMac(id, link: link)
        _ = await printer.checkWithMac(id, link: link)
        XCTAssertEqual(usage.recovered, [id.uuidString])
        XCTAssertEqual(link.fake.submits, 1)
    }

    func testUsagePreservesOriginalRouteWhenRecoveredByAnotherClient() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), usage = StudioPrintUsageSpy()
        usage.capture = StudioUsageFlowTest.begin()
        link.fake.printSubmissionRoute = .relay
        link.fake.onSubmit = { _ in throw URLError(.networkConnectionLost) }
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() }, usage: usage)
        try await printer.startViaMac(request(package), link: link)
        let id = try XCTUnwrap(printer.jobs.last?.id)
        await settle("Initial lookup cannot see the row yet") { printer.missingOnMac.contains(id) && printer.macFollowingJob == nil }
        XCTAssertTrue(usage.events.isEmpty, "Waiting for the original job's status")
        XCTAssertEqual(try saved(root).last?.pendingUsageRoute, .relay)
        let restored = StudioLANPrinter(storageRoot: root, usage: usage)
        link.fake.printSubmissionRoute = .local
        link.fake.onLookup = { id in self.macJob(id, "printing") }
        _ = await restored.checkWithMac(id, link: link)
        _ = await restored.checkWithMac(id, link: link)
        XCTAssertEqual(usage.events, [.printStarted])
        XCTAssertEqual(usage.routes, [.relay])
        XCTAssertEqual(usage.keys, [id.uuidString])
        XCTAssertEqual(link.fake.submits, 1)
        XCTAssertNil(try saved(root).last?.pendingUsageRoute)
        await StudioUsageFlowTest.finish(usage.capture)
    }

    func testLostPOSTAnswerBecomesUncertainAndIsSettledByReadingTheMacNeverByResending() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        api.onSubmit = { _ in throw URLError(.networkConnectionLost) }
        var lookups = 0
        api.onLookup = { id in
            lookups += 1
            return self.macJob(id, lookups == 1 ? "sending" : "sent")
        }
        var created: UUID?
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })
        let id = try XCTUnwrap(created)
        XCTAssertEqual(printer.jobs.last?.state, .uncertain)
        XCTAssertNil(printer.jobs.last?.macState, "The Mac's answer was never read")
        XCTAssertEqual(printer.blockingJob?.id, id)
        XCTAssertEqual(try saved(root).last?.state, .uncertain)

        await settle("A GET finds the job and the iPad follows it") { printer.jobs.last?.state == .sent }
        XCTAssertEqual(printer.jobs.last?.macState, "sent")
        XCTAssertEqual(printer.blockingJob?.id, id, "Sent through the Mac blocks while the Mac watches the start")
        api.onLookup = { id in self.macJob(id, "printing") }
        await settle("Printing ends the reading") { printer.jobs.last?.state == .printing }
        XCTAssertNil(printer.blockingJob)
        XCTAssertEqual(api.submits, 1, "Never re-POSTed")
    }

    func testWrongCompanionReceiptWaitsForMatchingRecordWithoutResending() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        api.onSubmit = { _ in StudioLanPrintReceipt(job: self.macJob(UUID(), "printing"), created: true) }
        var allowMatchingReceipt = false
        api.onLookup = { id in self.macJob(allowMatchingReceipt ? id : UUID(), allowMatchingReceipt ? "failed" : "printing") }
        try await printer.startViaMac(request(package), link: link)
        XCTAssertEqual(printer.jobs.last?.state, .uncertain)
        XCTAssertNil(printer.jobs.last?.macState)
        XCTAssertEqual(api.submits, 1)
        allowMatchingReceipt = true
        await settle("Reads the matching refusal") { printer.jobs.last?.state == .failed }
        XCTAssertEqual(api.submits, 1)
        XCTAssertEqual(api.uploads, 1)
    }

    func testMacWithNoRecordIsVoidedOnlyByAnExplicitVoidedReply() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        api.onSubmit = { _ in throw StudioLanPrintFailure.serverError(status: 502, code: nil) }
        api.onLookup = { _ in throw StudioControllerError.notFound }
        var created: UUID?
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })
        let id = try XCTUnwrap(created)
        XCTAssertEqual(printer.jobs.last?.state, .uncertain, "A server error answer is an unknown outcome")

        await settle("GET 404 is offered for voiding") { printer.missingOnMac.contains(id) }
        XCTAssertEqual(printer.blockingJob?.id, id, "A 404 alone never clears it")

        printer.acknowledge(id)
        XCTAssertEqual(printer.blockingJob?.id, id, "A Mac-route job can't be acknowledged on the iPad alone")

        api.onVoid = { _ in throw StudioControllerError.unavailable }
        let failed = await printer.markNotSentViaMac(id, link: link)
        XCTAssertNotNil(failed)
        XCTAssertEqual(printer.jobs.last?.state, .uncertain, "No answer to the void keeps it uncertain")

        api.onVoid = { _ in throw StudioLanPrintFailure.refused(status: 404, code: "not_found") }
        _ = await printer.markNotSentViaMac(id, link: link)
        XCTAssertEqual(printer.jobs.last?.state, .uncertain, "A refusal is not a void")

        api.onVoid = { _ in .voided }
        let message = await printer.markNotSentViaMac(id, link: link)
        XCTAssertNil(message)
        XCTAssertEqual(printer.jobs.last?.state, .failed, "Voided: never sent")
        XCTAssertNil(printer.blockingJob)
        XCTAssertEqual(try saved(root).last?.state, .failed, "Durable")
        XCTAssertEqual(api.submits, 1)
        XCTAssertEqual(api.voids, 3)
    }

    func testVoidThatFindsTheJobFollowsItInsteadOfMarkingItNotSent() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        api.onSubmit = { _ in throw URLError(.timedOut) }
        api.onLookup = { _ in throw StudioControllerError.notFound }
        var created: UUID?
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })
        let id = try XCTUnwrap(created)
        await settle("Not found") { printer.missingOnMac.contains(id) }
        api.onLookup = { id in self.macJob(id, "printing") }
        api.onVoid = { id in .job(self.macJob(id, "sending")) }
        let message = await printer.markNotSentViaMac(id, link: link)
        XCTAssertNotNil(message, "The owner is told the POST arrived after all")
        XCTAssertFalse(printer.missingOnMac.contains(id))
        XCTAssertNotEqual(printer.jobs.last?.state, .failed)
        await settle("Then followed like any Mac job") { printer.jobs.last?.state == .printing }
        XCTAssertEqual(api.submits, 1)
    }

    func testRefusedPOSTFailsWithoutBlockingButAnIDConflictStaysUncertain() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let usage = StudioPrintUsageSpy()
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() }, usage: usage)
        api.onSubmit = { _ in throw StudioLanPrintFailure.refused(status: 409, code: "print_job_in_progress") }
        try await printer.startViaMac(request(package), link: link)
        XCTAssertEqual(printer.jobs.last?.state, .failed)
        XCTAssertTrue(printer.jobs.last?.reason?.contains("already handling another print") == true)
        XCTAssertNil(printer.blockingJob, "The Mac recorded nothing, so nothing blocks")

        api.onSubmit = { _ in throw StudioLanPrintFailure.refused(status: 409, code: "job_id_conflict") }
        api.onLookup = { _ in throw URLError(.notConnectedToInternet) }
        try await printer.startViaMac(request(package), link: link)
        XCTAssertEqual(printer.jobs.last?.state, .uncertain, "The Mac holds a job with this ID: unknown")
        XCTAssertNotNil(printer.blockingJob)
        api.onLookup = { id in self.macJob(id, "failed", error: "printer_busy") }
        await settle("Read back, never resent") { printer.jobs.last?.state == .failed }
        XCTAssertEqual(printer.jobs.last?.reason, "The printer was busy.")
        XCTAssertNil(printer.blockingJob)
        XCTAssertEqual(api.submits, 2, "One POST per job")
        XCTAssertEqual(usage.events, [.printFailed], "The conflicting ID cannot identify our attempt")
    }

    func testMacReportedOutcomesNeedTheOwnersCheckOnTheMac() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        api.onSubmit = { submission in
            StudioLanPrintReceipt(job: self.macJob(submission.jobID, "uncertain", error: "controller_restarted"), created: true)
        }
        var created: UUID?
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })
        let id = try XCTUnwrap(created)
        let job = try XCTUnwrap(printer.jobs.last)
        XCTAssertEqual(job.state, .uncertain)
        XCTAssertTrue(job.needsMacAcknowledgement)
        XCTAssertFalse(job.wantsMacLookup)
        XCTAssertEqual(job.reason, "Polyform Slicer Companion on your computer restarted.")
        XCTAssertTrue(job.detail?.contains("Nothing will be resent") == true)

        printer.acknowledge(id)
        XCTAssertEqual(printer.blockingJob?.id, id, "Only the Mac can clear its own uncertain job")

        api.onAcknowledge = { _ in throw StudioLanPrintFailure.refused(status: 409, code: "job_still_sending") }
        let refused = await printer.acknowledgeViaMac(id, link: link)
        XCTAssertEqual(refused, "Your computer is still sending this print. Wait for its result.")
        XCTAssertEqual(printer.blockingJob?.id, id)

        api.onAcknowledge = { id in self.macJob(id, "uncertain", acknowledged: true) }
        let message = await printer.acknowledgeViaMac(id, link: link)
        XCTAssertNil(message)
        XCTAssertNil(printer.blockingJob)
        XCTAssertEqual(try saved(root).last?.acknowledged, true)
        XCTAssertEqual(api.submits, 1)
    }

    func testOlderAnswersNeverMoveAMacJobBackwards() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        api.onSubmit = { submission in StudioLanPrintReceipt(job: self.macJob(submission.jobID, "sent"), created: true) }
        api.onLookup = { id in self.macJob(id, "uploading") }
        var created: UUID?
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })
        let id = try XCTUnwrap(created)
        _ = await printer.checkWithMac(id, link: link)
        XCTAssertEqual(printer.jobs.last?.state, .sent)
        api.onLookup = { id in self.macJob(id, "unconfirmed") }
        _ = await printer.checkWithMac(id, link: link)
        XCTAssertEqual(printer.jobs.last?.state, .unconfirmed)
        XCTAssertTrue(printer.jobs.last?.needsMacAcknowledgement == true)
        XCTAssertEqual(printer.blockingJob?.id, id, "An unseen start blocks until checked, as on the Mac")
    }

    func testMacRouteJobsRecoverAfterARelaunchWithoutChangingDirectRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-print-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("StudioLANPrint")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Two records exactly as the previous app version wrote them (no route).
        func legacy(_ state: String) -> [String: Any] {
            ["id": UUID().uuidString, "createdAt": 0.0, "state": state, "taskName": "A", "uploadedBytes": 0,
             "totalBytes": 10, "acknowledged": false]
        }
        func viaMac(_ state: StudioLANPrintJob.State, mac: String? = nil) -> StudioLANPrintJob {
            StudioLANPrintJob(id: UUID(), createdAt: Date(), state: state, taskName: "B", totalBytes: 10, route: .viaMac,
                              artifactID: UUID(), macState: mac)
        }
        var records: [Any] = [legacy("uploading"), legacy("sending")]
        let mac = [viaMac(.uploadingToMac), viaMac(.submitting), viaMac(.uploading, mac: "uploading"), viaMac(.sent, mac: "sent")]
        for job in mac { try records.append(JSONSerialization.jsonObject(with: JSONEncoder().encode(job))) }
        try JSONSerialization.data(withJSONObject: records).write(to: folder.appendingPathComponent("jobs.json"))

        let printer = StudioLANPrinter(storageRoot: root)
        XCTAssertEqual(printer.jobs.map(\.route), [.direct, .direct, .viaMac, .viaMac, .viaMac, .viaMac])
        XCTAssertEqual(printer.jobs.map(\.state), [.failed, .uncertain, .failed, .uncertain, .uploading, .sent])
        XCTAssertEqual(printer.jobs[0].reason, "Polyform Slicer closed during the upload.", "Direct recovery is unchanged")
        XCTAssertEqual(printer.jobs[1].reason, "Polyform Slicer closed before the print's start was confirmed. Check the printer's screen.")
        XCTAssertTrue(printer.jobs[2].reason?.contains("Nothing was sent to the printer") == true)
        XCTAssertNil(printer.jobs[3].macState)
        XCTAssertTrue(printer.jobs[3].wantsMacLookup, "A POST that may have gone out is read back, never resent")
        XCTAssertTrue(printer.jobs[4].blocks && printer.jobs[5].blocks, "Jobs the Mac holds keep their state and block")
        XCTAssertEqual(printer.blockingJob?.id, printer.jobs[5].id)

        printer.acknowledge(printer.jobs[1].id)
        XCTAssertTrue(printer.jobs[1].acknowledged, "A direct uncertain job is still acknowledged on the iPad")
        let reloaded = StudioLANPrinter(storageRoot: root)
        XCTAssertEqual(reloaded.jobs.map(\.state), printer.jobs.map(\.state), "The recovered states are durable")
        XCTAssertEqual(reloaded.jobs.map(\.route), printer.jobs.map(\.route))
    }

    func testPreflightRefusalsRecordNothing() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })

        let disabled = FakeMacLink(lan: StudioControllerLanPrintStatus(enabled: false, helper: "ready", blocking_job_id: nil,
                                                                       blocking_state: nil, active: nil))
        do { try await printer.startViaMac(request(package), link: disabled); XCTFail("Disabled on the Mac") }
        catch { XCTAssertEqual((error as? LocalizedError)?.errorDescription, "Printing through your computer is turned off on the computer.") }

        let busy = FakeMacLink(lan: StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: UUID().uuidString,
                                                                   blocking_state: "sent", active: nil, printer_serial_sha256: printerSHA))
        do { try await printer.startViaMac(request(package), link: busy); XCTFail("The Mac has a job in flight") }
        catch { XCTAssertEqual((error as? LocalizedError)?.errorDescription, StudioLANPrintError.blocked.errorDescription) }

        // Over the phase-1 cap (sparse file: size only, no 31 MB written).
        let handle = try FileHandle(forWritingTo: package.url)
        try handle.truncate(atOffset: UInt64(StudioRemotePrintPolicy.packageByteLimit + 1)); try handle.close()
        let ready = FakeMacLink()
        do { try await printer.startViaMac(request(package), link: ready); XCTFail("Over the remote cap") }
        catch { XCTAssertEqual((error as? LocalizedError)?.errorDescription, StudioLANPrintError.packageTooLarge.errorDescription) }

        XCTAssertTrue(printer.jobs.isEmpty, "Nothing recorded")
        XCTAssertEqual(ready.fake.uploads + busy.fake.uploads + disabled.fake.uploads, 0, "Nothing uploaded")
    }

    // MARK: Route and the shared print gate

    func testRouteIsDirectOnTheHomeNetworkElseTheMacWhenReady() {
        let ready = StudioRemotePrintReadiness.ready(controllerID: UUID(), sessionID: UUID())
        var gate = StudioPrintRouteGate(canSendLocal: true, mac: ready, ledgerBlocking: false, watching: false,
            controllerAttemptUnresolved: false, macPrintBlocks: false, bridgePrintBlocks: false, packageBytes: 40 * 1_048_576)
        XCTAssertEqual(gate.route, .direct, "Direct wins whenever this iPad has its own session")
        XCTAssertFalse(gate.packageTooLargeForMac, "The remote cap applies to the Mac route only")
        XCTAssertTrue(gate.allowsPrint)

        gate.canSendLocal = false
        XCTAssertEqual(gate.route, .viaMac)
        XCTAssertTrue(gate.packageTooLargeForMac)
        XCTAssertFalse(gate.allowsPrint)
        gate.packageBytes = 815_313
        XCTAssertTrue(gate.allowsPrint)

        gate.mac = .unavailable("Your computer isn't connected right now.")
        XCTAssertNil(gate.route)
        XCTAssertFalse(gate.allowsPrint)
        gate.mac = nil
        XCTAssertNil(gate.route, "No controller: direct only, as before")
    }

    func testEveryLedgerBlocksBothRoutes() {
        func gate(_ change: (inout StudioPrintRouteGate) -> Void) -> StudioPrintRouteGate {
            var value = StudioPrintRouteGate(canSendLocal: true, mac: nil, ledgerBlocking: false, watching: false,
                controllerAttemptUnresolved: false, macPrintBlocks: false, bridgePrintBlocks: false, packageBytes: 1)
            change(&value); return value
        }
        XCTAssertTrue(gate { _ in }.allowsPrint)
        XCTAssertNil(gate { _ in }.otherLedgerBlocker)
        for blocked in [gate { $0.ledgerBlocking = true }, gate { $0.watching = true },
                        gate { $0.controllerAttemptUnresolved = true }, gate { $0.macPrintBlocks = true },
                        gate { $0.bridgePrintBlocks = true }] {
            XCTAssertFalse(blocked.allowsPrint)
            var viaMac = blocked; viaMac.canSendLocal = false; viaMac.mac = .ready(controllerID: UUID(), sessionID: UUID())
            XCTAssertFalse(viaMac.allowsPrint)
        }
        XCTAssertEqual(gate { $0.macPrintBlocks = true }.otherLedgerBlocker,
                       "Your computer is still handling a print, or one needs checking first.")
    }

    func testReadinessNeedsAFreshConnectedControllerWithItsPrinterLinkReady() {
        let link = FakeMacLink()
        XCTAssertEqual(link.remotePrintReadiness, .ready(controllerID: link.controllerID, sessionID: link.sessionID))
        link.remotePrintStatusIsFresh = false
        XCTAssertEqual(link.remotePrintReadiness.reason, "Your computer isn't connected right now.")
        link.remotePrintStatusIsFresh = true; link.connected = false
        XCTAssertFalse(link.remotePrintReadiness.isReady, "No client: not connected")
        XCTAssertEqual(FakeMacLink(lan: nil).remotePrintReadiness.reason, "Polyform Slicer Companion on your computer can't print over its network link yet.")
        XCTAssertEqual(FakeMacLink(lan: .unreadableSection).remotePrintReadiness.reason, "Your computer's print status couldn't be read.")
        for (helper, reason) in [("credential_unavailable", "On your computer, open Polyform Slicer Companion and enter the printer's access code."),
                                 ("starting", "Your computer's printer link is starting."),
                                 ("unavailable", "Your computer's printer link isn't running."),
                                 ("something_new", "Your computer's printer link isn't running.")] {
            let lan = StudioControllerLanPrintStatus(enabled: true, helper: helper, blocking_job_id: nil, blocking_state: nil, active: nil)
            XCTAssertEqual(FakeMacLink(lan: lan).remotePrintReadiness.reason, reason, helper)
        }
    }

    // MARK: Wire: /v1/status.lan_print

    func testStatusWithoutLanPrintDecodesExactlyAsBefore() throws {
        let report = try status(nil)
        XCTAssertNil(report.lan_print)
        XCTAssertEqual(report.api_version, 1)
        XCTAssertTrue(report.worker.connected)
        XCTAssertNil(try status("null").lan_print)
        XCTAssertThrowsError(try JSONDecoder().decode(StudioControllerStatus.self, from: Data(
            "{\"api_version\":1,\"controller_id\":\"\(UUID())\",\"session_id\":\"\(UUID())\",\"worker\":{},\"capabilities\":{},\"lan_print\":{}}".utf8)),
            "Existing fields stay strict whatever lan_print holds")
    }

    func testStatusLanPrintDecodesOptionallyAndAnUnreadableSectionBlocks() throws {
        let jobID = UUID()
        let good = try XCTUnwrap(try status("""
            {"enabled":true,"helper":"ready","blocking_job_id":"\(jobID.uuidString.lowercased())","blocking_state":"sending",
             "active":{"job_id":"\(jobID.uuidString.lowercased())","state":"sending","stage":"command","upload_bytes":815313,
                       "total_bytes":815313,"printer_file":"studio-x.gcode.3mf","error":null,"acknowledged":false,
                       "created_at":1792252800.5,"updated_at":1792252801.25,"events":[{"event":"ready"}]}}
            """).lan_print)
        XCTAssertTrue(good.helperReady)
        XCTAssertTrue(good.blocks)
        XCTAssertEqual(good.blockingJobID, jobID)
        XCTAssertEqual(good.active?.state, "sending")
        XCTAssertEqual(good.active?.upload_bytes, 815_313)

        let idle = try XCTUnwrap(try status("{\"enabled\":true,\"helper\":\"ready\",\"blocking_job_id\":null,\"blocking_state\":null,\"active\":null}").lan_print)
        XCTAssertFalse(idle.blocks)
        XCTAssertNil(idle.active)

        let odd = try XCTUnwrap(try status("{\"enabled\":true,\"helper\":\"ready\",\"blocking_job_id\":null,\"active\":{\"state\":7}}").lan_print)
        XCTAssertNil(odd.active, "A malformed active job is dropped, the rest is kept")
        XCTAssertTrue(odd.helperReady)

        for garbage in ["\"garbage\"", "[]", "{\"helper\":\"ready\"}", "{\"enabled\":true,\"helper\":\"ready\",\"blocking_job_id\":42}",
                        "{\"enabled\":true,\"helper\":\"ready\"}",
                        "{\"enabled\":true,\"helper\":\"ready\",\"blocking_job_id\":null,\"printer_serial_sha256\":\"ABC\"}"] {
            let section = try XCTUnwrap(try status(garbage).lan_print, garbage)
            XCTAssertTrue(section.unreadable, garbage)
            XCTAssertTrue(section.blocks, "Unreadable never looks like nothing in flight: \(garbage)")
            XCTAssertFalse(section.helperReady, garbage)
        }
    }

    func testBridgeSummaryProgressIsOptionalAndNeverHidesTheLinkStatus() throws {
        func summary(_ json: String) throws -> StudioControllerBambuStatus.Summary? {
            let bambu = "{\"schema_version\":1,\"running\":true,\"signed_in\":true,\"server_connected\":true,\"status_age_seconds\":1," +
                "\"control_commands\":false,\"summary\":\(json)}"
            let text = "{\"api_version\":1,\"controller_id\":\"\(UUID())\",\"session_id\":\"\(UUID())\"," +
                "\"worker\":{\"connected\":true,\"heartbeat_age_seconds\":1},\"capabilities\":{},\"bambu_status\":\(bambu)}"
            return try JSONDecoder().decode(StudioControllerStatus.self, from: Data(text.utf8)).bambu_status?.summary
        }
        let full = try XCTUnwrap(try summary("{\"job_state\":\"RUNNING\",\"progress_percent\":42,\"layer\":17,\"remaining_minutes\":63.4}"))
        XCTAssertEqual(full.job_state, "RUNNING")
        XCTAssertEqual(full.progress_percent, 42)
        XCTAssertEqual(full.layer, 17)
        XCTAssertEqual(full.remaining_minutes, 63)
        let odd = try XCTUnwrap(try summary("{\"job_state\":\"RUNNING\",\"progress_percent\":\"x\",\"layer\":null,\"remaining_minutes\":1e300}"))
        XCTAssertEqual(odd.job_state, "RUNNING", "Malformed progress is dropped, not fatal")
        XCTAssertNil(odd.progress_percent); XCTAssertNil(odd.layer); XCTAssertNil(odd.remaining_minutes)
        XCTAssertNil(try summary("{\"job_state\":5}"), "The existing fields keep their strict decoding")
    }

    // MARK: Wire: /v1/lan-prints

    func testScopedCompanionWirePinsAllRequestsToRegisteredPrinterAndInstallation() async throws {
        let submission = submissionFixture(nozzleMapping: nil), recorder = RemotePrintRecorder()
        let digest = printerSHA, installation = UUID(), subscription = UUID(), id = UUID()
        let presence = StudioMobilePresence(device: .ipad, session: UUID())
        let scope = try XCTUnwrap(StudioPrinterScope(digest: digest, controller: submission.controllerID,
            session: submission.sessionID, installation: installation, presence: presence))
        for invalid in ["v1/health", "v1/lan-prints/../status", "v1/artifacts", "v1/camera/sessions",
                        "v1/printer-storage/operations/foreign", "v1/status/extra", "v1/lan-prints/" + id.uuidString + "/content"] {
            XCTAssertThrowsError(try scope.path(invalid))
        }
        let base = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        let resource = try scope.path("v1/printer-storage/operations/" + id.uuidString.lowercased() + "/content")
        XCTAssertEqual(base.appendingPathComponent(resource).path,
                       "/v1/printers/" + digest + "/printer-storage/operations/" + id.uuidString.lowercased() + "/content")
        for invalid in [digest.uppercased(), digest + "/status", "", "A" + String(digest.dropFirst())] where invalid != digest {
            XCTAssertNil(StudioPrinterScope(digest: invalid, controller: scope.controller, session: scope.session,
                                           installation: installation, presence: presence))
        }
        let prefix = "/v1/printers/" + digest
        let rejected = UUID(), absent = UUID()
        let date = ISO8601DateFormatter().string(from: Date())
        let statusJSON = """
            {"api_version":1,"controller_id":"\(scope.controller)","session_id":"\(scope.session)",
             "worker":{"connected":true,"heartbeat_age_seconds":1},"capabilities":{},
             "printer":{"id":"second","name":"Fixture","state":"idle","observed_at":"\(date)",
                "identity":{"schema_version":1,"source":"lan_authenticated_mqtt","serial_sha256":"\(digest)"}},
             "printer_model_subscription":{"session_id":"\(subscription)","printer_serial_sha256":"\(digest)",
                "subscribed_at":"\(date)","unqualified_observed":false},
             "printer_model_evidence":{"session_id":"\(subscription)","printer_serial_sha256":"\(digest)",
                "printer_type":"O1C2","observed_at":"\(date)"},
             "lan_print":{"enabled":true,"helper":"ready","blocking_job_id":null,"printer_serial_sha256":"\(digest)","feed_review":1}}
            """
        let owner = try client { request in
            recorder.record(request)
            let path = request.url?.path ?? ""
            guard path.hasPrefix(prefix + "/") else {
                XCTAssertEqual(path, "/v1/status")
                XCTAssertNil(request.value(forHTTPHeaderField: "X-Polyform-Installation-ID"))
                return (200, Data(statusJSON.utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Polyform-Device-Class"), "ipad")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Polyform-Installation-ID"), installation.uuidString.lowercased())
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Polyform-Mobile-Session"), presence.session.uuidString.lowercased())
            if path == prefix + "/status" { return (200, Data(statusJSON.utf8)) }
            if path.hasSuffix(rejected.uuidString.lowercased()) { return (404, Data()) }
            if path == prefix + "/lan-prints" {
                return try (202, JSONSerialization.data(withJSONObject: ["created": true, "job": remoteJobWire(submission.jobID, "uploading")]))
            }
            if path == prefix + "/lan-prints/" + id.uuidString.lowercased() {
                return try (200, JSONSerialization.data(withJSONObject: ["job": remoteJobWire(id, "printing")]))
            }
            if path.hasSuffix("/nozzle-mapping") {
                let data = try XCTUnwrap(JSONSerialization.jsonObject(with: remotePrintBody(request)) as? [String: Any])
                let mapping: [String: Any] = ["request_id": data["request_id"] as Any,
                                              "reply": ["result": "success", "mapping": [0], "version": 0] as [String: Any]]
                return try (200, JSONSerialization.data(withJSONObject: ["mapping": mapping]))
            }
            if path.hasSuffix("/void") && path.contains("lan-prints") { return (200, Data(#"{"voided":true}"#.utf8)) }
            if path.hasSuffix("/acknowledge") && path.contains("lan-prints") {
                var job = remoteJobWire(id, "uncertain"); job["acknowledged"] = true
                return try (200, JSONSerialization.data(withJSONObject: ["job": job]))
            }
            return (404, Data(#"{"error":{"code":"not_found","message":"Request rejected."}}"#.utf8))
        }
        defer { owner.invalidate() }
        let api = try XCTUnwrap(owner.printerClient(for: scope))
        do { _ = try await api.lanPrint(id: id); XCTFail("Unproved scope") } catch {}
        XCTAssertEqual(recorder.count, 0)
        _ = try await api.status()
        do { _ = try await api.submitLanPrint(submission); XCTFail("Unreviewed request") } catch {}
        do { _ = try await api.health(); XCTFail("No generic scope") } catch {}
        XCTAssertEqual(recorder.count, 1)
        var approved = submission
        approved.feedReview = .init(schema_version: 1, printer_serial_sha256: digest, printer_type: "O1C2",
            subscription_id: subscription.uuidString.lowercased(), artifact_sha256: submission.artifactSHA256,
            plate_index: 1, feeds: [.init(index: 0, ams_id: 0, slot_id: 0, physical: 0, material: "PLA", color: "#C0FFEE")],
            tools: [.init(id: 0, diameter_um: 400)], nozzle_mapping: [])
        _ = try await api.submitLanPrint(approved)
        _ = try await api.lanPrint(id: id)
        _ = try await api.lanNozzleMapping(requestID: UUID(), body: [:])
        _ = try await api.voidLanPrint(id: id)
        _ = try await api.acknowledgeLanPrint(id: id)
        let identity = StudioFileTransferIdentity(printerSHA256: digest, controllerID: scope.controller,
                                                   sessionID: scope.session, printerScope: digest)
        _ = try? await api.submitStorageOperation(.init(id: id, identity: identity, kind: .list))
        _ = try? await api.storageOperation(id: id)
        _ = try? await api.settleStorageOperation(id: id, identity: identity, acknowledge: false)
        _ = try? await api.settleStorageOperation(id: id, identity: identity, acknowledge: true)
        let storage = prefix + "/printer-storage/operations", key = "/" + id.uuidString.lowercased()
        XCTAssertEqual(recorder.requests.map(\.path), [prefix + "/status", prefix + "/lan-prints", prefix + "/lan-prints" + key,
            prefix + "/lan-prints/nozzle-mapping", prefix + "/lan-prints" + key + "/void",
            prefix + "/lan-prints" + key + "/acknowledge", storage, storage + key, storage + key + "/void", storage + key + "/acknowledge"])
        do { _ = try await api.lanPrint(id: absent); XCTFail("Missing job") }
        catch { XCTAssertEqual(error as? StudioControllerError, .notFound) }
        do { _ = try await api.lanPrint(id: rejected); XCTFail("Expired grant") }
        catch { XCTAssertEqual(error as? StudioControllerError, .unavailable) }
        do { _ = try await api.storageOperation(id: rejected); XCTFail("Expired grant") }
        catch { XCTAssertEqual(error as? StudioControllerError, .unavailable) }
        api.invalidate()
        do { _ = try await api.lanPrint(id: id); XCTFail("Retired scope") } catch {}
        _ = try await owner.status()
        XCTAssertEqual(recorder.requests.last?.path, "/v1/status")
    }

    func testSubmitSendsTheExactRequestOnceAndReadsTheMacsJob() async throws {
        let recorder = RemotePrintRecorder()
        let submission = submissionFixture(nozzleMapping: nil)
        let api = try client { request in
            recorder.record(request)
            let reply: [String: Any] = ["created": true, "job": remoteJobWire(submission.jobID, "uploading")]
            return try (202, JSONSerialization.data(withJSONObject: reply))
        }
        defer { api.invalidate() }
        let receipt = try await api.submitLanPrint(submission)
        XCTAssertEqual(receipt.job.state, "uploading")
        XCTAssertTrue(receipt.created)
        XCTAssertEqual(recorder.count, 1)
        let request = try XCTUnwrap(recorder.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/lan-prints")
        XCTAssertEqual(request.contentType, "application/json")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["job_id", "controller_id", "session_id", "artifact_id", "artifact_sha256",
                                         "artifact_byte_count", "plate_index", "task_name", "options", "mapping"])
        XCTAssertEqual(body["job_id"] as? String, submission.jobID.uuidString.lowercased())
        XCTAssertEqual(body["artifact_byte_count"] as? Int, 815_313)
        XCTAssertEqual(body["plate_index"] as? Int, 1)
        let options = try XCTUnwrap(body["options"] as? [String: Any])
        XCTAssertEqual(Set(options.keys), ["bed_leveling", "flow_calibration", "nozzle_offset_calibration", "timelapse", "use_ams"])
        XCTAssertEqual(options["bed_leveling"] as? Int, 2)
        XCTAssertEqual(options["timelapse"] as? Bool, false)
        let mapping = try XCTUnwrap(body["mapping"] as? [String: Any])
        XCTAssertEqual(Set(mapping.keys), ["ams_mapping", "ams_mapping2"], "No nozzle mapping when the plate needs none")
        XCTAssertEqual(mapping["ams_mapping"] as? [Int], [0, -1])

        let withRack = try StudioLanPrintSubmission(jobID: UUID(), controllerID: UUID(), sessionID: UUID(), artifactID: UUID(),
            artifactSHA256: String(repeating: "a", count: 64), artifactByteCount: 1, plateIndex: 1, taskName: "T",
            bedLeveling: 0, flowCalibration: 1, nozzleOffsetCalibration: 2, timelapse: true, useAMS: true,
            amsMapping: [0], amsMapping2: [["ams_id": 0, "slot_id": 0]], nozzleMapping: [16]).body()
        XCTAssertEqual((withRack["mapping"] as? [String: Any])?["nozzle_mapping"] as? [Int], [16])
    }

    func testSubmitSeparatesRefusalsFromUnknownOutcomes() async throws {
        let submission = submissionFixture(nozzleMapping: nil)
        func outcome(_ status: Int, _ body: [String: Any]) async throws -> Error? {
            let data = try JSONSerialization.data(withJSONObject: body)
            let api = try client { _ in (status, data) }
            defer { api.invalidate() }
            do { _ = try await api.submitLanPrint(submission); return nil } catch { return error }
        }
        let refusal = try await outcome(409, ["error": ["code": "print_job_in_progress", "message": "Request rejected."]])
        XCTAssertEqual(refusal as? StudioLanPrintFailure, .refused(status: 409, code: "print_job_in_progress"))
        let invalid = try await outcome(400, ["error": ["code": "invalid_request", "message": "Request rejected."]])
        XCTAssertEqual(invalid as? StudioLanPrintFailure, .refused(status: 400, code: "invalid_request"))
        let server = try await outcome(500, ["error": ["code": "internal_error", "message": "Request rejected."]])
        XCTAssertEqual(server as? StudioLanPrintFailure, .serverError(status: 500, code: "internal_error"))
        let other = try await outcome(202, ["created": true, "job": remoteJobWire(UUID(), "uploading")])
        XCTAssertEqual(other as? StudioControllerError, .invalidResponse, "Another job's answer is not ours")
        let unreadable = try await outcome(202, ["created": true])
        XCTAssertEqual(unreadable as? StudioControllerError, .invalidResponse)

        let bad = StudioLanPrintSubmission(jobID: UUID(), controllerID: UUID(), sessionID: UUID(), artifactID: UUID(),
            artifactSHA256: "ABC", artifactByteCount: 1, plateIndex: 1, taskName: "T", bedLeveling: 0, flowCalibration: 0,
            nozzleOffsetCalibration: 0, timelapse: false, useAMS: true, amsMapping: [0], amsMapping2: [["ams_id": 0, "slot_id": 0]],
            nozzleMapping: nil)
        let recorder = RemotePrintRecorder()
        let api = try client { request in recorder.record(request); return (202, Data()) }
        defer { api.invalidate() }
        do { _ = try await api.submitLanPrint(bad); XCTFail("Invalid locally") }
        catch { XCTAssertEqual(error as? StudioLanPrintFailure, .notSent) }
        XCTAssertEqual(recorder.count, 0, "An invalid request never leaves the iPad")
    }

    func testLookupVoidAcknowledgeAndHotendQueryWire() async throws {
        let id = UUID(), recorder = RemotePrintRecorder()
        let api = try client { request in
            recorder.record(request)
            let path = request.url?.path ?? ""
            if request.httpMethod == "GET" {
                if path.hasSuffix(id.uuidString.lowercased()) {
                    return try (200, JSONSerialization.data(withJSONObject: ["job": remoteJobWire(id, "printing")]))
                }
                return try (404, JSONSerialization.data(withJSONObject: ["error": ["code": "not_found", "message": "Request rejected."]]))
            }
            if path.hasSuffix("/void") {
                let voided = path.contains(id.uuidString.lowercased())
                return try (200, JSONSerialization.data(withJSONObject: ["voided": voided]))
            }
            if path.hasSuffix("/acknowledge") {
                var job = remoteJobWire(id, "uncertain"); job["acknowledged"] = true
                return try (200, JSONSerialization.data(withJSONObject: ["job": job]))
            }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: remotePrintBody(request)) as? [String: Any])
            let reply: [String: Any] = ["result": "success", "mapping": [16, 0], "reason": "", "version": 1, "errno": 0]
            let mapping: [String: Any] = ["request_id": body["request_id"] as Any, "reply": reply]
            return try (200, JSONSerialization.data(withJSONObject: ["mapping": mapping]))
        }
        defer { api.invalidate() }

        let found = try await api.lanPrint(id: id)
        XCTAssertEqual(found.state, "printing")
        do { _ = try await api.lanPrint(id: UUID()); XCTFail("Missing") }
        catch { XCTAssertEqual(error as? StudioControllerError, .notFound) }

        let voided = try await api.voidLanPrint(id: id)
        XCTAssertEqual(voided, .voided)
        do { _ = try await api.voidLanPrint(id: UUID()); XCTFail("voided:false is not a void") }
        catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse) }

        let acknowledged = try await api.acknowledgeLanPrint(id: id)
        XCTAssertTrue(acknowledged.acknowledged)

        let requestID = UUID()
        let mapping = try await api.lanNozzleMapping(requestID: requestID, body: ["version": 1, "group_info": [] as [Any]])
        XCTAssertEqual((mapping.replyFields["mapping"] as? [NSNumber])?.map(\.intValue), [16, 0])
        XCTAssertEqual(mapping.replyFields["result"] as? String, "success")
        XCTAssertEqual(StudioPrintHotendChoice.mapping(mapping.replyFields, dynamic: true, requiredKeys: [0, 1],
                                                       replacementTarget: nil), [16, 0])

        let requests = recorder.requests
        let void = try XCTUnwrap(requests.first { $0.path.hasSuffix("/void") })
        XCTAssertEqual(void.method, "POST")
        XCTAssertTrue(void.body.isEmpty, "The void carries no body")
        let ack = try XCTUnwrap(requests.first { $0.path.hasSuffix("/acknowledge") })
        XCTAssertEqual(ack.path, "/v1/lan-prints/\(id.uuidString.lowercased())/acknowledge")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: ack.body) as? [String: Bool], ["checked": true])
        let query = try XCTUnwrap(requests.first { $0.path == "/v1/lan-prints/nozzle-mapping" })
        let queryBody = try XCTUnwrap(JSONSerialization.jsonObject(with: query.body) as? [String: Any])
        XCTAssertEqual(Set(queryBody.keys), ["request_id", "body"])
        XCTAssertNil((queryBody["body"] as? [String: Any])?["command"], "The Mac's helper adds the command itself")
        XCTAssertFalse(requests.contains { $0.method == "POST" && $0.path == "/v1/lan-prints" }, "No print POST in recovery")
    }

    private func decodedHotendReply(_ overrides: [String: Any]) throws -> [String: Any] {
        var reply: [String: Any] = ["result": "success", "mapping": [1, -1, 16]]
        reply.merge(overrides) { _, value in value }
        let data = try JSONSerialization.data(withJSONObject: ["request_id": UUID().uuidString, "reply": reply])
        return try JSONDecoder().decode(StudioLanNozzleMapping.self, from: data).replyFields
    }

    func testCompanionHotendReplyPreservesVersionsAndLegacyFallback() throws {
        let legacy = try decodedHotendReply([:])
        XCTAssertNil(legacy["version"])
        XCTAssertNil(legacy["errno"])
        XCTAssertEqual(StudioPrintHotendChoice.mapping(legacy, dynamic: false, requiredKeys: [0, 2], replacementTarget: nil), [1, -1, 16])
        XCTAssertNil(StudioPrintHotendChoice.mapping(legacy, dynamic: true, requiredKeys: [0, 2], replacementTarget: nil))
        for version in [0, 1] {
            let fields = try decodedHotendReply(["version": version, "errno": 0])
            XCTAssertEqual(fields["version"] as? Int, version)
            XCTAssertEqual(fields["errno"] as? Int, 0)
            let dynamic = version == 1
            XCTAssertEqual(StudioPrintHotendChoice.mapping(fields, dynamic: dynamic, requiredKeys: [0, 2], replacementTarget: nil), [1, -1, 16])
            XCTAssertNil(StudioPrintHotendChoice.mapping(fields, dynamic: !dynamic, requiredKeys: [0, 2], replacementTarget: nil))
            XCTAssertNil(StudioPrintHotendChoice.mapping(fields, dynamic: dynamic, requiredKeys: [1], replacementTarget: nil))
        }
    }

    func testCompanionHotendReplyRejectsErrorsAndMalformedFields() throws {
        let error = try decodedHotendReply(["errno": 7, "reason": "unavailable"])
        XCTAssertEqual(error["errno"] as? Int, 7)
        XCTAssertEqual(error["reason"] as? String, "unavailable")
        XCTAssertNil(StudioPrintHotendChoice.mapping(error, dynamic: false, requiredKeys: [0], replacementTarget: nil))
        let malformed: [Any] = [false, true, NSNull(), "0", "1", 0.5, [], [:], 4_294_967_296, -4_294_967_296, 2]
        for key in ["version", "errno"] {
            for value in malformed {
                for dynamic in [false, true] {
                    var reply: [String: Any] = ["version": dynamic ? 1 : 0, "errno": 0]
                    reply[key] = value
                    let fields = try decodedHotendReply(reply)
                    XCTAssertNotNil(fields[key], "\(key) \(value)")
                    XCTAssertNil(StudioPrintHotendChoice.mapping(fields, dynamic: dynamic, requiredKeys: [0], replacementTarget: nil),
                                 "\(key) \(value), dynamic \(dynamic)")
                }
            }
        }
    }

    func testCompanionHotendQueryRejectsMismatchedRequestID() async throws {
        let api = try client { _ in
            let reply: [String: Any] = ["result": "success", "version": 1, "mapping": [16]]
            let mapping: [String: Any] = ["request_id": UUID().uuidString, "reply": reply]
            return try (200, JSONSerialization.data(withJSONObject: ["mapping": mapping]))
        }
        defer { api.invalidate() }
        do {
            _ = try await api.lanNozzleMapping(requestID: UUID(), body: ["version": 1, "group_info": [] as [Any]])
            XCTFail("A different query's reply cannot select hotends")
        } catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse) }
    }

    func testVoidThatReturnsTheJobIsNotAVoid() async throws {
        let id = UUID()
        let data = try JSONSerialization.data(withJSONObject: ["job": remoteJobWire(id, "sent")])
        let api = try client { _ in (200, data) }
        defer { api.invalidate() }
        let outcome = try await api.voidLanPrint(id: id)
        guard case .job(let job) = outcome else { return XCTFail("A job means the POST arrived") }
        XCTAssertEqual(job.state, "sent")
    }

    // MARK: Review fixes

    /// Finding: the print sheet never got the controller, and the store
    /// never handed the Mac route a client. The real store now does, only
    /// while connected, and the shared gate reads its ledgers.
    func testControllerStoreHandsTheMacRouteItsOwnClientOnlyWhileConnected() async throws {
        let api = FakeMacAPI(), controllerID = UUID(), sessionID = UUID()
        var lan = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil, blocking_state: nil,
                                                 active: nil, printer_serial_sha256: printerSHA)
        api.healthControllerID = controllerID
        api.onStatus = {
            StudioControllerStatus(api_version: 1, controller_id: controllerID, session_id: sessionID,
                worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: [:], printer: nil, lan_print: lan)
        }
        let store = StudioControllerStore(credentials: StudioControllerMemoryCredentials(),
                                          persistence: StudioControllerMemoryPersistence(), makeClient: { _, _ in api })
        let link = StudioControllerRemotePrintLink(store)
        XCTAssertNil(store.remotePrintAPI, "Not connected: no client")
        XCTAssertFalse(link.remotePrintReadiness.isReady)

        let configuration = try StudioControllerTestFixture.configuration()
        await store.connect(configuration: configuration, token: "synthetic-controller-token", remember: false)
        XCTAssertEqual(store.phase, .connected)
        XCTAssertTrue(link.remotePrintAPI.map { $0 === api } == true, "The route uses the store's own client")
        XCTAssertEqual(link.remotePrintReadinessForPrinter(printerSHA),
                       .ready(controllerID: controllerID, sessionID: sessionID))
        XCTAssertNil(StudioPrintRouteGate.controllerLedgerBlocker(of: store))

        lan = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: UUID().uuidString,
                                             blocking_state: "sending", active: nil, printer_serial_sha256: printerSHA)
        await store.refresh()
        XCTAssertEqual(StudioPrintRouteGate.controllerLedgerBlocker(of: store),
                       "Your computer is still handling a print, or one needs checking first.",
                       "A direct print is refused while the Mac's own ledger has a job in flight")

        store.disconnect()
        XCTAssertNil(store.remotePrintAPI)
        XCTAssertNil(link.remotePrintAPI)
        XCTAssertEqual(link.remotePrintReadiness.reason, "Your computer isn't connected right now.")
        XCTAssertEqual(api.submits + api.uploads + api.lookups, 0, "Connecting sends nothing")
    }

    /// Finding: Mac-route jobs weren't tied to a controller. A job is now
    /// bound to the controller it was handed to; a different controller is
    /// never asked about it, so its 404 or void can't settle it.
    func testScopedLostReplySurvivesRelaunchAndNeverUsesAnotherPrinterLedger() async throws {
        let (root, folder, package) = try fixture(); defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        link.printerScopeDigest = printerSHA
        api.onSubmit = { _ in throw URLError(.networkConnectionLost) }
        api.onLookup = { self.macJob($0, "printing") }
        let sender = StudioLANPrinter(storageRoot: root)
        try await sender.startViaMac(request(package), link: link)
        let savedJob = try XCTUnwrap(try saved(root).last)
        XCTAssertEqual(savedJob.macPrinterScope, printerSHA)
        let roster = StudioPrinterRosterMemory(), additional = UUID()
        try StudioPrinterRosterSlot(id: additional, roster: roster).save(
            .init(name: "Workshop", host: "192.168.1.55", serial: "01P00C470100001"))
        func fleet(_ ledger: StudioLANPrinter) throws -> StudioPrinterFleet {
            func store(_ endpoints: any StudioPrinterEndpointStore) -> StudioDeviceStore {
                StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                                  makeTransport: { StudioUnavailableAutomaticTransport() })
            }
            let main = StudioPrinterMemoryEndpoint()
            try main.save(.init(name: "Main", host: "192.168.1.50", serial: "SYNTHETIC12345"))
            let printers = StudioPrinterFleet(first: store(main), roster: roster) { endpoint, _ in store(endpoint) }
            printers.recoveryPrinter = ledger
            return printers
        }
        let original = try fleet(sender)
        original.pick(additional)
        XCTAssertFalse(original.remove(additional))
        XCTAssertEqual(original.pickedID, additional)
        XCTAssertTrue(original.removalBlock(for: additional)?.contains("earlier print") == true)
        original.pick(StudioPrinterFleet.firstID)
        let restored = StudioLANPrinter(storageRoot: root)
        let reopened = try fleet(restored)
        XCTAssertTrue(reopened.pickedMember.first)
        XCTAssertFalse(reopened.remove(additional))
        XCTAssertEqual(try roster.read().slots.map(\.id), [additional])
        for wrong in [nil, String(repeating: "d", count: 64)] {
            link.printerScopeDigest = wrong
            let result = await restored.checkWithMac(savedJob.id, link: link)
            XCTAssertNotNil(result)
            XCTAssertEqual(api.lookups + api.voids + api.acknowledges, 0)
            XCTAssertNotNil(restored.blockingJob)
        }
        link.printerScopeDigest = printerSHA
        _ = await restored.checkWithMac(savedJob.id, link: link)
        XCTAssertEqual(restored.jobs.last?.state, .printing)
        XCTAssertEqual(api.lookups, 1)
        XCTAssertEqual(api.submits, 1)
        XCTAssertTrue(reopened.remove(additional))
        XCTAssertTrue(try roster.read().slots.isEmpty)
        XCTAssertTrue(reopened.pickedMember.first)
    }

    func testMacRouteJobIsOnlyReadVoidedOrAcknowledgedOnTheControllerThatTookIt() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        api.onSubmit = { _ in throw URLError(.networkConnectionLost) }
        api.onLookup = { _ in throw StudioControllerError.notFound }
        api.onVoid = { _ in .voided }
        var created: UUID?
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })
        let id = try XCTUnwrap(created)
        XCTAssertEqual(printer.jobs.last?.macControllerID, link.controllerID)
        XCTAssertEqual(try saved(root).last?.macControllerID, link.controllerID, "Recorded with the job")

        // Re-paired before any read: the new controller is never asked.
        link.pair(controller: UUID())
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(api.lookups, 0, "No GET to a different controller")
        XCTAssertFalse(printer.missingOnMac.contains(id), "Another controller's 404 is never evidence")
        let check = await printer.checkWithMac(id, link: link)
        XCTAssertTrue(check?.contains("different Mac than the one paired") == true)
        let void = await printer.markNotSentViaMac(id, link: link)
        XCTAssertNil(void, "Nothing to void: the Mac that took it never said it lacks the job")
        XCTAssertEqual(api.lookups + api.voids, 0)
        XCTAssertEqual(printer.jobs.last?.state, .uncertain)
        XCTAssertEqual(printer.blockingJob?.id, id, "Still blocks until the owner checks the printer")

        // A stale status of the same controller doesn't stand in for it either.
        let other = FakeMacLink()
        other.remotePrintStatusIsFresh = false
        let stale = await printer.checkWithMac(id, link: other)
        XCTAssertEqual(stale, "Couldn't reach the computer that took this print. Nothing was sent again.")

        // The owner's explicit check settles it here; the record is kept.
        printer.acknowledge(id, link: link)
        let job = try XCTUnwrap(printer.jobs.first { $0.id == id })
        XCTAssertNil(printer.blockingJob)
        XCTAssertEqual(job.state, .uncertain, "Nothing is claimed about the print")
        XCTAssertTrue(job.acknowledged && job.settledOnIPad)
        XCTAssertFalse(job.wantsMacLookup)
        XCTAssertTrue(job.detail?.contains("dismissed this on the iPad") == true)
        XCTAssertEqual(try saved(root).last?.settledOnIPad, true, "Durable, and still in the history")
        XCTAssertEqual(api.submits, 1, "Never resent")
    }

    /// Finding: a Mac-reported outcome whose Mac record disappeared blocked
    /// every print forever. The same Mac's "no record" (confirmed by a read)
    /// now lets the owner dismiss it after checking the printer.
    func testMacOutcomeWhoseRecordDisappearsIsSettledHereOnlyAfterTheOwnersCheck() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        api.onSubmit = { submission in
            StudioLanPrintReceipt(job: self.macJob(submission.jobID, "attention", error: "printer_busy"), created: true)
        }
        var created: UUID?
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })
        let id = try XCTUnwrap(created)
        XCTAssertTrue(printer.jobs.last?.needsMacAcknowledgement == true)
        printer.acknowledge(id, link: link)
        XCTAssertEqual(printer.blockingJob?.id, id, "While the Mac has it, only the Mac clears it")

        // The Mac answers the acknowledgement with 404 and the GET agrees.
        api.onAcknowledge = { _ in throw StudioLanPrintFailure.refused(status: 404, code: "not_found") }
        api.onLookup = { _ in throw StudioControllerError.notFound }
        let message = await printer.acknowledgeViaMac(id, link: link)
        XCTAssertTrue(message?.contains("dismiss it here") == true)
        XCTAssertEqual(api.lookups, 1, "A 404 is confirmed by a read of the same Mac")
        var job = try XCTUnwrap(printer.jobs.last)
        XCTAssertTrue(job.macRecordMissing)
        XCTAssertEqual(job.state, .attention, "The Mac's last word is kept")
        XCTAssertTrue(job.reason?.contains("no longer has a record") == true)
        XCTAssertTrue(job.reason?.contains("The printer was busy.") == true)
        XCTAssertEqual(printer.blockingJob?.id, id, "Never cleared silently")
        XCTAssertNotNil(printer.macSettlesHereReason(job, link: link))

        printer.acknowledge(id)
        job = try XCTUnwrap(printer.jobs.last)
        XCTAssertNil(printer.blockingJob)
        XCTAssertEqual(job.state, .attention)
        XCTAssertTrue(job.acknowledged && job.settledOnIPad)
        XCTAssertEqual(try saved(root).count, 1, "History kept")
        XCTAssertEqual(api.submits, 1)

        // An unconfirmed start whose record vanished is read the same way.
        api.onSubmit = { submission in StudioLanPrintReceipt(job: self.macJob(submission.jobID, "unconfirmed"), created: true) }
        created = nil
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })
        let second = try XCTUnwrap(created)
        _ = await printer.checkWithMac(second, link: link)
        XCTAssertTrue(printer.jobs.last?.macRecordMissing == true)
        XCTAssertEqual(printer.jobs.last?.state, .unconfirmed)
        XCTAssertEqual(printer.blockingJob?.id, second)
    }

    func testAcknowledgementRefusedWithA404ButFoundOnReadIsNotARecordLoss() async throws {
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        api.onSubmit = { submission in StudioLanPrintReceipt(job: self.macJob(submission.jobID, "uncertain"), created: true) }
        var created: UUID?
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })
        let id = try XCTUnwrap(created)
        api.onAcknowledge = { _ in throw StudioLanPrintFailure.refused(status: 404, code: "not_found") }
        api.onLookup = { id in self.macJob(id, "uncertain") }
        let message = await printer.acknowledgeViaMac(id, link: link)
        XCTAssertEqual(message, "Your computer didn't record the check. Try again.")
        let job = try XCTUnwrap(printer.jobs.last)
        XCTAssertFalse(job.macRecordMissing)
        XCTAssertNil(printer.macSettlesHereReason(job, link: link))
        XCTAssertEqual(printer.blockingJob?.id, id)
    }

    /// Finding: the Mac route never checked that the Mac's printer is the
    /// printer the filaments were matched against.
    func testMacRouteNeedsTheMacsPrinterToBeThePrinterTheFilamentsWereMatchedAgainst() async throws {
        let link = FakeMacLink()
        XCTAssertEqual(link.remotePrintReadinessForPrinter(printerSHA),
                       .ready(controllerID: link.controllerID, sessionID: link.sessionID))
        XCTAssertEqual(link.remotePrintReadinessForPrinter(nil).reason,
                       "Polyform Slicer doesn't know which printer the filaments were matched against. Open the printer on the Device tab, then open this sheet again.")
        let otherPrinter = StudioRemotePrintPolicy.printerSerialSHA256("01P00C470100002")
        XCTAssertEqual(link.remotePrintReadinessForPrinter(otherPrinter).reason,
                       "Your computer prints to a different printer than the one the filaments were matched against.")
        let silent = FakeMacLink(lan: StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
                                                                     blocking_state: nil, active: nil))
        XCTAssertEqual(silent.remotePrintReadinessForPrinter(printerSHA).reason,
                       "Your computer didn't say which printer it prints to, so Polyform Slicer can't check that it's this printer. Update Polyform Slicer Companion on your computer.")
        XCTAssertTrue(silent.remotePrintReadiness.isReady, "The controller itself is fine; only the printer is unknown")
        let off = FakeMacLink(lan: StudioControllerLanPrintStatus(enabled: false, helper: "ready", blocking_job_id: nil,
                                                                  blocking_state: nil, active: nil, printer_serial_sha256: printerSHA))
        XCTAssertEqual(off.remotePrintReadinessForPrinter(printerSHA).reason,
                       "Printing through your computer is turned off on the computer.", "The controller's own state is reported first")

        // A print matched against another printer is refused before anything is recorded.
        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        var mismatched = request(package); mismatched.printerSerialSHA256 = otherPrinter
        do { try await printer.startViaMac(mismatched, link: link); XCTFail("Another printer") }
        catch { XCTAssertEqual((error as? LocalizedError)?.errorDescription,
                               "Your computer prints to a different printer than the one the filaments were matched against.") }
        do { try await printer.startViaMac(request(package), link: silent); XCTFail("Unknown printer") }
        catch { XCTAssertTrue((error as? LocalizedError)?.errorDescription?.contains("didn't say which printer") == true) }
        XCTAssertTrue(printer.jobs.isEmpty)
        XCTAssertEqual(link.fake.uploads + silent.fake.uploads, 0)

        // The printer changes while the package goes up: not handed over.
        let moving = FakeMacLink()
        moving.fake.onUpload = { _, _, _, _ in
            moving.remotePrintStatus = StudioControllerStatus(api_version: 1, controller_id: moving.controllerID,
                session_id: moving.sessionID, worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: [:],
                printer: nil, lan_print: StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
                    blocking_state: nil, active: nil, printer_serial_sha256: otherPrinter))
        }
        try await printer.startViaMac(request(package), link: moving)
        XCTAssertEqual(printer.jobs.last?.state, .failed)
        XCTAssertTrue(printer.jobs.last?.reason?.contains("different printer") == true)
        XCTAssertEqual(moving.fake.submits, 0, "No POST")
    }

    func testStatusLanPrintCarriesTheMacsPrinterOnlyAsADigest() throws {
        let good = try XCTUnwrap(try status("{\"enabled\":true,\"helper\":\"ready\",\"blocking_job_id\":null,\"printer_serial_sha256\":\"\(printerSHA)\"}").lan_print)
        XCTAssertEqual(good.printer_serial_sha256, printerSHA)
        XCTAssertFalse(good.unreadable)
        let none = try XCTUnwrap(try status("{\"enabled\":true,\"helper\":\"ready\",\"blocking_job_id\":null,\"printer_serial_sha256\":null}").lan_print)
        XCTAssertNil(none.printer_serial_sha256)
        XCTAssertFalse(none.unreadable, "null: the Mac doesn't name one; the route then isn't offered")
        let idle = try XCTUnwrap(try status("{\"enabled\":true,\"helper\":\"ready\",\"blocking_job_id\":null}").lan_print)
        XCTAssertFalse(idle.blocks, "blocking_job_id present as null is the agreed 'nothing in flight'")
        XCTAssertNil(idle.printer_serial_sha256)
    }

    /// Finding: the iPad stopped following before the Mac's own longest job
    /// life and left no way to check again.
    func testFollowingOutlastsTheMacsLongestJobAndTheOwnerCanCheckAgain() async throws {
        // lan_print.py: UPLOAD_DEADLINE 15 min + RESULT_DEADLINE 60 s + WATCH_DEADLINE 25 min + 60 s.
        XCTAssertEqual(StudioRemotePrintPolicy.macJobLifetime, 15 * 60 + 60 + 25 * 60 + 60)
        XCTAssertGreaterThan(StudioRemotePrintPolicy.macFollowWindow, StudioRemotePrintPolicy.macJobLifetime)

        let (root, folder, package) = try fixture()
        defer { cleanUp(root, folder) }
        let link = FakeMacLink(), api = link.fake
        let printer = StudioLANPrinter(storageRoot: root, macPollDelay: { _ in await Task.yield() })
        api.onSubmit = { submission in StudioLanPrintReceipt(job: self.macJob(submission.jobID, "sent"), created: true) }
        api.onLookup = { _ in throw URLError(.notConnectedToInternet) }
        var created: UUID?
        try await printer.startViaMac(request(package), link: link, created: { created = $0 })
        let id = try XCTUnwrap(created)
        XCTAssertEqual(printer.macFollowingJob, id)
        await settle("Following ends without an answer (bounded)") { printer.macFollowingJob == nil }
        XCTAssertEqual(printer.jobs.last?.state, .sent, "Still sent: nothing is assumed")
        XCTAssertEqual(printer.blockingJob?.id, id)
        XCTAssertTrue(printer.jobs.last?.wantsMacLookup == true, "So the sheet offers Check again")

        api.onLookup = { id in self.macJob(id, "unconfirmed") }
        let message = await printer.checkWithMac(id, link: link)
        XCTAssertNil(message)
        XCTAssertEqual(printer.jobs.last?.state, .unconfirmed, "Check again reads the Mac's later state")
        XCTAssertTrue(printer.jobs.last?.needsMacAcknowledgement == true)
        XCTAssertEqual(api.submits, 1, "Never resent")
    }

    /// Finding: jobReason mapped codes the Mac never sends. Every job error
    /// code the controller writes or passes through reads as plain English.
    func testEveryJobErrorTheMacWritesReadsAsPlainEnglish() {
        // controller/server/lan_print.py
        let server = ["controller_restarted", "helper_stopped", "upload_timeout", "result_timeout", "watch_timeout",
                      "helper_write_failed", "helper_protocol_error", "printer_status_stale", "printer_action_unresolved",
                      "printer_refused", "printer_reply_unknown", "printer_link_unavailable", "not_sent"]
        // controller/printer-link: PrintLinkEngine, PrinterSession, LinkConfiguration, ArtifactUploader
        let helper = ["busy", "artifact_missing", "artifact_invalid", "credential_unavailable", "certificate_chain_unavailable",
                      "invalid_credential", "trust_unavailable", "printer_unreachable", "tls_rejected", "local_network_denied",
                      "keepalive_timeout", "protocol_rejected", "connection_closed", "connection_lost", "authentication_rejected",
                      "subscription_rejected", "printer_busy", "invalid_mapping", "mapped_ams_missing", "session_changed",
                      "go_expired", "go_rejected", "send_failed", "token_unavailable", "artifact_changed", "artifact_unreadable",
                      "upload_failed", "upload_timeout", "upload_cancelled", "upload_busy", "upload_certificate_rejected",
                      "upload_connection_failed", "upload_remote_rejected", "upload_remote_rejected_partial_file_possible",
                      "upload_data_failed_partial_file_possible", "upload_integrity_mismatch"]
        for code in server + helper {
            let text = StudioRemotePrintText.jobReason(code)
            XCTAssertNotNil(text, code)
            XCTAssertFalse(text?.hasPrefix("Your computer reported:") == true, "\(code) falls back to the raw code")
        }
        XCTAssertEqual(StudioRemotePrintText.jobReason("printer_refused"), "The printer refused the print.")
        XCTAssertEqual(StudioRemotePrintText.jobReason("helper_stopped"), "The printer link on your computer stopped.")
        XCTAssertEqual(StudioRemotePrintText.jobReason("printer_link_unavailable"), "The printer link on your computer isn't running.")
        XCTAssertTrue(StudioRemotePrintText.jobReason("upload_remote_rejected_partial_file_possible")?.contains("printer storage") == true)
        XCTAssertFalse(StudioRemotePrintText.jobReason("upload_cancelled")?.contains("Part of the file") == true)
        XCTAssertEqual(StudioRemotePrintText.jobReason("something_new"), "Your computer reported: something new.", "Generic fallback kept")
        XCTAssertNil(StudioRemotePrintText.jobReason(nil))
        XCTAssertNil(StudioRemotePrintText.jobReason(""))
        // Never claims an outcome: the same code can end a job failed, uncertain or unconfirmed.
        for code in ["controller_restarted", "helper_stopped", "result_timeout", "printer_reply_unknown", "helper_write_failed"] {
            let text = StudioRemotePrintText.jobReason(code) ?? ""
            XCTAssertFalse(text.localizedCaseInsensitiveContains("nothing was"), code)
            XCTAssertFalse(text.localizedCaseInsensitiveContains("printed"), code)
        }
    }

    // MARK: Fixtures

    private static let packageBytes = Data("synthetic package for the Mac route".utf8)

    private func fixture() throws -> (root: URL, folder: URL, package: StudioPrintPackage) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("remote-print-\(UUID().uuidString)")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-package-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("plate.gcode.3mf")
        try Self.packageBytes.write(to: file)
        let hash = SHA256.hash(data: Self.packageBytes).map { String(format: "%02x", $0) }.joined()
        let source = String(repeating: "a", count: 40)
        let receipt: [String: Any] = ["schema_version": 1, "structurally_verified": true, "physical_print_qualified": false,
            "revision": 7, "source_sha": source, "archive_sha256": hash, "gcode_sha256": String(repeating: "b", count: 64),
            "path": file.path]
        return (root, folder, try StudioPrintPackage(path: file.path, receipt: receipt, expectedRevision: 7, sourceCommit: source))
    }

    private func cleanUp(_ urls: URL...) { urls.forEach { try? FileManager.default.removeItem(at: $0) } }

    private func request(_ package: StudioPrintPackage) -> StudioLANPrinter.Request {
        StudioLANPrinter.Request(package: package, taskName: "Benchy", plateIndex: 1, amsMapping: [0, -1],
            amsMapping2: [["ams_id": 0, "slot_id": 0], ["ams_id": 255, "slot_id": 255]], nozzleMapping: nil, useAMS: true,
            bedLeveling: 2, flowCalibration: 2, nozzleOffsetCalibration: 0, timelapse: false, printerSerialSHA256: printerSHA, printerModel: "Bambu Lab H2C",
            feedEvidence: .init(feeds: [.init(index: 0, ams_id: 0, slot_id: 0, physical: 0, material: "PLA", color: "#C0FFEE")],
                                tools: [.init(id: 0, diameter_um: 400)]))
    }

    private func saved(_ root: URL) throws -> [StudioLANPrintJob] {
        try JSONDecoder().decode([StudioLANPrintJob].self,
            from: Data(contentsOf: root.appendingPathComponent("StudioLANPrint").appendingPathComponent("jobs.json")))
    }

    private func macJob(_ id: UUID, _ state: String, acknowledged: Bool = false, error: String? = nil,
                        file: String? = nil) -> StudioLanPrintJob {
        StudioLanPrintJob(job_id: id, state: state, stage: nil, upload_bytes: nil, total_bytes: nil, printer_file: file,
                          error: error, acknowledged: acknowledged)
    }

    private func submissionFixture(nozzleMapping: [Int]?) -> StudioLanPrintSubmission {
        StudioLanPrintSubmission(jobID: UUID(), controllerID: UUID(), sessionID: UUID(), artifactID: UUID(),
            artifactSHA256: String(repeating: "c", count: 64), artifactByteCount: 815_313, plateIndex: 1, taskName: "Benchy",
            bedLeveling: 2, flowCalibration: 2, nozzleOffsetCalibration: 0, timelapse: false, useAMS: true,
            amsMapping: [0, -1], amsMapping2: [["ams_id": 0, "slot_id": 0], ["ams_id": 255, "slot_id": 255]],
            nozzleMapping: nozzleMapping)
    }

    private func status(_ lanPrint: String?) throws -> StudioControllerStatus {
        let extra = lanPrint.map { ",\"lan_print\":" + $0 } ?? ""
        let json = "{\"api_version\":1,\"controller_id\":\"\(UUID().uuidString)\",\"session_id\":\"\(UUID().uuidString)\"," +
            "\"worker\":{\"connected\":true,\"heartbeat_age_seconds\":1},\"capabilities\":{}" + extra + "}"
        return try StudioControllerCoding.decoder().decode(StudioControllerStatus.self, from: Data(json.utf8))
    }

    private func client(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) throws -> StudioControllerClient {
        let id = UUID().uuidString
        RemotePrintProtocolRegistry.shared.add(id, handler)
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [RemotePrintURLProtocol.self]
        session.httpAdditionalHeaders = ["X-Remote-Print-Test": id]
        return try StudioControllerClient(configuration: StudioControllerTestFixture.configuration(),
                                          token: "synthetic-controller-token", sessionConfiguration: session)
    }

    /// Lets the main-actor follower run; fails if it never gets there.
    private func settle(_ what: String, _ condition: () -> Bool) async {
        var spins = 0
        while !condition() && spins < 20_000 { await Task.yield(); spins += 1 }
        XCTAssertTrue(condition(), what)
    }
}

// MARK: - Fakes

/// The printer the synthetic filament mapping was read from.
private let printerSHA = StudioRemotePrintPolicy.printerSerialSHA256("01P00C470100001")

@MainActor final class FakeMacLink: StudioRemotePrintLink {
    let controllerID = UUID(), sessionID = UUID()
    var remotePrintStatus: StudioControllerStatus?
    var remotePrintStatusIsFresh = true
    let fake = FakeMacAPI()
    var proofAllowed = true
    var printerScopeDigest: String?
    let proofGeneration = UUID()
    var proofSubscription = UUID()
    var proofSerial = printerSHA
    var proofModel: String? = "O1C2"
    var proofProduct: String?
    var verifiedProduct = false
    var verifiedRack: StudioRackPrinter?
    func remoteRackPrintModelProof(for printer: StudioRackPrinter) -> StudioRemotePrintModelProof? {
        verifiedRack == printer ? remotePrintModelProof : nil
    }
    var remotePrintModelProof: StudioRemotePrintModelProof? {
        guard proofAllowed else { return nil }
        return .init(controllerID: controllerID, controllerSession: sessionID,
                     connectionGeneration: proofGeneration, printerSerialSHA256: proofSerial,
                     printerSubscription: proofSubscription, printerModel: proofModel, printerProduct: proofProduct,
                     verifiedH2CProduct: verifiedProduct)
    }
    /// false: the controller is not connected, so there is no client.
    var connected = true
    var remotePrintAPI: (any StudioControllerAPI)? { connected ? fake : nil }

    init(lan: StudioControllerLanPrintStatus? = StudioControllerLanPrintStatus(enabled: true, helper: "ready",
            blocking_job_id: nil, blocking_state: nil, active: nil, printer_serial_sha256: printerSHA, feed_review: 1)) {
        remotePrintStatus = StudioControllerStatus(api_version: 1, controller_id: controllerID, session_id: sessionID,
            worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: [:], printer: nil, lan_print: lan)
    }

    /// The owner paired Studio with another (or a reinstalled) controller.
    func pair(controller: UUID) {
        remotePrintStatus = StudioControllerStatus(api_version: 1, controller_id: controller, session_id: UUID(),
            worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: [:], printer: nil,
            lan_print: remotePrintStatus?.lan_print)
    }
}

@MainActor final class FakeMacAPI: StudioControllerAPI {
    var printSubmissionRoute: StudioUsageSharing.Route = .unknown
    var onUpload: (URL, UUID, String, Int64) throws -> Void = { _, _, _, _ in }
    var onSubmit: (StudioLanPrintSubmission) throws -> StudioLanPrintReceipt = { _ in throw URLError(.timedOut) }
    var onLookup: (UUID) throws -> StudioLanPrintJob = { _ in throw StudioControllerError.notFound }
    var onVoid: (UUID) throws -> StudioLanPrintVoidOutcome = { _ in throw StudioControllerError.unavailable }
    var onAcknowledge: (UUID) throws -> StudioLanPrintJob = { _ in throw StudioControllerError.unavailable }
    private(set) var uploads = 0, submits = 0, lookups = 0, voids = 0, acknowledges = 0

    func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact {
        uploads += 1
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "Uploads a verified copy of the package")
        try onUpload(file, id, sha256, byteCount)
        return StudioControllerArtifact(artifact_id: id, sha256: sha256, byte_count: byteCount)
    }
    func submitLanPrint(_ submission: StudioLanPrintSubmission) async throws -> StudioLanPrintReceipt {
        submits += 1
        return try onSubmit(submission)
    }
    func lanPrint(id: UUID) async throws -> StudioLanPrintJob { lookups += 1; return try onLookup(id) }
    func voidLanPrint(id: UUID) async throws -> StudioLanPrintVoidOutcome { voids += 1; return try onVoid(id) }
    func acknowledgeLanPrint(id: UUID) async throws -> StudioLanPrintJob { acknowledges += 1; return try onAcknowledge(id) }

    /// Set to let a real StudioControllerStore connect through this fake.
    var healthControllerID: UUID?
    var onStatus: () throws -> StudioControllerStatus = { throw StudioControllerError.unavailable }
    func health() async throws -> StudioControllerHealth {
        guard let healthControllerID else { throw StudioControllerError.unavailable }
        return StudioControllerHealth(api_version: 1, controller_id: healthControllerID, ok: true)
    }
    func status() async throws -> StudioControllerStatus { try onStatus() }
    func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
    func printReviewContract() async throws -> StudioControllerPrintReviewContract { throw StudioControllerError.unavailable }
    func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview { throw StudioControllerError.unavailable }
    func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference,
                                   clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh { throw StudioControllerError.unavailable }
    func printReview(id: UUID) async throws -> StudioControllerPrintReview { throw StudioControllerError.unavailable }
    func job(id: UUID) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
    func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
    func invalidate() {}
}

private struct RemotePrintRequest: Sendable {
    let method: String
    let path: String
    let contentType: String?
    let body: Data
}

private final class RemotePrintRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [RemotePrintRequest] = []
    func record(_ request: URLRequest) {
        let value = RemotePrintRequest(method: request.httpMethod ?? "", path: request.url?.path ?? "",
                                       contentType: request.value(forHTTPHeaderField: "Content-Type"), body: remotePrintBody(request))
        lock.lock(); stored.append(value); lock.unlock()
    }
    var requests: [RemotePrintRequest] { lock.lock(); defer { lock.unlock() }; return stored }
    var count: Int { requests.count }
}

private final class RemotePrintProtocolRegistry: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)
    static let shared = RemotePrintProtocolRegistry()
    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]
    func add(_ id: String, _ handler: @escaping Handler) { lock.lock(); handlers[id] = handler; lock.unlock() }
    func handler(_ id: String) -> Handler? { lock.lock(); defer { lock.unlock() }; return handlers[id] }
}

private final class RemotePrintURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let id = request.value(forHTTPHeaderField: "X-Remote-Print-Test"),
                  let handler = RemotePrintProtocolRegistry.shared.handler(id), let url = request.url else { throw URLError(.badURL) }
            let (code, data) = try handler(request)
            var headers = ["Content-Type": "application/json; charset=utf-8"]
            let parts = url.path.split(separator: "/")
            if parts.count > 3, parts[1] == "printers", request.httpMethod == "GET", !data.isEmpty {
                headers["X-Polyform-Printer-Scope"] = String(parts[2])
            }
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

/// The Mac's job as /v1/lan-prints sends it (Python floats for the times).
private func remoteJobWire(_ id: UUID, _ state: String) -> [String: Any] {
    ["job_id": id.uuidString.lowercased(), "state": state, "stage": NSNull(), "upload_bytes": 0, "total_bytes": 815_313,
     "printer_file": NSNull(), "error": NSNull(), "acknowledged": false, "created_at": 1792252800.0,
     "updated_at": 1792252800.0, "events": [] as [Any]]
}

private func remotePrintBody(_ request: URLRequest) -> Data {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open(); defer { stream.close() }
    var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
    while data.count <= 65_536 {
        let count = stream.read(&bytes, maxLength: bytes.count)
        if count <= 0 { break }
        data.append(contentsOf: bytes.prefix(count))
    }
    return data
}
