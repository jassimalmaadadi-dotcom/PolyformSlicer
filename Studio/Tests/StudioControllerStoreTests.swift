import Combine
import Foundation
import PrinterFileTransfer
import XCTest
@testable import Studio

private final class OneButtonLANTransport: StudioLANTransport {
    var connections: [(String, String)] = []
    var event: (@Sendable (StudioLANEvent) -> Void)?
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        connections.append((host, serial)); self.event = event
    }
    func disconnect() {}
    func requestFullStatus() {}
}

extension StudioControllerStoreTests {
    private func motionReport(_ f: ControllerStoreFixture, blocked: Bool = true, session: UUID? = nil,
                              binding: String = String(repeating: "c", count: 64)) -> StudioControllerStatus {
        let base = f.report(), sha = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
        let review = StudioControllerMotionReview(job_id: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            kind: .home, created_at: f.clock.date.addingTimeInterval(-86400), printer_serial_sha256: sha,
            record_sha256: String(repeating: "b", count: 64), binding_sha256: binding)
        let lan = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil, blocking_state: nil,
            active: nil, printer_serial_sha256: sha,
            admission_blocker: blocked ? .init(code: "printer_action_unresolved", motion_review: review) : nil)
        var result = StudioControllerStatus(api_version: 1, controller_id: base.controller_id, session_id: session ?? base.session_id,
            worker: base.worker, capabilities: base.capabilities, printer: base.printer, lan_print: lan)
        if result.session_id == base.session_id {
            result.printer_model_subscription = base.printer_model_subscription
            result.printer_model_evidence = base.printer_model_evidence
        }
        return result
    }
    private func motionReply(_ confirmation: StudioControllerMotionAcknowledgment) -> StudioControllerMotionAcknowledgmentResponse {
        .init(resolution: .init(schema_version: 1, acknowledgment_id: confirmation.acknowledgment_id,
            job_id: confirmation.context.review.job_id, kind: confirmation.context.review.kind,
            printer_serial_sha256: confirmation.printer_serial_sha256, record_sha256: confirmation.record_sha256,
            binding_sha256: confirmation.binding_sha256, resolved_at: Date()))
    }

    func testResetWhileCompanionRequiresPreprintReviewDoesNotConfirmPlateOrSendPrint() async throws {
        let f = try ControllerStoreFixture(identity: .init(id: UUID(), createdAt: Date()))
        f.api.report = motionReport(f)
        await f.connect()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                                       makeTransport: { StudioRecoveryAdapterConnectionTests.OfflinePrinter() },
                                       setupRecovery: f.store.setupRecovery, modelHistory: f.modelHistory)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let printer = StudioLANPrinter(storageRoot: root)
        let storage = StudioStorageStore(downloadsRoot: root.appendingPathComponent("downloads"))
        StudioAutomaticConnectionRouting.installIdlePredicate(device: device, controller: f.store, lanPrinter: printer, storage: storage)
        XCTAssertTrue(f.store.status?.lan_print?.onlyNeedsPreprintReview == true)
        XCTAssertFalse(StudioSetupTransaction.isIdle(device: device, controller: f.store))
        try await StudioConnectionReset.performAfterClosingCamera(device: device, controller: f.store,
            routes: StudioRecoveryAdapterConnectionTests.Routes(), records: StudioConnectionRecoveryMemory())
        XCTAssertNil(f.store.configuration)
        XCTAssertTrue(f.api.report.lan_print?.blocks == true)
        XCTAssertTrue(f.api.motionAcknowledgments.isEmpty)
        XCTAssertTrue(f.api.submissions.isEmpty)
        XCTAssertTrue(f.api.uploads.isEmpty)
    }

    func testMotionReviewSavesOnceRefreshesOnlyAndNeverStartsOrResumesPrinting() async throws {
        let f = try ControllerStoreFixture(identity: .init(id: UUID(), createdAt: Date())); f.api.report = motionReport(f); await f.connect()
        let sha = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
        let link = StudioControllerRemotePrintLink(f.store)
        let reviewed = try XCTUnwrap(link.remoteMotionReviewForPrinter(sha))
        XCTAssertTrue(f.api.motionAcknowledgments.isEmpty, "Reading/rendering the review does not acknowledge it")
        let reads = f.api.statusCallCount
        f.api.motionAcknowledgmentHandler = { confirmation in
            f.api.report = self.motionReport(f, blocked: false)
            return self.motionReply(confirmation)
        }
        let message = await f.store.acknowledgePreviousMotion(reviewed, expectedPrinterSerialSHA256: sha)
        XCTAssertTrue(message.contains("Review saved"))
        XCTAssertTrue(f.store.transportIsFresh)
        XCTAssertTrue(link.remotePrintReadiness.isReady)
        XCTAssertEqual(f.api.statusCallCount, reads + 1)
        XCTAssertEqual(f.api.motionAcknowledgments.count, 1)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        _ = await f.store.acknowledgePreviousMotion(reviewed, expectedPrinterSerialSHA256: sha)
        XCTAssertEqual(f.api.motionAcknowledgments.count, 1, "A stale presentation cannot submit again")
    }

    func testMotionReviewRefusesStaleConnectionWrongPrinterChangedSessionAndChangedRecordBeforePOST() async throws {
        for mode in ["stale", "printer", "session", "binding"] {
            let f = try ControllerStoreFixture(identity: .init(id: UUID(), createdAt: Date())); f.api.report = motionReport(f); await f.connect()
            let sha = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
            let reviewed = try XCTUnwrap(StudioControllerRemotePrintLink(f.store).remoteMotionReviewForPrinter(sha))
            if mode == "stale" { f.clock.uptime += 16 }
            if mode == "session" { f.api.report = motionReport(f, session: UUID()); await f.store.refresh() }
            if mode == "binding" { f.api.report = motionReport(f, binding: String(repeating: "d", count: 64)); await f.store.refresh() }
            _ = await f.store.acknowledgePreviousMotion(reviewed, expectedPrinterSerialSHA256: mode == "printer" ? String(repeating: "d", count: 64) : sha)
            XCTAssertTrue(f.api.motionAcknowledgments.isEmpty, mode)
            XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        }
    }

    func testLostMotionReviewReplyRefreshesStatusWithoutRetryingOrStartingAPrint() async throws {
        for saved in [true, false] {
            let f = try ControllerStoreFixture(identity: .init(id: UUID(), createdAt: Date())); f.api.report = motionReport(f); await f.connect()
            let sha = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
            let link = StudioControllerRemotePrintLink(f.store)
            let reviewed = try XCTUnwrap(link.remoteMotionReviewForPrinter(sha)), reads = f.api.statusCallCount
            f.api.motionAcknowledgmentHandler = { _ in
                f.api.report = self.motionReport(f, blocked: !saved)
                throw URLError(.networkConnectionLost)
            }
            _ = await f.store.acknowledgePreviousMotion(reviewed, expectedPrinterSerialSHA256: sha)
            XCTAssertEqual(f.api.motionAcknowledgments.count, 1)
            XCTAssertEqual(f.api.statusCallCount, reads + 1)
            XCTAssertEqual(link.remotePrintReadiness.isReady, saved)
            await f.store.refresh()
            XCTAssertEqual(f.api.motionAcknowledgments.count, 1, "Further refreshes only read status")
            XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        }
    }

    func testMotionReviewWithUnreadableFollowUpStatusKeepsAdmissionBlocked() async throws {
        let f = try ControllerStoreFixture(identity: .init(id: UUID(), createdAt: Date())); f.api.report = motionReport(f); await f.connect()
        let sha = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
        let link = StudioControllerRemotePrintLink(f.store)
        let reviewed = try XCTUnwrap(link.remoteMotionReviewForPrinter(sha))
        f.api.motionAcknowledgmentHandler = { confirmation in
            f.api.statusHandler = { throw URLError(.timedOut) }
            return self.motionReply(confirmation)
        }
        _ = await f.store.acknowledgePreviousMotion(reviewed, expectedPrinterSerialSHA256: sha)
        XCTAssertFalse(f.store.transportIsFresh)
        XCTAssertFalse(link.remotePrintReadiness.isReady)
        XCTAssertTrue(f.store.status?.lan_print?.blocks == true)
        XCTAssertEqual(f.api.motionAcknowledgments.count, 1)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
    }

    func testLateAsyncTransportFactoryIsRetiredAfterBackgroundWithoutRequests() async throws {
        let f = try ControllerStoreFixture()
        var resume: CheckedContinuation<Void, Never>?
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in
                await withCheckedContinuation { resume = $0 }
                return f.api
            })
        let task = Task { await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false) }
        for _ in 0..<100 where resume == nil { await Task.yield() }
        guard let continuation = resume else { task.cancel(); XCTFail("Factory did not start"); return }
        store.enteredBackground(); continuation.resume(); await task.value
        XCTAssertEqual(f.api.invalidationCount, 1)
        XCTAssertEqual(f.api.healthCallCount, 0)
        XCTAssertEqual(f.api.statusCallCount, 0)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testReviewSerialMustMatchAuthenticatedMonitorEvenWhenPrinterAliasAndSessionMatch() async throws {
        for serial in ["SYNTHETIC12345", "OTHER-SERIAL"] {
            let f=try ControllerStoreFixture(); f.store.bindPrinterMonitoring(serial:"SYNTHETIC12345"); await f.connect()
            f.api.reviewCreateHandler = { intent in
                var fields=controllerReviewFields(intent:intent,at:f.clock.date)
                guard case .object(var target)? = fields["target"] else { throw StudioControllerError.invalidResponse }
                target["serial"] = .string(serial); fields["target"] = .object(target)
                return try StudioControllerPrintReview(fields:fields)
            }
            await f.store.createPrintReview(artifact:.init(artifact_id:UUID(),sha256:String(repeating:"b",count:64),byte_count:400),
                plateIndex:1,projectRevision:7,currentRevision:{7})
            XCTAssertEqual(f.api.reviewCreates.count,1)
            XCTAssertEqual(f.store.printReview?.review != nil,serial == "SYNTHETIC12345")
            XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
            XCTAssertFalse(f.store.canSend(.print))
        }
    }
    func testTransportRemainsConnectedWhenWorkerOrPrinterChecksExpireWithoutEnablingCommands() async throws {
        let f = try ControllerStoreFixture(); f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345"); await f.connect()
        XCTAssertTrue(f.store.transportIsFresh); XCTAssertTrue(f.store.statusIsFresh)
        XCTAssertEqual(f.store.printerIdentityMatchesMonitoring, true)
        f.api.report = f.report(printer: false, age: 40, connected: false); await f.store.refresh()
        XCTAssertTrue(f.store.transportIsFresh); XCTAssertFalse(f.store.statusIsFresh)
        XCTAssertEqual(f.store.printerIdentityMatchesMonitoring, true)
        XCTAssertFalse(f.store.canSend(.preparePrint)); XCTAssertFalse(f.store.canSend(.home))
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        f.clock.uptime += 16
        XCTAssertFalse(f.store.transportIsFresh)
    }
    func testSelectedPrinterSerialProofMustMatchMonitorNotItsFriendlyNameOrAlias() async throws {
        let f = try ControllerStoreFixture(); f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345"); await f.connect()
        f.api.report = f.report(serial: "OTHER-SERIAL"); await f.store.refresh()
        XCTAssertTrue(f.store.transportIsFresh); XCTAssertFalse(f.store.statusIsFresh)
        XCTAssertEqual(f.store.printerIdentityMatchesMonitoring, false)
        XCTAssertFalse(f.store.canSend(.preparePrint)); XCTAssertFalse(f.store.canSend(.print))
        f.api.report = f.report(printer: false); await f.store.refresh()
        XCTAssertEqual(f.store.printerIdentityMatchesMonitoring, false)
        f.api.report = f.report(); await f.store.refresh()
        XCTAssertTrue(f.store.statusIsFresh); XCTAssertEqual(f.store.printerIdentityMatchesMonitoring, true)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testMissingMalformedAndRetiredSelectionProofNeverQualifyBoundMonitor() async throws {
        let f = try ControllerStoreFixture(); f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        f.api.report = f.report(serial: nil); await f.connect()
        XCTAssertTrue(f.store.transportIsFresh); XCTAssertFalse(f.store.statusIsFresh)
        XCTAssertNil(f.store.printerIdentityMatchesMonitoring)
        f.api.report = f.report(identitySource: "printer-name-match"); await f.store.refresh()
        XCTAssertFalse(f.store.statusIsFresh); XCTAssertNil(f.store.printerIdentityMatchesMonitoring)
        f.api.report = f.report(); await f.store.refresh(); XCTAssertTrue(f.store.statusIsFresh)
        f.api.report = f.report(session: UUID(), printer: false); await f.store.refresh()
        XCTAssertFalse(f.store.transportIsFresh); XCTAssertFalse(f.store.statusIsFresh)
        f.store.enteredBackground(); XCTAssertNil(f.store.observedPrinterSerialSHA256)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testChangingMonitorSelectionBlocksOldControllerProofAndReconnectDoesNotSend() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        f.store.bindPrinterMonitoring(serial: "OTHER-SERIAL")
        XCTAssertFalse(f.store.statusIsFresh)
        let (device, transport, _) = try oneButtonDevice()
        let outcome = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store)
        // The coordinator uses the exact retained endpoint, restoring its
        // identity binding rather than treating an alias as the endpoint.
        XCTAssertEqual(outcome, .started); XCTAssertEqual(transport.connections.count, 1)
        XCTAssertTrue(f.store.statusIsFresh); XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testOneButtonMismatchDoesNotReconnectOrIssueCommandsToAnotherPrinter() async throws {
        let f = try ControllerStoreFixture(); f.api.report = f.report(serial: "OTHER-SERIAL"); await f.connect()
        let (device, transport, _) = try oneButtonDevice()
        let outcome = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store)
        XCTAssertEqual(outcome, .needsAttention); XCTAssertTrue(transport.connections.isEmpty)
        let view = StudioPrinterConnectionAction.presentation(device: device, controller: f.store)
        XCTAssertTrue(view.mismatched); XCTAssertFalse(view.connected)
        // Yellow: the Connection page says the Mac is set up for a different printer.
        XCTAssertEqual(view.summary, "Needs attention"); XCTAssertEqual(view.level, .attention)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
    }
    private func oneButtonDevice() throws -> (StudioDeviceStore, OneButtonLANTransport, StudioPrinterMemoryCredentials) {
        let credentials = StudioPrinterMemoryCredentials(), endpoint = StudioPrinterMemoryEndpoint()
        try credentials.save("synthetic-code", serial: "SYNTHETIC12345")
        try endpoint.save(.init(name: "Synthetic H2C", host: "192.168.1.10", serial: "SYNTHETIC12345"))
        let transport = OneButtonLANTransport()
        return (StudioDeviceStore(credentials: credentials, endpoints: endpoint, makeTransport: { transport }, modelHistory: .fixture(session: UUID())), transport, credentials)
    }
    func testUsagePairCommitAndRacingReconnectHaveOneOutcomeEach() throws {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        var events: [StudioUsageSharing.Event] = []
        let record: StudioUsageSharing.ActivityRecorder = { event, startedAt in
            XCTAssertEqual(startedAt, start)
            events.append(event)
        }
        let pairing = StudioPairingUsage(startedAt: start, record: record)
        pairing.finish(true)
        pairing.finish(false) // Lost acknowledgement after committing the setup.
        StudioPairingUsage(startedAt: start, record: record).finish(false)
        XCTAssertEqual(events, [.pairAttempt, .pairSuccess, .pairAttempt, .pairFailure])
        events = []
        let reconnect = try XCTUnwrap(StudioReconnectUsage(printer: true, companion: true, startedAt: start, record: record))
        reconnect.finish(.companion, fresh: false)
        reconnect.finish(.companion, fresh: false)
        XCTAssertEqual(events, [.reconnectAttempt])
        reconnect.finish(.printer, fresh: true)
        reconnect.finish(.printer, fresh: true)
        XCTAssertEqual(events, [.reconnectAttempt, .reconnectSuccess])
        XCTAssertNil(StudioReconnectUsage(printer: true, companion: true, record: nil))
        XCTAssertNil(StudioReconnectUsage(printer: false, companion: false, record: record))
    }

    func testUsageReconnectNeedsFreshPrinterAndExcludesAutomaticRetries() async throws {
        let f = try ControllerStoreFixture()
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        f.store.disconnect()
        f.api.report = f.report(printer: false)
        let (device, transport, _) = try oneButtonDevice()
        var usage: [StudioUsageSharing.Event] = []
        let record: StudioUsageSharing.ActivityRecorder = { event, _ in usage.append(event) }
        _ = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store, recordUsage: record)
        XCTAssertTrue(f.store.transportIsFresh)
        XCTAssertFalse(f.store.statusIsFresh)
        XCTAssertEqual(usage, [.reconnectAttempt])
        let emit = try XCTUnwrap(transport.event)
        emit(.subscribed)
        emit(.interrupted("Fixture connection lost"))
        for _ in 0..<3 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
        XCTAssertEqual(usage, [.reconnectAttempt, .reconnectFailure])
        device.disconnect()
        f.store.disconnect()
        XCTAssertTrue(device.reconnectSavedConnection(recordUsage: nil))
        emit(.failed("Retired fixture callback"))
        let automatic = try XCTUnwrap(transport.event)
        automatic(.failed("Synthetic automatic attempt"))
        for _ in 0..<3 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
        XCTAssertEqual(usage, [.reconnectAttempt, .reconnectFailure])
        XCTAssertTrue(f.api.submissions.isEmpty)
        XCTAssertTrue(f.api.uploads.isEmpty)
    }

    func testOneButtonRestoresBothSavedTransportsAndRepeatedPressDoesNotDuplicateThem() async throws {
        let f = try ControllerStoreFixture()
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        f.store.disconnect()
        let (device, transport, credentials) = try oneButtonDevice()
        var usage: [StudioUsageSharing.Event] = []
        let record: StudioUsageSharing.ActivityRecorder = { event, _ in usage.append(event) }
        let first = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store, recordUsage: record)
        XCTAssertEqual(first, .started); XCTAssertEqual(transport.connections.count, 1)
        XCTAssertEqual(transport.connections.first?.0, "192.168.1.10")
        XCTAssertEqual(transport.connections.first?.1, "SYNTHETIC12345")
        XCTAssertEqual(f.store.phase, .connected); XCTAssertTrue(f.store.statusIsFresh)
        XCTAssertEqual(f.persistence.state.pairedPrinterID, "printer-a")
        XCTAssertEqual(f.persistence.state.reconnectAutomatically, true)
        XCTAssertEqual(try credentials.read(serial: "SYNTHETIC12345"), "synthetic-code")
        let reads = f.api.healthCallCount
        let second = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store, recordUsage: record)
        XCTAssertEqual(usage, [.reconnectAttempt, .reconnectSuccess])
        XCTAssertEqual(second, .started); XCTAssertEqual(transport.connections.count, 1)
        XCTAssertEqual(f.api.healthCallCount, reads)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertTrue(f.api.authorizationRequests.isEmpty)
    }
    func testOneButtonRejectsChangedPairedPrinterInsteadOfAdoptingIt() async throws {
        let f = try ControllerStoreFixture()
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        f.store.disconnect(); f.api.report = f.report(printerID: "other-printer")
        let (device, _, _) = try oneButtonDevice()
        let result = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store)
        XCTAssertEqual(result, .needsAttention); XCTAssertEqual(f.store.phase, .unavailable)
        XCTAssertEqual(f.persistence.state.pairedPrinterID, "printer-a"); XCTAssertEqual(f.store.connectionRecovery, .needsAttention)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
    }
    func testOneButtonRetainsExistingUncertainOperationAndNeverReconcilesOrResubmitsIt() async throws {
        let f = try ControllerStoreFixture()
        f.enableKnownModelReports(); await f.warmKnownModelHistory()
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        f.api.submitError = URLError(.networkConnectionLost); await f.store.send(.home)
        let prior = try XCTUnwrap(f.store.attempt?.request)
        f.store.disconnect()
        let (device, _, _) = try oneButtonDevice()
        let result = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store)
        XCTAssertEqual(result, .started); XCTAssertEqual(f.store.attempt?.request, prior)
        XCTAssertEqual(f.api.submissions, [prior]); XCTAssertTrue(f.api.jobReads.isEmpty)
        XCTAssertFalse(f.store.canBeginPreparation); XCTAssertFalse(f.store.canSend(.home))
    }
    func testUnifiedDisconnectStopsBothIntentsAndPreservesUncertainHistory() async throws {
        let f = try ControllerStoreFixture()
        f.enableKnownModelReports(); await f.warmKnownModelHistory()
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        f.api.submitError = URLError(.networkConnectionLost); await f.store.send(.home)
        let prior = try XCTUnwrap(f.store.attempt?.request)
        let credentials = StudioPrinterMemoryCredentials(), endpoints = StudioPrinterMemoryEndpoint()
        let selected = StudioPrinterEndpoint(name: "Synthetic H2C", host: "192.168.1.10", serial: "SYNTHETIC12345")
        try credentials.save("synthetic-code", serial: selected.serial)
        try endpoints.saveSetup(selected, reconnect: true)
        let transport = OneButtonLANTransport()
        let device = StudioDeviceStore(credentials: credentials, endpoints: endpoints, makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        XCTAssertTrue(device.reconnectSavedConnection())
        XCTAssertTrue(StudioPrinterConnectionAction.hasConnection(device: device, controller: f.store))
        StudioPrinterConnectionAction.disconnect(device: device, controller: f.store)
        XCTAssertFalse(StudioPrinterConnectionAction.hasConnection(device: device, controller: f.store))
        XCTAssertEqual(device.phase, .disconnected); XCTAssertEqual(f.store.phase, .disconnected)
        XCTAssertEqual(try endpoints.automaticReconnectPreference(serial: selected.serial), false)
        XCTAssertEqual(f.persistence.state.reconnectAutomatically, false)
        XCTAssertEqual(f.store.attempt?.request, prior); XCTAssertEqual(f.persistence.state.attempt?.request, prior)
        XCTAssertEqual(f.persistence.state.pairedControllerID, f.api.controllerID)
        XCTAssertEqual(f.persistence.state.pairedPrinterID, "printer-a")
        XCTAssertEqual(try credentials.read(serial: selected.serial), "synthetic-code")
        XCTAssertFalse(f.credentials.values.isEmpty)
        let reads = f.api.healthCallCount, connections = transport.connections.count
        let restoredDevice = StudioDeviceStore(credentials: credentials, endpoints: endpoints, makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        let restoredController = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in XCTFail("Disconnect must survive cold launch"); return f.api })
        restoredDevice.enteredForeground(); await restoredController.maintainConnection()
        XCTAssertNil(restoredController.connectionObservationID)
        XCTAssertEqual(restoredController.attempt?.request, prior)
        XCTAssertEqual(transport.connections.count, connections); XCTAssertEqual(f.api.healthCallCount, reads)
        XCTAssertEqual(f.api.submissions, [prior]); XCTAssertTrue(f.api.uploads.isEmpty)
    }

    func testUnifiedDisconnectIsAvailableWithOnlyMacSession() async throws {
        let f = try ControllerStoreFixture()
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), modelHistory: .fixture(session: UUID()))
        XCTAssertFalse(device.hasSession)
        XCTAssertTrue(StudioPrinterConnectionAction.hasConnection(device: device, controller: f.store), "Device menu must offer Disconnect for a Mac-only connection")
        StudioPrinterConnectionAction.disconnect(device: device, controller: f.store)
        XCTAssertFalse(StudioPrinterConnectionAction.hasConnection(device: device, controller: f.store))
        XCTAssertFalse(StudioPrinterConnectionAction.presentation(device: device, controller: f.store).connected)
        XCTAssertEqual(f.persistence.state.reconnectAutomatically, false)
        XCTAssertNotNil(f.persistence.state.configuration); XCTAssertFalse(f.credentials.values.isEmpty)
    }

    func testRealTransportLossReconnectsReadOnlyDespiteUnresolvedHistoryAndBusyRouteFence() async throws {
        let f = try ControllerStoreFixture()
        f.enableKnownModelReports(); await f.warmKnownModelHistory()
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        f.api.submitError = URLError(.networkConnectionLost); await f.store.send(.home)
        let prior = try XCTUnwrap(f.store.attempt?.request)
        f.api.statusHandler = { throw URLError(.networkConnectionLost) }
        await f.store.refresh()
        XCTAssertEqual(f.store.phase, .unavailable)
        f.api.statusHandler = nil
        let (device, transport, _) = try oneButtonDevice()
        device.automaticRouteChangeAllowed = { false }; f.store.automaticRouteChangeAllowed = { false }
        let before = f.api.healthCallCount
        let result = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store)
        XCTAssertEqual(result, .started); XCTAssertTrue(f.store.transportIsFresh)
        XCTAssertEqual(f.api.healthCallCount, before + 1); XCTAssertEqual(transport.connections.count, 1)
        XCTAssertEqual(f.store.attempt?.request, prior); XCTAssertEqual(f.api.submissions, [prior])
        XCTAssertTrue(f.api.jobReads.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertTrue(f.api.authorizationRequests.isEmpty)
        StudioPrinterConnectionAction.disconnect(device: device, controller: f.store)
    }

    func testManualMacEditorKeepsPendingDeviceReplyAndStagedTokenUntilIdleRetry() async throws {
        let f = try ControllerStoreFixture()
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        let transport = ManualMacFenceTransport()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                                       makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        XCTAssertTrue(device.connect(name: "Synthetic", host: "192.168.1.10", serial: "SYNTHETIC12345", accessCode: "synthetic-code", remember: false))
        transport.event?(.subscribed)
        transport.event?(.message(Data("{\"print\":{\"command\":\"push_status\",\"msg\":0,\"printer_type\":\"O1C2\",\"gcode_state\":\"IDLE\"}}".utf8)))
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        let query = Task {
            let response = try await device.sendPrinterCommand(["command": "get_auto_nozzle_mapping"], timeout: 5)
            return response["result"] as? String
        }
        for _ in 0..<1000 where transport.commands.isEmpty { await Task.yield() }
        let sent = try XCTUnwrap(transport.commands.first)
        f.store.automaticRouteChangeAllowed = { device.canYieldAutomaticRoute }
        let reads = f.api.healthCallCount, invalidations = f.api.invalidationCount
        let denied = await f.store.connectEditedConfiguration(f.configuration, token: "synthetic-staged-retry-token", remember: true)
        XCTAssertFalse(denied, "The UI must retain its staged token even though the older same-Mac session is connected")
        XCTAssertEqual(f.store.phase, .connected); XCTAssertEqual(f.api.healthCallCount, reads)
        XCTAssertEqual(f.api.invalidationCount, invalidations); XCTAssertEqual(transport.disconnects, 0)
        XCTAssertEqual(try f.credentials.read(account: f.configuration.credentialAccount), "synthetic-controller-token")
        XCTAssertEqual(f.store.message, StudioSetupError.busy.localizedDescription)
        let envelope = try XCTUnwrap(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
        let request = try XCTUnwrap(envelope["print"] as? [String: Any])
        transport.event?(.message(try JSONSerialization.data(withJSONObject: ["print": ["command": "get_auto_nozzle_mapping",
            "sequence_id": request["sequence_id"]!, "result": "success", "mapping": [16]]])))
        let reply = try await query.value
        XCTAssertEqual(reply, "success"); XCTAssertEqual(transport.commands.count, 1)
        let accepted = await f.store.connectEditedConfiguration(f.configuration, token: "synthetic-staged-retry-token", remember: true)
        XCTAssertTrue(accepted); XCTAssertEqual(f.api.healthCallCount, reads + 1)
        XCTAssertEqual(try f.credentials.read(account: f.configuration.credentialAccount), "synthetic-staged-retry-token")
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        device.disconnect(); f.store.disconnect()
    }

    func testManualMacEditorRequiresExplicitGlobalIdleAndLocalClientIdle() async throws {
        let f = try ControllerStoreFixture()
        let absentGate = await f.store.connectEditedConfiguration(f.configuration, token: "synthetic-staged-token", remember: true)
        XCTAssertFalse(absentGate); XCTAssertEqual(f.api.healthCallCount, 0)
        f.store.automaticRouteChangeAllowed = { true }
        let first = await f.store.connectEditedConfiguration(f.configuration, token: "synthetic-staged-token", remember: true)
        XCTAssertTrue(first)
        let reads = f.api.healthCallCount, invalidations = f.api.invalidationCount
        f.api.hasActiveRequests = true
        let active = await f.store.connectEditedConfiguration(f.configuration, token: "synthetic-retry-token", remember: true)
        XCTAssertFalse(active); XCTAssertEqual(f.api.healthCallCount, reads); XCTAssertEqual(f.api.invalidationCount, invalidations)
        f.api.hasActiveRequests = false
        let retry = await f.store.connectEditedConfiguration(f.configuration, token: "synthetic-retry-token", remember: true)
        XCTAssertTrue(retry); XCTAssertEqual(f.api.healthCallCount, reads + 1)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        f.store.disconnect()
    }

    func testRetiredManualMacEditCannotClaimNewerSameMacConnectionSuccess() async throws {
        let f = try ControllerStoreFixture()
        f.store.automaticRouteChangeAllowed = { true }
        var first = true
        var release: CheckedContinuation<StudioControllerHealth, Never>?
        f.api.healthHandler = {
            if first {
                first = false
                return await withCheckedContinuation { release = $0 }
            }
            return .init(api_version: 1, controller_id: f.api.controllerID, ok: true)
        }
        let retired = Task { await f.store.connectEditedConfiguration(f.configuration, token: "synthetic-retired-edit-token", remember: true) }
        for _ in 0..<1000 where release == nil { await Task.yield() }
        let reply = try XCTUnwrap(release)
        f.store.disconnect()
        let newer = await f.store.connectEditedConfiguration(f.configuration, token: "synthetic-newer-edit-token", remember: true)
        XCTAssertTrue(newer); XCTAssertTrue(f.store.transportIsFresh)
        reply.resume(returning: .init(api_version: 1, controller_id: f.api.controllerID, ok: true)); release = nil
        let retiredResult = await retired.value
        XCTAssertFalse(retiredResult, "A retired editor must not clear its staged token using a newer same-Mac success")
        XCTAssertTrue(f.store.transportIsFresh)
        XCTAssertEqual(try f.credentials.read(account: f.configuration.credentialAccount), "synthetic-newer-edit-token")
        XCTAssertEqual(f.api.healthCallCount, 2); XCTAssertEqual(f.api.statusCallCount, 1)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        f.api.healthHandler = nil; f.store.disconnect()
    }

    func testRouteSummaryUsesActualMonitoringTransportWithoutChangingConnectionState() {
        typealias A = StudioPrinterConnectionAction
        var state = A.State(devicePhase: .connected, monitoringFresh: true, macTransportFresh: true)
        XCTAssertNil(A.presentation(state).detail)
        state.monitoringRoute = .home
        XCTAssertEqual(A.presentation(state).detail, .direct)
        state.macStatusFresh = true
        XCTAssertEqual(A.presentation(state).detail, .direct)
        state.pairAgain = true
        XCTAssertEqual(A.presentation(state).level, .attention)
        XCTAssertEqual(A.presentation(state).detail, .direct)
        state.monitoringRoute = .macRelay
        XCTAssertNil(A.presentation(state).detail)
        state.pairAgain = false
        for route in [StudioActiveRoute.macDirect, .macRelay] {
            state.monitoringRoute = route
            XCTAssertEqual(A.presentation(state).detail, .companion)
        }
        state.monitoringFresh = false
        state.monitoringRoute = .home
        XCTAssertEqual(A.presentation(state).detail, .companion)
        state.macStatusFresh = false
        XCTAssertFalse(A.presentation(state).connected)
        XCTAssertEqual(A.presentation(state).level, .connecting)
        XCTAssertEqual(A.presentation(state).detail, .companionOnly)
        state.devicePhase = .awaitingStatus
        XCTAssertEqual(A.presentation(state).detail, .companionOnly)
        state.devicePhase = .disconnected
        XCTAssertFalse(A.presentation(state).connected)
        XCTAssertEqual(A.presentation(state).summary, "Not connected")
        XCTAssertEqual(A.presentation(state).detail?.explanation, "Companion is reachable. Waiting for a printer report.")
        state.macStatusFresh = true
        state.devicePhase = .disconnected
        XCTAssertEqual(A.presentation(state).detail, .companion)
        state.devicePhase = .failed
        XCTAssertEqual(A.presentation(state).level, .attention)
        XCTAssertEqual(A.presentation(state).detail, .companion)
        state.mismatched = true
        XCTAssertEqual(A.presentation(state).summary, "Needs attention")
        XCTAssertEqual(A.presentation(state).level, .attention)
        XCTAssertFalse(A.presentation(state).connected)
        XCTAssertNil(A.presentation(state).detail)
    }

    /// Owner, 12 Nov 2026: green and "Connected", red and "Not connected" for whatever reason,
    /// yellow when something is iffy. Nothing about how or where.
    func testLevelIsGreenRedOrYellow() {
        typealias A = StudioPrinterConnectionAction
        XCTAssertEqual(A.presentation(A.State(devicePhase: .connected, monitoringFresh: true)).level, .connected)
        for phase in [StudioDeviceStore.Phase.disconnected, .failed, .suspended] {
            XCTAssertEqual(A.presentation(A.State(devicePhase: phase)).level, .disconnected, "\(phase)")
        }
        for phase in [StudioDeviceStore.Phase.connecting, .authenticating, .awaitingStatus, .reconnecting, .stale] {
            let shown = A.presentation(A.State(devicePhase: phase))
            XCTAssertEqual(shown.level, .connecting, "\(phase)"); XCTAssertEqual(shown.summary, "Connecting…")
        }
        // Through the Mac while the iPad's own line is simply not up: connected, no commentary.
        XCTAssertEqual(A.presentation(A.State(devicePhase: .disconnected, macTransportFresh: true, macStatusFresh: true)).level, .connected)
        // Through the Mac after the iPad's own line gave up: yellow, and the page says why.
        let iffy = A.presentation(A.State(devicePhase: .failed, macTransportFresh: true, macStatusFresh: true))
        XCTAssertEqual(iffy.level, .attention); XCTAssertEqual(iffy.summary, "Needs attention")
        // Retrying wins over yellow: it is being fixed without the owner.
        XCTAssertEqual(A.presentation(A.State(devicePhase: .failed, macTransportFresh: true, macStatusFresh: true,
                                              macReconnecting: true)).level, .connecting)
    }

    func testSummaryIsConnectedConnectingOrNotConnected() {
        typealias A = StudioPrinterConnectionAction
        var state = A.State(devicePhase: .disconnected, macTransportFresh: true, macStatusFresh: true, macConfigured: true)
        XCTAssertEqual(A.presentation(state).summary, "Connected")
        state.macTransportFresh = false; state.macStatusFresh = false
        XCTAssertEqual(A.presentation(state).summary, "Not connected")
        // No report for a while is not a clean yes, whatever the Mac says: yellow until reports resume.
        XCTAssertEqual(A.presentation(A.State(devicePhase: .stale, macTransportFresh: true, macConfigured: true)).summary, "Connecting…")
        state.macReconnecting = true
        XCTAssertEqual(A.presentation(state).summary, "Connecting…")
        XCTAssertTrue(A.presentation(state).recovering)
        XCTAssertFalse(A.presentation(state).connected)
        state = A.State(macTransportFresh: true)
        XCTAssertEqual(A.presentation(state).summary, "Not connected")
        XCTAssertFalse(A.presentation(state).connected)
        state.macStatusFresh = true
        XCTAssertEqual(A.presentation(state).summary, "Connected")
        XCTAssertTrue(A.presentation(state).connected)
    }

    func testOneButtonControllerOnlyPairingConnectsWithoutLANSetupOrCommands() async throws {
        let f = try ControllerStoreFixture()
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        f.store.disconnect()
        let empty = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), modelHistory: .fixture(session: UUID()))
        let outcome = await StudioPrinterConnectionAction.reconnect(device: empty, controller: f.store)
        XCTAssertEqual(outcome, .started);XCTAssertTrue(f.store.statusIsFresh)
        let presentation = StudioPrinterConnectionAction.presentation(device: empty, controller: f.store)
        XCTAssertTrue(presentation.connected);XCTAssertEqual(presentation.summary,"Connected")
        XCTAssertNil(empty.endpoint);XCTAssertTrue(f.api.submissions.isEmpty);XCTAssertTrue(f.api.uploads.isEmpty)
    }
    func testOneButtonMissingPairingHasSpecificSetupOutcomeWithoutCreatingClientOrLANTransport() async throws {
        let f = try ControllerStoreFixture()
        let empty = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), modelHistory: .fixture(session: UUID()))
        let result = await StudioPrinterConnectionAction.reconnect(device: empty, controller: f.store)
        XCTAssertEqual(result, .needsPrinterSetup); XCTAssertEqual(f.api.healthCallCount, 0)
    }
    /// Without a Mac pairing, Connect printer reconnects the saved home-network
    /// printer with its saved access code; it never asks for Mac pairing.
    func testOneButtonWithoutMacReconnectsSavedHomeNetworkPrinter() async throws {
        let f = try ControllerStoreFixture()
        let (device, transport, _) = try oneButtonDevice()
        XCTAssertTrue(device.savedAccessCodeAvailable)
        let outcome = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store)
        XCTAssertEqual(outcome, .started)
        XCTAssertEqual(transport.connections.count, 1)
        XCTAssertEqual(transport.connections.first?.0, "192.168.1.10")
        XCTAssertEqual(transport.connections.first?.1, "SYNTHETIC12345")
        XCTAssertNil(f.store.configuration); XCTAssertEqual(f.api.healthCallCount, 0)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
    }
    /// A saved printer without a saved access code opens the home-network form.
    func testOneButtonWithoutMacOrSavedCodeAsksForHomeNetworkDetails() async throws {
        let f = try ControllerStoreFixture()
        let endpoint = StudioPrinterMemoryEndpoint()
        try endpoint.save(.init(name: "Synthetic H2C", host: "192.168.1.10", serial: "SYNTHETIC12345"))
        let transport = OneButtonLANTransport()
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoint, makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        XCTAssertNotNil(device.endpoint); XCTAssertFalse(device.savedAccessCodeAvailable)
        let outcome = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store)
        XCTAssertEqual(outcome, .needsPrinterSetup)
        XCTAssertTrue(transport.connections.isEmpty); XCTAssertEqual(f.api.healthCallCount, 0)
    }
    /// A live home-network session reads as Connected without any Mac pairing.
    func testHomeNetworkConnectionWithoutMacReadsConnected() async throws {
        let f = try ControllerStoreFixture()
        let (device, transport, _) = try oneButtonDevice()
        var usage: [StudioUsageSharing.Event] = []
        let outcome = await StudioPrinterConnectionAction.reconnect(device: device, controller: f.store,
                                                                     recordUsage: { event, _ in usage.append(event) })
        XCTAssertEqual(outcome, .started)
        let before = StudioPrinterConnectionAction.presentation(device: device, controller: f.store)
        XCTAssertFalse(before.connected)
        let emit = try XCTUnwrap(transport.event)
        emit(.subscribed)
        XCTAssertEqual(usage, [.reconnectAttempt])
        emit(.message(Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","mc_percent":0,"bed_temper":25}}"#.utf8)))
        for _ in 0..<3 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
        XCTAssertEqual(device.phase, .connected)
        XCTAssertEqual(usage, [.reconnectAttempt, .reconnectSuccess])
        let view = StudioPrinterConnectionAction.presentation(device: device, controller: f.store)
        XCTAssertTrue(view.connected); XCTAssertFalse(view.mismatched)
        XCTAssertEqual(view.summary, "Connected")
        XCTAssertFalse(view.summary.contains("setup"))
        // An optional Mac route can have stale worker checks while the local
        // printer is reporting normally. The main connection stays Connected.
        f.api.report = f.report(age: 90)
        await f.connect()
        XCTAssertTrue(f.store.transportIsFresh)
        XCTAssertFalse(f.store.statusIsFresh)
        XCTAssertEqual(StudioPrinterConnectionAction.presentation(device: device, controller: f.store).summary, "Connected")
        device.disconnect()
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
}


@MainActor final class StudioControllerStoreTests: XCTestCase {
    func testMissingPrinterConnectKeepsClientAndRecoversExactDurableJob() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitError = URLError(.networkConnectionLost); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.report = f.report(printer: false)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        XCTAssertEqual(restored.phase, .connected); XCTAssertEqual(restored.configuration, f.configuration)
        XCTAssertNil(restored.status?.printer); XCTAssertEqual(restored.attempt?.request, request)
        XCTAssertEqual(restored.message, StudioControllerError.unresolvedAttempt.localizedDescription)
        f.api.lookupJob = f.api.job(request, state: .succeeded)
        await restored.reconcile()
        XCTAssertEqual(f.api.jobReads, [request.id]); XCTAssertNil(restored.attempt)
        XCTAssertNil(f.persistence.state.attempt); XCTAssertEqual(restored.lastJob?.id, request.id)
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        XCTAssertEqual(restored.phase, .connected); XCTAssertNil(restored.status?.printer)
        XCTAssertEqual(restored.message, "Connected. Updating…")
        for kind in StudioControllerCommand.allCases { XCTAssertFalse(restored.canSend(kind)) }
        XCTAssertEqual(f.api.submissions, [request]); XCTAssertTrue(f.api.uploads.isEmpty)
    }
    func testMissingPrinterUnresolvedMessageWinsRefreshAndReconnect() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.report = f.report(printer: false); await f.store.refresh()
        XCTAssertEqual(f.store.message, StudioControllerError.unresolvedAttempt.localizedDescription)
        XCTAssertEqual(f.store.attempt?.request, request); XCTAssertNotNil(f.store.jobObservationID)
        await f.connect()
        XCTAssertEqual(f.store.message, StudioControllerError.unresolvedAttempt.localizedDescription)
        f.api.report = f.report(session: UUID(), printer: false); await f.store.refresh()
        XCTAssertEqual(f.store.message, StudioControllerError.unresolvedAttempt.localizedDescription)
        XCTAssertEqual(f.store.attempt?.request, request); XCTAssertEqual(f.persistence.state.attempt?.request, request)
        XCTAssertEqual(f.api.submissions, [request]); XCTAssertTrue(f.api.jobReads.isEmpty)
        for kind in StudioControllerCommand.allCases { XCTAssertFalse(f.store.canSend(kind)) }
    }
    func testMissingPrinterSameSessionRefreshShowsGuidanceAndPreservesReplacementGuard() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        f.api.report = f.report(printer: false); await f.store.refresh()
        XCTAssertEqual(f.store.phase, .connected); XCTAssertNil(f.store.status?.printer)
        XCTAssertEqual(f.store.message, "Connected. Updating…")
        XCTAssertFalse(f.store.statusIsFresh)
        for kind in StudioControllerCommand.allCases { XCTAssertFalse(f.store.canSend(kind)) }
        f.api.report = f.report(session: UUID(), printer: false); await f.store.refresh()
        XCTAssertEqual(f.store.message, "The connection to your computer or the selected printer changed. Reconnect before sending commands.")
        f.api.report = f.report(printerID: "replacement"); await f.store.refresh()
        XCTAssertEqual(f.store.message, "The connection to your computer or the selected printer changed. Reconnect before sending commands.")
        XCTAssertFalse(f.store.canSend(.home)); XCTAssertFalse(f.store.canSend(.print))
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertTrue(f.api.inspections.isEmpty)
    }
    func testMissingPrinterCompletedPreparationRetainsReviewAdvice() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitHandler = { f.api.job($0, state: .succeeded) }
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 2, currentRevision: { 7 })
        let preparation = try XCTUnwrap(f.api.submissions.first)
        f.api.report = f.report(printer: false); await f.store.refresh()
        XCTAssertEqual(f.store.message, "Fresh printer observation is unavailable. Reviewing the completed preparation can request a new observation.")
        XCTAssertTrue(f.store.canReviewPreparedPrint(package: package, plateIndex: 2, currentRevision: 7))
        XCTAssertFalse(f.store.canSend(.print)); XCTAssertNil(f.store.attempt)
        f.api.report = f.report(session: UUID(), printer: false); await f.store.refresh()
        XCTAssertEqual(f.store.message, "The connection to your computer or the selected printer changed. Reconnect before sending commands.")
        await f.store.reviewPreparedPrint(package: package, plateIndex: 2, currentRevision: { 7 })
        XCTAssertTrue(f.api.reviewCreates.isEmpty)
        XCTAssertEqual(f.api.submissions, [preparation]); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertTrue(f.api.inspections.isEmpty)
    }

    func testForegroundJobObserverFollowsOneUUIDToSuccessWithoutResubmitting() async throws {
        var delays: [TimeInterval] = []
        let f = try ControllerStoreFixture(jobPollSleep: { delays.append($0) })
        f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        let identity = try XCTUnwrap(f.store.jobObservationID)
        f.api.lookupHandler = { _ in
            f.api.job(request, state: f.api.jobReads.count == 1 ? .running : .succeeded)
        }
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.jobReads, [request.id, request.id])
        XCTAssertEqual(delays, [1, 2]); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertNil(f.store.attempt); XCTAssertNil(f.store.jobObservationID)
        XCTAssertEqual(f.store.lastJob?.state, .succeeded); XCTAssertFalse(f.store.isBusy)
        XCTAssertNotEqual(f.store.jobObservationID, identity)
    }
    func testForegroundJobObserverKeepsLostPOSTAnd404Unresolved() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in })
        f.enableKnownModelReports(); await f.connect(); f.api.submitError = URLError(.networkConnectionLost)
        await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupError = StudioControllerError.notFound
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.jobReads, [request.id]); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertEqual(f.store.attempt?.request, request); XCTAssertNil(f.store.lastJob)
        XCTAssertNotNil(f.persistence.state.attempt); XCTAssertFalse(f.store.canSend(.home))
        XCTAssertTrue(f.store.message?.contains("outcome is unknown") == true)
    }
    func testForegroundJobObserverRetriesOnlyReadsAfterTransientFailure() async throws {
        var delays: [TimeInterval] = []
        let f = try ControllerStoreFixture(jobPollSleep: { delays.append($0) })
        f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupHandler = { _ in
            if f.api.jobReads.count < 3 { throw URLError(.timedOut) }
            return f.api.job(request, state: .succeeded)
        }
        await f.store.observeExistingJob()
        XCTAssertEqual(delays, [1, 2, 3]); XCTAssertEqual(f.api.jobReads, Array(repeating: request.id, count: 3))
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertNil(f.store.attempt)
    }
    func testForegroundJobObserverStopsOnWrongReplyOrPermissionError() async throws {
        for denied in [false, true] {
            let f = try ControllerStoreFixture(jobPollSleep: { _ in })
            f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
            let request = try XCTUnwrap(f.api.submissions.first)
            if denied { f.api.lookupError = StudioControllerError.denied }
            else {
                let other = StudioControllerRequest(id: UUID(), kind: request.kind,
                    controller_id: request.controller_id, session_id: request.session_id,
                    printer_id: request.printer_id, parameters: request.parameters, artifact_id: nil)
                f.api.lookupJob = f.api.job(other, state: .succeeded)
            }
            await f.store.observeExistingJob()
            XCTAssertEqual(f.api.jobReads, [request.id]); XCTAssertEqual(f.api.submissions.count, 1)
            XCTAssertEqual(f.store.attempt?.request, request); XCTAssertEqual(f.store.lastJob?.state, .accepted)
            XCTAssertFalse(f.store.isBusy)
        }
    }
    func testForegroundJobObserverIgnoresLateReplyAfterBackground() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in })
        f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        var continuation: CheckedContinuation<StudioControllerJob, Error>?
        f.api.lookupHandler = { _ in try await withCheckedThrowingContinuation { continuation = $0 } }
        let task = Task { await f.store.observeExistingJob() }
        for _ in 0..<100 where continuation == nil { await Task.yield() }
        let pending = try XCTUnwrap(continuation)
        f.store.enteredBackground(); pending.resume(returning: f.api.job(request, state: .succeeded))
        await task.value
        XCTAssertEqual(f.store.phase, .disconnected); XCTAssertNil(f.store.jobObservationID)
        XCTAssertEqual(f.store.lastJob?.state, .accepted); XCTAssertNotNil(f.store.attempt)
        XCTAssertFalse(f.store.isBusy); XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testForegroundJobObserverCancellationAndDuplicateTaskPreserveAttempt() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in })
        f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        var continuation: CheckedContinuation<StudioControllerJob, Error>?
        f.api.lookupHandler = { _ in try await withCheckedThrowingContinuation { continuation = $0 } }
        let task = Task { await f.store.observeExistingJob() }
        for _ in 0..<100 where continuation == nil { await Task.yield() }
        let pending = try XCTUnwrap(continuation)
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.jobReads.count, 1)
        task.cancel(); pending.resume(returning: f.api.job(request, state: .succeeded)); await task.value
        XCTAssertEqual(f.store.lastJob?.state, .accepted); XCTAssertNotNil(f.store.attempt)
        XCTAssertFalse(f.store.isBusy)
        f.api.lookupHandler = nil; f.api.lookupJob = f.api.job(request, state: .succeeded)
        await f.store.reconcile()
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testForegroundJobObserverCanResumeWhileCancelledReadFinishes() async throws {
        var finishOldRead: (() async -> Void)?
        let f = try ControllerStoreFixture(jobPollSleep: { _ in await finishOldRead?() })
        f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        var continuation: CheckedContinuation<StudioControllerJob, Error>?
        f.api.lookupHandler = { _ in try await withCheckedThrowingContinuation { continuation = $0 } }
        let old = Task { await f.store.observeExistingJob() }
        for _ in 0..<100 where continuation == nil { await Task.yield() }
        let pending = try XCTUnwrap(continuation)
        f.store.suspendJobObservation(); old.cancel()
        f.api.lookupHandler = { _ in f.api.job(request, state: .succeeded) }
        finishOldRead = {
            finishOldRead = nil
            pending.resume(returning: f.api.job(request, state: .running))
            await old.value
        }
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.jobReads, [request.id, request.id])
        XCTAssertEqual(f.store.lastJob?.state, .succeeded); XCTAssertNil(f.store.attempt)
        XCTAssertFalse(f.store.isBusy); XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testForegroundJobObserverStopsAtBoundAndLeavesManualCheckAvailable() async throws {
        var delays: [TimeInterval] = []
        let f = try ControllerStoreFixture(jobPollSleep: { delays.append($0) })
        f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(request, state: .running)
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.jobReads.count, 18); XCTAssertEqual(delays.reduce(0, +), 81)
        XCTAssertNotNil(f.store.attempt); XCTAssertFalse(f.store.isBusy)
        XCTAssertTrue(f.store.message?.contains("Check existing job") == true)
        f.api.lookupJob = f.api.job(request, state: .succeeded); await f.store.reconcile()
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testForegroundJobObserverHonorsElapsedBudgetBeforeNextGET() async throws {
        var advance: (() -> Void)?
        let f = try ControllerStoreFixture(jobPollSleep: { _ in advance?() })
        advance = { f.clock.uptime += 91 }
        f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        await f.store.observeExistingJob()
        XCTAssertTrue(f.api.jobReads.isEmpty); XCTAssertNotNil(f.store.attempt)
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertFalse(f.store.isBusy)
    }
    func testForegroundJobObserverStopsOnUncertaintyWithoutClearingFence() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in })
        f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(request, state: .uncertain)
        await f.store.observeExistingJob(); await f.store.observeExistingJob()
        XCTAssertEqual(f.api.jobReads, [request.id]); XCTAssertNil(f.store.jobObservationID)
        XCTAssertNotNil(f.store.attempt); XCTAssertFalse(f.store.canSend(.home))
        XCTAssertEqual(f.api.submissions.count, 1)
    }

    func testLoadingSavedConfigurationDoesNotConnect() throws {
        let f = try ControllerStoreFixture(connect: false)
        f.persistence.state.configuration = f.configuration
        var created = 0
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence, makeClient: { _, _ in created += 1; return f.api })
        XCTAssertEqual(store.phase, .disconnected); XCTAssertEqual(created, 0)
        XCTAssertFalse(store.canSend(.home)); XCTAssertEqual(store.configuration, f.configuration)
    }
    func testUnreadableLedgerCannotBeOverwrittenByReconnect() async throws {
        let f = try ControllerStoreFixture()
        f.persistence.state.configuration = f.configuration
        f.persistence.failReads = true
        var factories = 0
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence, makeClient: { _, _ in factories += 1; return f.api })
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        XCTAssertEqual(factories, 0)
        XCTAssertEqual(f.persistence.saveCalls, 0)
        XCTAssertEqual(f.persistence.state.configuration, f.configuration)
        XCTAssertFalse(store.canSend(.home))
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testLockedKeychainDoesNotMisclassifyReadableLedgerAsBroken() async throws {
        let f = try ControllerStoreFixture()
        f.persistence.state.configuration = f.configuration
        let store = StudioControllerStore(credentials: ControllerLockedCredentials(), persistence: f.persistence, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertFalse(store.savedTokenAvailable)
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        XCTAssertEqual(store.phase, .connected)
        XCTAssertTrue(store.canSend(.home))
    }

    func testAllFalseCapabilitiesAndMissingPrinterNeverEnableActions() async throws {
        let f = try ControllerStoreFixture(); f.api.report = f.report(capabilities: [:], printer: false)
        await f.connect()
        XCTAssertEqual(f.store.phase, .connected)
        for kind in StudioControllerCommand.allCases { XCTAssertFalse(f.store.canSend(kind)) }
        await f.store.send(.home); XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testIdleCloudFreshWorkerAndExplicitCapabilityAreAllRequired() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        XCTAssertTrue(f.store.canSend(.home))
        for report in [f.report(state: "printing"), f.report(cloud: false), f.report(cloud: nil), f.report(age: 16), f.report(observedOffset: -31), f.report(observedOffset: 6)] {
            f.api.report = report; await f.store.refresh(); XCTAssertFalse(f.store.canSend(.home))
        }
        f.api.report = f.report(); await f.store.refresh(); XCTAssertTrue(f.store.canSend(.home))
        f.clock.uptime += 16; XCTAssertFalse(f.store.canSend(.home))
    }
    func testPrinterOrBootReplacementRequiresExplicitReconnect() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        f.api.report = f.report(printerID: "replacement")
        await f.store.refresh(); XCTAssertFalse(f.store.canSend(.home))
        await f.store.send(.home); XCTAssertTrue(f.api.submissions.isEmpty)
        await f.connect(); XCTAssertTrue(f.store.canSend(.home))
        f.api.report = f.report(session: UUID(), printerID: "replacement")
        await f.store.refresh(); XCTAssertFalse(f.store.canSend(.home))
    }
    func testParameterRangesAreStrictAndNoGCodePassThroughExists() throws {
        for intent in [StudioControllerIntent.jog(axis: "e", distance: 1), .jog(axis: "x", distance: 2), .dryStart(amsID: "a", temperature: 71, minutes: 120), .dryStart(amsID: "a", temperature: 40, minutes: 29), .dryStop(amsID: "../a"), .dryStop(amsID: "")] {
            XCTAssertThrowsError(try intent.parameters())
        }
        XCTAssertEqual(try StudioControllerIntent.home.parameters(), ["axes": .array([.string("x"), .string("y"), .string("z")])])
        XCTAssertNoThrow(try StudioControllerIntent.dryStart(amsID: "ams-1", temperature: 40, minutes: 1440).parameters())
    }

    private func reviewedMotion(_ f: ControllerStoreFixture) throws -> (StudioDeviceControlModels.ReviewedAction, StudioDeviceControlModels.MotionSnapshot) {
        let binding = try XCTUnwrap(f.store.captureDeviceControlBinding())
        let snapshot = StudioDeviceControlModels.MotionSnapshot(
            observation: .init(binding: binding, revision: 1, capturedUptime: f.clock.uptime),
            hardwareGeneration: 1, idle: true, upgrading: false, homeFlags: 7, jogAvailable: true, homeAvailable: true)
        var editor = StudioDeviceControlModels.MotionEditor(binding: binding)
        try editor.select(.jog(axis: .x, millimeters: 1))
        try editor.review(latest: snapshot, readiness: .ready, now: f.clock.uptime)
        return (try editor.consume(latest: snapshot, readiness: .ready, now: f.clock.uptime, confirmed: true), snapshot)
    }

    func testReviewedMotionUsesExistingDurableSubmissionAndOneUseChoice() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let (review, snapshot) = try reviewedMotion(f)
        await f.store.sendDeviceControl(review, latestMotion: { snapshot })
        XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertEqual(f.store.attempt?.request.printer_id, review.binding.printerID)
        XCTAssertEqual(f.store.attempt?.request.kind, .jog)
        await f.store.sendDeviceControl(review, latestMotion: { snapshot })
        XCTAssertEqual(f.api.submissions.count, 1)
    }

    func testReviewedMotionRejectsPrinterReplacementDuringRefresh() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        let (review, snapshot) = try reviewedMotion(f)
        f.api.report = f.report(printerID: "replacement")
        await f.store.sendDeviceControl(review, latestMotion: { snapshot })
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertNil(f.store.attempt)
    }

    func testReviewedMotionRequiresFreshControlEvidenceAgainAfterRefresh() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let (review, snapshot) = try reviewedMotion(f)
        var reads = 0
        await f.store.sendDeviceControl(review, latestMotion: {
            reads += 1
            return reads == 1 ? snapshot : nil
        })
        XCTAssertEqual(reads, 2); XCTAssertTrue(f.api.submissions.isEmpty)
        // A copied presentation review cannot become a second attempt, even
        // when the first was refused before reaching the durable ledger.
        await f.store.sendDeviceControl(review, latestMotion: { snapshot })
        XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testReviewedControlCannotBeReusedAfterTerminalResponseOrIDExpiry() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let (review, snapshot) = try reviewedMotion(f)
        f.api.submitHandler = { f.api.job($0, state: .failed) }
        await f.store.sendDeviceControl(review, latestMotion: { snapshot })
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.api.submissions.count, 1)
        await f.store.sendDeviceControl(review, latestMotion: { snapshot })
        XCTAssertEqual(f.api.submissions.count, 1, "A terminal response cannot make a consumed choice reusable")
        f.clock.uptime += 61; f.clock.date += 61
        f.api.report = f.report(); await f.store.refresh()
        let newer = StudioDeviceControlModels.MotionSnapshot(
            observation: .init(binding: review.binding, revision: 2, capturedUptime: f.clock.uptime),
            hardwareGeneration: 1, idle: true, upgrading: false, homeFlags: 7, jogAvailable: true, homeAvailable: true)
        await f.store.sendDeviceControl(review, latestMotion: { newer })
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.api.submissions.count, 1,
            "New matching telemetry cannot revive an expired review after the used-ID cache is pruned")
    }

    func testReviewedControlCancellationDuringRefreshNeverPostsOrReusesChoice() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        let (review, snapshot) = try reviewedMotion(f)
        var reply: CheckedContinuation<StudioControllerStatus, Error>?
        f.api.statusHandler = { try await withCheckedThrowingContinuation { reply = $0 } }
        let pending = Task { await f.store.sendDeviceControl(review, latestMotion: { snapshot }) }
        for _ in 0..<1000 where reply == nil { await Task.yield() }
        let held = try XCTUnwrap(reply)
        await f.store.sendDeviceControl(review, latestMotion: { snapshot })
        pending.cancel(); f.api.statusHandler = nil; held.resume(returning: f.api.report)
        await pending.value
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertNil(f.store.attempt)
        await f.store.sendDeviceControl(review, latestMotion: { snapshot })
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testStrictIntegerParametersEncodeAsJSONIntegersForServer() throws {
        let dry = try StudioControllerIntent.dryStart(amsID: "ams-1", temperature: 45, minutes: 120).parameters()
        let data = try StudioControllerCoding.encoder().encode(dry)
        XCTAssertEqual(String(data: data, encoding: .utf8), #"{"ams_id":"ams-1","duration_minutes":120,"temperature_c":45}"#)
        let printValues: [String: StudioControllerValue] = ["plate_index": .integer(1), "artifact_byte_count": .integer(1_073_741_824)]
        XCTAssertEqual(String(data: try StudioControllerCoding.encoder().encode(printValues), encoding: .utf8), #"{"artifact_byte_count":1073741824,"plate_index":1}"#)
    }

    func testAcceptedMeansNotExecutedAndBlocksAnotherCommand() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        await f.store.send(.home)
        XCTAssertEqual(f.store.lastJob?.state, .accepted); XCTAssertNotNil(f.store.attempt)
        XCTAssertFalse(f.store.canSend(.home))
        await f.store.send(.home); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertEqual(f.persistence.state.attempt?.request.id, f.api.submissions.first?.id)
        XCTAssertTrue(f.store.lastJob?.state.title.contains("not carried out") == true)
    }
    func testUnknownPOSTIsDurableAndNeverAutomaticallyRetried() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitError = URLError(.networkConnectionLost)
        await f.store.send(.home)
        XCTAssertNotNil(f.store.attempt); XCTAssertNil(f.store.lastJob)
        await f.store.send(.home); XCTAssertEqual(f.api.submissions.count, 1)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertNotNil(restored.attempt); XCTAssertEqual(restored.phase, .disconnected)
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        XCTAssertFalse(restored.canSend(.home)); XCTAssertEqual(f.api.submissions.count, 1)
        f.api.lookupError = StudioControllerError.notFound
        await restored.reconcile(); XCTAssertNotNil(restored.attempt); XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testExplicitRejectionClearsAttemptButUnknownResponseDoesNot() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitError = StudioControllerError.rejected
        await f.store.send(.home); XCTAssertNil(f.store.attempt)
        f.api.submitError = StudioControllerError.invalidResponse
        await f.store.send(.home); XCTAssertNotNil(f.store.attempt)
    }
    func testReconciliationRejectsWrongTargetAndRegressingState() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(request, state: .running)
        await f.store.reconcile(); XCTAssertEqual(f.store.lastJob?.state, .running)
        f.api.lookupJob = f.api.job(request, state: .accepted)
        await f.store.reconcile(); XCTAssertEqual(f.store.lastJob?.state, .running)
        f.api.lookupJob = .init(id: request.id, kind: request.kind, printer_id: "other", state: .succeeded, artifact_id: nil, parameters: request.parameters, created_at: f.clock.date, expires_at: f.clock.date.addingTimeInterval(300), result: nil, error: nil)
        await f.store.reconcile(); XCTAssertEqual(f.store.lastJob?.state, .running)
        f.api.lookupJob = f.api.job(request, state: .succeeded)
        await f.store.reconcile(); XCTAssertNil(f.store.attempt); XCTAssertEqual(f.store.lastJob?.state, .succeeded)
        XCTAssertFalse(f.store.lastJob!.state.title.contains("printed"))
    }
    func testUncertainTerminalCannotBeChangedToSuccessOrNewActuation() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(request, state: .uncertain)
        await f.store.reconcile(); XCTAssertNotNil(f.store.attempt)
        f.api.lookupJob = f.api.job(request, state: .succeeded)
        await f.store.reconcile(); XCTAssertEqual(f.store.lastJob?.state, .uncertain)
        await f.store.send(.home); XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testPersistenceFailurePreventsPOST() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.persistence.failWrites = true
        await f.store.send(.home)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertFalse(f.store.canSend(.home))
    }
    func testDisconnectDuringSubmissionKeepsDurableAttemptAndIgnoresLateReply() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        var resume: CheckedContinuation<StudioControllerJob, Error>?
        f.api.submitHandler = { _ in try await withCheckedThrowingContinuation { resume = $0 } }
        let task = Task { await f.store.send(.home) }
        for _ in 0..<100 where f.api.submissions.isEmpty { await Task.yield() }
        let request = try XCTUnwrap(f.api.submissions.first)
        f.store.disconnect()
        resume?.resume(returning: f.api.job(request, state: .succeeded)); await task.value
        XCTAssertEqual(f.store.phase, .disconnected); XCTAssertNotNil(f.store.attempt)
        XCTAssertNil(f.store.lastJob); XCTAssertNotNil(f.persistence.state.attempt)
    }
    func testVerifiedPreparationUploadsPrivateCopyAndBindsDigestThenRemovesCopy() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
        let upload = try XCTUnwrap(f.api.uploads.first), request = try XCTUnwrap(f.api.submissions.first)
        XCTAssertNotEqual(upload.file, package.url); XCTAssertFalse(FileManager.default.fileExists(atPath: upload.file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: package.url.path))
        XCTAssertEqual(request.parameters["artifact_sha256"], .string(package.archiveSHA256))
        XCTAssertEqual(request.artifact_id, upload.id)
    }
    func testChangedPackageOrRevisionAfterUploadNeverSubmits() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        var revision: UInt64 = 7
        f.api.afterUpload = { revision = 8 }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { revision })
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertTrue(f.api.submissions.isEmpty)
        f.api.afterUpload = nil
        try Data("changed".utf8).write(to: package.url)
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testPreparationWaitsForFreshObservationAfterUploadWithoutRepeatingUpload() async throws {
        var polls = 0
        let f = try ControllerStoreFixture(preparationPollSleep: { _ in polls += 1 })
        f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        f.api.afterUpload = { f.api.statusHandler = { f.report(age: polls == 0 ? 16 : 1) } }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertEqual(polls, 1); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertEqual(f.api.submissions.map(\.kind), [.preparePrint])
    }
    func testPreparationFreshnessWaitIsBoundedAndCancellationNeverSubmits() async throws {
        for cancel in [false, true] {
            var polls = 0
            var disconnect: (() -> Void)?
            let f = try ControllerStoreFixture(preparationPollSleep: { _ in polls += 1; if cancel { disconnect?() } })
            f.enableKnownModelReports(); await f.connect(); disconnect = { f.store.disconnect() }
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            f.api.afterUpload = { f.api.report = f.report(age: 16) }
            await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
            XCTAssertEqual(polls, cancel ? 1 : 5); XCTAssertEqual(f.api.uploads.count, 1)
            XCTAssertTrue(f.api.submissions.isEmpty)
        }
    }
    func testPreparationWaitsThroughMissingPrinterObservationWithoutLosingExactTarget() async throws {
        var polls = 0
        let f = try ControllerStoreFixture(preparationPollSleep: { _ in polls += 1 })
        f.enableKnownModelReports(); await f.connect()
        f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        f.api.afterUpload = {
            f.api.statusHandler = { f.report(capabilities: ["prepare_print": polls > 0], printer: polls > 0) }
        }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertEqual(polls, 1); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertEqual(f.api.submissions.map(\.kind), [.preparePrint])
        XCTAssertEqual(f.api.submissions.first?.printer_id, "printer-a")
    }
    func testMismatchedArtifactReceiptAndReplacedTargetDuringUploadBlockPOST() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        let (folder, package) = try packageFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        f.api.badArtifact = true
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertTrue(f.api.submissions.isEmpty)
        f.api.badArtifact = false; f.api.afterUpload = { f.api.report = f.report(printerID: "replaced") }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testPreparationAllowsUnknownPrinterStateAndCloudButRequiresAdvertisedFreshTarget() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); f.api.report = f.report(state: "unknown", cloud: nil)
        await f.connect()
        XCTAssertTrue(f.store.canSend(.preparePrint)); XCTAssertFalse(f.store.canSend(.print))
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertEqual(f.api.submissions.map(\.kind), [.preparePrint])
        XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertEqual(f.store.lastJob?.outcomeTitle, "Preparation accepted — package not yet opened")
        XCTAssertNotNil(f.persistence.state.attempt)
        let unavailable = try ControllerStoreFixture(); unavailable.api.report = unavailable.report(capabilities: [:])
        await unavailable.connect()
        await unavailable.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertTrue(unavailable.api.uploads.isEmpty); XCTAssertTrue(unavailable.api.submissions.isEmpty)
    }

    func testPreparationIntentRefreshesStaleOrMissingCachedTargetBeforeCapturingContext() async throws {
        for missingTarget in [false, true] {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            if missingTarget {
                f.api.report = f.report(printer: false); await f.store.refresh()
            } else { f.clock.uptime += 16 }
            XCTAssertTrue(f.store.canBeginPreparation)
            XCTAssertFalse(f.store.canSend(.preparePrint)); XCTAssertNil(f.store.capturePreparationContext())
            var resume: CheckedContinuation<StudioControllerStatus, Error>?
            f.api.statusHandler = { try await withCheckedThrowingContinuation { resume = $0 } }
            let refresh = Task { await f.store.refresh() }
            for _ in 0..<100 where resume == nil { await Task.yield() }
            XCTAssertNotNil(resume); XCTAssertTrue(f.store.isBusy)
            XCTAssertFalse(f.store.canBeginPreparation); XCTAssertNil(f.store.capturePreparationContext())
            XCTAssertTrue(f.api.uploads.isEmpty); XCTAssertTrue(f.api.submissions.isEmpty)
            f.api.report = f.report(state: "unknown", cloud: nil)
            resume?.resume(returning: f.api.report); await refresh.value; f.api.statusHandler = nil
            let context = try XCTUnwrap(f.store.capturePreparationContext())
            XCTAssertTrue(f.store.canBeginPreparation); XCTAssertFalse(f.store.canSend(.print))
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            await f.store.prepareForPrinter(package: package, plateIndex: 1, context: context, currentRevision: { 7 })
            XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions.map(\.kind), [.preparePrint])
            XCTAssertFalse(f.store.canBeginPreparation)
        }
    }

    func testNativePreparationOwnsBusySlotAcrossPackageBuilderAndPersistsOneRequest() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        var builder: CheckedContinuation<StudioPrintPackage?, Never>?
        let preparation = Task { await f.store.prepareForPrinter(plateIndex: 1, currentRevision: { 7 }) {
            await withCheckedContinuation { builder = $0 }
        } }
        for _ in 0..<1000 where builder == nil { await Task.yield() }
        let pending = try XCTUnwrap(builder); XCTAssertTrue(f.store.isBusy)
        let reads = f.api.statusCallCount
        let observer = Task { await f.store.maintainConnection() }; try await sleeper.waitForDelay(1)
        XCTAssertEqual(f.api.statusCallCount, reads)
        await f.store.send(.home); XCTAssertTrue(f.api.submissions.isEmpty)
        pending.resume(returning: package)
        let outcome = await preparation.value
        let request = try XCTUnwrap(f.api.submissions.first)
        XCTAssertEqual(outcome, .recorded(request.id)); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertEqual(f.api.submissions.map(\.kind), [.preparePrint])
        XCTAssertEqual(f.persistence.state.attempt?.request.id, request.id)
        XCTAssertFalse(f.store.isBusy); await sleeper.stop(observer)
    }

    func testNativePreparationGenerationChangeDuringBuilderNeverUploads() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = await f.store.prepareForPrinter(plateIndex: 1, currentRevision: { 7 }) {
            f.store.disconnect(); return package
        }
        guard case .notRecorded = outcome else { return XCTFail("Changed connection must reject preparation") }
        XCTAssertTrue(f.api.uploads.isEmpty); XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertFalse(f.store.isBusy)
    }

    func testNativePreparationMissingPackageAndLostReplyHaveDistinctOutcomes() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let absent = await f.store.prepareForPrinter(plateIndex: 1, currentRevision: { 7 }) { nil }
        XCTAssertEqual(absent, .packageUnavailable); XCTAssertTrue(f.api.uploads.isEmpty); XCTAssertFalse(f.store.isBusy)
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        f.api.submitError = URLError(.networkConnectionLost)
        let unknown = await f.store.prepareForPrinter(plateIndex: 1, currentRevision: { 7 }) { package }
        let request = try XCTUnwrap(f.api.submissions.first)
        XCTAssertEqual(unknown, .recorded(request.id)); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertEqual(f.persistence.state.attempt?.request.id, request.id)
        XCTAssertFalse(f.store.canBeginPreparation)
    }

    func testPreparationIntentRefreshCannotGenerateOrSubmitForUnqualifiedOrUnresolvedState() async throws {
        for unresolved in [false, true] {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            if unresolved { await f.store.send(.home) }
            let jobsBefore = f.api.submissions.count
            f.clock.uptime += 16
            XCTAssertEqual(f.store.canBeginPreparation, !unresolved)
            f.api.report = f.report(capabilities: [:], state: "unknown", cloud: nil)
            await f.store.refresh()
            XCTAssertNil(f.store.capturePreparationContext())
            XCTAssertFalse(f.store.canSend(.preparePrint)); XCTAssertFalse(f.store.canSend(.print))
            XCTAssertTrue(f.api.uploads.isEmpty); XCTAssertEqual(f.api.submissions.count, jobsBefore)
            if unresolved { XCTAssertNotNil(f.store.attempt) }
            f.store.disconnect(); XCTAssertFalse(f.store.canBeginPreparation)
        }
    }

    func testPreparationPreservesRevisionArtifactAndConnectionGenerationGuards() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        let context = try XCTUnwrap(f.store.capturePreparationContext())
        f.store.disconnect(); await f.connect()
        await f.store.prepareForPrinter(package: package, plateIndex: 1, context: context, currentRevision: { 7 })
        XCTAssertTrue(f.api.uploads.isEmpty)
        var revision: UInt64 = 7
        f.api.afterUpload = { revision = 8 }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { revision })
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertTrue(f.api.submissions.isEmpty)
        f.api.afterUpload = nil; f.api.badArtifact = true
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testLostPreparationReplyRequiresGETThenExplicitInspectAndNeverRepeatsOpen() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        f.api.submitError = URLError(.networkConnectionLost)
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first)
        XCTAssertFalse(f.store.canInspectPreparation)
        await f.store.inspectPreparation(); XCTAssertTrue(f.api.inspections.isEmpty)
        f.api.lookupJob = f.api.job(request, state: .uncertain)
        await f.store.reconcile(); XCTAssertTrue(f.store.canInspectPreparation)
        f.api.inspectionJob = f.api.job(request, state: .uncertain, errorCode: "stage_reconciliation_unverified")
        // Preview may replace Device. Inspection still binds the old printer and
        // current server session, without inventing fresh cloud/printer status.
        let newSession = UUID(); f.api.report = f.report(session: newSession, printer: false)
        await f.store.inspectPreparation()
        XCTAssertEqual(f.api.inspections.count, 1)
        XCTAssertEqual(f.api.inspections[0].id, request.id)
        XCTAssertEqual(f.api.inspections[0].printerID, request.printer_id)
        XCTAssertEqual(f.api.inspections[0].sessionID, newSession)
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertEqual(f.store.attempt?.job?.state, .uncertain)
        f.api.lookupJob = f.api.job(request, state: .succeeded, evidence: "package_opened")
        await f.store.reconcile()
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.store.lastJob?.outcomeTitle, "Package opened in Studio")
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertEqual(f.api.uploads.count, 1)
    }

    func testPreparationUncertaintySurvivesRestartAndOnlyBoundSuccessCanResolveIt() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(request, state: .uncertain)
        await f.store.reconcile()
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence, makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertEqual(restored.attempt?.job?.state, .uncertain)
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        f.api.lookupJob = f.api.job(request, state: .failed, errorCode: "stage_reconciliation_unverified")
        await restored.reconcile(); XCTAssertEqual(restored.attempt?.job?.state, .uncertain)
        f.api.lookupJob = f.api.job(request, state: .succeeded, evidence: "print_review_observed")
        await restored.reconcile()
        XCTAssertNil(restored.attempt)
        XCTAssertEqual(restored.lastJob?.outcomeTitle, "Print review observed — mapping not verified")
        XCTAssertEqual(f.api.submissions.count, 1)
    }

    func testPreparationEvidenceRequiresExactArtifactPlatePrinterAndNoSend() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first)
        let mismatches: [[String: StudioControllerValue]] = [
            ["artifact_id": .string(UUID().uuidString)], ["artifact_sha256": .string(String(repeating: "0", count: 64))],
            ["artifact_byte_count": .integer(999)], ["requested_plate_index": .integer(2)],
            ["stage_request_id": .string(UUID().uuidString)], ["printer_id": .string("other")],
            ["send_performed": .bool(true)], ["review_presented": .bool(true)], ["unexpected": .bool(false)]
        ]
        for changes in mismatches {
            f.api.lookupJob = f.api.job(request, state: .succeeded, evidence: "package_opened", detailsChanges: changes)
            await f.store.reconcile()
            XCTAssertEqual(f.store.lastJob?.state, .accepted)
            XCTAssertNotNil(f.store.attempt)
        }
        for evidence in ["status_observed", "ui_action_confirmed", "printer_acceptance_confirmed", "printer_execution_observed"] {
            f.api.lookupJob = f.api.job(request, state: .succeeded, evidence: evidence)
            await f.store.reconcile(); XCTAssertNotNil(f.store.attempt)
        }
        f.api.lookupJob = f.api.job(request, state: .succeeded, evidence: "package_opened")
        await f.store.reconcile(); XCTAssertNil(f.store.attempt)
    }

    func testSuccessEvidenceIsSpecificToEachCommand() throws {
        let f = try ControllerStoreFixture()
        let request = { (kind: StudioControllerCommand) in StudioControllerRequest(id: UUID(), kind: kind, controller_id: f.api.controllerID, session_id: f.api.sessionID, printer_id: "printer-a", parameters: [:], artifact_id: nil) }
        for kind in [StudioControllerCommand.home, .jog, .amsDryStart, .amsDryStop] {
            let r = request(kind)
            XCTAssertFalse(f.api.job(r, state: .succeeded, evidence: "status_observed").hasValidSuccessEvidence(for: r))
            XCTAssertFalse(f.api.job(r, state: .succeeded, evidence: "package_opened").hasValidSuccessEvidence(for: r))
            XCTAssertTrue(f.api.job(r, state: .succeeded, evidence: "printer_execution_observed").hasValidSuccessEvidence(for: r))
        }
        let p = request(.print)
        for evidence in ["ui_action_confirmed", "printer_acceptance_confirmed", "printer_execution_observed"] {
            XCTAssertFalse(f.api.job(p, state: .succeeded, evidence: evidence).hasValidSuccessEvidence(for: p))
        }
        let refresh = request(.refreshStatus)
        XCTAssertFalse(f.api.job(refresh, state: .succeeded, evidence: "ui_action_confirmed").hasValidSuccessEvidence(for: refresh))
        XCTAssertTrue(f.api.job(refresh, state: .succeeded, evidence: "status_observed").hasValidSuccessEvidence(for: refresh))
    }

    func testBarePrintAcceptanceCannotClearPersistedUncertaintyOrCauseAnotherPOST() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        let artifact = StudioControllerArtifact(artifact_id: UUID(), sha256: package.archiveSHA256, byte_count: 26)
        let intent = try StudioControllerPrintReviewIntent(controllerID: f.api.controllerID, sessionID: f.api.sessionID,
            printerID: "printer-a", artifact: artifact, plateIndex: 1, projectRevision: 7)
        let review = try StudioControllerPrintReview(fields: controllerReviewFields(intent: intent, at: f.clock.date))
        let request = try review.frozenPrintRequest(id: UUID(), intent: intent)
        // Simulate one historical dispatch fixture whose durable journal already
        // existed before its POST. The current Store cannot initiate Print.
        f.persistence.state.attempt = .init(configuration: f.configuration, request: request, job: nil)
        _ = try await f.api.submit(request)
        f.persistence.state.attempt?.job = f.api.job(request, state: .uncertain)
        f.persistence.state.printReview = .init(configuration: f.configuration, intent: intent, review: review)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        for evidence in ["printer_acceptance_confirmed", "printer_execution_observed"] {
            f.api.lookupJob = f.api.job(request, state: .succeeded, evidence: evidence)
            await restored.reconcile()
            XCTAssertEqual(restored.attempt?.request, request)
            XCTAssertEqual(restored.attempt?.job?.state, .uncertain)
            XCTAssertEqual(f.persistence.state.attempt?.request.print_review, review.reference)
            XCTAssertEqual(restored.printReview?.review?.reference, review.reference)
            XCTAssertFalse(restored.canSend(.print))
            await restored.submitPrint(package: package, plateIndex: 1, currentRevision: { 7 })
            XCTAssertEqual(f.api.submissions.count, 1); XCTAssertTrue(f.api.uploads.isEmpty)
        }
    }

    func testInspectFailurePreservesAttemptAndPhysicalCommandsCannotUseInspection() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let home = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(home, state: .uncertain); await f.store.reconcile()
        XCTAssertFalse(f.store.canInspectPreparation); await f.store.inspectPreparation()
        XCTAssertTrue(f.api.inspections.isEmpty)
        let p = try ControllerStoreFixture(); p.enableKnownModelReports(); await p.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await p.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(p.api.submissions.first)
        p.api.lookupJob = p.api.job(request, state: .uncertain); await p.store.reconcile()
        p.api.inspectionError = URLError(.timedOut)
        await p.store.inspectPreparation()
        XCTAssertEqual(p.api.inspections.count, 1); XCTAssertEqual(p.store.attempt?.job?.state, .uncertain)
        XCTAssertEqual(p.api.submissions.count, 1); XCTAssertEqual(p.api.uploads.count, 1)
    }

    func testOwnerClearsCheckedUncertainHomeHereWithoutSendingAnything() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let home = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(home, state: .uncertain); await f.store.reconcile()
        XCTAssertEqual(f.store.ownerCheckableMotion?.request, home)
        let sent = f.api.submissions.count
        try f.store.clearCheckedMotion()
        XCTAssertNil(f.store.attempt); XCTAssertNil(f.persistence.state.attempt)
        XCTAssertEqual(f.persistence.state.ownerCheckedMotionHistory?.map(\.attempt.request), [home])
        XCTAssertEqual(f.api.submissions.count, sent)
        XCTAssertThrowsError(try f.store.clearCheckedMotion())
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertNil(restored.attempt); XCTAssertEqual(restored.ownerCheckedMotionHistory.map(\.attempt.request), [home])
        XCTAssertNil(StudioPrintRouteGate.controllerLedgerBlocker(of: restored))
    }

    func testUncertainPreparationIsNeverOwnerClearable() async throws {
        let p = try ControllerStoreFixture(); p.enableKnownModelReports(); await p.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await p.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(p.api.submissions.first)
        p.api.lookupJob = p.api.job(request, state: .uncertain); await p.store.reconcile()
        XCTAssertNil(p.store.ownerCheckableMotion)
        XCTAssertThrowsError(try p.store.clearCheckedMotion())
        XCTAssertEqual(p.store.attempt?.request, request)
    }

    func testReviewCreateBindsExactIntentAndDoesNotEnableAdvertisedPrint() async throws {
        let f = try ControllerStoreFixture(); await f.connect(); f.api.advertisedDispatch = true
        f.clock.date = f.clock.date.addingTimeInterval(0.123); f.api.report = f.report()
        f.api.reviewCreateHandler = { try StudioControllerPrintReview(fields: controllerReviewFields(intent: $0, at: f.clock.date)) }
        let artifact = StudioControllerArtifact(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400)
        await f.store.createPrintReview(artifact: artifact, plateIndex: 2, projectRevision: 7, currentRevision: { 7 })
        let saved = try XCTUnwrap(f.store.printReview), review = try XCTUnwrap(saved.review)
        XCTAssertEqual(f.api.reviewCreates, [saved.intent]); XCTAssertTrue(review.matches(saved.intent))
        XCTAssertTrue(f.store.printReviewMatches(artifact: artifact, plateIndex: 2, projectRevision: 7))
        XCTAssertFalse(f.store.printReviewMatches(artifact: artifact, plateIndex: 1, projectRevision: 7))
        XCTAssertFalse(f.store.printReviewMatches(artifact: artifact, plateIndex: 2, projectRevision: 8))
        XCTAssertTrue(f.store.printReviewHasFreshDeclaredContext); XCTAssertFalse(f.store.canSend(.print))
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty); XCTAssertNil(f.store.attempt)
        let bytes = try StudioControllerCoding.encoder().encode(f.persistence.state)
        let restored = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self, from: bytes)
        XCTAssertEqual(restored.printReview, saved)
        XCTAssertEqual(restored.printReview?.review?.fields["created_at"], review.fields["created_at"])
        XCTAssertEqual(restored.printReview?.review?.mapping.first?["rack_id"], .null)
    }

    func testReviewRejectsEveryChangedIntentFieldWithoutAcceptingBody() async throws {
        let mutations: [(String?, String, StudioControllerValue)] = [
            (nil, "controller_id", .string(UUID().uuidString.lowercased())),
            (nil, "session_id", .string(UUID().uuidString.lowercased())),
            ("target", "printer_id", .string("another-printer")),
            ("artifact", "artifact_id", .string(UUID().uuidString.lowercased())),
            ("artifact", "sha256", .string(String(repeating: "c", count: 64))),
            ("artifact", "byte_count", .integer(401)), ("artifact", "plate_index", .integer(2)),
            ("artifact", "project_revision", .integer(8))]
        for (object, key, value) in mutations {
            let f = try ControllerStoreFixture(); await f.connect()
            f.api.reviewCreateHandler = { intent in
                var fields = controllerReviewFields(intent: intent, at: f.clock.date)
                if let object { fields = controllerReviewChanging(fields, object: object, key: key, value: value) }
                else { fields[key] = value }
                return try StudioControllerPrintReview(fields: fields)
            }
            await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
            XCTAssertNil(f.store.printReview?.review, key); XCTAssertFalse(f.store.printReviewHasFreshDeclaredContext)
            XCTAssertEqual(f.api.reviewCreates.count, 1); XCTAssertTrue(f.api.submissions.isEmpty)
        }
    }

    func testImmutableReadRejectsChangedDigestAdapterTargetMappingAndObservation() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        f.api.reviewCreateHandler = { try StudioControllerPrintReview(fields: controllerReviewFields(intent: $0, at: f.clock.date)) }
        await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
        let original = try XCTUnwrap(f.store.printReview?.review)
        var bodies: [[String: StudioControllerValue]] = [controllerReviewChanging(original.fields, object: "adapter", key: "session_generation", value: .string(UUID().uuidString.lowercased())), controllerReviewChanging(original.fields, object: "target", key: "hardware_generation", value: .string(UUID().uuidString.lowercased())), controllerReviewChanging(original.fields, object: "observation", key: "receipt_id", value: .string(UUID().uuidString.lowercased())), controllerReviewChanging(original.fields, object: "options", key: "use_ams", value: .bool(true))]
        var digest = original.fields; digest["review_sha256"] = .string(String(repeating: "c", count: 64)); bodies.append(digest)
        var mapping = original.fields; mapping["mapping"] = .array([]); bodies.append(mapping)
        for body in bodies {
            f.api.reviewLookup = try StudioControllerPrintReview(fields: body); await f.store.readPrintReview()
            XCTAssertEqual(f.store.printReview?.review, original); XCTAssertEqual(f.persistence.state.printReview?.review, original)
            XCTAssertEqual(f.store.message, StudioControllerError.invalidResponse.localizedDescription)
            XCTAssertFalse(f.store.printReviewHasFreshDeclaredContext)
        }
        f.api.reviewLookup = original; await f.store.readPrintReview()
        XCTAssertEqual(f.api.reviewReads, Array(repeating: original.reviewID, count: bodies.count + 1))
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertEqual(f.api.reviewCreates.count, 1)
    }

    func testBlockedUnknownReviewIsReadableAndNeverInventsHardware() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        f.api.reviewCreateHandler = { intent in
            var fields = controllerReviewFields(intent: intent, at: f.clock.date)
            fields["paired_client_id"] = .null
            fields["adapter"] = .object(["id": .null, "version": .null, "session_generation": .null])
            fields["mapping"] = .array([])
            fields["observation"] = .object(["id": .null, "observed_at": .null, "source_reported_at": .null, "source": .null, "qualified": .bool(false), "freshness_method": .string("unqualified"), "receipt_id": .null])
            fields["blockers"] = .array([.string("prepared_artifact_unqualified"), .string("print_review_context_unavailable")])
            return try StudioControllerPrintReview(fields: fields)
        }
        await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
        let original = try XCTUnwrap(f.store.printReview?.review)
        XCTAssertNil(original.pairedClientID); XCTAssertEqual(original.adapter["id"], .null)
        XCTAssertFalse(f.store.printReviewHasFreshDeclaredContext); XCTAssertFalse(f.store.canSend(.print))
        f.api.reviewLookup = original; await f.store.readPrintReview(); XCTAssertEqual(f.store.printReview?.review, original)
    }

    func testReviewExpiryRestartAndHistoricalReadNeverRenewQualification() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        f.api.reviewCreateHandler = { try StudioControllerPrintReview(fields: controllerReviewFields(intent: $0, at: f.clock.date)) }
        await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
        let saved = try XCTUnwrap(f.store.printReview); f.api.reviewLookup = saved.review
        XCTAssertTrue(f.store.printReviewHasFreshDeclaredContext)
        f.clock.uptime += 15 // Wall clock did not advance: monotonic expiry still wins.
        await f.store.readPrintReview(); XCTAssertFalse(f.store.printReviewHasFreshDeclaredContext)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertEqual(restored.printReview, saved); XCTAssertEqual(f.api.reviewCreates.count, 1)
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        await restored.readPrintReview(); XCTAssertFalse(restored.printReviewHasFreshDeclaredContext)
        f.clock.date += 61; await restored.readPrintReview()
        XCTAssertEqual(restored.printReview, saved); XCTAssertFalse(restored.canSend(.print))
        XCTAssertEqual(f.api.reviewCreates.count, 1); XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testReviewChangedRevisionAndReplacedSessionRetainHistoryButInvalidateContext() async throws {
        for sessionChanged in [false, true] {
            let f = try ControllerStoreFixture(); await f.connect(); var revision: UInt64 = 7
            f.api.reviewCreateHandler = { intent in
                let review = try StudioControllerPrintReview(fields: controllerReviewFields(intent: intent, at: f.clock.date))
                if sessionChanged { f.api.report = f.report(session: UUID()) } else { revision = 8 }
                return review
            }
            await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: 7, currentRevision: { revision })
            XCTAssertNotNil(f.store.printReview?.review); XCTAssertFalse(f.store.printReviewHasFreshDeclaredContext)
            XCTAssertFalse(f.store.canSend(.print)); XCTAssertTrue(f.api.submissions.isEmpty)
        }
    }

    func testReviewLostReplyAndPersistenceFailureNeverAutomaticallyPOSTAgain() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        f.api.reviewCreateHandler = { _ in throw URLError(.networkConnectionLost) }
        let artifact = StudioControllerArtifact(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400)
        await f.store.createPrintReview(artifact: artifact, plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
        XCTAssertNotNil(f.persistence.state.printReview?.intent); XCTAssertNil(f.persistence.state.printReview?.review)
        XCTAssertEqual(f.store.printReviewState, .responseUnavailable)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertEqual(restored.printReviewState, .historicalIntentWithoutResult)
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        await restored.readPrintReview(); XCTAssertEqual(f.api.reviewCreates.count, 1); XCTAssertTrue(f.api.reviewReads.isEmpty)
        let bad = try ControllerStoreFixture(); await bad.connect(); bad.persistence.failWrites = true
        await bad.store.createPrintReview(artifact: artifact, plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
        XCTAssertTrue(bad.api.reviewCreates.isEmpty); XCTAssertTrue(bad.api.submissions.isEmpty)
    }

    func testReviewOperationStateDistinguishesRejectionMissingReplyAndHistory() async throws {
        for rejected in [true, false] {
            let f = try ControllerStoreFixture(); await f.connect()
            f.api.reviewCreateHandler = { intent in
                XCTAssertEqual(f.store.printReviewState, .requesting)
                XCTAssertEqual(f.store.printReview?.intent, intent)
                if rejected { throw StudioControllerError.rejected }
                throw URLError(.networkConnectionLost)
            }
            await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400),
                plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
            XCTAssertEqual(f.store.printReviewState, rejected ? .explicitlyRejected : .responseUnavailable)
            XCTAssertNil(f.store.printReview?.review); XCTAssertEqual(f.api.reviewCreates.count, 1)
            f.store.disconnect()
            XCTAssertEqual(f.store.printReviewState, .historicalIntentWithoutResult)
            XCTAssertTrue(f.api.submissions.isEmpty)
        }
    }

    func testNewReviewPreflightFailureRetainsOldHistoryWithoutClaimingNewSave() async throws {
        for lostReply in [false, true] {
            let f = try ControllerStoreFixture(); await f.connect()
            f.api.reviewCreateHandler = { try StudioControllerPrintReview(fields: controllerReviewFields(intent: $0, at: f.clock.date)) }
            await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400),
                plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
            let old = try XCTUnwrap(f.store.printReview)
            f.api.contractError = lostReply ? URLError(.networkConnectionLost) : StudioControllerError.notFound
            await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "c", count: 64), byte_count: 400),
                plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
            XCTAssertEqual(f.store.printReviewState, .requestNotSubmitted)
            XCTAssertEqual(f.store.printReview, old); XCTAssertEqual(f.persistence.state.printReview, old)
            XCTAssertEqual(f.api.reviewCreates.count, 1)
            XCTAssertFalse(f.store.printReviewHasFreshDeclaredContext)
            XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        }
    }

    func testReviewLookupFailureRetainsImmutableHistoryWithoutImplyingPending() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        f.api.reviewCreateHandler = { try StudioControllerPrintReview(fields: controllerReviewFields(intent: $0, at: f.clock.date)) }
        await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400),
            plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
        let original = try XCTUnwrap(f.store.printReview)
        XCTAssertEqual(f.store.printReviewState, .saved)
        await f.store.readPrintReview() // Fake GET returns explicit notFound.
        XCTAssertEqual(f.store.printReviewState, .explicitlyRejected)
        XCTAssertEqual(f.store.printReview, original)
        XCTAssertEqual(f.api.reviewCreates.count, 1); XCTAssertEqual(f.api.reviewReads.count, 1)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertEqual(restored.printReviewState, .saved)
        XCTAssertFalse(restored.printReviewHasFreshDeclaredContext)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testReviewDecoderRejectsMalformedRoutingTypesAndMissingKeys() throws {
        let intent = try StudioControllerPrintReviewIntent(controllerID: UUID(), sessionID: UUID(), printerID: "printer-a",
            artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: 7)
        let valid = controllerReviewFields(intent: intent, at: Date(timeIntervalSince1970: 1_850_000_000))
        var variants: [[String: StudioControllerValue]] = []
        var missing = valid; missing.removeValue(forKey: "paired_client_id"); variants.append(missing)
        var extra = valid; extra["hardware_trusted"] = .bool(true); variants.append(extra)
        variants.append(controllerReviewChanging(valid, object: "artifact", key: "project_revision", value: .bool(true)))
        variants.append(controllerReviewChanging(valid, object: "artifact", key: "plate_index", value: .number(1.5)))
        variants.append(controllerReviewChanging(valid, object: "adapter", key: "session_generation", value: .string("unknown")))
        variants.append(controllerReviewChanging(valid, object: "options", key: "timelapse", value: .integer(1)))
        variants.append(controllerReviewChanging(valid, object: "observation", key: "qualified", value: .integer(1)))
        var badHash = valid; badHash["review_sha256"] = .string(String(repeating: "A", count: 64)); variants.append(badHash)
        var duplicate = valid; if case .array(let maps)? = valid["mapping"] { duplicate["mapping"] = .array(maps + maps) }; variants.append(duplicate)
        var badRoute = valid
        if case .array(let maps)? = valid["mapping"], case .object(var m) = maps[0] {
            m["hotend_identifier"] = .string("L"); badRoute["mapping"] = .array([.object(m)])
        }; variants.append(badRoute)
        var codes = valid; codes["blockers"] = .array([.string("z"), .string("a")]); variants.append(codes)
        for fields in variants { XCTAssertThrowsError(try StudioControllerPrintReview(fields: fields)) }
        XCTAssertThrowsError(try StudioControllerPrintReviewIntent(controllerID: UUID(), sessionID: UUID(), printerID: "printer-a",
            artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: UInt64.max))
    }

    func testDeclaredObservationRequiresFreshQualifiedSourceAndKnownMapping() throws {
        let now = Date(timeIntervalSince1970: 1_850_000_000)
        let intent = try StudioControllerPrintReviewIntent(controllerID: UUID(), sessionID: UUID(), printerID: "printer-a",
            artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: 7)
        let fields = controllerReviewFields(intent: intent, at: now)
        var variants = [controllerReviewChanging(fields, object: "observation", key: "qualified", value: .bool(false)),
                        controllerReviewChanging(fields, object: "observation", key: "receipt_id", value: .null),
                        controllerReviewChanging(fields, object: "observation", key: "freshness_method", value: .string("vendor_report")),
                        controllerReviewChanging(fields, object: "options", key: "use_ams", value: .bool(true))]
        var unpaired = fields; unpaired["paired_client_id"] = .null; variants.append(unpaired)
        for body in variants { XCTAssertFalse(try StudioControllerPrintReview(fields: body).hasFreshDeclaredContext(at: now)) }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
        var vendor = controllerReviewChanging(fields, object: "observation", key: "freshness_method", value: .string("vendor_report"))
        vendor = controllerReviewChanging(vendor, object: "observation", key: "source_reported_at", value: .string(f.string(from: now)))
        XCTAssertTrue(try StudioControllerPrintReview(fields: vendor).hasFreshDeclaredContext(at: now))
        XCTAssertFalse(try StudioControllerPrintReview(fields: vendor).hasFreshDeclaredContext(at: now.addingTimeInterval(15)))
        vendor = controllerReviewChanging(vendor, object: "observation", key: "source_reported_at", value: .string(f.string(from: now.addingTimeInterval(-15))))
        XCTAssertFalse(try StudioControllerPrintReview(fields: vendor).hasFreshDeclaredContext(at: now))
    }

    func testReviewRequiresNegotiationAndUnchangedProjectBeforeMetadataPOST() async throws {
        let f = try ControllerStoreFixture(); await f.connect(); f.api.contractError = StudioControllerError.incompatibleAPI
        let artifact = StudioControllerArtifact(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400)
        await f.store.createPrintReview(artifact: artifact, plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
        XCTAssertNil(f.store.printReview); XCTAssertTrue(f.api.reviewCreates.isEmpty)
        f.api.contractError = nil
        await f.store.createPrintReview(artifact: artifact, plateIndex: 1, projectRevision: 7, currentRevision: { 8 })
        XCTAssertNil(f.store.printReview); XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testCurrentPrintGateDoesNotUploadEvenWithFreshReviewAndAllCapabilities() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        f.api.reviewCreateHandler = { try StudioControllerPrintReview(fields: controllerReviewFields(intent: $0, at: f.clock.date)) }
        await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
        XCTAssertTrue(f.store.printReviewHasFreshDeclaredContext)
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.submitPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertFalse(f.store.canSend(.print)); XCTAssertTrue(f.api.uploads.isEmpty); XCTAssertTrue(f.api.submissions.isEmpty)
        XCTAssertEqual(f.store.message, StudioControllerError.printUnqualified.localizedDescription)
        // Older persisted attempts omit print_review and review state; decoding stays compatible.
        let old = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self, from: Data("{}".utf8))
        XCTAssertNil(old.printReview); XCTAssertNil(old.attempt)
    }

    func testDiskPersistenceKeepsExactReviewAndDecodesOlderUncertainAttempt() throws {
        let f = try ControllerStoreFixture(), folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let artifact = StudioControllerArtifact(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400)
        let intent = try StudioControllerPrintReviewIntent(controllerID: f.api.controllerID, sessionID: f.api.sessionID,
            printerID: "printer-a", artifact: artifact, plateIndex: 1, projectRevision: 7)
        let oldRequest = StudioControllerRequest(id: UUID(), kind: .print, controller_id: intent.controller_id,
            session_id: intent.session_id, printer_id: intent.printer_id,
            parameters: ["plate_index": .integer(1), "artifact_sha256": .string(artifact.sha256), "artifact_byte_count": .integer(400)], artifact_id: artifact.artifact_id)
        let oldAttempt = StudioControllerAttempt(configuration: f.configuration, request: oldRequest, job: f.api.job(oldRequest, state: .uncertain))
        let oldState = StudioControllerSavedState(configuration: f.configuration, attempt: oldAttempt)
        let bytes = try StudioControllerCoding.encoder().encode(oldState)
        let object = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
        XCTAssertNil(object["printReview"])
        XCTAssertNil(((object["attempt"] as! [String: Any])["request"] as! [String: Any])["print_review"])
        let file = folder.appendingPathComponent("state.json"); try bytes.write(to: file)
        let persistence = StudioControllerFilePersistence(url: file), legacy = try persistence.read()
        XCTAssertEqual(legacy.attempt, oldAttempt); XCTAssertNil(legacy.printReview)
        let review = try StudioControllerPrintReview(fields: controllerReviewFields(intent: intent, at: f.clock.date.addingTimeInterval(0.123)))
        let saved = StudioControllerSavedPrintReview(configuration: f.configuration, intent: intent, review: review)
        try persistence.save(.init(configuration: f.configuration, attempt: oldAttempt, printReview: saved))
        let reread = try persistence.read(); XCTAssertEqual(reread.printReview, saved); XCTAssertEqual(reread.attempt, oldAttempt)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertEqual(restored.attempt, oldAttempt); XCTAssertEqual(restored.printReview, saved)
        XCTAssertFalse(restored.printReviewHasFreshDeclaredContext); XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testNewPackagePreparationInvalidatesReviewButPreservesItsImmutableHistory() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.reviewCreateHandler = { try StudioControllerPrintReview(fields: controllerReviewFields(intent: $0, at: f.clock.date)) }
        await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: 7, currentRevision: { 7 })
        let original = try XCTUnwrap(f.store.printReview); XCTAssertTrue(f.store.printReviewHasFreshDeclaredContext)
        f.api.submitHandler = { f.api.job($0, state: .succeeded) }
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.api.submissions.map(\.kind), [.preparePrint])
        XCTAssertEqual(f.store.printReview, original); XCTAssertEqual(f.persistence.state.printReview, original)
        XCTAssertFalse(f.store.printReviewHasFreshDeclaredContext); XCTAssertFalse(f.store.canSend(.print))
    }

    func testPreparedReviewIntentRefreshesExpiredCacheBeforeOneBoundMetadataPOST() async throws {
        for workerReady in [true, false] {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            f.api.submitHandler = { f.api.job($0, state: .succeeded) }
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
            let preparation = try XCTUnwrap(f.api.submissions.first)
            f.clock.uptime += 16; f.clock.date += 16
            f.api.report = f.report(printer: false, age: workerReady ? 0 : 16)
            var refreshes = 0
            f.api.statusHandler = { refreshes += 1; return f.api.report }
            f.api.reviewCreateHandler = { intent in
                var fields = controllerReviewFields(intent: intent, at: f.clock.date)
                fields["mapping"] = .array([])
                fields["blockers"] = .array([.string("print_review_context_unavailable")])
                return try StudioControllerPrintReview(fields: fields)
            }
            XCTAssertTrue(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
            await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
            XCTAssertGreaterThan(refreshes, 0)
            XCTAssertEqual(f.api.reviewCreates.count, workerReady ? 1 : 0)
            if workerReady { XCTAssertEqual(f.api.reviewCreates.first?.artifact_id, preparation.artifact_id) }
            XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions, [preparation])
            XCTAssertTrue(f.api.inspections.isEmpty); XCTAssertFalse(f.store.canSend(.print))
        }
    }

    func testPreparedReviewReusesExactCompletedReceiptWithOneMetadataPOST() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitHandler = { f.api.job($0, state: .succeeded) }
        f.api.reviewCreateHandler = { intent in
            var fields = controllerReviewFields(intent: intent, at: f.clock.date)
            fields["mapping"] = .array([])
            fields["blockers"] = .array([.string("print_review_context_unavailable")])
            return try StudioControllerPrintReview(fields: fields)
        }
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 2, currentRevision: { 7 })
        let preparation = try XCTUnwrap(f.api.submissions.first)
        XCTAssertTrue(f.store.canReviewPreparedPrint(package: package, plateIndex: 2, currentRevision: 7))
        await f.store.reviewPreparedPrint(package: package, plateIndex: 2, currentRevision: { 7 })
        let intent = try XCTUnwrap(f.api.reviewCreates.first)
        XCTAssertEqual(f.api.reviewCreates.count, 1)
        XCTAssertEqual(intent.artifact_id, preparation.artifact_id)
        XCTAssertEqual(intent.parameters["artifact_sha256"], preparation.parameters["artifact_sha256"])
        XCTAssertEqual(intent.parameters["artifact_byte_count"], preparation.parameters["artifact_byte_count"])
        XCTAssertEqual(intent.parameters["plate_index"], .integer(2))
        XCTAssertEqual(intent.parameters["project_revision"], .integer(7))
        XCTAssertEqual(intent.printer_id, preparation.printer_id)
        XCTAssertEqual(f.store.printReview?.review?.blockers, ["print_review_context_unavailable"])
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions, [preparation])
        XCTAssertTrue(f.api.inspections.isEmpty); XCTAssertNil(f.store.attempt)
        XCTAssertFalse(f.store.canSend(.print)); XCTAssertFalse(f.store.printReviewHasFreshDeclaredContext)
        await f.store.submitPrint(package: package, plateIndex: 2, currentRevision: { 7 })
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions, [preparation])
    }

    func testPreparedReviewMissingPrinterUsesBoundTargetAndRetainsHistoryWithoutHardwareReadiness() async throws {
        for printerRestored in [false, true] {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            f.api.submitHandler = { f.api.job($0, state: .succeeded) }
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            await f.store.prepareForPrinter(package: package, plateIndex: 2, currentRevision: { 7 })
            let preparation = try XCTUnwrap(f.api.submissions.first)
            let disabled = Dictionary(uniqueKeysWithValues: StudioControllerCommand.allCases.map { ($0.rawValue, false) })
            f.api.report = f.report(capabilities: disabled, printer: false)
            await f.store.refresh()
            XCTAssertNil(f.store.status?.printer); XCTAssertFalse(f.store.statusIsFresh)
            XCTAssertTrue(f.store.canReviewPreparedPrint(package: package, plateIndex: 2, currentRevision: 7))
            for kind in StudioControllerCommand.allCases { XCTAssertFalse(f.store.canSend(kind)) }
            // Generic review creation still requires live printer status.
            await f.store.createPrintReview(artifact: .init(artifact_id: UUID(), sha256: package.archiveSHA256, byte_count: 26),
                plateIndex: 2, projectRevision: 7, currentRevision: { 7 })
            XCTAssertTrue(f.api.reviewCreates.isEmpty)
            var returned: StudioControllerPrintReview?
            f.api.reviewCreateHandler = { intent in
                let review = try StudioControllerPrintReview(fields: controllerReviewFields(intent: intent, at: f.clock.date))
                returned = review
                if printerRestored { f.api.report = f.report(capabilities: disabled, state: "unknown", cloud: nil) }
                return review
            }
            await f.store.reviewPreparedPrint(package: package, plateIndex: 2, currentRevision: { 7 })
            XCTAssertEqual(f.api.reviewCreates.count, 1)
            let intent = try XCTUnwrap(f.api.reviewCreates.first)
            XCTAssertEqual(intent.printer_id, preparation.printer_id)
            XCTAssertEqual(intent.artifact_id, preparation.artifact_id)
            XCTAssertEqual(intent.parameters["artifact_sha256"], preparation.parameters["artifact_sha256"])
            XCTAssertEqual(intent.parameters["artifact_byte_count"], preparation.parameters["artifact_byte_count"])
            XCTAssertEqual(intent.parameters["plate_index"], .integer(2))
            XCTAssertEqual(intent.parameters["project_revision"], .integer(7))
            XCTAssertNotNil(returned); XCTAssertEqual(f.store.printReview?.review, returned)
            XCTAssertEqual(f.persistence.state.printReview?.review, returned)
            XCTAssertEqual(f.store.printReviewHasFreshDeclaredContext, printerRestored)
            XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions, [preparation])
            XCTAssertTrue(f.api.inspections.isEmpty); XCTAssertFalse(f.store.canSend(.print))
        }
    }

    func testPreparedReviewMissingPrinterRejectsChangedBindingAndStaleWorkerBeforePOST() async throws {
        for change in ["target", "session", "controller", "worker_age", "worker_disconnected", "revision", "plate", "bytes"] {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            f.api.submitHandler = { f.api.job($0, state: .succeeded) }
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
            f.api.report = f.report(printer: false)
            var revision: UInt64 = 7, plate = 1
            switch change {
            case "target": f.api.report = f.report(printerID: "another-printer")
            case "session": f.api.report = f.report(session: UUID(), printer: false)
            case "controller": f.api.report = f.report(printer: false, controller: UUID())
            case "worker_age": f.api.report = f.report(printer: false, age: 16)
            case "worker_disconnected": f.api.report = f.report(printer: false, connected: false)
            case "revision": revision = 8
            case "plate": plate = 2
            default: try Data(repeating: 0x78, count: try Data(contentsOf: package.url).count).write(to: package.url)
            }
            await f.store.refresh()
            await f.store.reviewPreparedPrint(package: package, plateIndex: plate, currentRevision: { revision })
            XCTAssertTrue(f.api.reviewCreates.isEmpty, change); XCTAssertNil(f.store.printReview, change)
            XCTAssertEqual(f.api.uploads.count, 1, change); XCTAssertEqual(f.api.submissions.count, 1, change)
            XCTAssertTrue(f.api.inspections.isEmpty, change); XCTAssertFalse(f.store.canSend(.print), change)
        }
    }

    func testPreparedReviewMissingPrinterRechecksLastAwaitBeforeMetadataPOST() async throws {
        for change in ["bytes", "target", "session", "worker"] {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            f.api.submitHandler = { f.api.job($0, state: .succeeded) }
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
            f.api.report = f.report(printer: false); await f.store.refresh()
            let count = try Data(contentsOf: package.url).count
            var reads = 0
            f.api.statusHandler = {
                reads += 1; await Task.yield()
                if reads == 2 {
                    switch change {
                    case "bytes": try Data(repeating: 0x78, count: count).write(to: package.url)
                    case "target": f.api.report = f.report(printerID: "another-printer")
                    case "session": f.api.report = f.report(session: UUID(), printer: false)
                    default: f.api.report = f.report(printer: false, age: 16)
                    }
                }
                return f.api.report
            }
            await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
            XCTAssertEqual(reads, 2, change); XCTAssertTrue(f.api.reviewCreates.isEmpty, change)
            XCTAssertNil(f.store.printReview, change); XCTAssertEqual(f.api.uploads.count, 1, change)
            XCTAssertEqual(f.api.submissions.count, 1, change); XCTAssertTrue(f.api.inspections.isEmpty, change)
        }
    }

    func testPreparedReviewRejectsChangedPlateRevisionTargetAndBytesWithoutPOST() async throws {
        for change in ["plate", "revision", "target", "bytes", "missing", "replacement"] {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            f.api.submitHandler = { f.api.job($0, state: .succeeded) }
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
            var selected = package, revision: UInt64 = 7, plate = 1
            var replacementFolder: URL?
            defer { if let replacementFolder { try? FileManager.default.removeItem(at: replacementFolder) } }
            switch change {
            case "plate": plate = 2
            case "revision": revision = 8
            case "target": f.api.report = f.report(printerID: "another-printer"); await f.store.refresh()
            case "bytes": try Data(repeating: 0x78, count: 26).write(to: package.url)
            case "missing": try FileManager.default.removeItem(at: package.url)
            default:
                let replacement = try packageFixture(); replacementFolder = replacement.0; selected = replacement.1
            }
            await f.store.reviewPreparedPrint(package: selected, plateIndex: plate, currentRevision: { revision })
            XCTAssertTrue(f.api.reviewCreates.isEmpty, change); XCTAssertNil(f.store.printReview, change)
            XCTAssertEqual(f.api.uploads.count, 1, change); XCTAssertEqual(f.api.submissions.count, 1, change)
            XCTAssertTrue(f.api.inspections.isEmpty, change); XCTAssertFalse(f.store.canSend(.print), change)
        }
    }

    func testPreparedReviewRejectsUnresolvedAndInvalidBoundSuccessWithoutPOST() async throws {
        let changes: [[String: StudioControllerValue]?] = [nil,
            ["artifact_id": .string(UUID().uuidString)], ["artifact_sha256": .string(String(repeating: "0", count: 64))],
            ["artifact_byte_count": .integer(999)], ["requested_plate_index": .integer(2)],
            ["stage_request_id": .string(UUID().uuidString)], ["printer_id": .string("another-printer")],
            ["send_performed": .bool(true)], ["review_presented": .bool(true)]]
        for changedDetails in changes {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            if let changedDetails { f.api.submitHandler = { f.api.job($0, state: .succeeded, detailsChanges: changedDetails) } }
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
            XCTAssertNotNil(f.store.attempt)
            XCTAssertFalse(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
            await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
            XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertNil(f.store.printReview)
            XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
        }
    }

    func testPreparedReviewRechecksBindingsAcrossContractAwaitWithoutPOST() async throws {
        for change in ["target", "session", "revision", "bytes"] {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            f.api.submitHandler = { f.api.job($0, state: .succeeded) }
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
            var revision: UInt64 = 7
            f.api.afterReviewContract = {
                switch change {
                case "target": f.api.report = f.report(printerID: "another-printer")
                case "session": f.api.report = f.report(session: UUID())
                case "revision": revision = 8
                default: try Data(repeating: 0x78, count: 26).write(to: package.url)
                }
            }
            await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { revision })
            XCTAssertTrue(f.api.reviewCreates.isEmpty, change); XCTAssertNil(f.store.printReview, change)
            XCTAssertEqual(f.api.uploads.count, 1, change); XCTAssertEqual(f.api.submissions.count, 1, change)
        }
    }

    func testPreparedReviewRejectsSameSizeByteMutationDuringLastStatusAwaitBeforePOST() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitHandler = { f.api.job($0, state: .succeeded) }
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let byteCount = try Data(contentsOf: package.url).count
        var reviewStatusRead = 0
        f.api.statusHandler = {
            reviewStatusRead += 1
            await Task.yield()
            if reviewStatusRead == 2 { try Data(repeating: 0x78, count: byteCount).write(to: package.url) }
            return f.api.report
        }
        await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertEqual(reviewStatusRead, 2)
        XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertNil(f.store.printReview)
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertTrue(f.api.inspections.isEmpty); XCTAssertFalse(f.store.canSend(.print))
    }

    func testPreparedReviewResponseAndFinalStatusMutationsRetainHistoryWithoutCurrentContext() async throws {
        for change in ["unchanged", "response_bytes", "final_status_bytes", "final_status_revision", "response_target", "final_status_target"] {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            f.api.submitHandler = { f.api.job($0, state: .succeeded) }
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
            let byteCount = try Data(contentsOf: package.url).count
            var revision: UInt64 = 7, reviewStatusRead = 0
            var returnedReview: StudioControllerPrintReview?
            f.api.reviewCreateHandler = { intent in
                let review = try StudioControllerPrintReview(fields: controllerReviewFields(intent: intent, at: f.clock.date))
                returnedReview = review
                await Task.yield()
                if change == "response_bytes" { try Data(repeating: 0x78, count: byteCount).write(to: package.url) }
                if change == "response_target" { f.api.report = f.report(printerID: "another-printer") }
                return review
            }
            f.api.statusHandler = {
                reviewStatusRead += 1
                await Task.yield()
                if reviewStatusRead == 3 {
                    if change == "final_status_bytes" { try Data(repeating: 0x78, count: byteCount).write(to: package.url) }
                    if change == "final_status_revision" { revision = 8 }
                    if change == "final_status_target" { f.api.report = f.report(printerID: "another-printer") }
                }
                return f.api.report
            }
            await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { revision })
            XCTAssertEqual(reviewStatusRead, 3, change)
            XCTAssertEqual(f.api.reviewCreates.count, 1, change)
            XCTAssertNotNil(returnedReview, change)
            XCTAssertEqual(f.store.printReview?.review, returnedReview, change)
            XCTAssertEqual(f.persistence.state.printReview?.review, returnedReview, change)
            XCTAssertEqual(f.store.printReviewHasFreshDeclaredContext, change == "unchanged", change)
            XCTAssertEqual(f.api.uploads.count, 1, change); XCTAssertEqual(f.api.submissions.count, 1, change)
            XCTAssertTrue(f.api.inspections.isEmpty, change); XCTAssertFalse(f.store.canSend(.print), change)
        }
    }

    func testPreparedReviewCannotInferNativeRevisionAfterRestartOrReconnect() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitHandler = { f.api.job($0, state: .succeeded) }
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        XCTAssertFalse(restored.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
        await restored.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertTrue(restored.message?.contains("unavailable after restart or reconnect") == true)
        await f.connect()
        XCTAssertFalse(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
        await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertTrue(f.store.message?.contains("unavailable after restart or reconnect") == true)
        XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
    }

    func testCompletedPreparationSurvivesSameSessionBackgroundRecoveryWithoutReplayOrPrintPermission() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitHandler = { f.api.job($0, state: .succeeded) }
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let original=try XCTUnwrap(f.store.lastJob)
        f.store.enteredBackground()
        XCTAssertFalse(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
        await f.store.reconnectSavedConnection()
        XCTAssertTrue(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertEqual(f.store.lastJob, original)
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertTrue(f.api.inspections.isEmpty)
        XCTAssertFalse(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
        XCTAssertNil(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
    }
    func testTransientRecoveryKeepsOnlyCompletedPackageAndExplicitReviewStillVerifiesBytes() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitHandler = { f.api.job($0, state: .succeeded) }
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        f.api.statusHandler = { throw URLError(.networkConnectionLost) }; await f.store.refresh()
        XCTAssertEqual(f.store.phase, .unavailable)
        XCTAssertFalse(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertTrue(f.store.hasCompletedPreparation(package: package, plateIndex: 1, currentRevision: 7))
        await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertTrue(f.store.message?.contains("connection is recovering") == true)
        XCTAssertTrue(f.api.reviewCreates.isEmpty)
        f.api.statusHandler = nil; await f.store.reconnectSavedConnection()
        XCTAssertTrue(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
        try Data("replaced package".utf8).write(to: package.url)
        await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertTrue(f.api.reviewCreates.isEmpty)
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertNil(f.store.printReview); XCTAssertNil(f.store.attempt)
    }
    func testCompletedPreparationCannotCrossHelperSessionOrExplicitDisconnect() async throws {
        for change in ["session", "disconnect", "new_configuration"] {
            let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
            f.api.submitHandler = { f.api.job($0, state: .succeeded) }
            let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
            await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
            if change == "disconnect" { f.store.disconnect() } else { f.store.enteredBackground() }
            if change == "session" { f.api.report = f.report(session: UUID()) }
            if change == "new_configuration" {
                let other = try StudioControllerConfiguration(address: "https://another-controller.test",
                    certificate: f.configuration.certificateDER, fingerprint: f.configuration.certificateSHA256)
                await f.store.connect(configuration: other, token: "synthetic-controller-token", remember: false)
            } else { await f.store.reconnectSavedConnection() }
            XCTAssertFalse(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7), change)
            XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
            XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertFalse(f.store.canSend(.print))
        }
    }
    func testResumedPreparationDoesNotAcceptChangedPlateRevisionOrRenewSavedReviewPermission() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitHandler = { f.api.job($0, state: .succeeded) }
        f.api.reviewCreateHandler = { intent in
            var fields = controllerReviewFields(intent: intent, at: f.clock.date)
            fields["mapping"] = .array([])
            fields["blockers"] = .array([.string("print_review_context_unavailable")])
            return try StudioControllerPrintReview(fields: fields)
        }
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        let history=try XCTUnwrap(f.store.printReview)
        XCTAssertNotNil(history.review)
        f.store.enteredBackground(); await f.store.reconnectSavedConnection()
        XCTAssertEqual(f.store.printReview?.review, history.review)
        XCTAssertFalse(f.store.printReviewHasFreshDeclaredContext)
        XCTAssertTrue(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertFalse(f.store.canReviewPreparedPrint(package: package, plateIndex: 2, currentRevision: 7))
        XCTAssertFalse(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 8))
        XCTAssertEqual(f.store.printUnavailableExplanation(package: package, plateIndex: 1, currentRevision: 7),
            "Review the prepared package again before printing. Saved choices do not restore print permission.")
        XCTAssertEqual(f.api.reviewCreates.count, 1)
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testPendingPreparationSurvivesBackgroundOnlyAsOriginalOutstandingUUID() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let original=try XCTUnwrap(f.store.attempt)
        f.store.enteredBackground(); await f.store.reconnectSavedConnection()
        XCTAssertEqual(f.store.attempt, original)
        XCTAssertFalse(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertTrue(f.api.inspections.isEmpty)
    }

    func testSupervisedPrintUsesRealPersistedAppIdentityAndRejectsMalformedIdentity() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("client-instance.json")
        let first = try StudioControllerLocalClientIdentity.loadOrCreate(at: file)
        XCTAssertEqual(try StudioControllerLocalClientIdentity.loadOrCreate(at: file), first)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        XCTAssertEqual(object["origin"] as? String, "app_generated_persisted")
        XCTAssertEqual(object["id"] as? String, first.id.uuidString)
        XCTAssertNil(try ControllerStoreFixture().store.clientInstanceID)
        let corrupt = Data("{\"schema_version\":1,\"origin\":\"fixture_session\"}".utf8)
        try corrupt.write(to: file)
        XCTAssertThrowsError(try StudioControllerLocalClientIdentity.loadOrCreate(at: file))
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func testSupervisedPrintConfirmationPersistsOneRequestBeforePOSTAndObservesOnlyTaskStart() async throws {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertFalse(f.store.printReviewHasFreshDeclaredContext)
        XCTAssertFalse(f.store.canSend(.home)); XCTAssertTrue(f.store.canSend(.print))
        await f.store.submitPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertEqual(f.api.submissions.count, 1)
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.api.submitHandler = { request in
            XCTAssertEqual(f.persistence.state.attempt?.request, request)
            XCTAssertEqual(f.persistence.state.attempt?.printConfirmation, proof)
            return f.api.job(request, state: .accepted)
        }
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.last)
        XCTAssertEqual(request.kind, .print); XCTAssertEqual(request.print_review, proof.review.reference)
        XCTAssertEqual(f.store.attempt?.printConfirmation, proof)
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        XCTAssertEqual(f.api.submissions.count, 2)
        // A self-asserted start with no transition evidence must stay pending.
        f.api.lookupJob = supervisedPrintJob(f, request: request, proof: proof, state: .succeeded)
        await f.store.reconcile()
        XCTAssertNotNil(f.store.attempt); XCTAssertEqual(f.store.lastJob?.state, .accepted)
        XCTAssertFalse(f.store.canSend(.print))
        XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.reviewCreates.count, 1); XCTAssertTrue(f.api.inspections.isEmpty)
    }

    func testSupervisedPrintConfirmationRejectsChangedBindingAcrossFinalAwaitWithoutPOST() async throws {
        for change in ["target", "missing_target", "session", "controller", "worker", "client", "review", "observed", "expiry", "revision", "plate", "bytes"] {
            let (f, folder, package, _, proof) = try await supervisedPrintFixture()
            defer { try? FileManager.default.removeItem(at: folder) }
            let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
            var revision: UInt64 = 7
            f.api.statusHandler = {
                await Task.yield()
                var fields = proof.readiness.fields
                switch change {
                case "client": fields["client_instance_id"] = .string(UUID().uuidString)
                case "readiness": fields["readiness_id"] = .string(UUID().uuidString)
                case "review": fields = controllerReviewChanging(fields, object: "print_review", key: "review_sha256", value: .string(String(repeating: "f", count: 64)))
                case "observed": fields["observed_at"] = .string(self.printDate(f.clock.date.addingTimeInterval(-16)))
                case "expiry": fields["expires_at"] = .string(self.printDate(f.clock.date))
                case "revision": revision = 8
                case "bytes": try Data(repeating: 0x7a, count: Data(contentsOf: package.url).count).write(to: package.url)
                default: break
                }
                let gate = try StudioControllerSupervisedPrintReadiness(fields: fields)
                return f.report(session: change == "session" ? UUID() : nil, printer: change != "missing_target",
                    printerID: change == "target" ? "replacement" : "printer-a", state: "unknown", cloud: nil,
                    connected: change != "worker", controller: change == "controller" ? UUID() : nil, supervisedPrint: gate)
            }
            if change == "missing_target" {
                f.api.approvedRefreshHandler = { _, _, _ in
                    .init(review: proof.review, supervisedPrint: nil, readinessBlocker: "owner_supervised_readiness_unavailable")
                }
            }
            await f.store.submitPrint(package: package, plateIndex: change == "plate" ? 2 : 1, confirmation: confirmation, currentRevision: { revision })
            XCTAssertEqual(f.api.submissions.count, 1, change); XCTAssertEqual(f.api.uploads.count, 1, change)
            XCTAssertNil(f.store.attempt, change); XCTAssertTrue(f.api.inspections.isEmpty, change)
        }
    }

    func testSupervisedPrintLostReplyPersistsConfirmationAcrossRestartAndNeverResends() async throws {
        let (f, folder, package, identity, proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.api.submitHandler = { request in
            _ = f.api.job(request, state: .accepted)
            throw URLError(.networkConnectionLost)
        }
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        let request = try XCTUnwrap(f.store.attempt?.request)
        let disk = StudioControllerFilePersistence(url: folder.appendingPathComponent("controller-ledger.json"))
        try disk.save(f.persistence.state)
        XCTAssertEqual(try disk.read().attempt?.printConfirmation, proof)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: disk, makeClient: { _, _ in f.api },
            now: { f.clock.date }, uptime: { f.clock.uptime }, clientIdentity: identity)
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        XCTAssertFalse(restored.canSend(.print)); XCTAssertNil(restored.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        await restored.submitPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        f.api.lookupJob = supervisedPrintJob(f, request: request, proof: proof, state: .uncertain)
        await restored.reconcile()
        XCTAssertEqual(restored.lastJob?.state, .uncertain); XCTAssertNotNil(restored.attempt)
        f.clock.date = f.clock.date.addingTimeInterval(60)
        f.api.lookupJob = supervisedPrintJob(f, request: request, proof: proof, state: .succeeded)
        await restored.reconcile()
        XCTAssertNotNil(restored.attempt); XCTAssertEqual(restored.lastJob?.state, .uncertain)
        XCTAssertNotNil(try disk.read().attempt)
        XCTAssertEqual(f.api.submissions.count, 2); XCTAssertEqual(f.api.uploads.count, 1); XCTAssertTrue(f.api.inspections.isEmpty)
    }

    func testSupervisedPrintRejectsUncorrelatedOrSendingOnlyOutcomesWithoutClearingAttempt() async throws {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.api.submitHandler = { f.api.job($0, state: .accepted) }
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        let request = try XCTUnwrap(f.store.attempt?.request)
        let valid = supervisedPrintJob(f, request: request, proof: proof, state: .succeeded)
        guard case .object(let body)? = valid.result, case .object(let original)? = body["details"] else { return XCTFail("typed fixture") }
        var variants: [[String: StudioControllerValue]] = []
        for key in ["job_id", "readiness_id", "client_instance_id", "controller_id", "session_id", "stage_request_id"] {
            var details = original; details[key] = .string(UUID().uuidString); variants.append(details)
        }
        for (key, value): (String, StudioControllerValue) in [("printer_id", .string("replacement")), ("serial_sha256", .string(String(repeating: "f", count: 64))), ("process_id", .integer(0)), ("send_attempted", .bool(false)), ("process_started_at", .number(.infinity))] {
            var details = original; details[key] = value; variants.append(details)
        }
        for (object, key, value): (String, String, StudioControllerValue) in [
            ("adapter", "version", .string("other")), ("artifact", "byte_count", .integer(999)),
            ("print_review", "review_sha256", .string(String(repeating: "f", count: 64))),
            ("outcome", "task_state", .string("Sending")), ("outcome", "staged_filename", .string("other.gcode.3mf")),
            ("outcome", "kind", .string("upload_completed"))] {
            variants.append(controllerReviewChanging(original, object: object, key: key, value: value))
        }
        for details in variants {
            f.api.lookupJob = replacingPrintResult(valid, .object(["evidence": .string("printer_execution_observed"), "details": .object(details)]))
            await f.store.reconcile()
            XCTAssertNotNil(f.store.attempt); XCTAssertEqual(f.store.lastJob?.state, .accepted)
        }
        f.api.lookupJob = replacingPrintResult(valid, .object(["evidence": .string("printer_execution_observed")]))
        await f.store.reconcile(); XCTAssertNotNil(f.store.attempt)
        f.api.lookupJob = valid; await f.store.reconcile(); XCTAssertNotNil(f.store.attempt)
        XCTAssertEqual(f.api.submissions.count, 2); XCTAssertEqual(f.api.uploads.count, 1)
    }

    func testSupervisedPrintPersistenceFailurePreventsPOSTAndLegacyAttemptCannotInferConfirmation() async throws {
        let (f, folder, package, identity, proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.persistence.failWrites = true
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertFalse(f.store.canSend(.print))
        f.persistence.failWrites = false
        let request = try proof.review.frozenPrintRequest(id: UUID(), intent: XCTUnwrap(f.store.printReview).intent)
        f.persistence.state.attempt = .init(configuration: f.configuration, request: request, job: f.api.job(request, state: .uncertain))
        let bytes = try StudioControllerCoding.encoder().encode(f.persistence.state)
        XCTAssertNil(try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self, from: bytes).attempt?.printConfirmation)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence, makeClient: { _, _ in f.api },
            now: { f.clock.date }, uptime: { f.clock.uptime }, clientIdentity: identity)
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        f.api.lookupJob = supervisedPrintJob(f, request: request, proof: proof, state: .succeeded)
        await restored.reconcile()
        XCTAssertNotNil(restored.attempt); XCTAssertEqual(restored.lastJob?.state, .uncertain)
        XCTAssertEqual(f.api.submissions.count, 1)
    }

    func testSupervisedPrintOwnerEnrollmentPreservesNullReviewPairingAndRejectsPresentMismatch() async throws {
        let (f, folder, package, identity, proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let intent = try XCTUnwrap(f.store.printReview).intent
        var fields = proof.review.fields; fields["paired_client_id"] = .null
        fields["blockers"] = .array([.string("material_mapping_unqualified"), .string("paired_client_unqualified")])
        let nullPairing = try StudioControllerPrintReview(fields: fields)
        XCTAssertEqual(nullPairing.reference, proof.review.reference)
        XCTAssertNil(nullPairing.pairedClientID)
        XCTAssertTrue(proof.readiness.matches(intent, review: nullPairing, stageRequestID: proof.readiness.stageRequestID, clientInstanceID: identity.id))
        f.api.reviewCreateHandler = { _ in nullPairing }
        await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertEqual(f.store.printReview?.review, nullPairing)
        XCTAssertTrue(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
        fields["paired_client_id"] = .string(UUID().uuidString.lowercased())
        let mismatch = try StudioControllerPrintReview(fields: fields)
        XCTAssertFalse(proof.readiness.matches(intent, review: mismatch, stageRequestID: proof.readiness.stageRequestID, clientInstanceID: identity.id))
        XCTAssertFalse(proof.readiness.matches(intent, review: nullPairing, stageRequestID: proof.readiness.stageRequestID, clientInstanceID: UUID()))
    }

    func testSupervisedPrintReadinessStrictSchemaExpiryAndAbsentGateFailClosed() async throws {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        for key in proof.readiness.fields.keys {
            var fields = proof.readiness.fields; fields.removeValue(forKey: key)
            XCTAssertThrowsError(try StudioControllerSupervisedPrintReadiness(fields: fields), key)
        }
        for (key, value): (String, StudioControllerValue) in [("extra", .bool(true)), ("qualified", .string("true")), ("source", .string("metadata_review")), ("expires_at", .string(printDate(f.clock.date.addingTimeInterval(16))))] {
            var fields = proof.readiness.fields; fields[key] = value
            XCTAssertThrowsError(try StudioControllerSupervisedPrintReadiness(fields: fields), key)
        }
        f.api.report = f.report(state: "unknown", cloud: nil)
        await f.store.refresh(); XCTAssertFalse(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
        var fields = proof.readiness.fields; fields["qualified"] = .bool(false)
        f.api.report = f.report(supervisedPrint: try .init(fields: fields))
        await f.store.refresh(); XCTAssertFalse(f.store.canSend(.print))
        f.api.report = f.report(supervisedPrint: proof.readiness)
        f.clock.date = f.clock.date.addingTimeInterval(15)
        await f.store.refresh(); XCTAssertFalse(f.store.canSend(.print))
        let statusData = try JSONSerialization.data(withJSONObject: ["api_version": 1, "controller_id": f.api.controllerID.uuidString,
            "session_id": f.api.sessionID.uuidString, "worker": ["connected": true, "heartbeat_age_seconds": 1], "capabilities": [:]])
        XCTAssertNil(try StudioControllerCoding.decoder().decode(StudioControllerStatus.self, from: statusData).supervised_print)
    }

    func testApprovedChoicesAllowFortyFiveSecondReadThenFortySecondCheckBeforeOnePrint() async throws {
        let (f, folder, package, identity, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        defer { try? FileManager.default.removeItem(at: folder) }
        f.clock.date += 45; f.clock.uptime += 45
        XCTAssertFalse(f.store.canSend(.print))
        XCTAssertTrue(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.api.report = f.report(capabilities: ["supervised_print_check": true], state: "unknown", cloud: nil)
        f.api.approvedRefreshHandler = { intent, approved, client in
            XCTAssertEqual(approved, proof.review.reference); XCTAssertEqual(client, identity.id)
            XCTAssertTrue(proof.review.matches(intent))
            f.clock.date += 40; f.clock.uptime += 40
            f.api.report = f.report(capabilities: ["supervised_print_check": true], state: "unknown", cloud: nil)
            var gate = proof.readiness.fields
            gate["observed_at"] = .string(self.printDate(f.clock.date.addingTimeInterval(-11)))
            gate["expires_at"] = .string(self.printDate(f.clock.date.addingTimeInterval(4)))
            return .init(review: proof.review, supervisedPrint: try .init(fields: gate), readinessBlocker: nil)
        }
        f.api.submitHandler = { f.api.job($0, state: .accepted) }
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        XCTAssertEqual(f.api.approvedRefreshes, [proof.review.reference])
        XCTAssertEqual(f.api.submissions.count, 2); XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.reviewCreates.count, 1)
        XCTAssertEqual(f.store.printReview?.review, proof.review)
        XCTAssertEqual(f.store.attempt?.request.print_review, proof.review.reference)
        XCTAssertEqual(f.store.attempt?.printConfirmation?.review, proof.review)
        XCTAssertTrue(f.store.attempt?.printConfirmation?.readiness.isFresh(at: f.clock.date) == true)
    }

    func testLongPrintApprovalCannotBorrowReplacementOrStaleModelSession() async throws {
        for guarded in [false, true] {
            for replacement in [false, true] {
                let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
                defer { try? FileManager.default.removeItem(at: folder) }
                let capability = guarded ? "supervised_dispatch_authorize" : "supervised_print_check"
                f.api.report = f.report(capabilities: [capability: true], state: "unknown", cloud: nil)
                await f.store.refresh()
                f.clock.date += 45; f.clock.uptime += 45
                let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
                f.api.report = f.report(capabilities: [capability: true], state: "unknown", cloud: nil)
                let installLaterReport: () -> Void = {
                    f.clock.date += 40; f.clock.uptime += 40
                    var status = f.report(capabilities: [capability: true], state: "unknown", cloud: nil,
                                          observedOffset: replacement ? 0 : -40)
                    if replacement {
                        let subscription = UUID()
                        let serial = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
                        status.printer_model_subscription = .init(session_id: subscription, printer_serial_sha256: serial,
                            subscribed_at: f.clock.date.addingTimeInterval(-1), unqualified_observed: false)
                        status.printer_model_evidence = .init(session_id: subscription, printer_serial_sha256: serial,
                            printer_type: "O1C2", product_name: nil, observed_at: f.clock.date)
                    }
                    f.api.report = status
                }
                if guarded {
                    f.api.authorizationHandler = { _, _, _ in
                        installLaterReport()
                        return try self.guardedAuthorization(f, proof: proof)
                    }
                } else {
                    f.api.approvedRefreshHandler = { _, _, _ in
                        installLaterReport()
                        var gate = proof.readiness.fields
                        gate["observed_at"] = .string(self.printDate(f.clock.date.addingTimeInterval(-11)))
                        gate["expires_at"] = .string(self.printDate(f.clock.date.addingTimeInterval(4)))
                        return .init(review: proof.review, supervisedPrint: try .init(fields: gate), readinessBlocker: nil)
                    }
                }
                let readsBefore = f.api.statusCallCount
                await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
                XCTAssertGreaterThanOrEqual(f.api.statusCallCount, readsBefore + 2, "Both initial and final current-status checks occur")
                XCTAssertEqual(f.api.submissions.count, 1, "Neither stale state nor a replacement subscription may authorize print")
                XCTAssertNil(f.store.attempt)
            }
        }
    }

    func testLongApprovalRequiresSameModelWithinAuthenticatedSubscription() async throws {
        for guarded in [false, true] {
            for changedModel in [false, true] {
                let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
                defer { try? FileManager.default.removeItem(at: folder) }
                let capability = guarded ? "supervised_dispatch_authorize" : "supervised_print_check"
                f.api.report = f.report(capabilities: [capability: true], state: "unknown", cloud: nil)
                await f.store.refresh()
                f.clock.date += 45; f.clock.uptime += 45
                let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
                f.api.report = f.report(capabilities: [capability: true], state: "unknown", cloud: nil)
                let installReport: () -> Void = {
                    f.clock.date += 40; f.clock.uptime += 40
                    var status = f.report(capabilities: [capability: true], state: "unknown", cloud: nil)
                    let subscription = status.printer_model_subscription!
                    status.printer_model_evidence = .init(session_id: subscription.session_id,
                        printer_serial_sha256: subscription.printer_serial_sha256,
                        printer_type: changedModel ? "C12" : "O1C2", product_name: nil, observed_at: f.clock.date)
                    f.api.report = status
                }
                if guarded {
                    f.api.authorizationHandler = { _, _, _ in
                        installReport()
                        return try self.guardedAuthorization(f, proof: proof)
                    }
                } else {
                    f.api.approvedRefreshHandler = { _, _, _ in
                        installReport()
                        var gate = proof.readiness.fields
                        gate["observed_at"] = .string(self.printDate(f.clock.date))
                        gate["expires_at"] = .string(self.printDate(f.clock.date.addingTimeInterval(4)))
                        return .init(review: proof.review, supervisedPrint: try .init(fields: gate), readinessBlocker: nil)
                    }
                }
                f.api.submitHandler = { f.api.job($0, state: .accepted) }
                let before = f.api.submissions.count
                await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
                XCTAssertEqual(f.api.submissions.count - before, changedModel ? 0 : 1,
                               "A new equivalent observation stays valid; a different supported model must require a new review")
                if changedModel { XCTAssertNil(f.store.attempt) }
                else { XCTAssertNotNil(f.store.attempt) }
            }
        }
    }

    func testApprovedChoiceCheckRejectsChangedReplyAndCancellationWithoutPhysicalPOST() async throws {
        for change in ["choices", "background", "revision", "expired", "lost_reply", "owner_absent"] {
            let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
            defer { try? FileManager.default.removeItem(at: folder) }
            let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
            var revision: UInt64 = 7
            f.api.approvedRefreshHandler = { _, _, _ in
                await Task.yield()
                var review = proof.review
                switch change {
                case "choices": review = try .init(fields: controllerReviewChanging(review.fields, object: "options", key: "timelapse", value: .bool(true)))
                case "background": f.store.enteredBackground()
                case "revision": revision = 8
                case "expired": f.clock.date += 120; f.clock.uptime += 120
                case "lost_reply": throw URLError(.networkConnectionLost)
                case "owner_absent": return .init(review: review, supervisedPrint: nil, readinessBlocker: "owner_supervised_readiness_unavailable")
                default: break
                }
                return .init(review: review, supervisedPrint: proof.readiness, readinessBlocker: nil)
            }
            await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { revision })
            XCTAssertEqual(f.api.approvedRefreshes.count, 1, change)
            XCTAssertEqual(f.api.submissions.count, 1, change); XCTAssertNil(f.store.attempt, change)
            XCTAssertEqual(f.store.printReview?.review, proof.review, change)
            if change == "owner_absent" { XCTAssertTrue(f.store.message?.contains("nothing was sent") == true) }
        }
    }

    func testApprovedFreshGateCannotSurviveMonotonicExpiryWithWallRollbackAcrossHash() async throws {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        defer { try? FileManager.default.removeItem(at: folder) }
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.api.approvedRefreshHandler = { _, _, _ in
            var fields = proof.readiness.fields
            fields["observed_at"] = .string(self.printDate(f.clock.date.addingTimeInterval(-11)))
            fields["expires_at"] = .string(self.printDate(f.clock.date.addingTimeInterval(4)))
            var reads = 0
            f.clock.onUptimeRead = {
                reads += 1
                if reads == 2 {
                    f.clock.onUptimeRead = nil
                    f.clock.uptime += 5; f.clock.date -= 5
                }
            }
            return .init(review: proof.review, supervisedPrint: try .init(fields: fields), readinessBlocker: nil)
        }
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        XCTAssertEqual(f.api.approvedRefreshes.count, 1)
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertNil(f.store.attempt)
        XCTAssertEqual(f.store.printReview?.review, proof.review)
    }

    private func printTrackingFixture(_ job: StudioControllerJob, acknowledgement: UUID? = nil, phase: String = "printing") throws -> StudioControllerJob {
        guard case .object(var result)? = job.result, case .object(var d)? = result["details"],
              case .object(let outcome)? = d["outcome"], case .string(let filename)? = outcome["staged_filename"] else { throw StudioControllerError.invalidResponse }
        let sentText: String
        guard case .string(let text)? = d["send_attempted_at"] else { throw StudioControllerError.invalidResponse }; sentText = text
        let format = ISO8601DateFormatter(); format.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        let sent = try XCTUnwrap(format.date(from: sentText))
        func sample(_ time: Date, name: String, phase: String) -> [String: StudioControllerValue] {
            ["schema_version":.integer(1),"observation_id":.string(UUID().uuidString.lowercased()),
             "serial_sha256":d["serial_sha256"]!,"process_id":d["process_id"]!,"process_started_at":d["process_started_at"]!,
             "observed_at":.string(printDate(time)),"staged_filename":.string(name),"phase":.string(phase)]
        }
        let baseline = sample(sent.addingTimeInterval(-1),name:"Previous Benchy.3mf",phase:"finished")
        if acknowledgement == nil { d["task_baseline"] = .object(baseline); result["details"] = .object(d) }
        let first = sample(sent.addingTimeInterval(2),name:filename,phase:phase)
        let last = acknowledgement == nil ? sample(sent.addingTimeInterval(4),name:filename,phase:phase) : first
        var fields: [String: StudioControllerValue] = ["schema_version":.integer(1),"receipt_id":.string((acknowledgement ?? UUID()).uuidString.lowercased()),
            "job_id":.string(job.id.uuidString.lowercased()),"controller_id":d["controller_id"]!,"printer_id":.string(job.printer_id),
            "job_fingerprint":.string(String(repeating:"a",count:64)),"stage_request_id":d["stage_request_id"]!,
            "artifact":d["artifact"]!,"print_review":d["print_review"]!,"client_instance_id":d["client_instance_id"]!,
            "historical_outcome":.string("unknown"),"source":.string("connect_device_ui"),"recorded_at":last["observed_at"]!,
            "first":.object(first),"last":.object(last),"kind":.string(acknowledgement == nil ? "connect_task_transition" : "owner_acknowledged_unknown")]
        if acknowledgement == nil { fields["baseline"] = .object(baseline) }
        else { fields["previous_job_stopped"] = .bool(true); fields["no_retry_confirmed"] = .bool(true) }
        let receipt = StudioControllerPrintReceipt(fields:fields)
        return .init(id:job.id,kind:job.kind,printer_id:job.printer_id,state:job.state,artifact_id:job.artifact_id,parameters:job.parameters,
            created_at:job.created_at,expires_at:job.expires_at,result:.object(result),error:job.error,print_review:job.print_review,
            mode:job.mode,dispatch_authorization:job.dispatch_authorization,print_observation:acknowledgement == nil ? receipt : nil,
            print_resolution:acknowledgement == nil ? nil : receipt)
    }

    func testPrintTrackingReceiptBindsExactFileAndPhaseWithoutRewritingSend() async throws {
        let (f,folder,package,_,proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at:folder) }
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package:package,plateIndex:1,currentRevision:7))
        await f.store.submitPrint(package:package,plateIndex:1,confirmation:confirmation,currentRevision:{7})
        let request = try XCTUnwrap(f.store.attempt?.request)
        let original = supervisedPrintJob(f,request:request,proof:proof,state:.uncertain)
        let reported = try printTrackingFixture(original)
        XCTAssertTrue(try XCTUnwrap(reported.print_observation).matches(reported))
        XCTAssertEqual(f.printUsage.milestones, [.printAttempt])
        XCTAssertTrue(f.printUsage.events.isEmpty, "Staging, dispatch and missing replies cannot establish a start")
        f.api.lookupJob = reported;await f.store.reconcile()
        XCTAssertEqual(f.store.lastJob?.state,.uncertain);XCTAssertNotNil(f.store.attempt)
        XCTAssertEqual(f.store.printState,.taskStarted);XCTAssertEqual(f.api.submissions.count,2)
        await f.store.reconcile()
        XCTAssertEqual(f.printUsage.events, [.printStarted])
        XCTAssertEqual(f.printUsage.keys, [request.id.uuidString])
        XCTAssertEqual(f.printUsage.routes, [.unknown])
        let data = try StudioControllerCoding.encoder().encode(reported)
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        var receipt = try XCTUnwrap(wire["print_observation"] as? [String:Any])
        var last = try XCTUnwrap(receipt["last"] as? [String:Any]);last["staged_filename"] = "stage-" + UUID().uuidString.lowercased() + ".gcode.3mf"
        receipt["last"] = last;wire["print_observation"] = receipt
        XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerJob.self,from:JSONSerialization.data(withJSONObject:wire)))
    }

    func testStoppedPrintAcknowledgmentLostReplyRecoversByGETAndPreservesHistory() async throws {
        let (f,folder,package,identity,proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at:folder) }
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package:package,plateIndex:1,currentRevision:7))
        await f.store.submitPrint(package:package,plateIndex:1,confirmation:confirmation,currentRevision:{7})
        let request = try XCTUnwrap(f.store.attempt?.request)
        let original = supervisedPrintJob(f,request:request,proof:proof,state:.uncertain)
        f.api.lookupJob = original;await f.store.reconcile()
        f.api.printAcknowledgmentHandler = { id, consent in
            XCTAssertEqual(id,request.id);XCTAssertNotNil(f.persistence.state.printAcknowledgmentPending)
            f.api.lookupJob = try self.printTrackingFixture(original,acknowledgement:consent.acknowledgment_id,phase:"failed")
            throw StudioControllerError.unavailable
        }
        await f.store.acknowledgeStoppedPrint();XCTAssertNotNil(f.store.attempt)
        XCTAssertTrue(f.store.blocksInformationalPrompt, "Lost acknowledgment still needs reconciliation")
        await f.store.reconcile()
        XCTAssertNil(f.store.attempt);XCTAssertEqual(f.store.resolvedPrintHistory.count,1)
        XCTAssertEqual(f.store.resolvedPrintHistory[0].job?.result,original.result)
        XCTAssertEqual(f.store.lastJob?.state,.uncertain);XCTAssertNil(f.store.printReview)
        XCTAssertEqual(f.api.submissions.count,2);XCTAssertEqual(f.api.uploads.count,1)
        let restored = StudioControllerStore(credentials:f.credentials,persistence:f.persistence,makeClient:{_,_ in f.api},
            now:{f.clock.date},uptime:{f.clock.uptime},clientIdentity:identity)
        XCTAssertNil(restored.attempt);XCTAssertEqual(restored.resolvedPrintHistory.count,1)
        XCTAssertFalse(restored.blocksInformationalPrompt, "An archived resolution must not strand consent or the reminder")
    }

    func testMissingPrintOutcomeAcknowledgmentRequiresSavedGuardedBinding() async throws {
        for changed in ["none", "stage", "serial"] {
            let (f,folder,attempt) = try await queuedGuardedFixture(previous:.uncertain)
            defer { try? FileManager.default.removeItem(at:folder) }
            let original = try XCTUnwrap(attempt.job), binding = try XCTUnwrap(attempt.guardedPrint)
            let auth = binding.authorization.fields
            f.api.printAcknowledgmentHandler = { _, consent in
                let serial = try XCTUnwrap(binding.review.target["serial"])
                guard case .string(let serialText) = serial else { throw StudioControllerError.invalidResponse }
                let stage = changed == "stage" ? UUID() : binding.authorization.stageRequestID
                let sample: [String:StudioControllerValue] = ["schema_version":.integer(1),"observation_id":.string(UUID().uuidString.lowercased()),
                    "serial_sha256":.string(changed == "serial" ? String(repeating:"f",count:64) : StudioControllerConfiguration.sha256(Data(serialText.utf8))),
                    "process_id":.integer(123),"process_started_at":.integer(1),"observed_at":.string(self.printDate(f.clock.date)),
                    "staged_filename":.string("stage-"+stage.uuidString.lowercased()+".gcode.3mf"),"phase":.string("failed")]
                let fields: [String:StudioControllerValue] = ["schema_version":.integer(1),"receipt_id":.string(consent.acknowledgment_id.uuidString.lowercased()),
                    "job_id":.string(original.id.uuidString.lowercased()),"controller_id":auth["controller_id"]!,"printer_id":.string(original.printer_id),
                    "job_fingerprint":.string(String(repeating:"a",count:64)),"stage_request_id":.string(stage.uuidString.lowercased()),
                    "artifact":auth["artifact"]!,"print_review":auth["print_review"]!,"client_instance_id":auth["client_instance_id"]!,
                    "historical_outcome":.string("unknown"),"source":.string("connect_device_ui"),"recorded_at":sample["observed_at"]!,
                    "first":.object(sample),"last":.object(sample),"kind":.string("owner_acknowledged_unknown"),
                    "previous_job_stopped":.bool(true),"no_retry_confirmed":.bool(true)]
                let job = StudioControllerJob(id:original.id,kind:original.kind,printer_id:original.printer_id,state:original.state,
                    artifact_id:original.artifact_id,parameters:original.parameters,created_at:original.created_at,expires_at:original.expires_at,
                    result:nil,error:original.error,print_review:original.print_review,mode:original.mode,dispatch_authorization:original.dispatch_authorization,
                    print_resolution:.init(fields:fields))
                return try StudioControllerCoding.decoder().decode(StudioControllerJob.self,from:StudioControllerCoding.encoder().encode(job))
            }
            await f.store.acknowledgeStoppedPrint()
            if changed == "none" {
                XCTAssertNil(f.store.attempt);XCTAssertEqual(f.store.resolvedPrintHistory.count,1)
                XCTAssertNil(f.store.resolvedPrintHistory.first?.job?.result)
                XCTAssertNil(f.store.resolvedPrintHistory.first?.job?.recovered_print_result)
            } else {
                XCTAssertEqual(f.store.attempt,attempt);XCTAssertTrue(f.store.resolvedPrintHistory.isEmpty)
            }
            XCTAssertEqual(f.api.submissions.filter { $0.kind == .print }.count,1)
        }
    }

    func testPrintLedgerRestoresLegacyMillisecondLossWithoutChangingOutcomeOrResending() async throws {
        let (f,folder,package,identity,proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at:folder) }
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package:package,plateIndex:1,currentRevision:7))
        await f.store.submitPrint(package:package,plateIndex:1,confirmation:confirmation,currentRevision:{7})
        var attempt = try XCTUnwrap(f.store.attempt)
        let original = try StudioControllerCoding.decoder().decode(StudioControllerJob.self,from:StudioControllerCoding.encoder().encode(
            supervisedPrintJob(f,request:attempt.request,proof:proof,state:.uncertain)))
        let precise = StudioControllerJob(id:original.id,kind:original.kind,printer_id:original.printer_id,state:original.state,
            artifact_id:original.artifact_id,parameters:original.parameters,created_at:original.created_at.addingTimeInterval(0.125),
            expires_at:original.expires_at.addingTimeInterval(0.625),result:original.result,error:original.error,print_review:original.print_review)
        attempt.job = precise
        var state = f.persistence.state;state.attempt = attempt;state.jobDatesPreserveMilliseconds = true
        let file = folder.appendingPathComponent("print-history.json"),disk = StudioControllerFilePersistence(url:file)
        try disk.save(state);XCTAssertEqual(try disk.read().attempt?.job?.created_at,precise.created_at)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [String:Any])
        var savedAttempt = try XCTUnwrap(json["attempt"] as? [String:Any]);var savedJob = try XCTUnwrap(savedAttempt["job"] as? [String:Any])
        let seconds = ISO8601DateFormatter()
        savedJob["created_at"] = seconds.string(from:precise.created_at);savedJob["expires_at"] = seconds.string(from:precise.expires_at)
        savedAttempt["job"] = savedJob;json["attempt"] = savedAttempt;json.removeValue(forKey:"jobDatesPreserveMilliseconds")
        try JSONSerialization.data(withJSONObject:json).write(to:file)
        let restored = StudioControllerStore(credentials:f.credentials,persistence:disk,makeClient:{_,_ in f.api},now:{f.clock.date},uptime:{f.clock.uptime},clientIdentity:identity)
        await restored.connect(configuration:f.configuration,token:"synthetic-controller-token",remember:false)
        f.api.lookupJob = precise;await restored.reconcile()
        XCTAssertEqual(restored.lastJob?.created_at,precise.created_at)
        XCTAssertEqual(try disk.read().attempt?.job?.expires_at,precise.expires_at)
        XCTAssertEqual(restored.lastJob?.result,original.result);XCTAssertEqual(f.api.submissions.count,2)
    }

    func testNewLostPrintReplyDoesNotInheritPreviousPrintProgressAfterRestart() async throws {
        let (f,folder,package,identity,proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at:folder) }
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package:package,plateIndex:1,currentRevision:7))
        await f.store.submitPrint(package:package,plateIndex:1,confirmation:confirmation,currentRevision:{7})
        var archived = try XCTUnwrap(f.store.attempt)
        let original = supervisedPrintJob(f,request:archived.request,proof:proof,state:.uncertain)
        let started = try printTrackingFixture(original)
        let stopped = try printTrackingFixture(started,acknowledgement:UUID(),phase:"failed")
        archived.job = .init(id:stopped.id,kind:stopped.kind,printer_id:stopped.printer_id,state:stopped.state,
            artifact_id:stopped.artifact_id,parameters:stopped.parameters,created_at:stopped.created_at,expires_at:stopped.expires_at,
            result:stopped.result,error:stopped.error,print_review:stopped.print_review,print_observation:started.print_observation,print_resolution:stopped.print_resolution)
        let old = archived.request
        let new = StudioControllerRequest(id:UUID(),kind:.print,controller_id:old.controller_id,session_id:old.session_id,
            printer_id:old.printer_id,parameters:old.parameters,artifact_id:old.artifact_id,print_review:old.print_review)
        f.persistence.state.resolvedPrintHistory = [archived]
        f.persistence.state.attempt = nil
        let resolved = StudioControllerStore(credentials:f.credentials,persistence:f.persistence,makeClient:{_,_ in f.api},
            now:{f.clock.date},uptime:{f.clock.uptime},clientIdentity:identity)
        XCTAssertEqual(resolved.printState, .taskStarted)
        XCTAssertFalse(resolved.blocksInformationalPrompt, "The resolved record retains its original start observation")
        f.persistence.state.attempt = .init(configuration:f.configuration,request:new,job:nil,printConfirmation:proof)
        let restored = StudioControllerStore(credentials:f.credentials,persistence:f.persistence,makeClient:{_,_ in f.api},
            now:{f.clock.date},uptime:{f.clock.uptime},clientIdentity:identity)
        XCTAssertEqual(restored.attempt?.request.id,new.id);XCTAssertNil(restored.lastJob)
        XCTAssertEqual(restored.printState,.uncertain)
        XCTAssertTrue(restored.blocksInformationalPrompt)
    }

    func testStoppedPrintHistorySaveFailureRetainsBlockingAttempt() async throws {
        let (f,folder,package,_,proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at:folder) }
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package:package,plateIndex:1,currentRevision:7))
        await f.store.submitPrint(package:package,plateIndex:1,confirmation:confirmation,currentRevision:{7})
        let request = try XCTUnwrap(f.store.attempt?.request)
        let original = supervisedPrintJob(f,request:request,proof:proof,state:.uncertain)
        f.api.lookupJob = original;await f.store.reconcile()
        f.api.printAcknowledgmentHandler = { _,consent in
            f.persistence.failWrites = true
            return try self.printTrackingFixture(original,acknowledgement:consent.acknowledgment_id,phase:"failed")
        }
        await f.store.acknowledgeStoppedPrint()
        XCTAssertNotNil(f.store.attempt);XCTAssertTrue(f.store.resolvedPrintHistory.isEmpty)
        XCTAssertFalse(f.store.canSend(.print));XCTAssertEqual(f.api.submissions.count,2)
    }

    private func printDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
    func testGuardedPrintPreserves45SecondReadAndExactOriginalChoicesBeforeOnePOST() async throws {
        let (f, folder, package, identity, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        defer { try? FileManager.default.removeItem(at: folder) }
        f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true], state: "unknown", cloud: nil)
        await f.store.refresh()
        f.clock.date += 45; f.clock.uptime += 45
        f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true], state: "unknown", cloud: nil)
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertTrue(confirmation.summary.rows.contains { $0.label == "Nozzle" && $0.value == "Right · Standard · 0.4 mm" })
        XCTAssertTrue(confirmation.summary.rows.contains { $0.label == "Package" && $0.value.contains(String(package.archiveSHA256.prefix(8))) })
        f.api.authorizationHandler = { intent, approved, client in
            XCTAssertEqual(approved, proof.review); XCTAssertEqual(client, identity.id); XCTAssertTrue(approved.matches(intent))
            f.clock.date += 40; f.clock.uptime += 40
            f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true], state: "unknown", cloud: nil)
            return try self.guardedAuthorization(f, proof: proof)
        }
        f.api.submitHandler = { request in
            XCTAssertEqual(f.persistence.state.attempt?.request, request)
            XCTAssertEqual(f.persistence.state.attempt?.guardedPrint?.review, proof.review)
            XCTAssertEqual(f.store.printState, .submitting)
            await Task.yield()
            XCTAssertEqual(f.store.printState, .submitting)
            return f.api.job(request, state: .accepted)
        }
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        XCTAssertEqual(f.api.authorizationRequests, [proof.review.reference]); XCTAssertTrue(f.api.approvedRefreshes.isEmpty)
        XCTAssertEqual(f.api.submissions.count, 2); XCTAssertEqual(f.api.uploads.count, 1); XCTAssertEqual(f.api.reviewCreates.count, 1)
        XCTAssertEqual(f.store.attempt?.request.mode, "guarded_dispatch"); XCTAssertNotNil(f.store.attempt?.guardedPrint)
        XCTAssertNil(f.store.attempt?.printConfirmation); XCTAssertEqual(f.store.printState, .queued)
    }
    func testGuardedAuthorizationAbsentOrChangedBindingNeverSubmitsPrint() async throws {
        for change in ["absent", "stage", "client", "choices", "background", "revision", "expired", "lost"] {
            let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
            defer { try? FileManager.default.removeItem(at: folder) }
            f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true], state: "unknown", cloud: nil)
            await f.store.refresh()
            let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
            var revision: UInt64 = 7
            f.api.authorizationHandler = { _, _, _ in
                if change == "absent" { return try .init(review: proof.review, dispatchAuthorization: nil, authorizationBlocker: "owner_supervised_readiness_unavailable") }
                if change == "background" { f.store.enteredBackground() }
                if change == "revision" { revision = 8 }
                if change == "expired" { f.clock.date += 121; f.clock.uptime += 121 }
                if change == "lost" { throw URLError(.networkConnectionLost) }
                let response = try self.guardedAuthorization(f, proof: proof)
                if change == "choices" {
                    let changed = try StudioControllerPrintReview(fields: controllerReviewChanging(proof.review.fields, object: "options", key: "timelapse", value: .bool(true)))
                    return try .init(review: changed, dispatchAuthorization: response.dispatchAuthorization, authorizationBlocker: nil)
                }
                if change == "stage" || change == "client" {
                    var fields = response.dispatchAuthorization!.fields
                    fields[change == "stage" ? "stage_request_id" : "client_instance_id"] = .string(UUID().uuidString.lowercased())
                    return try .init(review: proof.review, dispatchAuthorization: .init(fields: fields), authorizationBlocker: nil)
                }
                return response
            }
            await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { revision })
            XCTAssertEqual(f.api.submissions.count, 1, change); XCTAssertNil(f.store.attempt, change)
            XCTAssertEqual(f.api.authorizationRequests.count, 1, change)
            if change == "absent" { XCTAssertEqual(f.store.printState, .authorizationUnavailable) }
        }
    }
    func testGuardedLostPOSTPersistsExactBindingAcrossRestartAndOnlyGETsSameUUID() async throws {
        let (f, folder, package, identity, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        defer { try? FileManager.default.removeItem(at: folder) }
        f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true], state: "unknown", cloud: nil)
        await f.store.refresh()
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.api.authorizationHandler = { _, _, _ in try self.guardedAuthorization(f, proof: proof) }
        f.api.submitHandler = { _ in throw URLError(.networkConnectionLost) }
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        let attempt = try XCTUnwrap(f.store.attempt)
        XCTAssertEqual(f.store.printState, .uncertain); XCTAssertNotNil(f.persistence.state.attempt?.guardedPrint)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime }, clientIdentity: identity)
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        f.api.lookupJob = f.api.job(attempt.request, state: .accepted)
        await restored.reconcile()
        XCTAssertEqual(f.api.jobReads, [attempt.request.id]); XCTAssertEqual(f.api.submissions.count, 2)
        XCTAssertEqual(restored.attempt?.guardedPrint, attempt.guardedPrint); XCTAssertEqual(restored.printState, .queued)
        XCTAssertFalse(restored.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
    }
    func testImmutableChoiceAnchorRejectsRollbackBeforeConfirmationAndGETNeverRenewsIt() async throws {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        defer { try? FileManager.default.removeItem(at: folder) }
        f.clock.date -= 1
        XCTAssertNil(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.clock.date += 116; f.clock.uptime += 115
        await f.store.readPrintReview()
        XCTAssertEqual(f.store.printReview?.review, proof.review)
        XCTAssertNotNil(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.clock.date -= 60; f.clock.uptime += 6
        XCTAssertNil(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testPrintChoiceExpiryExplainsExactConfirmationEdgeWithoutRenewingOrSubmitting() async throws {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        defer { try? FileManager.default.removeItem(at: folder) }
        let originalUptime = f.clock.uptime
        f.clock.date += 119.9; f.clock.uptime += 119.9
        XCTAssertTrue(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
        XCTAssertNil(f.store.printUnavailableExplanation(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertNotNil(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.clock.date = proof.review.expiresAt; f.clock.uptime = originalUptime + 120
        XCTAssertFalse(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
        XCTAssertNil(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertEqual(f.store.printState, .notSent)
        XCTAssertEqual(f.store.printExplanation, "Review expired. Review the prepared package again.")
        await f.store.readPrintReview()
        XCTAssertEqual(f.store.printReview?.review, proof.review)
        XCTAssertEqual(f.store.printUnavailableExplanation(package: package, plateIndex: 1, currentRevision: 7),
                       "Review expired. Review the prepared package again.")
        XCTAssertNil(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertEqual(f.api.reviewCreates.count, 1)
        XCTAssertTrue(f.api.authorizationRequests.isEmpty)
    }
    func testPrintChoiceMismatchExplainsSlicePackageAndPlateWithoutChangingSavedChoices() async throws {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        let (otherFolder, otherPackage) = try packageFixture()
        defer { try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: otherFolder) }
        for (candidate, plate, revision, explanation) in [
            (package, 1, UInt64(8), "The slice changed. Prepare the current slice and review it again."),
            (otherPackage, 1, UInt64(7), "The print package changed. Prepare this package and review it again."),
            (package, 2, UInt64(7), "The selected plate changed. Prepare this plate and review it again.")
        ] {
            XCTAssertFalse(f.store.canPrintPreparedPackage(candidate, plateIndex: plate, currentRevision: revision))
            XCTAssertNil(f.store.capturePrintConfirmation(package: candidate, plateIndex: plate, currentRevision: revision))
            XCTAssertEqual(f.store.printExplanation, explanation)
            XCTAssertEqual(f.store.printReview?.review, proof.review)
        }
        XCTAssertTrue(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
        XCTAssertNil(f.store.printUnavailableExplanation(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertEqual(f.api.reviewCreates.count, 1)
        XCTAssertTrue(f.api.authorizationRequests.isEmpty)
    }
    func testValidReviewReplyPersistenceFailureIsReceivedNotSavedAndBlocksPrint() async throws {
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect()
        f.api.submitHandler = { f.api.job($0, state: .succeeded) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        f.api.reviewCreateHandler = { intent in
            f.persistence.failWrites = true
            return try .init(fields: controllerReviewFields(intent: intent, at: f.clock.date))
        }
        await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        XCTAssertEqual(f.store.printReviewState, .receivedNotSaved); XCTAssertNotNil(f.store.printReview?.review)
        XCTAssertNil(f.persistence.state.printReview?.review)
        XCTAssertFalse(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
        XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testServerNoDispatchProofResolvesOnlyOriginalQueuedOrLostReplyAttemptWithoutPOST() async throws {
        for previous: StudioControllerJob.State? in [nil, .accepted] {
            let (f, folder, original) = try await queuedGuardedFixture(previous: previous)
            defer { try? FileManager.default.removeItem(at: folder) }
            let binding = try XCTUnwrap(original.guardedPrint)
            // Queue evidence remains useful after all original approval deadlines.
            f.clock.date += 500; f.clock.uptime += 500
            let terminal = serverNoDispatchJob(f, attempt: original, recordedAt: f.clock.date)
            XCTAssertTrue(terminal.hasValidServerDispatchNotStarted(for: original.request, binding: binding))
            XCTAssertFalse(terminal.hasValidGuardedPrintOutcome(for: original.request, binding: binding))
            let postCount = f.api.submissions.count; f.api.lookupJob = terminal
            await f.store.reconcile(); await f.store.reconcile()
            XCTAssertEqual(f.api.jobReads, [original.request.id]); XCTAssertEqual(f.api.submissions.count, postCount)
            XCTAssertNil(f.store.attempt); XCTAssertNil(f.persistence.state.attempt)
            XCTAssertEqual(f.store.lastJob, terminal)
            XCTAssertEqual(f.store.printState, .notSent)
        }
    }
    func testServerNoDispatchBareFailureStaysUnresolvedAcrossRepeatedExactGET() async throws {
        let (f, folder, original) = try await queuedGuardedFixture(previous: .accepted)
        defer { try? FileManager.default.removeItem(at: folder) }
        f.api.lookupJob = f.api.job(original.request, state: .failed, errorCode: "controller_restarted_before_execution")
        let before = f.api.submissions.count
        await f.store.reconcile(); await f.store.reconcile()
        XCTAssertEqual(f.store.attempt, original); XCTAssertEqual(f.persistence.state.attempt, original)
        XCTAssertEqual(f.api.jobReads, [original.request.id, original.request.id]); XCTAssertEqual(f.api.submissions.count, before)
        XCTAssertEqual(f.store.message, StudioControllerError.invalidResponse.localizedDescription)
    }
    func testServerNoDispatchQueueExpiryNeedsExactDurableProofBeforeSameIDRecovery() async throws {
        for previous: StudioControllerJob.State? in [nil, .accepted] {
            let (f, folder, original) = try await queuedGuardedFixture(previous: previous)
            defer { try? FileManager.default.removeItem(at: folder) }
            f.clock.date += 300.001; f.clock.uptime += 300.001
            let binding = try XCTUnwrap(original.guardedPrint)
            let postCount = f.api.submissions.count
            f.api.lookupJob = f.api.job(original.request, state: .failed, errorCode: "queue_expired")
            await f.store.reconcile()
            XCTAssertEqual(f.store.attempt, original); XCTAssertEqual(f.persistence.state.attempt, original)
            let valid = serverNoDispatchJob(f, attempt: original, recordedAt: f.clock.date, reason: "queue_expired")
            XCTAssertTrue(valid.hasValidServerDispatchNotStarted(for: original.request, binding: binding))
            XCTAssertFalse(serverNoDispatchJob(f, attempt: original, recordedAt: f.clock.date,
                reason: "queue_expired", errorReason: "controller_restarted_before_execution")
                .hasValidServerDispatchNotStarted(for: original.request, binding: binding))
            XCTAssertFalse(serverNoDispatchJob(f, attempt: original, recordedAt: f.clock.date, reason: "worker_timeout")
                .hasValidServerDispatchNotStarted(for: original.request, binding: binding))
            f.api.lookupJob = valid
            await f.store.reconcile(); await f.store.reconcile()
            XCTAssertNil(f.store.attempt); XCTAssertNil(f.persistence.state.attempt)
            XCTAssertEqual(f.store.lastJob, valid); XCTAssertEqual(f.store.printState, .notSent)
            XCTAssertEqual(f.api.jobReads, [original.request.id, original.request.id])
            XCTAssertEqual(f.api.submissions.count, postCount)
        }
    }
    func testServerNoDispatchProofCannotClearClaimedRunningOrUncertainPrint() async throws {
        for previous in [StudioControllerJob.State.awaitingExecution, .running, .uncertain] {
            let (f, folder, original) = try await queuedGuardedFixture(previous: previous)
            defer { try? FileManager.default.removeItem(at: folder) }
            f.api.lookupJob = serverNoDispatchJob(f, attempt: original, recordedAt: f.clock.date)
            let before = f.api.submissions.count
            await f.store.reconcile()
            XCTAssertEqual(f.store.attempt, original, previous.rawValue)
            XCTAssertEqual(f.persistence.state.attempt, original, previous.rawValue)
            XCTAssertEqual(f.api.submissions.count, before)
        }
    }
    func testServerNoDispatchProofRejectsChangedBindingAndHardwareLikeExtraFields() async throws {
        let (f, folder, original) = try await queuedGuardedFixture(previous: .accepted)
        defer { try? FileManager.default.removeItem(at: folder) }
        let binding = try XCTUnwrap(original.guardedPrint)
        let changes: [(String, StudioControllerValue)] = [
            ("job_id", .string(UUID().uuidString.lowercased())), ("controller_id", .string(UUID().uuidString.lowercased())),
            ("session_id", .string(UUID().uuidString.lowercased())), ("client_instance_id", .string(UUID().uuidString.lowercased())),
            ("readiness_id", .string(UUID().uuidString.lowercased())), ("stage_request_id", .string(UUID().uuidString.lowercased())),
            ("printer_id", .string("other-target")), ("artifact", .object([:])), ("print_review", .object([:])),
            ("dispatch_authorization", .object([:])), ("previous_state", .string("running")), ("dispatch_started", .bool(true)),
            ("schema_version", .bool(true)), ("source", .string("hardware")), ("reason", .string("other")),
            ("recorded_at", .string("invalid")), ("recorded_at", .string(printDate(f.clock.date.addingTimeInterval(-1)))),
            ("observed_at", .string(printDate(f.clock.date))), ("execution_authorization", .null), ("send_attempted", .bool(false))]
        for (key, value) in changes {
            let changed = serverNoDispatchJob(f, attempt: original, recordedAt: f.clock.date, changes: [key: value])
            XCTAssertFalse(changed.hasValidServerDispatchNotStarted(for: original.request, binding: binding), key)
        }
        let valid = serverNoDispatchJob(f, attempt: original, recordedAt: f.clock.date)
        XCTAssertFalse(valid.hasValidServerDispatchNotStarted(for: original.request, binding: nil))
        var otherRequest = original.request
        otherRequest = .init(id: UUID(), kind: otherRequest.kind, controller_id: otherRequest.controller_id,
            session_id: otherRequest.session_id, printer_id: otherRequest.printer_id, parameters: otherRequest.parameters,
            artifact_id: otherRequest.artifact_id, print_review: otherRequest.print_review,
            mode: otherRequest.mode, dispatch_authorization: otherRequest.dispatch_authorization)
        XCTAssertFalse(valid.hasValidServerDispatchNotStarted(for: otherRequest, binding: binding))
    }
    func testServerNoDispatchProofSaveFailurePreservesOriginalDurableAttempt() async throws {
        let (f, folder, original) = try await queuedGuardedFixture(previous: .accepted)
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = f.persistence.state; let last = f.store.lastJob
        f.api.lookupJob = serverNoDispatchJob(f, attempt: original, recordedAt: f.clock.date)
        f.persistence.failWrites = true
        await f.store.reconcile()
        XCTAssertEqual(f.store.attempt, original); XCTAssertEqual(f.persistence.state.attempt, before.attempt)
        XCTAssertEqual(f.persistence.state.printReview, before.printReview)
        XCTAssertEqual(f.store.lastJob, last); XCTAssertEqual(f.store.printState, .queued)
        XCTAssertFalse(f.store.canSend(.print)); XCTAssertFalse(f.store.canSend(.setChamberLight))
        XCTAssertEqual(f.api.jobReads, [original.request.id]); XCTAssertEqual(f.api.submissions.filter { $0.kind == .print }.count, 1)
    }
    private func queuedGuardedFixture(previous: StudioControllerJob.State?) async throws ->
        (ControllerStoreFixture, URL, StudioControllerAttempt) {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true], state: "unknown", cloud: nil)
        await f.store.refresh()
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.api.authorizationHandler = { _, _, _ in try self.guardedAuthorization(f, proof: proof) }
        f.api.submitHandler = { request in
            guard let previous else { throw URLError(.networkConnectionLost) }
            return f.api.job(request, state: previous)
        }
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        return (f, folder, try XCTUnwrap(f.store.attempt))
    }
    private func serverNoDispatchJob(_ f: ControllerStoreFixture, attempt: StudioControllerAttempt,
                                     recordedAt: Date, changes: [String: StudioControllerValue] = [:],
                                     reason: String = "controller_restarted_before_execution", errorReason: String? = nil) -> StudioControllerJob {
        let request = attempt.request, binding = attempt.guardedPrint!
        let job = f.api.job(request, state: .failed, errorCode: errorReason ?? reason)
        let auth = binding.authorization
        var details: [String: StudioControllerValue] = ["schema_version": .integer(1), "mode": .string("guarded_dispatch"),
            "source": .string("controller_durable_queue"), "job_id": .string(request.id.uuidString.lowercased()),
            "controller_id": .string(request.controller_id.uuidString.lowercased()), "session_id": .string(request.session_id.uuidString.lowercased()),
            "client_instance_id": .string(auth.clientInstanceID.uuidString.lowercased()), "readiness_id": .string(auth.readinessID.uuidString.lowercased()),
            "printer_id": .string(request.printer_id), "stage_request_id": .string(auth.stageRequestID.uuidString.lowercased()),
            "print_review": auth.fields["print_review"]!, "dispatch_authorization": .object([
                "schema_version": .integer(1), "authorization_id": .string(auth.authorizationID.uuidString.lowercased())]),
            "artifact": .object(auth.artifact), "previous_state": .string("accepted"), "dispatch_started": .bool(false),
            "reason": .string(reason), "recorded_at": .string(printDate(recordedAt))]
        changes.forEach { details[$0.key] = $0.value }
        return .init(id: job.id, kind: job.kind, printer_id: job.printer_id, state: job.state, artifact_id: job.artifact_id,
            parameters: job.parameters, created_at: job.created_at, expires_at: job.expires_at,
            result: .object(["evidence": .string("server_dispatch_not_started"), "details": .object(details)]), error: job.error,
            print_review: job.print_review, mode: job.mode, dispatch_authorization: job.dispatch_authorization)
    }
    private func guardedAuthorization(_ f: ControllerStoreFixture, proof: StudioControllerPrintConfirmationBinding) throws -> StudioControllerPrintAuthorization {
        var fields: [String: StudioControllerValue] = ["schema_version": .integer(1), "source": .string("owner_supervised_dispatch_authorization"),
            "authorization_id": .string(UUID().uuidString.lowercased()), "readiness_id": proof.readiness.fields["readiness_id"]!,
            "client_instance_id": proof.readiness.fields["client_instance_id"]!, "controller_id": proof.readiness.fields["controller_id"]!,
            "session_id": proof.readiness.fields["session_id"]!, "printer_id": proof.readiness.fields["printer_id"]!,
            "stage_request_id": proof.readiness.fields["stage_request_id"]!, "print_review": proof.readiness.fields["print_review"]!,
            "artifact": .object(proof.review.artifact), "issued_at": .string(printDate(f.clock.date)),
            "admission_expires_at": .string(printDate(min(f.clock.date.addingTimeInterval(15), proof.review.expiresAt))),
            "owner_expires_at": .string(printDate(f.clock.date.addingTimeInterval(75))), "review_expires_at": .string(printDate(proof.review.expiresAt))]
        if f.clock.date >= proof.review.expiresAt { fields["issued_at"] = .string(printDate(proof.review.createdAt)) }
        return try .init(review: proof.review, dispatchAuthorization: .init(fields: fields), authorizationBlocker: nil)
    }
    private func supervisedPrintFixture(reviewLifetime: TimeInterval = 15, connectionPollSleep: @escaping @MainActor (TimeInterval) async throws -> Void = { _ in throw CancellationError() }) async throws -> (ControllerStoreFixture, URL, StudioPrintPackage, StudioControllerLocalClientIdentity, StudioControllerPrintConfirmationBinding) {
        let (folder, package) = try packageFixture()
        let identity = try StudioControllerLocalClientIdentity.loadOrCreate(at: folder.appendingPathComponent("client-instance.json"))
        let f = try ControllerStoreFixture(identity: identity, connectionPollSleep: connectionPollSleep); f.enableKnownModelReports(); await f.connect()
        f.api.submitHandler = { f.api.job($0, state: .succeeded) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let stage = try XCTUnwrap(f.api.submissions.first)
        f.api.reviewCreateHandler = { intent in
            var fields = controllerReviewFields(intent: intent, at: f.clock.date)
            fields["paired_client_id"] = .string(identity.id.uuidString.lowercased())
            fields["expires_at"] = .string(self.printDate(f.clock.date.addingTimeInterval(reviewLifetime)))
            fields = controllerReviewChanging(fields, object: "observation", key: "qualified", value: .bool(false))
            fields["blockers"] = .array([.string("material_mapping_unqualified")])
            return try StudioControllerPrintReview(fields: fields)
        }
        await f.store.reviewPreparedPrint(package: package, plateIndex: 1, currentRevision: { 7 })
        let saved = try XCTUnwrap(f.store.printReview), review = try XCTUnwrap(saved.review)
        f.api.reviewLookup = review
        let fields: [String: StudioControllerValue] = ["schema_version": .integer(1), "source": .string("owner_supervised_readiness"), "qualified": .bool(true),
            "readiness_id": .string(UUID().uuidString.lowercased()), "client_instance_id": .string(identity.id.uuidString.lowercased()),
            "controller_id": .string(saved.intent.controller_id.uuidString.lowercased()), "session_id": .string(saved.intent.session_id.uuidString.lowercased()),
            "printer_id": .string(saved.intent.printer_id), "stage_request_id": .string(stage.id.uuidString.lowercased()),
            "print_review": .object(["schema_version": .integer(1), "review_id": .string(review.reference.review_id.uuidString.lowercased()), "review_sha256": .string(review.reference.review_sha256)]),
            "artifact": .object(review.artifact), "observed_at": review.observation["observed_at"]!, "expires_at": .string(printDate(f.clock.date.addingTimeInterval(15)))]
        let readiness = try StudioControllerSupervisedPrintReadiness(fields: fields)
        f.api.report = f.report(state: "unknown", cloud: nil, supervisedPrint: readiness)
        await f.store.refresh()
        XCTAssertTrue(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
        return (f, folder, package, identity, .init(readiness: readiness, review: review))
    }
    private func supervisedPrintJob(_ f: ControllerStoreFixture, request: StudioControllerRequest,
                                    proof: StudioControllerPrintConfirmationBinding, state: StudioControllerJob.State) -> StudioControllerJob {
        let job = f.api.job(request, state: state), date = proof.readiness.observedAt
        let attempted = state != .failed
        let kind = state == .succeeded ? "connect_unique_task_started" : attempted ? "send_outcome_unknown" : "not_sent"
        let details: [String: StudioControllerValue] = ["schema_version": .integer(1), "job_id": .string(request.id.uuidString.lowercased()),
            "readiness_id": proof.readiness.fields["readiness_id"]!, "client_instance_id": proof.readiness.fields["client_instance_id"]!,
            "controller_id": proof.readiness.fields["controller_id"]!, "session_id": proof.readiness.fields["session_id"]!,
            "stage_request_id": proof.readiness.fields["stage_request_id"]!, "print_review": proof.readiness.fields["print_review"]!,
            "artifact": .object(proof.readiness.artifact), "printer_id": .string(request.printer_id),
            "serial_sha256": .string(StudioControllerConfiguration.sha256(Data("synthetic-serial".utf8))),
            "adapter": .object(["id": proof.review.adapter["id"]!, "version": proof.review.adapter["version"]!]),
            "process_id": .integer(12345), "process_started_at": .number(date.timeIntervalSince1970 - 100),
            "send_attempted": .bool(attempted), "send_attempted_at": attempted ? .string(printDate(date)) : .null,
            "observed_at": .string(printDate(date.addingTimeInterval(1))),
            "outcome": .object(["kind": .string(kind), "staged_filename": .string("stage-" + proof.readiness.stageRequestID.uuidString.lowercased() + ".gcode.3mf"),
                "task_state": state == .succeeded ? .string("printing") : .null, "correlation_id": .null])]
        return replacingPrintResult(job, .object(["evidence": .string(state == .succeeded ? "printer_execution_observed" : "print_dispatch_observed"), "details": .object(details)]))
    }
    private func replacingPrintResult(_ job: StudioControllerJob, _ result: StudioControllerValue) -> StudioControllerJob {
        .init(id: job.id, kind: job.kind, printer_id: job.printer_id, state: job.state, artifact_id: job.artifact_id,
            parameters: job.parameters, created_at: job.created_at, expires_at: job.expires_at, result: result, error: job.error, print_review: job.print_review)
    }

    private func packageFixture() throws -> (URL, StudioPrintPackage) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("slice.gcode.3mf"), bytes = Data("synthetic verified package".utf8)
        try bytes.write(to: file)
        let source = String(repeating: "a", count: 40)
        let receipt: [String: Any] = ["schema_version": 1, "structurally_verified": true, "physical_print_qualified": false, "revision": 7, "source_sha": source, "archive_sha256": StudioControllerConfiguration.sha256(bytes), "gcode_sha256": String(repeating: "b", count: 64), "path": file.path]
        return (folder, try StudioPrintPackage(path: file.path, receipt: receipt, expectedRevision: 7, sourceCommit: source))
    }
}

@MainActor private final class ControllerConnectionTestSleep {
    var delays: [TimeInterval] = []
    private var waiter: (id: UUID, continuation: CheckedContinuation<Void, Error>)?
    func sleep(_ seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        XCTAssertNil(waiter)
        delays.append(seconds)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter = (id, $0) }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiter = self.waiter, waiter.id == id else { return }
                self.waiter = nil
                waiter.continuation.resume(throwing: CancellationError())
            }
        }
    }
    func advance() { let pending = waiter; waiter = nil; pending?.continuation.resume() }
    func waitForDelay(_ count: Int) async throws {
        for _ in 0..<1000 {
            if delays.count >= count { return }
            await Task.yield()
        }
        XCTFail("Connection supervision did not reach its bounded sleep")
        throw StudioControllerError.unavailable
    }
    func stop(_ task: Task<Void, Never>) async { task.cancel(); advance(); await task.value }
}

extension StudioControllerStoreTests {
    func testLocalPreauthenticationCollisionFallsThroughOnlyToSavedRemoteHealth() async throws {
        let f = try ControllerStoreFixture(), local = ControllerTestAPI()
        local.healthHandler = { throw StudioControllerPeerError.rejectedBeforeAuthentication }
        var routes: [StudioConnectionRoute] = []
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, configuration, token in
                routes.append(route); XCTAssertEqual(configuration, f.configuration)
                XCTAssertEqual(token, "synthetic-controller-token")
                return route == .local ? local : f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime })
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertEqual(routes, [.local, .remote]); XCTAssertEqual(store.phase, .connected)
        XCTAssertTrue(store.connectionUsesRemoteAccess); XCTAssertEqual(local.invalidationCount, 1)
        XCTAssertEqual(local.healthCallCount, 1); XCTAssertEqual(local.statusCallCount, 0)
        XCTAssertEqual(f.api.healthCallCount, 1); XCTAssertEqual(f.api.statusCallCount, 1)
        XCTAssertEqual(f.persistence.state.configuration, f.configuration)
        XCTAssertEqual(f.credentials.values[f.configuration.credentialAccount], "synthetic-controller-token")
        XCTAssertTrue(local.submissions.isEmpty && f.api.submissions.isEmpty)
        XCTAssertTrue(local.uploads.isEmpty && f.api.uploads.isEmpty)
        store.disconnect()
    }

    func testControllerCollisionMissingRemoteAndRemoteTrustOrAuthRefusalNeverBounce() async throws {
        for failure in [0, 1, 2] {
            let f = try ControllerStoreFixture(), local = ControllerTestAPI()
            local.healthHandler = { throw StudioControllerPeerError.rejectedBeforeAuthentication }
            f.api.healthHandler = {
                if failure == 1 { throw StudioControllerPeerError.rejectedBeforeAuthentication }
                throw StudioControllerError.denied
            }
            var routes: [StudioConnectionRoute] = []
            let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
                makeAutomaticClient: { route, _, _ in
                    routes.append(route)
                    return route == .local ? local : failure == 0 ? nil : f.api
                })
            await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
            await store.maintainConnection()
            XCTAssertEqual(routes, [.local, .remote]); XCTAssertEqual(store.connectionRecovery, .needsAttention)
            XCTAssertEqual(local.healthCallCount, 1); XCTAssertTrue(local.submissions.isEmpty && f.api.submissions.isEmpty)
            XCTAssertNil(f.credentials.values[f.configuration.credentialAccount], "A failed handshake cannot save a new credential")
            store.disconnect()
        }
    }

    func testRetiredCollisionFallbackCannotPublishOrReadStatusAfterExplicitDisconnect() async throws {
        let f = try ControllerStoreFixture(), local = ControllerTestAPI()
        local.healthHandler = { throw StudioControllerPeerError.rejectedBeforeAuthentication }
        var routes: [StudioConnectionRoute] = []
        var pending: CheckedContinuation<(any StudioControllerAPI)?, Error>?
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                routes.append(route)
                if route == .local { return local }
                return try await withCheckedThrowingContinuation { pending = $0 }
            })
        let task = Task { await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true) }
        for _ in 0..<1000 where pending == nil { await Task.yield() }
        let reply = try XCTUnwrap(pending)
        store.disconnect(); reply.resume(returning: f.api); await task.value
        XCTAssertEqual(routes, [.local, .remote]); XCTAssertEqual(store.phase, .disconnected)
        XCTAssertEqual(f.api.invalidationCount, 1); XCTAssertEqual(f.api.healthCallCount, 0)
        XCTAssertEqual(f.api.statusCallCount, 0); XCTAssertTrue(f.api.submissions.isEmpty)
        XCTAssertNil(store.connectionObservationID)
    }

    func testAutomaticControllerRoutesRetainPairingAndWaitForActiveAPIAndExternalOperations() async throws {
        let f = try ControllerStoreFixture(), sleeper = ControllerConnectionTestSleep()
        var routes: [StudioConnectionRoute] = [], localFails = true, idle = false
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, configuration, token in
                XCTAssertEqual(configuration, f.configuration); XCTAssertEqual(token, "synthetic-controller-token")
                routes.append(route)
                if route == .local && localFails { localFails = false; throw URLError(.cannotConnectToHost) }
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime }, connectionPollSleep: { try await sleeper.sleep($0) })
        store.automaticRouteChangeAllowed = { idle }
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertEqual(routes, [.local]); XCTAssertEqual(store.connectionRecovery, .reconnecting)
        let task = Task { await store.maintainConnection() }; try await sleeper.waitForDelay(1)
        XCTAssertEqual(routes, [.local, .remote]); XCTAssertTrue(store.connectionUsesRemoteAccess)
        let saved = f.persistence.state.configuration, identity = f.persistence.state.pairedControllerID
        let tokens = f.credentials.values
        XCTAssertEqual(tokens[f.configuration.credentialAccount], "synthetic-controller-token")
        XCTAssertTrue(store.savedTokenAvailable, "Initial local failure must not discard Remember after authenticated fallback")
        store.requestLocalRouteReevaluation(); sleeper.advance(); try await sleeper.waitForDelay(2)
        XCTAssertEqual(routes.count, 2, "External transfer/watch blocks elective switching")
        idle = true; f.api.hasActiveRequests = true
        sleeper.advance(); try await sleeper.waitForDelay(3)
        XCTAssertEqual(routes.count, 2, "Direct API users, including queries/uploads, retain their client")
        f.api.hasActiveRequests = false
        sleeper.advance(); try await sleeper.waitForDelay(4)
        XCTAssertEqual(routes, [.local, .remote, .local]); XCTAssertFalse(store.connectionUsesRemoteAccess)
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(f.persistence.state.configuration, saved); XCTAssertEqual(f.persistence.state.pairedControllerID, identity)
        XCTAssertEqual(f.credentials.values, tokens)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty); XCTAssertTrue(f.api.reviewCreates.isEmpty)
        store.disconnect(); await sleeper.stop(task)
        let stopped = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { _, _, _ in XCTFail("Explicit Disconnect survives relaunch"); return f.api })
        await stopped.maintainConnection(); XCTAssertNil(stopped.connectionObservationID)
    }

    func testAutomaticControllerRouteTrustAndIdentityFailuresNeverFallThrough() async throws {
        for error in [StudioControllerError.invalidCertificate, .denied, .invalidResponse, .incompatibleAPI] {
            let f = try ControllerStoreFixture(); var routes: [StudioConnectionRoute] = []
            let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
                makeAutomaticClient: { route, _, _ in routes.append(route); throw error })
            await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
            await store.maintainConnection()
            XCTAssertEqual(routes, [.local]); XCTAssertEqual(store.connectionRecovery, .needsAttention)
            XCTAssertTrue(f.api.submissions.isEmpty); store.disconnect()
        }
    }

    func testAutomaticControllerWithoutRemotePairingKeepsLocalBackoffRecovery() async throws {
        let f = try ControllerStoreFixture(), sleeper = ControllerConnectionTestSleep()
        try f.credentials.save("older-synthetic-token", account: f.configuration.credentialAccount)
        var routes: [StudioConnectionRoute] = [], unavailable = true
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                routes.append(route)
                if route == .remote { return nil }
                if unavailable { unavailable = false; throw URLError(.notConnectedToInternet) }
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime }, connectionPollSleep: { try await sleeper.sleep($0) })
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        let task = Task { await store.maintainConnection() }; try await sleeper.waitForDelay(1)
        XCTAssertEqual(routes, [.local, .remote, .local]); XCTAssertFalse(store.connectionUsesRemoteAccess)
        XCTAssertEqual(store.phase, .connected); XCTAssertTrue(f.api.submissions.isEmpty)
        XCTAssertNil(f.credentials.values[f.configuration.credentialAccount], "Remember false is honored after delayed authentication")
        store.disconnect(); await sleeper.stop(task)
    }

    func testRetiredAutomaticRouteFactoryCannotSelectFallbackOrPublishAfterReconnect() async throws {
        let f = try ControllerStoreFixture(); var routes: [StudioConnectionRoute] = [], initial = true
        var remoteReply: CheckedContinuation<(any StudioControllerAPI)?, Error>?
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                routes.append(route)
                if initial { initial = false; throw URLError(.cannotConnectToHost) }
                if route == .remote { return try await withCheckedThrowingContinuation { remoteReply = $0 } }
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime })
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        let retired = Task { await store.maintainConnection() }
        for _ in 0..<1000 where remoteReply == nil { await Task.yield() }
        XCTAssertNotNil(remoteReply)
        store.disconnect()
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        let calls = f.api.healthCallCount
        remoteReply?.resume(returning: nil); await retired.value
        XCTAssertEqual(routes, [.local, .remote, .local], "Retired remote absence must not create a fourth client")
        XCTAssertEqual(f.api.healthCallCount, calls); XCTAssertEqual(store.phase, .connected)
        XCTAssertFalse(store.connectionUsesRemoteAccess); XCTAssertTrue(f.api.submissions.isEmpty)
        store.disconnect()
    }

    func testReturnHomeRejectsChangedPrinterIdentityInsteadOfTryingAnotherRoute() async throws {
        let f = try ControllerStoreFixture(), sleeper = ControllerConnectionTestSleep()
        var routes: [StudioConnectionRoute] = [], initial = true
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                routes.append(route)
                if initial { initial = false; throw URLError(.cannotConnectToHost) }
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime }, connectionPollSleep: { try await sleeper.sleep($0) })
        store.automaticRouteChangeAllowed = { true }
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        let task = Task { await store.maintainConnection() }; try await sleeper.waitForDelay(1)
        let oldPrinter = f.persistence.state.pairedPrinterID
        f.api.report = f.report(printerID: "wrong-printer")
        store.requestLocalRouteReevaluation(); sleeper.advance(); await task.value
        XCTAssertEqual(routes, [.local, .remote, .local]); XCTAssertEqual(store.connectionRecovery, .needsAttention)
        XCTAssertEqual(f.persistence.state.pairedPrinterID, oldPrinter); XCTAssertTrue(f.api.submissions.isEmpty)
        store.disconnect()
    }

    func testConnectionLifecycleUnrememberedSessionResumesAfterBackgroundWithoutSavingToken() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        await f.connect(); let identity = f.store.connectionObservationID
        XCTAssertNotNil(identity); XCTAssertTrue(f.credentials.values.isEmpty)
        f.store.enteredBackground()
        XCTAssertEqual(f.store.phase, .disconnected); XCTAssertEqual(f.store.connectionObservationID, identity)
        let task = Task { await f.store.maintainConnection() }
        try await sleeper.waitForDelay(1)
        XCTAssertEqual(f.store.phase, .connected); XCTAssertTrue(f.store.statusIsFresh)
        XCTAssertEqual(f.api.healthCallCount, 2); XCTAssertEqual(f.api.statusCallCount, 2)
        XCTAssertEqual(f.store.connectionObservationID, identity); XCTAssertTrue(f.credentials.values.isEmpty)
        XCTAssertEqual(f.persistence.state.reconnectAutomatically, false)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        XCTAssertTrue(f.api.reviewCreates.isEmpty); XCTAssertTrue(f.api.authorizationRequests.isEmpty)
        await sleeper.stop(task)
    }

    func testConnectionLifecycleRememberedColdLaunchUsesPairedIdentityWithoutConnectingInInit() async throws {
        let f = try ControllerStoreFixture()
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertEqual(try f.credentials.savedConfiguration(account: f.configuration.credentialAccount), f.configuration)
        let sleeper = ControllerConnectionTestSleep(); var factories = 0
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in factories += 1; return f.api }, now: { f.clock.date }, uptime: { f.clock.uptime },
            connectionPollSleep: { try await sleeper.sleep($0) })
        XCTAssertEqual(factories, 0); XCTAssertEqual(restored.phase, .disconnected)
        XCTAssertNotNil(restored.connectionObservationID)
        XCTAssertEqual(f.persistence.state.pairedControllerID, f.api.controllerID)
        XCTAssertEqual(f.persistence.state.pairedPrinterID, "printer-a")
        let task = Task { await restored.maintainConnection() }; try await sleeper.waitForDelay(1)
        XCTAssertEqual(factories, 1); XCTAssertTrue(restored.statusIsFresh)
        XCTAssertTrue(f.api.submissions.isEmpty); await sleeper.stop(task)
    }

    func testConnectionLifecycleDisconnectSurvivesRelaunchAndStopsForegroundReads() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        let task = Task { await f.store.maintainConnection() }; try await sleeper.waitForDelay(1)
        f.store.disconnect(); let reads = f.api.statusCallCount
        sleeper.advance(); await task.value
        XCTAssertEqual(f.api.statusCallCount, reads); XCTAssertNil(f.store.connectionObservationID)
        XCTAssertEqual(f.store.connectionRecovery, .stopped); XCTAssertEqual(f.persistence.state.reconnectAutomatically, false)
        XCTAssertFalse(f.credentials.values.isEmpty)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in XCTFail("Explicit Disconnect must survive relaunch"); return f.api })
        XCTAssertNil(restored.connectionObservationID); await restored.maintainConnection()
        XCTAssertEqual(restored.phase, .disconnected); XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testConnectionLifecycleTransientHandshakeFailuresBackOffThenRecoverWithoutCommands() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        await f.connect(); f.store.enteredBackground(); var failures = 0
        f.api.healthHandler = {
            if failures < 3 { failures += 1; throw URLError(.networkConnectionLost) }
            return .init(api_version: 1, controller_id: f.api.controllerID, ok: true)
        }
        let task = Task { await f.store.maintainConnection() }
        for count in 1...3 {
            try await sleeper.waitForDelay(count)
            XCTAssertEqual(f.store.phase, .unavailable); XCTAssertFalse(f.store.statusIsFresh)
            XCTAssertEqual(f.store.connectionRecovery, .reconnecting)
            sleeper.advance()
        }
        try await sleeper.waitForDelay(4)
        XCTAssertEqual(sleeper.delays, [1, 2, 5, 5]); XCTAssertEqual(failures, 3)
        XCTAssertEqual(f.store.phase, .connected); XCTAssertTrue(f.store.statusIsFresh)
        XCTAssertEqual(f.api.statusCallCount, 2)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.uploads.isEmpty)
        await sleeper.stop(task)
    }

    func testConnectionLifecyclePersistentOutageCapsBackoffWithoutBusyLoop() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        await f.connect(); f.store.enteredBackground()
        f.api.healthHandler = { throw URLError(.notConnectedToInternet) }
        let task = Task { await f.store.maintainConnection() }
        for count in 1...7 {
            try await sleeper.waitForDelay(count)
            if count < 7 { sleeper.advance() }
        }
        XCTAssertEqual(sleeper.delays, [1, 2, 5, 10, 30, 30, 30])
        XCTAssertEqual(f.api.healthCallCount, 8); XCTAssertFalse(f.store.isBusy)
        XCTAssertTrue(f.api.submissions.isEmpty); await sleeper.stop(task)
    }

    func testConnectionLifecycleTrustAuthorizationAndContractFailuresStopAutomaticRetry() async throws {
        let errors: [Error] = [StudioControllerError.denied, StudioControllerError.invalidCertificate,
            StudioControllerError.incompatibleAPI, StudioControllerError.invalidResponse,
            URLError(.serverCertificateUntrusted), URLError(.secureConnectionFailed)]
        for error in errors {
            let sleeper = ControllerConnectionTestSleep()
            let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
            await f.connect(); f.store.enteredBackground(); f.api.healthHandler = { throw error }
            await f.store.maintainConnection()
            XCTAssertEqual(f.api.healthCallCount, 2); XCTAssertEqual(f.store.connectionRecovery, .needsAttention)
            XCTAssertEqual(f.store.phase, .unavailable); XCTAssertFalse(f.store.statusIsFresh)
            XCTAssertTrue(sleeper.delays.isEmpty); XCTAssertTrue(f.api.submissions.isEmpty)
        }
    }

    func testConnectionLifecycleCannotSilentlySwitchControllerOrPrinterAcrossColdLaunch() async throws {
        for change in ["controller", "printer"] {
            let f = try ControllerStoreFixture()
            await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
            let savedController = f.persistence.state.pairedControllerID
            if change == "controller" {
                let different = UUID()
                f.api.healthHandler = { .init(api_version: 1, controller_id: different, ok: true) }
                f.api.report = f.report(controller: different)
            } else { f.api.report = f.report(printerID: "different-printer") }
            let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
                makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime },
                connectionPollSleep: { _ in XCTFail("Identity mismatch must not retry"); throw CancellationError() })
            await restored.maintainConnection()
            XCTAssertEqual(restored.phase, .unavailable); XCTAssertEqual(restored.connectionRecovery, .needsAttention)
            XCTAssertFalse(restored.statusIsFresh); XCTAssertTrue(f.api.submissions.isEmpty)
            XCTAssertEqual(f.persistence.state.pairedControllerID, savedController)
            XCTAssertEqual(f.persistence.state.pairedPrinterID, "printer-a")
        }
    }

    func testConnectionLifecycleSamePrinterNewSessionRehandshakesAndExpiresOldContext() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        await f.connect(); let oldContext = try XCTUnwrap(f.store.capturePreparationContext())
        let intent = f.store.connectionObservationID, newSession = UUID()
        f.api.report = f.report(session: newSession)
        let task = Task { await f.store.maintainConnection() }; try await sleeper.waitForDelay(1)
        XCTAssertEqual(f.store.phase, .disconnected); XCTAssertFalse(f.store.statusIsFresh)
        XCTAssertEqual(sleeper.delays, [1]); sleeper.advance(); try await sleeper.waitForDelay(2)
        XCTAssertEqual(f.store.phase, .connected); XCTAssertEqual(f.store.status?.session_id, newSession)
        XCTAssertTrue(f.store.statusIsFresh); XCTAssertEqual(f.store.connectionObservationID, intent)
        XCTAssertNotEqual(f.store.capturePreparationContext(), oldContext)
        XCTAssertTrue(f.api.submissions.isEmpty); XCTAssertTrue(f.api.authorizationRequests.isEmpty)
        await sleeper.stop(task)
    }

    func testConnectionLifecycleKeepsUnresolvedCommandAndDoesNotReplayOnRecovery() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        f.enableKnownModelReports(); await f.connect(); f.api.submitError = URLError(.networkConnectionLost)
        await f.store.send(.home); let original = try XCTUnwrap(f.store.attempt)
        f.store.enteredBackground()
        let task = Task { await f.store.maintainConnection() }; try await sleeper.waitForDelay(1)
        XCTAssertEqual(f.store.phase, .connected); XCTAssertTrue(f.store.statusIsFresh)
        XCTAssertEqual(f.store.attempt, original); XCTAssertEqual(f.persistence.state.attempt, original)
        XCTAssertFalse(f.store.canSend(.home)); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertTrue(f.api.jobReads.isEmpty); XCTAssertTrue(f.api.inspections.isEmpty)
        XCTAssertTrue(f.api.authorizationRequests.isEmpty); XCTAssertTrue(f.api.reviewCreates.isEmpty)
        await sleeper.stop(task)
    }

    func testConnectionLifecycleOnlyOneObserverAndStatusLeaseRemainsFresh() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        await f.connect()
        let task = Task { await f.store.maintainConnection() }; try await sleeper.waitForDelay(1)
        let reads = f.api.statusCallCount
        await f.store.maintainConnection(); XCTAssertEqual(f.api.statusCallCount, reads)
        for count in 2...5 {
            f.clock.uptime += 5; f.clock.date += 5; f.api.report = f.report()
            sleeper.advance(); try await sleeper.waitForDelay(count)
            XCTAssertTrue(f.store.statusIsFresh)
        }
        XCTAssertEqual(f.api.healthCallCount, 1); XCTAssertEqual(f.api.statusCallCount, reads + 4)
        XCTAssertEqual(sleeper.delays, [5, 5, 5, 5, 5]); await sleeper.stop(task)
    }

    func testInvitationIgnoresOnlyReadOnlyRefresh() async throws {
        let f = try ControllerStoreFixture(connectionPollSleep: { _ in throw CancellationError() })
        var handshakeBlocked = false
        f.api.statusHandler = {
            handshakeBlocked = f.store.blocksUsageInvitation
            XCTAssertTrue(f.store.blocksInformationalPrompt)
            return f.api.report
        }
        await f.connect()
        XCTAssertTrue(handshakeBlocked, "Initial setup still protects its status read")
        XCTAssertEqual(f.store.phase, .connected)
        var reply: CheckedContinuation<StudioControllerStatus, Error>?
        f.api.statusHandler = { try await withCheckedThrowingContinuation { reply = $0 } }
        let observation = Task { await f.store.maintainConnection() }
        for _ in 0..<1000 where reply == nil { await Task.yield() }
        let pending = try XCTUnwrap(reply)
        XCTAssertTrue(f.store.isBusy)
        XCTAssertFalse(f.store.canYieldAutomaticRoute, "Never relax route or command authority")
        XCTAssertFalse(f.store.blocksUsageInvitation, "A delayed GET must not dismiss a presented invitation")
        XCTAssertFalse(f.store.blocksInformationalPrompt, "A delayed GET must not suppress consent or the reminder")
        f.api.statusHandler = nil
        pending.resume(returning: f.report())
        await observation.value
        XCTAssertFalse(f.store.isBusy)
        XCTAssertFalse(f.store.blocksUsageInvitation)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testConnectionLifecycleRetiredReadCannotOverwriteCachedStatusOrLeaveBusy() async throws {
        let f = try ControllerStoreFixture(); await f.connect(); let initial = f.store.status
        var reply: CheckedContinuation<StudioControllerStatus, Error>?
        f.api.statusHandler = { try await withCheckedThrowingContinuation { reply = $0 } }
        let task = Task { await f.store.maintainConnection() }
        for _ in 0..<1000 where reply == nil { await Task.yield() }
        let pending = try XCTUnwrap(reply)
        f.store.suspendConnectionObservation(); pending.resume(returning: f.report(printerID: "late-wrong-printer"))
        await task.value
        XCTAssertEqual(f.store.status?.controller_id, initial?.controller_id)
        XCTAssertEqual(f.store.status?.session_id, initial?.session_id)
        XCTAssertEqual(f.store.status?.printer?.id, initial?.printer?.id); XCTAssertFalse(f.store.isBusy)
        XCTAssertTrue(f.store.statusIsFresh); XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testConnectionLifecycleUnreadableLedgerAndLegacyTokenMigration() async throws {
        let f = try ControllerStoreFixture(); f.persistence.state.configuration = f.configuration
        f.credentials.values[f.configuration.credentialAccount] = "synthetic-controller-token"
        let legacy = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in XCTFail("Initialization cannot connect"); return f.api })
        XCTAssertNotNil(legacy.connectionObservationID)
        f.persistence.failReads = true
        let broken = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in XCTFail("Unreadable ledger cannot reconnect"); return f.api })
        XCTAssertNil(broken.connectionObservationID); await broken.maintainConnection()
        XCTAssertEqual(f.api.healthCallCount, 0); XCTAssertEqual(f.persistence.saveCalls, 0)
        let json = Data("{}".utf8)
        let saved = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self, from: json)
        XCTAssertNil(saved.reconnectAutomatically); XCTAssertNil(saved.pairedControllerID); XCTAssertNil(saved.pairedPrinterID)
    }

    func testConnectionLifecycleDoesNotOverlapOrReplayAnInFlightCommand() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        f.enableKnownModelReports(); await f.connect(); var reply: CheckedContinuation<StudioControllerJob, Error>?
        f.api.submitHandler = { _ in try await withCheckedThrowingContinuation { reply = $0 } }
        let command = Task { await f.store.send(.home) }
        for _ in 0..<1000 where reply == nil { await Task.yield() }
        let pending = try XCTUnwrap(reply), request = try XCTUnwrap(f.api.submissions.first)
        let reads = f.api.statusCallCount
        let supervision = Task { await f.store.maintainConnection() }; try await sleeper.waitForDelay(1)
        sleeper.advance(); try await sleeper.waitForDelay(2)
        XCTAssertEqual(sleeper.delays, [1, 1]); XCTAssertEqual(f.api.statusCallCount, reads)
        XCTAssertEqual(f.api.submissions.count, 1)
        pending.resume(returning: f.api.job(request, state: .accepted)); await command.value
        sleeper.advance(); try await sleeper.waitForDelay(3)
        XCTAssertEqual(f.api.statusCallCount, reads + 1); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertEqual(f.store.attempt?.request.id, request.id); XCTAssertFalse(f.store.canSend(.home))
        await sleeper.stop(supervision)
    }

    func testConnectionLifecycleManualStatusFailureRecoversWithReadOnlyHandshake() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        await f.connect(); var failures = 0
        f.api.statusHandler = {
            if failures == 0 { failures += 1; throw URLError(.timedOut) }
            return f.report()
        }
        await f.store.refresh()
        XCTAssertEqual(f.store.phase, .unavailable); XCTAssertFalse(f.store.statusIsFresh)
        let task = Task { await f.store.maintainConnection() }; try await sleeper.waitForDelay(1)
        XCTAssertTrue(f.store.statusIsFresh); XCTAssertEqual(f.api.healthCallCount, 2)
        XCTAssertEqual(f.api.statusCallCount, 3); XCTAssertTrue(f.api.submissions.isEmpty)
        await sleeper.stop(task)
    }

    func testConnectionLifecycleRetiredHandshakeCannotReadStatusOrBindItsReply() async throws {
        let f = try ControllerStoreFixture(connectionPollSleep: { _ in throw CancellationError() })
        await f.connect(); f.store.enteredBackground()
        var reply: CheckedContinuation<StudioControllerHealth, Error>?
        f.api.healthHandler = { try await withCheckedThrowingContinuation { reply = $0 } }
        let task = Task { await f.store.maintainConnection() }
        for _ in 0..<1000 where reply == nil { await Task.yield() }
        let pending = try XCTUnwrap(reply), reads = f.api.statusCallCount
        f.store.suspendConnectionObservation()
        pending.resume(returning: .init(api_version: 1, controller_id: f.api.controllerID, ok: true)); await task.value
        XCTAssertEqual(f.api.statusCallCount, reads); XCTAssertFalse(f.store.isBusy)
        XCTAssertFalse(f.store.statusIsFresh); XCTAssertTrue(f.api.submissions.isEmpty)
        f.api.healthHandler = nil
        // Resuming the lifecycle can use a new lease without user intervention.
        await f.store.maintainConnection(); XCTAssertTrue(f.store.statusIsFresh)
        XCTAssertEqual(f.api.statusCallCount, reads + 1)
        let resumed = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in XCTFail("Unremembered token must not survive a cold launch"); return f.api })
        XCTAssertNil(resumed.connectionObservationID)
    }

    func testConnectionLifecycleWriteFailureBlocksRecoveryWithoutReplacingSavedAttempt() async throws {
        let f = try ControllerStoreFixture(); f.persistence.failWrites = true
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        let reads = f.api.healthCallCount
        XCTAssertEqual(f.store.phase, .unavailable); XCTAssertEqual(f.store.connectionRecovery, .needsAttention)
        await f.store.maintainConnection()
        XCTAssertEqual(f.api.healthCallCount, reads); XCTAssertTrue(f.api.submissions.isEmpty)
        XCTAssertNil(f.persistence.state.configuration)
    }
}

@MainActor private final class ControllerTestClock {
    var date = Date(timeIntervalSince1970: 1_850_000_000)
    private var elapsed: TimeInterval = 100
    var onUptimeRead: (() -> Void)?
    var uptime: TimeInterval {
        get { let value = elapsed; onUptimeRead?(); return value }
        set { elapsed = newValue }
    }
}
@MainActor private final class ControllerTestPersistence: StudioControllerPersistence {
    var state = StudioControllerSavedState(); var failWrites = false; var failReads = false; var saveCalls = 0
    func read() throws -> StudioControllerSavedState {
        if failReads { throw StudioControllerError.unavailable }; return state
    }
    func save(_ state: StudioControllerSavedState) throws {
        saveCalls += 1
        if failWrites { throw StudioControllerError.unavailable }; self.state = state
    }
}
@MainActor private final class ControllerStoreFixture {
    let configuration: StudioControllerConfiguration
    let clock = ControllerTestClock(), credentials = StudioControllerMemoryCredentials(), persistence = ControllerTestPersistence()
    let api: ControllerTestAPI
    let modelHistory = StudioModelRestrictionHistory.fixture(session: UUID())
    let printUsage = StudioPrintUsageSpy()
    var store: StudioControllerStore!
    private var knownModelObservation: (subscription: UUID, observedAt: Date)?
    init(connect: Bool = true, identity: StudioControllerLocalClientIdentity? = nil,
         jobPollSleep: @escaping @MainActor (TimeInterval) async throws -> Void = { seconds in
             try await Task.sleep(for: .seconds(seconds))
         }, preparationPollSleep: @escaping @MainActor (TimeInterval) async throws -> Void = { _ in },
         connectionPollSleep: @escaping @MainActor (TimeInterval) async throws -> Void = { seconds in
             try await Task.sleep(for: .seconds(seconds))
         }) throws {
        configuration = try StudioControllerTestFixture.configuration(); api = ControllerTestAPI()
        api.report = report()
        store = StudioControllerStore(credentials: credentials, persistence: persistence, modelHistory: modelHistory, makeClient: { [api] _, _ in api }, now: { [clock] in clock.date }, uptime: { [clock] in clock.uptime }, clientIdentity: identity, jobPollSleep: jobPollSleep, preparationPollSleep: preparationPollSleep, connectionPollSleep: connectionPollSleep, printUsage: printUsage)
    }
    func warmKnownModelHistory() async {
        let serial = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
        for _ in 0..<500 where modelHistory.state(for: serial) == .loading {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
    func connect() async {
        await warmKnownModelHistory()
        await store.connect(configuration: configuration, token: "synthetic-controller-token", remember: false)
    }
    func report(session: UUID? = nil, capabilities: [String: Bool]? = nil, printer: Bool = true, printerID: String = "printer-a", state: String = "idle", cloud: Bool? = true, age: Double = 1, observedOffset: TimeInterval = 0, connected: Bool = true, controller: UUID? = nil, supervisedPrint: StudioControllerSupervisedPrintReadiness? = nil, serial: String? = "SYNTHETIC12345", identitySource: String = "connect_selected_device_ui") -> StudioControllerStatus {
        var enabled = capabilities ?? Dictionary(uniqueKeysWithValues: StudioControllerCommand.allCases.map { ($0.rawValue, true) })
        enabled["supervised_print_check"] = capabilities?["supervised_print_check"] ?? (supervisedPrint != nil)
        var status = StudioControllerStatus(api_version: 1, controller_id: controller ?? api.controllerID, session_id: session ?? api.sessionID,
              worker: .init(connected: connected, heartbeat_age_seconds: age), capabilities: enabled,
              printer: printer ? .init(id: printerID, name: "Test printer", state: state, observed_at: clock.date.addingTimeInterval(observedOffset), cloud_connected: cloud, identity: serial.map { .init(schema_version: 1, serial_sha256: StudioControllerConfiguration.sha256(Data($0.utf8)), source: identitySource) }) : nil, supervised_print: supervisedPrint)
        if let observation = knownModelObservation, printer, serial == "SYNTHETIC12345",
           identitySource == "connect_selected_device_ui", (session ?? api.sessionID) == api.sessionID,
           (controller ?? api.controllerID) == api.controllerID {
            let hash = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
            status.printer_model_subscription = .init(session_id: observation.subscription, printer_serial_sha256: hash,
                subscribed_at: observation.observedAt.addingTimeInterval(-1), unqualified_observed: false)
            status.printer_model_evidence = .init(session_id: observation.subscription, printer_serial_sha256: hash,
                printer_type: "O1C2", product_name: nil, observed_at: observation.observedAt)
        }
        return status
    }
    func enableKnownModelReports() {
        knownModelObservation = (UUID(), clock.date)
        api.report = report()
    }
}
@MainActor private final class ControllerTestAPI: StudioControllerAPI {
    var printerClientFactory: ((StudioPrinterScope) -> (any StudioControllerAPI)?)?
    func printerClient(for scope: StudioPrinterScope) -> (any StudioControllerAPI)? { printerClientFactory?(scope) }
    var fleetReports: [StudioMobileFleetReport] = []
    var fleetHandler: (() async throws -> Void)?
    func reportFleet(_ report: StudioMobileFleetReport) async throws {
        fleetReports.append(report)
        try await fleetHandler?()
    }
    var storageHandler: ((StudioRemoteStorageRequest) async throws -> StudioRemoteStorageOperation)?
    var storageReadHandler: ((UUID) throws -> StudioRemoteStorageOperation)?
    var storageSettleHandler: ((UUID, StudioFileTransferIdentity, Bool) throws -> StudioRemoteStorageOperation?)?
    func settleStorageOperation(id: UUID, identity: StudioFileTransferIdentity, acknowledge: Bool) async throws -> StudioRemoteStorageOperation? {
        guard let storageSettleHandler else { throw StudioRemoteStorageError.unavailable }
        return try storageSettleHandler(id, identity, acknowledge)
    }
    var contentHandler: ((UUID, StudioRemoteStorageOperation.File, URL) async throws -> Void)?
    var storageKinds: [StudioRemoteStorageRequest.Kind] = []
    func submitStorageOperation(_ request: StudioRemoteStorageRequest) async throws -> StudioRemoteStorageOperation {
        storageKinds.append(request.kind)
        guard let storageHandler else { throw StudioRemoteStorageError.unavailable }
        return try await storageHandler(request)
    }
    func storageOperation(id: UUID) async throws -> StudioRemoteStorageOperation {
        guard let storageReadHandler else { throw StudioRemoteStorageError.unavailable }
        return try storageReadHandler(id)
    }
    func storageContentResuming(id: UUID, expected: StudioRemoteStorageOperation.File, to destination: URL,
                               resumeDirectory: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        guard let contentHandler else { throw StudioRemoteStorageError.unavailable }
        try await contentHandler(id, expected, destination)
        progress(expected.size, expected.size)
    }
    var hasActiveRequests = false
    let controllerID = UUID(), sessionID = UUID()
    var report: StudioControllerStatus!
    var statusHandler: (() async throws -> StudioControllerStatus)?
    var healthHandler: (() async throws -> StudioControllerHealth)?
    var healthCallCount = 0, statusCallCount = 0
    var submissions: [StudioControllerRequest] = []
    struct Upload { let file: URL; let id: UUID }
    var uploads: [Upload] = []
    var submitError: Error?, lookupError: Error?, lookupJob: StudioControllerJob?
    struct LampAckCall { let id: UUID; let context: StudioControllerLampAcknowledgmentContext }
    var lampAcknowledgments: [LampAckCall] = []
    var motionAcknowledgments: [StudioControllerMotionAcknowledgment] = []
    var motionAcknowledgmentHandler: ((StudioControllerMotionAcknowledgment) async throws -> StudioControllerMotionAcknowledgmentResponse)?
    func acknowledgeMotion(_ confirmation: StudioControllerMotionAcknowledgment) async throws -> StudioControllerMotionAcknowledgmentResponse {
        motionAcknowledgments.append(confirmation)
        guard let motionAcknowledgmentHandler else { throw StudioControllerError.unavailable }
        return try await motionAcknowledgmentHandler(confirmation)
    }

    var lampAcknowledgmentHandler: ((UUID, StudioControllerLampAcknowledgmentContext) async throws -> StudioControllerLampAcknowledgmentResponse)?
    var jobReads: [UUID] = []
    var printAcknowledgmentHandler: ((UUID, StudioControllerPrintAcknowledgment) async throws -> StudioControllerJob)?
    func acknowledgePrint(id: UUID, confirmation: StudioControllerPrintAcknowledgment) async throws -> StudioControllerJob {
        guard let printAcknowledgmentHandler else { throw StudioControllerError.unavailable }; return try await printAcknowledgmentHandler(id,confirmation)
    }
    var lookupHandler: ((UUID) async throws -> StudioControllerJob)?
    var submitHandler: ((StudioControllerRequest) async throws -> StudioControllerJob)?
    var afterUpload: (() -> Void)?, badArtifact = false
    struct Inspection { let id: UUID; let controllerID: UUID; let sessionID: UUID; let printerID: String }
    var inspections: [Inspection] = []
    var reviewCreates: [StudioControllerPrintReviewIntent] = []
    var reviewReads: [UUID] = []
    var reviewCreateHandler: ((StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview)?
    var nativeConfirmationIDs: [UUID] = []
    var nativeConfirmationHandler: ((StudioControllerPrintReviewIntent, StudioControllerPrintReview, UUID, UUID, UUID, Date) async throws -> StudioControllerPrintAuthorization)?
    var taskSubmissions: [StudioControllerTaskControlRequest] = []
    var taskReads: [UUID] = []
    var taskSubmitHandler: ((StudioControllerTaskControlRequest) async throws -> StudioControllerTaskControlJob)?
    var taskReadHandler: ((UUID) async throws -> StudioControllerTaskControlJob)?
    var authorizationRequests: [StudioControllerPrintReviewReference] = []
    var authorizationHandler: ((StudioControllerPrintReviewIntent, StudioControllerPrintReview, UUID) async throws -> StudioControllerPrintAuthorization)?
    var approvedRefreshes: [StudioControllerPrintReviewReference] = []
    var approvedRefreshHandler: ((StudioControllerPrintReviewIntent, StudioControllerPrintReviewReference, UUID) async throws -> StudioControllerPrintReviewRefresh)?
    private var lastStatusReport: StudioControllerStatus?
    var reviewLookup: StudioControllerPrintReview?
    var contractError: Error?
    var afterReviewContract: (() throws -> Void)?
    var advertisedDispatch = false
    var inspectionJob: StudioControllerJob?, inspectionError: Error?
    var inspectionHandler: ((Inspection) async throws -> StudioControllerJob)?
    private var createdDates: [UUID: Date] = [:]
    func health() async throws -> StudioControllerHealth {
        healthCallCount += 1
        if let healthHandler { return try await healthHandler() }
        return .init(api_version: 1, controller_id: controllerID, ok: true)
    }
    func status() async throws -> StudioControllerStatus {
        statusCallCount += 1
        let result: StudioControllerStatus
        if let statusHandler { result = try await statusHandler() }
        else { result = report }
        lastStatusReport = result
        return result
    }
    func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact {
        uploads.append(.init(file: file, id: id)); XCTAssertEqual(try Data(contentsOf: file).count, Int(byteCount)); afterUpload?()
        return .init(artifact_id: id, sha256: badArtifact ? String(repeating: "0", count: 64) : sha256, byte_count: byteCount)
    }
    func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob {
        submissions.append(request)
        if let submitHandler { return try await submitHandler(request) }
        if let submitError { throw submitError }
        return job(request, state: .accepted)
    }
    func printReviewContract() async throws -> StudioControllerPrintReviewContract {
        if let contractError { throw contractError }
        try afterReviewContract?()
        return .init(schema_version: 1, review_supported: true, dispatch_qualified: advertisedDispatch, acceptance_qualified: advertisedDispatch)
    }
    func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview {
        reviewCreates.append(intent)
        guard let reviewCreateHandler else { throw StudioControllerError.incompatibleAPI }
        return try await reviewCreateHandler(intent)
    }
    func confirmPrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                      clientInstanceID: UUID, requestID: UUID, stageRequestID: UUID, confirmedAt: Date) async throws -> StudioControllerPrintAuthorization {
        nativeConfirmationIDs.append(requestID)
        guard let nativeConfirmationHandler else { throw StudioControllerError.printUnqualified }
        return try await nativeConfirmationHandler(intent, approved, clientInstanceID, requestID, stageRequestID, confirmedAt)
    }
    func submitTaskControl(_ request: StudioControllerTaskControlRequest) async throws -> StudioControllerTaskControlJob {
        taskSubmissions.append(request)
        guard let taskSubmitHandler else { throw StudioControllerError.incompatibleAPI }
        return try await taskSubmitHandler(request)
    }
    func taskControl(id: UUID) async throws -> StudioControllerTaskControlJob {
        taskReads.append(id)
        guard let taskReadHandler else { throw StudioControllerError.incompatibleAPI }
        return try await taskReadHandler(id)
    }
    func authorizePrint(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReview,
                        clientInstanceID: UUID) async throws -> StudioControllerPrintAuthorization {
        authorizationRequests.append(approved.reference)
        guard let authorizationHandler else { throw StudioControllerError.printUnqualified }
        return try await authorizationHandler(intent, approved, clientInstanceID)
    }
    func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference,
                                   clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh {
        approvedRefreshes.append(approved)
        if let approvedRefreshHandler { return try await approvedRefreshHandler(intent, approved, clientInstanceID) }
        guard let reviewLookup else { throw StudioControllerError.notFound }
        let currentReport = lastStatusReport ?? self.report!
        return .init(review: reviewLookup, supervisedPrint: currentReport.supervised_print,
            readinessBlocker: currentReport.supervised_print == nil ? "owner_supervised_readiness_unavailable" : nil)
    }
    func printReview(id: UUID) async throws -> StudioControllerPrintReview {
        reviewReads.append(id)
        guard let reviewLookup else { throw StudioControllerError.notFound }; return reviewLookup
    }
    func job(id: UUID) async throws -> StudioControllerJob {
        jobReads.append(id)
        if let lookupHandler { return try await lookupHandler(id) }
        if let lookupError { throw lookupError }
        guard let lookupJob else { throw StudioControllerError.notFound }; return lookupJob
    }
    func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob {
        let inspection = Inspection(id: id, controllerID: controllerID, sessionID: sessionID, printerID: printerID)
        inspections.append(inspection)
        if let inspectionHandler { return try await inspectionHandler(inspection) }
        if let inspectionError { throw inspectionError }
        guard let inspectionJob else { throw StudioControllerError.notFound }
        return inspectionJob
    }
    func job(_ request: StudioControllerRequest, state: StudioControllerJob.State, evidence: String? = nil,
             detailsChanges: [String: StudioControllerValue] = [:], errorCode: String? = nil) -> StudioControllerJob {
        let date = createdDates[request.id] ?? report.printer?.observed_at ?? Date(timeIntervalSince1970: 1_850_000_000)
        createdDates[request.id] = date
        let selectedEvidence = evidence ?? (request.kind == .preparePrint ? "package_opened" : request.kind == .refreshStatus ? "status_observed" : request.kind == .print ? "printer_acceptance_confirmed" : "ui_action_confirmed")
        var result: [String: StudioControllerValue] = ["evidence": .string(selectedEvidence)]
        if request.kind == .preparePrint {
            var details: [String: StudioControllerValue] = ["artifact_id": .string(request.artifact_id!.uuidString),
                "artifact_sha256": request.parameters["artifact_sha256"]!, "artifact_byte_count": request.parameters["artifact_byte_count"]!,
                "requested_plate_index": request.parameters["plate_index"]!, "stage_request_id": .string(request.id.uuidString),
                "printer_id": .string(request.printer_id), "send_performed": .bool(false), "review_presented": .bool(selectedEvidence == "print_review_observed")]
            detailsChanges.forEach { details[$0.key] = $0.value }
            result["details"] = .object(details)
        }
        return .init(id: request.id, kind: request.kind, printer_id: request.printer_id, state: state, artifact_id: request.artifact_id,
              parameters: request.parameters, created_at: date, expires_at: date.addingTimeInterval(300),
              result: state == .succeeded ? .object(result) : nil,
              error: errorCode.map { .object(["code": .string($0)]) }, print_review: request.print_review, mode: request.mode, dispatch_authorization: request.dispatch_authorization)
    }
    func acknowledgeChamberLight(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerLampAcknowledgmentResponse {
        let context = StudioControllerLampAcknowledgmentContext(controller_id: controllerID, session_id: sessionID, printer_id: printerID)
        lampAcknowledgments.append(.init(id: id, context: context))
        guard let lampAcknowledgmentHandler else { throw StudioControllerError.incompatibleAPI }
        return try await lampAcknowledgmentHandler(id, context)
    }
    var invalidationCount = 0
    func invalidate() { invalidationCount += 1 }
}

@MainActor private final class ControllerLockedCredentials: StudioControllerCredentials {
    func read(account: String) throws -> String? { throw StudioControllerError.credentialsUnavailable }
    func save(_ token: String, account: String) throws { }
    func remove(account: String) throws { }
}

/// Synthetic server observations only; these fields never describe live hardware.
func controllerReviewFields(intent: StudioControllerPrintReviewIntent, at date: Date) -> [String: StudioControllerValue] {
    typealias V = StudioControllerValue
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func uuid() -> V { .string(UUID().uuidString.lowercased()) }
    return ["schema_version": .integer(1), "review_id": uuid(), "review_sha256": .string(String(repeating: "a", count: 64)),
            "controller_id": .string(intent.controller_id.uuidString.lowercased()), "session_id": .string(intent.session_id.uuidString.lowercased()),
            "paired_client_id": uuid(), "created_at": .string(f.string(from: date)), "expires_at": .string(f.string(from: date.addingTimeInterval(15))),
            "adapter": .object(["id": .string("synthetic-adapter"), "version": .string("test-1"), "session_generation": uuid()]),
            "target": .object(["printer_id": .string(intent.printer_id), "serial": .string("synthetic-serial"), "model": .string("H2C"), "firmware": .string("synthetic"), "selection_generation": uuid(), "hardware_generation": uuid()]),
            "artifact": .object(["artifact_id": .string(intent.artifact_id.uuidString.lowercased()), "sha256": intent.parameters["artifact_sha256"]!, "byte_count": intent.parameters["artifact_byte_count"]!, "plate_index": intent.parameters["plate_index"]!, "project_revision": intent.parameters["project_revision"]!]),
            "mapping": .array([.object(["filament_index": .integer(0), "project_filament_group": .integer(1), "ams_id": .null, "slot_id": .null, "material_type": .string("PLA"), "slot_generation": .null, "nozzle_side": .string("right"), "hotend_identifier": .string("R"), "rack_id": .null, "nozzle_diameter_um": .integer(400), "nozzle_type": .string("Standard"), "nozzle_generation": uuid()])]),
            "options": .object(["plate_surface": .string("Textured PEI"), "bed_leveling": .string("auto"), "flow_calibration": .string("off"), "nozzle_offset_calibration": .string("on"), "timelapse": .bool(false), "use_ams": .bool(false)]),
            "observation": .object(["id": uuid(), "observed_at": .string(f.string(from: date)), "source_reported_at": .null, "source": .string("synthetic-qualified-ui"), "qualified": .bool(true), "freshness_method": .string("qualified_live_ui"), "receipt_id": uuid()]), "blockers": .array([])]
}

func controllerReviewChanging(_ fields: [String: StudioControllerValue], object: String,
                              key: String, value: StudioControllerValue) -> [String: StudioControllerValue] {
    var fields = fields
    guard case .object(var values)? = fields[object] else { return fields }
    values[key] = value; fields[object] = .object(values); return fields
}

extension StudioControllerStoreTests {
    private func lampReport(_ f: ControllerStoreFixture, state: String = "off", target: String = "printer-a", primary: Bool = false) -> StudioControllerStatus {
        .init(api_version: 1, controller_id: f.api.controllerID, session_id: f.api.sessionID,
            worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: ["set_chamber_light": true],
            printer: primary ? .init(id: "different-printer", name: "Other", state: "printing", observed_at: f.clock.date, cloud_connected: nil) : nil,
            chamber_light: .init(schema_version: 1, printer_id: target, state: state, observed_at: f.clock.date,
                process_id: 123, window_id: 456, selected_printer_label_verified: true, online_verified: true))
    }
    private func lampJob(_ f: ControllerStoreFixture, request: StudioControllerRequest, state: StudioControllerJob.State = .succeeded) -> StudioControllerJob {
        let base = f.api.job(request, state: state)
        let on = request.parameters["on"] == .bool(true), timestamp = ISO8601DateFormatter().string(from: f.clock.date)
        let details: [String: StudioControllerValue] = ["schema_version": .integer(1), "job_id": .string(request.id.uuidString),
            "printer_id": .string(request.printer_id), "desired_state": .string(on ? "on" : "off"), "initial_state": .string(on ? "off" : "on"),
            "state": .string(on ? "on" : "off"), "observed_at": .string(timestamp), "process_id": .integer(123), "window_id": .integer(456),
            "input_attempted": .bool(true), "outcome": .string("state_observed"), "selected_printer_label_verified": .bool(true), "online_verified": .bool(true)]
        return .init(id: base.id, kind: base.kind, printer_id: base.printer_id, state: state, artifact_id: nil,
            parameters: request.parameters, created_at: base.created_at, expires_at: base.expires_at,
            result: .object(["evidence": .string("chamber_light_observed"), "details": .object(details)]), error: nil)
    }
    func testLampConnectedWithoutLANOrPrimaryPrinterSendsExplicitState() async throws {
        let f = try ControllerStoreFixture(); f.api.report = lampReport(f); await f.connect()
        XCTAssertTrue(f.store.canSetChamberLight); XCTAssertNil(f.store.status?.printer)
        await f.store.setChamberLight(on: true)
        let request = try XCTUnwrap(f.api.submissions.first)
        XCTAssertEqual(request.kind, .setChamberLight); XCTAssertEqual(request.parameters, ["on": .bool(true)])
        XCTAssertNil(request.artifact_id); XCTAssertNotNil(f.store.attempt)
        await f.store.setChamberLight(on: false)
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertEqual(f.store.attempt?.request.id, request.id)
    }
    func testLampLostPOSTRecoversSameUUIDWithExactDesiredEcho() async throws {
        let f = try ControllerStoreFixture(); f.api.report = lampReport(f); await f.connect()
        f.api.submitError = URLError(.networkConnectionLost); await f.store.setChamberLight(on: true)
        let request = try XCTUnwrap(f.store.attempt?.request)
        f.api.lookupJob = lampJob(f, request: request); await f.store.reconcile()
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.api.submissions.count, 1); XCTAssertEqual(f.api.jobReads, [request.id])
        XCTAssertEqual(f.store.lastJob?.id, request.id)
    }
    func testLampCannotReplaceOutstandingOtherCommand() async throws {
        let f = try ControllerStoreFixture(); f.enableKnownModelReports(); await f.connect(); await f.store.send(.home)
        let original = try XCTUnwrap(f.store.attempt?.request)
        f.api.report = lampReport(f); await f.store.refresh(); await f.store.setChamberLight(on: false)
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertEqual(f.store.attempt?.request, original)
    }
    func testLampRecoveryRejectsOmittedOrChangedDesiredEcho() async throws {
        let f = try ControllerStoreFixture(); f.api.report = lampReport(f); await f.connect()
        await f.store.setChamberLight(on: false); let request = try XCTUnwrap(f.store.attempt?.request)
        let correct = lampJob(f, request: request)
        for parameters: [String: StudioControllerValue]? in [nil, ["on": .bool(true)]] {
            f.api.lookupJob = .init(id: correct.id, kind: correct.kind, printer_id: correct.printer_id, state: correct.state,
                artifact_id: nil, parameters: parameters, created_at: correct.created_at, expires_at: correct.expires_at,
                result: correct.result, error: nil)
            await f.store.reconcile(); XCTAssertEqual(f.store.attempt?.request.id, request.id)
            XCTAssertNotEqual(f.store.lastJob?.state, .succeeded)
        }
    }
    func testLampAsyncSuccessRefreshesObservedStateWithoutAnotherTap() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.api.report = lampReport(f); await f.connect()
        await f.store.setChamberLight(on: true); let request = try XCTUnwrap(f.store.attempt?.request)
        f.api.lookupHandler = { id in
            XCTAssertEqual(id, request.id)
            f.clock.date += 1; f.clock.uptime += 1
            f.api.report = self.lampReport(f, state: "on")
            return self.lampJob(f, request: request)
        }
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertEqual(f.api.jobReads, [request.id])
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.store.lampObservation?.state, "on")
        XCTAssertTrue(f.store.canSetChamberLight)
    }
    func testLampObserverKeepsIdentityUntilTerminalReadbackCompletes() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.api.report = lampReport(f); await f.connect()
        await f.store.setChamberLight(on: true)
        let request = try XCTUnwrap(f.store.attempt?.request), identity = try XCTUnwrap(f.store.jobObservationID)
        f.api.lookupJob = lampJob(f, request: request)
        var continuation: CheckedContinuation<StudioControllerStatus, Error>?
        var reads = 0
        f.api.statusHandler = {
            reads += 1
            return try await withCheckedThrowingContinuation { continuation = $0 }
        }
        let task = Task { await f.store.observeExistingJob() }
        for _ in 0..<1_000 where continuation == nil { await Task.yield() }
        let pending = try XCTUnwrap(continuation)
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.store.lastJob?.state, .succeeded)
        XCTAssertEqual(f.store.jobObservationID, identity, "Terminal acceptance must not cancel its own SwiftUI read-back task.")
        XCTAssertTrue(f.store.isBusy); XCTAssertNil(f.store.lampObservation)
        f.clock.date += 1; f.clock.uptime += 1
        pending.resume(returning: lampReport(f, state: "on")); await task.value
        XCTAssertNil(f.store.jobObservationID); XCTAssertEqual(f.store.lampObservation?.state, "on")
        XCTAssertTrue(f.store.canSetChamberLight); XCTAssertEqual(reads, 1)
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertEqual(f.api.jobReads, [request.id])
    }
    func testLampTerminalReadbackCancellationCannotPublishLateFreshness() async throws {
        for background in [false, true] {
            let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.api.report = lampReport(f); await f.connect()
            await f.store.setChamberLight(on: true); let request = try XCTUnwrap(f.store.attempt?.request)
            f.api.lookupJob = lampJob(f, request: request)
            var continuation: CheckedContinuation<StudioControllerStatus, Error>?
            f.api.statusHandler = { try await withCheckedThrowingContinuation { continuation = $0 } }
            let task = Task { await f.store.observeExistingJob() }
            for _ in 0..<1_000 where continuation == nil { await Task.yield() }
            let pending = try XCTUnwrap(continuation)
            if background { f.store.enteredBackground() } else { f.store.suspendJobObservation() }
            task.cancel(); pending.resume(returning: lampReport(f, state: "on")); await task.value
            XCTAssertNil(f.store.jobObservationID); XCTAssertNil(f.store.lampObservation)
            XCTAssertFalse(f.store.isBusy); XCTAssertEqual(f.store.lastJob?.id, request.id)
            XCTAssertEqual(f.store.lastJob?.state, .succeeded); XCTAssertNil(f.store.attempt)
            XCTAssertEqual(f.api.submissions.count, 1); XCTAssertEqual(f.api.jobReads, [request.id])
        }
    }
    func testLampUnknownAndDifferentPrimaryTargetStayUnavailable() async throws {
        let f = try ControllerStoreFixture(); f.api.report = lampReport(f, state: "unknown"); await f.connect()
        XCTAssertNil(f.store.lampObservation); XCTAssertFalse(f.store.canSetChamberLight)
        f.api.report = lampReport(f, primary: true); await f.store.refresh()
        XCTAssertNil(f.store.lampObservation); XCTAssertFalse(f.store.canSetChamberLight)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
    func testLampClockRollbackAndRepeatedGETCannotExtendSourceLifetime() async throws {
        let f = try ControllerStoreFixture(); f.api.report = lampReport(f); await f.connect()
        f.clock.uptime += 16; f.clock.date -= 10; await f.store.refresh()
        XCTAssertNil(f.store.lampObservation); XCTAssertFalse(f.store.canSetChamberLight)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
}


extension StudioControllerStoreTests {
    private func uncertainLampFixture(fractional: Bool = false) async throws -> ControllerStoreFixture {
        let f = try ControllerStoreFixture(); f.api.report = lampReport(f); await f.connect()
        if fractional {
            f.api.submitHandler = { request in
                let base = f.api.job(request, state: .accepted)
                let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let date = formatter.date(from: formatter.string(from: f.clock.date).replacingOccurrences(of: ".000Z", with: ".123Z"))!
                return .init(id: base.id, kind: base.kind, printer_id: base.printer_id, state: .accepted, artifact_id: nil,
                    parameters: request.parameters, created_at: date, expires_at: date.addingTimeInterval(300), result: nil, error: nil)
            }
        }
        await f.store.setChamberLight(on: true)
        let accepted = try XCTUnwrap(f.store.attempt?.job)
        f.api.lookupJob = .init(id: accepted.id, kind: accepted.kind, printer_id: accepted.printer_id, state: .uncertain,
            artifact_id: nil, parameters: accepted.parameters, created_at: accepted.created_at, expires_at: accepted.expires_at,
            result: nil, error: .object(["code": .string("chamber_light_outcome_unknown")]))
        await f.store.reconcile(); XCTAssertEqual(f.store.attempt?.job?.state, .uncertain)
        return f
    }
    private func acknowledgmentReply(_ f: ControllerStoreFixture, context: StudioControllerLampAcknowledgmentContext,
                                     process: Int = 901, window: Int = 789, jobID: UUID? = nil,
                                     date: Date? = nil) throws -> StudioControllerLampAcknowledgmentResponse {
        let original = try XCTUnwrap(f.store.lampAcknowledgmentPending?.originalAttempt.job ?? f.store.attempt?.job)
        let d = date ?? f.clock.date
        let proof = StudioControllerLampAcknowledgment(job_id: jobID ?? original.id, printer_id: context.printer_id,
            controller_id: context.controller_id, session_id: context.session_id, acknowledged_at: d, state: "on",
            observed_at: d, process_id: process, window_id: window)
        let job = StudioControllerJob(id: original.id, kind: original.kind, printer_id: original.printer_id, state: .uncertain,
            artifact_id: original.artifact_id, parameters: original.parameters, created_at: original.created_at,
            expires_at: original.expires_at, result: original.result, error: original.error, lamp_acknowledgment: proof)
        return .init(job: job, chamber_light: .init(schema_version: 1, printer_id: context.printer_id, state: "on",
            observed_at: d, process_id: process, window_id: window, selected_printer_label_verified: true, online_verified: true))
    }
    func testLampAcknowledgmentOneMetadataPOSTPreservesUnknownHistory() async throws {
        let f = try await uncertainLampFixture(); let original = try XCTUnwrap(f.store.attempt)
        f.api.lampAcknowledgmentHandler = { id, context in
            XCTAssertEqual(f.persistence.state.lampAcknowledgmentPending?.originalAttempt, original)
            XCTAssertEqual(id, original.request.id)
            let response = try self.acknowledgmentReply(f, context: context)
            f.api.report = self.lampReport(f, state: "on")
            return response
        }
        XCTAssertTrue(f.store.canAcknowledgeChamberLight)
        await f.store.acknowledgeChamberLight()
        XCTAssertNil(f.store.attempt); XCTAssertNil(f.store.lampAcknowledgmentPending)
        XCTAssertEqual(f.store.acknowledgedLampAttempt?.originalAttempt, original)
        XCTAssertEqual(f.store.lastJob, original.job); XCTAssertEqual(f.store.lastJob?.state, .uncertain)
        XCTAssertEqual(f.persistence.state.acknowledgedLampAttempt, f.store.acknowledgedLampAttempt)
        XCTAssertEqual(f.api.lampAcknowledgments.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertEqual(f.store.lampObservation?.state, "on", "Only the separate current status GET creates freshness.")
    }
    func testLampAcknowledgmentLostReplyRestartUsesOnlySameUUIDGETAndHistoricalProof() async throws {
        let f = try await uncertainLampFixture(fractional: true); let original = try XCTUnwrap(f.store.attempt)
        var reply: StudioControllerLampAcknowledgmentResponse?
        f.api.lampAcknowledgmentHandler = { _, context in
            reply = try self.acknowledgmentReply(f, context: context)
            throw URLError(.networkConnectionLost)
        }
        await f.store.acknowledgeChamberLight()
        XCTAssertEqual(f.api.lampAcknowledgments.count, 1); XCTAssertEqual(f.store.attempt, original)
        let pending = try XCTUnwrap(f.store.lampAcknowledgmentPending)
        f.api.lookupError = StudioControllerError.notFound
        await f.store.acknowledgeChamberLight()
        XCTAssertEqual(f.store.lampAcknowledgmentPending, pending, "GET 404 must never authorize another ACK POST.")
        XCTAssertEqual(f.store.attempt, original); XCTAssertEqual(f.api.lampAcknowledgments.count, 1)
        f.api.lookupError = nil
        let bytes = try StudioControllerCoding.encoder().encode(f.persistence.state)
        f.persistence.state = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self, from: bytes)
        f.clock.date += 120; f.clock.uptime += 120
        f.api.report = .init(api_version: 1, controller_id: f.api.controllerID, session_id: UUID(),
            worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: [:], printer: nil)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertEqual(restored.attempt, original, "Precise pending snapshot must retain original fractional dates.")
        await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        f.api.lookupJob = try XCTUnwrap(reply).job
        await restored.acknowledgeChamberLight()
        XCTAssertNil(restored.attempt); XCTAssertEqual(restored.lastJob, original.job)
        XCTAssertEqual(restored.acknowledgedLampAttempt?.originalAttempt, original)
        XCTAssertNil(restored.lampObservation, "Historical proof On cannot create current Lamp freshness.")
        XCTAssertEqual(f.api.lampAcknowledgments.count, 1)
        XCTAssertEqual(f.api.jobReads.last, original.request.id); XCTAssertEqual(f.api.submissions.count, 1)
    }
    func testLampAcknowledgmentCurrentEpochAndNewProcessAreAllowedWithoutOldPIDBinding() async throws {
        let f = try await uncertainLampFixture(); let original = try XCTUnwrap(f.store.attempt)
        let session = UUID()
        f.api.report = .init(api_version: 1, controller_id: f.api.controllerID, session_id: session,
            worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: ["set_chamber_light": true], printer: nil,
            chamber_light: .init(schema_version: 1, printer_id: "printer-a", state: "on", observed_at: f.clock.date,
                process_id: 901, window_id: 789, selected_printer_label_verified: true, online_verified: true))
        await f.store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
        f.api.lampAcknowledgmentHandler = { _, context in
            XCTAssertEqual(context.session_id, session); XCTAssertNotEqual(context.session_id, original.request.session_id)
            return try self.acknowledgmentReply(f, context: context)
        }
        await f.store.acknowledgeChamberLight()
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.store.acknowledgedLampAttempt?.acknowledgment.process_id, 901)
        XCTAssertEqual(f.store.acknowledgedLampAttempt?.originalAttempt, original)
    }
    func testLampAcknowledgmentBadProofAndWrongOriginalResultCannotClear() async throws {
        for mutation in ["job", "context", "result"] {
            let f = try await uncertainLampFixture(); let original = try XCTUnwrap(f.store.attempt)
            f.api.lampAcknowledgmentHandler = { _, context in
                let changed = mutation == "context" ? StudioControllerLampAcknowledgmentContext(controller_id: context.controller_id,
                    session_id: UUID(), printer_id: context.printer_id) : context
                let response = try self.acknowledgmentReply(f, context: changed, jobID: mutation == "job" ? UUID() : nil)
                guard mutation == "result" else { return response }
                let j = response.job
                return .init(job: .init(id: j.id, kind: j.kind, printer_id: j.printer_id, state: j.state, artifact_id: nil,
                    parameters: j.parameters, created_at: j.created_at, expires_at: j.expires_at, result: nil,
                    error: .object(["code": .string("changed")]), lamp_acknowledgment: j.lamp_acknowledgment), chamber_light: response.chamber_light)
            }
            await f.store.acknowledgeChamberLight()
            XCTAssertEqual(f.store.attempt, original); XCTAssertNil(f.store.acknowledgedLampAttempt)
            XCTAssertEqual(f.api.lampAcknowledgments.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
        }
    }
    func testLampAcknowledgmentBackgroundAndDisconnectRejectLateReply() async throws {
        for background in [false, true] {
            let f = try await uncertainLampFixture(); let original = try XCTUnwrap(f.store.attempt)
            var continuation: CheckedContinuation<StudioControllerLampAcknowledgmentResponse, Error>?
            var reply: StudioControllerLampAcknowledgmentResponse?
            f.api.lampAcknowledgmentHandler = { _, context in
                reply = try self.acknowledgmentReply(f, context: context)
                return try await withCheckedThrowingContinuation { continuation = $0 }
            }
            let task = Task { await f.store.acknowledgeChamberLight() }
            for _ in 0..<1000 where continuation == nil { await Task.yield() }
            let pending = try XCTUnwrap(continuation)
            if background { f.store.enteredBackground() } else { task.cancel() }
            pending.resume(returning: try XCTUnwrap(reply)); await task.value
            XCTAssertEqual(f.store.attempt, original); XCTAssertNil(f.store.acknowledgedLampAttempt)
            XCTAssertNotNil(f.store.lampAcknowledgmentPending); XCTAssertEqual(f.api.lampAcknowledgments.count, 1)
        }
    }
    func testLampAcknowledgmentPersistenceFailurePreventsPOSTAndNeverClearsOtherKinds() async throws {
        let f = try await uncertainLampFixture(); let original = try XCTUnwrap(f.store.attempt)
        f.persistence.failWrites = true; await f.store.acknowledgeChamberLight()
        XCTAssertEqual(f.store.attempt, original); XCTAssertEqual(f.api.lampAcknowledgments.count, 0)
        XCTAssertFalse(f.store.canAcknowledgeChamberLight)
        let h = try ControllerStoreFixture(); h.enableKnownModelReports(); await h.connect(); await h.store.send(.home)
        let request = try XCTUnwrap(h.store.attempt?.request); h.api.lookupJob = h.api.job(request, state: .uncertain)
        await h.store.reconcile(); await h.store.acknowledgeChamberLight()
        XCTAssertEqual(h.store.attempt?.request, request); XCTAssertEqual(h.api.lampAcknowledgments.count, 0)
    }
    func testLampAcknowledgmentKnownPOSTRejectionAllowsOnlyNewExplicitCheck() async throws {
        for rejection: StudioControllerError in [.rejected, .denied, .notFound] {
            let f = try await uncertainLampFixture(); let original = try XCTUnwrap(f.store.attempt)
            f.api.lampAcknowledgmentHandler = { _, _ in throw rejection }
            await f.store.acknowledgeChamberLight()
            XCTAssertNil(f.store.lampAcknowledgmentPending); XCTAssertNil(f.persistence.state.lampAcknowledgmentPending)
            XCTAssertEqual(f.store.attempt, original); XCTAssertEqual(f.persistence.state.attempt, original)
            XCTAssertEqual(f.store.lastJob, original.job); XCTAssertNil(f.store.acknowledgedLampAttempt)
            XCTAssertEqual(f.api.lampAcknowledgments.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
            XCTAssertTrue(f.store.canAcknowledgeChamberLight)
            f.api.lampAcknowledgmentHandler = { id, context in
                XCTAssertEqual(id, original.request.id)
                XCTAssertEqual(f.persistence.state.lampAcknowledgmentPending?.originalAttempt, original)
                let response = try self.acknowledgmentReply(f, context: context)
                f.api.report = self.lampReport(f, state: "on")
                return response
            }
            await f.store.acknowledgeChamberLight()
            XCTAssertEqual(f.api.lampAcknowledgments.map(\.id), [original.request.id, original.request.id])
            XCTAssertEqual(f.api.submissions.count, 1); XCTAssertNil(f.store.attempt)
            XCTAssertEqual(f.store.acknowledgedLampAttempt?.originalAttempt, original)
            XCTAssertEqual(f.store.lastJob?.state, .uncertain)
        }
        for ambiguous: StudioControllerError in [.unavailable, .invalidResponse] {
            let f = try await uncertainLampFixture(); let original = try XCTUnwrap(f.store.attempt)
            f.api.lampAcknowledgmentHandler = { _, _ in throw ambiguous }
            await f.store.acknowledgeChamberLight()
            XCTAssertNotNil(f.store.lampAcknowledgmentPending); XCTAssertEqual(f.store.attempt, original)
            await f.store.acknowledgeChamberLight()
            XCTAssertEqual(f.api.lampAcknowledgments.count, 1, "Ambiguous POST failures permit GET only.")
            XCTAssertEqual(f.api.jobReads.last, original.request.id)
        }
    }
    func testLampAcknowledgmentKnownRejectionMarkerClearMustPersistBeforeAnotherPOST() async throws {
        let f = try await uncertainLampFixture(); let original = try XCTUnwrap(f.store.attempt)
        f.api.lampAcknowledgmentHandler = { _, _ in
            f.persistence.failWrites = true
            throw StudioControllerError.rejected
        }
        await f.store.acknowledgeChamberLight()
        let pending = try XCTUnwrap(f.store.lampAcknowledgmentPending)
        XCTAssertEqual(f.persistence.state.lampAcknowledgmentPending, pending)
        XCTAssertEqual(f.store.attempt, original); XCTAssertEqual(f.persistence.state.attempt, original)
        XCTAssertNil(f.store.acknowledgedLampAttempt); XCTAssertFalse(f.store.canAcknowledgeChamberLight)
        f.persistence.failWrites = false
        await f.store.acknowledgeChamberLight()
        XCTAssertEqual(f.api.lampAcknowledgments.count, 1); XCTAssertEqual(f.api.submissions.count, 1)
        XCTAssertEqual(f.store.lampAcknowledgmentPending, pending); XCTAssertEqual(f.store.lastJob?.state, .uncertain)
    }
    func testLampAcknowledgmentHistoryRetainsFractionalDatesAcrossAnotherRestart() async throws {
        let f = try await uncertainLampFixture(fractional: true)
        f.clock.date += 0.456
        f.api.lampAcknowledgmentHandler = { _, context in try self.acknowledgmentReply(f, context: context) }
        await f.store.acknowledgeChamberLight()
        let history = try XCTUnwrap(f.store.acknowledgedLampAttempt)
        let data = try StudioControllerCoding.encoder().encode(f.persistence.state)
        f.persistence.state = try StudioControllerCoding.decoder().decode(StudioControllerSavedState.self, from: data)
        XCTAssertEqual(f.persistence.state.acknowledgedLampAttempt, history)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeClient: { _, _ in f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
        XCTAssertEqual(restored.acknowledgedLampAttempt, history); XCTAssertNil(restored.attempt)
        XCTAssertEqual(restored.lastJob?.state, .uncertain); XCTAssertNil(restored.lampObservation)
        XCTAssertTrue(restored.lampOutcomeText?.contains("unconfirmed") == true)
    }
    func testLampNameBoundToCurrentSelectedStatusDoesNotRenewExpiredState() async throws {
        let f = try ControllerStoreFixture()
        f.api.report = .init(api_version: 1, controller_id: f.api.controllerID, session_id: f.api.sessionID,
            worker: .init(connected: true, heartbeat_age_seconds: 0), capabilities: ["set_chamber_light": true], printer: nil,
            chamber_light: .init(schema_version: 1, printer_id: "printer-a", state: "off", observed_at: f.clock.date,
                process_id: 123, window_id: 456, selected_printer_label_verified: true, online_verified: true, name: "Synthetic H2C"))
        await f.connect(); XCTAssertEqual(f.store.lampPrinterName, "Synthetic H2C")
        f.clock.date += 16; f.clock.uptime += 16
        XCTAssertNil(f.store.lampObservation); XCTAssertEqual(f.store.lampPrinterName, "Synthetic H2C")
        XCTAssertFalse(f.store.canSetChamberLight)
        f.api.report = lampReport(f, primary: true); await f.store.refresh()
        XCTAssertNil(f.store.lampPrinterName); XCTAssertNil(f.store.lampObservation)
        f.store.disconnect(); XCTAssertNil(f.store.lampPrinterName)
    }
}


// Isolated P02 connection-fault additions. No production source changes.
extension StudioControllerStoreTests {
    func testConnectionFaultHandshakeFailuresKeepUnavailableAndDurableAttempt() async throws {
        let errors: [Error] = [StudioControllerError.denied,
            URLError(.cannotConnectToHost, userInfo: [NSLocalizedDescriptionKey: "fault-secret-do-not-display"]),
            URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "fault-secret-do-not-display"])]
        for stage in ["health", "status"] {
            for failure in errors {
                let f = try await uncertainLampFixture(); let original = try XCTUnwrap(f.store.attempt)
                let healthBefore = f.api.healthCallCount, statusBefore = f.api.statusCallCount
                let submissionsBefore = f.api.submissions.count
                if stage == "health" { f.api.healthHandler = { throw failure } }
                else { f.api.statusHandler = { throw failure } }
                await f.connect()
                XCTAssertEqual(f.store.phase, .unavailable, stage)
                XCTAssertFalse(f.store.isBusy); XCTAssertFalse(f.store.statusIsFresh)
                XCTAssertFalse(f.store.canSetChamberLight); XCTAssertFalse(f.store.canAcknowledgeChamberLight)
                XCTAssertEqual(f.store.attempt, original); XCTAssertEqual(f.persistence.state.attempt, original)
                XCTAssertEqual(f.api.submissions.count, submissionsBefore)
                XCTAssertEqual(f.api.healthCallCount - healthBefore, 1)
                XCTAssertEqual(f.api.statusCallCount - statusBefore, stage == "health" ? 0 : 1)
                XCTAssertEqual(f.store.message, (failure as? StudioControllerError) == .denied
                    ? StudioControllerError.denied.localizedDescription : StudioControllerError.unavailable.localizedDescription)
                XCTAssertFalse(f.store.message?.contains("fault-secret") == true)
                f.api.healthHandler = nil; f.api.statusHandler = nil
                await f.connect(); XCTAssertEqual(f.store.phase, .connected)
                await f.store.reconcile()
                XCTAssertEqual(f.api.jobReads.last, original.request.id)
                XCTAssertEqual(f.store.attempt, original); XCTAssertEqual(f.api.submissions.count, submissionsBefore)
            }
        }
    }
    private func exerciseLateHandshake(stage: String) async throws {
        for lateFailure in [false, true] {
            let f = try ControllerStoreFixture(); let old = f.api, current = ControllerTestAPI()
            old.report = f.report(printerID: "old-target")
            current.report = f.report(session: current.sessionID, printerID: "current-target", controller: current.controllerID)
            var factories = 0
            let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
                makeClient: { _, _ in factories += 1; return factories == 1 ? old : current },
                now: { f.clock.date }, uptime: { f.clock.uptime })
            var healthReply: CheckedContinuation<StudioControllerHealth, Error>?
            var statusReply: CheckedContinuation<StudioControllerStatus, Error>?
            if stage == "health" {
                old.healthHandler = { try await withCheckedThrowingContinuation { healthReply = $0 } }
            } else {
                old.statusHandler = { try await withCheckedThrowingContinuation { statusReply = $0 } }
            }
            let task = Task { await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false) }
            for _ in 0..<1000 where healthReply == nil && statusReply == nil { await Task.yield() }
            XCTAssertEqual(store.phase, .connecting)
            store.disconnect()
            await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
            XCTAssertEqual(store.phase, .connected); XCTAssertEqual(factories, 2)
            XCTAssertEqual(store.status?.printer?.id, "current-target"); XCTAssertEqual(store.status?.controller_id, current.controllerID)
            let note = store.message
            if let reply = healthReply {
                if lateFailure { reply.resume(throwing: StudioControllerError.denied) }
                else { reply.resume(returning: .init(api_version: 1, controller_id: old.controllerID, ok: true)) }
            } else {
                let reply = try XCTUnwrap(statusReply)
                if lateFailure { reply.resume(throwing: URLError(.timedOut)) }
                else { reply.resume(returning: old.report) }
            }
            await task.value
            XCTAssertEqual(store.phase, .connected); XCTAssertFalse(store.isBusy)
            XCTAssertEqual(store.status?.controller_id, current.controllerID)
            XCTAssertEqual(store.status?.session_id, current.sessionID)
            XCTAssertEqual(store.status?.printer?.id, "current-target"); XCTAssertEqual(store.message, note)
            XCTAssertTrue(store.statusIsFresh); XCTAssertEqual(factories, 2)
            XCTAssertTrue(old.submissions.isEmpty); XCTAssertTrue(current.submissions.isEmpty)
            XCTAssertNil(f.persistence.state.attempt)
        }
    }
    func testConnectionFaultOldHealthReplyCannotOverwriteNewConnection() async throws {
        try await exerciseLateHandshake(stage: "health")
    }
    func testConnectionFaultOldStatusReplyCannotOverwriteNewConnection() async throws {
        try await exerciseLateHandshake(stage: "status")
    }
    func testConnectionFaultUnresolvedLampAndPrintRejectEndpointOrPinBeforeClientCreation() async throws {
        let replacementCertificate = Data(base64Encoded: "MIIBfDCCASKgAwIBAgIJAMnSXcCOZrtcMAoGCCqGSM49BAMCMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDAeFw0yNjEwMTQwODM1NThaFw0yNjEwMjEwODM1NThaMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABP14xvByoNr+Lp/eD8ohBCe7xPbDS7X0yK00SHfdTE8XT+9IpkFxs37q8W0yJPkjGbXCwRc17royAIYokeMnqVOjUTBPMBoGA1UdEQQTMBGCD2NvbnRyb2xsZXIudGVzdDATBgNVHSUEDDAKBggrBgEFBQcDATAOBgNVHQ8BAf8EBAMCB4AwDAYDVR0TAQH/BAIwADAKBggqhkjOPQQDAgNIADBFAiBrY3hwSsSqrOq5CJ+w1kQ6DfozMVWO+voR/SI9zQdaZAIhAKXIbh6ww9+BKhxm/crfmsiV0JSCcRiS6I1u1b0Hp3e0")!
        for kind in ["lamp", "print"] {
            let f: ControllerStoreFixture
            var folder: URL?
            if kind == "lamp" { f = try await uncertainLampFixture() }
            else {
                let (fixture, packageFolder, package, _, proof) = try await supervisedPrintFixture()
                f = fixture; folder = packageFolder
                let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
                await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
                let request = try XCTUnwrap(f.store.attempt?.request)
                f.api.lookupJob = supervisedPrintJob(f, request: request, proof: proof, state: .uncertain)
                await f.store.reconcile()
            }
            defer { if let folder { try? FileManager.default.removeItem(at: folder) } }
            let original = try XCTUnwrap(f.store.attempt); XCTAssertEqual(original.job?.state, .uncertain)
            let before = f.api.submissions.count
            let endpoint = try StudioControllerConfiguration(address: "https://replacement.test:9443",
                certificate: f.configuration.certificateDER, fingerprint: f.configuration.certificateSHA256)
            let pin = try StudioControllerConfiguration(address: f.configuration.baseURL.absoluteString,
                certificate: replacementCertificate, fingerprint: StudioControllerConfiguration.sha256(replacementCertificate))
            var factories = 0
            let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
                makeClient: { _, _ in factories += 1; return f.api }, now: { f.clock.date }, uptime: { f.clock.uptime })
            for changed in [endpoint, pin] {
                await restored.connect(configuration: changed, token: "synthetic-controller-token", remember: false)
                XCTAssertEqual(factories, 0, "Replacement must be refused before a client receives any token.")
                XCTAssertEqual(restored.phase, .disconnected); XCTAssertEqual(restored.attempt, original)
                XCTAssertEqual(f.persistence.state.attempt, original); XCTAssertEqual(f.api.submissions.count, before)
                XCTAssertEqual(restored.message, StudioControllerError.unresolvedAttempt.localizedDescription)
            }
            await restored.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: false)
            XCTAssertEqual(restored.phase, .connected); XCTAssertEqual(factories, 1)
            await restored.reconcile()
            XCTAssertEqual(f.api.jobReads.last, original.request.id); XCTAssertEqual(restored.attempt, original)
            XCTAssertEqual(f.api.submissions.count, before)
        }
    }
}


extension StudioControllerStoreTests {
    func testAutomaticPrepareInspectionResolvesSameUUIDWithoutOpeningAgain() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupHandler = { _ in f.api.job(request, state: f.api.jobReads.count == 1 ? .uncertain : .succeeded) }
        f.api.inspectionJob = f.api.job(request, state: .uncertain)
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.inspections.map(\.id), [request.id]); XCTAssertEqual(f.api.jobReads, [request.id, request.id])
        XCTAssertEqual(f.api.submissions, [request]); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertNil(f.store.attempt); XCTAssertNil(f.persistence.state.attempt)
        XCTAssertEqual(f.store.lastJob?.state, .succeeded)
        XCTAssertTrue(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertFalse(f.store.canSend(.print)); XCTAssertTrue(f.api.reviewCreates.isEmpty)
    }
    func testAutomaticPrepareInspectionUnresolvedIsBoundedAndPostsOnlyOnce() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(request, state: .uncertain)
        f.api.inspectionJob = f.api.job(request, state: .uncertain)
        await f.store.reconcile(); let readsBefore = f.api.jobReads.count
        XCTAssertNotNil(f.store.jobObservationID)
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.inspections.map(\.id), [request.id])
        XCTAssertEqual(f.api.jobReads.count - readsBefore, 18)
        XCTAssertEqual(f.api.submissions, [request]); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertEqual(f.store.attempt?.job?.state, .uncertain); XCTAssertNotNil(f.persistence.state.attempt)
        XCTAssertFalse(f.store.isBusy); XCTAssertTrue(f.store.message?.contains("will not be sent again") == true)
    }
    func testAutomaticPrepareInspectionNeverObservesUncertainPhysicalPrint() async throws {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        let request = try XCTUnwrap(f.store.attempt?.request)
        f.api.lookupJob = supervisedPrintJob(f, request: request, proof: proof, state: .uncertain)
        await f.store.reconcile(); let readCount = f.api.jobReads.count, submissionCount = f.api.submissions.count
        XCTAssertNotNil(f.store.jobObservationID)
        // The same UUID is now eligible for read-only foreground tracking; no preparation inspection is requested.
        XCTAssertEqual(f.api.jobReads.count, readCount); XCTAssertEqual(f.api.submissions.count, submissionCount)
        XCTAssertTrue(f.api.inspections.isEmpty); XCTAssertEqual(f.store.printState, .uncertain)
        XCTAssertNotNil(f.persistence.state.attempt)
    }
    func testAutomaticPrepareInspectionWrongControllerStopsBeforeInspection() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(request, state: .uncertain)
        f.api.statusHandler = { f.report(controller: UUID()) }
        await f.store.observeExistingJob()
        XCTAssertTrue(f.api.inspections.isEmpty); XCTAssertEqual(f.api.jobReads, [request.id])
        XCTAssertEqual(f.store.attempt?.request, request); XCTAssertEqual(f.api.submissions, [request])
        XCTAssertFalse(f.store.isBusy)
    }
    func testAutomaticPrepareInspectionLostReplyOnlyContinuesGETs() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupHandler = { _ in f.api.job(request, state: f.api.jobReads.count == 1 ? .uncertain : .succeeded) }
        f.api.inspectionError = URLError(.timedOut)
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.inspections.map(\.id), [request.id]); XCTAssertEqual(f.api.jobReads, [request.id, request.id])
        XCTAssertEqual(f.api.submissions, [request]); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.store.lastJob?.state, .succeeded)
    }
    func testAutomaticPrepareInspectionWrongReplyKeepsOriginalAttempt() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(request, state: .uncertain)
        let other = StudioControllerRequest(id: UUID(), kind: request.kind, controller_id: request.controller_id,
            session_id: request.session_id, printer_id: request.printer_id,
            parameters: request.parameters, artifact_id: request.artifact_id)
        f.api.inspectionJob = f.api.job(other, state: .succeeded)
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.inspections.map(\.id), [request.id]); XCTAssertEqual(f.api.jobReads, [request.id])
        XCTAssertEqual(f.store.attempt?.request, request); XCTAssertEqual(f.store.lastJob?.state, .uncertain)
        XCTAssertEqual(f.api.submissions, [request]); XCTAssertNotNil(f.persistence.state.attempt)
    }
    func testAutomaticPrepareInspectionRetriesContextFailureBeforeItsOnlyPOST() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(request, state: .uncertain)
        var contextReads = 0
        let currentSession = UUID()
        f.api.statusHandler = {
            contextReads += 1
            if contextReads == 1 { throw URLError(.timedOut) }
            return f.report(session: currentSession)
        }
        f.api.inspectionJob = f.api.job(request, state: .succeeded)
        await f.store.observeExistingJob()
        XCTAssertEqual(contextReads, 2)
        XCTAssertEqual(f.api.inspections.map(\.id), [request.id])
        XCTAssertEqual(f.api.inspections.first?.sessionID, currentSession)
        XCTAssertEqual(f.api.inspections.first?.printerID, request.printer_id)
        XCTAssertEqual(f.api.submissions, [request]); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.store.lastJob?.state, .succeeded)
        XCTAssertFalse(f.store.isBusy)
    }
    func testAutomaticPrepareInspectionContextRetryThenLostPOSTReplyNeverRepeatsPOST() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first)
        f.api.lookupJob = f.api.job(request, state: .uncertain)
        var contextReads = 0
        f.api.statusHandler = {
            contextReads += 1
            if contextReads == 1 { throw URLError(.timedOut) }
            return f.report()
        }
        f.api.inspectionError = URLError(.networkConnectionLost)
        await f.store.observeExistingJob()
        XCTAssertEqual(contextReads, 2)
        XCTAssertEqual(f.api.inspections.map(\.id), [request.id])
        XCTAssertGreaterThan(f.api.jobReads.count, 2)
        XCTAssertEqual(f.api.submissions, [request]); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertEqual(f.store.attempt?.job?.state, .uncertain); XCTAssertNotNil(f.persistence.state.attempt)
        XCTAssertFalse(f.store.isBusy)
    }
    func testAutomaticPrepareInspectionLateContextAfterBackgroundDoesNotPOST() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first); f.api.lookupJob = f.api.job(request, state: .uncertain)
        var continuation: CheckedContinuation<StudioControllerStatus, Error>?
        f.api.statusHandler = { try await withCheckedThrowingContinuation { continuation = $0 } }
        let task = Task { await f.store.observeExistingJob() }
        for _ in 0..<100 where continuation == nil { await Task.yield() }
        let pending = try XCTUnwrap(continuation); f.store.enteredBackground(); pending.resume(returning: f.report())
        await task.value
        XCTAssertTrue(f.api.inspections.isEmpty); XCTAssertEqual(f.api.submissions, [request])
        XCTAssertEqual(f.store.attempt?.job?.state, .uncertain); XCTAssertNotNil(f.persistence.state.attempt)
        XCTAssertFalse(f.store.isBusy)
    }
    func testAutomaticPrepareInspectionDuplicateObserverAndLateReplyDoNotAccept() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first); f.api.lookupJob = f.api.job(request, state: .uncertain)
        var continuation: CheckedContinuation<StudioControllerJob, Error>?
        f.api.inspectionHandler = { _ in try await withCheckedThrowingContinuation { continuation = $0 } }
        let task = Task { await f.store.observeExistingJob() }
        for _ in 0..<100 where continuation == nil { await Task.yield() }
        let pending = try XCTUnwrap(continuation)
        await f.store.observeExistingJob(); XCTAssertEqual(f.api.inspections.count, 1)
        task.cancel(); pending.resume(returning: f.api.job(request, state: .succeeded)); await task.value
        XCTAssertEqual(f.store.attempt?.job?.state, .uncertain); XCTAssertEqual(f.api.submissions, [request])
        XCTAssertNotNil(f.persistence.state.attempt); XCTAssertFalse(f.store.isBusy)
    }
    func testAutomaticPrepareInspectionDoesNotStartAfterOriginalBudget() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first); f.api.lookupJob = f.api.job(request, state: .uncertain)
        f.api.statusHandler = { f.clock.uptime += 90; return f.report() }
        await f.store.observeExistingJob()
        XCTAssertTrue(f.api.inspections.isEmpty); XCTAssertEqual(f.api.jobReads, [request.id])
        XCTAssertEqual(f.store.attempt?.job?.state, .uncertain); XCTAssertFalse(f.store.isBusy)
    }
    func testAutomaticPrepareInspectionUsesCurrentSessionWithoutChangingTarget() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first), currentSession = UUID()
        f.api.lookupJob = f.api.job(request, state: .uncertain)
        f.api.statusHandler = { f.report(session: currentSession, printer: false) }
        f.api.inspectionJob = f.api.job(request, state: .succeeded)
        await f.store.observeExistingJob()
        XCTAssertEqual(f.api.inspections.count, 1); XCTAssertEqual(f.api.inspections.first?.sessionID, currentSession)
        XCTAssertEqual(f.api.inspections.first?.printerID, request.printer_id)
        XCTAssertEqual(f.api.submissions, [request]); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertNil(f.store.attempt)
    }
}


extension StudioControllerStoreTests {
    func testAutomaticPrepareInspectionInactiveDuringContextReleasesBusyAndResumes() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first); f.api.lookupJob = f.api.job(request, state: .uncertain)
        var continuation: CheckedContinuation<StudioControllerStatus, Error>?
        f.api.statusHandler = { try await withCheckedThrowingContinuation { continuation = $0 } }
        let task = Task { await f.store.observeExistingJob() }
        for _ in 0..<100 where continuation == nil { await Task.yield() }
        let pending = try XCTUnwrap(continuation); XCTAssertTrue(f.store.isBusy)
        f.store.suspendJobObservation(); task.cancel(); pending.resume(returning: f.report()); await task.value
        XCTAssertEqual(f.store.phase, .connected); XCTAssertFalse(f.store.isBusy)
        XCTAssertEqual(f.store.attempt?.job?.state, .uncertain); XCTAssertNotNil(f.persistence.state.attempt)
        XCTAssertTrue(f.api.inspections.isEmpty); XCTAssertEqual(f.api.submissions, [request])
        f.api.statusHandler = nil; f.api.lookupJob = f.api.job(request, state: .succeeded)
        await f.store.observeExistingJob()
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.store.lastJob?.state, .succeeded)
        XCTAssertEqual(f.api.submissions, [request]); XCTAssertEqual(f.api.uploads.count, 1)
    }
    func testAutomaticPrepareInspectionInactiveDuringReplyReleasesBusyAndAllowsManualCheck() async throws {
        let f = try ControllerStoreFixture(jobPollSleep: { _ in }); f.enableKnownModelReports(); await f.connect()
        let (folder, package) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        await f.store.prepareForPrinter(package: package, plateIndex: 1, currentRevision: { 7 })
        let request = try XCTUnwrap(f.api.submissions.first); f.api.lookupJob = f.api.job(request, state: .uncertain)
        var continuation: CheckedContinuation<StudioControllerJob, Error>?
        f.api.inspectionHandler = { _ in try await withCheckedThrowingContinuation { continuation = $0 } }
        let task = Task { await f.store.observeExistingJob() }
        for _ in 0..<100 where continuation == nil { await Task.yield() }
        let pending = try XCTUnwrap(continuation); XCTAssertTrue(f.store.isBusy)
        f.store.suspendJobObservation(); task.cancel(); pending.resume(returning: f.api.job(request, state: .succeeded)); await task.value
        XCTAssertEqual(f.store.phase, .connected); XCTAssertFalse(f.store.isBusy)
        XCTAssertEqual(f.store.attempt?.job?.state, .uncertain); XCTAssertNotNil(f.persistence.state.attempt)
        XCTAssertEqual(f.api.inspections.map(\.id), [request.id]); XCTAssertEqual(f.api.submissions, [request])
        f.api.inspectionHandler = nil; f.api.lookupJob = f.api.job(request, state: .succeeded)
        await f.store.reconcile()
        XCTAssertNil(f.store.attempt); XCTAssertEqual(f.store.lastJob?.state, .succeeded)
        XCTAssertEqual(f.api.inspections.map(\.id), [request.id]); XCTAssertEqual(f.api.submissions, [request])
    }
}

extension StudioControllerStoreTests {
    func testPairedNativeFinalPrintUsesExactPersistedJobWithoutLegacyGrantRoute() async throws {
        let (f, folder, package, identity, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        defer { try? FileManager.default.removeItem(at: folder) }
        f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true, "paired_print_confirmation": true], state: "unknown", cloud: nil)
        await f.store.refresh()
        XCTAssertTrue(f.api.nativeConfirmationIDs.isEmpty)
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        var confirmedRequestID: UUID?
        f.api.nativeConfirmationHandler = { intent, approved, client, requestID, stage, date in
            XCTAssertEqual(approved, proof.review); XCTAssertEqual(client, identity.id); XCTAssertTrue(approved.matches(intent))
            confirmedRequestID = requestID; XCTAssertEqual(stage, f.api.submissions.first?.id); XCTAssertEqual(date, f.clock.date)
            var fields = try XCTUnwrap(self.guardedAuthorization(f, proof: proof).dispatchAuthorization).fields
            fields["schema_version"] = .integer(2); fields["source"] = .string("paired_native_dispatch_authorization")
            fields["intended_request_id"] = .string(requestID.uuidString.lowercased())
            fields["owner_expires_at"] = .string(self.printDate(f.clock.date.addingTimeInterval(30)))
            return try .init(review: approved, dispatchAuthorization: .init(fields: fields), authorizationBlocker: nil)
        }
        f.api.submitHandler = { request in
            XCTAssertEqual(f.persistence.state.attempt?.request, request)
            XCTAssertEqual(request.id, confirmedRequestID)
            return f.api.job(request, state: .accepted)
        }
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        XCTAssertEqual(f.api.nativeConfirmationIDs, [try XCTUnwrap(confirmedRequestID)]); XCTAssertTrue(f.api.authorizationRequests.isEmpty)
        XCTAssertEqual(f.api.submissions.count, 2); XCTAssertEqual(f.api.uploads.count, 1)
    }

    func testPairedFinalTapWaitsForReadAndDuplicateTapCannotSubmitAgain() async throws {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        defer { try? FileManager.default.removeItem(at: folder) }
        f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true, "paired_print_confirmation": true], state: "unknown", cloud: nil)
        await f.store.refresh()
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        var reply: CheckedContinuation<StudioControllerStatus, Error>?
        f.api.statusHandler = { try await withCheckedThrowingContinuation { reply = $0 } }
        let refresh = Task { await f.store.maintainConnection() }
        for _ in 0..<1000 where reply == nil { await Task.yield() }
        let held = try XCTUnwrap(reply), tappedAt = f.clock.date
        let printTask = Task { await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 }) }
        for _ in 0..<1000 where f.store.printState != .checking { await Task.yield() }
        XCTAssertEqual(f.store.printState, .checking)
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        XCTAssertTrue(f.api.nativeConfirmationIDs.isEmpty)
        XCTAssertEqual(f.api.submissions.count, 1)
        f.clock.date += 2; f.clock.uptime += 2
        f.api.nativeConfirmationHandler = { _, approved, _, requestID, _, confirmedAt in
            XCTAssertEqual(confirmedAt, tappedAt, "Waiting must not renew the time of the final human tap")
            var fields = try XCTUnwrap(self.guardedAuthorization(f, proof: proof).dispatchAuthorization).fields
            fields["schema_version"] = .integer(2); fields["source"] = .string("paired_native_dispatch_authorization")
            fields["intended_request_id"] = .string(requestID.uuidString.lowercased())
            fields["owner_expires_at"] = .string(self.printDate(tappedAt.addingTimeInterval(30)))
            return try .init(review: approved, dispatchAuthorization: .init(fields: fields), authorizationBlocker: nil)
        }
        f.api.submitHandler = { f.api.job($0, state: .accepted) }
        f.api.statusHandler = nil; held.resume(returning: f.api.report)
        await refresh.value; await printTask.value
        XCTAssertEqual(f.api.nativeConfirmationIDs.count, 1)
        XCTAssertEqual(f.api.submissions.count, 2); XCTAssertEqual(f.api.uploads.count, 1)
        XCTAssertTrue(f.api.authorizationRequests.isEmpty)
    }

    func testFinalTapWaitingForStatusCannotOutliveCancellationOrReview() async throws {
        for failure in ["cancel", "expired", "disconnect"] {
            let (f, folder, package, _, _) = try await supervisedPrintFixture(reviewLifetime: 120)
            defer { try? FileManager.default.removeItem(at: folder) }
            f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true, "paired_print_confirmation": true])
            await f.store.refresh()
            let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
            var reply: CheckedContinuation<StudioControllerStatus, Error>?
            f.api.statusHandler = { try await withCheckedThrowingContinuation { reply = $0 } }
            let refresh = Task { await f.store.refresh() }
            for _ in 0..<1000 where reply == nil { await Task.yield() }
            let held = try XCTUnwrap(reply)
            let printTask = Task { await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 }) }
            for _ in 0..<1000 where f.store.printState != .checking { await Task.yield() }
            if failure == "cancel" { printTask.cancel() }
            if failure == "expired" { f.clock.uptime += 121; f.clock.date += 121 }
            if failure == "disconnect" { f.store.disconnect() }
            f.api.statusHandler = nil; held.resume(returning: f.api.report)
            await refresh.value; await printTask.value
            XCTAssertTrue(f.api.nativeConfirmationIDs.isEmpty, failure)
            XCTAssertEqual(f.api.submissions.count, 1, failure)
            XCTAssertEqual(f.store.printState, .notSent, failure)
        }
    }

    func testPairedNativeLostConfirmationDoesNotFallBackOrSubmitPrint() async throws {
        let (f, folder, package, _, _) = try await supervisedPrintFixture(reviewLifetime: 120)
        defer { try? FileManager.default.removeItem(at: folder) }
        f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true, "paired_print_confirmation": true], state: "unknown", cloud: nil)
        await f.store.refresh()
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.api.nativeConfirmationHandler = { _, _, _, _, _, _ in throw URLError(.networkConnectionLost) }
        await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
        XCTAssertEqual(f.api.nativeConfirmationIDs.count, 1); XCTAssertTrue(f.api.authorizationRequests.isEmpty)
        XCTAssertEqual(f.api.submissions.count, 1); XCTAssertNil(f.store.attempt)
        XCTAssertTrue(f.store.message?.contains("Review the prepared package again") == true)
        XCTAssertFalse(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
        XCTAssertTrue(f.store.canReviewPreparedPrint(package: package, plateIndex: 1, currentRevision: 7))
        let retainedReview = f.store.printReview?.review
        await f.store.refresh()
        XCTAssertEqual(f.store.printReview?.review, retainedReview)
        XCTAssertNil(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        XCTAssertEqual(f.api.nativeConfirmationIDs.count, 1)
        XCTAssertEqual(f.api.uploads.count, 1, "Recover by reviewing the existing package; do not upload or prepare it again.")
    }

    func testUnsubmittedPrintFailureSurvivesRepeatedBackgroundAndReconnect() async throws {
        for unavailable in [false, true] {
            let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
            defer { try? FileManager.default.removeItem(at: folder) }
            f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true], state: "unknown", cloud: nil)
            await f.store.refresh()
            let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
            f.api.authorizationHandler = { _, _, _ in
                if !unavailable { throw URLError(.networkConnectionLost) }
                return try .init(review: proof.review, dispatchAuthorization: nil, authorizationBlocker: "owner_supervised_readiness_unavailable")
            }
            await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 })
            let expected: StudioControllerStore.PrintOperationState = unavailable ? .authorizationUnavailable : .notSent
            XCTAssertEqual(f.store.printState, expected)
            let explanation = try XCTUnwrap(f.store.printExplanation)
            f.store.enteredBackground(); f.store.enteredBackground()
            await f.store.maintainConnection()
            XCTAssertEqual(f.store.phase, .connected)
            XCTAssertEqual(f.store.printState, expected)
            XCTAssertEqual(f.store.printExplanation, explanation)
            XCTAssertNil(f.store.attempt)
            XCTAssertFalse(f.store.canPrintPreparedPackage(package, plateIndex: 1, currentRevision: 7))
            XCTAssertEqual(f.api.submissions.count, 1)
            XCTAssertEqual(f.api.authorizationRequests.count, 1)
        }
    }

    func testResetDuringPrintPOSTPreservesUncertaintyAndOnlyReconcilesOriginalJob() async throws {
        let (f, folder, package, _, proof) = try await supervisedPrintFixture(reviewLifetime: 120)
        defer { try? FileManager.default.removeItem(at: folder) }
        f.api.report = f.report(capabilities: ["supervised_dispatch_authorize": true], state: "unknown", cloud: nil)
        await f.store.refresh()
        let confirmation = try XCTUnwrap(f.store.capturePrintConfirmation(package: package, plateIndex: 1, currentRevision: 7))
        f.api.authorizationHandler = { _, _, _ in try self.guardedAuthorization(f, proof: proof) }
        var reply: CheckedContinuation<StudioControllerJob, Error>?
        f.api.submitHandler = { _ in try await withCheckedThrowingContinuation { reply = $0 } }
        let sending = Task { await f.store.submitPrint(package: package, plateIndex: 1, confirmation: confirmation, currentRevision: { 7 }) }
        // Up to 5 s for the submission to reach the fake API (a busy machine is slow).
        let deadline = Date().addingTimeInterval(5)
        while reply == nil && Date() < deadline { await Task.yield(); try await Task.sleep(nanoseconds: 1_000_000) }
        let held = try XCTUnwrap(reply), original = try XCTUnwrap(f.store.attempt)
        XCTAssertEqual(f.persistence.state.attempt, original)
        f.store.enteredBackground(); f.store.enteredBackground()
        await f.store.maintainConnection()
        XCTAssertEqual(f.store.printState, .uncertain)
        XCTAssertNil(f.store.printExplanation)
        held.resume(throwing: URLError(.networkConnectionLost)); await sending.value
        XCTAssertEqual(f.store.attempt, original)
        XCTAssertEqual(f.persistence.state.attempt, original)
        XCTAssertEqual(f.api.submissions.count, 2)
        f.api.lookupJob = f.api.job(original.request, state: .accepted)
        await f.store.reconcile()
        XCTAssertEqual(f.api.jobReads, [original.request.id])
        XCTAssertEqual(f.store.attempt?.request.id, original.request.id)
        XCTAssertEqual(f.store.printState, .queued)
        XCTAssertEqual(f.api.submissions.count, 2)
    }

    private func nativeTaskFixture(_ f: ControllerStoreFixture) throws -> StudioControllerTaskControlSnapshot {
        let fields: [String: StudioControllerValue] = ["schema_version": .integer(1),
            "printer_id": .string(try XCTUnwrap(f.report().printer?.id)), "serial_sha256": .string(String(repeating: "a", count: 64)),
            "adapter_session_id": .string(UUID().uuidString.lowercased()), "job_id": .string("9223372036854775807"),
            "task_id": .string("opaque-task-A"), "filename": .string("current-print.gcode.3mf"),
            "observation_id": .string(UUID().uuidString.lowercased()), "state": .string("RUNNING"), "observed_at": .string(printDate(f.clock.date))]
        let envelope: [String: StudioControllerValue] = ["schema_version": .integer(1), "task": .object(fields),
            "capabilities": .object(["pause": .bool(true), "resume": .bool(false), "stop": .bool(true)])]
        return try StudioControllerCoding.decoder().decode(StudioControllerTaskControlSnapshot.self, from: StudioControllerCoding.encoder().encode(envelope))
    }
    private func reportWithControl(_ f: ControllerStoreFixture, _ control: StudioControllerTaskControlSnapshot) -> StudioControllerStatus {
        let base = f.report()
        return .init(api_version: base.api_version, controller_id: base.controller_id, session_id: base.session_id,
            worker: base.worker, capabilities: base.capabilities,
            printer: base.printer.map { .init(id: $0.id, name: $0.name, state: $0.state, observed_at: $0.observed_at, cloud_connected: $0.cloud_connected,
                identity: .init(schema_version: 1, serial_sha256: String(repeating: "a", count: 64), source: "connect_selected_device_ui")) }, task_control: control)
    }
    func testTaskControlPersistsBeforeSinglePOSTAndLostReplyOnlyUsesSameIDGET() async throws {
        let (folder, _) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        let identity = try StudioControllerLocalClientIdentity.loadOrCreate(at: folder.appendingPathComponent("identity.json"))
        let f = try ControllerStoreFixture(identity: identity); await f.connect()
        let control = try nativeTaskFixture(f); f.api.report = reportWithControl(f, control); await f.store.refresh()
        XCTAssertTrue(f.store.canControlTask(.pause)); XCTAssertFalse(f.store.canControlTask(.resume))
        f.api.taskSubmitHandler = { request in
            XCTAssertEqual(f.persistence.state.taskControlAttempt?.request, request)
            throw URLError(.networkConnectionLost)
        }
        await f.store.controlTask(.pause, expected: control.task)
        let request = try XCTUnwrap(f.api.taskSubmissions.first)
        XCTAssertTrue(f.store.taskControlAttempt?.isUnresolved ?? false); XCTAssertFalse(f.store.canControlTask(.stop))
        XCTAssertTrue(f.store.blocksInformationalPrompt)
        f.api.taskReadHandler = { id in
            XCTAssertEqual(id, request.id)
            return try .init(fields: ["request": .object(request.fields), "state": .string("uncertain"),
                "input_started_at": .number(f.clock.date.timeIntervalSince1970), "result": .null, "error": .string("task_control_outcome_unknown")])
        }
        await f.store.checkTaskControl(); await f.store.checkTaskControl()
        XCTAssertEqual(f.api.taskSubmissions.count, 1); XCTAssertEqual(f.api.taskReads, [request.id, request.id])
        XCTAssertEqual(f.persistence.state.taskControlAttempt?.request, request)
        let restored = StudioControllerStore(credentials: f.credentials, persistence: f.persistence, makeClient: { _, _ in f.api },
            now: { f.clock.date }, uptime: { f.clock.uptime }, clientIdentity: identity)
        XCTAssertTrue(restored.blocksInformationalPrompt, "An unresolved control remains protected without a current task report")
    }
    func testTaskControlRejectsChangedTaskStopWithoutConfirmationAndExpiredSameObservation() async throws {
        let (folder, _) = try packageFixture(); defer { try? FileManager.default.removeItem(at: folder) }
        let identity = try StudioControllerLocalClientIdentity.loadOrCreate(at: folder.appendingPathComponent("identity.json"))
        let f = try ControllerStoreFixture(identity: identity); await f.connect()
        let control = try nativeTaskFixture(f); f.api.report = reportWithControl(f, control); await f.store.refresh()
        await f.store.controlTask(.stop, expected: control.task)
        var other = control.task.fields; other["job_id"] = .string("44")
        await f.store.controlTask(.pause, expected: try .init(fields: other))
        XCTAssertTrue(f.api.taskSubmissions.isEmpty)
        f.clock.date += 16; f.clock.uptime += 16; await f.store.refresh()
        XCTAssertNil(f.store.currentControlTask); XCTAssertFalse(f.store.canControlTask(.pause))
    }
}


extension StudioControllerStoreTests {
    func testControllerOnlyCurrentPrintExpiresAndCannotEnableTaskControls() async throws {
        let f = try ControllerStoreFixture(); await f.connect()
        let control = try nativeTaskFixture(f), base = reportWithControl(f, control), stage = UUID().uuidString.lowercased()
        let sample: [String: StudioControllerValue] = ["schema_version": .integer(1), "observation_id": .string(UUID().uuidString.lowercased()),
            "serial_sha256": .string(String(repeating: "a",count:64)), "process_id": .integer(100),
            "process_started_at": .number(f.clock.date.timeIntervalSince1970-100), "observed_at": .string(printDate(f.clock.date)),
            "staged_filename": .string("stage-"+stage+".gcode.3mf"), "phase": .string("printing")]
        let fields: [String: StudioControllerValue] = ["schema_version": .integer(1), "source": .string("connect_device_ui"),
            "controller_id": .string(base.controller_id.uuidString.lowercased()), "session_id": .string(base.session_id.uuidString.lowercased()),
            "printer_id": .string(try XCTUnwrap(base.printer?.id)), "controller_request_id": .string(UUID().uuidString.lowercased()),
            "stage_request_id": .string(stage), "observation": .object(sample)]
        let observed = try StudioControllerObservedPrint(fields: fields)
        f.api.report = .init(api_version:1,controller_id:base.controller_id,session_id:base.session_id,worker:base.worker,
            capabilities:base.capabilities,printer:base.printer,observed_print:observed)
        await f.store.refresh()
        XCTAssertEqual(f.store.currentObservedPrint?.phaseTitle,"Printing")
        XCTAssertNil(f.store.currentControlTask);XCTAssertFalse(f.store.canControlTask(.pause))
        f.clock.uptime += 16 // A frozen wall clock cannot keep the card fresh.
        await f.store.refresh()
        XCTAssertNil(f.store.currentObservedPrint)
        var invalid = fields;invalid["stage_request_id"] = .string(UUID().uuidString.lowercased())
        XCTAssertThrowsError(try StudioControllerObservedPrint(fields:invalid))
    }
    func testControlTaskSerialMustMatchFreshSelectedPrinter() async throws {
        let f = try ControllerStoreFixture();await f.connect()
        let control = try nativeTaskFixture(f)
        var wrong = control.task.fields;wrong["serial_sha256"] = .string(String(repeating:"b",count:64))
        let envelope: [String:StudioControllerValue] = ["schema_version":.integer(1),"task":.object(wrong),
            "capabilities":.object(["pause":.bool(true),"resume":.bool(false),"stop":.bool(true)])]
        let modified = try StudioControllerCoding.decoder().decode(StudioControllerTaskControlSnapshot.self,from:StudioControllerCoding.encoder().encode(envelope))
        f.api.report = reportWithControl(f,modified);await f.store.refresh()
        XCTAssertNil(f.store.currentControlTask);XCTAssertFalse(f.store.canControlTask(.pause))
    }
}

/// Fake MQTT only; these tests never create a socket or inspect real credentials.
private final class ManualMacFenceTransport: StudioLANTransport, @unchecked Sendable {
    var event: (@Sendable (StudioLANEvent) -> Void)?
    var commands: [Data] = []
    var disconnects = 0
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { self.event = event }
    func disconnect() { disconnects += 1 }
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands.append(json); completion(true) }
}

// MARK: - Happy eyeballs between home and the paired Mac (StudioRouteRace)

/// The race's head start, fired by hand, and where the test says home is.
@MainActor private final class ControllerRaceWork {
    var homeLikely = true, homeDown = false
    var delays: [TimeInterval] = []
    var pending: [@MainActor @Sendable () -> Void] = []
    func fire() { let work = pending; pending.removeAll(); work.forEach { $0() } }
    /// `delay` nil: at once when home is not likely, after 0.3 s when it is.
    func race(delay: TimeInterval? = nil) -> StudioRouteRace {
        StudioRouteRace(remoteDelay: { [self] _ in delay ?? (homeLikely ? StudioRouteRace.onLinkHeadStart : 0) },
                        localRouteLikely: { [self] _ in homeLikely },
                        schedule: { [self] seconds, work in delays.append(seconds); pending.append(work) })
    }
}

extension StudioControllerStoreTests {
    func testControllerPathChangeDuringStatusReadHandsOffAfterTheReadFinishes() async throws {
        let f = try ControllerStoreFixture(), work = ControllerRaceWork(), sleeper = ControllerConnectionTestSleep()
        var remoteStarts = 0
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                if route == .local && work.homeDown { throw URLError(.cannotConnectToHost) }
                if route == .remote { remoteStarts += 1 }
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime },
            connectionPollSleep: { try await sleeper.sleep($0) }, routeRace: work.race())
        store.automaticRouteChangeAllowed = { true }
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        var pending: CheckedContinuation<StudioControllerStatus, Error>?
        f.api.statusHandler = { try await withCheckedThrowingContinuation { pending = $0 } }
        let supervision = Task { await store.maintainConnection() }
        defer { supervision.cancel() }
        for _ in 0..<1000 where pending == nil { await Task.yield() }
        let reply = try XCTUnwrap(pending)
        work.homeLikely = false
        work.homeDown = true
        store.networkChanged()
        f.clock.uptime += 2
        store.networkChanged()
        XCTAssertEqual(remoteStarts, 0)
        XCTAssertEqual(f.api.invalidationCount, 0, "A path event must leave the outstanding GET alone")
        XCTAssertTrue(sleeper.delays.isEmpty)
        f.api.statusHandler = nil
        reply.resume(returning: f.report())
        try await sleeper.waitForDelay(1)
        XCTAssertEqual(remoteStarts, 1)
        XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertEqual(f.api.statusCallCount, 3, "Coalesced events do not add a poll after the handoff")
        XCTAssertEqual(sleeper.delays, [5], "The only sleep is the normal poll after recovery")
        XCTAssertTrue(f.api.submissions.isEmpty)
        store.disconnect()
        await sleeper.stop(supervision)
    }

    func testControllerPathChangeDuringFailedHandshakeSkipsOneBackoffSleep() async throws {
        let f = try ControllerStoreFixture(), work = ControllerRaceWork(), sleeper = ControllerConnectionTestSleep()
        work.homeLikely = false
        var remoteStarts = 0, failure: CheckedContinuation<Void, Never>?
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                guard route == .remote else { throw URLError(.cannotConnectToHost) }
                remoteStarts += 1
                if remoteStarts == 2 {
                    await withCheckedContinuation { failure = $0 }
                    throw URLError(.timedOut)
                }
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime },
            connectionPollSleep: { try await sleeper.sleep($0) }, routeRace: work.race())
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        store.enteredBackground()
        let supervision = Task { await store.maintainConnection() }
        defer { supervision.cancel() }
        for _ in 0..<1000 where failure == nil { await Task.yield() }
        let finish = try XCTUnwrap(failure)
        store.networkChanged()
        store.networkChanged()
        XCTAssertEqual(remoteStarts, 2)
        XCTAssertTrue(sleeper.delays.isEmpty)
        finish.resume()
        try await sleeper.waitForDelay(1)
        XCTAssertEqual(remoteStarts, 3)
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertEqual(sleeper.delays, [5], "The queued event skips backoff only once")
        XCTAssertTrue(f.api.submissions.isEmpty)
        store.disconnect()
        await sleeper.stop(supervision)
    }

    func testControllerPathChangeHandsOffHomeBeforeTheNextPollWhenIdle() async throws {
        let f = try ControllerStoreFixture(), work = ControllerRaceWork(), sleeper = ControllerConnectionTestSleep()
        var routes: [StudioConnectionRoute] = [], remoteStartedAt: TimeInterval?
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                routes.append(route)
                if route == .local && work.homeDown { throw URLError(.cannotConnectToHost) }
                if route == .remote { remoteStartedAt = f.clock.uptime }
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime },
            connectionPollSleep: { try await sleeper.sleep($0) }, routeRace: work.race())
        var idle = false
        store.automaticRouteChangeAllowed = { idle }
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertEqual(routes, [.local])
        XCTAssertTrue(store.statusIsFresh)
        let gate = store.connectionObservationID
        let supervision = Task { await store.maintainConnection() }
        defer { supervision.cancel() }
        try await sleeper.waitForDelay(1)
        XCTAssertEqual(sleeper.delays, [5])

        work.homeLikely = false
        work.homeDown = true
        store.networkChanged()
        try await sleeper.waitForDelay(2)
        XCTAssertEqual(routes, [.local], "A path change cannot evict a session protected by the operation fences")
        XCTAssertEqual(f.api.invalidationCount, 0)
        XCTAssertTrue(store.statusIsFresh)

        idle = true
        f.clock.uptime += 1
        let changedAt = f.clock.uptime
        store.networkChanged()
        try await sleeper.waitForDelay(3)
        XCTAssertEqual(routes.filter { $0 == .remote }.count, 1)
        XCTAssertEqual(remoteStartedAt, changedAt, "The eligible path wakes the 5 s poll immediately")
        XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertEqual(store.connectionObservationID, gate)
        XCTAssertTrue(f.api.submissions.isEmpty && f.api.uploads.isEmpty && f.api.authorizationRequests.isEmpty)
        store.disconnect()
        await sleeper.stop(supervision)
    }

    func testControllerSameInterfaceSubnetChangesWakeThePollBothWays() async throws {
        let f = try ControllerStoreFixture(), work = ControllerRaceWork(), sleeper = ControllerConnectionTestSleep()
        var handshakes: [(route: StudioConnectionRoute, time: TimeInterval)] = []
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                if route == .local && work.homeDown { throw URLError(.cannotConnectToHost) }
                handshakes.append((route, f.clock.uptime))
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime },
            connectionPollSleep: { try await sleeper.sleep($0) }, routeRace: work.race())
        store.automaticRouteChangeAllowed = { true }
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertEqual(handshakes.map { $0.route }, [.local])
        let gate = store.connectionObservationID
        let supervision = Task { await store.maintainConnection() }
        defer { supervision.cancel() }
        try await sleeper.waitForDelay(1)

        work.homeLikely = false
        work.homeDown = true
        let leftHomeAt = f.clock.uptime
        store.networkChanged(pathChanged: false)
        try await sleeper.waitForDelay(2)
        XCTAssertEqual(handshakes.map { $0.route }, [.local, .remote])
        XCTAssertEqual(handshakes.last?.time, leftHomeAt)
        XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertEqual(sleeper.delays, [5, 5])

        f.clock.uptime += 1
        store.networkChanged(pathChanged: false)
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(sleeper.delays, [5, 5], "An unchanged subnet leaves the current poll asleep")
        work.homeLikely = true
        work.homeDown = false
        let returnedHomeAt = f.clock.uptime
        store.networkChanged(pathChanged: false)
        try await sleeper.waitForDelay(3)
        XCTAssertEqual(handshakes.map { $0.route }, [.local, .remote, .local])
        XCTAssertEqual(handshakes.last?.time, returnedHomeAt)
        XCTAssertFalse(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertEqual(store.connectionObservationID, gate)
        XCTAssertTrue(f.api.submissions.isEmpty && f.api.uploads.isEmpty && f.api.authorizationRequests.isEmpty)
        store.disconnect()
        await sleeper.stop(supervision)
    }

    func testControllerEstablishedAwayLossRepairsImmediatelyAndPathWakesLongBackoff() async throws {
        let f = try ControllerStoreFixture(), work = ControllerRaceWork(), sleeper = ControllerConnectionTestSleep()
        work.homeLikely = false
        var outage = false
        var remoteAttempts: [TimeInterval] = []
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                guard route == .remote else { throw URLError(.cannotConnectToHost) }
                remoteAttempts.append(f.clock.uptime)
                if outage { throw URLError(.timedOut) }
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime },
            connectionPollSleep: { try await sleeper.sleep($0) }, routeRace: work.race())
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertTrue(store.connectionUsesRemoteAccess)
        let initial = f.clock.uptime
        outage = true
        f.api.statusHandler = { throw URLError(.networkConnectionLost) }
        let supervision = Task { await store.maintainConnection() }
        defer { supervision.cancel() }
        try await sleeper.waitForDelay(1)
        XCTAssertEqual(remoteAttempts, [initial, initial], "The first repair starts without a 1 s sleep")
        XCTAssertEqual(sleeper.delays, [1], "Only a failed repair enters backoff")
        XCTAssertFalse(store.statusIsFresh)

        for (index, seconds) in [1.0, 2, 5, 10].enumerated() {
            f.clock.uptime += seconds
            sleeper.advance()
            try await sleeper.waitForDelay(index + 2)
        }
        XCTAssertEqual(sleeper.delays, [1, 2, 5, 10, 30])
        let beforeWake = remoteAttempts.count
        f.clock.uptime += 2
        store.networkChanged(pathChanged: false)
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(remoteAttempts.count, beforeWake, "An identical observation cannot spend any of the 30 s backoff")
        let pathChanged = f.clock.uptime
        store.networkChanged()
        try await sleeper.waitForDelay(6)
        XCTAssertEqual(remoteAttempts.count, beforeWake + 1)
        XCTAssertEqual(remoteAttempts.last, pathChanged)
        XCTAssertEqual(sleeper.delays.last, 30, "A path wake does not reset the failure ladder")
        store.networkChanged()
        for _ in 0..<16 { await Task.yield() }
        XCTAssertEqual(remoteAttempts.count, beforeWake + 1, "Same-time path updates cannot accelerate failed retries")

        outage = false
        f.api.statusHandler = nil
        f.clock.uptime += 1
        store.networkChanged()
        try await sleeper.waitForDelay(7)
        XCTAssertEqual(remoteAttempts.count, beforeWake + 2)
        XCTAssertEqual(remoteAttempts.last, pathChanged + 1)
        XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertTrue(f.api.submissions.isEmpty && f.api.uploads.isEmpty && f.api.authorizationRequests.isEmpty)
        store.disconnect()
        await sleeper.stop(supervision)
    }

    func testControllerRaceRecoversAfterLoopbackProxyStartupFails() async throws {
        let f = try ControllerStoreFixture(), work = ControllerRaceWork(), sleeper = ControllerConnectionTestSleep()
        work.homeLikely = false
        var remoteAttempts = 0
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                guard route == .remote else { throw URLError(.cannotConnectToHost) }
                remoteAttempts += 1
                if remoteAttempts < 3 { throw StudioRemoteAccessError.proxyUnavailable }
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime },
            connectionPollSleep: { try await sleeper.sleep($0) }, routeRace: work.race())
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertEqual(remoteAttempts, 1)
        XCTAssertEqual(store.connectionRecovery, .reconnecting)
        XCTAssertFalse(store.statusIsFresh)

        let observation = Task { await store.maintainConnection() }
        defer { observation.cancel() }
        try await sleeper.waitForDelay(1)
        XCTAssertEqual(sleeper.delays, [1])
        XCTAssertEqual(remoteAttempts, 2)
        XCTAssertEqual(f.api.statusCallCount, 0)
        sleeper.advance()
        try await sleeper.waitForDelay(2)
        XCTAssertEqual(sleeper.delays, [1, 5])
        XCTAssertEqual(remoteAttempts, 3)
        XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertEqual(f.api.healthCallCount, 1)
        XCTAssertEqual(f.api.statusCallCount, 1)
        XCTAssertTrue(f.api.uploads.isEmpty && f.api.submissions.isEmpty)

        store.disconnect()
        await sleeper.stop(observation)
        await store.maintainConnection()
        XCTAssertEqual(remoteAttempts, 3)
        XCTAssertEqual(store.phase, .disconnected)
    }

    func testControllerRaceAwayStartsTheMacAtOnceAndInvalidatesTheHomeClient() async throws {
        let f = try ControllerStoreFixture(), local = ControllerTestAPI(), work = ControllerRaceWork()
        var hung: CheckedContinuation<StudioControllerHealth, Error>?
        local.healthHandler = { try await withCheckedThrowingContinuation { hung = $0 } }
        var routes: [StudioConnectionRoute] = []
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in routes.append(route); return route == .local ? local : f.api },
            now: { f.clock.date }, uptime: { f.clock.uptime }, routeRace: work.race(delay: 0))
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertEqual(store.phase, .connected); XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertEqual(routes.count, 2); XCTAssertEqual(Set(routes), [.local, .remote]); XCTAssertTrue(work.delays.isEmpty)
        for _ in 0..<1000 where local.invalidationCount == 0 { await Task.yield() }
        XCTAssertEqual(local.invalidationCount, 1, "The unanswered home client is closed")
        XCTAssertEqual(local.statusCallCount, 0); XCTAssertEqual(f.api.invalidationCount, 0)
        XCTAssertEqual(f.api.healthCallCount, 1); XCTAssertEqual(f.api.statusCallCount, 1)
        // A late home answer changes nothing.
        hung?.resume(returning: .init(api_version: 1, controller_id: f.api.controllerID, ok: true))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(store.connectionUsesRemoteAccess); XCTAssertEqual(local.statusCallCount, 0)
        XCTAssertTrue(local.submissions.isEmpty && f.api.submissions.isEmpty)
        XCTAssertEqual(f.credentials.values[f.configuration.credentialAccount], "synthetic-controller-token")
        store.disconnect()
    }

    func testControllerRaceAtHomeWinsWithinTheHeadStartAndTheMacNeverStarts() async throws {
        let f = try ControllerStoreFixture(), work = ControllerRaceWork()
        var routes: [StudioConnectionRoute] = []
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in routes.append(route); return f.api },
            now: { f.clock.date }, uptime: { f.clock.uptime }, routeRace: work.race())
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertEqual(routes, [.local]); XCTAssertEqual(work.delays, [StudioRouteRace.onLinkHeadStart])
        XCTAssertEqual(store.phase, .connected); XCTAssertFalse(store.connectionUsesRemoteAccess)
        work.fire(); for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(routes, [.local], "Once home answered the Mac never starts")
        XCTAssertEqual(f.api.invalidationCount, 0); XCTAssertEqual(f.api.healthCallCount, 1)
        store.disconnect()
    }

    func testControllerRaceRejectedHomePeerGoesToTheMacWithoutWaitingForTheHeadStart() async throws {
        let f = try ControllerStoreFixture(), local = ControllerTestAPI(), work = ControllerRaceWork()
        local.healthHandler = { throw StudioControllerPeerError.rejectedBeforeAuthentication }
        var routes: [StudioConnectionRoute] = []
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in routes.append(route); return route == .local ? local : f.api },
            now: { f.clock.date }, uptime: { f.clock.uptime }, routeRace: work.race())
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertEqual(routes, [.local, .remote]); XCTAssertEqual(store.phase, .connected)
        XCTAssertTrue(store.connectionUsesRemoteAccess); XCTAssertEqual(local.invalidationCount, 1)
        XCTAssertEqual(local.statusCallCount, 0); XCTAssertEqual(f.api.healthCallCount, 1)
        work.fire(); for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(routes.count, 2, "The head start cannot start a second Mac leg")
        XCTAssertTrue(local.submissions.isEmpty && f.api.submissions.isEmpty)
        store.disconnect()
    }

    func testControllerRaceHomeTrustOrIdentityFailureNeverFallsThroughToTheMac() async throws {
        for error in [StudioControllerError.invalidCertificate, .denied, .invalidResponse] {
            let f = try ControllerStoreFixture(), local = ControllerTestAPI(), work = ControllerRaceWork()
            local.healthHandler = { throw error }
            var routes: [StudioConnectionRoute] = []
            let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
                makeAutomaticClient: { route, _, _ in routes.append(route); return route == .local ? local : f.api },
                now: { f.clock.date }, uptime: { f.clock.uptime }, routeRace: work.race())
            await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
            await store.maintainConnection()
            XCTAssertEqual(routes, [.local]); XCTAssertEqual(store.connectionRecovery, .needsAttention)
            work.fire(); for _ in 0..<10 { await Task.yield() }
            XCTAssertEqual(routes, [.local], "The Mac never starts after a home trust or identity failure")
            XCTAssertFalse(store.connectionUsesRemoteAccess); XCTAssertEqual(f.api.healthCallCount, 0)
            XCTAssertNil(f.credentials.values[f.configuration.credentialAccount])
            store.disconnect()
        }
    }

    func testControllerRaceAwayKeepsTheMacSessionUntilHomeIsOnLink() async throws {
        let f = try ControllerStoreFixture(), sleeper = ControllerConnectionTestSleep(), work = ControllerRaceWork()
        work.homeLikely = false; work.homeDown = true
        var routes: [StudioConnectionRoute] = []
        let store = StudioControllerStore(credentials: f.credentials, persistence: f.persistence,
            makeAutomaticClient: { route, _, _ in
                routes.append(route)
                if route == .local && work.homeDown { throw URLError(.cannotConnectToHost) }
                return f.api
            }, now: { f.clock.date }, uptime: { f.clock.uptime }, connectionPollSleep: { try await sleeper.sleep($0) },
            routeRace: work.race())
        store.automaticRouteChangeAllowed = { true }
        await store.connect(configuration: f.configuration, token: "synthetic-controller-token", remember: true)
        XCTAssertEqual(routes.count, 2); XCTAssertEqual(Set(routes), [.local, .remote])
        XCTAssertTrue(store.connectionUsesRemoteAccess); XCTAssertEqual(store.phase, .connected)
        let task = Task { await store.maintainConnection() }; try await sleeper.waitForDelay(1)
        XCTAssertEqual(routes.count, 2, "Away from home a network change keeps the working Mac session")
        XCTAssertTrue(store.connectionUsesRemoteAccess); XCTAssertEqual(store.phase, .connected)
        work.homeLikely = true; work.homeDown = false
        f.clock.uptime += 10; sleeper.advance(); try await sleeper.waitForDelay(2)
        XCTAssertEqual(routes.count, 3); XCTAssertEqual(routes.last, .local)
        XCTAssertFalse(store.connectionUsesRemoteAccess); XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(work.delays, [StudioRouteRace.onLinkHeadStart])
        XCTAssertTrue(f.api.submissions.isEmpty)
        store.disconnect(); await sleeper.stop(task)
    }
}

extension StudioControllerStoreTests {
    /// The connection poll runs every few seconds. Values it rewrites unchanged
    /// (recovery, message, latency, printer identity, route, phase) publish
    /// nothing; only the busy flag around the read and the new status itself
    /// (its heartbeat age changes every poll) still do.
    func testConnectionPollPublishesOnlyValuesThatChange() async throws {
        let sleeper = ControllerConnectionTestSleep()
        let f = try ControllerStoreFixture(connectionPollSleep: { try await sleeper.sleep($0) })
        await f.connect()
        XCTAssertEqual(f.store.phase, .connected)
        let task = Task { await f.store.maintainConnection() }
        try await sleeper.waitForDelay(1)
        XCTAssertEqual(f.store.connectionRecovery, .monitoring)
        XCTAssertNotNil(f.store.observedPrinterSerialSHA256)
        var counts: [String: Int] = [:]
        let subscriptions: [AnyCancellable] = [
            f.store.$phase.dropFirst().sink { _ in counts["phase", default: 0] += 1 },
            f.store.$message.dropFirst().sink { _ in counts["message", default: 0] += 1 },
            f.store.$latencyMilliseconds.dropFirst().sink { _ in counts["latency", default: 0] += 1 },
            f.store.$connectionRecovery.dropFirst().sink { _ in counts["recovery", default: 0] += 1 },
            f.store.$observedPrinterSerialSHA256.dropFirst().sink { _ in counts["serial", default: 0] += 1 },
            f.store.$connectionUsesRemoteAccess.dropFirst().sink { _ in counts["remote", default: 0] += 1 },
            f.store.$isBusy.dropFirst().sink { _ in counts["busy", default: 0] += 1 },
            f.store.$status.dropFirst().sink { _ in counts["status", default: 0] += 1 }
        ]
        let polls = f.api.statusCallCount
        for round in 2...4 { sleeper.advance(); try await sleeper.waitForDelay(round) }
        XCTAssertEqual(f.api.statusCallCount, polls + 3)
        XCTAssertEqual(counts["status"], 3, "Each poll still delivers its fresh status")
        XCTAssertEqual(counts["busy"], 6, "The read-only poll still marks itself busy, then idle")
        for name in ["phase", "message", "latency", "recovery", "serial", "remote"] {
            XCTAssertNil(counts[name], "\(name) republished an unchanged value")
        }
        XCTAssertTrue(f.store.statusIsFresh)
        XCTAssertTrue(f.api.submissions.isEmpty)

        // A real change still publishes: a different printer identity.
        f.api.report = f.report(serial: "OTHERSERIAL1")
        sleeper.advance(); try await sleeper.waitForDelay(5)
        XCTAssertEqual(counts["serial"], 1)
        withExtendedLifetime(subscriptions) {}
        await sleeper.stop(task)
    }
}
// Append to StudioControllerStoreTests.swift in BOTH controlled before/after variants.
// Uses existing private fake fixture; no real clients, printer or credentials.
extension StudioControllerStoreTests {
    @MainActor private func modelReport(_ f: ControllerStoreFixture, product: String? = nil,
                                       model: String? = nil, matchingSession: Bool = true,
                                       matchingSerial: Bool = true, age: TimeInterval = 0,
                                       subscriptionAge: TimeInterval? = nil, unqualified: Bool = false) -> StudioControllerStatus {
        var report = f.report()
        let session = UUID()
        let serial = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
        report.printer_model_subscription = .init(session_id: session, printer_serial_sha256: serial,
            subscribed_at: f.clock.date.addingTimeInterval(-(subscriptionAge ?? (max(age, 0) + 1))),
            unqualified_observed: unqualified)
        report.printer_model_evidence = .init(session_id: matchingSession ? session : UUID(),
            printer_serial_sha256: matchingSerial ? serial : String(repeating: "a", count: 64),
            printer_type: model, product_name: product, observed_at: f.clock.date.addingTimeInterval(-age))
        return report
    }

    func testAllFourteenKnownMacModelsRetainOneLegacyHomeSendWithoutIPadMQTT() async throws {
        let products = ["Bambu Lab A1", "Bambu Lab A1 mini", "Bambu Lab A2L", "Bambu Lab H2C",
            "Bambu Lab H2D", "Bambu Lab H2D Pro", "Bambu Lab H2S", "Bambu Lab P1P", "Bambu Lab P1S",
            "Bambu Lab P2S", "Bambu Lab X1", "Bambu Lab X1 Carbon", "Bambu Lab X1E", "Bambu Lab X2D"]
        for product in products {
            let f = try ControllerStoreFixture()
            f.api.report = modelReport(f, product: product)
            await f.connect(); await f.store.send(.home)
            XCTAssertEqual(f.api.submissions.count, 1, product)
        }
    }

    func testMissingMismatchedOutOfEpochAndUnsupportedMacModelsNeverSubmitHome() async throws {
        for variant in ["missing", "session", "serial", "beforeSubscription", "future", "unknown", "N10", "N10-V2", "H3C", "conflict", "restrictiveFlag"] {
            let f = try ControllerStoreFixture()
            switch variant {
            case "missing": f.api.report = f.report()
            case "session": f.api.report = modelReport(f, product: "Bambu Lab A1", matchingSession: false)
            case "serial": f.api.report = modelReport(f, product: "Bambu Lab A1", matchingSerial: false)
            case "beforeSubscription": f.api.report = modelReport(f, product: "Bambu Lab A1", age: 31, subscriptionAge: 1)
            case "future": f.api.report = modelReport(f, product: "Bambu Lab A1", age: -10)
            case "unknown": f.api.report = modelReport(f, model: "FUTURE")
            case "N10", "N10-V2": f.api.report = modelReport(f, model: variant)
            case "H3C": f.api.report = modelReport(f, product: "Bambu Lab H3C")
            case "restrictiveFlag": f.api.report = modelReport(f, product: "Bambu Lab A1", unqualified: true)
            default: f.api.report = modelReport(f, product: "Bambu Lab A1", model: "FUTURE")
            }
            await f.connect(); await f.store.send(.home)
            XCTAssertTrue(f.api.submissions.isEmpty, variant)
            XCTAssertNil(f.store.attempt, "No durable mutation attempt for " + variant)
        }
    }
    func testOriginalKnownModelProofSurvivesLongDeltaOnlySubscriptionAndLateClientJoin() async throws {
        for lateJoin in [false, true] {
            let f = try ControllerStoreFixture()
            let original = modelReport(f, product: "Bambu Lab A1", age: lateJoin ? 3600 : 0)
            f.api.report = original
            await f.connect()
            if !lateJoin {
                f.clock.date.addTimeInterval(3600); f.clock.uptime += 3600
                var freshStatus = f.report()
                freshStatus.printer_model_subscription = original.printer_model_subscription
                freshStatus.printer_model_evidence = original.printer_model_evidence
                f.api.report = freshStatus
                await f.store.refresh()
            }
            await f.store.send(.home)
            XCTAssertEqual(f.api.submissions.count, 1, "Fresh current subscription, original proof; lateJoin=\(lateJoin)")
        }
    }

    func testCurrentN10RestrictionCannotBeOverriddenByLaterKnownModelReport() async throws {
        let f = try ControllerStoreFixture()
        let initial = modelReport(f, model: "N10")
        f.api.report = initial; await f.connect()
        var later = f.report()
        later.printer_model_subscription = initial.printer_model_subscription
        later.printer_model_evidence = .init(session_id: try XCTUnwrap(initial.printer_model_subscription).session_id,
            printer_serial_sha256: try XCTUnwrap(initial.printer_model_subscription).printer_serial_sha256,
            printer_type: "N1", product_name: "Bambu Lab A1", observed_at: f.clock.date)
        f.api.report = later; await f.store.refresh(); await f.store.send(.home)
        XCTAssertTrue(f.api.submissions.isEmpty)
        XCTAssertNil(f.store.attempt)
    }

}

// Append after fleet-controller-model-admission's test fragment in its existing
// StudioControllerStoreTests.swift. Synthetic in-memory stores and fake API only.
import CryptoKit

extension StudioControllerStoreTests {
    @MainActor private func routeFixtureReport(_ f: ControllerStoreFixture, subscription: UUID, model: String = "O1C2",
                                              product: String? = nil) -> StudioControllerStatus {
        let serial = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
        let original = modelReport(f, model: model)
        let storage = StudioRemoteStorageStatus(schema_version: 1, enabled: true, helper: "ready",
            printer_serial_sha256: serial, max_store_bytes: 30 * 1_048_576, max_download_bytes: 30 * 1_048_576,
            max_listing_entries: 256, blocking_operation_id: nil, active: nil)
        var result = StudioControllerStatus(api_version: original.api_version, controller_id: original.controller_id,
            session_id: original.session_id, worker: original.worker, capabilities: original.capabilities,
            printer: original.printer, printer_storage: storage)
        result.printer_model_subscription = .init(session_id: subscription, printer_serial_sha256: serial,
            subscribed_at: f.clock.date.addingTimeInterval(-1), unqualified_observed: false)
        result.printer_model_evidence = .init(session_id: subscription, printer_serial_sha256: serial,
            printer_type: model, product_name: product, observed_at: f.clock.date)
        return result
    }

    @MainActor private func routeFixturePackage() throws -> (URL, StudioPrintPackage) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("route-proof-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("slice.gcode.3mf"), data = Data("synthetic package".utf8)
        try data.write(to: url)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let source = String(repeating: "a", count: 40)
        let receipt: [String: Any] = ["schema_version": 1, "structurally_verified": true,
            "physical_print_qualified": false, "revision": 1, "source_sha": source,
            "archive_sha256": hash, "gcode_sha256": hash, "path": url.path]
        return (root, try StudioPrintPackage(path: url.path, receipt: receipt, expectedRevision: 1, sourceCommit: source))
    }

    func testAdditionalPrinterGuidanceDistinguishesLegacyHostFromDisabledAccess() async throws {
        let f = try ControllerStoreFixture()
        let main = "SYNTHETIC12345"
        let digest = StudioRemotePrintPolicy.printerSerialSHA256("SECONDUNIT1234")
        f.store.bindPrinterMonitoring(serial: main)
        let child = try XCTUnwrap(f.store.additionalPrinter(digest))
        f.api.report = f.report(identitySource: "lan_authenticated_mqtt")
        await f.connect()
        typealias Member = StudioControllerStatus.PrinterFleet.Member
        let primary = Member(id: StudioRemotePrintPolicy.printerSerialSHA256(main), primary: true, print_files_enabled: nil)
        let other = Member(id: StudioRemotePrintPolicy.printerSerialSHA256("THIRDUNIT12345"), primary: false, print_files_enabled: false)
        let legacy = Member(id: digest, primary: false, print_files_enabled: nil)
        let disabled = Member(id: digest, primary: false, print_files_enabled: false)
        let enabled = Member(id: digest, primary: false, print_files_enabled: true)
        let update = "Update Companion to enable printing and files for additional printers."
        let verify = "Companion hasn’t verified this printer yet. Check its connection on your computer, then refresh."
        XCTAssertEqual(child.additionalPrinterGuidance, update)
        let cases: [([Member], String)] = [
            ([primary, other, legacy], update),
            ([primary, disabled], "In Companion, enable printing and files for this printer. You can also connect directly on its Wi-Fi."),
            ([primary, other], verify),
            ([primary, disabled, legacy], verify),
            ([disabled], verify),
            ([primary, enabled], verify)
        ]
        for (members, guidance) in cases {
            f.api.report.printer_fleet = .init(schema_version: 1, printers: members)
            await f.store.refresh()
            XCTAssertEqual(child.additionalPrinterGuidance, guidance)
            XCTAssertNil(child.remotePrintAPI)
            XCTAssertNil(f.store.recoveryController(for: digest))
        }
        f.clock.uptime += 16
        XCTAssertEqual(child.additionalPrinterGuidance, "Reconnect to Companion on your computer to check this printer.")
        XCTAssertTrue(f.api.submissions.isEmpty && f.api.uploads.isEmpty)
    }

    func testScopedPrinterRequiresBothHostAuthorizationAndOwnRegisteredRoster() async throws {
        let primary = "SYNTHETIC12345", second = "SECONDUNIT1234", third = "THIRDUNIT12345"
        let hashes = [primary, second, third].map(StudioRemotePrintPolicy.printerSerialSHA256)
        for phone in [false, true] {
            let f = try ControllerStoreFixture(), installation = UUID()
            let selected = phone ? 2 : 1, other = phone ? 1 : 2
            let expected = hashes[selected], serial = phone ? third : second
            var presence = StudioMobilePresence(device: phone ? .iphone : .ipad, session: UUID())
            f.store.bindPrinterMonitoring(serial: primary)
            let verified = try XCTUnwrap(f.store.additionalPrinter(expected))
            let unauthorized = try XCTUnwrap(f.store.additionalPrinter(hashes[other]))
            var root = f.report(identitySource: "lan_authenticated_mqtt")
            root.printer_fleet = .init(schema_version: 1, printers: [
                .init(id: hashes[0], primary: true, print_files_enabled: nil),
                .init(id: hashes[1], primary: false, print_files_enabled: true),
                .init(id: hashes[2], primary: false, print_files_enabled: true)
            ])
            f.api.report = root
            let secondary = ControllerTestAPI()
            let base = f.report(printerID: "secondary", serial: serial, identitySource: "lan_authenticated_mqtt")
            let lan = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
                blocking_state: nil, active: nil, printer_serial_sha256: expected, feed_review: 1)
            var nested = StudioControllerStatus(api_version: 1, controller_id: root.controller_id, session_id: root.session_id,
                worker: root.worker, capabilities: ["home": true], printer: base.printer, lan_print: lan)
            let subscription = UUID()
            nested.printer_model_subscription = .init(session_id: subscription, printer_serial_sha256: expected,
                subscribed_at: f.clock.date, unqualified_observed: false)
            nested.printer_model_evidence = .init(session_id: subscription, printer_serial_sha256: expected, printer_type: "O1C2",
                                                  product_name: nil, observed_at: f.clock.date)
            secondary.report = nested
            var scopes: [StudioPrinterScope] = []
            f.api.printerClientFactory = { scope in scopes.append(scope); return secondary }
            await f.connect()
            let generation = f.store.recoveryConnectionGeneration
            XCTAssertNil(verified.remotePrintAPI)
            XCTAssertNil(unauthorized.remotePrintAPI)
            XCTAssertTrue(f.store.remotePrintAPI === f.api)

            func register(host: String, connection: UUID) throws {
                let endpoint = StudioPrinterEndpoint(name: "Secondary", host: host, serial: serial)
                var roster = StudioMobileFleetInventory()
                roster.printers = [try XCTUnwrap(StudioMobileFleetInventory.Printer(endpoint))]
                let report = StudioMobileFleetReport(inventory: roster, presence: presence, installation: installation,
                    controllerSession: root.session_id, revision: 1)
                f.store.acceptRegisteredFleet(report, connection: connection)
            }
            try register(host: "192.168.1.28", connection: UUID())
            XCTAssertTrue(scopes.isEmpty)
            try register(host: "192.168.1.28", connection: generation)
            for _ in 0..<500 where !verified.statusIsFresh { await Task.yield() }
            XCTAssertTrue(verified.statusIsFresh)
            XCTAssertEqual(scopes.count, 1)
            XCTAssertEqual(scopes.first?.digest, expected)
            XCTAssertEqual(scopes.first?.installation, installation)
            XCTAssertEqual(scopes.first?.device, presence.device)
            XCTAssertEqual(scopes.first?.mobileSession, presence.session)
            XCTAssertTrue(verified.remotePrintAPI === secondary)
            XCTAssertNil(verified.additionalPrinterGuidance)
            XCTAssertTrue(verified.status?.capabilities.isEmpty == true)
            XCTAssertNil(unauthorized.remotePrintAPI)
            XCTAssertNil(unauthorized.status)
            XCTAssertNil(verified.configuration, "Only the primary store owns pairing")
            let fromPrimary = StudioControllerRemotePrintLink(f.store)
            let fromSecondary = StudioControllerRemotePrintLink(verified)
            XCTAssertTrue(fromPrimary.recoveryAPI(controllerID: root.controller_id, printerScope: expected) === secondary)
            XCTAssertTrue(fromSecondary.recoveryAPI(controllerID: root.controller_id, printerScope: nil) === f.api)
            XCTAssertNil(fromSecondary.recoveryAPI(controllerID: root.controller_id, printerScope: hashes[other]))
            XCTAssertNil(fromPrimary.recoveryAPI(controllerID: UUID(), printerScope: expected))
            try register(host: "192.168.1.42", connection: generation)
            XCTAssertTrue(f.store.additionalPrinter(expected) === verified)
            XCTAssertEqual(verified.status?.printer_model_subscription?.session_id, subscription)
            XCTAssertEqual(f.store.recoveryConnectionGeneration, generation)
            XCTAssertTrue(f.store.remotePrintAPI === f.api)
            var mismatch = nested
            mismatch.printer_model_evidence = .init(session_id: UUID(), printer_serial_sha256: expected, printer_type: "O1C2",
                                                     product_name: nil, observed_at: f.clock.date)
            let scope = try XCTUnwrap(scopes.first)
            XCTAssertFalse(scope.matches(mismatch))
            XCTAssertFalse(scope.matches(root))
            for _ in 0..<100 { await Task.yield() }
            f.clock.uptime += 31
            await f.store.refresh()
            XCTAssertTrue(f.store.transportIsFresh)
            XCTAssertNil(verified.remotePrintAPI)
            XCTAssertNil(fromPrimary.recoveryAPI(controllerID: root.controller_id, printerScope: expected))
            // The old installation renews its presence after a suspension
            // or relaunch. The helper can read the old ledger even while
            // the printer itself is offline, with no authority to submit.
            let previousSession = presence.session
            presence = .init(device: presence.device, session: UUID())
            secondary.report = StudioControllerStatus(api_version: 1, controller_id: root.controller_id, session_id: root.session_id,
                worker: root.worker, capabilities: [:], printer: nil, lan_print: lan)
            try register(host: "192.168.1.42", connection: generation)
            for _ in 0..<500 where !verified.transportIsFresh { await Task.yield() }
            XCTAssertNil(verified.remotePrintAPI)
            XCTAssertNil(fromSecondary.remoteProjectPrintModelProof)
            XCTAssertTrue(fromPrimary.recoveryAPI(controllerID: root.controller_id, printerScope: expected) === secondary)
            XCTAssertEqual(scopes.last?.installation, installation)
            XCTAssertNotEqual(scopes.last?.mobileSession, previousSession)
            XCTAssertEqual(scopes.last?.mobileSession, presence.session)
            XCTAssertEqual(f.api.healthCallCount, 1)
            XCTAssertEqual(secondary.healthCallCount, 0)
            secondary.report = nested
            await verified.refresh()
            XCTAssertTrue(verified.remotePrintAPI === secondary)
            f.api.report.printer_fleet = nil
            await f.store.refresh()
            XCTAssertNil(verified.remotePrintAPI, "An older host cannot inherit the previous host's authorization")
            XCTAssertNil(fromPrimary.recoveryAPI(controllerID: root.controller_id, printerScope: expected))
            f.store.retainAdditionalPrinters([])
            XCTAssertNil(verified.remotePrintAPI)
            XCTAssertTrue(f.store.remotePrintAPI === f.api)
            XCTAssertEqual(f.store.recoveryConnectionGeneration, generation)
            XCTAssertTrue(f.api.submissions.isEmpty && secondary.submissions.isEmpty)
        }
    }

    func testExplicitPrintRefreshWaitsForConcurrentPollAndChecksSubscription() async throws {
        let f = try ControllerStoreFixture()
        f.api.report = modelReport(f, product: "Bambu Lab H2C")
        await f.connect()
        var pending: CheckedContinuation<StudioControllerStatus, Error>?
        let initial = f.api.statusCallCount
        f.api.statusHandler = { try await withCheckedThrowingContinuation { pending = $0 } }
        let poll = Task { await f.store.refresh() }
        for _ in 0..<1000 where pending == nil { await Task.yield() }
        let reply = try XCTUnwrap(pending)
        let explicit = Task { await f.store.refreshPrintStatus() }
        await Task.yield()
        XCTAssertEqual(f.api.statusCallCount, initial + 1)
        f.api.statusHandler = nil
        reply.resume(returning: f.api.report)
        await poll.value
        let checked = await explicit.value
        XCTAssertTrue(checked)
        XCTAssertEqual(f.api.statusCallCount, initial + 2)
        f.api.report = modelReport(f, product: "Bambu Lab H2C")
        let replaced = await f.store.refreshPrintStatus()
        XCTAssertFalse(replaced)
        f.api.statusHandler = { throw URLError(.timedOut) }
        let failed = await f.store.refreshPrintStatus()
        XCTAssertFalse(failed)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }

    func testH2CProductProofRequiresFreshAuthenticatedCompanionAndNoRawCode() async throws {
        let serial = StudioRemotePrintPolicy.printerSerialSHA256("SYNTHETIC12345")
        for variant in ["verified", "old", "noTool", "stale", "blank", "other", "conflict", "foreign", "noFeed", "history", "unauthenticated"] {
            let f = try ControllerStoreFixture()
            f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
            let base = f.report(identitySource: variant == "unauthenticated" ? "connect_selected_device_ui" : "lan_authenticated_mqtt")
            let lan = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
                blocking_state: nil, active: nil, printer_serial_sha256: serial, feed_review: variant == "noFeed" ? nil : 1,
                h2c_product_review: variant == "old" ? nil : 1, h2c_tool_review: variant == "noTool" ? nil : 1)
            var report = StudioControllerStatus(api_version: base.api_version, controller_id: base.controller_id,
                session_id: base.session_id, worker: base.worker, capabilities: base.capabilities, printer: base.printer, lan_print: lan)
            let observed = modelReport(f, product: variant == "other" ? "Bambu Lab H2D" : "Bambu Lab H2C",
                model: variant == "blank" ? "" : variant == "conflict" ? "N1" : nil,
                matchingSerial: variant != "foreign", age: variant == "stale" ? 31 : 0, unqualified: variant == "history")
            report.printer_model_subscription = observed.printer_model_subscription
            report.printer_model_evidence = observed.printer_model_evidence
            f.api.report = report
            await f.connect()
            let link = StudioControllerRemotePrintLink(f.store)
            XCTAssertEqual(link.remoteProjectPrintModelProof?.feedReviewVersion(lan), variant == "verified" ? 2 : nil, variant)
            XCTAssertNotEqual(link.remotePrintModelProof?.feedReviewVersion(lan), 2, "Only a reviewed project may use the richer proof")
            XCTAssertTrue(f.api.submissions.isEmpty)
        }
    }

    func testCompanionA1VersionProofOnlyAuthorizesProjectPrint() async throws {
        let f = try ControllerStoreFixture()
        let serial = StudioRemotePrintPolicy.printerSerialSHA256("SYNTHETIC12345"), subscription = UUID()
        f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        let base = f.report()
        let printer = StudioControllerStatus.Printer(id: "fixture", name: "Fixture", state: "idle",
            observed_at: f.clock.date, cloud_connected: nil,
            identity: .init(schema_version: 1, serial_sha256: serial, source: "lan_authenticated_mqtt"))
        let lan = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
            blocking_state: nil, active: nil, printer_serial_sha256: serial, a1_version_printer_type: "N2S")
        var status = StudioControllerStatus(api_version: base.api_version, controller_id: base.controller_id,
            session_id: base.session_id, worker: base.worker, capabilities: base.capabilities, printer: printer, lan_print: lan)
        status.printer_model_subscription = .init(session_id: subscription, printer_serial_sha256: serial,
            subscribed_at: f.clock.date.addingTimeInterval(-1), unqualified_observed: false)
        f.api.report = status
        await f.connect()
        let link = StudioControllerRemotePrintLink(f.store)
        XCTAssertEqual(link.remoteProjectPrintModelProof?.exactModel, "Bambu Lab A1")
        XCTAssertNil(link.remotePrintModelProof)
        await f.store.send(.home)
        XCTAssertTrue(f.api.submissions.isEmpty)
        status.printer_model_evidence = .init(session_id: subscription, printer_serial_sha256: serial,
            printer_type: nil, product_name: "Bambu Lab H2C", observed_at: f.clock.date)
        f.api.report = status
        await f.store.refresh()
        XCTAssertNil(f.store.a1ProjectModelEvidence)
        f.store.bindPrinterMonitoring(serial: "OTHERPRINTER")
        XCTAssertNil(link.remoteProjectPrintModelProof)
    }

    func testCompanionRackProofRequiresCurrentAuthenticatedRackCapability() async throws {
        for (printer, code) in [(StudioRackPrinter.h3c, "N10"), (.p3c, "N11")] {
            let f = try ControllerStoreFixture()
            f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
            let serial = StudioRemotePrintPolicy.printerSerialSHA256("SYNTHETIC12345"), subscription = UUID()
            func status(version: Int?, product: String? = nil) -> StudioControllerStatus {
                let base = routeFixtureReport(f, subscription: subscription, model: code, product: product)
                let lan = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
                    blocking_state: nil, active: nil, printer_serial_sha256: serial,
                    rack_print_review: version, rack_printer_model: printer.model)
                var report = StudioControllerStatus(api_version: base.api_version, controller_id: base.controller_id,
                    session_id: base.session_id, worker: base.worker, capabilities: base.capabilities,
                    printer: base.printer, lan_print: lan, printer_storage: base.printer_storage)
                report.printer_model_evidence = base.printer_model_evidence
                report.printer_model_subscription = base.printer_model_subscription
                return report
            }
            f.api.report = status(version: nil)
            await f.connect()
            let link = StudioControllerRemotePrintLink(f.store)
            XCTAssertNil(link.remoteRackPrintModelProof(for: printer))
            f.api.report = status(version: 1)
            await f.store.refresh()
            XCTAssertEqual(link.remoteRackPrintModelProof(for: printer)?.printerSerialSHA256, serial)
            XCTAssertNil(link.remotePrintModelProof)
            XCTAssertNil(link.remoteRackPrintModelProof(for: printer == .h3c ? .p3c : .h3c))
            f.api.report = status(version: 1, product: "Bambu Lab H2C")
            await f.store.refresh()
            XCTAssertNil(link.remoteRackPrintModelProof(for: printer))
        }
    }

    func testMacSenderDoesNotUseReplacementSubscriptionOrPrinterSelection() async throws {
        let f = try ControllerStoreFixture(), endpoint = StudioPrinterMemoryEndpoint()
        try endpoint.save(.init(name: "Synthetic", host: "192.168.1.10", serial: "SYNTHETIC12345"))
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoint,
            makeTransport: { OneButtonLANTransport() }, modelHistory: f.modelHistory)
        f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        let old = UUID(); f.api.report = routeFixtureReport(f, subscription: old); await f.connect()
        let (root, package) = try routeFixturePackage()
        defer { try? FileManager.default.removeItem(at: root); device.disconnect() }
        let first = try StudioRemoteFileSender(controller: f.store, device: device)
        XCTAssertTrue(first.isCurrent(), "Known Mac route works without an iPad MQTT connection")
        f.api.report = routeFixtureReport(f, subscription: UUID()); await f.store.refresh()
        XCTAssertFalse(first.isCurrent(), "Same Mac session with a new printer subscription retires the sender")
        do { _ = try await first.send(id: UUID(), package: package, byteCount: 17, progress: { _ in }) } catch { }
        XCTAssertTrue(f.api.uploads.isEmpty, "A retired subscription performs no Mac upload")
        let second = try StudioRemoteFileSender(controller: f.store, device: device)
        XCTAssertTrue(device.connect(name: "Other", host: "192.168.1.11", serial: "SYNTHETIC67890",
                                     accessCode: "synthetic-code", remember: false))
        XCTAssertFalse(second.isCurrent(), "Selection replacement retires the sender")
        do { _ = try await second.send(id: UUID(), package: package, byteCount: 17, progress: { _ in }) } catch { }
        XCTAssertTrue(f.api.uploads.isEmpty, "A replacement printer performs no Mac upload")
    }

    func testKnownMacSenderReachesOnlyTheFakeAPIOnce() async throws {
        let f = try ControllerStoreFixture(), endpoint = StudioPrinterMemoryEndpoint()
        try endpoint.save(.init(name: "Synthetic", host: "192.168.1.10", serial: "SYNTHETIC12345"))
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoint,
            makeTransport: { OneButtonLANTransport() }, modelHistory: f.modelHistory)
        f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        f.api.report = routeFixtureReport(f, subscription: UUID()); await f.connect()
        let (root, package) = try routeFixturePackage()
        defer { try? FileManager.default.removeItem(at: root); device.disconnect() }
        let sender = try StudioRemoteFileSender(controller: f.store, device: device)
        do { _ = try await sender.send(id: UUID(), package: package, byteCount: 17, progress: { _ in }) } catch { }
        XCTAssertEqual(f.api.uploads.count, 1, "Known Mac route reaches one synthetic artifact upload")
    }

    func testAllPrinterModelsCompanionStorageAndSelectionBinding() async throws {
        let (root, package) = try routeFixturePackage()
        defer { try? FileManager.default.removeItem(at: root) }
        let byteCount = try Data(contentsOf: package.url).count
        for (model, code) in StudioPrinterAcceptanceCases.catalog + [("Bambu Lab N8", "N8")] {
            let f = try ControllerStoreFixture(), endpoint = StudioPrinterMemoryEndpoint()
            defer { f.store.disconnect() }
            try endpoint.save(.init(name: "Fixture", host: "192.0.2.2", serial: "SYNTHETIC12345"))
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoint,
                makeTransport: { OneButtonLANTransport() }, modelHistory: f.modelHistory)
            f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
            let subscription = UUID()
            f.api.report = routeFixtureReport(f, subscription: subscription, model: code)
            await f.connect()
            XCTAssertTrue(f.store.transportIsFresh, model)
            let link = StudioControllerRemotePrintLink(f.store)
            if StudioRackPrinter(code: code) != nil || code == "N8" {
                XCTAssertNil(link.remotePrintModelProof, model)
                XCTAssertThrowsError(try StudioRemoteFileSender(controller: f.store, device: device), model)
                XCTAssertTrue(f.api.uploads.isEmpty, model)
                print("ALL_PRINTERS_COMPANION \(code) storage blocked")
                continue
            }
            XCTAssertEqual(link.remotePrintModelProof?.exactModel, model)
            let sender = try StudioRemoteFileSender(controller: f.store, device: device)
            f.api.storageHandler = { request in try self.storageOperation(request, entry: UUID()) }
            let storageRoot = root.appendingPathComponent(code)
            let ledger = StudioFileTransferStore(storageRoot: storageRoot, activity: StudioPrintSendActivity())
            try await ledger.send(package: package, title: "Stock profile fixture", using: sender)
            let record = try XCTUnwrap(ledger.latest, model)
            XCTAssertEqual(record.state, .completed, model)
            XCTAssertEqual(record.remoteFile, "native-\(record.id.uuidString.lowercased()).gcode.3mf", model)
            XCTAssertEqual(record.byteCount, byteCount, model)
            XCTAssertEqual(record.archiveSHA256, package.archiveSHA256, model)
            XCTAssertEqual(StudioFileTransferStore(storageRoot: storageRoot).records, [record], model)
            XCTAssertEqual(f.api.uploads.count, 1, model)
            XCTAssertEqual(f.api.storageKinds, [.store_file], model)
            XCTAssertTrue(f.api.submissions.isEmpty, model)
            if code == "N1" || code == "N2S" {
                try await assertA1FamilyUncertainStorageCannotBeReplayed(fixture: f, device: device,
                    package: package, storageRoot: root.appendingPathComponent(code + "-uncertain"))
            }
            let checkedSender = try StudioRemoteFileSender(controller: f.store, device: device)
            XCTAssertTrue(checkedSender.isCurrent(), model)
            let otherModel = code == "O1C2" ? "N1" : "O1C2"
            let conflictingProduct = code == "O1C2" ? "Bambu Lab A1 mini" : "Bambu Lab H2C"
            f.api.report = routeFixtureReport(f, subscription: subscription, model: code, product: conflictingProduct)
            await f.store.refresh()
            XCTAssertNil(link.remotePrintModelProof?.exactModel, model)
            XCTAssertFalse(checkedSender.isCurrent(), "Contradictory product evidence retires the sender")
            f.api.report = routeFixtureReport(f, subscription: subscription, model: otherModel)
            await f.store.refresh()
            XCTAssertFalse(checkedSender.isCurrent(), "A new model retires the sender even on the same subscription")
            print("ALL_PRINTERS_COMPANION \(code) one fixture store receipt persisted, no start, model change blocks reuse")
        }
    }

    @MainActor private func assertA1FamilyUncertainStorageCannotBeReplayed(fixture: ControllerStoreFixture,
        device: StudioDeviceStore, package: StudioPrintPackage, storageRoot: URL) async throws {
        let ledger = StudioFileTransferStore(storageRoot: storageRoot, activity: StudioPrintSendActivity())
        var submitted: StudioRemoteStorageRequest?
        fixture.api.storageHandler = { request in
            submitted = request
            return try self.storageOperation(request, entry: UUID(), storedInSubdirectory: true)
        }
        try await ledger.send(package: package, title: "Uncertain file fixture",
            using: StudioRemoteFileSender(controller: fixture.store, device: device))
        XCTAssertEqual(ledger.latest?.state, .uncertain)
        XCTAssertNil(ledger.latest?.remoteFile)
        let reopened = StudioFileTransferStore(storageRoot: storageRoot, activity: StudioPrintSendActivity())
        XCTAssertEqual(reopened.blockingRecord?.id, ledger.latest?.id)
        do {
            try await reopened.send(package: package, title: "Uncertain file fixture",
                using: StudioRemoteFileSender(controller: fixture.store, device: device))
            XCTFail("An unconfirmed file destination must block another transfer")
        } catch StudioFileTransferError.busy { }
        let request = try XCTUnwrap(submitted)
        fixture.api.storageReadHandler = { id in
            XCTAssertEqual(id, request.id)
            return try self.storageOperation(request, entry: UUID(), storedFilename: "native-unrelated.gcode.3mf")
        }
        await reopened.checkWithMac(controller: fixture.store, device: device)
        XCTAssertEqual(reopened.blockingRecord?.id, request.id)
        fixture.api.storageReadHandler = { id in
            XCTAssertEqual(id, request.id)
            return try self.storageOperation(request, entry: UUID())
        }
        await reopened.checkWithMac(controller: fixture.store, device: device)
        XCTAssertEqual(reopened.latest?.state, .completed)
        XCTAssertNil(reopened.blockingRecord)
        XCTAssertEqual(fixture.api.uploads.count, 2)
        XCTAssertEqual(fixture.api.storageKinds, [.store_file, .store_file])
        XCTAssertTrue(fixture.api.submissions.isEmpty)
    }
}

private final class RouteProofTransport: StudioLANTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent = 0
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    var verifiedCertificateChain: [Data]? { [Data([1])] } // Synthetic; no TLS or socket is created.
    var writes: Int { lock.lock(); defer { lock.unlock() }; return sent }
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        lock.lock(); callback = event; lock.unlock()
    }
    func emit(_ event: StudioLANEvent) { lock.lock(); let handler = callback; lock.unlock(); handler?(event) }
    func disconnect() {}
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) {
        lock.lock(); sent += 1; lock.unlock(); completion(true)
    }
}

extension StudioControllerStoreTests {
    func testRouteProofCannotBeBorrowedBetweenLocalAndMac() async throws {
        let f = try ControllerStoreFixture(), endpoint = StudioPrinterMemoryEndpoint(), transport = RouteProofTransport()
        try endpoint.save(.init(name: "Synthetic", host: "192.168.1.10", serial: "SYNTHETIC12345"))
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoint,
            makeTransport: { transport }, modelHistory: f.modelHistory)
        defer { device.disconnect() }
        f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        f.api.report = routeFixtureReport(f, subscription: UUID()); await f.connect()
        XCTAssertTrue(device.connect(name: "Synthetic", host: "192.168.1.10", serial: "SYNTHETIC12345",
                                     accessCode: "synthetic-code", remember: false))
        transport.emit(.subscribed)
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"FUTURE","gcode_state":"IDLE"}}"#.utf8)))
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        do { _ = try await device.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
        XCTAssertEqual(transport.writes, 0, "Known Mac identity cannot authorize an unknown local printer")
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE"}}"#.utf8)))
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        _ = try await device.sendControlCommand(["command": "set_bed_temp"], awaitReply: false)
        XCTAssertEqual(transport.writes, 1, "Known current local report permits its existing fake route")
        f.api.report = routeFixtureReport(f, subscription: UUID(), model: "FUTURE"); await f.store.refresh()
        XCTAssertThrowsError(try StudioRemoteFileSender(controller: f.store, device: device),
                             "Known local identity cannot authorize an unknown Mac printer")
        XCTAssertTrue(f.api.uploads.isEmpty)
    }
}

// Offline-only actual browser dispatch: the synthetic API suspends at the
// list/download boundaries, never opening a socket or accessing real Keychain.
extension StudioControllerStoreTests {
    @MainActor private func storageOperation(_ request: StudioRemoteStorageRequest, entry: UUID,
                                             deleted: Bool = false, storedInSubdirectory: Bool = false,
                                             storedFilename: String? = nil) throws -> StudioRemoteStorageOperation {
        let sha = StudioControllerConfiguration.sha256(Data("part".utf8))
        var result: [String: Any]
        switch request.kind {
        case .list:
            result = ["directory": [], "entries": [["entry_id": entry.uuidString, "name": "part.3mf", "kind": "file", "size": 4]], "mode": "mlsd", "skipped_lines": 0]
        case .download, .delete:
            result = ["file": ["path": "part.3mf", "filename": "part.3mf", "sha256": sha, "size": 4], "deleted": deleted]
        case .store_file:
            let artifact = try XCTUnwrap(request.artifact)
            let filename = storedFilename ?? "native-\(request.id.uuidString.lowercased()).gcode.3mf"
            let path = storedInSubdirectory ? "unexpected/\(filename)" : filename
            result = ["file": ["path": path, "filename": filename, "sha256": artifact.sha256, "size": artifact.byte_count]]
        }
        let object: [String: Any] = ["operation_id": request.id.uuidString, "controller_id": request.identity.controllerID!.uuidString,
            "session_id": request.identity.sessionID.uuidString, "printer_serial_sha256": request.identity.printerSHA256,
            "kind": request.kind.rawValue, "state": "completed", "created_at": 1000.0, "updated_at": 1000.0,
            "acknowledged": false, "result": result]
        return try JSONDecoder().decode(StudioRemoteStorageOperation.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testBrowserConfirmedDeleteRequiresOriginalSubscriptionAfterHeldOperations() async throws {
        for phase in ["none", "list", "download", "afterDownload", "routeReplacement"] {
            let f = try ControllerStoreFixture(), subscription = UUID(), entry = UUID()
            let endpoint = StudioPrinterMemoryEndpoint()
            try endpoint.save(.init(name: "Fixture", host: "192.0.2.2", serial: "SYNTHETIC12345"))
            let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoint,
                                           makeTransport: { OneButtonLANTransport() }, modelHistory: f.modelHistory)
            f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
            f.api.report = routeFixtureReport(f, subscription: subscription); await f.connect()
            XCTAssertNil(f.store.modelIdentityChangeBlock)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory); f.store.disconnect() }
            let browser = try StudioRemoteStorageBrowser(controller: f.store, device: device, resumeRoot: directory)
            var pending: CheckedContinuation<Void, Never>?
            f.api.storageHandler = { request in
                if phase == "list" && request.kind == .list { await withCheckedContinuation { pending = $0 } }
                return try self.storageOperation(request, entry: entry, deleted: request.kind == .delete)
            }
            f.api.contentHandler = { _, _, url in
                if phase == "download" { await withCheckedContinuation { pending = $0 } }
                try Data("part".utf8).write(to: url, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            let path = try PrinterStoragePath(components: ["part.3mf"])
            if phase == "list" {
                let task = Task { try await browser.list(.root) }
                for _ in 0..<1000 where pending == nil { await Task.yield() }
                let resume = try XCTUnwrap(pending); pending = nil
                f.api.report = routeFixtureReport(f, subscription: UUID()); await f.store.refresh(); resume.resume()
                _ = try await task.value // Reads may finish; old browser must still deny deletion.
            } else {
                let listed = try await browser.list(.root)
                XCTAssertEqual(listed.count, 1)
                let destination = directory.appendingPathComponent("saved.3mf")
                let task = Task { try await browser.download(path, to: destination, maximumBytes: 1000) { _, _ in } }
                if phase == "download" {
                    for _ in 0..<1000 where pending == nil { await Task.yield() }
                    let resume = try XCTUnwrap(pending); pending = nil
                    f.api.report = routeFixtureReport(f, subscription: UUID()); await f.store.refresh(); resume.resume()
                    _ = try await task.value // The read remains allowed; delete must stay denied.
                } else {
                    let size = try await task.value
                    XCTAssertEqual(size, 4)
                    if phase == "afterDownload" { f.api.report = routeFixtureReport(f, subscription: UUID()); await f.store.refresh() }
                    if phase == "routeReplacement" { f.store.disconnect(); await f.connect() }
                }
            }
            let confirm = try PrinterStorageDeleteConfirmation(file: path)
            if phase == "none" { try await browser.delete(confirm) }
            else { do { try await browser.delete(confirm); XCTFail("Stale browser accepted deletion") } catch {} }
            XCTAssertEqual(f.api.storageKinds.filter { $0 == .delete }.count, phase == "none" ? 1 : 0, phase)
        }
    }
}

extension StudioControllerStoreTests {
    /// A companion from before the model check sends no model observation at
    /// all. The check still blocks, and says what would clear it instead of
    /// "waiting" for something that never arrives.
    func testAMacThatSendsNoModelObservationIsBlockedWithItsOwnAdvice() async throws {
        let f = try ControllerStoreFixture()
        defer { f.store.disconnect() }
        f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        f.api.report = f.report(); await f.connect()
        XCTAssertNil(f.api.report.printer_model_subscription); XCTAssertNil(f.api.report.printer_model_evidence)
        XCTAssertEqual(f.store.modelIdentityChangeBlock, StudioControllerStore.macHasNotIdentifiedPrinter)
        XCTAssertFalse(f.store.canControlTask(.resume))
        // With the observation the same printer is eligible; a mismatched one keeps the older message.
        f.api.report = modelReport(f, model: "O1C2"); await f.store.refresh()
        XCTAssertNil(f.store.modelIdentityChangeBlock)
        f.api.report = modelReport(f, model: "O1C2", matchingSession: false); await f.store.refresh()
        XCTAssertEqual(f.store.modelIdentityChangeBlock, StudioLANCommandError.identityMonitoring.errorDescription)
    }

    func testSharedHistoryLocalH3CBlocksContradictoryMacMutation() async throws {
        let f = try ControllerStoreFixture(), transport = RouteProofTransport()
        let endpoints = StudioPrinterMemoryEndpoint()
        try endpoints.save(.init(name: "Synthetic", host: "192.168.1.10", serial: "SYNTHETIC12345"))
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
            makeTransport: { transport }, modelHistory: f.modelHistory)
        defer { device.disconnect(); f.store.disconnect() }
        f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        f.api.report = modelReport(f, model: "O1C2"); await f.connect()
        XCTAssertNil(f.store.modelIdentityChangeBlock, "Known current Mac proof is initially eligible")
        XCTAssertTrue(device.connect(name: "Synthetic", host: "192.168.1.10", serial: "SYNTHETIC12345",
                                     accessCode: "fixture", remember: false))
        transport.emit(.subscribed)
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"N10","gcode_state":"IDLE"}}"#.utf8)))
        let serial = StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8))
        for _ in 0..<200 where f.modelHistory.state(for: serial) != .observedH3C && f.modelHistory.state(for: serial) != .recording {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue([StudioModelRestrictionHistory.State.recording, .observedH3C].contains(f.modelHistory.state(for: serial)))
        XCTAssertNotNil(f.store.modelIdentityChangeBlock)
        await f.store.send(.home)
        XCTAssertEqual(f.api.submissions.count, 0)
        XCTAssertNil(f.store.attempt)
    }

    func testSharedHistoryMacH3CBlocksContradictoryLocalMutation() async throws {
        let f = try ControllerStoreFixture(), transport = RouteProofTransport()
        let endpoints = StudioPrinterMemoryEndpoint()
        try endpoints.save(.init(name: "Synthetic", host: "192.168.1.10", serial: "SYNTHETIC12345"))
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
            makeTransport: { transport }, modelHistory: f.modelHistory)
        defer { device.disconnect(); f.store.disconnect() }
        f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        let initial = modelReport(f, model: "O1C2")
        f.api.report = initial; await f.connect()
        XCTAssertTrue(device.connect(name: "Synthetic", host: "192.168.1.10", serial: "SYNTHETIC12345",
                                     accessCode: "fixture", remember: false))
        transport.emit(.subscribed)
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE"}}"#.utf8)))
        for _ in 0..<200 where device.identityChangeBlock != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(device.identityChangeBlock, "Known current local proof is initially eligible")
        _ = try await device.sendControlCommand(["command": "set_bed_temp"], awaitReply: false)
        XCTAssertEqual(transport.writes, 1)
        var changed = modelReport(f, model: "N10")
        changed.printer_model_subscription = initial.printer_model_subscription
        changed.printer_model_evidence = .init(session_id: try XCTUnwrap(initial.printer_model_subscription).session_id,
            printer_serial_sha256: try XCTUnwrap(initial.printer_model_subscription).printer_serial_sha256,
            printer_type: "N10", product_name: nil, observed_at: f.clock.date)
        f.api.report = changed; await f.store.refresh()
        XCTAssertNotNil(device.identityChangeBlock)
        do { _ = try await device.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch {}
        XCTAssertEqual(transport.writes, 1)
    }
}

extension StudioControllerStoreTests {
    func testStorageDeletePresentationTracksSelectedMacIdentityWithoutBlockingReads() async throws {
        let f = try ControllerStoreFixture(), subscription = UUID(), entry = UUID()
        let endpoint = StudioPrinterMemoryEndpoint()
        try endpoint.save(.init(name: "Fixture", host: "192.0.2.2", serial: "SYNTHETIC12345"))
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoint,
            makeTransport: { OneButtonLANTransport() }, modelHistory: f.modelHistory)
        f.store.bindPrinterMonitoring(serial: "SYNTHETIC12345")
        f.api.report = routeFixtureReport(f, subscription: subscription); await f.connect()
        XCTAssertNil(f.store.modelIdentityChangeBlock)
        var reads = 0, deletes = 0
        f.api.storageHandler = { request in
            if request.kind == .list { reads += 1 }
            if request.kind == .delete { deletes += 1 }
            return try self.storageOperation(request, entry: entry, deleted: request.kind == .delete)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let storage = StudioStorageStore(makeBrowser: { _ in nil }, availability: { _ in false }, ledgerBlock: { nil }, downloadsRoot: root)
        storage.attach(lanPrinter: nil, controller: f.store)
        storage.refresh(device)
        let task = try XCTUnwrap(storage.listingTaskForTesting); await task.value
        XCTAssertEqual(reads, 1); XCTAssertNil(storage.deleteIdentityBlock(device))
        let item = try XCTUnwrap(storage.visibleItems().items.first)
        var publications = 0
        let watch = storage.objectWillChange.sink { _ in publications += 1 }
        defer { watch.cancel(); f.store.disconnect() }
        f.api.report = routeFixtureReport(f, subscription: subscription, model: "FUTURE")
        await f.store.refresh()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotNil(storage.deleteIdentityBlock(device))
        XCTAssertGreaterThan(publications, 0, "Controller identity change refreshes the Storage presentation")
        storage.delete(item, device: device)
        XCTAssertEqual(deletes, 0)
        storage.refresh(device)
        let readAgain = try XCTUnwrap(storage.listingTaskForTesting); await readAgain.value
        XCTAssertGreaterThanOrEqual(reads, 2, "Monitoring still allows listing")
    }
}

extension StudioControllerStoreTests {
    func testMonitorOnlyTaskResumeDoesNotSubmitButPauseAndStopStillDo() async throws {
        for action in [StudioControllerTaskAction.resume, .pause, .stop] {
            let (folder, _) = try packageFixture()
            let identity = try StudioControllerLocalClientIdentity.loadOrCreate(at: folder.appendingPathComponent("identity.json"))
            let f = try ControllerStoreFixture(identity: identity); await f.connect()
            let running = try nativeTaskFixture(f)
            var task = running.task.fields
            task["state"] = .string(action == .resume ? "PAUSE" : "RUNNING")
            let envelope: [String: StudioControllerValue] = ["schema_version": .integer(1), "task": .object(task),
                "capabilities": .object(["pause": .bool(action != .resume), "resume": .bool(action == .resume), "stop": .bool(true)])]
            let control = try StudioControllerCoding.decoder().decode(StudioControllerTaskControlSnapshot.self, from: StudioControllerCoding.encoder().encode(envelope))
            f.api.report = reportWithControl(f, control); await f.store.refresh()
            XCTAssertNotNil(f.store.modelIdentityChangeBlock)
            XCTAssertEqual(f.store.canControlTask(action), action != .resume)
            f.api.taskSubmitHandler = { _ in throw URLError(.networkConnectionLost) }
            await f.store.controlTask(action, expected: control.task, stopConfirmed: action == .stop)
            XCTAssertEqual(f.api.taskSubmissions.count, action == .resume ? 0 : 1, action.rawValue)
        }
    }
}

extension StudioControllerStoreTests {
    func testTwoMobileInstallationsKeepIndependentSelectionsAcrossSwitchRemovalAndResume() async throws {
        let primary = StudioPrinterEndpoint(name: "Primary", host: "192.168.1.20", serial: "PRIMARY00001")
        let extra = StudioPrinterEndpoint(name: "Second", host: "192.168.1.21", serial: "SECOND000001")
        let primaryID = try XCTUnwrap(StudioMobileFleetInventory.Printer(primary)).id
        let extraID = try XCTUnwrap(StudioMobileFleetInventory.Printer(extra)).id
        let extraSlot = UUID()
        let installations = [UUID(), UUID()]
        func setup(_ installation: UUID) throws -> (ControllerStoreFixture, StudioPrinterFleet, [RouteProofTransport]) {
            let f = try ControllerStoreFixture(identity: .init(id: installation, createdAt: Date()))
            let endpoints = StudioPrinterMemoryEndpoint()
            try endpoints.save(primary)
            let roster = StudioPrinterRosterMemory()
            try StudioPrinterRosterSlot(id: extraSlot, roster: roster).save(extra)
            let transports = [RouteProofTransport(), RouteProofTransport()]
            let first = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                                          makeTransport: { transports[0] }, modelHistory: f.modelHistory)
            let fleet = StudioPrinterFleet(first: first, roster: roster) { endpoints, _ in
                StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                                  makeTransport: { transports[1] }, modelHistory: f.modelHistory)
            }
            fleet.firstController = f.store
            return (f, fleet, transports)
        }
        func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
            for _ in 0..<250 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Fleet report did not arrive", file: file, line: line)
        }
        let (a, fleetA, transports) = try setup(installations[0])
        let (b, fleetB, _) = try setup(installations[1])
        defer {
            fleetA.setReportingActive(false); fleetB.setReportingActive(false)
            a.store.disconnect(); b.store.disconnect()
            fleetA.each { $0.disconnect() }; fleetB.each { $0.disconnect() }
        }
        fleetB.pick(extraSlot)
        for (index, endpoint) in [primary, extra].enumerated() {
            XCTAssertTrue(fleetA.members[index].store.connect(name: endpoint.name, host: endpoint.host,
                serial: endpoint.serial, accessCode: "synthetic-code", remember: false))
            transports[index].emit(.subscribed)
            let state = index == 0 ? "RUNNING" : "PAUSE"
            transports[index].emit(.message(try JSONSerialization.data(withJSONObject: ["print": [
                "command": "push_status", "msg": 0, "gcode_state": state, "bed_temper": 55
            ]])))
        }
        await a.connect(); await b.connect()
        fleetA.setReportingActive(true); fleetB.setReportingActive(true)
        try await wait { a.api.fleetReports.last?.inventory.observations.count == 2 && !b.api.fleetReports.isEmpty }
        let first = try XCTUnwrap(a.api.fleetReports.last)
        XCTAssertEqual(first.installation, try StudioMobileFleetReport.installationID(for: installations[0]))
        XCTAssertEqual(first.controllerSession, a.api.report.session_id)
        XCTAssertEqual(first.inventory.selected, primaryID)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: first.inventory.observations.map { ($0.id, $0.state) }),
                       [primaryID: "printing", extraID: "paused"])
        XCTAssertEqual(b.api.fleetReports.last?.installation, try StudioMobileFleetReport.installationID(for: installations[1]))
        XCTAssertEqual(b.api.fleetReports.last?.inventory.selected, extraID)
        XCTAssertEqual(b.api.fleetReports.last?.inventory.observations, [])

        var release: CheckedContinuation<Void, Never>?
        a.api.fleetHandler = { await withCheckedContinuation { release = $0 } }
        fleetA.pick(extraSlot)
        try await wait { release != nil }
        XCTAssertEqual(a.api.fleetReports.last?.inventory.selected, extraID)
        XCTAssertEqual(a.api.fleetReports.last?.inventory.observations.count, 2)
        let inFlight = a.api.fleetReports.count
        fleetA.pick(StudioPrinterFleet.firstID); fleetA.remove(extraSlot)
        await Task.yield()
        XCTAssertEqual(a.api.fleetReports.count, inFlight)
        a.api.fleetHandler = nil; release?.resume()
        try await wait { a.api.fleetReports.last?.inventory.printers.map(\.id) == [primaryID] }
        let afterRemoval = try XCTUnwrap(a.api.fleetReports.last)
        XCTAssertEqual(afterRemoval.inventory.selected, primaryID)
        XCTAssertGreaterThan(afterRemoval.revision, first.revision)
        XCTAssertEqual(afterRemoval.inventory.observations.map(\.id), [primaryID])
        XCTAssertEqual(b.api.fleetReports.last?.inventory.printers.map(\.id), [primaryID, extraID])
        XCTAssertEqual(b.api.fleetReports.last?.inventory.selected, extraID)

        fleetB.setReportingActive(false)
        let beforeBackground = b.api.fleetReports.count
        fleetB.pick(StudioPrinterFleet.firstID); fleetB.syncCompanion()
        await Task.yield()
        XCTAssertEqual(b.api.fleetReports.count, beforeBackground, "Background must let the server expire this device")
        fleetB.setReportingActive(true)
        try await wait { b.api.fleetReports.last?.inventory.selected == primaryID }
        b.store.disconnect()
        let disconnected = b.api.fleetReports.count
        fleetB.pick(extraSlot); fleetB.syncCompanion()
        await Task.yield()
        XCTAssertEqual(b.api.fleetReports.count, disconnected)
        await b.connect()
        try await wait { b.api.fleetReports.last?.inventory.selected == extraID }
    }

    func testNewPairingCanReportSecondarySelectionWithOfflinePrimaryAndHonorsManualDisconnect() async throws {
        let f = try ControllerStoreFixture(identity: .init(id: UUID(), createdAt: Date()),
                                          connectionPollSleep: { _ in throw CancellationError() })
        let primary = StudioPrinterMemoryEndpoint()
        try primary.save(.init(name: "Primary", host: "192.168.1.20", serial: "PRIMARY00001"))
        let roster = StudioPrinterRosterMemory(), second = UUID()
        let extra = StudioPrinterEndpoint(name: "Secondary", host: "192.168.1.21", serial: "SECOND000001")
        try StudioPrinterRosterSlot(id: second, roster: roster).save(extra)
        let fleet = StudioPrinterFleet(first: StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(),
            endpoints: primary), roster: roster) { endpoints, _ in
            StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints)
        }
        defer { fleet.setReportingActive(false); f.store.disconnect() }
        fleet.firstController = f.store; fleet.pick(second)
        let setup = try f.store.prepareSetup(f.configuration, token: "synthetic-controller-token")
        try setup.write(); setup.publish()
        XCTAssertNil(f.store.connectionObservationID, "Committing saved setup performs no network work")
        XCTAssertTrue(f.store.canStartPairedMonitoring)
        XCTAssertEqual(fleet.members[0].store.phase, .disconnected)
        f.api.report = f.report(printer: false)
        fleet.setReportingActive(true)
        f.store.startPairedMonitoring()
        XCTAssertNotNil(f.store.connectionObservationID)
        await f.store.maintainConnection()
        for _ in 0..<200 where f.api.fleetReports.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(f.api.fleetReports.last?.inventory.selected, try XCTUnwrap(StudioMobileFleetInventory.Printer(extra)).id)
        XCTAssertEqual(f.api.fleetReports.last?.inventory.observations, [])
        XCTAssertEqual(fleet.members[0].store.phase, .disconnected)
        f.store.disconnect()
        XCTAssertFalse(f.store.canStartPairedMonitoring)
        f.store.startPairedMonitoring()
        XCTAssertNil(f.store.connectionObservationID)
        try f.store.forgetPairing()
        XCTAssertFalse(f.store.canStartPairedMonitoring)
    }

    func testOlderCompanionMissingFleetEndpointIsProbedOncePerConnection() async throws {
        let installation = UUID()
        let f = try ControllerStoreFixture(identity: .init(id: installation, createdAt: Date()))
        let fleet = StudioPrinterFleet(first: StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(),
            endpoints: StudioPrinterMemoryEndpoint()), roster: StudioPrinterRosterMemory()) { endpoints, _ in
            StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints)
        }
        defer { fleet.setReportingActive(false); f.store.disconnect() }
        fleet.firstController = f.store
        f.api.fleetHandler = { throw StudioControllerError.notFound }
        await f.connect(); fleet.setReportingActive(true)
        for _ in 0..<100 where f.api.fleetReports.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<5 { fleet.syncCompanion(); await Task.yield() }
        XCTAssertEqual(f.api.fleetReports.count, 1)
        XCTAssertEqual(f.api.fleetReports.first?.inventory.printers, [])
        XCTAssertEqual(f.store.phase, .connected)
        XCTAssertTrue(f.api.submissions.isEmpty)
    }
}

extension StudioControllerStoreTests {
    func testScopedTransferLostReplyUsesOriginalPrinterAfterPickerSwitchAndRelaunch() async throws {
        for acknowledge in [false, true] {
            let f = try ControllerStoreFixture(), extraAPI = ControllerTestAPI()
            let mainSerial = "SYNTHETIC12345", serial = "SECONDUNIT1234"
            let digest = StudioRemotePrintPolicy.printerSerialSHA256(serial)
            let main = StudioPrinterMemoryEndpoint(), roster = StudioPrinterRosterMemory(), extraID = UUID()
            try main.save(.init(name: "Main", host: "192.168.1.10", serial: mainSerial))
            let endpoint = StudioPrinterEndpoint(name: "Additional", host: "192.168.1.28", serial: serial)
            try StudioPrinterRosterSlot(id: extraID, roster: roster).save(endpoint)
            func device(_ endpoints: any StudioPrinterEndpointStore) -> StudioDeviceStore {
                StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                    makeTransport: { StudioUnavailableAutomaticTransport() }, modelHistory: f.modelHistory)
            }
            let fleet = StudioPrinterFleet(first: device(main), roster: roster) { store, _ in device(store) }
            fleet.firstController = f.store
            f.store.bindPrinterMonitoring(serial: mainSerial)
            let extra = try XCTUnwrap(f.store.additionalPrinter(digest))
            var mainReport = f.report(identitySource: "lan_authenticated_mqtt")
            mainReport.printer_fleet = .init(schema_version: 1, printers: [
                .init(id: StudioRemotePrintPolicy.printerSerialSHA256(mainSerial), primary: true, print_files_enabled: nil),
                .init(id: digest, primary: false, print_files_enabled: true)])
            f.api.report = mainReport
            let base = f.report(printerID: "secondary", serial: serial, identitySource: "lan_authenticated_mqtt")
            let storage = StudioRemoteStorageStatus(schema_version: 1, enabled: true, helper: "ready",
                printer_serial_sha256: digest, max_store_bytes: 30 * 1_048_576, max_download_bytes: 30 * 1_048_576,
                max_listing_entries: 256, blocking_operation_id: nil, active: nil)
            let lan = StudioControllerLanPrintStatus(enabled: true, helper: "ready", blocking_job_id: nil,
                blocking_state: nil, active: nil, printer_serial_sha256: digest, feed_review: 1)
            var report = StudioControllerStatus(api_version: 1, controller_id: mainReport.controller_id,
                session_id: mainReport.session_id, worker: base.worker, capabilities: [:], printer: base.printer,
                lan_print: lan, printer_storage: storage)
            let subscription = UUID()
            report.printer_model_subscription = .init(session_id: subscription, printer_serial_sha256: digest,
                subscribed_at: f.clock.date, unqualified_observed: false)
            report.printer_model_evidence = .init(session_id: subscription, printer_serial_sha256: digest,
                printer_type: "O1C2", product_name: nil, observed_at: f.clock.date)
            extraAPI.report = report
            f.api.printerClientFactory = { scope in XCTAssertEqual(scope.digest, digest); return extraAPI }
            await f.connect()
            defer { f.store.disconnect() }
            let presence = StudioMobilePresence(device: .ipad, session: UUID())
            let update = StudioMobileFleetReport(inventory: try fleet.mobileInventory(), presence: presence,
                installation: UUID(), controllerSession: mainReport.session_id, revision: 1)
            f.store.acceptRegisteredFleet(update, connection: f.store.recoveryConnectionGeneration)
            for _ in 0..<200 where !extra.statusIsFresh || extra.modelIdentityChangeBlock != nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(extra.statusIsFresh)
            let (root, package) = try routeFixturePackage()
            defer { try? FileManager.default.removeItem(at: root) }
            let sending = StudioLANPrinter(storageRoot: root)
            fleet.recoveryPrinter = sending
            fleet.pick(extraID)
            var submitted: StudioRemoteStorageRequest?
            extraAPI.storageHandler = { request in
                submitted = request
                throw URLError(.networkConnectionLost)
            }
            try await sending.fileTransfers.send(package: package, title: "Lost file reply",
                using: StudioRemoteFileSender(controller: extra, device: fleet.picked))
            let request = try XCTUnwrap(submitted)
            XCTAssertEqual(request.identity.printerScope, digest)
            XCTAssertEqual(sending.fileTransfers.blockingRecord?.id, request.id)
            XCTAssertFalse(fleet.remove(extraID))
            fleet.pick(StudioPrinterFleet.firstID)
            let restored = StudioLANPrinter(storageRoot: root)
            fleet.recoveryPrinter = restored
            XCTAssertFalse(fleet.remove(extraID))
            let transfers = restored.fileTransfers
            f.api.storageReadHandler = { _ in XCTFail("Never check the primary ledger"); throw StudioControllerError.notFound }
            f.api.storageSettleHandler = { _, _, _ in XCTFail("Never settle the primary ledger"); return nil }
            await transfers.checkWithMac(controller: nil, device: fleet.picked, acknowledge: acknowledge)
            XCTAssertTrue(transfers.blockingRecord?.reason?.contains("original printer") == true)
            var calls = 0
            extraAPI.storageReadHandler = { id in
                calls += 1
                XCTAssertFalse(acknowledge)
                XCTAssertEqual(id, request.id)
                return try self.storageOperation(request, entry: UUID())
            }
            extraAPI.storageSettleHandler = { id, identity, checked in
                calls += 1
                XCTAssertTrue(acknowledge && checked)
                XCTAssertEqual(identity, request.identity)
                XCTAssertEqual(id, request.id)
                return .init(operation_id: id, controller_id: mainReport.controller_id, session_id: mainReport.session_id,
                    printer_serial_sha256: digest, kind: .store_file, state: .uncertain, error: nil,
                    created_at: 1000, updated_at: 1001, acknowledged: true, result: nil)
            }
            await transfers.checkWithMac(controller: f.store, device: fleet.picked, acknowledge: acknowledge, expectedID: UUID())
            XCTAssertEqual(calls, 0, "A stale confirmation cannot act on a different record")
            await transfers.checkWithMac(controller: f.store, device: fleet.picked, acknowledge: acknowledge, expectedID: request.id)
            XCTAssertEqual(calls, 1)
            XCTAssertNil(transfers.blockingRecord)
            XCTAssertEqual(transfers.latest?.state, acknowledge ? .uncertain : .completed)
            XCTAssertEqual(transfers.latest?.acknowledged, acknowledge)
            XCTAssertEqual(extraAPI.uploads.count, 1)
            XCTAssertEqual(extraAPI.storageKinds, [.store_file])
            XCTAssertTrue(f.api.uploads.isEmpty && f.api.storageKinds.isEmpty && f.api.submissions.isEmpty)
            XCTAssertTrue(fleet.pickedMember.first)
            XCTAssertTrue(fleet.remove(extraID))
        }
    }
}
