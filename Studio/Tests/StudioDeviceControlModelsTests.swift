import XCTest
@testable import Studio

/// Pure presentation tests. No Store/client, transport, credentials or input.
final class StudioDeviceControlModelsTests: XCTestCase {
    private typealias M = StudioDeviceControlModels
    private let controller = UUID(), session = UUID(), selection = UUID(), safety = UUID()
    private func binding(controller: UUID? = nil, session: UUID? = nil, selection: UUID? = nil,
                         printer: String = "synthetic-printer", serial: String = String(repeating: "a", count: 64),
                         configuration: StudioControllerConfiguration? = nil) throws -> M.PrinterBinding {
        .init(configuration: try configuration ?? StudioControllerTestFixture.configuration(), controllerID: controller ?? self.controller,
              sessionID: session ?? self.session, printerID: printer, serialSHA256: serial, selectionGeneration: selection ?? self.selection)
    }
    private func observation(binding: M.PrinterBinding? = nil, revision: UInt64 = 1, at: Double = 100) throws -> M.Observation {
        .init(binding: try binding ?? self.binding(), revision: revision, capturedUptime: at)
    }
    private func motion(binding: M.PrinterBinding? = nil, revision: UInt64 = 1, at: Double = 100, hardware: UInt64 = 1,
                        idle: Bool? = true, upgrading: Bool? = false, home: Int? = 7,
                        jogAvailable: Bool = true, homeAvailable: Bool = true) throws -> M.MotionSnapshot {
        .init(observation: try observation(binding: binding, revision: revision, at: at), hardwareGeneration: hardware,
              idle: idle, upgrading: upgrading, homeFlags: home, jogAvailable: jogAvailable, homeAvailable: homeAvailable)
    }
    private func drying(binding: M.PrinterBinding? = nil, kind: M.DryingKind = .ams2Pro, id: Int? = nil,
                        identity: UInt64 = 1, revision: UInt64 = 1, at: Double = 100, state: M.DryingState? = .off,
                        present: Bool? = true, remote: Bool? = true, upgrading: Bool? = false,
                        startAvailable: Bool = true, stopAvailable: Bool = true, qualified: Bool = true,
                        safety: UUID? = nil, settings: M.DryingSettings = .init(temperatureC: 65, hours: 12),
                        reported: M.DryingSettings? = .init(temperatureC: 55, hours: 8)) throws -> M.DryingSnapshot {
        .init(observation: try observation(binding: binding, revision: revision, at: at),
              unit: try .init(id: id ?? (kind == .ams2Pro ? 0 : 128), kind: kind, identityGeneration: identity),
              present: present, remoteDrying: remote, state: state, upgrading: upgrading,
              startAvailable: startAvailable, stopAvailable: stopAvailable,
              startSafetyGeneration: qualified ? safety ?? self.safety : nil,
              qualifiedStartSettings: qualified ? settings : nil, reportedSettings: reported)
    }
    private func expect(_ issue: M.Issue, file: StaticString = #filePath, line: UInt = #line, _ work: () throws -> Void) {
        XCTAssertThrowsError(try work(), file: file, line: line) { XCTAssertEqual($0 as? M.Issue, issue, file: file, line: line) }
    }

    func testJogDirectionsAndHomeUseExistingExactIntentParameters() throws {
        let snapshot = try motion()
        for axis in M.Axis.allCases {
            for amount in [-10, -1, 1, 10] {
                var editor = M.MotionEditor(binding: snapshot.observation.binding)
                try editor.select(.jog(axis: axis, millimeters: amount))
                try editor.review(latest: snapshot, readiness: .ready, now: 100)
                let review = try editor.consume(latest: snapshot, readiness: .ready, now: 100, confirmed: true)
                XCTAssertEqual(review.intent, .jog(axis: axis.rawValue, distance: amount))
                XCTAssertEqual(try review.intent.parameters(), ["axis": .string(axis.rawValue), "distance_mm": .integer(Int64(amount))])
                XCTAssertEqual(review.binding, snapshot.observation.binding)
            }
        }
        var editor = M.MotionEditor(binding: snapshot.observation.binding)
        try editor.select(.home); try editor.review(latest: snapshot, readiness: .ready, now: 100)
        let review = try editor.consume(latest: snapshot, readiness: .ready, now: 100, confirmed: true)
        XCTAssertEqual(try review.intent.parameters(), ["axes": .array([.string("x"), .string("y"), .string("z")])])
    }

