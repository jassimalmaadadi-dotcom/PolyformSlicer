import XCTest
@testable import Studio

/// Isolated view-state checks. No client, network, observation synthesis in the
/// app, or physical operation; fixtures are passed directly to pure functions.
final class StudioDeviceControlPresentationTests: XCTestCase {
    private typealias P = StudioDeviceControlPresentation
    private typealias M = StudioDeviceControlModels
    private let controller = UUID(), session = UUID(), selection = UUID(), safety = UUID()
    private func binding(serial: String = String(repeating: "a", count: 64), selection: UUID? = nil) throws -> M.PrinterBinding {
        .init(configuration: try StudioControllerTestFixture.configuration(), controllerID: controller,
              sessionID: session, printerID: "synthetic-printer", serialSHA256: serial, selectionGeneration: selection ?? self.selection)
    }
    private func motion(binding: M.PrinterBinding? = nil, at: Double = 100, hardware: UInt64 = 1, home: Int? = 7) throws -> M.MotionSnapshot {
        .init(observation: .init(binding: try binding ?? self.binding(), revision: 1, capturedUptime: at),
              hardwareGeneration: hardware, idle: true, upgrading: false, homeFlags: home, jogAvailable: true, homeAvailable: true)
    }
    private func drying(binding: M.PrinterBinding? = nil, at: Double = 100, identity: UInt64 = 1,
                        settings: M.DryingSettings = .init(temperatureC: 85, hours: 24), qualified: Bool = true) throws -> M.DryingSnapshot {
        .init(observation: .init(binding: try binding ?? self.binding(), revision: 1, capturedUptime: at),
              unit: try .init(id: 128, kind: .amsHT, identityGeneration: identity), present: true, remoteDrying: true,
              state: .off, upgrading: false, startAvailable: true, stopAvailable: true,
              startSafetyGeneration: qualified ? safety : nil, qualifiedStartSettings: qualified ? settings : nil,
              reportedSettings: settings)
    }
    private func source(snapshot: M.DryingSnapshot?, catalog: UInt64? = 2,
                        materialName: String = "Synthetic PETG", rotation: Bool? = false) throws -> P.DryingSource {
        .init(unit: try snapshot?.unit ?? .init(id: 128, kind: .amsHT, identityGeneration: 1), snapshot: snapshot,
              catalogGeneration: catalog, materials: [.init(id: "petg", name: materialName, filamentType: "PETG")],
              reportedMaterialID: "petg", reportedMaterialName: materialName, reportedRotation: rotation)
    }
    private func expect(_ issue: M.Issue, file: StaticString = #filePath, line: UInt = #line, _ operation: () throws -> Void) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? M.Issue, issue, file: file, line: line)
        }
    }

    func testEveryLabelledJogTapFreezesAxisSignAndStepWithoutASecondReview() throws {
        let snapshot = try motion()
        for axis in M.Axis.allCases {
            for amount in [-10, -1, 1, 10] {
                var interaction = P.MotionInteraction()
                let reviewed = try interaction.jog(axis: axis, millimeters: amount, displayed: snapshot, latest: snapshot, readiness: .ready, now: 100)
                XCTAssertEqual(reviewed.intent, .jog(axis: axis.rawValue, distance: amount))
                XCTAssertEqual(reviewed.binding, snapshot.observation.binding)
                XCTAssertTrue(interaction.submitting); XCTAssertNil(interaction.homeEditor)
                XCTAssertTrue(P.motionTitle(.jog(axis: axis, millimeters: amount)).contains("\(amount > 0 ? "+" : "")\(amount) mm"))
            }
        }
    }
    func testJogTapConsumesSynchronouslyAndPendingUnknownCannotRearm() throws {
        let snapshot = try motion(); var interaction = P.MotionInteraction()
        let first = try interaction.jog(axis: .x, millimeters: 1, displayed: snapshot, latest: snapshot, readiness: .ready, now: 100)
        expect(.busy) { _ = try interaction.jog(axis: .x, millimeters: 1, displayed: snapshot, latest: snapshot, readiness: .ready, now: 100) }
        interaction.submissionFinished()
        expect(.unresolvedRequest) { _ = try interaction.jog(axis: .x, millimeters: 1, displayed: snapshot, latest: snapshot, readiness: .unresolvedRequest, now: 100) }
        let deliberateNext = try interaction.jog(axis: .x, millimeters: 1, displayed: snapshot, latest: snapshot, readiness: .ready, now: 100)
        XCTAssertNotEqual(first.reviewID, deliberateNext.reviewID)
    }
    func testDisplayedBindingAndHardwareCannotBeReplacedBetweenTapAndFreshRead() throws {
        let displayed = try motion()
        for latest in [try motion(binding: binding(serial: String(repeating: "b", count: 64))),
                       try motion(binding: binding(selection: UUID())), try motion(hardware: 2), try motion(home: 3)] {
            var interaction = P.MotionInteraction()
            expect(.changedContext) { _ = try interaction.jog(axis: .x, millimeters: 1, displayed: displayed, latest: latest, readiness: .ready, now: 100) }
            XCTAssertFalse(interaction.submitting)
        }
        var interaction = P.MotionInteraction()
        expect(.staleObservation) { _ = try interaction.jog(axis: .x, millimeters: 1, displayed: displayed, latest: motion(at: 116), readiness: .ready, now: 116) }
        expect(.missingEvidence) { _ = try interaction.jog(axis: .x, millimeters: 1, displayed: displayed, latest: nil, readiness: .ready, now: 100) }
    }
    func testHomeOnlyReviewsUntilFinalConfirmationAndCancelDropsUnsentChoice() throws {
        let snapshot = try motion(home: nil); var interaction = P.MotionInteraction()
        try interaction.reviewHome(printerName: "Original printer", displayed: snapshot, latest: snapshot, readiness: .ready, now: 100)
        XCTAssertFalse(interaction.submitting); XCTAssertEqual(interaction.homeEditor?.phase, .reviewing)
        XCTAssertEqual(interaction.homePrinterName, "Original printer")
        interaction.cancelHome(); XCTAssertNil(interaction.homeEditor)
        expect(.missingEvidence) { _ = try interaction.confirmHome(latest: snapshot, readiness: .ready, now: 100) }
        try interaction.reviewHome(printerName: "Original printer", displayed: snapshot, latest: snapshot, readiness: .ready, now: 100)
        let review = try interaction.confirmHome(latest: snapshot, readiness: .ready, now: 100)
        XCTAssertEqual(review.intent, .home); XCTAssertTrue(interaction.submitting)
        interaction.cancelHome(); interaction.submissionFinished()
        expect(.invalidState) { _ = try interaction.confirmHome(latest: snapshot, readiness: .ready, now: 100) }
    }
    func testHomeReviewExpiresDespiteNewIdenticalObservation() throws {
        let snapshot = try motion(); var interaction = P.MotionInteraction()
        try interaction.reviewHome(printerName: "Printer", displayed: snapshot, latest: snapshot, readiness: .ready, now: 100)
        expect(.staleObservation) { _ = try interaction.confirmHome(latest: motion(at: 116), readiness: .ready, now: 116) }
        XCTAssertFalse(interaction.submitting)
    }
    func testAvailabilityDistinguishesMissingHomingAndUnresolvedRequest() throws {
        XCTAssertEqual(P.motionIssue(.home, snapshot: nil, readiness: .ready, now: 100), "Fresh, verified movement details are not available from this connection.")
        XCTAssertEqual(P.motionIssue(.jog(axis: .z, millimeters: 1), snapshot: try motion(home: 3), readiness: .ready, now: 100),
                       "This axis has not been confirmed homed. Review Home first.")
        XCTAssertEqual(P.motionIssue(.home, snapshot: try motion(), readiness: .unresolvedRequest, now: 100),
                       "The previous request is unconfirmed. Check its status before another action.")
    }
    func testUnknownDryingValuesStayUnknownAndLocalEditsLeaveReportsUntouched() throws {
        let empty = try source(snapshot: nil, rotation: nil)
        let unknown = P.DryingDraft(source: empty)
        XCTAssertEqual(unknown.temperature, ""); XCTAssertEqual(unknown.hours, ""); XCTAssertNil(unknown.rotateSpools)
        let reported = try source(snapshot: drying())
        let initial = P.DryingDraft(source: reported)
        var edited = initial; edited.temperature = "60"; edited.hours = "8"; edited.rotateSpools = true
        XCTAssertEqual(initial.temperature, "85"); XCTAssertEqual(initial.hours, "24"); XCTAssertEqual(initial.rotateSpools, false)
        XCTAssertEqual(reported.snapshot?.reportedSettings, .init(temperatureC: 85, hours: 24))
        XCTAssertEqual(P.dryingState(nil), "Not reported")
    }
    func testDryingPreparationCarriesFullSourceChoicesWithoutConstructingLegacyStartRequest() throws {
        let snapshot = try drying(); let source = try source(snapshot: snapshot); let draft = P.DryingDraft(source: source)
        let prepared = P.DryingPreparation(snapshot: snapshot, catalogGeneration: 2, material: source.materials[0],
                                            settings: .init(temperatureC: 85, hours: 24), rotateSpools: false)
        XCTAssertNoThrow(try prepared.validate(draft: draft, original: source, current: source, latest: snapshot, readiness: .ready, now: 100))
        XCTAssertEqual(prepared.settings.temperatureC, 85); XCTAssertEqual(prepared.material.filamentType, "PETG")
        XCTAssertFalse(prepared.rotateSpools)
        // This packet is only for the injected typed preparation adapter, never
        // legacy dryStart (which cannot carry its material and rotation fields).
        XCTAssertEqual(prepared.snapshot.unit.id, 128)
    }
    func testChangedMaterialRotationCatalogUnitOrSettingCannotReuseQualification() throws {
        let snapshot = try drying(); let source = try source(snapshot: snapshot); let draft = P.DryingDraft(source: source)
        let prepared = P.DryingPreparation(snapshot: snapshot, catalogGeneration: 2, material: source.materials[0],
                                            settings: .init(temperatureC: 85, hours: 24), rotateSpools: false)
        for change in [P.DryingDraft(materialID: "another", temperature: "85", hours: "24", rotateSpools: false),
                       .init(materialID: "petg", temperature: "65", hours: "24", rotateSpools: false),
                       .init(materialID: "petg", temperature: "85", hours: "24", rotateSpools: true),
                       .init(materialID: "petg", temperature: "85", hours: "24", rotateSpools: nil)] {
            expect(.changedContext) { try prepared.validate(draft: change, original: source, current: source, latest: snapshot, readiness: .ready, now: 100) }
        }
        for changed in [try self.source(snapshot: snapshot, catalog: 3), try self.source(snapshot: snapshot, materialName: "Replaced preset"),
                        try self.source(snapshot: drying(identity: 2))] {
            expect(.changedContext) { try prepared.validate(draft: draft, original: source, current: changed, latest: changed.snapshot, readiness: .ready, now: 100) }
        }
    }
    func testDryingPreparationRejectsIncompleteStaleOrUnknownEvidence() throws {
        let snapshot = try drying(); let source = try source(snapshot: snapshot); let draft = P.DryingDraft(source: source)
        let prepared = P.DryingPreparation(snapshot: snapshot, catalogGeneration: 2, material: source.materials[0],
                                            settings: .init(temperatureC: 85, hours: 24), rotateSpools: false)
        expect(.unresolvedRequest) { try prepared.validate(draft: draft, original: source, current: source, latest: snapshot, readiness: .unresolvedRequest, now: 100) }
        expect(.staleObservation) { try prepared.validate(draft: draft, original: source, current: source, latest: drying(at: 161), readiness: .ready, now: 161) }
        let unqualified = try drying(qualified: false)
        let bad = P.DryingPreparation(snapshot: unqualified, catalogGeneration: 2, material: source.materials[0], settings: prepared.settings, rotateSpools: false)
        expect(.missingEvidence) { try bad.validate(draft: draft, original: source, current: source, latest: unqualified, readiness: .ready, now: 100) }
    }
}
