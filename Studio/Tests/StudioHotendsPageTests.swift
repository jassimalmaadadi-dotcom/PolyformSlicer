import XCTest
@testable import Studio

/// Hotends page (spec 04): report decoding, toolhead / rack / Hotends Info
/// grouping, Bambu's exact command JSON, the enable rules, and that nothing
/// is called done before the printer's report shows it. No printer, no network.
final class StudioHotendsPageTests: XCTestCase {
    private func slicedRouting(_ rows: [[String: Any]], dynamic: Bool = true) throws -> StudioCompletedRouting {
        try StudioCompletedRouting(["mode": "Manual", "dynamic": dynamic,
                                    "manual_assignments_verified": true, "checked_extrusion_moves": 10,
                                    "completed": rows])
    }

    private func materialRoute(_ id: Int = 1, side: Int = 2, flow: Int = 0, group: Int = 0) -> [String: Any] {
        ["material": id, "nozzles": [["logical_extruder": side, "volume_type": flow, "nozzle_group": group]]]
    }

    func testDynamicMappingKeepsEverySupportedGroupAndRejectsConflictingSharedGroup() throws {
        let routing = try slicedRouting([materialRoute(), materialRoute(2, flow: 3, group: 7), materialRoute(3)])
        let query = try StudioBridgePrintPlan.nozzleQueryV1(routing: routing, diameters: [0.4, 0.6])
        let groups = try XCTUnwrap(query["group_info"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0]["id"] as? Int, 0)
        XCTAssertEqual(groups[1]["id"] as? Int, 7)
        XCTAssertEqual(groups[1]["vol"] as? String, "TPU Flow")
        XCTAssertEqual(groups[1]["dia"] as? Double, 0.6)
        let conflict = try slicedRouting([materialRoute(), materialRoute(2, side: 1)])
        XCTAssertThrowsError(try StudioBridgePrintPlan.nozzleQueryV1(routing: conflict, diameters: [0.4, 0.4]))
    }

    func testMappingDoesNotGuessDiameterOrSilentlyDropUnsupportedFlow() throws {
        let normal = try slicedRouting([materialRoute()])
        for diameters in [[0.4], [0.4, 0], [0.4, Double.nan], [0.4, Double.infinity]] {
            XCTAssertThrowsError(try StudioBridgePrintPlan.nozzleQueryV1(routing: normal, diameters: diameters))
        }
        for row in [materialRoute(flow: 2), materialRoute(flow: 5), materialRoute(side: 3), materialRoute(group: 256)] {
            XCTAssertThrowsError(try StudioBridgePrintPlan.nozzleQueryV1(routing: slicedRouting([row]), diameters: [0.4, 0.4]))
        }
        let repeated = try slicedRouting([materialRoute(), materialRoute()])
        XCTAssertThrowsError(try StudioBridgePrintPlan.nozzleQueryV1(routing: repeated, diameters: [0.4, 0.4]))
    }

    func testStaticMappingPreservesSparseFilamentOrderAndRequiresEveryAssignment() throws {
        let routing = try slicedRouting([materialRoute(1), materialRoute(3, flow: 1, group: 2)], dynamic: false)
        let slot = StudioBridgePrintSlot(amsID: 128, slotID: 0, material: "PLA", color: "#FFFFFF", filamentID: "GFA00", extruder: 2)
        func filament(_ index: Int, slot: StudioBridgePrintSlot?) -> StudioBridgePrintFilament {
            .init(index: index, presetName: "PLA", material: "PLA", filamentID: "GFA00", color: "#FFFFFF", extruder: 2, slot: slot)
        }
        func query(_ used: [StudioBridgePrintFilament], sequence: [Int] = [2, 0, 2], route: StudioCompletedRouting? = nil) throws -> [String: Any] {
            try StudioBridgePrintPlan.nozzleQueryV0(filaments: used, routing: route ?? routing, diameters: [0.4, 0.4],
                changeSequence: sequence, nozzles: [], replacementTarget: nil, calibration: 2, manualMode: 0)
        }
        let mapped = [filament(0, slot: slot), filament(2, slot: slot)]
        let result = try query(mapped)
        XCTAssertEqual(result["filament_seq"] as? [Int], [-1, 1, -1, 0])
        let info = try XCTUnwrap(result["fila_info"] as? [[String: Any]])
        XCTAssertEqual(info.map { $0["id"] as? Int }, [1, 3])
        XCTAssertEqual(info[1]["nozzle_v"] as? String, "High Flow")
        XCTAssertThrowsError(try query([mapped[0]]))
        XCTAssertThrowsError(try query([mapped[0], filament(2, slot: nil)]))
        XCTAssertThrowsError(try query(mapped, sequence: [0]))
        let tpu = try slicedRouting([materialRoute(1), materialRoute(3, flow: 3, group: 2)], dynamic: false)
        XCTAssertThrowsError(try query(mapped, route: tpu), "V0 must not relabel TPU flow as Standard")
    }

    func testH2CMappingRequirementDoesNotDependOnRackOccupancy() {
        func required(_ h2c: Bool, _ sides: [Int], dynamic: Bool = false, rack: Bool = false, dual: Bool = true) -> Bool {
            StudioPrintHotendChoice.requiresMapping(isH2C: h2c, twoNozzles: dual, dynamic: dynamic,
                                                   usedExtruders: sides, observedRack: rack)
        }
        XCTAssertTrue(required(true, [2]))
        XCTAssertTrue(required(true, [1, 2]))
        XCTAssertTrue(required(true, [1], dynamic: true))
        XCTAssertFalse(required(true, [1]))
        XCTAssertFalse(required(true, [2], dual: false))
        XCTAssertFalse(required(false, [2]), "Other dual-nozzle models keep their existing policy")
        XCTAssertTrue(required(false, [2], rack: true))
        XCTAssertFalse(required(false, [1], rack: true))
    }

    private func reviewedNozzle(_ id: Int = 0, type: String = "HS01", diameter: Double = 0.4,
                               status: Int? = 0) -> StudioPrinterNozzle {
        .init(id: id, position: nil, location: nil, diameter: diameter, type: type,
              status: status, filamentID: nil, color: nil, wear: nil)
    }

    func testFixedLeftVerificationIsStaticSparseAndNeverAnAssignmentRequest() throws {
        let route = try slicedRouting([materialRoute(1, side: 1, group: 3), materialRoute(3, side: 1, group: 8)], dynamic: false)
        let slice = try XCTUnwrap(StudioPrintHotendChoice.slice(routing: route, diameters: [0.4, 0.4]))
        XCTAssertEqual(StudioPrintHotendChoice.fixedLeftMapping(slice), [1, -1, 1])
        XCTAssertFalse(StudioPrintHotendChoice.requiresMapping(isH2C: true, twoNozzles: true, dynamic: false,
            usedExtruders: [1, 1], observedRack: false), "Fixed-left validation does not request a printer mapping")
        for route in [try slicedRouting([materialRoute(side: 1)], dynamic: true),
                      try slicedRouting([materialRoute(side: 2)], dynamic: false),
                      try slicedRouting([materialRoute(1, side: 1), materialRoute(2, side: 2, group: 1)], dynamic: false)] {
            let other = try XCTUnwrap(StudioPrintHotendChoice.slice(routing: route, diameters: [0.4, 0.4]))
            XCTAssertNil(StudioPrintHotendChoice.fixedLeftMapping(other))
        }
        XCTAssertNil(StudioPrintHotendChoice.fixedLeftMapping(.init(dynamic: false, requirements: [])))
        for key in [-1, 32, Int.max] {
            XCTAssertNil(StudioPrintHotendChoice.fixedLeftMapping(.init(dynamic: false,
                requirements: [.init(key: key, extruder: 1, flow: 0, diameter: 0.4)])))
        }
        let mapping = try XCTUnwrap(StudioPrintHotendChoice.fixedLeftMapping(slice))
        XCTAssertTrue(StudioPrintHotendChoice.assignmentValid(mapping, slice: slice, nozzles: [reviewedNozzle(1)], replacementTarget: nil))
        for nozzles in [[], [reviewedNozzle(0)], [reviewedNozzle(1, type: "HH01")],
                        [reviewedNozzle(1, diameter: 0.6)], [reviewedNozzle(1, status: 1)],
                        [reviewedNozzle(1, status: 2)], [reviewedNozzle(1, status: nil)]] {
            XCTAssertFalse(StudioPrintHotendChoice.assignmentValid(mapping, slice: slice, nozzles: nozzles, replacementTarget: nil))
        }
    }