    func testMotionRequiresExactHomedAxisButHomeDoesNotInventHoming() throws {
        for (axis, flags) in [(M.Axis.x, 1), (.y, 2), (.z, 4)] {
            let snapshot = try motion(home: flags)
            var editor = M.MotionEditor(binding: snapshot.observation.binding)
            try editor.select(.jog(axis: axis, millimeters: 1))
            try editor.review(latest: snapshot, readiness: .ready, now: 100)
        }
        let unqualifiedFlags: [Int?] = [nil, 0, 1, 8, -1]
        for flags in unqualifiedFlags {
            let snapshot = try motion(home: flags)
            var editor = M.MotionEditor(binding: snapshot.observation.binding)
            try editor.select(.jog(axis: .z, millimeters: 1))
            expect(.homingRequired) { try editor.review(latest: snapshot, readiness: .ready, now: 100) }
        }
        let snapshot = try motion(home: nil)
        var editor = M.MotionEditor(binding: snapshot.observation.binding)
        try editor.select(.home); try editor.review(latest: snapshot, readiness: .ready, now: 100)
        expect(.confirmationRequired) { _ = try editor.consume(latest: snapshot, readiness: .ready, now: 100, confirmed: false) }
        XCTAssertEqual(editor.phase, .reviewing)
    }

    func testRawHomeFlagsNormalizeOnlyFreshProjectorIntegerValuesWithoutLegacyZeroFallback() {
        XCTAssertEqual(M.MotionSnapshot.normalizedHomeFlags(.integer(0x200007)), 7)
        XCTAssertEqual(M.MotionSnapshot.normalizedHomeFlags(.integer(0x200004)), 4)
        XCTAssertEqual(M.MotionSnapshot.normalizedHomeFlags(.integer(0x200000)), 0)
        let invalid: [StudioControllerValue?] = [nil, .integer(0), .integer(-1), .integer(Int64(UInt32.max) + 1),
                                               .string("0x200007"), .number(7), .bool(true), .null]
        for value in invalid {
            XCTAssertNil(M.MotionSnapshot.normalizedHomeFlags(value))
        }
    }

    func testReviewIdentityIsStableAcrossCopiesAndConsumptionButNewForExplicitReview() throws {
        let snapshot = try motion()
        var editor = M.MotionEditor(binding: snapshot.observation.binding)
        try editor.select(.home); try editor.review(latest: snapshot, readiness: .ready, now: 100)
        let first = try XCTUnwrap(editor.review)
        let copied = first
        let consumed = try editor.consume(latest: snapshot, readiness: .ready, now: 100, confirmed: true)
        XCTAssertEqual(first.reviewID, copied.reviewID)
        XCTAssertEqual(first.reviewID, consumed.reviewID)
        var next = M.MotionEditor(binding: snapshot.observation.binding)
        try next.select(.home); try next.review(latest: snapshot, readiness: .ready, now: 100)
        let nextID = try XCTUnwrap(next.review).reviewID
        XCTAssertNotEqual(nextID, first.reviewID)
        try next.edit(); try next.review(latest: snapshot, readiness: .ready, now: 100)
        XCTAssertNotEqual(try XCTUnwrap(next.review).reviewID, nextID)

        let drying = try drying()
        var dryer = M.DryingEditor(snapshot: drying, initialDraft: try XCTUnwrap(drying.qualifiedStartSettings))
        try dryer.review(start: true, latest: drying, readiness: .ready, now: 100)
        let dryingID = try XCTUnwrap(dryer.review).reviewID
        let consumedDrying = try dryer.consume(latest: drying, readiness: .ready, now: 100,
                                              confirmed: true, allPhysicalContentsReviewed: true)
        XCTAssertEqual(consumedDrying.reviewID, dryingID)
    }

