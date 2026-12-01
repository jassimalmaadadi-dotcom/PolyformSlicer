import XCTest
@testable import Studio

/// Typed metadata and receipt checks only; no real controller, LAN transport,
/// credentials, UI input or physical motion is involved.
final class StudioControllerMotionStatusTests: XCTestCase {
    private typealias M = StudioDeviceControlModels
    private let controller = UUID(), session = UUID(), selection = UUID()
    private let adapterSession = UUID(), provider = UUID(), snapshotID = UUID()
    private let base = Date(timeIntervalSince1970: 1_792_144_800)
    private func binding(controller: UUID? = nil, session: UUID? = nil, selection: UUID? = nil,
                         printer: String = "synthetic-printer", serial: String = String(repeating: "a", count: 64),
                         configuration: StudioControllerConfiguration? = nil) throws -> M.PrinterBinding {
        .init(configuration: try configuration ?? StudioControllerTestFixture.configuration(), controllerID: controller ?? self.controller,
              sessionID: session ?? self.session, printerID: printer, serialSHA256: serial, selectionGeneration: selection ?? self.selection)
    }
    private func fields() -> [String: Any] {
        let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ["schema_version": 1, "printer_id": "synthetic-printer", "serial_sha256": String(repeating: "a", count: 64),
                "adapter_session_id": adapterSession.uuidString, "provider_id": provider.uuidString,
                "selection_generation": 7, "hardware_generation": 8, "revision": 9, "snapshot_id": snapshotID.uuidString,
                "observed_at": format.string(from: base), "home_flags": 7, "idle": true, "upgrading": false,
                "actions": Dictionary(uniqueKeysWithValues: StudioControllerMotionStatus.actionKeys.map { ($0, true) })]
    }
    private func decode(_ values: [String: Any]? = nil) throws -> StudioControllerMotionStatus {
        try StudioControllerCoding.decoder().decode(StudioControllerMotionStatus.self, from: JSONSerialization.data(withJSONObject: values ?? fields()))
    }
    private func receipt(_ status: StudioControllerMotionStatus? = nil, at: Double = 0, uptime: Double = 100) throws -> StudioControllerMotionStatus.Receipt {
        try XCTUnwrap((try status ?? decode()).receipt(binding: binding(), receivedAt: base.addingTimeInterval(at), receivedUptime: uptime))
    }
    private func project(_ receipt: StudioControllerMotionStatus.Receipt, at: Double = 0, uptime: Double = 100,
                         capabilities: [String: Bool] = ["jog": true, "home": true]) throws -> M.MotionSnapshot {
        try XCTUnwrap(receipt.project(binding: binding(), now: base.addingTimeInterval(at), uptime: uptime, capabilities: capabilities))
    }