    func testFixedLeftReviewCannotCaptureAStaleSelectedSpool() {
        func slot(_ material: String = "PLA", color: String = "FFFFFF", filamentID: String = "GFA00", side: Int = 1) -> StudioBridgePrintSlot {
            .init(amsID: 0, slotID: 0, material: material, color: color, filamentID: filamentID, extruder: side)
        }
        var filament = StudioBridgePrintFilament(index: 0, presetName: "PLA", material: "PLA", filamentID: "GFA00",
            color: "FFFFFF", extruder: 1, slot: slot())
        XCTAssertTrue(StudioPrintHotendChoice.slotsMatch([filament], current: [slot()]))
        for current in [[], [slot("PETG")], [slot(color: "000000")], [slot(filamentID: "GFA01")], [slot(side: 2)]] {
            XCTAssertFalse(StudioPrintHotendChoice.slotsMatch([filament], current: current))
        }
        filament.slot = nil
        XCTAssertFalse(StudioPrintHotendChoice.slotsMatch([filament], current: [slot()]))
        XCTAssertFalse(StudioPrintHotendChoice.slotsMatch([], current: [slot()]))
    }

    func testRecommendedAssignmentsRequireSlicedFlowSideDiameterAndHealthyInventory() throws {
        let standard = try XCTUnwrap(StudioPrintHotendChoice.slice(routing: slicedRouting([materialRoute()], dynamic: false), diameters: [0.4, 0.4]))
        func accepts(_ nozzle: StudioPrinterNozzle) -> Bool {
            StudioPrintHotendChoice.assignmentValid([nozzle.id ?? -1], slice: standard, nozzles: [nozzle], replacementTarget: nil)
        }
        XCTAssertTrue(accepts(reviewedNozzle()), "Mounted-only compatible right nozzle remains valid")
        for nozzle in [reviewedNozzle(type: "HH01"), reviewedNozzle(1), reviewedNozzle(diameter: 0.6),
                       reviewedNozzle(status: 1), reviewedNozzle(status: 2), reviewedNozzle(status: 4),
                       reviewedNozzle(status: nil), reviewedNozzle(type: "UNKNOWN")] {
            XCTAssertFalse(accepts(nozzle), "A printer recommendation cannot bypass the slice or health checks")
        }
        let high = try XCTUnwrap(StudioPrintHotendChoice.slice(routing: slicedRouting([materialRoute(flow: 1)], dynamic: false), diameters: [0.4, 0.4]))
        XCTAssertFalse(StudioPrintHotendChoice.assignmentValid([0], slice: high, nozzles: [reviewedNozzle()], replacementTarget: nil))
        XCTAssertTrue(StudioPrintHotendChoice.assignmentValid([0], slice: high, nozzles: [reviewedNozzle(type: "HH01")], replacementTarget: nil))
        XCTAssertFalse(StudioPrintHotendChoice.assignmentValid([16], slice: standard, nozzles: [reviewedNozzle()], replacementTarget: nil))
    }

    func testRecommendationValidationPreservesReplacementAliasAndSparseDynamicGroups() throws {
        let standard = try XCTUnwrap(StudioPrintHotendChoice.slice(routing: slicedRouting([materialRoute()], dynamic: false), diameters: [0.4, 0.4]))
        XCTAssertTrue(StudioPrintHotendChoice.assignmentValid([18], slice: standard, nozzles: [reviewedNozzle()], replacementTarget: 18))
        XCTAssertFalse(StudioPrintHotendChoice.assignmentValid([18], slice: standard,
            nozzles: [reviewedNozzle(), reviewedNozzle(18)], replacementTarget: 18), "Ambiguous aliases remain refused")
        let route = try slicedRouting([materialRoute(1, group: 7), materialRoute(3, flow: 3, group: 31)])
        let dynamic = try XCTUnwrap(StudioPrintHotendChoice.slice(routing: route, diameters: [0.4, 0.4]))
        XCTAssertEqual(dynamic.requirements.map(\.key), [7, 31])
        var mapping = Array(repeating: -1, count: 32); mapping[7] = 0; mapping[31] = 17
        let nozzles = [reviewedNozzle(), reviewedNozzle(17, type: "HU01")]
        XCTAssertEqual(nozzles[1].flowName, "TPU High Flow")
        XCTAssertTrue(StudioPrintHotendChoice.assignmentValid(mapping, slice: dynamic, nozzles: nozzles, replacementTarget: nil))
        mapping[31] = 0
        XCTAssertFalse(StudioPrintHotendChoice.assignmentValid(mapping, slice: dynamic, nozzles: nozzles, replacementTarget: nil))
        XCTAssertFalse(StudioPrintHotendChoice.assignmentValid([0, -1, 17], slice: dynamic, nozzles: nozzles, replacementTarget: nil))
    }

    private func review(session: UUID, revision: UInt64 = 1, sha: String = String(repeating: "a", count: 64),
                        type: String = "HS01", nozzleID: Int = 0, amsSession: UUID? = nil,
                        slice: StudioPrintHotendChoice.Slice) throws -> StudioPrintHotendChoice.Review {
        func binding(_ value: UUID) -> StudioH2CObservationBinding {
            .init(deviceKey: String(repeating: "c", count: 64), transportSessionID: value, selectionGeneration: 1, connectionGeneration: 1)
        }
        let path = "/offline/synthetic.gcode.3mf", source = String(repeating: "d", count: 40)
        let package = try StudioPrintPackage(path: path, receipt: ["schema_version": 1, "structurally_verified": true,
            "physical_print_qualified": false, "revision": revision, "source_sha": source, "archive_sha256": sha,
            "gcode_sha256": String(repeating: "b", count: 64), "path": path], expectedRevision: revision, sourceCommit: source)
        return .init(slice: slice,
            inventory: .init(kind: .printer, binding: binding(session), model: "Bambu Lab H2C", nozzles: [reviewedNozzle(nozzleID, type: type)]),
            ams: .init(kind: .filaments, binding: binding(amsSession ?? session), model: "Bambu Lab H2C"),
            replacementTarget: nil, package: package, filaments: [], calibration: 2)
    }

    func testRecommendedReviewMustExistAndStayBoundToSessionPackageAndSlice() throws {
        let slice = try XCTUnwrap(StudioPrintHotendChoice.slice(routing: slicedRouting([materialRoute()], dynamic: false), diameters: [0.4, 0.4]))
        let session = UUID()
        let original = try review(session: session, slice: slice)
        XCTAssertNil(StudioPrintHotendChoice.reviewProblem(mapping: [0], reviewed: original, current: original))
        XCTAssertNotNil(StudioPrintHotendChoice.reviewProblem(mapping: [0], reviewed: nil, current: nil))
        XCTAssertNotNil(StudioPrintHotendChoice.reviewProblem(mapping: [0], reviewed: original, current: nil))
        XCTAssertNotNil(StudioPrintHotendChoice.reviewProblem(mapping: nil, reviewed: original, current: original))
        let high = try XCTUnwrap(StudioPrintHotendChoice.slice(routing: slicedRouting([materialRoute(flow: 1)], dynamic: false), diameters: [0.4, 0.4]))
        for changed in [try review(session: UUID(), slice: slice), try review(session: session, revision: 2, slice: slice),
                        try review(session: session, sha: String(repeating: "e", count: 64), slice: slice),
                        try review(session: session, type: "HH01", slice: slice), try review(session: session, slice: high)] {
            XCTAssertNotNil(StudioPrintHotendChoice.reviewProblem(mapping: [0], reviewed: original, current: changed))
        }
        let crossed = try review(session: session, amsSession: UUID(), slice: slice)
        XCTAssertNotNil(StudioPrintHotendChoice.reviewProblem(mapping: [0], reviewed: crossed, current: crossed))
        let incompatible = try review(session: session, type: "HH01", slice: slice)
        XCTAssertNotNil(StudioPrintHotendChoice.reviewProblem(mapping: [0], reviewed: incompatible, current: incompatible))
        let left = try XCTUnwrap(StudioPrintHotendChoice.slice(routing: slicedRouting([materialRoute(side: 1)], dynamic: false), diameters: [0.4, 0.4]))
        let fixed = try review(session: session, nozzleID: 1, slice: left)
        XCTAssertNil(StudioPrintHotendChoice.fixedLeftReviewProblem(reviewed: fixed, current: fixed))
        XCTAssertNotNil(StudioPrintHotendChoice.fixedLeftReviewProblem(reviewed: nil, current: nil))
        XCTAssertNotNil(StudioPrintHotendChoice.fixedLeftReviewProblem(reviewed: fixed, current: nil))
        for changed in [try review(session: UUID(), nozzleID: 1, slice: left),
                        try review(session: session, revision: 2, nozzleID: 1, slice: left),
                        try review(session: session, type: "HH01", nozzleID: 1, slice: left)] {
            XCTAssertNotNil(StudioPrintHotendChoice.fixedLeftReviewProblem(reviewed: fixed, current: changed))
        }
        var changedAMS = fixed.ams
        changedAMS.slots = [.init(amsID: 0, trayID: 0, physicalExtruderID: 1, filamentID: "GFA00", presetID: "",
            material: "PLA", color: "000000")]
        let changedSpool = StudioPrintHotendChoice.Review(slice: fixed.slice, inventory: fixed.inventory, ams: changedAMS,
            replacementTarget: fixed.replacementTarget, package: fixed.package, filaments: fixed.filaments, calibration: fixed.calibration)
        XCTAssertNotNil(StudioPrintHotendChoice.fixedLeftReviewProblem(reviewed: fixed, current: changedSpool),
                        "The frozen review must reject a spool change during upload")
    }