    func testMotionDoesNotAssumeIdleUpgradeOrAvailableCapability() throws {
        for (snapshot, issue) in [(try motion(idle: nil), M.Issue.missingEvidence),
                                  (try motion(upgrading: nil), .missingEvidence), (try motion(idle: false), .notIdle),
                                  (try motion(upgrading: true), .upgrading), (try motion(homeAvailable: false), .unavailable)] {
            var editor = M.MotionEditor(binding: snapshot.observation.binding); try editor.select(.home)
            expect(issue) { try editor.review(latest: snapshot, readiness: .ready, now: 100) }
        }
        var editor = M.MotionEditor(binding: try binding())
        for amount in [0, 2, -5, 100, Int.max] {
            XCTAssertThrowsError(try editor.select(.jog(axis: .x, millimeters: amount)))
            XCTAssertNil(editor.choice)
        }
    }

    func testBusyPendingAndUnknownBlockReviewAndFinalConsumption() throws {
        let snapshot = try motion()
        for (readiness, issue) in [(M.Readiness.busy, M.Issue.busy), (.unresolvedRequest, .unresolvedRequest), (.unavailable, .unavailable)] {
            var editor = M.MotionEditor(binding: snapshot.observation.binding); try editor.select(.home)
            expect(issue) { try editor.review(latest: snapshot, readiness: readiness, now: 100) }
            try editor.review(latest: snapshot, readiness: .ready, now: 100)
            expect(issue) { _ = try editor.consume(latest: snapshot, readiness: readiness, now: 100, confirmed: true) }
            XCTAssertEqual(editor.phase, .reviewing)
        }
    }

    func testConsumptionIsSynchronousAndDismissCannotRearmAnAction() throws {
        let snapshot = try motion()
        var editor = M.MotionEditor(binding: snapshot.observation.binding); try editor.select(.home)
        try editor.review(latest: snapshot, readiness: .ready, now: 100)
        _ = try editor.consume(latest: snapshot, readiness: .ready, now: 100, confirmed: true)
        editor.dismiss()
        XCTAssertEqual(editor.phase, .consumed)
        expect(.invalidState) { _ = try editor.consume(latest: snapshot, readiness: .ready, now: 100, confirmed: true) }
        expect(.invalidState) { try editor.edit() }
        expect(.invalidState) { try editor.select(.jog(axis: .x, millimeters: 1)) }
    }

    func testChangedConfigurationControllerSessionPrinterSerialAndSelectionCannotRetargetReview() throws {
        let initial = try motion()
        let alternate = try StudioControllerConfiguration(address: "https://different.invalid:8443", certificate: StudioControllerTestFixture.certificate,
            fingerprint: StudioControllerConfiguration.sha256(StudioControllerTestFixture.certificate))
        let replacements = try [binding(controller: UUID()), binding(session: UUID()), binding(selection: UUID()),
                                binding(printer: "other-printer"), binding(serial: String(repeating: "b", count: 64)), binding(configuration: alternate)]
        for binding in replacements {
            var editor = M.MotionEditor(binding: initial.observation.binding); try editor.select(.home)
            try editor.review(latest: initial, readiness: .ready, now: 100)
            let changed = try motion(binding: binding)
            expect(.changedContext) { _ = try editor.consume(latest: changed, readiness: .ready, now: 100, confirmed: true) }
        }
    }

    func testStaleFutureNonfiniteAndRegressedReportsCannotAuthorizeDraft() throws {
        for (at, now) in [(100.0, 115.01), (101, 100), (.nan, 100), (100, .infinity), (-1, 0)] {
            let snapshot = try motion(at: at)
            var editor = M.MotionEditor(binding: snapshot.observation.binding); try editor.select(.home)
            expect(.staleObservation) { try editor.review(latest: snapshot, readiness: .ready, now: now) }
        }
        let first = try motion(revision: 5, at: 100)
        var editor = M.MotionEditor(binding: first.observation.binding); try editor.select(.home)
        try editor.review(latest: first, readiness: .ready, now: 100)
        for changed in [try motion(revision: 4), try motion(revision: 6, at: 99), try motion(revision: 6, hardware: 2)] {
            expect(.changedContext) { _ = try editor.consume(latest: changed, readiness: .ready, now: 101, confirmed: true) }
        }
        let freshSameContext = try motion(revision: 6, at: 101)
        _ = try editor.consume(latest: freshSameContext, readiness: .ready, now: 101, confirmed: true)
    }