    func testExactWireProjectionKeepsDistinctAdapterAndControllerSessions() throws {
        let status = try decode(), projected = try project(receipt(status))
        XCTAssertTrue(status.isValid)
        XCTAssertNotEqual(status.adapter_session_id, projected.observation.binding.sessionID)
        XCTAssertEqual(projected.sourceIdentity, .init(adapterSessionID: adapterSession, providerID: provider, selectionGeneration: 7))
        XCTAssertEqual(projected.hardwareGeneration, 8); XCTAssertEqual(projected.observation.revision, 9)
        XCTAssertEqual(projected.qualifiedJogActions, StudioControllerMotionStatus.jogActionKeys)
        XCTAssertEqual(projected.homeFlags, 7); XCTAssertTrue(projected.jogAvailable); XCTAssertTrue(projected.homeAvailable)
        XCTAssertEqual(projected.observation.capturedUptime, 100)
    }
    func testFullUInt64IdentityAndRevisionPrecisionNeverPassesThroughDouble() throws {
        var values = fields()
        values["selection_generation"] = NSNumber(value: UInt64.max)
        values["hardware_generation"] = NSNumber(value: UInt64.max - 1)
        values["revision"] = NSNumber(value: UInt64.max - 2)
        let status = try decode(values), projected = try project(receipt(status))
        XCTAssertEqual(status.selection_generation, UInt64.max)
        XCTAssertEqual(projected.sourceIdentity?.selectionGeneration, UInt64.max)
        XCTAssertEqual(projected.hardwareGeneration, UInt64.max - 1)
        XCTAssertEqual(projected.observation.revision, UInt64.max - 2)
    }
    func testUnknownOrMissingKeysMalformedTypesAndIdentitiesRejectDecoding() throws {
        var extra = fields(); extra["unexpected"] = true
        XCTAssertThrowsError(try decode(extra))
        for key in fields().keys {
            var missing = fields(); missing.removeValue(forKey: key)
            XCTAssertThrowsError(try decode(missing), key)
        }
        let invalid: [(String, Any)] = [("schema_version", 2), ("schema_version", true), ("printer_id", ""),
            ("printer_id", " synthetic-printer"), ("printer_id", "bad\nprinter"), ("serial_sha256", String(repeating: "A", count: 64)),
            ("adapter_session_id", "not-a-uuid"), ("provider_id", NSNull()), ("snapshot_id", ""),
            ("selection_generation", -1), ("hardware_generation", true), ("revision", 1.5),
            ("observed_at", "not-a-date"), ("observed_at", 123), ("home_flags", 8), ("home_flags", 0x200007),
            ("home_flags", -1), ("home_flags", true), ("idle", 1), ("upgrading", "false"),
            ("actions", ["xPlus1": 1]), ("actions", ["extrude": true])]
        for (key, value) in invalid {
            var values = fields(); values[key] = value
            XCTAssertThrowsError(try decode(values), key)
        }
    }
    func testNilStateNeverBecomesAUsableSnapshotAndNilHomingOnlyPermitsHome() throws {
        for key in ["idle", "upgrading"] {
            var values = fields(); values[key] = NSNull()
            let status = try decode(values), receipt = try receipt(status)
            XCTAssertTrue(status.isValid)
            XCTAssertNil(receipt.project(binding: try binding(), now: base, uptime: 100, capabilities: ["jog": true, "home": true]))
        }
        var values = fields(); values["home_flags"] = NSNull()
        let snapshot = try project(receipt(decode(values)))
        var editor = M.MotionEditor(binding: snapshot.observation.binding)
        try editor.select(.home); XCTAssertNoThrow(try editor.review(latest: snapshot, readiness: .ready, now: 100))
        editor = M.MotionEditor(binding: snapshot.observation.binding)
        try editor.select(.jog(axis: .x, millimeters: 1))
        XCTAssertThrowsError(try editor.review(latest: snapshot, readiness: .ready, now: 100)) {
            XCTAssertEqual($0 as? M.Issue, .homingRequired)
        }
    }
    func testReceiptRejectsWrongSerialPrinterFutureAgeAndInvalidClocks() throws {
        let status = try decode()
        for wrong in [try binding(printer: "other"), try binding(serial: String(repeating: "b", count: 64))] {
            XCTAssertNil(status.receipt(binding: wrong, receivedAt: base, receivedUptime: 100))
        }
        // Up to 2 s of iPad-behind-Mac clock skew counts as age 0; more is still a future age.
        for (age, uptime) in [(-2.001, 100.0), (15.001, 100), (5, 2), (0, -.infinity), (0, .nan)] {
            XCTAssertNil(status.receipt(binding: try binding(), receivedAt: base.addingTimeInterval(age), receivedUptime: uptime))
        }
        XCTAssertNotNil(status.receipt(binding: try binding(), receivedAt: base.addingTimeInterval(-0.5), receivedUptime: 100),
                        "A fresh snapshot from a Mac whose clock runs slightly ahead is accepted")
        XCTAssertNil(status.receipt(binding: try binding(), receivedAt: Date(timeIntervalSince1970: .nan), receivedUptime: 100))
    }
    func testOriginalSourceAgePlusLocalElapsedTimeIncludesNetworkDelay() throws {
        let receipt = try receipt(at: 12, uptime: 100)
        let projected = try project(receipt, at: 15, uptime: 103)
        XCTAssertEqual(projected.observation.capturedUptime, 88)
        XCTAssertNil(receipt.project(binding: try binding(), now: base.addingTimeInterval(15.001), uptime: 103.001,
                                     capabilities: ["jog": true, "home": true]))
        // Frozen/slow local wall time cannot hide elapsed monotonic time.
        XCTAssertNil(receipt.project(binding: try binding(), now: base.addingTimeInterval(12), uptime: 104,
                                     capabilities: ["jog": true, "home": true]))
    }
    func testRepeatedGETOrUnrelatedReportCannotRenewOriginalExpiry() throws {
        let status = try decode(), retained = try receipt(status, at: 2, uptime: 100)
        let laterGET = try receipt(status, at: 12, uptime: 110)
        let first = try project(retained, at: 12, uptime: 110)
        let repeated = try project(laterGET, at: 12, uptime: 110)
        XCTAssertEqual(first.observation.capturedUptime, 98)
        XCTAssertEqual(first.observation.capturedUptime, repeated.observation.capturedUptime)
        for receipt in [retained, laterGET] {
            XCTAssertNil(receipt.project(binding: try binding(), now: base.addingTimeInterval(16), uptime: 114,
                                         capabilities: ["jog": true, "home": true]))
        }
        // A newer receipt/revision on unrelated metadata still carries the old
        // source timestamp. It is too old to create a replacement motion lease.
        var unrelated = fields(); unrelated["revision"] = 10
        let newerEnvelope = try decode(unrelated)
        XCTAssertNil(newerEnvelope.receipt(binding: try binding(), receivedAt: base.addingTimeInterval(16), receivedUptime: 114))
    }
    func testRetainedReceiptRejectsReconnectConfigurationAndSelectionChanges() throws {
        let receipt = try receipt()
        let differentConfiguration = try StudioControllerConfiguration(address: "https://changed.invalid:8443", certificate: StudioControllerTestFixture.certificate,
            fingerprint: StudioControllerConfiguration.sha256(StudioControllerTestFixture.certificate))
        let changed = try [binding(controller: UUID()), binding(session: UUID()), binding(selection: UUID()),
                           binding(configuration: differentConfiguration)]
        for binding in changed {
            XCTAssertNil(receipt.project(binding: binding, now: base, uptime: 100, capabilities: ["jog": true, "home": true]))
        }
    }
    func testClockRollbackNonfiniteAndForwardJumpNeverExtendFreshness() throws {
        let receipt = try receipt(at: 2, uptime: 100)
        for (age, uptime) in [(1.0, 101.0), (3, 99), (3, .infinity), (1000, 101)] {
            XCTAssertNil(receipt.project(binding: try binding(), now: base.addingTimeInterval(age), uptime: uptime,
                                         capabilities: ["jog": true, "home": true]))
        }
    }
    func testClockSamplingJitterKeepsHomeReviewAndConfirmationOnSameReceipt() throws {
        let retained = try receipt(at: 2, uptime: 100)
        let displayed = try project(retained, at: 2, uptime: 100)
        let tapped = try project(retained, at: 2.002, uptime: 100.001)
        XCTAssertEqual(tapped.observation, displayed.observation)
        var interaction = StudioDeviceControlPresentation.MotionInteraction()
        try interaction.reviewHome(printerName: "Synthetic printer", displayed: displayed,
                                   latest: tapped, readiness: .ready, now: 100.001)
        XCTAssertEqual(interaction.homeEditor?.phase, .reviewing)
        XCTAssertFalse(interaction.submitting)
        let confirmed = try project(retained, at: 2.004, uptime: 100.002)
        let review = try interaction.confirmHome(latest: confirmed, readiness: .ready, now: 100.002)
        XCTAssertEqual(review.intent, .home)
        XCTAssertEqual(review.motionReview?.snapshot_id, snapshotID)
        XCTAssertTrue(interaction.submitting)
    }