    private func assignmentRequest() throws -> StudioHotendAssignment.Request {
        let slice = try XCTUnwrap(StudioPrintHotendChoice.slice(routing: slicedRouting([materialRoute()], dynamic: false),
                                                               diameters: [0.4, 0.4]))
        let review = try review(session: UUID(), slice: slice)
        let proof = StudioRemotePrintModelProof(controllerID: UUID(), controllerSession: UUID(), connectionGeneration: UUID(),
            printerSerialSHA256: review.inventory.binding.deviceKey, printerSubscription: UUID(),
            printerModel: "O1C", printerProduct: "Bambu Lab H2C")
        return .init(plate: 0, route: .companion(proof), review: review)
    }

    func testBlockedAssignmentOnlyQueriesAfterProofAndCoalescesRepeatedReports() throws {
        let input = StudioHotendAssignment.Input.eligible(try assignmentRequest())
        let reason = "Companion needs the printer’s model code."
        var state = StudioHotendAssignment()
        XCTAssertTrue(state.update(.blocked(reason)))
        XCTAssertNil(state.token)
        XCTAssertNil(state.deadline)
        XCTAssertEqual(state.message, reason)
        XCTAssertFalse(state.update(.blocked(reason), retry: true))
        XCTAssertTrue(state.update(input))
        let id = try XCTUnwrap(state.token)
        let deadline = try XCTUnwrap(state.deadline)
        for _ in 0..<10 {
            XCTAssertFalse(state.update(input))
            XCTAssertFalse(state.update(input, retry: true))
            XCTAssertEqual(state.token, id)
            XCTAssertEqual(state.deadline, deadline)
        }
        XCTAssertTrue(state.finish(id, current: input, result: .success([0])))
        XCTAssertNil(state.message)
        XCTAssertNil(state.token)
        XCTAssertEqual(state.recommendation, [0])
        XCTAssertFalse(state.update(input))
        XCTAssertFalse(state.finish(id, current: input, result: .failure(.message("late error"))))
        XCTAssertEqual(state.recommendation, [0])
    }

    func testV0WearFilamentAndColorInvalidatePendingAndCompletedRecommendations() throws {
        let initial = try assignmentRequest()
        func request(_ wear: Double = 1, _ filament: String = "ASA", _ color: String = "000000FF") -> StudioHotendAssignment.Request {
            var review = initial.review
            review.v0Nozzles = StudioPrintHotendChoice.Review.queryNozzles([
                .init(id: 0, diameter: 0.4, type: "HS01", status: 0, wear: wear, filamentID: filament, color: color)
            ])
            return .init(plate: 0, route: initial.route, review: review)
        }
        let original = request(), input = StudioHotendAssignment.Input.eligible(original)
        for changed in [request(2), request(1, "PLA"), request(1, "ASA", "FFFFFFFF")] {
            let next = StudioHotendAssignment.Input.eligible(changed)
            XCTAssertFalse(original.sameQuery(as: changed))
            var state = StudioHotendAssignment()
            XCTAssertTrue(state.update(input))
            let first = try XCTUnwrap(state.token)
            XCTAssertFalse(state.finish(first, current: next, result: .success([0])))
            XCTAssertTrue(state.finish(first, current: input, result: .success([0])))
            XCTAssertNotNil(StudioPrintHotendChoice.reviewProblem(mapping: state.recommendation, reviewed: original.review,
                                                                  current: changed.review))
            XCTAssertTrue(state.update(next))
            XCTAssertNil(state.recommendation)
            XCTAssertNotNil(state.token)
        }
    }

    func testStatusInterruptionsKeepOriginalAssignmentDeadlineAndRetireOldTokens() throws {
        let input = StudioHotendAssignment.Input.eligible(try assignmentRequest())
        var state = StudioHotendAssignment()
        let start = ContinuousClock.now
        XCTAssertTrue(state.update(input, now: start))
        for seconds in [1, 12, 27, 29, 30] {
            let old = try XCTUnwrap(state.token)
            XCTAssertTrue(state.update(.blocked("Refreshing"), now: start + .seconds(seconds)))
            XCTAssertTrue(state.update(.blocked("Waiting"), now: start + .seconds(seconds)))
            XCTAssertTrue(state.update(input, now: start + .seconds(seconds)))
            XCTAssertFalse(state.finish(old, current: input, result: .success([0]), now: start + .seconds(seconds)))
            if seconds < 30 { XCTAssertEqual(state.deadline, start + .seconds(30)) }
        }
        XCTAssertEqual(state.message, StudioHotendAssignment.timeoutMessage)
        XCTAssertNil(state.token)
        XCTAssertTrue(state.update(input, retry: true, now: start + .seconds(31)))
        XCTAssertEqual(state.deadline, start + .seconds(61))
    }

    func testAssignmentDeadlineWinsEvenIfTheTransportResumesFirstAndRequiresManualRetry() throws {
        let input = StudioHotendAssignment.Input.eligible(try assignmentRequest())
        let start = ContinuousClock.now
        var state = StudioHotendAssignment()
        XCTAssertTrue(state.update(input, now: start))
        let id = try XCTUnwrap(state.token)
        XCTAssertEqual(state.deadline, start + .seconds(30))
        XCTAssertTrue(state.finish(id, current: input, result: .success([0]), now: start + .seconds(30)))
        XCTAssertEqual(state.message, StudioHotendAssignment.timeoutMessage)
        XCTAssertNil(state.token)
        XCTAssertNil(state.recommendation)
        XCTAssertFalse(state.update(input))
        XCTAssertTrue(state.update(.blocked("Waiting for Companion")))
        XCTAssertTrue(state.update(input))
        XCTAssertNil(state.token, "A transient status change must not loop on the same failed query")
        XCTAssertEqual(state.message, StudioHotendAssignment.timeoutMessage)
        XCTAssertTrue(state.update(input, retry: true))
        let retry = try XCTUnwrap(state.token)
        XCTAssertNotEqual(id, retry)
        XCTAssertFalse(state.finish(id, current: input, result: .success([0])))
        XCTAssertTrue(state.finish(retry, current: input, result: .failure(.message("No compatible hotend"))))
        XCTAssertEqual(state.message, "No compatible hotend")
        XCTAssertFalse(state.update(input))
        XCTAssertTrue(state.update(input, retry: true))
        let final = try XCTUnwrap(state.token)
        XCTAssertTrue(state.finish(final, current: input, result: .success([0])))
        XCTAssertEqual(state.recommendation, [0])
    }

    func testAssignmentRejectsStaleRouteProofPlateAndPrinterBeforeAndAfterSupersession() throws {
        let request = try assignmentRequest()
        guard case .companion(let proof) = request.route else { return XCTFail() }
        let reconnect = StudioRemotePrintModelProof(controllerID: proof.controllerID, controllerSession: proof.controllerSession,
            connectionGeneration: UUID(), printerSerialSHA256: proof.printerSerialSHA256, printerSubscription: proof.printerSubscription,
            printerModel: proof.printerModel, printerProduct: proof.printerProduct)
        let input = StudioHotendAssignment.Input.eligible(request)
        let replacement = try review(session: UUID(), slice: request.review.slice)
        let changes: [StudioHotendAssignment.Input] = [
            .eligible(.init(plate: 0, route: .direct, review: request.review)),
            .eligible(.init(plate: 0, route: .companion(reconnect), review: request.review)),
            .eligible(.init(plate: 1, route: request.route, review: request.review)),
            .eligible(.init(plate: 0, route: request.route, review: replacement)),
            .blocked("Refresh the printer in Companion"), .inactive
        ]
        for changed in changes {
            var state = StudioHotendAssignment()
            XCTAssertTrue(state.update(input))
            let stale = try XCTUnwrap(state.token)
            XCTAssertFalse(state.finish(stale, current: changed, result: .success([0])))
            XCTAssertTrue(state.update(changed))
            XCTAssertFalse(state.finish(stale, current: input, result: .success([0])))
            XCTAssertFalse(state.finish(stale, current: changed, result: .failure(.message("late timeout"))))
            XCTAssertNil(state.recommendation)
            if case .eligible = changed {
                XCTAssertNotNil(state.token)
                XCTAssertNotEqual(state.token, stale)
            } else {
                XCTAssertNil(state.token)
                XCTAssertNil(state.deadline)
            }
        }
    }

