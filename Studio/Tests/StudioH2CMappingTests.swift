import Foundation
import XCTest
@testable import Studio

final class StudioH2CMappingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func fixture(dynamic: Bool = false) -> StudioH2CMappingInputs {
        StudioH2CMappingInputs(
            context: StudioH2CReviewContext(deviceKey: "offline-fixture-device", selectionGeneration: 1,
                connectionGeneration: 2, statusGeneration: 3, inventoryGeneration: 4, projectRevision: 5,
                archiveSHA256: String(repeating: "a", count: 64), gcodeSHA256: String(repeating: "b", count: 64),
                sliceSHA256: String(repeating: "c", count: 64)),
            statusObservedAt: now, inventoryObservedAt: now,
            firmware: .known("OFFLINE_FIXTURE_ONLY"), rackSupported: .known(true),
            dynamicMapping: .known(dynamic), trackSwitchInstalled: .known(true), trackSwitchReady: .known(true),
            nozzleSystemIdle: .known(true), replacementTarget: .known(nil),
            materials: [StudioH2CMaterialAssignment(materialIndex: 0,
                slot: StudioH2CAMSSlot(amsID: 128, slotID: 3, present: .known(true),
                                      boundPhysicalExtruders: .known([0]), filamentID: "GFA00", color: "FF0000FF"))],
            logicalNozzles: [StudioH2CLogicalNozzle(materialIndex: 0, groupID: 2, extruder: .right,
                                                   diameter: 0.4, flow: .standard)],
            filamentChangeSequence: [0, 0],
            physicalNozzles: .known([nozzle()]), calibration: 2, extrudeCalibrationManualMode: 1)
    }

    private func nozzle(position: Int = 0x11, status: StudioH2CEvidence<Int> = .known(0),
                        flow: StudioH2CEvidence<StudioH2CNozzleFlow> = .known(.standard)) -> StudioH2CPhysicalNozzle {
        StudioH2CPhysicalNozzle(position: position, status: status, diameter: 0.4, flow: flow,
                               wear: .known(0), filamentID: .known("GFA00"), color: .known("FF0000FF"))
    }

    private func request(_ inputs: StudioH2CMappingInputs? = nil) throws -> StudioH2CMappingRequest {
        let inputs = inputs ?? fixture()
        return try StudioH2CMappingPreflight.makeOfflineRequest(inputs: inputs, current: inputs.context,
                                                               sequenceID: "42", now: now)
    }

    private func body(_ request: StudioH2CMappingRequest) throws -> [String: Any] {
        try XCTUnwrap((JSONSerialization.jsonObject(with: request.json) as? [String: Any])?["print"] as? [String: Any])
    }

    private func reply(_ overrides: [String: Any] = [:], remove: [String] = []) throws -> Data {
        var body: [String: Any] = ["command": "get_auto_nozzle_mapping", "sequence_id": "42",
                                   "result": "success", "errno": 0, "mapping": [17], "type": "auto"]
        for (key, value) in overrides { body[key] = value }
        for key in remove { body.removeValue(forKey: key) }
        return try JSONSerialization.data(withJSONObject: ["print": body])
    }

    private func assertRejected(_ inputs: StudioH2CMappingInputs,
                                _ error: StudioH2CMappingError? = nil,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try request(inputs), file: file, line: line) {
            if let error { XCTAssertEqual($0 as? StudioH2CMappingError, error, file: file, line: line) }
        }
    }

    func testV0ExactlyUsesUpstreamRequestNamespaceAndNoVersionField() throws {
        let candidate = try request(), object = try body(candidate)
        XCTAssertEqual(Set(object.keys), ["command", "sequence_id", "calibration", "extrude_cali_manual_mode",
                                          "filament_seq", "ams_mapping", "fila_info", "nozzle_info"])
        XCTAssertEqual(object["filament_seq"] as? [Int], [-1, 0])
        let ams = try XCTUnwrap(object["ams_mapping"] as? [Int])
        XCTAssertEqual(ams.count, 33)
        XCTAssertEqual(ams[0], 65535)
        XCTAssertEqual(ams[1], 0x8003)
        XCTAssertTrue(ams.dropFirst(2).allSatisfy { $0 == 65535 })
        let filament = try XCTUnwrap((object["fila_info"] as? [[String: Any]])?.first)
        XCTAssertEqual(filament["id"] as? Int, 1)
        XCTAssertEqual(filament["direction"] as? Int, 2)
        XCTAssertEqual(filament["group"] as? Int, 2)
        XCTAssertEqual(filament["nozzle_d"] as? String, "0.40")
        XCTAssertEqual(filament["nozzle_v"] as? String, "Standard")
        XCTAssertEqual((object["nozzle_info"] as? [[String: Any]])?.first?["pos"] as? Int, 17)
        XCTAssertFalse(candidate.transportAuthorized)
        XCTAssertFalse(candidate.readyToPrint)
        XCTAssertFalse(StudioH2CMappingRequest.unresolvedGates.isEmpty)
    }

    func testV0SparseMaterialUsesOneBasedRequestButZeroBasedReplyIndex() throws {
        var inputs = fixture()
        inputs.materials[0].materialIndex = 7
        inputs.logicalNozzles[0].materialIndex = 7
        inputs.filamentChangeSequence = [7]
        let candidate = try request(inputs), object = try body(candidate)
        XCTAssertEqual(object["filament_seq"] as? [Int], [-1, -1, -1, -1, -1, -1, -1, -1, 0])
        XCTAssertEqual((object["ams_mapping"] as? [Int])?[8], 0x8003)
        var correlator = StudioH2CMappingReplyCorrelator(request: candidate)
        let parsed = try correlator.consume(reply(["mapping": [-1, -1, -1, -1, -1, -1, -1, 17]]),
                                            current: inputs.context, now: now)
        XCTAssertEqual(parsed.assignments, [7: 17])
        XCTAssertEqual(parsed.disposition, .unconfirmedResult)
        XCTAssertFalse(parsed.versionWasExplicit)
        XCTAssertFalse(parsed.readyToPrint)
    }

    func testV1GroupIdentityAndNumericDiameterRemainDistinct() throws {
        let inputs = fixture(dynamic: true), candidate = try request(inputs), object = try body(candidate)
        XCTAssertEqual(Set(object.keys), ["command", "sequence_id", "group_info", "version"])
        XCTAssertEqual(object["version"] as? Int, 1)
        let group = try XCTUnwrap((object["group_info"] as? [[String: Any]])?.first)
        XCTAssertEqual(group["id"] as? Int, 2)
        XCTAssertEqual(group["ext"] as? Int, 2)
        XCTAssertEqual(group["dia"] as? Double, 0.4)
        var correlator = StudioH2CMappingReplyCorrelator(request: candidate)
        let parsed = try correlator.consume(reply(["version": 1, "mapping": [-1, -1, 17]]),
                                            current: inputs.context, now: now)
        XCTAssertEqual(parsed.assignments, [2: 17])
        XCTAssertTrue(parsed.versionWasExplicit)
    }

    func testV1DeduplicatesConsistentSharedGroupsButRejectsConflictingDefinitions() throws {
        var inputs = fixture(dynamic: true)
        inputs.materials.append(inputs.materials[0]); inputs.materials[1].materialIndex = 1
        inputs.logicalNozzles.append(inputs.logicalNozzles[0]); inputs.logicalNozzles[1].materialIndex = 1
        XCTAssertEqual((try body(request(inputs))["group_info"] as? [[String: Any]])?.count, 1)
        inputs.logicalNozzles[1].diameter = 0.6
        assertRejected(inputs, .invalid("conflicting logical group definitions"))
    }

    func testRepeatedPhysicalAMSSlotCannotHaveConflictingMaterialEvidence() {
        var inputs = fixture(dynamic: true)
        inputs.materials.append(inputs.materials[0]); inputs.materials[1].materialIndex = 1
        inputs.logicalNozzles.append(inputs.logicalNozzles[0]); inputs.logicalNozzles[1].materialIndex = 1
        inputs.materials[1].slot.filamentID = "GFG00"
        assertRejected(inputs, .invalid("conflicting evidence for the same AMS slot"))
        inputs.materials[1].slot.filamentID = "GFA00"
        inputs.materials[1].slot.boundPhysicalExtruders = .known([0, 1])
        assertRejected(inputs, .invalid("conflicting evidence for the same AMS slot"))
    }

    func testEverySelectionGenerationAndArtifactHashInvalidatesReview() throws {
        let inputs = fixture()
        var alternatives: [StudioH2CReviewContext] = []
        var changed = inputs.context; changed.deviceKey = "other"; alternatives.append(changed)
        changed = inputs.context; changed.selectionGeneration += 1; alternatives.append(changed)
        changed = inputs.context; changed.connectionGeneration += 1; alternatives.append(changed)
        changed = inputs.context; changed.statusGeneration += 1; alternatives.append(changed)
        changed = inputs.context; changed.inventoryGeneration += 1; alternatives.append(changed)
        changed = inputs.context; changed.projectRevision += 1; alternatives.append(changed)
        changed = inputs.context; changed.archiveSHA256 = String(repeating: "d", count: 64); alternatives.append(changed)
        changed = inputs.context; changed.gcodeSHA256 = String(repeating: "d", count: 64); alternatives.append(changed)
        changed = inputs.context; changed.sliceSHA256 = String(repeating: "d", count: 64); alternatives.append(changed)
        for current in alternatives {
            XCTAssertThrowsError(try StudioH2CMappingPreflight.makeOfflineRequest(inputs: inputs, current: current,
                                                                                 sequenceID: "42", now: now)) {
                XCTAssertEqual($0 as? StudioH2CMappingError, .reviewChanged)
            }
        }
        var malformed = inputs; malformed.context.archiveSHA256 = "missing"
        assertRejected(malformed)
    }

    func testFreshnessRejectsOldFutureAndNonfiniteTimes() throws {
        for age in [-1.0, 30.001, Double.infinity] {
            var inputs = fixture(); inputs.statusObservedAt = now.addingTimeInterval(-age)
            assertRejected(inputs, .staleTelemetry)
            inputs = fixture(); inputs.inventoryObservedAt = now.addingTimeInterval(-age)
            assertRejected(inputs, .staleTelemetry)
        }
        var edge = fixture(); edge.statusObservedAt = now.addingTimeInterval(-30)
        XCTAssertNoThrow(try request(edge))
    }

    func testMissingAndUnknownEvidenceHaveDifferentFailures() {
        var inputs = fixture(); inputs.rackSupported = .missing
        assertRejected(inputs, .missing("rack capability"))
        inputs.rackSupported = .unknown("not decoded")
        assertRejected(inputs, .unknown("rack capability"))
        inputs.rackSupported = .known(false)
        assertRejected(inputs, .unsupported("a printer without reported rack support"))
        inputs = fixture(); inputs.firmware = .missing; assertRejected(inputs, .missing("firmware"))
        inputs = fixture(); inputs.dynamicMapping = .missing; assertRejected(inputs)
        inputs = fixture(); inputs.physicalNozzles = .missing; assertRejected(inputs)
        inputs = fixture(); inputs.replacementTarget = .missing; assertRejected(inputs)
        inputs = fixture(); inputs.nozzleSystemIdle = .known(false); assertRejected(inputs)
    }

    func testDynamicModeRequiresReportedSwitchInstallationAndReadiness() {
        var inputs = fixture(dynamic: true); inputs.trackSwitchInstalled = .missing; assertRejected(inputs)
        inputs = fixture(dynamic: true); inputs.trackSwitchInstalled = .known(false); assertRejected(inputs)
        inputs = fixture(dynamic: true); inputs.trackSwitchReady = .known(false); assertRejected(inputs)
        inputs = fixture(dynamic: true); inputs.trackSwitchReady = .unknown("binding"); assertRejected(inputs)
    }

    func testSpoolPresenceBindingAndExternalNamespacesFailClosed() {
        var inputs = fixture(); inputs.materials[0].slot.present = .missing; assertRejected(inputs)
        inputs = fixture(); inputs.materials[0].slot.present = .known(false); assertRejected(inputs)
        inputs = fixture(); inputs.materials[0].slot.boundPhysicalExtruders = .known([1]); assertRejected(inputs)
        inputs = fixture(); inputs.materials[0].slot.boundPhysicalExtruders = .unknown("missing binding"); assertRejected(inputs)
        for value in [-1, 254, 255, 65535] {
            inputs = fixture(); inputs.materials[0].slot.amsID = value; assertRejected(inputs)
        }
        inputs = fixture(); inputs.materials[0].slot.color = "red"; assertRejected(inputs)
        inputs = fixture(); inputs.materials[0].slot.filamentID = ""; assertRejected(inputs)
    }

    func testNormalStatusIsInsufficientWithoutReliabilityAndExplicitMetadata() {
        for status in [1, 2, 4, 6, -1] {
            var inputs = fixture(); inputs.physicalNozzles = .known([nozzle(status: .known(status))]); assertRejected(inputs)
        }
        var inputs = fixture(); inputs.physicalNozzles = .known([nozzle(status: .missing)]); assertRejected(inputs)
        inputs.physicalNozzles = .known([nozzle(flow: .unknown("future flow"))]); assertRejected(inputs)
        var value = nozzle(); value.wear = .missing; inputs.physicalNozzles = .known([value]); assertRejected(inputs)
        value = nozzle(); value.wear = .known(.nan); inputs.physicalNozzles = .known([value]); assertRejected(inputs)
        value = nozzle(); value.filamentID = .missing; inputs.physicalNozzles = .known([value]); assertRejected(inputs)
    }

    func testFlowTypesAreNotSilentlyCoerced() throws {
        var inputs = fixture(); inputs.logicalNozzles[0].flow = .tpuFlow; assertRejected(inputs)
        inputs = fixture(); inputs.physicalNozzles = .known([nozzle(flow: .known(.e3dHighFlow))]); assertRejected(inputs)
        inputs = fixture(dynamic: true); inputs.logicalNozzles[0].flow = .tpuFlow
        inputs.physicalNozzles = .known([nozzle(flow: .known(.tpuFlow))])
        let group = try XCTUnwrap((body(request(inputs))["group_info"] as? [[String: Any]])?.first)
        XCTAssertEqual(group["vol"] as? String, "TPU Flow")
        inputs.logicalNozzles[0].flow = .e3dHighFlow; assertRejected(inputs)
    }

    func testReplacementAliasUsesReportedTargetAndRejectsCollisions() throws {
        var inputs = fixture(); inputs.replacementTarget = .known(0x12)
        inputs.physicalNozzles = .known([nozzle(position: 0)])
        let candidate = try request(inputs)
        XCTAssertEqual((try body(candidate)["nozzle_info"] as? [[String: Any]])?.first?["pos"] as? Int, 18)
        var correlator = StudioH2CMappingReplyCorrelator(request: candidate)
        XCTAssertEqual(try correlator.consume(reply(["mapping": [18]]), current: inputs.context, now: now).assignments, [0: 18])
        inputs.physicalNozzles = .known([nozzle(position: 0), nozzle(position: 18)])
        assertRejected(inputs, .invalid("replacement position collision"))
    }

    func testDuplicatePhysicalAndLogicalIdentitiesAndOutOfRangeIndicesReject() {
        var inputs = fixture(); inputs.physicalNozzles = .known([nozzle(), nozzle()]); assertRejected(inputs)
        inputs = fixture(); inputs.physicalNozzles = .known([nozzle(position: 2)]); assertRejected(inputs)
        inputs = fixture(); inputs.materials.append(inputs.materials[0]); assertRejected(inputs)
        inputs = fixture(); inputs.logicalNozzles.append(inputs.logicalNozzles[0]); assertRejected(inputs)
        inputs = fixture(); inputs.logicalNozzles[0].groupID = 256; assertRejected(inputs)
        inputs = fixture(); inputs.materials[0].materialIndex = 32; assertRejected(inputs)
        inputs = fixture(); inputs.filamentChangeSequence = [1]; assertRejected(inputs)
        inputs = fixture(); inputs.logicalNozzles[0].diameter = .infinity; assertRejected(inputs)
        inputs = fixture(); inputs.logicalNozzles[0].diameter = 0.405; assertRejected(inputs)
    }

    func testReplyMustMatchCommandSequenceAndLiveContextWithoutConsumingPending() throws {
        let candidate = try request()
        var correlator = StudioH2CMappingReplyCorrelator(request: candidate)
        for overrides: [String: Any] in [["sequence_id": "43"], ["sequence_id": 42], ["command": "push_status"]] {
            XCTAssertThrowsError(try correlator.consume(reply(overrides), current: candidate.context, now: now))
            XCTAssertFalse(correlator.consumed)
        }
        var changed = candidate.context; changed.connectionGeneration += 1
        XCTAssertThrowsError(try correlator.consume(reply(), current: changed, now: now))
        XCTAssertFalse(correlator.consumed)
        XCTAssertThrowsError(try correlator.consume(reply(), current: candidate.context, now: now.addingTimeInterval(31)))
        XCTAssertFalse(correlator.consumed)
    }

    func testReplyVersionNeverCrossesMaterialAndGroupNamespaces() throws {
        for dynamic in [false, true] {
            let candidate = try request(fixture(dynamic: dynamic))
            var correlator = StudioH2CMappingReplyCorrelator(request: candidate)
            for bad: Any in [dynamic ? 0 : 1, 2, true, "1", 1.5] {
                XCTAssertThrowsError(try correlator.consume(reply(["version": bad]), current: candidate.context, now: now))
                XCTAssertFalse(correlator.consumed)
            }
            if dynamic {
                XCTAssertThrowsError(try correlator.consume(reply(), current: candidate.context, now: now)) {
                    XCTAssertEqual($0 as? StudioH2CMappingError, .versionMismatch)
                }
            }
        }
    }

    func testFailuresWarningsAndUnknownSuccessTokensNeverAuthorizePrinting() throws {
        let candidate = try request()
        for result in ["fail", "failed", "success", "ok", "FUTURE"] {
            var correlator = StudioH2CMappingReplyCorrelator(request: candidate)
            let parsed = try correlator.consume(reply(["result": result]), current: candidate.context, now: now)
            XCTAssertEqual(parsed.disposition, ["fail", "failed"].contains(result) ? .rejectedByPrinter : .unconfirmedResult)
            XCTAssertFalse(parsed.readyToPrint)
            XCTAssertTrue(correlator.consumed)
        }
        var correlator = StudioH2CMappingReplyCorrelator(request: candidate)
        let warning = try correlator.consume(reply(["errno": 9], remove: ["mapping"]), current: candidate.context, now: now)
        XCTAssertEqual(warning.disposition, .rejectedByPrinter)
        XCTAssertTrue(warning.assignments.isEmpty)
    }

    func testStrictReplyTypesExtentsAndPhysicalCompatibility() throws {
        let candidate = try request()
        for bad: [String: Any] in [
            ["mapping": []], ["mapping": [true]], ["mapping": ["17"]], ["mapping": [17.5]],
            ["mapping": [65535]], ["mapping": [0]], ["mapping": Array(repeating: 17, count: 257)],
            ["mapping": [17, true]], ["errno": true], ["errno": "0"], ["reason": 42], ["type": true]
        ] {
            var correlator = StudioH2CMappingReplyCorrelator(request: candidate)
            XCTAssertThrowsError(try correlator.consume(reply(bad), current: candidate.context, now: now))
            XCTAssertFalse(correlator.consumed)
        }
        var inputs = fixture(); inputs.physicalNozzles = .known([nozzle(position: 1)])
        var correlator = StudioH2CMappingReplyCorrelator(request: try request(inputs))
        XCTAssertThrowsError(try correlator.consume(reply(["mapping": [1]]), current: inputs.context, now: now))
        correlator = StudioH2CMappingReplyCorrelator(request: candidate)
        XCTAssertThrowsError(try correlator.consume(Data(repeating: 32, count: 65_537), current: candidate.context, now: now))
    }

    func testMissingResultAndEmptyMappingAreNotSuccessAndReplayIsRejected() throws {
        let candidate = try request()
        var correlator = StudioH2CMappingReplyCorrelator(request: candidate)
        XCTAssertThrowsError(try correlator.consume(reply(remove: ["result"]), current: candidate.context, now: now))
        XCTAssertThrowsError(try correlator.consume(reply(remove: ["mapping"]), current: candidate.context, now: now))
        _ = try correlator.consume(reply(), current: candidate.context, now: now)
        XCTAssertThrowsError(try correlator.consume(reply(), current: candidate.context, now: now)) {
            XCTAssertEqual($0 as? StudioH2CMappingError, .alreadyConsumed)
        }
    }
}
