import Foundation
import XCTest
@testable import Studio

final class StudioH2CObservedInventoryTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private let selection = [StudioH2CObservedMaterialSelection(materialIndex: 0, amsID: 0, trayID: 3)]

    private struct Rig {
        var reducer = StudioPrinterTelemetryReducer()
        var binding = StudioH2CObservationBinding(deviceKey: "OFFLINE_FIXTURE_ONLY", transportSessionID: UUID(),
                                                 selectionGeneration: 1, connectionGeneration: 2)
        var inventory: StudioH2CObservedInventory
        init() { inventory = .init(binding: binding) }
    }

    private func receipt(_ seconds: Double) -> StudioH2CObservationReceipt {
        .init(receivedAt: epoch.addingTimeInterval(seconds), receivedUptime: 100 + seconds)
    }
    private func context(_ rig: Rig) -> StudioH2CReviewContext {
        .init(deviceKey: rig.binding.deviceKey, selectionGeneration: rig.binding.selectionGeneration,
              connectionGeneration: rig.binding.connectionGeneration, statusGeneration: rig.inventory.statusGeneration,
              inventoryGeneration: rig.inventory.inventoryGeneration, projectRevision: 5,
              archiveSHA256: String(repeating: "a", count: 64), gcodeSHA256: String(repeating: "b", count: 64),
              sliceSHA256: String(repeating: "c", count: 64))
    }
    private func nozzle(_ overrides: [String: Any] = [:], remove: [String] = []) -> [String: Any] {
        var value: [String: Any] = ["id": 17, "diameter": 0.4, "type": "HS01", "stat": 0,
                                  "wear": 0, "fila_id": "GFA00", "color_m": "FF0000FF"]
        for (key, update) in overrides { value[key] = update }
        for key in remove { value.removeValue(forKey: key) }
        return value
    }
    private func ams(_ info: String = "3", id: Int = 0, tray: Int = 3,
                     unitFlags: String = "1", trayFlags: String = "8") -> [String: Any] {
        ["ams_exist_bits": unitFlags, "tray_exist_bits": trayFlags,
         "ams": [["id": String(id), "info": info,
                  "tray": [["id": String(tray), "tray_info_idx": "GFA00", "tray_color": "FF0000FF"]]]]]
    }
    private func full(_ overrides: [String: Any] = [:]) -> [String: Any] {
        var value: [String: Any] = ["command": "push_status", "msg": 0, "mc_percent": 0,
            "fun": "1000000000000000", "ams": ams(),
            "device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                       "nozzle": ["info": [nozzle()]]]]
        for (key, update) in overrides { value[key] = update }
        return value
    }
    @discardableResult
    private func feed(_ rig: inout Rig, _ root: [String: Any], at seconds: Double) throws -> StudioPrinterSnapshot? {
        let snapshot = try rig.reducer.consume(JSONSerialization.data(withJSONObject: root))
        if let event = rig.reducer.latestH2CEvent {
            try rig.inventory.consume(event, receipt: receipt(seconds), binding: rig.binding)
        }
        return snapshot
    }
    private func seed(_ report: [String: Any]? = nil) throws -> Rig {
        var rig = Rig()
        try feed(&rig, ["print": report ?? full()], at: 0)
        try feed(&rig, ["info": ["command": "get_version", "module": [["name": "ota", "sw_ver": "OFFLINE_FIXTURE_ONLY"]]]], at: 0)
        return rig
    }
    private func project(_ rig: Rig, at seconds: Double = 0,
                         selections: [StudioH2CObservedMaterialSelection]? = nil) throws -> StudioH2CInventoryProjection {
        try rig.inventory.project(selections: selections ?? selection, reviewed: context(rig), current: context(rig), now: receipt(seconds))
    }
    // The slice, idle, target, calibration and switch values below are ONLY
    // synthetic prerequisites for offline preflight. They are never inferred
    // from firmware/model labels or device.nozzle state/src_id/tar_id.
    private func fixtureOnlyInputs(_ projection: StudioH2CInventoryProjection,
                                   dynamic: Bool = false, flow: StudioH2CNozzleFlow = .standard) -> StudioH2CMappingInputs {
        .init(context: projection.context, statusObservedAt: projection.statusObservedAt,
              inventoryObservedAt: projection.inventoryObservedAt, firmware: projection.firmware,
              rackSupported: projection.rackSupported, dynamicMapping: .known(dynamic),
              trackSwitchInstalled: .known(true), trackSwitchReady: .known(true), nozzleSystemIdle: .known(true),
              replacementTarget: .known(nil), materials: projection.materials,
              logicalNozzles: [.init(materialIndex: 0, groupID: 2, extruder: .right, diameter: 0.4, flow: flow)],
              filamentChangeSequence: [0, 0], physicalNozzles: projection.physicalNozzles,
              calibration: 2, extrudeCalibrationManualMode: 1)
    }
    private func request(_ inputs: StudioH2CMappingInputs, at seconds: Double = 0) throws -> StudioH2CMappingRequest {
        try StudioH2CMappingPreflight.makeOfflineRequest(inputs: inputs, current: inputs.context, sequenceID: "42",
                                                        now: receipt(seconds).receivedAt)
    }
    private func reject<T>(_ expected: StudioH2CMappingError, file: StaticString = #filePath, line: UInt = #line,
                           _ operation: () throws -> T) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? StudioH2CMappingError, expected, file: file, line: line)
        }
    }

    // A1: Actual incoming report -> normalized inventory -> unchanged builder.
    func testRealReducerProjectsReportedNamespaceIntoFixtureOnlyV0Request() throws {
        let rig = try seed(), projection = try project(rig)
        XCTAssertEqual(projection.materials[0].slot.amsID, 0)
        XCTAssertEqual(projection.materials[0].slot.slotID, 3)
        XCTAssertEqual(projection.materials[0].slot.boundPhysicalExtruders, .known([0]))
        XCTAssertEqual(projection.materials[0].slot.present, .known(true))
        let candidate = try request(fixtureOnlyInputs(projection))
        let body = try XCTUnwrap((JSONSerialization.jsonObject(with: candidate.json) as? [String: Any])?["print"] as? [String: Any])
        XCTAssertEqual((body["ams_mapping"] as? [Int])?[1], 3)
        XCTAssertEqual((body["fila_info"] as? [[String: Any]])?.first?["direction"] as? Int, 2)
        XCTAssertEqual((body["nozzle_info"] as? [[String: Any]])?.first?["pos"] as? Int, 17)
        XCTAssertFalse(projection.readyToPrint); XCTAssertFalse(projection.transportAuthorized)
        XCTAssertFalse(candidate.readyToPrint); XCTAssertFalse(candidate.transportAuthorized)
        XCTAssertFalse(StudioH2CMappingRequest.unresolvedGates.isEmpty)
    }

    // A2: Every domain keeps its own original receipt across unrelated traffic.
    func testProgressVersionAndAcknowledgementsNeverRenewOldInventory() throws {
        var rig = try seed()
        let generation = rig.inventory.inventoryGeneration
        let inventoryAt = try project(rig).inventoryObservedAt
        try feed(&rig, ["print": ["command": "push_status", "msg": 1, "mc_percent": 20]], at: 20)
        XCTAssertTrue(rig.reducer.acceptedStatusUpdate)
        try feed(&rig, ["info": ["command": "get_version", "module": [["name": "ota", "sw_ver": "OFFLINE_FIXTURE_ONLY"]]]], at: 29)
        XCTAssertFalse(rig.reducer.acceptedStatusUpdate)
        try feed(&rig, ["print": ["command": "push_status", "msg": 1]], at: 29)
        XCTAssertFalse(rig.reducer.acceptedStatusUpdate)
        try feed(&rig, ["print": ["command": "push_status", "msg": 0, "result": "success"]], at: 29)
        XCTAssertFalse(rig.reducer.acceptedStatusUpdate)
        XCTAssertEqual(rig.inventory.inventoryGeneration, generation)
        XCTAssertEqual(rig.inventory.ams.receipt, receipt(0))
        XCTAssertEqual(rig.inventory.nozzles.receipt, receipt(0))
        XCTAssertEqual(rig.inventory.extruders.receipt, receipt(0))
        XCTAssertEqual(rig.inventory.rackSupported.receipt, receipt(0))
        XCTAssertEqual(rig.inventory.firmware.receipt, receipt(29))
        XCTAssertEqual(try project(rig, at: 30).inventoryObservedAt, inventoryAt)
        reject(.staleTelemetry) { try project(rig, at: 30.001) }
        reject(.staleTelemetry) { try project(rig, at: 31) }
    }

    func testNewInventoryCannotBorrowOldFirmwareOrCapabilityAge() throws {
        var rig = try seed()
        try feed(&rig, ["print": full()], at: 29)
        XCTAssertEqual(rig.inventory.firmware.receipt, receipt(0))
        reject(.staleTelemetry) { try project(rig, at: 31) }
        try feed(&rig, ["info": ["command": "get_version", "module": [["name": "ota", "sw_ver": "OFFLINE_FIXTURE_ONLY"]]]], at: 31)
        XCTAssertNoThrow(try project(rig, at: 31))
        // Wall-clock and monotonic freshness are both mandatory.
        let reviewed = context(rig)
        reject(.staleTelemetry) {
            try rig.inventory.project(selections: selection, reviewed: reviewed, current: reviewed,
                now: .init(receivedAt: epoch.addingTimeInterval(31), receivedUptime: 162))
        }
    }

    func testDelayedReducerDeliveryUsesOriginalCallbackReceipt() throws {
        var rig = Rig()
        // The UI/reducer delivery is delayed until t20. The caller forwards the
        // original t0 callback receipt rather than restamping at delivery.
        _ = try rig.reducer.consume(JSONSerialization.data(withJSONObject: ["print": full()]))
        try rig.inventory.consume(XCTUnwrap(rig.reducer.latestH2CEvent), receipt: receipt(0), binding: rig.binding)
        try feed(&rig, ["info": ["command": "get_version", "module": [["name": "ota", "sw_ver": "OFFLINE_FIXTURE_ONLY"]]]], at: 20)
        XCTAssertEqual(try project(rig, at: 20).inventoryObservedAt, epoch)
        XCTAssertEqual(rig.inventory.ams.receipt, receipt(0))
        reject(.staleTelemetry) { try project(rig, at: 31) }
    }

    func testReceiptRejectsFutureNonfiniteAndBackwardAxesWithoutMutation() throws {
        let rig = try seed(), reviewed = context(rig)
        for invalid in [receipt(-1), .init(receivedAt: epoch, receivedUptime: .infinity),
                        .init(receivedAt: Date(timeIntervalSince1970: .infinity), receivedUptime: 100),
                        .init(receivedAt: epoch.addingTimeInterval(-1), receivedUptime: 100)] {
            reject(.staleTelemetry) { try rig.inventory.project(selections: selection, reviewed: reviewed, current: reviewed, now: invalid) }
        }
        var current = rig
        try feed(&current, ["print": ["command": "push_status", "msg": 1, "mc_percent": 2]], at: 2)
        let before = current.inventory
        let event = try XCTUnwrap(current.reducer.latestH2CEvent)
        for invalid in [receipt(1), .init(receivedAt: epoch.addingTimeInterval(3), receivedUptime: 101),
                        .init(receivedAt: epoch.addingTimeInterval(1), receivedUptime: 103)] {
            reject(.staleTelemetry) { try current.inventory.consume(event, receipt: invalid, binding: current.binding) }
            XCTAssertEqual(current.inventory, before)
        }
    }

    // A3: Omission, null, malformed, empty and partial are separate states.
    func testPartialDomainDoesNotBorrowMergedArraysOrFlagsAndCanRecover() throws {
        for partial: [String: Any] in [["ams": ["ams_exist_bits": "1", "tray_exist_bits": "8"]],
                                     ["ams": ["ams": ams()["ams"]!]],
                                     ["device": ["nozzle": ["state": 0]]],
                                     ["device": ["extruder": ["info": [["id": 0], ["id": 1]]]]]] {
            var rig = try seed()
            let oldGeneration = rig.inventory.inventoryGeneration
            var delta = partial; delta["command"] = "push_status"; delta["msg"] = 1
            let snapshot = try XCTUnwrap(feed(&rig, ["print": delta], at: 1))
            // Merged display can still contain old data; adapter must reject it.
            XCTAssertFalse(snapshot.ams.isEmpty); XCTAssertFalse(snapshot.nozzles.isEmpty)
            XCTAssertGreaterThan(rig.inventory.inventoryGeneration, oldGeneration)
            XCTAssertThrowsError(try project(rig, at: 1))
            try feed(&rig, ["print": full()], at: 2)
            XCTAssertNoThrow(try project(rig, at: 2))
        }
    }

    func testUsableFullOmissionInvalidatesButAckFullDoesNot() throws {
        var rig = try seed()
        let prior = rig.inventory
        try feed(&rig, ["print": ["command": "push_status", "msg": 0]], at: 1)
        XCTAssertEqual(rig.inventory.ams, prior.ams)
        XCTAssertEqual(rig.inventory.nozzles, prior.nozzles)
        XCTAssertEqual(rig.inventory.inventoryGeneration, prior.inventoryGeneration)
        try feed(&rig, ["print": ["command": "push_status", "msg": 0, "bed_temper": 25]], at: 2)
        XCTAssertEqual(rig.inventory.ams.evidence, .missing)
        XCTAssertNil(rig.inventory.ams.receipt)
        XCTAssertEqual(rig.inventory.nozzles.evidence, .missing)
        XCTAssertEqual(rig.inventory.extruders.evidence, .missing)
        XCTAssertEqual(rig.inventory.rackSupported.evidence, .missing)
        reject(.missing("AMS report")) { try project(rig, at: 2) }
    }

    func testExplicitNullWrongTypeAndMalformedMembersRemainUnknown() throws {
        for value: Any in [NSNull(), "future", [1, 2]] {
            var rig = try seed()
            try feed(&rig, ["print": ["command": "push_status", "msg": 1, "ams": value]], at: 1)
            reject(.unknown("AMS report")) { try project(rig, at: 1) }
        }
        var rig = try seed()
        try feed(&rig, ["print": ["command": "push_status", "msg": 1, "device": NSNull()]], at: 1)
        reject(.unknown("nozzle report")) { try project(rig, at: 1) }
        rig = try seed()
        try feed(&rig, ["print": ["command": "push_status", "msg": 1,
                                "device": ["nozzle": ["info": [nozzle(), NSNull()]]]]], at: 1)
        reject(.unknown("physical nozzle inventory")) { try project(rig, at: 1) }
        rig = try seed()
        try feed(&rig, ["print": ["command": "push_status", "msg": 1,
                                "ams": ["ams": [(ams()["ams"] as! [[String: Any]])[0], NSNull()], "ams_exist_bits": "1", "tray_exist_bits": "8"]]], at: 1)
        reject(.unknown("AMS inventory")) { try project(rig, at: 1) }
    }

    func testReportedEmptyInventoryIsKnownEmptyAndPreflightRejectsIt() throws {
        let rig = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                          "nozzle": ["info": []]]]))
        let projection = try project(rig)
        XCTAssertEqual(projection.physicalNozzles, .known([]))
        reject(.invalid("physical nozzle inventory extent")) { try request(fixtureOnlyInputs(projection)) }
        var missing = try seed()
        try feed(&missing, ["print": ["command": "push_status", "msg": 1, "device": ["nozzle": [:]]]], at: 1)
        reject(.missing("physical nozzle inventory")) { try project(missing, at: 1) }
    }

    func testDuplicateAMSAndTrayIdentitiesNeverDisappearDuringParsing() throws {
        var domain = ams()
        let unit = (domain["ams"] as! [[String: Any]])[0]
        domain["ams"] = [unit, unit]
        let duplicateAMS = try seed(full(["ams": domain]))
        reject(.invalid("duplicate AMS ID")) { try project(duplicateAMS) }
        var duplicateTray = unit
        let tray = (unit["tray"] as! [[String: Any]])[0]
        duplicateTray["tray"] = [tray, tray]
        domain["ams"] = [duplicateTray]
        let duplicateTrays = try seed(full(["ams": domain]))
        reject(.invalid("duplicate tray ID")) { try project(duplicateTrays) }
    }

    func testReportedNozzleQualityAndMissingResidueReachExistingPreflight() throws {
        for quality in [1, 2, 4, 6] {
            let rig = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                               "nozzle": ["info": [nozzle(["stat": quality])]]]]))
            reject(.invalid("unreliable, abnormal, or unknown nozzle")) {
                try request(fixtureOnlyInputs(try project(rig)))
            }
        }
        let missingWear = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                                   "nozzle": ["info": [nozzle(remove: ["wear"])]]]]))
        reject(.missing("physical nozzle wear")) { try request(fixtureOnlyInputs(try project(missingWear))) }
        let nullResidue = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                                   "nozzle": ["info": [nozzle(["fila_id": NSNull()])]]]]))
        reject(.unknown("nozzle residual filament")) { try request(fixtureOnlyInputs(try project(nullResidue))) }
        let emptyResidue = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                                    "nozzle": ["info": [nozzle(["fila_id": "", "color_m": ""])]]]]))
        XCTAssertNoThrow(try request(fixtureOnlyInputs(try project(emptyResidue))))
    }

    func testMissingAndExplicitMalformedFieldsDoNotCreateDefaults() throws {
        for raw: Any in [true, 17.5, NSNull(), "not-an-id"] {
            let rig = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                               "nozzle": ["info": [nozzle(["id": raw])]]]]))
            reject(.unknown("physical nozzle ID")) { try project(rig) }
        }
        let missing = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                               "nozzle": ["info": [nozzle(remove: ["id"])]]]]))
        reject(.missing("physical nozzle ID")) { try project(missing) }
        var noInfo = ams()
        noInfo["ams"] = [["id": "0", "tray": [["id": "3", "tray_info_idx": "GFA00", "tray_color": "FF0000FF"]]]]
        let legacyLabel = try seed(full(["printer_type": "BL-P001", "ams": noInfo]))
        reject(.missing("AMS type")) { try project(legacyLabel) }
    }

    // A4: Raw physical IDs, AMS domains and flow versions stay distinct.
    func testFullPackedNozzleIdentityAndUnsupportedHighBitsNeverAlias() throws {
        var rig = try seed()
        let projection = try project(rig)
        guard case .known(let physical) = projection.physicalNozzles else { return XCTFail("missing fixture projection") }
        XCTAssertEqual(physical.first?.position, 17)
        XCTAssertEqual(try XCTUnwrap(rig.reducer.consume(JSONSerialization.data(withJSONObject: ["print": full()]))).nozzles.first?.position, 1)
        for id in [2, 32, 256, 273, Int.max] {
            let bad = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                                "nozzle": ["info": [nozzle(["id": id])]]]]))
            reject(.unsupported("physical nozzle namespace")) { try project(bad) }
        }
        let duplicate = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                                "nozzle": ["info": [nozzle(), nozzle()]]]]))
        reject(.invalid("duplicate physical nozzle ID")) { try project(duplicate) }
    }

    func testAMSHTAddressDomainAndUnsupportedBindingCodesAreExplicit() throws {
        let ht = try seed(full(["ams": ams("4", id: 128, tray: 0, unitFlags: "10", trayFlags: "10000")]))
        let htSelection = [StudioH2CObservedMaterialSelection(materialIndex: 0, amsID: 128, trayID: 0)]
        XCTAssertEqual(try project(ht, selections: htSelection).materials[0].slot.present, .known(true))
        let wrongHT = try seed(full(["ams": ams("4", id: 128, tray: 3, unitFlags: "10", trayFlags: "10000")]))
        reject(.unsupported("AMS presence address domain")) {
            try project(wrongHT, selections: [.init(materialIndex: 0, amsID: 128, trayID: 3)])
        }
        for code in [2, 13, 14, 15] {
            let rig = try seed(full(["ams": ams(String(code << 8 | 3, radix: 16))]))
            reject(.unknown("AMS physical binding")) { try project(rig) }
        }
        let unknownType = try seed(full(["ams": ams("f")]))
        reject(.unsupported("AMS presence address domain")) { try project(unknownType) }
        let shared = try seed(full(["ams": ams("5", id: 16, unitFlags: "1000", trayFlags: "8000000")]))
        reject(.unsupported("AMS presence address domain")) {
            try project(shared, selections: [.init(materialIndex: 0, amsID: 16, trayID: 3)])
        }
        reject(.unsupported("external or material namespace")) {
            try project(ht, selections: [.init(materialIndex: 0, amsID: 254, trayID: 0)])
        }
    }

    func testPresenceFalseAndDuplicateTopologyRemainRejected() throws {
        let absent = try seed(full(["ams": ams(unitFlags: "0", trayFlags: "8")]))
        let projection = try project(absent)
        XCTAssertEqual(projection.materials[0].slot.present, .known(false))
        reject(.invalid("absent spool")) { try request(fixtureOnlyInputs(projection)) }
        let duplicate = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 0]]],
                                                  "nozzle": ["info": [nozzle()]]]]))
        reject(.unsupported("unverified bounded dual-extruder topology")) { try project(duplicate) }
        let noCount = try seed(full(["device": ["extruder": ["info": [["id": 0], ["id": 1]]], "nozzle": ["info": [nozzle()]]]]))
        reject(.missing("physical extruder count")) { try project(noCount) }
    }

    func testTPUFlowReachesV1ButV0UnknownFlowAndLogicalSideMismatchReject() throws {
        let tpu = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                          "nozzle": ["info": [nozzle(["type": "HU01"])]]]]))
        let projection = try project(tpu)
        reject(.unsupported("physical nozzle flow")) { try request(fixtureOnlyInputs(projection, flow: .tpuFlow)) }
        let v1 = try request(fixtureOnlyInputs(projection, dynamic: true, flow: .tpuFlow))
        XCTAssertEqual(v1.version, .groupV1); XCTAssertFalse(v1.readyToPrint)
        var wrongSide = fixtureOnlyInputs(try project(try seed())); wrongSide.logicalNozzles[0].extruder = .left
        reject(.invalid("AMS cannot feed the selected logical extruder")) { try request(wrongSide) }
        let future = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                              "nozzle": ["info": [nozzle(["type": "HZ99"])]]]]))
        reject(.unknown("physical nozzle flow")) { try request(fixtureOnlyInputs(try project(future))) }
        let e3d = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                           "nozzle": ["info": [nozzle(["type": "HB01"])]]]]))
        reject(.unsupported("physical nozzle flow")) { try request(fixtureOnlyInputs(try project(e3d), dynamic: true)) }
    }

    // A5: Old callbacks and changed review generations/artifacts cannot project.
    func testProjectionRejectsWallClockRollbackBehindLatestProgressReceipt() throws {
        var rig = try seed()
        try feed(&rig, ["print": ["command": "push_status", "msg": 1, "mc_percent": 2]], at: 20)
        let reviewed = context(rig)
        reject(.staleTelemetry) {
            try rig.inventory.project(selections: selection, reviewed: reviewed, current: reviewed,
                now: .init(receivedAt: epoch.addingTimeInterval(19), receivedUptime: 121))
        }
        XCTAssertNoThrow(try project(rig, at: 21))
    }

    func testProjectionRejectsUptimeRollbackBehindLatestProgressReceipt() throws {
        var rig = try seed()
        try feed(&rig, ["print": ["command": "push_status", "msg": 1, "mc_percent": 2]], at: 20)
        let reviewed = context(rig)
        reject(.staleTelemetry) {
            try rig.inventory.project(selections: selection, reviewed: reviewed, current: reviewed,
                now: .init(receivedAt: epoch.addingTimeInterval(21), receivedUptime: 119))
        }
        XCTAssertNoThrow(try project(rig, at: 21))
    }

    func testRetiredSessionRejectsLateCallbacksAndExplicitRebindRequiresNewEvidence() throws {
        var rig = try seed()
        let event = try XCTUnwrap(rig.reducer.latestH2CEvent), oldBinding = rig.binding
        let originalGeneration = rig.inventory.inventoryGeneration
        try rig.inventory.retire()
        reject(.reviewChanged) { try rig.inventory.consume(event, receipt: receipt(1), binding: oldBinding) }
        rig.binding.transportSessionID = UUID(); rig.binding.connectionGeneration += 1
        try rig.inventory.reset(to: rig.binding)
        XCTAssertGreaterThan(rig.inventory.inventoryGeneration, originalGeneration)
        reject(.reviewChanged) { try rig.inventory.consume(event, receipt: receipt(1), binding: oldBinding) }
        reject(.missing("AMS report")) { try project(rig, at: 1) }
        rig.reducer.reset()
        try feed(&rig, ["print": full()], at: 2)
        reject(.missing("firmware")) { try project(rig, at: 2) }
        try feed(&rig, ["info": ["command": "get_version", "module": [["name": "ota", "sw_ver": "OFFLINE_FIXTURE_ONLY"]]]], at: 2)
        XCTAssertNoThrow(try project(rig, at: 2))
    }

    func testSameMessageInventoryChangesInvalidateReviewedContext() throws {
        var changedMaterial = ams()
        var changedUnit = (changedMaterial["ams"] as! [[String: Any]])[0]
        var changedTray = (changedUnit["tray"] as! [[String: Any]])[0]
        changedTray["tray_info_idx"] = "GFG00"
        changedUnit["tray"] = [changedTray]; changedMaterial["ams"] = [changedUnit]
        let updates: [[String: Any]] = [
            ["ams": ams("103")], ["ams": ams(unitFlags: "0")],
            ["ams": ams(trayFlags: "0")], ["ams": changedMaterial],
            ["device": ["nozzle": ["info": [nozzle(["id": 18])]]]],
            ["device": ["nozzle": ["info": [nozzle(["stat": 2, "wear": 5])]]]]]
        for update in updates {
            var rig = try seed()
            let reviewed = context(rig)
            var delta = update; delta["command"] = "push_status"; delta["msg"] = 1
            try feed(&rig, ["print": delta], at: 1)
            reject(.reviewChanged) {
                try rig.inventory.project(selections: selection, reviewed: reviewed, current: context(rig), now: receipt(1))
            }
        }
    }

    func testCallerReviewIdentityAndFirmwareChangesInvalidateWhileProgressDoesNot() throws {
        var rig = try seed(); let reviewed = context(rig)
        try feed(&rig, ["print": ["command": "push_status", "msg": 1, "mc_percent": 2]], at: 1)
        XCTAssertEqual(context(rig), reviewed)
        for field in 0..<5 {
            var changed = reviewed
            switch field {
            case 0: changed.projectRevision += 1
            case 1: changed.archiveSHA256 = String(repeating: "d", count: 64)
            case 2: changed.gcodeSHA256 = String(repeating: "d", count: 64)
            case 3: changed.sliceSHA256 = String(repeating: "d", count: 64)
            default: changed.selectionGeneration += 1
            }
            reject(.reviewChanged) { try rig.inventory.project(selections: selection, reviewed: reviewed, current: changed, now: receipt(1)) }
        }
        var malformed = reviewed; malformed.archiveSHA256 = "missing"
        reject(.invalid("review identity or artifact hashes")) {
            try rig.inventory.project(selections: selection, reviewed: malformed, current: malformed, now: receipt(1))
        }
        try feed(&rig, ["info": ["command": "get_version", "module": [["name": "ota", "sw_ver": "new-label-only"]]]], at: 2)
        reject(.reviewChanged) {
            try rig.inventory.project(selections: selection, reviewed: reviewed, current: context(rig), now: receipt(2))
        }
    }

    // A6: State/sentinel/support unknowns never become command or print authority.
    func testRawNozzleStateAndTargetNeverSupplyMissingPreflightGates() throws {
        let rig = try seed(full(["device": ["extruder": ["state": 2, "info": [["id": 0], ["id": 1]]],
                                          "nozzle": ["info": [nozzle()], "state": 0, "src_id": 0, "tar_id": 255]]]))
        guard case .known(let domain) = rig.inventory.nozzles.evidence else { return XCTFail("fixture domain missing") }
        XCTAssertEqual(domain.state, .known(0)); XCTAssertEqual(domain.targetID, .known(255))
        let projection = try project(rig)
        var unresolved = fixtureOnlyInputs(projection)
        unresolved.nozzleSystemIdle = .missing; unresolved.replacementTarget = .missing
        unresolved.dynamicMapping = .missing; unresolved.trackSwitchInstalled = .missing; unresolved.trackSwitchReady = .missing
        reject(.missing("nozzle system state")) { try request(unresolved) }
        unresolved.nozzleSystemIdle = .unknown("raw state semantics not qualified")
        reject(.unknown("nozzle system state")) { try request(unresolved) }
        unresolved.nozzleSystemIdle = .known(true) // OFFLINE_FIXTURE_ONLY
        reject(.missing("completed slice mapping mode")) { try request(unresolved) }
        unresolved.dynamicMapping = .known(false) // OFFLINE_FIXTURE_ONLY
        reject(.missing("replacement target or explicit absence")) { try request(unresolved) }
        XCTAssertFalse(projection.readyToPrint); XCTAssertFalse(projection.transportAuthorized)
    }

    func testFirmwareLabelCannotCreateMissingRackOrTopologyAndFailureDoesNotRenewIt() throws {
        var report = full(); report.removeValue(forKey: "fun")
        var rig = try seed(report)
        reject(.missing("rack capability")) { try project(rig) }
        try feed(&rig, ["print": ["command": "push_status", "msg": 1, "fun": NSNull()]], at: 1)
        reject(.unknown("rack capability")) { try project(rig, at: 1) }
        rig = try seed(full(["fun": "0"]))
        reject(.unsupported("a printer without reported rack support")) { try request(fixtureOnlyInputs(try project(rig))) }
        rig = try seed(); let before = rig.inventory.firmware
        try feed(&rig, ["info": ["command": "get_version", "result": "fail", "module": [["name": "ota", "sw_ver": "changed"]]]], at: 1)
        XCTAssertEqual(rig.inventory.firmware, before)
        XCTAssertNil(rig.reducer.latestH2CEvent)
        try feed(&rig, ["info": ["command": "get_version", "module": [["name": "ota", "sw_ver": "a"], ["name": "ota", "sw_ver": "b"]]]], at: 2)
        reject(.unknown("firmware")) { try project(rig, at: 2) }
    }

    func testReducerLimitsResetAndExistingDeltaBehaviorRemainIntact() throws {
        var reducer = StudioPrinterTelemetryReducer()
        XCTAssertThrowsError(try reducer.consume(JSONSerialization.data(withJSONObject: ["print": ["command": "push_status", "msg": 1, "mc_percent": 1]]))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .missingFullStatus)
        }
        XCTAssertNil(reducer.latestH2CEvent)
        let first = try XCTUnwrap(reducer.consume(JSONSerialization.data(withJSONObject: ["print": full()])))
        XCTAssertEqual(first.progress, 0); XCTAssertEqual(first.nozzles.first?.id, 17)
        let delta = try XCTUnwrap(reducer.consume(JSONSerialization.data(withJSONObject: ["print": ["command": "push_status", "msg": 1, "mc_percent": 25]])))
        XCTAssertEqual(delta.progress, 25); XCTAssertEqual(delta.nozzles, first.nozzles)
        XCTAssertTrue(reducer.acceptedStatusUpdate)
        XCTAssertThrowsError(try reducer.consume(Data(repeating: 32, count: StudioPrinterTelemetryReducer.maximumMessageBytes + 1))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .messageTooLarge)
        }
        XCTAssertNil(reducer.latestH2CEvent)
        let deep = "{\"x\":" + String(repeating: "[", count: 32) + "0" + String(repeating: "]", count: 32) + "}"
        XCTAssertThrowsError(try reducer.consume(Data(deep.utf8))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .tooDeep)
        }
        XCTAssertThrowsError(try reducer.consume(Data("{broken".utf8))) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .malformedJSON)
        }
        reducer.reset(); XCTAssertNil(reducer.latestH2CEvent); XCTAssertFalse(reducer.hasFullStatus)
    }
}