    func testUnrelatedTrayChangesCannotKeepRestartingTheAssignment() throws {
        let request = try assignmentRequest()
        let original = request.review
        var ams = original.ams
        ams.slots.append(.init(amsID: 0, trayID: 1, physicalExtruderID: 0, filamentID: "GFA00",
                              presetID: "", material: "PLA", color: "FFFFFF"))
        let newReview = StudioPrintHotendChoice.Review(slice: original.slice, inventory: original.inventory, ams: ams,
            replacementTarget: original.replacementTarget, package: original.package,
            filaments: original.filaments, calibration: original.calibration)
        let input = StudioHotendAssignment.Input.eligible(request)
        let changed = StudioHotendAssignment.Input.eligible(.init(plate: request.plate, route: request.route, review: newReview))
        var state = StudioHotendAssignment()
        XCTAssertTrue(state.update(input))
        let id = try XCTUnwrap(state.token)
        XCTAssertTrue(state.update(changed))
        XCTAssertNil(state.token)
        XCTAssertNotNil(state.message)
        XCTAssertFalse(state.finish(id, current: changed, result: .success([0])))
        XCTAssertTrue(state.update(input))
        XCTAssertNil(state.token)
        XCTAssertTrue(state.update(input, retry: true))
        XCTAssertNotNil(state.token)
    }

    @MainActor func testMissingCompanionAPINeverFallsBackToDirectMapping() async throws {
        let request = try assignmentRequest()
        var directCalls = 0
        do {
            _ = try await request.route.query([:], api: nil) { _ in directCalls += 1; return [:] }
            XCTFail("An unavailable Companion API must block")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Companion"))
        }
        XCTAssertEqual(directCalls, 0)
        _ = try await StudioHotendAssignment.Route.direct.query(["version": 1], api: nil) { body in
            directCalls += 1
            XCTAssertEqual(body["command"] as? String, "get_auto_nozzle_mapping")
            XCTAssertEqual(body["version"] as? Int, 1)
            return [:]
        }
        XCTAssertEqual(directCalls, 1)
    }

    func testPendingPrintChoiceOnlyAllowsCompatibleHealthyHotends() {
        func nozzle(_ id: Int = 0, _ diameter: Double = 0.4, _ type: String = "HS01", _ status: Int? = 0) -> StudioPrinterNozzle {
            .init(id: id, position: nil, location: nil, diameter: diameter, type: type,
                  status: status, filamentID: nil, color: nil, wear: nil)
        }
        let selected = nozzle()
        XCTAssertNil(StudioPrintHotendChoice.refusal(candidate: nozzle(16), selected: selected, dynamic: false))
        for candidate in [nozzle(1), nozzle(16, 0.6), nozzle(16, 0.4, "HH01"), nozzle(16, 0.4, "HS00"),
                          nozzle(16, 0.4, "HS01", 1), nozzle(16, 0.4, "HS01", 2), nozzle(16, 0.4, "HS01", nil),
                          nozzle(16, 0.4, "UNKNOWN"), nozzle(2), nozzle(16, .nan)] {
            XCTAssertNotNil(StudioPrintHotendChoice.refusal(candidate: candidate, selected: selected, dynamic: false))
        }
        XCTAssertNotNil(StudioPrintHotendChoice.refusal(candidate: nozzle(16), selected: selected, dynamic: true))
        XCTAssertNotNil(StudioPrintHotendChoice.refusal(candidate: nozzle(16), selected: nil, dynamic: false))
        XCTAssertEqual(StudioPrintHotendChoice.wirePosition(0, replacementTarget: 18), 18)
        XCTAssertEqual(StudioPrintHotendChoice.wirePosition(17, replacementTarget: 18), 17)
        XCTAssertEqual(StudioPrintHotendChoice.wirePosition(1, replacementTarget: 18), 1)
        XCTAssertTrue(StudioPrintHotendChoice.unambiguous([nozzle(0), nozzle(1), nozzle(16)], replacementTarget: 18))
        XCTAssertFalse(StudioPrintHotendChoice.unambiguous([nozzle(0), nozzle(1)], replacementTarget: 1))
        XCTAssertFalse(StudioPrintHotendChoice.unambiguous([nozzle(0), nozzle(1)], replacementTarget: 255))
        XCTAssertFalse(StudioPrintHotendChoice.unambiguous([nozzle(0), nozzle(18)], replacementTarget: 18))
    }

    func testPrintMappingReplyRequiresTheRightNamespaceAndEveryUsedGroup() {
        let valid: [String: Any] = ["result": "success", "version": 1, "mapping": [1, 16, -1, 18]]
        XCTAssertEqual(StudioPrintHotendChoice.mapping(valid, dynamic: true, requiredKeys: [0, 1, 3], replacementTarget: nil), [1, 16, -1, 18])
        XCTAssertNil(StudioPrintHotendChoice.mapping(valid, dynamic: true, requiredKeys: [0, 2], replacementTarget: nil))
        XCTAssertNil(StudioPrintHotendChoice.mapping(valid, dynamic: true, requiredKeys: [0, 4], replacementTarget: nil))
        XCTAssertNil(StudioPrintHotendChoice.mapping(valid, dynamic: false, requiredKeys: [0], replacementTarget: nil))
        let malformed: [(String, Any)] = [("version", true), ("version", 0), ("result", "failed"), ("errno", 7),
            ("mapping", [true, 16] as [Any]), ("mapping", [0.5, 16]), ("mapping", ["1", 16] as [Any])]
        for (key, value) in malformed {
            var invalid = valid; invalid[key] = value
            XCTAssertNil(StudioPrintHotendChoice.mapping(invalid, dynamic: true, requiredKeys: [0], replacementTarget: nil), key)
        }
    }