    func testMotionCancelAndExplicitEditDoNotChangeReportedState() throws {
        let snapshot = try motion()
        var editor = M.MotionEditor(binding: snapshot.observation.binding); try editor.select(.home)
        try editor.review(latest: snapshot, readiness: .ready, now: 100)
        expect(.invalidState) { try editor.select(.jog(axis: .y, millimeters: -1)) }
        try editor.edit(); try editor.select(.jog(axis: .y, millimeters: -1))
        XCTAssertNil(editor.review); XCTAssertEqual(editor.phase, .editing)
        editor.dismiss(); XCTAssertEqual(editor.phase, .dismissed); XCTAssertNil(editor.choice)
        XCTAssertEqual(snapshot.homeFlags, 7); XCTAssertEqual(snapshot.idle, true)
    }

    func testNewReportsCannotExtendFrozenReviewOrReauthorizeCopiedReviewAfterPruning() throws {
        let original = try motion(at: 100)
        var editor = M.MotionEditor(binding: original.observation.binding)
        try editor.select(.home); try editor.review(latest: original, readiness: .ready, now: 100)
        let motionReview = try XCTUnwrap(editor.review)
        let withinLifetime = try motion(revision: 2, at: 115)
        XCTAssertNoThrow(try motionReview.validate(latest: withinLifetime, readiness: .ready, now: 115))
        _ = try editor.consume(latest: withinLifetime, readiness: .ready, now: 115, confirmed: true)
        for now in [115.01, 161.0] {
            let latest = try motion(revision: 3, at: now)
            expect(.staleObservation) { try motionReview.validate(latest: latest, readiness: .ready, now: now) }
        }

        let originalDrying = try drying(at: 100)
        var dryer = M.DryingEditor(snapshot: originalDrying, initialDraft: try XCTUnwrap(originalDrying.qualifiedStartSettings))
        try dryer.review(start: true, latest: originalDrying, readiness: .ready, now: 100)
        let dryingReview = try XCTUnwrap(dryer.review)
        let freshDrying = try drying(revision: 2, at: 115)
        XCTAssertNoThrow(try dryingReview.validate(latest: freshDrying, readiness: .ready, now: 115))
        _ = try dryer.consume(latest: freshDrying, readiness: .ready, now: 115,
                              confirmed: true, allPhysicalContentsReviewed: true)
        for now in [115.01, 161.0] {
            let latest = try drying(revision: 3, at: now)
            expect(.staleObservation) { try dryingReview.validate(latest: latest, readiness: .ready, now: now) }
        }
    }

    func testProAndHTRespectVerifiedTemperatureAndIntegerHourRanges() throws {
        for (kind, temperatures) in [(M.DryingKind.ams2Pro, [45, 65]), (.amsHT, [45, 85])] {
            for temperature in temperatures {
                for hours in [1, 24] {
                    let settings = M.DryingSettings(temperatureC: temperature, hours: hours)
                    let snapshot = try drying(kind: kind, settings: settings)
                    var editor = M.DryingEditor(snapshot: snapshot, initialDraft: settings)
                    try editor.review(start: true, latest: snapshot, readiness: .ready, now: 100)
                    let review = try editor.consume(latest: snapshot, readiness: .ready, now: 100, confirmed: true, allPhysicalContentsReviewed: true)
                    XCTAssertEqual(review.intent, .dryStart(amsID: String(snapshot.unit.id), temperature: temperature, minutes: hours * 60))
                }
            }
        }
        for (kind, temperature, hours) in [(M.DryingKind.ams2Pro, 44, 1), (.ams2Pro, 66, 1), (.amsHT, 44, 1), (.amsHT, 86, 1), (.amsHT, 65, 0), (.amsHT, 65, 25)] {
            expect(.invalidEdit) { try M.DryingSettings(temperatureC: temperature, hours: hours).validate(for: kind) }
        }
    }