    func testRepeatedJitteredProjectionKeepsExplicitJogReviewConsumable() throws {
        let retained = try receipt(at: 2, uptime: 100)
        let displayed = try project(retained, at: 2, uptime: 100)
        for (wallAge, uptime) in [(2.002, 100.001), (2.003, 100.004), (2.006, 100.005)] {
            let latest = try project(retained, at: wallAge, uptime: uptime)
            XCTAssertEqual(latest.observation, displayed.observation)
            var interaction = StudioDeviceControlPresentation.MotionInteraction()
            let review = try interaction.jog(axis: .x, millimeters: 1, displayed: displayed,
                                            latest: latest, readiness: .ready, now: uptime)
            XCTAssertEqual(review.intent, .jog(axis: "x", distance: 1))
            XCTAssertEqual(review.motionReview?.snapshot_id, snapshotID)
            XCTAssertTrue(interaction.submitting)
        }
    }

    func testImmutableAnchorPreservesOriginalWallAndMonotonicExpiry() throws {
        let retained = try receipt(at: 12, uptime: 100)
        let displayed = try project(retained, at: 14.999, uptime: 102.998)
        XCTAssertEqual(displayed.observation.capturedUptime, 88)
        XCTAssertEqual(try project(retained, at: 15, uptime: 103).observation.capturedUptime, 88)
        // A wall advance may expire the source before its monotonic deadline;
        // a frozen/slower wall clock cannot extend that monotonic deadline.
        for (wallAge, uptime) in [(15.001, 102.999), (14.999, 103.001), (12.0, 103.001)] {
            let expired = retained.project(binding: try binding(), now: base.addingTimeInterval(wallAge),
                                           uptime: uptime, capabilities: ["jog": true, "home": true])
            XCTAssertNil(expired)
            var interaction = StudioDeviceControlPresentation.MotionInteraction()
            try interaction.reviewHome(printerName: "Synthetic printer", displayed: displayed,
                                       latest: displayed, readiness: .ready, now: 102.998)
            XCTAssertThrowsError(try interaction.confirmHome(latest: expired, readiness: .ready, now: uptime)) {
                XCTAssertEqual($0 as? M.Issue, .missingEvidence)
            }
            XCTAssertFalse(interaction.submitting)
        }
    }