    /// Toolhead 0 / 1, rack positions 1, 2, 3, 5 (ids 16, 17, 18, 20); ids 2 and
    /// 22 are outside the H2C's toolhead and rack ranges.
    private static let nozzles = #"""
    [{"id":0,"diameter":0.4,"type":"HS00","stat":0,"wear":2,"fila_id":"GFA00","color_m":"FFFFFFFF","p_t":7200},
     {"id":1,"diameter":0.4,"type":"HS00"},
     {"id":16,"diameter":0.4,"type":"HH00","stat":0,"p_t":59},
     {"id":17,"diameter":0.6,"type":"HS01","stat":4},
     {"id":18,"diameter":0.4,"type":"HS00","stat":1,"p_t":600},
     {"id":20,"diameter":0.8,"type":"HH01","stat":2},
     {"id":2,"diameter":0.4,"type":"HS00"},
     {"id":22,"diameter":0.4,"type":"HS00"}]
    """#

    private func snapshot(state: String = "IDLE", extruderState: UInt64 = 2, nozzleState: Int = 0,
                          holder: String? = #"{"stat":0,"pos":1,"info":1}"#, amsStatus: Int = 0, deviceType: Int = 1,
                          fun: String = "1000000000000000", nozzles: String = StudioHotendsPageTests.nozzles,
                          extra: String = "") throws -> StudioPrinterSnapshot {
        let holderField = holder.map { #","holder":\#($0)"# } ?? ""
        let json = #"""
        {"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"\#(state)",
         "cfg":"0","fun":"\#(fun)","aux":"0","stat":"0","ams_status":\#(amsStatus)\#(extra),
         "device":{"type":\#(deviceType),"extruder":{"state":\#(extruderState),"info":[
           {"id":0,"info":14,"temp":180,"hnow":0},{"id":1,"info":8,"temp":26,"hnow":1}]},
          "nozzle":{"state":\#(nozzleState),"info":\#(nozzles)}\#(holderField)},
         "ams":{"ams_exist_bits":"1","tray_exist_bits":"1","ams":[{"id":"0","info":"1003","tray":[
           {"id":"0","tray_info_idx":"GFA00","tray_type":"PLA","tray_sub_brands":"PLA Basic","tray_color":"FFFFFFFF"}]}]}}}
        """#
        var reducer = StudioPrinterTelemetryReducer()
        return try XCTUnwrap(try reducer.consume(Data(json.utf8)))
    }

    private func report(state: String = "IDLE", extruderState: UInt64 = 2, nozzleState: Int = 0,
                        holder: String? = #"{"stat":0,"pos":1,"info":1}"#, amsStatus: Int = 0, deviceType: Int = 1,
                        fun: String = "1000000000000000", nozzles: String = StudioHotendsPageTests.nozzles,
                        extra: String = "") throws -> StudioHotendReport {
        StudioHotendReport(try snapshot(state: state, extruderState: extruderState, nozzleState: nozzleState, holder: holder,
                                        amsStatus: amsStatus, deviceType: deviceType, fun: fun, nozzles: nozzles, extra: extra))
    }

    private func gate(_ action: StudioHotendAction, _ report: StudioHotendReport,
                      connected: Bool = true, busy: Bool = false) -> StudioHotendGate {
        StudioHotendRules.gate(action, report, connected: connected, busy: busy)
    }

    private func fields(_ action: StudioHotendAction) throws -> NSDictionary {
        try XCTUnwrap(StudioHotendCommand.fields(action)) as NSDictionary
    }

    // MARK: Commands

    func testRoutesAreBambusRackAndExtruderCommandsOnly() {
        XCTAssertEqual(StudioHotendCommand.routes, ["print.select_extruder", "print.nozzle_holder_ctrl",
                                                    "print.holder_nozzle_refresh", "print.ams_control"])
        XCTAssertTrue(StudioHotendCommand.routes.isSubset(of: StudioMQTTCodec.appCommandRoutes))
        XCTAssertTrue(StudioHotendCommand.routes.isDisjoint(with: StudioHotendCommand.neverSent))
        XCTAssertFalse(StudioHotendCommand.routes.contains { $0.hasPrefix("upgrade.") }, "No firmware commands")
        XCTAssertFalse(StudioHotendCommand.routes.contains("print.nozzle_info_confirm"), "Never trusts unread hotend data")
        XCTAssertEqual(StudioHotendCommand.envelope, "print")
    }

    func testCommandJSONIsBambusExactly() throws {
        XCTAssertEqual(try fields(.selectExtruder(1)), ["command": "select_extruder", "extruder_index": 1] as NSDictionary)
        XCTAssertEqual(try fields(.selectExtruder(0)), ["command": "select_extruder", "extruder_index": 0] as NSDictionary)
        XCTAssertEqual(try fields(.raiseRow(.a)), ["command": "nozzle_holder_ctrl", "action": 1] as NSDictionary)
        XCTAssertEqual(try fields(.raiseRow(.b)), ["command": "nozzle_holder_ctrl", "action": 2] as NSDictionary)
        XCTAssertEqual(try fields(.homeRack), ["command": "nozzle_holder_ctrl", "action": 0] as NSDictionary)
        XCTAssertEqual(try fields(.readAll), ["command": "holder_nozzle_refresh", "id": 255] as NSDictionary)
        XCTAssertEqual(try fields(.readHotend(rackIndex: 0)), ["command": "holder_nozzle_refresh", "id": 16] as NSDictionary)
        XCTAssertEqual(try fields(.readHotend(rackIndex: 5)), ["command": "holder_nozzle_refresh", "id": 21] as NSDictionary)
        XCTAssertEqual(try fields(.retrySwitch), ["command": "ams_control", "param": "resume"] as NSDictionary)
        XCTAssertEqual(try fields(.quitSwitch), ["command": "ams_control", "param": "abort"] as NSDictionary)
        // IDs outside the physical namespaces are never sent (Bambu's "R" row would send id 15).
        XCTAssertNil(StudioHotendCommand.fields(.selectExtruder(2)))
        XCTAssertNil(StudioHotendCommand.fields(.selectExtruder(-1)))
        XCTAssertNil(StudioHotendCommand.fields(.readHotend(rackIndex: -1)))
        XCTAssertNil(StudioHotendCommand.fields(.readHotend(rackIndex: 6)))
        XCTAssertFalse(StudioHotendCommand.isRouted(.readHotend(rackIndex: 6)))
        for action: StudioHotendAction in [.selectExtruder(0), .raiseRow(.a), .homeRack, .readAll, .readHotend(rackIndex: 2),
                                           .retrySwitch, .quitSwitch] {
            XCTAssertTrue(StudioHotendCommand.isRouted(action), "\(action)")
            XCTAssertNil(StudioHotendCommand.fields(action)?["sequence_id"], "The store adds sequence_id")
        }
    }

    func testCodecFramesHotendCommandsAndRejectsTheOnesNeverSent() throws {
        for json in [#"{"print":{"command":"select_extruder","extruder_index":1,"sequence_id":"30001"}}"#,
                     #"{"print":{"action":2,"command":"nozzle_holder_ctrl","sequence_id":"30002"}}"#,
                     #"{"print":{"command":"holder_nozzle_refresh","id":255,"sequence_id":"30003"}}"#,
                     #"{"print":{"command":"ams_control","param":"resume","sequence_id":"30004"}}"#] {
            let data = Data(json.utf8)
            let packet = try StudioMQTTCodec.appPrinterCommand(serial: "01P00A000000001", json: data)
            XCTAssertNotNil(packet.range(of: data), json)
        }
        for json in [#"{"print":{"command":"nozzle_info_confirm","id":255,"sequence_id":"30005"}}"#,
                     #"{"upgrade":{"command":"wtm_upgrade","module":"wtm_all","sequence_id":"30006","src_id":1}}"#] {
            XCTAssertThrowsError(try StudioMQTTCodec.appPrinterCommand(serial: "01P00A000000001", json: Data(json.utf8)), json)
        }
    }

    // MARK: Decoding

    func testDecodesToolheadAndRackHotends() throws {
        let report = try self.report()
        XCTAssertTrue(report.rackSupported, "fun bit 60")
        XCTAssertEqual(report.extruderCount, 2)
        XCTAssertEqual(report.currentExtruder, 0)
        XCTAssertEqual(report.switchState, .idle)
        XCTAssertEqual(Set(report.toolhead.keys), [0, 1], "id 2 is not an H2C toolhead")
        XCTAssertEqual(Set(report.rack.keys), [0, 1, 2, 4], "ids 16, 17, 18, 20; id 22 is outside the six positions")

        XCTAssertEqual(report.toolhead[0]?.label, "R")
        XCTAssertEqual(report.toolhead[1]?.label, "L")
        XCTAssertEqual(report.rack[0]?.label, "1")
        XCTAssertEqual(report.rack[4]?.label, "5")
        XCTAssertEqual(report.rack[0]?.onRack, true)
        XCTAssertEqual(report.toolhead[1]?.onRack, false)

        XCTAssertEqual(report.rack[0]?.condition, .normal)
        XCTAssertEqual(report.rack[0]?.isReliable, true)
        XCTAssertEqual(report.rack[1]?.condition, .unknown, "stat bits 1-2 = 2")
        XCTAssertEqual(report.rack[2]?.condition, .normal)
        XCTAssertEqual(report.rack[2]?.isReliable, false, "stat bit 0")
        XCTAssertEqual(report.rack[4]?.condition, .abnormal, "stat bits 1-2 = 1")
        XCTAssertEqual(report.toolhead[1]?.condition, .normal, "a missing stat is normal and reliable")
        XCTAssertEqual(report.toolhead[1]?.isReliable, true)
        XCTAssertEqual(report.condition(rackIndex: 3), .empty)
        XCTAssertEqual(report.condition(rackIndex: 5), .empty)

        XCTAssertEqual(report.rack[0]?.diameterText, "0.4 mm")
        XCTAssertEqual(report.rack[1]?.diameterText, "0.6 mm")
        XCTAssertEqual(report.rack[0]?.flowText, "High Flow")
        XCTAssertEqual(report.toolhead[0]?.flowText, "Standard")
        XCTAssertEqual(report.rack[4]?.typeText, "Hardened Steel")
        XCTAssertEqual(report.toolhead[0]?.typeText, "Stainless Steel")
        XCTAssertEqual(report.rack[0]?.tileTitle, "0.4 mm")
        XCTAssertEqual(report.rack[0]?.tileDetail, "High Flow")
        XCTAssertEqual(report.rack[1]?.tileTitle, "Unknown")
        XCTAssertEqual(report.rack[4]?.tileTitle, "Error")
        XCTAssertNil(report.rack[4]?.tileDetail)

        XCTAssertEqual(report.toolhead[0]?.usedTimeText, "2 h")
        XCTAssertEqual(report.rack[0]?.usedTimeText, "0 h")
        XCTAssertEqual(report.rack[2]?.usedTimeText, "10 min")
        XCTAssertNil(report.rack[1]?.usedTimeText)
        XCTAssertEqual(report.toolhead[0]?.wearText, "2")
        XCTAssertEqual(report.toolhead[0]?.filamentID, "GFA00")
        XCTAssertEqual(report.toolhead[0]?.colorHex, "#FFFFFFFF")
        XCTAssertEqual(report.filamentText(report.toolhead[0]), "PLA Basic", "Named by the spool with the same filament ID")
        XCTAssertNil(report.filamentText(report.rack[0]))

        XCTAssertEqual(report.extruders[0]?.hotendInstalled, true)
        XCTAssertEqual(report.extruders[0]?.hasFilament, true)
        XCTAssertEqual(report.extruders[1]?.hotendInstalled, true)
        XCTAssertEqual(report.extruders[1]?.hasFilament, false)

        XCTAssertEqual(report.rackState, .idle)
        XCTAssertEqual(report.rackPosition, .rowATop)
        XCTAssertEqual(report.rackSetup, 1)
        XCTAssertFalse(report.isReading)
        XCTAssertTrue(report.hasHotendToRead)
        XCTAssertFalse(report.rackFull)
    }

    func testDecodesExtruderStateBits() throws {
        let packed: UInt64 = 2 | (0xF << 4) | (1 << 8) | (2 << 12) | (1 << 15) | (1 << 19)
        let report = try self.report(extruderState: packed)
        XCTAssertNil(report.currentExtruder, "0xF: changing")
        XCTAssertTrue(report.currentIsChanging)
        XCTAssertEqual(report.targetExtruder, 1)
        XCTAssertEqual(report.switchState, .switching)
        XCTAssertTrue(report.busyLoading)
        XCTAssertTrue(report.extruderSwitching)

        let left = try self.report(extruderState: 2 | (1 << 4) | (1 << 8))
        XCTAssertEqual(left.currentExtruder, 1)
        XCTAssertFalse(left.extruderSwitching)
        let failed = try self.report(extruderState: 2 | (3 << 12))
        XCTAssertEqual(failed.switchState, .failed)
    }

    func testDecodesReadingProgressAndRackFieldsWithBambusDefaults() throws {
        let reading = try report(nozzleState: (5 << 4) | (2 << 8))
        XCTAssertEqual(reading.readingCount, 5)
        XCTAssertEqual(reading.readingIndex, 2)
        XCTAssertTrue(reading.isReading)

        let outOfRange = try report(holder: #"{"stat":12,"pos":7}"#)
        XCTAssertEqual(outOfRange.rackState, .unknown)
        XCTAssertEqual(outOfRange.rackPosition, .unknown)
        XCTAssertNil(outOfRange.rackSetup)

        let absent = try report(holder: nil)
        XCTAssertEqual(absent.rackState, .unknown, "absent holder.stat is -1")
        XCTAssertEqual(absent.rackPosition, .unknown)

        let moving = try report(holder: #"{"stat":6,"pos":1,"info":0}"#)
        XCTAssertEqual(moving.rackState, .liftingRack)
        XCTAssertTrue(moving.rackMoving)
        XCTAssertEqual(moving.rackSetup, 0)

        let noRack = try report(fun: "0")
        XCTAssertFalse(noRack.rackSupported)
    }

    func testRackFullNeedsTheToolheadAndAllSixPositions() throws {
        let full = #"[{"id":0,"diameter":0.4,"type":"HS00"},{"id":16,"diameter":0.4,"type":"HS00"},{"id":17,"diameter":0.4,"type":"HS00"},{"id":18,"diameter":0.4,"type":"HS00"},{"id":19,"diameter":0.4,"type":"HS00"},{"id":20,"diameter":0.4,"type":"HS00"},{"id":21,"diameter":0.4,"type":"HS00"}]"#
        XCTAssertTrue(try report(nozzles: full).rackFull)
        let noToolhead = full.replacingOccurrences(of: #"{"id":0,"diameter":0.4,"type":"HS00"},"#, with: "")
        XCTAssertFalse(try report(nozzles: noToolhead).rackFull)
    }

    func testDiameterAndUsedTimeTexts() {
        func hotend(_ diameter: Double?) -> StudioHotendReport.Hotend {
            .init(nozzle: StudioPrinterNozzle(id: 16, position: 0, location: "rack", diameter: diameter, type: "HS00",
                                              status: 0, filamentID: nil, color: nil, wear: nil), printSeconds: nil)
        }
        XCTAssertEqual(hotend(0.2).diameterText, "0.2 mm")
        XCTAssertEqual(hotend(0.8).diameterText, "0.8 mm")
        XCTAssertEqual(hotend(0.25).diameterText, "0.25 mm", "Other sizes stay as reported")
        XCTAssertEqual(hotend(nil).diameterText, "Unknown")

        XCTAssertNil(StudioHotendReport.usedTime(nil))
        XCTAssertNil(StudioHotendReport.usedTime(-1))
        XCTAssertEqual(StudioHotendReport.usedTime(0), "0 h")
        XCTAssertEqual(StudioHotendReport.usedTime(59), "0 h")
        XCTAssertEqual(StudioHotendReport.usedTime(60), "1 min")
        XCTAssertEqual(StudioHotendReport.usedTime(3599), "59 min")
        XCTAssertEqual(StudioHotendReport.usedTime(3600), "1 h")
        XCTAssertEqual(StudioHotendReport.usedTime(7199), "1 h")
    }

    // MARK: Grouping

    func testHotendsInfoRowsAndVersions() throws {
        var snapshot = try self.snapshot()
        snapshot.firmwareModules = ["wtm": "00.00.06.12", "wtm/16": "00.00.06.10", "wtm/21": "00.00.06.11"]
        let report = StudioHotendReport(snapshot)
        let rows = report.infoRows
        XCTAssertEqual(rows.map(\.id), ["R", "L", "1", "2", "3", "4", "5", "6"])
        XCTAssertEqual(rows.map(\.shortTitle), ["Right", "Left", "Rack", "Rack", "Rack", "Rack", "Rack", "Rack"])
        XCTAssertEqual(rows[0].hotend?.id, 0)
        XCTAssertEqual(rows[1].hotend?.id, 1)
        XCTAssertEqual(rows[2].hotend?.id, 16)
        XCTAssertEqual(rows[2].rackIndex, 0)
        XCTAssertNil(rows[5].hotend, "Position 4 is empty")
        XCTAssertEqual(rows[0].version, "00.00.06.12", "R is the wtm module")
        XCTAssertNil(rows[1].version, "Bambu has no firmware module for the left hotend")
        XCTAssertEqual(rows[2].version, "00.00.06.10", "Position 1 is wtm/16")
        XCTAssertEqual(rows[7].version, "00.00.06.11", "Position 6 is wtm/21")

        let noRack = try self.report(fun: "0", nozzles: #"[{"id":0,"diameter":0.4,"type":"HS00"},{"id":1,"diameter":0.4,"type":"HS00"}]"#)
        XCTAssertEqual(noRack.infoRows.map(\.id), ["R", "L"])
    }

    func testRackRowsAndBambusRaisedRowOrder() throws {
        XCTAssertEqual(StudioHotendReport.RackRow.a.rackIndices, [0, 2, 4])
        XCTAssertEqual(StudioHotendReport.RackRow.b.rackIndices, [1, 3, 5])
        XCTAssertEqual(StudioHotendReport.RackRow.a.positions, "1, 3, 5")
        XCTAssertEqual(StudioHotendReport.RackRow.b.positions, "2, 4, 6")

        let aTop = try report(holder: #"{"stat":0,"pos":1}"#).rowLayout
        XCTAssertEqual(aTop.top, .a)
        XCTAssertEqual(aTop.raised, .a)
        XCTAssertFalse(aTop.showsRaise(.a))
        XCTAssertTrue(aTop.showsRaise(.b))

        let bTop = try report(holder: #"{"stat":0,"pos":2}"#).rowLayout
        XCTAssertEqual(bTop.top, .b, "The raised row is drawn on top")
        XCTAssertEqual(bTop.bottom, .a)
        XCTAssertTrue(bTop.showsRaise(.a))
        XCTAssertFalse(bTop.showsRaise(.b))

        let unknown = try report(holder: #"{"stat":0,"pos":0}"#).rowLayout
        XCTAssertEqual(unknown.top, .a)
        XCTAssertNil(unknown.raised)
        XCTAssertTrue(unknown.showsRaise(.a) && unknown.showsRaise(.b))

        for layout in try [report(holder: #"{"stat":6,"pos":1}"#).rowLayout,
                           report(nozzleState: 3 << 4).rowLayout] {
            XCTAssertEqual(layout.status, .running, "Running... while the rack moves or hotends are read")
            XCTAssertFalse(layout.showsRaise(.a) || layout.showsRaise(.b))
        }
        let notReported = try report(holder: nil).rowLayout
        XCTAssertEqual(notReported.status, .notReported)
        XCTAssertFalse(notReported.showsRaise(.a) || notReported.showsRaise(.b))
    }

    // MARK: Enable rules

    func testIdlePrinterAllowsEachActionOnlyWhereItMakesSense() throws {
        let idle = try report()
        XCTAssertEqual(gate(.readAll, idle), .confirm)
        XCTAssertEqual(gate(.homeRack, idle), .confirm)
        XCTAssertEqual(gate(.raiseRow(.b), idle), .confirm)
        XCTAssertEqual(gate(.raiseRow(.a), idle), .disabled("Row A is already raised."))
        XCTAssertEqual(gate(.readHotend(rackIndex: 1), idle), .confirm, "Position 2 is Unknown")
        XCTAssertFalse(gate(.readHotend(rackIndex: 0), idle).isEnabled, "Known hotends are read with Read All")
        XCTAssertFalse(gate(.readHotend(rackIndex: 3), idle).isEnabled, "Empty position")
        XCTAssertEqual(gate(.selectExtruder(1), idle), .confirm)
        XCTAssertEqual(gate(.selectExtruder(0), idle), .disabled("The right extruder is already active."))
        XCTAssertFalse(gate(.retrySwitch, idle).isEnabled)
        XCTAssertFalse(gate(.quitSwitch, idle).isEnabled)
        XCTAssertEqual(gate(.readAll, idle, connected: false), .disabled(StudioHotendRules.notConnectedText))
        XCTAssertEqual(gate(.selectExtruder(1), idle, busy: true), .disabled(StudioHotendRules.busyText))
    }

    func testPrintingBlocksTheRackAndPausedAllowsOnlyTheExtruderSwitch() throws {
        let rackActions: [StudioHotendAction] = [.readAll, .homeRack, .raiseRow(.b), .readHotend(rackIndex: 1)]
        for state in ["RUNNING", "PREPARE", "SLICING"] {
            let printing = try report(state: state)
            for action in rackActions + [.selectExtruder(1)] {
                XCTAssertFalse(gate(action, printing).isEnabled, "\(state) \(action)")
            }
        }
        let paused = try report(state: "PAUSE")
        XCTAssertEqual(gate(.selectExtruder(1), paused), .confirm, "Bambu allows the switch while paused")
        for action in rackActions { XCTAssertFalse(gate(action, paused).isEnabled, "\(action)") }
        XCTAssertTrue(StudioHotendRules.prompt(.selectExtruder(1), paused).message.contains("paused"))
    }

    func testUpdatingFilamentChangeLoadingAndModeBlockEverythingThatMoves() throws {
        let moving: [StudioHotendAction] = [.readAll, .homeRack, .raiseRow(.b), .readHotend(rackIndex: 1), .selectExtruder(1)]
        let blocked = try [
            report(extra: #","upgrade_state":{"dis_state":2,"status":"FLASHING"}"#),
            report(amsStatus: 0x0100),
            report(extruderState: 2 | (1 << 19)),
            report(deviceType: 0),
        ]
        for report in blocked {
            for action in moving { XCTAssertFalse(gate(action, report).isEnabled, "\(action)") }
        }
        XCTAssertEqual(gate(.readAll, try report(amsStatus: 0x0100)), .disabled(StudioHotendRules.filamentText))
        XCTAssertEqual(gate(.readAll, try report(extra: #","upgrade_state":{"dis_state":2}"#)),
                       .disabled(StudioHotendRules.upgradingText))
    }

    func testRackRulesFollowCtrlCanReadAll() throws {
        let reading = try report(nozzleState: 3 << 4)
        XCTAssertEqual(gate(.readAll, reading), .disabled("The printer is reading the hotends."))
        XCTAssertFalse(gate(.homeRack, reading).isEnabled)

        let moving = try report(holder: #"{"stat":8,"pos":1}"#)
        XCTAssertEqual(gate(.readAll, moving), .disabled("The rack is moving. Wait until it stops."))
        XCTAssertFalse(gate(.raiseRow(.b), moving).isEnabled)
        XCTAssertFalse(gate(.homeRack, moving).isEnabled)

        let unknown = try report(holder: nil)
        XCTAssertFalse(gate(.readAll, unknown).isEnabled, "Bambu reads only with the rack idle")
        XCTAssertFalse(gate(.raiseRow(.a), unknown).isEnabled)
        XCTAssertEqual(gate(.homeRack, unknown), .confirm, "Homing stays available when the rack's state is unreported")

        let empty = try report(nozzles: "[]")
        XCTAssertEqual(gate(.readAll, empty), .disabled("No hotend is reported on the toolhead or the rack."))

        let noRack = try report(fun: "0")
        XCTAssertFalse(gate(.readAll, noRack).isEnabled)
        XCTAssertFalse(gate(.homeRack, noRack).isEnabled)
        XCTAssertEqual(gate(.selectExtruder(1), noRack), .confirm, "The extruder switch doesn't need a rack")
    }

    func testExtruderSwitchFailureOffersRetryAndQuitByBambusRules() throws {
        let switching = try report(extruderState: 2 | (0xF << 4) | (1 << 8) | (2 << 12))
        XCTAssertEqual(gate(.selectExtruder(1), switching), .disabled("The extruder is switching."))
        XCTAssertFalse(gate(.retrySwitch, switching).isEnabled)

        let failed = try report(extruderState: 2 | (1 << 8) | (3 << 12))
        XCTAssertEqual(gate(.retrySwitch, failed), .confirm)
        XCTAssertEqual(gate(.quitSwitch, failed), .confirm)
        XCTAssertFalse(gate(.selectExtruder(1), failed).isEnabled, "Retry or quit the failed switch first")

        let pausedFailed = try report(state: "PAUSE", extruderState: 2 | (1 << 8) | (3 << 12))
        XCTAssertEqual(gate(.retrySwitch, pausedFailed), .confirm)
        XCTAssertFalse(gate(.quitSwitch, pausedFailed).isEnabled, "Quit only when no print is running or paused")

        let laserJob = try report(extruderState: 2 | (1 << 8) | (3 << 12), extra: #","job_attr":32"#)
        XCTAssertEqual(gate(.retrySwitch, laserJob), .disabled(StudioPrinterSnapshot.resumeOnPrinterText))
    }

    // MARK: Confirmations

    func testEveryConfirmationSaysWhatMoves() throws {
        let idle = try report()
        let actions: [StudioHotendAction] = [.selectExtruder(1), .selectExtruder(0), .raiseRow(.a), .raiseRow(.b), .homeRack,
                                             .readAll, .readHotend(rackIndex: 2), .retrySwitch, .quitSwitch]
        for action in actions {
            let prompt = StudioHotendRules.prompt(action, idle)
            XCTAssertTrue(prompt.message.contains("move"), "\(action): \(prompt.message)")
            XCTAssertTrue(prompt.message.contains(StudioHotendRules.handsText), "\(action)")
            XCTAssertFalse(prompt.title.isEmpty)
            XCTAssertFalse(prompt.confirm.isEmpty)
        }
        XCTAssertTrue(StudioHotendRules.prompt(.selectExtruder(1), idle).message.contains("left extruder"))
        XCTAssertTrue(StudioHotendRules.prompt(.selectExtruder(0), idle).message.contains("right extruder"))
        XCTAssertTrue(StudioHotendRules.prompt(.raiseRow(.b), idle).message.contains("positions 2, 4, 6"))
        XCTAssertTrue(StudioHotendRules.prompt(.readHotend(rackIndex: 2), idle).message.contains("rack position 3"))
        XCTAssertTrue(StudioHotendRules.prompt(.readAll, idle).message.contains("toolhead and the hotend rack will move"))
        XCTAssertTrue(StudioHotendRules.prompt(.quitSwitch, idle).message.contains("doesn't document"),
                      "An unknown physical effect is treated as motion and said so")
    }

    // MARK: Outcomes

    func testOutcomesComeOnlyFromTheReport() throws {
        typealias E = StudioHotendExpectation
        let idle = try report()

        // Extruder switch: unchanged report, switching, then the left extruder active, or a failure.
        XCTAssertEqual(E.observe(.selectExtruder(1), now: idle, started: false), .init(started: false, outcome: nil))
        let switching = try report(extruderState: 2 | (0xF << 4) | (1 << 8) | (2 << 12))
        XCTAssertEqual(E.observe(.selectExtruder(1), now: switching, started: false), .init(started: true, outcome: nil))
        let left = try report(extruderState: 2 | (1 << 4) | (1 << 8))
        XCTAssertEqual(E.observe(.selectExtruder(1), now: left, started: true), .init(started: true, outcome: .done))
        let failed = try report(extruderState: 2 | (1 << 8) | (3 << 12))
        XCTAssertEqual(E.observe(.selectExtruder(1), now: failed, started: true), .init(started: true, outcome: .failed))

        // Read All: done only after the report showed reading and then stopped.
        let reading = try report(nozzleState: (4 << 4) | (1 << 8))
        XCTAssertEqual(E.observe(.readAll, now: idle, started: false), .init(started: false, outcome: nil))
        XCTAssertEqual(E.observe(.readAll, now: reading, started: false), .init(started: true, outcome: nil))
        XCTAssertEqual(E.observe(.readAll, now: idle, started: true), .init(started: true, outcome: .done))
        XCTAssertEqual(E.progressText(.readAll, now: reading), "Reading hotends (1/4)…")

        // Raise Row B: done when the rack is idle with Row B raised.
        let lifting = try report(holder: #"{"stat":6,"pos":1}"#)
        XCTAssertEqual(E.observe(.raiseRow(.b), now: lifting, started: false), .init(started: true, outcome: nil))
        let bRaised = try report(holder: #"{"stat":0,"pos":2}"#)
        XCTAssertEqual(E.observe(.raiseRow(.b), now: bRaised, started: true), .init(started: true, outcome: .done))
        XCTAssertEqual(E.observe(.raiseRow(.b), now: idle, started: false), .init(started: false, outcome: nil))

        // Homing: done only once the rack was seen moving and is idle again.
        let homing = try report(holder: #"{"stat":3,"pos":0}"#)
        XCTAssertEqual(E.observe(.homeRack, now: idle, started: false), .init(started: false, outcome: nil))
        XCTAssertEqual(E.observe(.homeRack, now: homing, started: false), .init(started: true, outcome: nil))
        XCTAssertEqual(E.observe(.homeRack, now: idle, started: true), .init(started: true, outcome: .done))

        // Retry: done only when the extruder that was asked for is active.
        XCTAssertEqual(E.observe(.retrySwitch, now: failed, started: false, target: 1), .init(started: false, outcome: nil))
        XCTAssertEqual(E.observe(.retrySwitch, now: switching, started: false, target: 1), .init(started: true, outcome: nil))
        XCTAssertEqual(E.observe(.retrySwitch, now: left, started: true, target: 1), .init(started: true, outcome: .done))
        XCTAssertEqual(E.observe(.retrySwitch, now: idle, started: true, target: 1), .init(started: true, outcome: .ended),
                       "Ended on the right extruder, not the left one asked for: not success")
        XCTAssertEqual(E.observe(.retrySwitch, now: left, started: true, target: nil), .init(started: true, outcome: .ended),
                       "Without a known target the side can't be confirmed")
        XCTAssertEqual(E.observe(.retrySwitch, now: failed, started: true, target: 1), .init(started: true, outcome: .failed))

        // Quit: nothing while the report still shows a switch failed or running; then a neutral "ended".
        XCTAssertEqual(E.observe(.quitSwitch, now: failed, started: false), .init(started: false, outcome: nil))
        XCTAssertEqual(E.observe(.quitSwitch, now: switching, started: false), .init(started: true, outcome: nil))
        let busy = try report(extruderState: 2 | (1 << 12))
        XCTAssertEqual(E.observe(.quitSwitch, now: busy, started: true), .init(started: true, outcome: nil))
        let changing = try report(extruderState: 2 | (0xF << 4))
        XCTAssertEqual(E.observe(.quitSwitch, now: changing, started: true), .init(started: true, outcome: nil),
                       "Current extruder 0xF: still changing")
        XCTAssertEqual(E.observe(.quitSwitch, now: idle, started: true), .init(started: true, outcome: .ended))
        XCTAssertNotEqual(E.observe(.quitSwitch, now: idle, started: true).outcome, .done, "Quit is never reported as success")
        XCTAssertEqual(E.progressText(.quitSwitch, now: switching), "The report still shows the extruder switching…")
    }

    @MainActor
    func testStatusLineNeverClaimsSuccessBeforeTheReportShowsIt() throws {
        let idle = try report()
        var attempt = StudioHotendActivity.Attempt(id: UUID(), action: .selectExtruder(1), printer: "01P00A000000001")
        XCTAssertEqual(StudioHotendActivity.status(attempt, now: idle).text, "Sending to the printer…")
        attempt.phase = .answered
        XCTAssertEqual(StudioHotendActivity.status(attempt, now: idle).tone, .progress)
        XCTAssertFalse(StudioHotendActivity.status(attempt, now: idle).text.contains("active"))
        attempt.expired = true
        XCTAssertEqual(StudioHotendActivity.status(attempt, now: idle).text, StudioHotendExpectation.notShownText)
        XCTAssertEqual(StudioHotendActivity.status(attempt, now: idle).tone, .warning)
        attempt.expired = false
        attempt.phase = .unconfirmed("The printer didn't confirm this command.")
        XCTAssertEqual(StudioHotendActivity.status(attempt, now: idle).tone, .warning)
        attempt.started = true
        XCTAssertEqual(StudioHotendActivity.status(attempt, now: idle).text, "Switching to the left extruder…")
        attempt.outcome = .done
        let left = try report(extruderState: 2 | (1 << 4) | (1 << 8))
        XCTAssertEqual(StudioHotendActivity.status(attempt, now: left).text, "The printer reports the left extruder is active.")
        XCTAssertEqual(StudioHotendActivity.status(attempt, now: left).tone, .success)
        attempt.phase = .failed("The printer refused the command (0502-4019).")
        XCTAssertEqual(StudioHotendActivity.status(attempt, now: left).tone, .failure)

        // Retry records the side asked for; Quit ends neutrally.
        let idleRight = idle
        var retry = StudioHotendActivity.Attempt(id: UUID(), action: .retrySwitch, printer: "01P00A000000001")
        retry.phase = .answered; retry.started = true; retry.switchTarget = 1
        retry.outcome = .done
        XCTAssertEqual(StudioHotendActivity.status(retry, now: left).text,
                       "The printer reports the switch finished: the left extruder is active.")
        retry.outcome = .ended
        XCTAssertEqual(StudioHotendActivity.status(retry, now: idleRight).tone, .neutral)
        XCTAssertTrue(StudioHotendActivity.status(retry, now: idleRight).text.contains("not the left one"))
        var quit = StudioHotendActivity.Attempt(id: UUID(), action: .quitSwitch, printer: "01P00A000000001")
        quit.phase = .answered; quit.started = true
        XCTAssertEqual(StudioHotendActivity.status(quit, now: idleRight).tone, .progress)
        quit.outcome = .ended
        let ended = StudioHotendActivity.status(quit, now: idleRight)
        XCTAssertEqual(ended.tone, .neutral)
        XCTAssertEqual(ended.text, "The printer's report no longer shows a failed or running switch. It reports the right extruder active.")
    }

    // MARK: Test printer

    #if targetEnvironment(simulator)
    @MainActor
    func testTestPrinterSeedsTheRackAndAnswersOnlyItsRoutes() throws {
        let toolhead: [String: Any] = ["id": 0, "diameter": 0.4, "type": "HS00"]
        var seeded: [String: Any] = ["device": ["nozzle": ["info": [toolhead]]]]
        StudioFilamentUIFixture.seedHotends(&seeded)
        let device = try XCTUnwrap(seeded["device"] as? [String: Any])
        let info = try XCTUnwrap((device["nozzle"] as? [String: Any])?["info"] as? [[String: Any]])
        XCTAssertEqual(info.compactMap { ($0["id"] as? NSNumber)?.intValue }, [0, 1, 16, 17, 18, 19, 20])
        XCTAssertEqual((device["holder"] as? [String: Any])?["stat"] as? Int, 0)

        let fixture = StudioFilamentUIFixture()
        let nozzle: [String: Any] = ["state": 0, "info": [["id": 16]]]
        let printerDevice: [String: Any] = ["extruder": ["state": 2], "holder": ["stat": 0, "pos": 1], "nozzle": nozzle]
        fixture.report = ["gcode_state": "IDLE", "device": printerDevice]
        let handler = StudioFilamentUIFixture.hotendsFixture
        var reply: [String: Any] = [:]
        let moved = handler(fixture, "print", "nozzle_holder_ctrl", ["command": "nozzle_holder_ctrl", "action": 2], &reply)
        XCTAssertTrue(moved)
        XCTAssertNil(reply["result"])
        let holder = ((fixture.report["device"] as? [String: Any])?["holder"] as? [String: Any])
        XCTAssertEqual(holder?["stat"] as? Int, 6, "The rack reports moving right away")

        reply = [:]
        let read = handler(fixture, "print", "holder_nozzle_refresh", ["command": "holder_nozzle_refresh", "id": 255], &reply)
        XCTAssertTrue(read)
        XCTAssertEqual(reply["err_code"] as? Int, StudioHotendSimulator.rackBusyCode, "Busy while the rack moves")

        reply = [:]
        let control = handler(fixture, "print", "ams_control", ["command": "ams_control", "param": "resume"], &reply)
        XCTAssertFalse(control, "Without a failed switch, ams_control belongs to the filament fixture")
        let other = handler(fixture, "print", "pause", ["command": "pause", "param": ""], &reply)
        XCTAssertFalse(other)
    }
    #endif
}