    func testInvalidTextEditsAndCancelPreserveDraftAndReportedValues() throws {
        let snapshot = try drying(), initial = M.DryingSettings(temperatureC: 65, hours: 12)
        var editor = M.DryingEditor(snapshot: snapshot, initialDraft: initial)
        for (temperature, hours) in [("65.5", "12"), ("65", "1.5"), ("", "12"), ("-65", "12"), ("65", "25"), (" 65", "12"), ("NaN", "1"), ("65", "999999999999")] {
            expect(.invalidEdit) { try editor.edit(temperature: temperature, hours: hours) }
            XCTAssertEqual(editor.draft, initial)
        }
        try editor.edit(temperature: "45", hours: "1")
        XCTAssertEqual(editor.reportedSettings, snapshot.reportedSettings)
        editor.dismiss()
        XCTAssertEqual(editor.draft, initial); XCTAssertEqual(editor.reportedSettings, snapshot.reportedSettings)
        XCTAssertEqual(editor.phase, .dismissed); XCTAssertNil(editor.review)
    }

    func testAMSTypeAndProtocolUnitIDCannotBeGuessedOrAliased() throws {
        for (kind, ids) in [(M.DryingKind.ams2Pro, [0, 3]), (.amsHT, [128, 152])] {
            for id in ids { XCTAssertEqual(try M.DryingUnit(id: id, kind: kind, identityGeneration: 1).id, id) }
        }
        for (kind, id) in [(M.DryingKind.ams2Pro, -1), (.ams2Pro, 4), (.ams2Pro, 128), (.amsHT, 0), (.amsHT, 127), (.amsHT, 153)] {
            expect(.invalidBinding) { _ = try M.DryingUnit(id: id, kind: kind, identityGeneration: 1) }
        }
        func unit(id: String?, type: Int?, present: Bool?) -> StudioPrinterAMS {
            .init(id: id, typeCode: type, boundExtruderID: nil, rawInfo: nil, temperature: nil, humidityPercent: nil,
                  humidityLevel: nil, remainingDryMinutes: nil, dryingState: nil, trays: [], traysReported: false, isPresent: present)
        }
        XCTAssertEqual(try M.DryingUnit(reported: unit(id: "128", type: 4, present: true), identityGeneration: 4).kind, .amsHT)
        for reported in [unit(id: "0", type: nil, present: true), unit(id: "0", type: 1, present: true),
                         unit(id: "0", type: 3, present: nil), unit(id: "0", type: 3, present: false), unit(id: "00", type: 3, present: true)] {
            expect(.missingEvidence) { _ = try M.DryingUnit(reported: reported, identityGeneration: 1) }
        }
    }

    func testDryingStartNeedsExactSettingQualificationAndPhysicalContentsReview() throws {
        let snapshot = try drying(), settings = M.DryingSettings(temperatureC: 65, hours: 12)
        var editor = M.DryingEditor(snapshot: snapshot, initialDraft: settings)
        expect(.missingEvidence) { try editor.review(start: true, latest: drying(qualified: false), readiness: .ready, now: 100) }
        try editor.edit(temperature: "60", hours: "12")
        expect(.missingEvidence) { try editor.review(start: true, latest: snapshot, readiness: .ready, now: 100) }
        let qualified = try drying(settings: .init(temperatureC: 60, hours: 12))
        try editor.review(start: true, latest: qualified, readiness: .ready, now: 100)
        expect(.contentsReviewRequired) { _ = try editor.consume(latest: qualified, readiness: .ready, now: 100, confirmed: true, allPhysicalContentsReviewed: false) }
        expect(.confirmationRequired) { _ = try editor.consume(latest: qualified, readiness: .ready, now: 100, confirmed: false, allPhysicalContentsReviewed: true) }
        _ = try editor.consume(latest: qualified, readiness: .ready, now: 100, confirmed: true, allPhysicalContentsReviewed: true)
    }