    func testSubsetOfQualifiedDirectionsEnablesOnlyThoseExactActions() throws {
        var values = fields(); values["actions"] = ["xPlus1": true, "xMinus10": true, "zPlus10": false, "home": false]
        let snapshot = try project(receipt(decode(values)))
        XCTAssertEqual(snapshot.qualifiedJogActions, ["xPlus1", "xMinus10"])
        XCTAssertTrue(snapshot.jogAvailable); XCTAssertFalse(snapshot.homeAvailable)
        for axis in M.Axis.allCases {
            for amount in [-10, -1, 1, 10] {
                var editor = M.MotionEditor(binding: snapshot.observation.binding)
                try editor.select(.jog(axis: axis, millimeters: amount))
                let allowed = axis == .x && [1, -10].contains(amount)
                if allowed { XCTAssertNoThrow(try editor.review(latest: snapshot, readiness: .ready, now: 100)) }
                else { XCTAssertThrowsError(try editor.review(latest: snapshot, readiness: .ready, now: 100)) }
            }
        }
    }
    func testGlobalCapabilitiesCannotBeInferredFromKnownActionsOrModelName() throws {
        let receipt = try receipt()
        for capabilities in [[:], ["jog": false, "home": false], ["model_H2C": true]] {
            let snapshot = try project(receipt, capabilities: capabilities)
            XCTAssertFalse(snapshot.jogAvailable); XCTAssertFalse(snapshot.homeAvailable)
        }
        var values = fields(); values["actions"] = [String: Bool]()
        let snapshot = try project(self.receipt(decode(values)))
        XCTAssertFalse(snapshot.jogAvailable); XCTAssertFalse(snapshot.homeAvailable)
        XCTAssertEqual(snapshot.qualifiedJogActions, [])
    }
    func testAdapterProviderSelectionAndHardwareReplacementRetireExistingReview() throws {
        let initial = try project(receipt())
        var editor = M.MotionEditor(binding: initial.observation.binding)
        try editor.select(.jog(axis: .x, millimeters: 1)); try editor.review(latest: initial, readiness: .ready, now: 100)
        for (key, value) in [("adapter_session_id", UUID().uuidString as Any), ("provider_id", UUID().uuidString as Any),
                             ("selection_generation", 8 as Any), ("hardware_generation", 9 as Any)] {
            var fields = fields(); fields[key] = value
            let replacement = try project(receipt(decode(fields)))
            XCTAssertThrowsError(try editor.consume(latest: replacement, readiness: .ready, now: 100, confirmed: true)) {
                XCTAssertEqual($0 as? M.Issue, .changedContext)
            }
        }
    }
    func testRevokedDirectionCannotConsumeFrozenReview() throws {
        let initial = try project(receipt()); var editor = M.MotionEditor(binding: initial.observation.binding)
        try editor.select(.jog(axis: .x, millimeters: 1)); try editor.review(latest: initial, readiness: .ready, now: 100)
        var fields = fields(); fields["actions"] = ["xMinus1": true, "home": true]
        let revoked = try project(receipt(decode(fields)))
        XCTAssertThrowsError(try editor.consume(latest: revoked, readiness: .ready, now: 100, confirmed: true)) {
            XCTAssertEqual($0 as? M.Issue, .unavailable)
        }
    }
}