    func testDryingReviewRetiresForReusedUnitIDChangedMaterialContextOrState() throws {
        let initial = try drying(), settings = M.DryingSettings(temperatureC: 65, hours: 12)
        for latest in [try drying(identity: 2), try drying(id: 1), try drying(safety: UUID()),
                       try drying(state: .cooling), try drying(binding: binding(session: UUID())),
                       try drying(settings: .init(temperatureC: 55, hours: 8))] {
            var editor = M.DryingEditor(snapshot: initial, initialDraft: settings)
            try editor.review(start: true, latest: initial, readiness: .ready, now: 100)
            expect(.changedContext) { _ = try editor.consume(latest: latest, readiness: .ready, now: 100, confirmed: true, allPhysicalContentsReviewed: true) }
            XCTAssertEqual(editor.review?.intent, .dryStart(amsID: "0", temperature: 65, minutes: 720))
        }
    }

    func testDryingStopIsUnitSpecificAndDoesNotRequireStartMaterialEvidence() throws {
        for state in [M.DryingState.drying, .error, .heaterOutOfControl] {
            let snapshot = try drying(kind: .amsHT, state: state, qualified: false, reported: nil)
            var editor = M.DryingEditor(snapshot: snapshot, initialDraft: .init(temperatureC: 0, hours: 0))
            try editor.review(start: false, latest: snapshot, readiness: .ready, now: 100)
            let review = try editor.consume(latest: snapshot, readiness: .ready, now: 100, confirmed: true, allPhysicalContentsReviewed: false)
            XCTAssertEqual(review.intent, .dryStop(amsID: "128"))
            XCTAssertEqual(try review.intent.parameters(), ["ams_id": .string("128")])
            editor.dismiss(); XCTAssertEqual(editor.phase, .consumed)
            expect(.invalidState) { _ = try editor.consume(latest: snapshot, readiness: .ready, now: 100, confirmed: true, allPhysicalContentsReviewed: false) }
        }
    }

    func testDryingUnknownUnsupportedUpgradeAndIneligibleStateStayUnavailable() throws {
        for (snapshot, issue) in [(try drying(state: nil), M.Issue.missingEvidence), (try drying(remote: nil), .missingEvidence),
                                  (try drying(present: false), .unavailable), (try drying(upgrading: true), .upgrading),
                                  (try drying(startAvailable: false), .unavailable), (try drying(state: .drying), .invalidState),
                                  (try drying(state: .checking), .invalidState)] {
            var editor = M.DryingEditor(snapshot: snapshot, initialDraft: .init(temperatureC: 65, hours: 12))
            expect(issue) { try editor.review(start: true, latest: snapshot, readiness: .ready, now: 100) }
        }
        for state in [M.DryingState.off, .checking, .cooling, .stopping, .factoryTesting] {
            let snapshot = try drying(state: state)
            var editor = M.DryingEditor(snapshot: snapshot, initialDraft: .init(temperatureC: 65, hours: 12))
            expect(.invalidState) { try editor.review(start: false, latest: snapshot, readiness: .ready, now: 100) }
        }
    }

    func testDryingPendingAndUnknownPreventRepeatWithoutASeparateLedger() throws {
        let snapshot = try drying(), settings = M.DryingSettings(temperatureC: 65, hours: 12)
        var editor = M.DryingEditor(snapshot: snapshot, initialDraft: settings)
        try editor.review(start: true, latest: snapshot, readiness: .ready, now: 100)
        expect(.busy) { _ = try editor.consume(latest: snapshot, readiness: .busy, now: 100, confirmed: true, allPhysicalContentsReviewed: true) }
        expect(.unresolvedRequest) { _ = try editor.consume(latest: snapshot, readiness: .unresolvedRequest, now: 100, confirmed: true, allPhysicalContentsReviewed: true) }
        expect(.staleObservation) { _ = try editor.consume(latest: snapshot, readiness: .ready, now: 116, confirmed: true, allPhysicalContentsReviewed: true) }
        XCTAssertEqual(editor.phase, .reviewing); XCTAssertEqual(editor.draft, settings)
        try editor.edit(); XCTAssertNil(editor.review)
        editor.dismiss(); XCTAssertEqual(editor.phase, .dismissed)
    }
}
