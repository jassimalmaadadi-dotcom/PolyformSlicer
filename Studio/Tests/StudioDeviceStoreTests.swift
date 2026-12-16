import Foundation
import SwiftUI
import Combine
import CryptoKit
import PrinterFileTransfer
import Darwin
import XCTest
@testable import Studio

/// Synthetic transports and memory stores only. Queue drains establish callback
/// order; the injected monotonic clock advances deadlines without sleeping.
@MainActor final class StudioDeviceStoreTests: XCTestCase {
    private let printerA = StudioPrinterEndpoint(name: "Printer A", host: "192.168.1.10", serial: "31BTEST000001")
    private let printerB = StudioPrinterEndpoint(name: "Printer B", host: "192.168.1.11", serial: "31BTEST000002")
    private let codeA = "synthetic-code-a"
    private let codeB = "synthetic-code-b"

    func testAcceptedBootstrapNotificationsFollowReportOrderAndRejectStaleSession() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let first = try XCTUnwrap(fixture.transports.last)
        let version = json(#"{"info":{"command":"get_version","sequence_id":"123","module":[{"name":"ota","product_name":"Bambu Lab H2C"}]}}"#)
        first.emit(.subscribed); first.emit(.message(version)); first.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks()
        XCTAssertEqual(first.bootstrapNotifications, [.version, .full])
        first.bootstrapNotifications.removeAll()
        first.emit(.message(fullStatus(progress: 2))); first.emit(.message(version))
        await drainCallbacks()
        XCTAssertEqual(first.bootstrapNotifications, [.full, .version])
        first.bootstrapNotifications.removeAll()
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let second = try XCTUnwrap(fixture.transports.last)
        XCTAssertFalse(first === second)
        second.emit(.subscribed); await drainCallbacks()
        first.emit(.message(version)); first.emit(.message(fullStatus(progress: 3)))
        await drainCallbacks()
        XCTAssertTrue(first.bootstrapNotifications.isEmpty)
        XCTAssertTrue(second.bootstrapNotifications.isEmpty)
        second.emit(.message(version)); await drainCallbacks()
        XCTAssertEqual(second.bootstrapNotifications, [.version])
    }

    func testGroupingReconcilesWithoutSidebarAndRetiresExpiredOrReplacedSessions() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio-grouping-" + UUID().uuidString)
        var injectDuringFirstPush: (() -> Void)?
        var injected = false, failFirstPush = true, holdPreflight = false
        var held: CheckedContinuation<Void, Never>?
        var slices = 0, estimates = 0
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root, responseInterceptor: { request, response in
            let command = request["command"] as? String
            if command == "slice_package" || command == "slice" { slices += 1 }
            if command == "routing_estimate" { estimates += 1 }
            if command == "machine_filaments", failFirstPush {
                failFirstPush = false
                return ["success": false, "error": "Synthetic transient failure"]
            }
            if command == "machine_filaments", !injected {
                injected = true; injectDuringFirstPush?()
            }
            return response
        }, groupingPreflightAfterApply: {
            if holdPreflight {
                holdPreflight = false
                await withCheckedContinuation { held = $0 }
            }
        })
        await model.start(); XCTAssertTrue(model.initialized)
        var selection = ProfileSelection(); selection.filamentMapMode = .convenience
        let selected = await model.selectProfiles(selection); XCTAssertTrue(selected)
        // No sidebar or grouping summary is mounted in this test.
        model.bindGroupingDevice(store)
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let first = try XCTUnwrap(fixture.transports.last)
        func report(_ color: String) -> Data {
            json("{\"print\":{\"command\":\"push_status\",\"msg\":0,\"printer_type\":\"O1C2\",\"gcode_state\":\"IDLE\",\"fun\":\"1000000000000000\",\"ams\":{\"ams_exist_bits\":\"1\",\"tray_exist_bits\":\"8\",\"ams\":[{\"id\":\"0\",\"info\":\"3\",\"tray\":[{\"id\":\"3\",\"tray_info_idx\":\"GFA00\",\"tray_type\":\"PLA\",\"tray_color\":\"\(color)\"}]}]},\"device\":{\"extruder\":{\"state\":2,\"info\":[{\"id\":0},{\"id\":1}]}}}}")
        }
        func waitFor(_ predicate: () -> Bool) async -> Bool {
            for _ in 0..<200 {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return predicate()
        }
        injectDuringFirstPush = {
            first.emit(.message(report("00FF00FF")))
            first.emit(.message(report("0000FFFF")))
        }
        first.emit(.subscribed); first.emit(.message(report("FF0000FF")))
        await drainCallbacks()
        let installed = await waitFor { model.routingState.machineContext }; XCTAssertTrue(installed)
        // Multiple reports while a native operation may be in flight must end
        // with the final observed spool, not a queued obsolete one.
        await drainCallbacks()
        XCTAssertTrue(injected, "Fixture did not change reports during the first native push")
        let latest = try store.printerSyncInventory(.filaments, catalog: model.catalog)
        let latestPayload = StudioNozzleGrouping.machineFilaments(latest.slots, catalog: model.catalog)
        let caughtUp = await waitFor { model.groupingReconciliationIsCurrent }
        XCTAssertTrue(caughtUp, "Latest report was not reconciled")
        let redundant = await model.setMachineFilaments(latestPayload, validate: {
            (try? store.printerSyncInventory(.filaments, catalog: model.catalog)) == latest
        })
        XCTAssertEqual(redundant, false, "Native context was not the latest report")
        await model.addShape(.cube, size: 5)
        XCTAssertTrue(model.hasObjects)
        await model.slice()
        let previewID = try XCTUnwrap(model.preview?.id, "Synthetic baseline slice failed: \(model.error ?? "nil")")
        let initialSliceCount = slices
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        let second = try XCTUnwrap(fixture.transports.last)
        second.emit(.subscribed); second.emit(.message(report("0000FFFF"))); await drainCallbacks()
        let samePayloadSettled = await waitFor { model.groupingReconciliationIsCurrent }
        XCTAssertTrue(samePayloadSettled)
        XCTAssertEqual(model.preview?.id, previewID, "A same-payload session replacement discarded preview")
        await model.slice()
        XCTAssertEqual(model.preview?.id, previewID)
        XCTAssertEqual(slices, initialSliceCount, "Same effective payload needlessly resliced")

        // Hold an estimate after native preflight, then queue a real edit. The
        // queue marks the estimate stopped; its follow-on native command must
        // never be submitted when the preflight resumes.
        holdPreflight = true
        let estimate = Task { _ = try? await model.routingEstimate(for: model.selection) }
        let reached = await waitFor { held != nil }; XCTAssertTrue(reached)
        guard let continuation = held else { estimate.cancel(); return }
        let edit = Task { await model.addShape(.cube, size: 4) }
        let stopped = await waitFor { model.groupingPreflightWasStopped }; XCTAssertTrue(stopped)
        continuation.resume(); await estimate.value; await edit.value
        XCTAssertEqual(estimates, 0, "A stopped preflight submitted a native estimate")

        fixture.clock.advance(31)
        // Gate must refuse even before the periodic reconciliation has run.
        await model.slice()
        XCTAssertNil(model.preview, "An expired printer report reached the slicer")
        XCTAssertTrue((model.error ?? "").contains("out of date") || model.profileMappingIssue != nil,
                      "An expired report must block Convenience slicing")
        let expired = await waitFor { !model.routingState.machineContext }; XCTAssertTrue(expired, "Expired report did not retire live context")
        receipts.set(h2cReceipt(131)); second.emit(.message(report("0000FFFF"))); await drainCallbacks()
        let renewed = await waitFor { model.routingState.machineContext }; XCTAssertTrue(renewed, "Renewed report did not restore context")
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let retired = await waitFor { !model.routingState.machineContext }; XCTAssertTrue(retired, "Replaced session kept old printer context")
        second.emit(.message(report("FF0000FF"))); await drainCallbacks()
        XCTAssertFalse(model.routingState.machineContext, "Retired session repopulated context")
        store.disconnect()
    }

    func testSkipObjectBindingUsesOneCurrentReportAndNeverOpenProjectOrMergedState() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        let full: [String: Any] = ["command": "push_status", "msg": 0, "printer_type": "O1C2", "gcode_state": "RUNNING",
            "mc_percent": 2, "job_id": 71, "gcode_file": "opaque-current-file", "plate_idx": 2, "s_obj": [],
            "fun": String((UInt64(1) << 49) | (UInt64(1) << 31), radix: 16), "print_type": "local", "device": ["type": 1]]
        transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": full])))
        await drainCallbacks()
        let first = try XCTUnwrap(store.skipObjectsContext)
        XCTAssertEqual(first.plate, 2); XCTAssertEqual(first.skipped, []); XCTAssertNil(first.issue)
        XCTAssertNil(store.currentProjectTransportFactory, "No guessed live file tunnel is installed")
        await store.skipObjects.load(current: { store.skipObjectsContext }, factory: store.currentProjectTransportFactory)
        XCTAssertTrue(transport.commands.isEmpty, "Opening unsupported metadata does not issue a control")
        fixture.clock.advance(1); receipts.set(h2cReceipt(101))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"bed_temper":56}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.skipObjectsContext, first, "Unrelated telemetry must not renew the task receipt")
        fixture.clock.advance(1); receipts.set(h2cReceipt(102))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"s_obj":[37]}}"#)))
        await drainCallbacks()
        XCTAssertNil(store.skipObjectsContext, "Skipped IDs cannot borrow a job identity from the merged snapshot")
        var fresh = full; fresh["s_obj"] = [37]
        transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": fresh])))
        await drainCallbacks()
        XCTAssertEqual(store.skipObjectsContext?.skipped, [37])
        store.disconnect()
        transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": full])))
        await drainCallbacks()
        XCTAssertNil(store.skipObjectsContext)
        XCTAssertTrue(transport.commands.isEmpty, "A retired callback cannot install an object binding or send anything")
    }

    func testFanAndSpeedOnlyReportsPublishWithoutUnknownFieldOrAckRedraws() async throws {
        let fixture = DeviceStoreFixture(), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 2)))
        await drainCallbacks()
        let baseline = try XCTUnwrap(store.snapshot)
        var publications = 0
        let subscription = store.$snapshot.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel(); store.disconnect() }
        let statusDate = store.lastStatusDate
        fixture.clock.advance(1)
        let fan = json(#"{"print":{"command":"push_status","msg":1,"fan_gear":153}}"#)
        transport.emit(.message(fan)); await drainCallbacks()
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(store.snapshot, baseline, "Generic snapshot equality ignores these feature-owned fields")
        XCTAssertEqual(StudioPrintControlReport(try XCTUnwrap(store.snapshot)).fans.first { $0.id == 1 }?.step, 6)
        XCTAssertEqual(store.lastStatusDate, statusDate, "Publication must not invent fresh status authority")
        transport.emit(.message(fan)); await drainCallbacks()
        XCTAssertEqual(publications, 1, "An identical fan report is still a no-op")

        let speed = json(#"{"print":{"command":"push_status","msg":1,"spd_lvl":3,"spd_mag":124}}"#)
        transport.emit(.message(speed)); await drainCallbacks()
        let report = StudioPrintControlReport(try XCTUnwrap(store.snapshot))
        XCTAssertEqual(report.speedLevel, .sport); XCTAssertEqual(report.speedPercent, 124)
        XCTAssertEqual(publications, 2)
        transport.emit(.message(speed))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"future_feature_noise":17}}"#)))
        transport.emit(.message(json(#"{"print":{"command":"gcode_line","sequence_id":"not-awaited","result":"success"}}"#)))
        await drainCallbacks()
        XCTAssertEqual(publications, 2, "Repeated values, unknown raw fields and acknowledgements must not redraw")
        XCTAssertTrue(transport.commands.isEmpty, "Observing a changed report must never send or resend a command")
    }

    func testAirDuctOnlyReportPublishesChangedFanAndMode() async throws {
        let fixture = DeviceStoreFixture(), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","cfg":"0","fun":"0","aux":"0","stat":"0","device":{"type":1,"airduct":{"modeCur":0,"subMode":0,"modeList":[{"modeId":0,"ctrl":[16],"off":[]},{"modeId":1,"ctrl":[16],"off":[]}],"parts":[{"id":16,"func":1,"state":0,"range":6553600}]}}}}"#)))
        await drainCallbacks()
        var publications = 0
        let subscription = store.$snapshot.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel(); store.disconnect() }
        let fan = json(#"{"print":{"command":"push_status","msg":1,"device":{"airduct":{"parts":[{"id":16,"func":1,"state":70,"range":6553600}]}}}}"#)
        transport.emit(.message(fan)); await drainCallbacks()
        XCTAssertEqual(StudioPrintControlReport(try XCTUnwrap(store.snapshot)).fans.first { $0.id == 1 }?.step, 7)
        XCTAssertEqual(publications, 1)
        let mode = json(#"{"print":{"command":"push_status","msg":1,"device":{"airduct":{"modeCur":1,"subMode":1}}}}"#)
        transport.emit(.message(mode)); await drainCallbacks()
        XCTAssertEqual(StudioPrintControlReport(try XCTUnwrap(store.snapshot)).airDuct?.currentMode, 1)
        XCTAssertEqual(publications, 2)
        transport.emit(.message(mode)); transport.emit(.message(fan)); await drainCallbacks()
        XCTAssertEqual(publications, 2, "Repeated decoded air-duct state must remain a no-op")
        XCTAssertTrue(transport.commands.isEmpty)
    }

    func testEqualDisplayReportsStillRefreshEvidenceWithoutRedrawingUnchangedValues() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(fullStatus(progress: 2)))
        await drainCallbacks()
        var snapshots = 0, phases = 0, messages = 0
        let subscriptions = [
            store.$snapshot.dropFirst().sink { _ in snapshots += 1 },
            store.$phase.dropFirst().sink { _ in phases += 1 },
            store.$message.dropFirst().sink { _ in messages += 1 }
        ]
        fixture.clock.advance(5); receipts.set(h2cReceipt(105))
        transport.emit(.message(fullStatus(progress: 2)))
        await drainCallbacks()
        XCTAssertEqual(snapshots, 0); XCTAssertEqual(phases, 0); XCTAssertEqual(messages, 0)
        XCTAssertEqual(store.lastStatusDate, fixture.clock.date)
        XCTAssertEqual(store.latestJobObservation?.receipt, h2cReceipt(105))
        XCTAssertTrue(store.statusIsFresh)

        fixture.clock.advance(31); store.checkFreshness()
        XCTAssertEqual(store.phase, .stale)
        receipts.set(h2cReceipt(136)); transport.emit(.message(fullStatus(progress: 2)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(phases, 2, "Stale and recovery must still publish")
        XCTAssertEqual(snapshots, 0)
        XCTAssertEqual(store.latestJobObservation?.receipt, h2cReceipt(136))

        fixture.clock.advance(1); receipts.set(h2cReceipt(137))
        transport.emit(.message(fullStatus(progress: 3)))
        await drainCallbacks()
        XCTAssertEqual(snapshots, 1, "A real display change must publish")
        XCTAssertEqual(store.snapshot?.progress, 3)
        XCTAssertTrue(transport.commands.isEmpty)
        withExtendedLifetime(subscriptions) {}
        store.disconnect()
    }

    func testFleetObservationBindsIdentityAndAgeToTheOriginalStateAndDisconnect() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        let a = try XCTUnwrap(StudioMobileFleetInventory.Printer(printerA))
        let b = try XCTUnwrap(StudioMobileFleetInventory.Printer(printerB))
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        XCTAssertNil(store.fleetObservation(for: a))
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        XCTAssertEqual(store.fleetObservation(for: a), .init(id: a.id, state: "printing", age_seconds: 0))
        XCTAssertNil(store.fleetObservation(for: b))
        fixture.clock.advance(12); receipts.set(h2cReceipt(112))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"bed_temper":30}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.fleetObservation(for: a), .init(id: a.id, state: "printing", age_seconds: 12))
        fixture.clock.advance(18)
        XCTAssertNotEqual(store.fleetObservation(for: a)?.state, "printing")
        receipts.set(h2cReceipt(130))
        transport.emit(.failed("lost authenticated printer")); await drainCallbacks()
        XCTAssertEqual(store.fleetObservation(for: a), .init(id: a.id, state: "offline", age_seconds: 0))
        XCTAssertNil(store.fleetObservation(for: b))
        fixture.clock.advance(30)
        XCTAssertNil(store.fleetObservation(for: a))
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        XCTAssertNil(store.fleetObservation(for: a)); XCTAssertNil(store.fleetObservation(for: b))
        store.disconnect()
    }

    func testDisplayStatusRequiresSubscribedFullReportAndExpiresWithoutTimerTick() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertNil(store.localPrinterStatusForDisplay)
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        XCTAssertNil(store.localPrinterStatusForDisplay, "Unsubscribed messages cannot establish a display state")
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        XCTAssertEqual(store.localPrinterStatusForDisplay, .init(serialSHA256: StudioControllerConfiguration.sha256(Data(printerA.serial.utf8)), state: "RUNNING"))
        fixture.clock.advance(30)
        XCTAssertNotNil(store.localPrinterStatusForDisplay)
        fixture.clock.advance(0.01)
        XCTAssertEqual(store.phase, .connected, "The getter must expire even before the periodic timer runs")
        XCTAssertNil(store.localPrinterStatusForDisplay)
        store.disconnect()
    }

    func testDisplayStatusDoesNotRefreshOldStateWithTemperatureDeltaOrVersion() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        fixture.clock.advance(29)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"bed_temper":56}}"#)))
        await drainCallbacks(); fixture.clock.advance(2)
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertEqual(store.snapshot?.state, "RUNNING")
        XCTAssertNil(store.localPrinterStatusForDisplay, "Merged state has its own age; other sensors cannot refresh it")
        transport.emit(.message(json(#"{"info":{"command":"get_version","module":[]}}"#)))
        await drainCallbacks(); XCTAssertNil(store.localPrinterStatusForDisplay)
        receipts.set(h2cReceipt(131))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"gcode_state":"PAUSE"}}"#)))
        await drainCallbacks(); XCTAssertEqual(store.localPrinterStatusForDisplay?.state, "PAUSE")
        store.disconnect()
    }

    func testDisplayStatusRetiresInvalidOrAbsentFullStateAndClockRollback() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        fixture.clock.advance(-1); XCTAssertNil(store.localPrinterStatusForDisplay)
        fixture.clock.advance(1); XCTAssertNotNil(store.localPrinterStatusForDisplay)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"gcode_state":null}}"#)))
        await drainCallbacks(); XCTAssertNil(store.localPrinterStatusForDisplay)
        transport.emit(.message(fullStatus(progress: 3))); await drainCallbacks()
        XCTAssertNotNil(store.localPrinterStatusForDisplay)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"bed_temper":55}}"#)))
        await drainCallbacks(); XCTAssertNil(store.localPrinterStatusForDisplay)
        store.disconnect()
    }

    func testDisplayStatusCannotCarryAcrossBackgroundReconnectOrPrinterChange() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let old = try XCTUnwrap(fixture.transports.first)
        old.emit(.subscribed); old.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        XCTAssertNotNil(store.localPrinterStatusForDisplay)
        store.enteredBackground(); XCTAssertNil(store.localPrinterStatusForDisplay)
        store.enteredForeground(); XCTAssertNil(store.localPrinterStatusForDisplay)
        let replacement = try XCTUnwrap(fixture.transports.last)
        replacement.emit(.subscribed); await drainCallbacks(); XCTAssertNil(store.localPrinterStatusForDisplay)
        old.emit(.message(fullStatus(progress: 99))); await drainCallbacks(); XCTAssertNil(store.localPrinterStatusForDisplay)
        replacement.emit(.message(fullStatus(progress: 3))); await drainCallbacks(); XCTAssertNotNil(store.localPrinterStatusForDisplay)
        XCTAssertTrue(connect(store, to: printerB, code: codeB)); XCTAssertNil(store.localPrinterStatusForDisplay)
        let next = try XCTUnwrap(fixture.transports.last)
        next.emit(.subscribed); next.emit(.message(fullStatus(progress: 4))); await drainCallbacks()
        XCTAssertEqual(store.localPrinterStatusForDisplay?.serialSHA256, StudioControllerConfiguration.sha256(Data(printerB.serial.utf8)))
        next.emit(.failed("synthetic")); await drainCallbacks(); XCTAssertNil(store.localPrinterStatusForDisplay)
        store.disconnect()
    }

    func testDisplayStatusUsesOriginalReceiptRatherThanDelayedMainActorDelivery() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 2)))
        fixture.clock.advance(31)
        await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertNil(store.localPrinterStatusForDisplay, "Queued old reports cannot become a current state at delivery")
        receipts.set(h2cReceipt(131)); transport.emit(.message(fullStatus(progress: 3))); await drainCallbacks()
        XCTAssertNotNil(store.localPrinterStatusForDisplay)
        receipts.set(h2cReceipt(130)); transport.emit(.message(fullStatus(progress: 4))); await drainCallbacks()
        XCTAssertNil(store.localPrinterStatusForDisplay, "Out-of-order transport receipts retire the display observation")
        receipts.set(h2cReceipt(132)); transport.emit(.message(fullStatus(progress: 5))); await drainCallbacks()
        XCTAssertNil(store.localPrinterStatusForDisplay, "A future receipt cannot be current")
        fixture.clock.advance(1); XCTAssertNotNil(store.localPrinterStatusForDisplay)
        store.disconnect()
    }

    func testDevelopmentTraceRequiresExactlyOneCanonicalLaunchUUID() {
        let id = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!, canonical = id.uuidString.lowercased()
        XCTAssertNil(StudioDeviceStore.developmentTraceID(arguments: ["Studio"]))
        XCTAssertNil(StudioDeviceStore.developmentTraceID(arguments: ["Studio", "--studio-job-trace"]))
        XCTAssertNil(StudioDeviceStore.developmentTraceID(arguments: ["Studio", "--studio-job-trace", "invalid"]))
        XCTAssertNil(StudioDeviceStore.developmentTraceID(arguments: ["Studio", "--studio-job-trace", id.uuidString]))
        XCTAssertNil(StudioDeviceStore.developmentTraceID(arguments: ["Studio", "--studio-job-trace", canonical, "--studio-job-trace", canonical]))
        XCTAssertEqual(StudioDeviceStore.developmentTraceID(arguments: ["Studio", "--studio-job-trace", canonical]), id)
    }

    func testDevelopmentTraceCapturesCallbackFactsAndNeverRebindsAfterRetirement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID(), receipt = StudioDeviceStore.TransportReceipt(receivedAt: Date(timeIntervalSince1970: 1_700_000_100), receivedUptime: 100)
        let trace = try XCTUnwrap(StudioPrinterJobTrace.Session.startIfEnabled(enabled: true, traceID: id, directory: directory,
            startedAt: receipt.receivedAt, startedUptime: receipt.receivedUptime))
        let fixture = DeviceStoreFixture(receipt: receipt, jobTrace: trace), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"mc_percent":1,"task_id":"synthetic-private-task","gcode_file":"synthetic-private-path","subtask_name":"synthetic-private-name","gcode_state":"RUNNING"}}"#)))
        fixture.clock.advance(5)
        await drainCallbacks()
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"task_id":null}}"#)))
        transport.emit(.message(json(#"{"info":{"command":"get_version","module":[]}}"#)))
        transport.emit(.message(Data("malformed private payload".utf8)))
        await drainCallbacks()
        await trace.drainForTesting()
        let beforeRetire = trace.recordCount
        store.enteredBackground(); await trace.drainForTesting(); let retired = trace.recordCount
        XCTAssertEqual(retired, beforeRetire + 1); XCTAssertEqual(trace.stopReason, .retired(.localInvalidation))
        store.enteredForeground()
        let next = try XCTUnwrap(fixture.transports.last)
        next.emit(.subscribed); next.emit(.message(fullStatus(progress: 2)))
        transport.emit(.message(fullStatus(progress: 99)))
        await drainCallbacks()
        await trace.drainForTesting()
        XCTAssertEqual(trace.recordCount, retired); XCTAssertEqual(store.snapshot?.progress, 2)
        store.disconnect()
        let file = directory.appendingPathComponent("job-trace-\(id.uuidString.lowercased()).jsonl")
        let data = try Data(contentsOf: file), text = try XCTUnwrap(String(data: data, encoding: .utf8))
        for forbidden in [printerA.serial, codeA, printerA.host, "synthetic-private-task", "synthetic-private-path", "synthetic-private-name", "malformed private payload"] { XCTAssertFalse(text.contains(forbidden)) }
        let records = try text.split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        let report = try XCTUnwrap(records.first { $0["record_kind"] as? String == "report" })
        XCTAssertEqual(report["received_at"] as? String, "2023-11-14T22:15:00.000Z")
        XCTAssertEqual(report["received_uptime"] as? Double, 100)
        XCTAssertEqual(report["printer_serial_sha256"] as? String, StudioControllerConfiguration.sha256(Data(printerA.serial.utf8)))
        XCTAssertEqual(report["state"] as? String, "RUNNING")
        XCTAssertTrue(records.contains { $0["record_kind"] as? String == "non_job" })
        XCTAssertTrue(records.contains { $0["record_kind"] as? String == "malformed" })
        let invalid = try XCTUnwrap(records.first { ($0["invalid_fields"] as? [String]) == ["task_id"] })
        XCTAssertEqual(invalid["present_fields"] as? [String], ["task_id"])
    }

    func testDevelopmentTraceWriteFailureCannotChangeTelemetryOrRequestRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let receipt = StudioDeviceStore.TransportReceipt(receivedAt: Date(timeIntervalSince1970: 1_700_000_100), receivedUptime: 100)
        let probe = TraceWriterProbe()
        let trace = traceSession(directory, id: UUID(), receipt: receipt, probe: probe)
        let off = DeviceStoreFixture(receipt: receipt), on = DeviceStoreFixture(receipt: receipt, jobTrace: trace)
        XCTAssertTrue(connect(off.store, to: printerA, code: codeA)); XCTAssertTrue(connect(on.store, to: printerA, code: codeA))
        let a = try XCTUnwrap(off.transports.first), b = try XCTUnwrap(on.transports.first)
        await trace.drainForTesting()
        probe.failWrites()
        for transport in [a, b] {
            transport.emit(.subscribed)
            transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"task_id":"before-baseline"}}"#)))
            transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"mc_percent":4,"task_id":"current-task"}}"#)))
        }
        await drainCallbacks()
        await trace.drainForTesting()
        XCTAssertEqual(trace.stopReason, .ioFailure)
        XCTAssertEqual(a.fullStatusRequests, 1); XCTAssertEqual(b.fullStatusRequests, a.fullStatusRequests)
        XCTAssertEqual(on.store.snapshot, off.store.snapshot); XCTAssertEqual(on.store.phase, off.store.phase)
        XCTAssertEqual(on.store.lastStatusDate, off.store.lastStatusDate)
        XCTAssertEqual(on.store.latestJobObservation?.report, off.store.latestJobObservation?.report)
        XCTAssertEqual(on.store.statusIsFresh, off.store.statusIsFresh)
        off.store.disconnect(); on.store.disconnect(); await trace.drainForTesting()
    }

    func testDevelopmentTraceDefaultOffSessionDoesNoIOAndMonitoringMatches() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("absent-trace-" + UUID().uuidString)
        let trace = StudioPrinterJobTrace.Session.startIfEnabled(traceID: UUID(), directory: missing,
            startedAt: Date(timeIntervalSince1970: .nan), startedUptime: -.infinity, createPrivateDirectory: true)
        XCTAssertNil(trace); XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        let receipt = traceReceipt()
        let off = DeviceStoreFixture(receipt: receipt), on = DeviceStoreFixture(receipt: receipt, jobTrace: trace)
        XCTAssertTrue(connect(off.store, to: printerA, code: codeA)); XCTAssertTrue(connect(on.store, to: printerA, code: codeA))
        for fixture in [off, on] {
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 4)))
            transport.emit(.message(Data("invalid synthetic payload".utf8)))
        }
        await drainCallbacks(); assertMonitoringEqual(on, off)
        off.store.disconnect(); on.store.disconnect()
        XCTAssertEqual(on.transports[0].disconnects, off.transports[0].disconnects)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testDevelopmentTraceBlockedInitializationAndBindDoNotBlockConnect() async throws {
        for blockInitialization in [true, false] {
            let directory = try traceDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
            let id = UUID(), receipt = traceReceipt(), probe = TraceWriterProbe(blockCall: blockInitialization ? nil : 1)
            let trace = StudioPrinterJobTrace.Session(startedAt: receipt.receivedAt, startedUptime: receipt.receivedUptime) {
                if blockInitialization { probe.park() }
                return try StudioPrinterJobTrace(traceID: id, directory: directory, startedAt: receipt.receivedAt,
                    startedUptime: receipt.receivedUptime, reservesTerminal: true, writer: probe.write)
            }
            defer { probe.release() }
            let off = DeviceStoreFixture(receipt: receipt), on = DeviceStoreFixture(receipt: receipt, jobTrace: trace)
            XCTAssertTrue(connect(off.store, to: printerA, code: codeA)); XCTAssertTrue(connect(on.store, to: printerA, code: codeA))
            await waitForBlocked(probe)
            for fixture in [off, on] {
                fixture.transports[0].emit(.subscribed); fixture.transports[0].emit(.message(fullStatus(progress: 7)))
                fixture.clock.advance(5)
            }
            await drainCallbacks()
            assertMonitoringEqual(on, off); XCTAssertEqual(on.store.phase, .connected)
            XCTAssertEqual(on.store.latestJobObservation?.receipt, receipt)
            XCTAssertEqual(trace.status.outstandingCommands, 2, "Blocked initialization/bind and queued report count against the same bound.")
            XCTAssertEqual(trace.status.recordCount, 0)
            probe.release(); await trace.drainForTesting()
            let rows = try traceRows(directory, id: id)
            XCTAssertEqual(rows.compactMap { $0["record_kind"] as? String }, ["bound", "report"])
            XCTAssertEqual(rows[1]["received_uptime"] as? Double, 100)
            XCTAssertEqual(rows[1]["received_at"] as? String, "2023-11-14T22:15:00.000Z")
            off.store.disconnect(); on.store.disconnect(); await trace.drainForTesting()
        }
    }

    func testDevelopmentTraceBlockedReportPreservesMonitoringAndNeverRestampsFreshness() async throws {
        let directory = try traceDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID(), receipt = traceReceipt(), probe = TraceWriterProbe(blockCall: 2)
        let trace = traceSession(directory, id: id, receipt: receipt, probe: probe)
        defer { probe.release() }
        let off = DeviceStoreFixture(receipt: receipt), on = DeviceStoreFixture(receipt: receipt, jobTrace: trace)
        for fixture in [off, on] {
            XCTAssertTrue(connect(fixture.store, to: printerA, code: codeA))
            fixture.transports[0].emit(.subscribed); fixture.transports[0].emit(.message(fullStatus(progress: 1)))
        }
        await drainCallbacks(); await waitForBlocked(probe)
        for fixture in [off, on] {
            fixture.clock.advance(5)
            fixture.transports[0].emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":8,"task_id":"synthetic-next-task"}}"#)))
            fixture.transports[0].emit(.message(Data("synthetic malformed".utf8)))
        }
        await drainCallbacks(); assertMonitoringEqual(on, off)
        let acceptedAt = on.store.lastStatusDate
        for fixture in [off, on] { fixture.clock.advance(31); fixture.store.checkFreshness() }
        assertMonitoringEqual(on, off); XCTAssertEqual(on.store.phase, .stale); XCTAssertFalse(on.store.statusIsFresh)
        XCTAssertEqual(trace.status.recordCount, 1)
        probe.release(); await trace.drainForTesting()
        assertMonitoringEqual(on, off)
        XCTAssertEqual(on.store.lastStatusDate, acceptedAt); XCTAssertFalse(on.store.statusIsFresh)
        let rows = try traceRows(directory, id: id)
        XCTAssertEqual(rows.compactMap { $0["record_kind"] as? String }, ["bound", "report", "report", "malformed"])
        XCTAssertTrue(rows.allSatisfy { $0["received_uptime"] as? Double == 100 }, "Worker execution must never replace original receipt clocks.")
        off.store.disconnect(); on.store.disconnect(); await trace.drainForTesting()
    }

    func testDevelopmentTraceDisconnectDuringBlockedWriteSealsBeforeReturning() async throws {
        let directory = try traceDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID(), receipt = traceReceipt(), probe = TraceWriterProbe(blockCall: 2)
        let trace = traceSession(directory, id: id, receipt: receipt, probe: probe)
        defer { probe.release() }
        let fixture = DeviceStoreFixture(receipt: receipt, jobTrace: trace), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let old = fixture.transports[0]
        old.emit(.subscribed); old.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks(); await waitForBlocked(probe)
        fixture.clock.advance(3); store.disconnect()
        XCTAssertEqual(store.phase, .disconnected); XCTAssertNil(store.latestJobObservation)
        XCTAssertGreaterThanOrEqual(old.disconnects, 1)
        XCTAssertEqual(trace.stopReason, .retired(.localInvalidation)); XCTAssertFalse(trace.status.accepting)
        XCTAssertFalse(trace.status.terminalPersisted, "Admission sealing is not durable retirement while writer is blocked.")
        old.emit(.message(fullStatus(progress: 99))); await drainCallbacks()
        XCTAssertNil(store.latestJobObservation)
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let next = try XCTUnwrap(fixture.transports.last)
        next.emit(.subscribed); next.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        XCTAssertEqual(store.snapshot?.progress, 2); XCTAssertEqual(trace.status.outstandingCommands, 1)
        probe.release(); await trace.drainForTesting()
        let rows = try traceRows(directory, id: id)
        XCTAssertEqual(rows.compactMap { $0["record_kind"] as? String }, ["bound", "report", "retired"])
        XCTAssertEqual(rows[2]["received_uptime"] as? Double, 103)
        XCTAssertTrue(trace.status.terminalPersisted); XCTAssertEqual(trace.status.recorderStopReason, .retired(.localInvalidation))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
        store.disconnect(); await trace.drainForTesting(); XCTAssertEqual(trace.recordCount, 3)
    }

    func testDevelopmentTraceQueueOverflowPreservesBoundedFIFOAndMonitoring() async throws {
        let directory = try traceDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID(), receipt = traceReceipt(), probe = TraceWriterProbe(blockCall: 1)
        let trace = traceSession(directory, id: id, receipt: receipt, probe: probe)
        defer { probe.release() }
        let off = DeviceStoreFixture(receipt: receipt), on = DeviceStoreFixture(receipt: receipt, jobTrace: trace)
        for fixture in [off, on] { XCTAssertTrue(connect(fixture.store, to: printerA, code: codeA)); fixture.transports[0].emit(.subscribed) }
        await drainCallbacks(); await waitForBlocked(probe)
        for index in 1...80 {
            let data = json("{\"print\":{\"command\":\"push_status\",\"msg\":\(index == 1 ? 0 : 1),\"mc_percent\":\(index),\"task_id\":\"synthetic-task-\(index)\"}}")
            off.transports[0].emit(.message(data)); on.transports[0].emit(.message(data))
        }
        await drainCallbacks(); assertMonitoringEqual(on, off); XCTAssertEqual(on.store.snapshot?.progress, 80)
        let status = trace.status
        XCTAssertEqual(status.stopReason, .queueLimit); XCTAssertFalse(status.accepting)
        XCTAssertEqual(status.outstandingCommands, 64); XCTAssertEqual(status.peakCommands, 64)
        XCTAssertLessThanOrEqual(status.peakBytes, 128 * 1_024); XCTAssertFalse(status.terminalPersisted)
        probe.release(); await trace.drainForTesting()
        let rows = try traceRows(directory, id: id)
        XCTAssertEqual(rows.count, 65); XCTAssertEqual(rows.last?["record_kind"] as? String, "queue_limit")
        let hashes = rows.dropFirst().dropLast().map { ($0["identity_sha256"] as? [String: String])?["task_id"] }
        XCTAssertEqual(hashes, (1...63).map { StudioControllerConfiguration.sha256(Data("synthetic-task-\($0)".utf8)) })
        XCTAssertTrue(trace.status.terminalPersisted); XCTAssertEqual(trace.status.recorderStopReason, .queueLimit)
        XCTAssertEqual(trace.status.outstandingCommands, 0); XCTAssertEqual(trace.status.outstandingBytes, 0)
        XCTAssertLessThanOrEqual(trace.byteCount, 1_048_576); XCTAssertLessThanOrEqual(trace.recordCount, 2_000)
        off.store.disconnect(); on.store.disconnect(); await trace.drainForTesting(); XCTAssertEqual(trace.recordCount, 65)
    }

    func testDevelopmentTraceAsyncInitializationFailureAndClockRollbackStayDiagnosticOnly() async throws {
        for initializationFailure in [true, false] {
            let directory = try traceDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
            let receipt = traceReceipt()
            let trace = StudioPrinterJobTrace.Session(startedAt: receipt.receivedAt, startedUptime: receipt.receivedUptime) {
                if initializationFailure { throw StudioPrinterJobTrace.StartError.unsafeDirectory }
                return try StudioPrinterJobTrace(traceID: UUID(), directory: directory, startedAt: receipt.receivedAt,
                    startedUptime: receipt.receivedUptime, reservesTerminal: true)
            }
            let rollback = StudioDeviceStore.TransportReceipt(receivedAt: receipt.receivedAt.addingTimeInterval(-1), receivedUptime: 99)
            let off = DeviceStoreFixture(receipt: rollback), on = DeviceStoreFixture(receipt: rollback, jobTrace: trace)
            for fixture in [off, on] {
                XCTAssertTrue(connect(fixture.store, to: printerA, code: codeA))
                fixture.transports[0].emit(.subscribed); fixture.transports[0].emit(.message(fullStatus(progress: 6)))
            }
            await drainCallbacks(); await trace.drainForTesting(); assertMonitoringEqual(on, off)
            XCTAssertEqual(on.store.phase, .connected)
            XCTAssertEqual(trace.stopReason, initializationFailure ? .initializationFailed(.unsafeDirectory) : .clockRollback)
            on.store.enteredBackground(); off.store.enteredBackground(); assertMonitoringEqual(on, off)
            on.store.enteredForeground(); off.store.enteredForeground()
            for fixture in [off, on] { fixture.transports.last?.emit(.subscribed); fixture.transports.last?.emit(.message(fullStatus(progress: 7))) }
            await drainCallbacks(); await trace.drainForTesting(); assertMonitoringEqual(on, off)
            XCTAssertEqual(trace.recordCount, initializationFailure ? 0 : 1)
            off.store.disconnect(); on.store.disconnect(); await trace.drainForTesting()
        }
    }

    private func traceDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nonblocking-trace-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }
    private func traceReceipt() -> StudioDeviceStore.TransportReceipt {
        .init(receivedAt: Date(timeIntervalSince1970: 1_700_000_100), receivedUptime: 100)
    }
    private func traceSession(_ directory: URL, id: UUID, receipt: StudioDeviceStore.TransportReceipt,
                              probe: TraceWriterProbe) -> StudioPrinterJobTrace.Session {
        StudioPrinterJobTrace.Session(startedAt: receipt.receivedAt, startedUptime: receipt.receivedUptime) {
            try StudioPrinterJobTrace(traceID: id, directory: directory, startedAt: receipt.receivedAt,
                startedUptime: receipt.receivedUptime, reservesTerminal: true, writer: probe.write)
        }
    }
    private func traceRows(_ directory: URL, id: UUID) throws -> [[String: Any]] {
        let file = directory.appendingPathComponent("job-trace-\(id.uuidString.lowercased()).jsonl")
        return try Data(contentsOf: file).split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
    }
    private func waitForBlocked(_ probe: TraceWriterProbe) async {
        for _ in 0..<2_000 {
            if probe.isBlocked { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Synthetic writer failed to enter the deliberate barrier.")
    }
    private func assertMonitoringEqual(_ on: DeviceStoreFixture, _ off: DeviceStoreFixture, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(on.store.snapshot, off.store.snapshot, file: file, line: line)
        XCTAssertEqual(on.store.phase, off.store.phase, file: file, line: line)
        XCTAssertEqual(on.store.lastStatusDate, off.store.lastStatusDate, file: file, line: line)
        XCTAssertEqual(on.store.latestJobObservation?.report, off.store.latestJobObservation?.report, file: file, line: line)
        XCTAssertEqual(on.store.latestJobObservation?.receipt, off.store.latestJobObservation?.receipt, file: file, line: line)
        XCTAssertEqual(on.store.statusIsFresh, off.store.statusIsFresh, file: file, line: line)
        XCTAssertEqual(on.transports.map(\.fullStatusRequests), off.transports.map(\.fullStatusRequests), file: file, line: line)
    }

    func testJobObservationUsesTransportReceiptAndClearsOnNonJobOrMalformedMessage() async throws {
        let receipt = StudioDeviceStore.TransportReceipt(receivedAt: Date(timeIntervalSince1970: 1_700_000_100), receivedUptime: 100)
        let fixture = DeviceStoreFixture(receipt: receipt), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"mc_percent":1,"gcode_state":"RUNNING","job_id":123,"task_id":"synthetic-task","gcode_file":"stage-synthetic.gcode.3mf","subtask_name":"synthetic-stage"}}"#)))
        fixture.clock.advance(5)
        await drainCallbacks()
        let observation = try XCTUnwrap(store.latestJobObservation)
        XCTAssertEqual(observation.receipt, receipt)
        XCTAssertEqual(store.lastStatusDate, fixture.clock.date)
        XCTAssertLessThan(observation.receipt.receivedAt, try XCTUnwrap(store.lastStatusDate))
        XCTAssertEqual(observation.report[.jobID], "123")
        XCTAssertEqual(observation.report[.gcodeFile], "stage-synthetic.gcode.3mf")
        XCTAssertEqual(observation.report.presentFields, [.jobID, .taskID, .gcodeFile, .jobName, .state])
        XCTAssertEqual(observation.printerSerialSHA256, StudioControllerConfiguration.sha256(Data(printerA.serial.utf8)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"nozzle_temper":25}}"#)))
        await drainCallbacks()
        XCTAssertNil(store.latestJobObservation)
        XCTAssertEqual(store.snapshot?.jobName, "synthetic-stage", "Merged history must not become a current-message job report.")
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"task_id":"next-task"}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.latestJobObservation?.report.presentFields, [.taskID])
        transport.emit(.message(Data("invalid JSON".utf8)))
        await drainCallbacks()
        XCTAssertNil(store.latestJobObservation)
        store.disconnect()
    }

    func testJobObservationRetiresTransportSessionAndRejectsOldCallbacks() async throws {
        let fixture = DeviceStoreFixture(), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let oldTransport = try XCTUnwrap(fixture.transports.first)
        oldTransport.emit(.subscribed)
        oldTransport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"mc_percent":1,"task_id":"old-task"}}"#)))
        await drainCallbacks()
        let old = try XCTUnwrap(store.latestJobObservation)
        store.enteredBackground()
        XCTAssertNil(store.latestJobObservation)
        store.enteredForeground()
        let nextTransport = try XCTUnwrap(fixture.transports.last)
        nextTransport.emit(.subscribed)
        nextTransport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"mc_percent":2,"task_id":"new-task"}}"#)))
        oldTransport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"mc_percent":3,"task_id":"late-old-task"}}"#)))
        await drainCallbacks()
        let next = try XCTUnwrap(store.latestJobObservation)
        XCTAssertNotEqual(next.transportSessionID, old.transportSessionID)
        XCTAssertEqual(next.printerSerialSHA256, old.printerSerialSHA256)
        XCTAssertEqual(next.report[.taskID], "new-task")
        XCTAssertEqual(store.snapshot?.progress, 2)
        store.disconnect()
        XCTAssertNil(store.latestJobObservation)
        oldTransport.emit(.message(fullStatus(progress: 99)))
        await drainCallbacks()
        XCTAssertNil(store.latestJobObservation)
    }

    #if targetEnvironment(simulator)
    func testSavedNoReportCommandEvidencePublishesChangesToObservers() {
        let evidence = StudioSavedNoReportFixtureEvidence()
        var published: [Int] = []
        let observation = evidence.$commandCount.sink { published.append($0) }
        evidence.recordAttempt()
        evidence.recordAttempt()
        XCTAssertEqual(published, [0, 1, 2], "An observer must see attempts even when the real store does not change")
        XCTAssertEqual(evidence.commandCount, 2)
        withExtendedLifetime(observation) {}
    }
    #endif

    func testSavedEndpointWithoutCredentialsOrReportsNeverCreatesTransportOrAuthority() async throws {
        let endpoints = StudioPrinterMemoryEndpoint()
        try endpoints.saveSetup(printerA, reconnect: false)
        var factories = 0
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
            makeTransport: { factories += 1; return DeviceStoreTransport() }, modelHistory: .fixture(session: UUID()))
        XCTAssertEqual(store.endpoint, printerA)
        for _ in 0..<2 {
            store.enteredForeground()
            await drainCallbacks()
            XCTAssertNil(store.snapshot)
            XCTAssertNil(store.currentTaskIdentity)
            XCTAssertFalse(store.canSendControlCommands)
            XCTAssertFalse(store.statusIsFresh)
            XCTAssertEqual(factories, 0)
            store.enteredBackground()
        }
        store.disconnect()
    }

    func testSavedEndpointLoadsWithoutNetworkThenResumesRememberedMonitoringOnForeground() async throws {
        let fixture = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA])
        let store = fixture.store
        XCTAssertEqual(store.endpoint, printerA)
        XCTAssertTrue(store.savedAccessCodeAvailable)
        XCTAssertEqual(store.phase, .disconnected)
        XCTAssertNil(store.snapshot)
        XCTAssertTrue(fixture.transports.isEmpty)
        store.enteredForeground()
        await drainCallbacks()
        XCTAssertEqual(fixture.transports.count, 1)
        XCTAssertEqual(fixture.transports[0].connections.first?.serial, printerA.serial)
        XCTAssertEqual(fixture.transports[0].connections.first?.accessCode, codeA)
        XCTAssertEqual(store.phase, .connecting); XCTAssertFalse(store.statusIsFresh)
        store.enteredForeground(); XCTAssertEqual(fixture.transports.count, 1, "Repeated foreground callbacks cannot overlap connections")
        store.disconnect()
    }

    func testRememberedMonitoringDisconnectPersistsAcrossColdLaunch() async throws {
        let fixture = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA])
        let store = fixture.store; store.enteredForeground()
        fixture.transports[0].emit(.subscribed); await drainCallbacks()
        XCTAssertEqual(fixture.endpoints.reconnectPreferences[printerA.serial], true)
        store.disconnect(); XCTAssertEqual(fixture.endpoints.reconnectPreferences[printerA.serial], false)
        var factories = 0
        let restored = StudioDeviceStore(credentials: fixture.credentials, endpoints: fixture.endpoints,
            makeTransport: { factories += 1; return DeviceStoreTransport() }, modelHistory: fixture.modelHistory)
        restored.enteredForeground(); XCTAssertEqual(factories, 0)
        XCTAssertEqual(restored.phase, .disconnected); XCTAssertTrue(restored.savedAccessCodeAvailable)
    }

    func testMixedCasePrinterKeepsItsVerifiedIdentityThroughLocalConnectionAndSave() async throws {
        let fixture = DeviceStoreFixture(), store = fixture.store
        let target = StudioPrinterEndpoint(name: printerA.name, host: printerA.host, serial: "MixedCaseUnit01")
        XCTAssertTrue(connect(store, to: target, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        XCTAssertEqual(transport.connections.first?.serial, target.serial)
        transport.emit(.subscribed)
        transport.emit(.message(fullStatus(progress: 21)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(try fixture.credentials.savedEndpoint(serial: target.serial), target)
        XCTAssertFalse(store.canHandOffPrinter)
        XCTAssertNil(store.handoffPrinter())
    }

    func testRememberedManualConnectionRetainsRecoveryEndpoint() async throws {
        let fixture = DeviceStoreFixture(), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA, remember: true))
        fixture.transports[0].emit(.subscribed); await drainCallbacks()
        XCTAssertEqual(try fixture.credentials.savedEndpoint(serial: printerA.serial), printerA)
    }

    func testUnrememberedMonitoringDoesNotResumeAfterColdLaunch() async throws {
        let fixture = DeviceStoreFixture(), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA, remember: false))
        fixture.transports[0].emit(.subscribed); await drainCallbacks()
        XCTAssertEqual(fixture.endpoints.reconnectPreferences[printerA.serial], false)
        var factories = 0
        let restored = StudioDeviceStore(credentials: fixture.credentials, endpoints: fixture.endpoints,
            makeTransport: { factories += 1; return DeviceStoreTransport() }, modelHistory: fixture.modelHistory)
        restored.enteredForeground(); XCTAssertEqual(factories, 0); XCTAssertFalse(restored.savedAccessCodeAvailable)
        store.disconnect()
    }

    func testEndpointFileRetainsLegacyDetailsAndBindsReconnectPreferenceToSelectedSerial() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("connection.json")
        try JSONEncoder().encode(printerA).write(to: file)
        let endpoints = StudioPrinterEndpointFile(url: file)
        XCTAssertEqual(try endpoints.read(), printerA)
        XCTAssertNil(try endpoints.automaticReconnectPreference(serial: printerA.serial))
        try endpoints.setAutomaticReconnect(true, serial: printerA.serial)
        let reopened = StudioPrinterEndpointFile(url: file)
        XCTAssertEqual(try reopened.automaticReconnectPreference(serial: printerA.serial), true)
        try reopened.setAutomaticReconnect(false, serial: printerA.serial)
        XCTAssertEqual(try StudioPrinterEndpointFile(url: file).automaticReconnectPreference(serial: printerA.serial), false)
        try reopened.save(printerB)
        XCTAssertEqual(try reopened.read(), printerB)
        XCTAssertNil(try reopened.automaticReconnectPreference(serial: printerB.serial))
        XCTAssertNil(try reopened.automaticReconnectPreference(serial: printerA.serial))
        XCTAssertThrowsError(try reopened.setAutomaticReconnect(true, serial: printerA.serial))
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains(codeA)); XCTAssertFalse(text.contains(codeB))
    }

    func testDisconnectPreferenceWriteFailureStillStopsRecoveryForThisSession() async throws {
        let fixture = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA]), store = fixture.store
        store.enteredForeground(); fixture.transports[0].emit(.subscribed); await drainCallbacks()
        fixture.endpoints.failSave = true
        store.disconnect(); XCTAssertTrue(store.message?.contains("could not be saved") == true)
        store.enteredForeground(); fixture.clock.advance(120); store.checkFreshness()
        XCTAssertEqual(fixture.transports.count, 1); XCTAssertEqual(store.phase, .disconnected)
    }

    func testAcceptedSubscriptionAndUsableFullStatusAreBothRequiredForConnected() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.message(fullStatus(progress: 91)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connecting)
        XCTAssertNil(store.snapshot, "Status received before an accepted SUBACK must be ignored.")
        transport.emit(.authenticating)
        await drainCallbacks()
        XCTAssertEqual(store.phase, .authenticating)
        transport.emit(.subscribed)
        transport.emit(.message(json(#"{"print":{"command":"get_status","msg":0,"gcode_state":"IDLE"}}"#)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"result":"success"}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .awaitingStatus)
        XCTAssertNil(store.lastStatusDate)
        XCTAssertFalse(store.statusIsFresh)
        transport.emit(.message(fullStatus(progress: 12)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(store.snapshot?.progress, 12)
        XCTAssertTrue(store.statusIsFresh)
        store.disconnect()
    }

    func testMissingBaselineAndMalformedReportsRequestRecoveryWithoutInventingState() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":90}}"#)))
        transport.emit(.message(json("{broken")))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .awaitingStatus)
        XCTAssertNil(store.snapshot)
        XCTAssertNil(store.lastStatusDate)
        XCTAssertEqual(transport.fullStatusRequests, 2)
        XCTAssertNotNil(store.message)
        transport.emit(.message(fullStatus(progress: 21)))
        await drainCallbacks()
        let acceptedDate = store.lastStatusDate
        fixture.clock.advance(10)
        transport.emit(.message(json("{")))
        await drainCallbacks()
        XCTAssertEqual(store.snapshot?.progress, 21, "Malformed data cannot poison the last accepted report.")
        XCTAssertEqual(store.lastStatusDate, acceptedDate)
        XCTAssertEqual(transport.fullStatusRequests, 3)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":22}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(store.snapshot?.progress, 22)
        XCTAssertNil(store.message)
        store.disconnect()
    }

    func testVersionRepliesAndHeartbeatTrafficCannotRefreshStatusAge() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(fullStatus(progress: 5)))
        await drainCallbacks()
        let statusDate = store.lastStatusDate
        fixture.clock.advance(20)
        transport.emit(.message(json(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.02.00.00"}]}}"#)))
        transport.emit(.message(json(#"{"system":{"command":"heartbeat"}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.snapshot?.firmware, "01.02.00.00")
        XCTAssertEqual(store.lastStatusDate, statusDate)
        fixture.clock.advance(10)
        store.checkFreshness()
        XCTAssertEqual(store.phase, .connected)
        // MQTT PINGRESP itself has no store event. Transport liveness alone must
        // not extend status freshness, even when authentication remains valid.
        fixture.clock.advance(1)
        store.checkFreshness()
        XCTAssertEqual(store.phase, .stale)
        XCTAssertFalse(store.statusIsFresh)
        XCTAssertEqual(store.snapshot?.progress, 5)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":6}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertNotEqual(store.lastStatusDate, statusDate)
        store.disconnect()
    }

    func testEmptyAndAcknowledgementDeltasCannotReviveStaleStatus() async throws {
        let fixture = DeviceStoreFixture(), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(fullStatus(progress: 5)))
        await drainCallbacks()
        let statusDate = store.lastStatusDate
        let baseline = store.snapshot
        fixture.clock.advance(20)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.snapshot, baseline)
        XCTAssertEqual(store.lastStatusDate, statusDate)
        XCTAssertTrue(store.statusIsFresh)
        fixture.clock.advance(10)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"result":"success"}}"#)))
        await drainCallbacks()
        store.checkFreshness()
        XCTAssertEqual(store.lastStatusDate, statusDate)
        XCTAssertEqual(store.phase, .connected, "The established policy still allows exactly 30 seconds.")
        fixture.clock.advance(1)
        store.checkFreshness()
        XCTAssertEqual(store.phase, .stale)
        for payload in [
            #"{"print":{"command":"push_status","msg":1}}"#,
            #"{"print":{"command":"push_status","msg":1,"result":"success"}}"#
        ] {
            transport.emit(.message(json(payload)))
            await drainCallbacks()
            XCTAssertEqual(store.snapshot, baseline)
            XCTAssertEqual(store.lastStatusDate, statusDate)
            XCTAssertEqual(store.phase, .stale)
            XCTAssertFalse(store.statusIsFresh)
        }
        XCTAssertEqual(transport.fullStatusRequests, 0, "Accepted acknowledgements do not become malformed-message recovery.")
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"bed_temper":56}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.snapshot?.bedTemperature, 56)
        XCTAssertEqual(store.snapshot?.progress, 5)
        XCTAssertEqual(store.lastStatusDate, fixture.clock.date)
        XCTAssertTrue(store.statusIsFresh, "A real usable delta still restores current monitoring.")
        store.disconnect()
    }

    func testReplacingEndpointRejectsQueuedAndLateOldSessionCallbacks() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let oldTransport = try XCTUnwrap(fixture.transports.first)
        oldTransport.emit(.subscribed)
        oldTransport.emit(.message(fullStatus(progress: 10, model: "O1C")))
        await drainCallbacks()
        oldTransport.emit(.message(fullStatus(progress: 99)))
        oldTransport.emit(.failed("old session failure"))
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        let current = try XCTUnwrap(fixture.transports.last)
        await drainCallbacks()
        XCTAssertEqual(store.endpoint, printerB)
        XCTAssertEqual(store.phase, .connecting)
        XCTAssertNil(store.snapshot)
        XCTAssertNil(store.message)
        current.emit(.subscribed)
        current.emit(.message(fullStatus(progress: 2, model: "O1C2")))
        await drainCallbacks()
        oldTransport.emit(.subscribed)
        oldTransport.emit(.message(fullStatus(progress: 100, model: "O1C")))
        oldTransport.emit(.disconnected)
        await drainCallbacks()
        XCTAssertEqual(store.endpoint, printerB)
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(store.snapshot?.printerModel, "O1C2")
        XCTAssertEqual(store.snapshot?.progress, 2)
        XCTAssertEqual(fixture.endpoints.saved, printerB)
        XCTAssertNil(store.message)
        store.disconnect()
    }

    func testSubscriptionAndFullReportCallbackBurstRetainsFIFO() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        // No actor yield between these callbacks: SUBACK acceptance must reach
        // the store before the report queued immediately behind it.
        transport.emit(.connecting)
        transport.emit(.authenticating)
        transport.emit(.subscribed)
        transport.emit(.message(fullStatus(progress: 17)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":18}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(store.snapshot?.progress, 18)
        XCTAssertEqual(transport.fullStatusRequests, 0)
        store.disconnect()
    }

    func testSuspendResumeKeepsIntendedEndpointButRequiresANewFullBaseline() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        let first = try XCTUnwrap(fixture.transports.first)
        first.emit(.subscribed)
        first.emit(.message(fullStatus(progress: 40)))
        await drainCallbacks()
        store.enteredBackground()
        XCTAssertEqual(store.phase, .suspended)
        XCTAssertEqual(store.endpoint, printerB)
        XCTAssertEqual(first.disconnects, 1)
        first.emit(.message(fullStatus(progress: 99)))
        store.enteredForeground()
        let resumed = try XCTUnwrap(fixture.transports.last)
        XCTAssertEqual(fixture.transports.count, 2)
        XCTAssertEqual(resumed.connections.first?.host, printerB.host)
        XCTAssertEqual(resumed.connections.first?.serial, printerB.serial)
        XCTAssertEqual(resumed.connections.first?.accessCode, codeB)
        resumed.emit(.subscribed)
        resumed.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":41}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .awaitingStatus)
        XCTAssertNil(store.snapshot)
        XCTAssertNil(store.lastStatusDate)
        XCTAssertEqual(resumed.fullStatusRequests, 1)
        resumed.emit(.message(fullStatus(progress: 42)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(store.snapshot?.progress, 42)
        store.disconnect()
    }

    // Same assertion on the baseline projection and the candidate projection.
    func testResumeRetainsDisplayWithoutGrantingCurrentAuthority() async throws {
        let fixture = DeviceStoreFixture(), store = fixture.store
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        let old = try XCTUnwrap(fixture.transports.first)
        old.emit(.subscribed); old.emit(.message(fullStatus(progress: 40)))
        await drainCallbacks()
        let originalDate = try XCTUnwrap(store.lastStatusDate)
        store.enteredBackground(); store.enteredForeground()
        let resumed = try XCTUnwrap(fixture.transports.last)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(store.displaySnapshot?.progress, 40, "Keep the last report for presentation")
        XCTAssertEqual(store.displayLastReportDate, originalDate)
        XCTAssertFalse(store.canSendControlCommands)
        XCTAssertFalse(store.canSendLocalPrinterCommands)
        XCTAssertNil(store.localPrinterStatusForDisplay)
        XCTAssertNil(store.currentTaskIdentity)
        XCTAssertNil(store.cameraAccess())
        resumed.emit(.subscribed)
        resumed.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":41}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .awaitingStatus)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(store.displaySnapshot?.progress, 40)
        XCTAssertEqual(store.displayLastReportDate, originalDate)
        XCTAssertFalse(store.canSendControlCommands)
        XCTAssertNil(store.localPrinterStatusForDisplay)
        XCTAssertNil(store.currentTaskIdentity)
        do {
            _ = try await store.sendControlCommand(["command": "pause"])
            XCTFail("Last-known display must not authorize a command")
        } catch { }
        XCTAssertTrue(resumed.commands.isEmpty)
        old.emit(.message(fullStatus(progress: 99)))
        await drainCallbacks()
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(store.displaySnapshot?.progress, 40)
        resumed.emit(.message(fullStatus(progress: 42))); await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(store.snapshot?.progress, 42)
        XCTAssertEqual(store.displaySnapshot?.progress, 42)
        XCTAssertTrue(store.canSendControlCommands)
        store.enteredBackground(); store.enteredForeground()
        XCTAssertEqual(store.displaySnapshot?.progress, 42)
        let retainedDate = try XCTUnwrap(store.displayLastReportDate)
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        let retry = try XCTUnwrap(fixture.transports.last)
        XCTAssertEqual(store.displaySnapshot?.progress, 42)
        XCTAssertEqual(store.displayLastReportDate, retainedDate)
        XCTAssertNil(store.snapshot)
        XCTAssertFalse(store.canSendControlCommands)
        XCTAssertNil(store.currentTaskIdentity)
        XCTAssertTrue(retry.commands.isEmpty)
        retry.emit(.subscribed)
        retry.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":43}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .awaitingStatus)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(store.displaySnapshot?.progress, 42)
        XCTAssertFalse(store.canSendControlCommands)
        XCTAssertTrue(retry.commands.isEmpty)
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        XCTAssertNil(store.displaySnapshot, "A different printer must never inherit the old display")
        XCTAssertNil(store.snapshot)
        XCTAssertFalse(store.canSendControlCommands)
        store.disconnect()
    }

    func testPersistenceFailuresAfterAuthenticationKeepLiveSessionAndWarning() async throws {
        for failure in [DeviceStoreFixture.PersistenceFailure.credentials, .endpoint] {
            let fixture = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA])
            let store = fixture.store
            fixture.credentials.failSave = failure == .credentials
            fixture.endpoints.failSave = failure == .endpoint
            XCTAssertTrue(connect(store, to: printerB, code: codeB))
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed)
            transport.emit(.message(fullStatus(progress: 7)))
            await drainCallbacks()
            XCTAssertEqual(store.phase, .connected, "Storage failure must not close an authenticated live session.")
            XCTAssertEqual(store.snapshot?.progress, 7)
            XCTAssertEqual(transport.disconnects, 0)
            let warning = try XCTUnwrap(store.message)
            XCTAssertTrue(warning.contains("wasn't saved"))
            XCTAssertEqual(fixture.endpoints.saved, printerA)
            XCTAssertEqual(fixture.credentials.codes[printerA.serial], codeA)
            transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":8}}"#)))
            await drainCallbacks()
            XCTAssertEqual(store.snapshot?.progress, 8)
            XCTAssertEqual(store.message, warning, "Later telemetry must not hide a persistence failure.")
            store.disconnect()
        }
    }

    func testFailedReplacementThenForgetPreservesPreviouslySavedPrinterAndItsCode() async throws {
        let fixture = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA])
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.failed("Synthetic rejected access code"))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .failed)
        XCTAssertEqual(store.endpoint, printerB)
        store.forget()
        XCTAssertEqual(store.phase, .disconnected)
        XCTAssertEqual(store.endpoint, printerA)
        XCTAssertEqual(fixture.endpoints.saved, printerA)
        XCTAssertEqual(fixture.credentials.codes[printerA.serial], codeA)
        XCTAssertFalse(fixture.credentials.removed.contains(printerA.serial))
        XCTAssertEqual(fixture.endpoints.removes, 0)
        XCTAssertTrue(store.savedAccessCodeAvailable)
    }

    func testAcceptedReplacementCleansPreviousCodeOnlyAfterNewEndpointPersists() async throws {
        let fixture = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA, "UNRELATED": "synthetic-other"])
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        XCTAssertEqual(fixture.endpoints.saved, printerA)
        XCTAssertEqual(fixture.credentials.codes[printerA.serial], codeA)
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        await drainCallbacks()
        XCTAssertEqual(store.phase, .awaitingStatus, "Accepted authentication still needs status before Connected.")
        XCTAssertEqual(fixture.endpoints.saved, printerB)
        XCTAssertEqual(fixture.credentials.codes[printerB.serial], codeB)
        XCTAssertNil(fixture.credentials.codes[printerA.serial])
        XCTAssertEqual(fixture.credentials.codes["UNRELATED"], "synthetic-other")
        let savedB = try XCTUnwrap(fixture.journal.events.firstIndex(of: "endpoint.save:\(printerB.serial)"))
        let removedA = try XCTUnwrap(fixture.journal.events.firstIndex(of: "credential.remove:\(printerA.serial)"))
        XCTAssertLessThan(savedB, removedA, "Losing the old saved endpoint must not precede persistence of its replacement.")
        store.disconnect()
    }

    func testRememberFalseRemovesOnlySelectedStoredCodeAndRetainsActiveSessionAcrossResume() async throws {
        let fixture = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA, printerB.serial: codeB])
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: "", remember: false))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(fullStatus(progress: 23)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertNil(fixture.credentials.codes[printerA.serial])
        XCTAssertEqual(fixture.credentials.codes[printerB.serial], codeB)
        XCTAssertFalse(store.savedAccessCodeAvailable)
        XCTAssertEqual(transport.disconnects, 0)
        store.enteredBackground()
        store.enteredForeground()
        let resumed = try XCTUnwrap(fixture.transports.last)
        XCTAssertEqual(resumed.connections.first?.accessCode, codeA, "Session-only code remains available to resume the intended connection.")
        resumed.emit(.subscribed)
        resumed.emit(.message(fullStatus(progress: 24)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(fixture.credentials.codes[printerB.serial], codeB)
        XCTAssertTrue(fixture.credentials.removed.allSatisfy { $0 == printerA.serial })
        store.disconnect()
    }

    func testInitialFullStatusDeadlineRecoversDespiteMetadataTrafficAndRejectsRetiredReports() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        await drainCallbacks()
        fixture.clock.advance(30)
        store.checkFreshness()
        XCTAssertEqual(store.phase, .awaitingStatus)
        transport.emit(.message(json(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"1.0"}]}}"#)))
        await drainCallbacks()
        fixture.clock.advance(1)
        store.checkFreshness()
        XCTAssertEqual(store.phase, .reconnecting)
        XCTAssertTrue(store.hasSession)
        XCTAssertNil(store.lastStatusDate)
        XCTAssertEqual(transport.disconnects, 1)
        XCTAssertTrue(try XCTUnwrap(store.message).contains("no current status arrived"))
        transport.emit(.message(fullStatus(progress: 50)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .reconnecting)
        XCTAssertNil(store.snapshot)
        fixture.clock.advance(2); store.checkFreshness()
        XCTAssertEqual(fixture.transports.count, 2); XCTAssertEqual(store.phase, .connecting)
        store.disconnect()
    }

    func testPersistedMetadataEncodingContainsNoCredentialFieldOrValue() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        await drainCallbacks()
        let endpoint = try XCTUnwrap(fixture.endpoints.saved)
        let encoded = try JSONEncoder().encode(endpoint)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: String])
        XCTAssertEqual(Set(object.keys), Set(["name", "host", "serial"]))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(codeA))
        XCTAssertFalse(object.keys.contains { $0.lowercased().contains("password") || $0.lowercased().contains("code") })
        XCTAssertEqual(try JSONDecoder().decode(StudioPrinterEndpoint.self, from: encoded), printerA)
        store.disconnect()
    }

    func testInterruptionRecoversEstablishedMonitoringButRequiresNewFullBaseline() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA, remember: false))
        let original = try XCTUnwrap(fixture.transports.last)
        original.emit(.subscribed); original.emit(.message(fullStatus(progress: 31)))
        await drainCallbacks()
        let lastDate = store.lastStatusDate
        original.emit(.interrupted("Synthetic network interruption"))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .reconnecting)
        XCTAssertEqual(store.snapshot?.progress, 31)
        XCTAssertEqual(store.lastStatusDate, lastDate)
        XCTAssertFalse(store.statusIsFresh)
        fixture.clock.advance(1); store.checkFreshness()
        XCTAssertEqual(fixture.transports.count, 1)
        fixture.clock.advance(1); store.checkFreshness()
        XCTAssertEqual(fixture.transports.count, 2)
        let resumed = try XCTUnwrap(fixture.transports.last)
        XCTAssertEqual(resumed.connections.first?.accessCode, codeA)
        original.emit(.message(fullStatus(progress: 99)))
        resumed.emit(.subscribed)
        resumed.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":32}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .awaitingStatus)
        XCTAssertEqual(store.snapshot?.progress, 31, "Old values remain visibly stale until a full report.")
        XCTAssertEqual(store.lastStatusDate, lastDate)
        XCTAssertEqual(resumed.fullStatusRequests, 1)
        resumed.emit(.message(fullStatus(progress: 33)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(store.snapshot?.progress, 33)
        XCTAssertNotEqual(store.lastStatusDate, lastDate)
        XCTAssertNil(fixture.credentials.codes[printerA.serial], "Recovery must preserve Remember=false.")
        store.disconnect()
    }

    func testInitialNetworkInterruptionRecoversButExplicitRejectionDoesNotRetry() async throws {
        let initial = DeviceStoreFixture()
        XCTAssertTrue(connect(initial.store, to: printerA, code: codeA))
        initial.transports.last?.emit(.interrupted("Synthetic unreachable endpoint"))
        await drainCallbacks()
        XCTAssertEqual(initial.store.phase, .reconnecting)
        initial.clock.advance(2); initial.store.checkFreshness()
        XCTAssertEqual(initial.store.phase, .connecting)
        XCTAssertEqual(initial.transports.count, 2); initial.store.disconnect()

        let established = DeviceStoreFixture()
        XCTAssertTrue(connect(established.store, to: printerA, code: codeA))
        established.transports.last?.emit(.subscribed)
        established.transports.last?.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks()
        established.transports.last?.emit(.failed("Synthetic authentication or trust rejection"))
        await drainCallbacks()
        established.clock.advance(100); established.store.checkFreshness()
        XCTAssertEqual(established.store.phase, .failed)
        XCTAssertEqual(established.transports.count, 1)
        established.store.enteredBackground(); established.store.enteredForeground()
        XCTAssertEqual(established.transports.count, 1)
    }

    func testRecoveryCapsRetryRateThroughLongOutagesAndBriefConnections() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        fixture.transports.last?.emit(.subscribed)
        fixture.transports.last?.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks()
        for (index, delay) in [2.0, 5.0, 10.0, 30.0, 30.0, 30.0].enumerated() {
            fixture.transports.last?.emit(.interrupted("Synthetic loss"))
            await drainCallbacks()
            XCTAssertEqual(store.phase, .reconnecting)
            fixture.clock.advance(delay - 0.1); store.checkFreshness()
            XCTAssertEqual(fixture.transports.count, index + 1)
            fixture.clock.advance(0.2); store.checkFreshness()
            XCTAssertEqual(fixture.transports.count, index + 2)
            fixture.transports.last?.emit(.subscribed)
            fixture.transports.last?.emit(.message(fullStatus(progress: index + 2)))
            await drainCallbacks()
        }
        fixture.transports.last?.emit(.interrupted("Synthetic ongoing loss"))
        await drainCallbacks()
        fixture.clock.advance(29); store.checkFreshness(); XCTAssertEqual(fixture.transports.count, 7)
        fixture.clock.advance(1); store.checkFreshness(); XCTAssertEqual(fixture.transports.count, 8)
        XCTAssertEqual(store.phase, .connecting); XCTAssertTrue(store.hasSession)
        store.disconnect()
    }

    func testDisconnectAndBackgroundCancelPendingRecovery() async throws {
        for disconnect in [true, false] {
            let fixture = DeviceStoreFixture()
            let store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let original = try XCTUnwrap(fixture.transports.last)
            original.emit(.subscribed); original.emit(.message(fullStatus(progress: 7)))
            await drainCallbacks()
            original.emit(.interrupted("Synthetic loss"))
            await drainCallbacks()
            if disconnect { store.disconnect() } else { store.enteredBackground() }
            fixture.clock.advance(100); store.checkFreshness()
            XCTAssertEqual(fixture.transports.count, 1)
            original.emit(.message(fullStatus(progress: 88)))
            await drainCallbacks()
            XCTAssertEqual(store.phase, disconnect ? .disconnected : .suspended)
            store.enteredForeground()
            XCTAssertEqual(fixture.transports.count, disconnect ? 1 : 2)
            store.disconnect()
        }
    }

    func testSelectingAnotherPrinterCancelsPendingOldRecovery() async throws {
        let fixture = DeviceStoreFixture()
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let original = try XCTUnwrap(fixture.transports.last)
        original.emit(.subscribed); original.emit(.message(fullStatus(progress: 9)))
        await drainCallbacks()
        original.emit(.interrupted("Synthetic loss")); await drainCallbacks()
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        fixture.clock.advance(20); store.checkFreshness()
        original.emit(.interrupted("Late synthetic loss")); await drainCallbacks()
        XCTAssertEqual(fixture.transports.count, 2)
        XCTAssertEqual(store.endpoint, printerB)
        XCTAssertEqual(store.phase, .connecting)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(fixture.transports.last?.connections.first?.accessCode, codeB)
        store.disconnect()
    }

    // Proposed P06 Store integration qualification. These tests are staging
    // source only until the lead coordinates a coherent native compiler cohort.
    func testH2CInventoryUsesOriginalCallbackReceiptAndExactSubscribedBinding() async throws {
        let received = h2cReceipt(100)
        let fixture = DeviceStoreFixture(receipt: received), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.message(h2cFull())) // Before SUBACK: no accepted parse.
        await drainCallbacks(); XCTAssertNil(store.observedH2CInventory)
        transport.emit(.subscribed); transport.emit(.message(h2cFull()))
        fixture.clock.advance(20)
        await drainCallbacks()
        let inventory = try XCTUnwrap(store.observedH2CInventory)
        let binding = try XCTUnwrap(inventory.binding)
        XCTAssertEqual(binding.deviceKey, StudioControllerConfiguration.sha256(Data(printerA.serial.utf8)))
        XCTAssertEqual(binding.transportSessionID, store.latestJobObservation?.transportSessionID)
        XCTAssertGreaterThan(binding.selectionGeneration, 0); XCTAssertGreaterThan(binding.connectionGeneration, 0)
        XCTAssertEqual(inventory.ams.receipt?.receivedAt, received.receivedAt)
        XCTAssertEqual(inventory.nozzles.receipt?.receivedUptime, received.receivedUptime)
        XCTAssertEqual(store.lastStatusDate, fixture.clock.date)
        XCTAssertNotEqual(inventory.ams.receipt?.receivedAt, store.lastStatusDate)
        transport.emit(.message(h2cVersion())); await drainCallbacks()
        let projection = try h2cProject(store, at: 120)
        XCTAssertEqual(projection.inventoryObservedAt, received.receivedAt)
        XCTAssertFalse(projection.readyToPrint); XCTAssertFalse(projection.transportAuthorized)
        XCTAssertEqual(transport.fullStatusRequests, 0)
        store.disconnect()
    }

    func testH2CUnrelatedNonJobVersionAndAckCannotRenewInventoryDates() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(h2cFull())); transport.emit(.message(h2cVersion()))
        await drainCallbacks()
        let original = try XCTUnwrap(store.observedH2CInventory)
        receipts.set(h2cReceipt(120)); fixture.clock.advance(20)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":20}}"#)))
        await drainCallbacks()
        XCTAssertNil(store.latestJobObservation)
        receipts.set(h2cReceipt(129)); fixture.clock.advance(9)
        transport.emit(.message(h2cVersion()))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1}}"#)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"result":"success"}}"#)))
        await drainCallbacks()
        let retained = try XCTUnwrap(store.observedH2CInventory)
        XCTAssertEqual(retained.inventoryGeneration, original.inventoryGeneration)
        XCTAssertEqual(retained.ams.receipt, original.ams.receipt)
        XCTAssertEqual(retained.nozzles.receipt, original.nozzles.receipt)
        XCTAssertEqual(retained.extruders.receipt, original.extruders.receipt)
        XCTAssertEqual(retained.rackSupported.receipt, original.rackSupported.receipt)
        XCTAssertEqual(retained.firmware.receipt?.receivedUptime, 129)
        XCTAssertNoThrow(try h2cProject(store, at: 130))
        XCTAssertThrowsError(try h2cProject(store, at: 131)) { XCTAssertEqual($0 as? StudioH2CMappingError, .staleTelemetry) }
        XCTAssertEqual(transport.fullStatusRequests, 0)
        store.disconnect()
    }

    func testH2CRollbackClearsMappingEvidenceButPreservesDisplayJobAndRecoveryCounts() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(h2cFull())); transport.emit(.message(h2cVersion()))
        await drainCallbacks()
        let reviewed = try h2cContext(XCTUnwrap(store.observedH2CInventory))
        receipts.set(h2cReceipt(120))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":20}}"#)))
        await drainCallbacks()
        receipts.set(h2cReceipt(119)); transport.emit(.message(h2cFull(progress: 45)))
        await drainCallbacks()
        let cleared = try XCTUnwrap(store.observedH2CInventory)
        XCTAssertEqual(cleared.ams.evidence, .missing); XCTAssertNil(cleared.ams.receipt)
        XCTAssertGreaterThan(cleared.inventoryGeneration, reviewed.inventoryGeneration)
        XCTAssertEqual(store.snapshot?.progress, 45)
        XCTAssertEqual(store.latestJobObservation?.receipt, h2cReceipt(119))
        XCTAssertEqual(store.latestJobObservation?.report[.taskID], "OFFLINE_FIXTURE_ONLY")
        XCTAssertEqual(store.phase, .connected); XCTAssertEqual(transport.fullStatusRequests, 0)
        // Clearing evidence must not clear the receipt watermark.
        receipts.set(h2cReceipt(119.5)); transport.emit(.message(h2cFull(progress: 46)))
        await drainCallbacks(); XCTAssertEqual(store.observedH2CInventory?.ams.evidence, .missing)
        XCTAssertEqual(store.snapshot?.progress, 46); XCTAssertEqual(transport.fullStatusRequests, 0)
        receipts.set(h2cReceipt(121))
        transport.emit(.message(h2cFull(progress: 47))); transport.emit(.message(h2cVersion()))
        await drainCallbacks()
        let restored = try XCTUnwrap(store.observedH2CInventory)
        XCTAssertNoThrow(try h2cProject(store, at: 121))
        XCTAssertThrowsError(try restored.project(selections: [.init(materialIndex: 0, amsID: 0, trayID: 3)],
            reviewed: reviewed, current: h2cContext(restored), now: .init(receivedAt: h2cReceipt(121).receivedAt, receivedUptime: 121))) {
            XCTAssertEqual($0 as? StudioH2CMappingError, .reviewChanged)
        }
        for invalid in [StudioDeviceStore.TransportReceipt(receivedAt: h2cReceipt(120).receivedAt, receivedUptime: 122),
                        .init(receivedAt: h2cReceipt(122).receivedAt, receivedUptime: 120),
                        .init(receivedAt: Date(timeIntervalSince1970: .infinity), receivedUptime: 122),
                        .init(receivedAt: h2cReceipt(122).receivedAt, receivedUptime: .infinity)] {
            receipts.set(invalid); transport.emit(.message(h2cFull(progress: 48))); await drainCallbacks()
            XCTAssertEqual(store.observedH2CInventory?.ams.evidence, .missing)
            XCTAssertEqual(store.snapshot?.progress, 48); XCTAssertEqual(transport.fullStatusRequests, 0)
        }
        receipts.set(h2cReceipt(122))
        transport.emit(.message(h2cFull(progress: 49))); transport.emit(.message(h2cVersion()))
        await drainCallbacks(); XCTAssertNoThrow(try h2cProject(store, at: 122))
        store.disconnect()
    }

    func testH2CMalformedMessageInvalidatesWithoutAddingRecoveryOrTraceEvents() async throws {
        let receipt = h2cReceipt(100), directory = try traceDirectory(), id = UUID(), probe = TraceWriterProbe()
        defer { try? FileManager.default.removeItem(at: directory) }
        let trace = traceSession(directory, id: id, receipt: receipt, probe: probe)
        let fixture = DeviceStoreFixture(receipt: receipt, jobTrace: trace), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(h2cFull())); transport.emit(.message(h2cVersion()))
        await drainCallbacks(); await trace.drainForTesting()
        let before = trace.recordCount, snapshot = store.snapshot, date = store.lastStatusDate
        let requests = transport.fullStatusRequests
        transport.emit(.message(Data("malformed fixture only".utf8)))
        await drainCallbacks(); await trace.drainForTesting()
        XCTAssertEqual(store.observedH2CInventory?.ams.evidence, .missing)
        XCTAssertEqual(store.observedH2CInventory?.firmware.evidence, .missing)
        XCTAssertEqual(store.snapshot, snapshot); XCTAssertEqual(store.lastStatusDate, date)
        XCTAssertNil(store.latestJobObservation)
        XCTAssertEqual(transport.fullStatusRequests, requests + 1, "Keep the existing parser recovery request; add none from mapping.")
        XCTAssertEqual(trace.recordCount, before + 1, "Keep the existing malformed marker; add none from mapping.")
        store.disconnect(); await trace.drainForTesting()
    }

    private func h2cAlertReport(hardware: Bool = false, mixedNotices: Bool = false) throws -> Data {
        var raw: [String: Any] = [:]
        if hardware {
            let source = try XCTUnwrap(JSONSerialization.jsonObject(with: json(StudioDeviceUIFixture.sync)) as? [String: Any])
            raw = try XCTUnwrap(source["print"] as? [String: Any])
            raw.removeValue(forKey: "printer_type")
            raw["fun"] = "1000000000000000"
        }
        var notices = [["attr": 0x0500_0600, "code": 0x0002_0005], ["attr": 0x0500_0600, "code": 0x0002_0006]]
        if mixedNotices {
            notices += [["attr": 0x0700_F400, "code": 0x0002_0001], ["attr": 0x0500_0600, "code": 0x0002_FFFF]]
        }
        raw["command"] = "push_status"; raw["msg"] = 0; raw["gcode_state"] = "FAILED"
        raw["print_error"] = 0x0300_400C; raw["hms"] = notices
        return try JSONSerialization.data(withJSONObject: ["print": raw])
    }

    func testH2CAlertUsesFreshSameSessionModelForBothLayoutsAndRoutesOnlyForDisplay() async throws {
        for away in [false, true] {
            let receipts = H2CReceiptSource(h2cReceipt(100))
            let fixture = DeviceStoreFixture(receiptClock: { receipts.read() })
            fixture.usesRemoteAccess = away
            let store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 10)))
            await drainCallbacks(); await waitForPositiveFixtureHistory(store)
            XCTAssertEqual(store.connectionUsesRemoteAccess, away)
            XCTAssertTrue(store.alertDictionary.actionsLoaded)

            let report = try h2cAlertReport()
            transport.emit(.message(report)); await drainCallbacks()
            XCTAssertNil(store.snapshot?.printerModel)
            XCTAssertNil(store.projectPrinterModel)
            XCTAssertTrue(store.visiblePrinterNotices.isEmpty)
            XCTAssertEqual(StudioPhonePrinterIssue.message(device: store, noticeCount: 0), "Print cancelled")
            XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: store.visiblePrinterNotices.count,
                printError: store.snapshot?.printError, dictionary: store.alertDictionary, isCurrent: store.statusIsFresh), 1)
            for code in [0x0300_400C, 0x0300_800A, 0x07FF_8012] {
                let error = try XCTUnwrap(StudioPrinterErrorPresentation(printError: code, dictionary: store.alertDictionary))
                XCTAssertFalse(error.canRespond)
                XCTAssertTrue(error.actions.isEmpty)
            }
            XCTAssertNil(store.currentPhoneAlert)
            XCTAssertTrue(store.phoneAlertResponses.isEmpty)

            transport.emit(.message(try h2cAlertReport(mixedNotices: true))); await drainCallbacks()
            let shown = store.visiblePrinterNotices
            XCTAssertEqual(shown.map(\.longCode), ["0700F40000020001", "050006000002FFFF"])
            XCTAssertEqual(shown.last?.lookup, .unknown)
            XCTAssertEqual(StudioDeviceView.assistantBadge(shown: shown.map(\.longCode), seen: []), 2)
            XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: shown.count, printError: store.snapshot?.printError,
                dictionary: store.alertDictionary, isCurrent: store.statusIsFresh), 2)

            fixture.clock.advance(31); receipts.set(h2cReceipt(131))
            transport.emit(.message(report)); await drainCallbacks()
            XCTAssertTrue(store.statusIsFresh)
            XCTAssertFalse(store.alertDictionary.isLoaded, "New status cannot renew an omitted model")
            XCTAssertEqual(store.visiblePrinterNotices.count, 2)
            XCTAssertTrue(transport.commands.isEmpty)
            store.disconnect()
        }
    }

    func testH2CAlertProductRequiresCorroboratingHardwareAndRejectsConflictingEvidence() async throws {
        for away in [false, true] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100))
            fixture.usesRemoteAccess = away
            let store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed)
            transport.emit(.message(json(#"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab H2C"}]}}"#)))
            transport.emit(.message(try h2cAlertReport()))
            await drainCallbacks(); await waitForPositiveFixtureHistory(store)
            XCTAssertEqual(store.visiblePrinterNotices.count, 2, "Serial and product name alone are insufficient")
            XCTAssertFalse(store.alertDictionary.isLoaded)
            transport.emit(.message(try h2cAlertReport(hardware: true))); await drainCallbacks()
            XCTAssertNil(store.snapshot?.printerModel)
            XCTAssertTrue(store.visiblePrinterNotices.isEmpty)
            XCTAssertEqual(StudioPhonePrinterIssue.message(device: store, noticeCount: 0), "Print cancelled")
            XCTAssertFalse(store.alertDictionary.actionsLoaded)
            transport.emit(.message(json(#"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab A1"}]}}"#)))
            await drainCallbacks()
            XCTAssertFalse(store.alertDictionary.isLoaded)
            XCTAssertEqual(store.visiblePrinterNotices.count, 2)
            XCTAssertTrue(transport.commands.isEmpty)
            store.disconnect()
        }
    }

    func testH2CAlertNeverReusesRetiredIdentityAfterReconnectOrPrinterChange() async throws {
        for away in [false, true] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100))
            fixture.usesRemoteAccess = away
            let store = fixture.store
            let report = try h2cAlertReport()
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            var last = try XCTUnwrap(fixture.transports.last)
            last.emit(.subscribed); last.emit(.message(fullStatus(progress: 10))); await drainCallbacks()
            await waitForPositiveFixtureHistory(store)
            for endpoint in [printerA, printerB] {
                XCTAssertTrue(store.alertDictionary.isLoaded)
                store.disconnect()
                XCTAssertFalse(store.alertDictionary.isLoaded)
                XCTAssertTrue(connect(store, to: endpoint, code: endpoint == printerA ? codeA : codeB))
                let current = try XCTUnwrap(fixture.transports.last)
                current.emit(.subscribed); current.emit(.message(report))
                last.emit(.message(fullStatus(progress: 96))); await drainCallbacks()
                XCTAssertFalse(store.alertDictionary.isLoaded)
                XCTAssertEqual(store.visiblePrinterNotices.count, 2)
                XCTAssertTrue(try XCTUnwrap(StudioPhonePrinterIssue.message(device: store, noticeCount: 2)).contains("Check its screen"))
                current.emit(.message(fullStatus(progress: 20))); await drainCallbacks()
                last = current
            }
            XCTAssertTrue(fixture.transports.allSatisfy { $0.commands.isEmpty })
            store.disconnect()
        }
    }

    func testH2CTransportRetirementAndSelectionChangesRejectLateCallbacks() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let old = try XCTUnwrap(fixture.transports.first)
        old.emit(.subscribed); old.emit(.message(h2cFull())); old.emit(.message(h2cVersion()))
        await drainCallbacks()
        let prior = try XCTUnwrap(store.observedH2CInventory?.binding)
        store.enteredBackground(); XCTAssertNil(store.observedH2CInventory)
        store.enteredForeground(); XCTAssertNil(store.observedH2CInventory)
        let resumed = try XCTUnwrap(fixture.transports.last)
        resumed.emit(.subscribed); resumed.emit(.message(h2cFull(progress: 2))); resumed.emit(.message(h2cVersion()))
        old.emit(.message(h2cFull(progress: 99)))
        await drainCallbacks()
        let next = try XCTUnwrap(store.observedH2CInventory?.binding)
        XCTAssertNotEqual(next.transportSessionID, prior.transportSessionID)
        XCTAssertEqual(next.selectionGeneration, prior.selectionGeneration)
        XCTAssertGreaterThan(next.connectionGeneration, prior.connectionGeneration)
        XCTAssertEqual(next.deviceKey, prior.deviceKey); XCTAssertEqual(store.snapshot?.progress, 2)
        XCTAssertTrue(connect(store, to: printerB, code: codeB)); XCTAssertNil(store.observedH2CInventory)
        let selected = try XCTUnwrap(fixture.transports.last)
        selected.emit(.subscribed); selected.emit(.message(h2cFull(progress: 3))); selected.emit(.message(h2cVersion()))
        resumed.emit(.message(h2cFull(progress: 98)))
        await drainCallbacks()
        let changed = try XCTUnwrap(store.observedH2CInventory?.binding)
        XCTAssertEqual(changed.deviceKey, StudioControllerConfiguration.sha256(Data(printerB.serial.utf8)))
        XCTAssertGreaterThan(changed.selectionGeneration, next.selectionGeneration)
        XCTAssertGreaterThan(changed.connectionGeneration, next.connectionGeneration)
        XCTAssertEqual(store.snapshot?.progress, 3)
        store.disconnect(); XCTAssertNil(store.observedH2CInventory)
        selected.emit(.message(h2cFull(progress: 97))); await drainCallbacks()
        XCTAssertNil(store.observedH2CInventory)
    }

    func testH2CPartialAndUsableFullOmissionInvalidateWithoutRecoveryRequests() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(h2cFull())); transport.emit(.message(h2cVersion()))
        await drainCallbacks(); XCTAssertNoThrow(try h2cProject(store, at: 100))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"ams":{"ams_exist_bits":"1","tray_exist_bits":"8"}}}"#)))
        await drainCallbacks()
        XCTAssertFalse(try XCTUnwrap(store.snapshot).ams.isEmpty)
        XCTAssertThrowsError(try h2cProject(store, at: 100)) { XCTAssertEqual($0 as? StudioH2CMappingError, .missing("AMS inventory")) }
        XCTAssertEqual(transport.fullStatusRequests, 0)
        transport.emit(.message(h2cFull())); await drainCallbacks()
        XCTAssertNoThrow(try h2cProject(store, at: 100))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"bed_temper":25}}"#)))
        await drainCallbacks()
        XCTAssertThrowsError(try h2cProject(store, at: 100)) { XCTAssertEqual($0 as? StudioH2CMappingError, .missing("AMS report")) }
        XCTAssertEqual(transport.fullStatusRequests, 0)
        store.disconnect()
    }

    private func h2cFull(progress: Int = 1) -> Data {
        Data("{\"print\":{\"command\":\"push_status\",\"msg\":0,\"mc_percent\":\(progress),\"task_id\":\"OFFLINE_FIXTURE_ONLY\",\"fun\":\"1000000000000000\",\"ams\":{\"ams_exist_bits\":\"1\",\"tray_exist_bits\":\"8\",\"ams\":[{\"id\":\"0\",\"info\":\"3\",\"tray\":[{\"id\":\"3\",\"tray_info_idx\":\"GFA00\",\"tray_color\":\"FF0000FF\"}]}]},\"device\":{\"extruder\":{\"state\":2,\"info\":[{\"id\":0},{\"id\":1}]},\"nozzle\":{\"info\":[{\"id\":17,\"diameter\":0.4,\"type\":\"HS01\",\"stat\":0,\"wear\":0,\"fila_id\":\"GFA00\",\"color_m\":\"FF0000FF\"}]}}}}".utf8)
    }
    private func h2cVersion() -> Data {
        json(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"OFFLINE_FIXTURE_ONLY"}]}}"#)
    }
    private func h2cReceipt(_ uptime: TimeInterval) -> StudioDeviceStore.TransportReceipt {
        .init(receivedAt: Date(timeIntervalSince1970: 1_700_000_000 + uptime), receivedUptime: uptime)
    }
    private func h2cContext(_ inventory: StudioH2CObservedInventory) throws -> StudioH2CReviewContext {
        let binding = try XCTUnwrap(inventory.binding)
        return .init(deviceKey: binding.deviceKey, selectionGeneration: binding.selectionGeneration,
            connectionGeneration: binding.connectionGeneration, statusGeneration: inventory.statusGeneration,
            inventoryGeneration: inventory.inventoryGeneration, projectRevision: 5,
            archiveSHA256: String(repeating: "a", count: 64), gcodeSHA256: String(repeating: "b", count: 64),
            sliceSHA256: String(repeating: "c", count: 64))
    }
    private func h2cProject(_ store: StudioDeviceStore, at uptime: TimeInterval) throws -> StudioH2CInventoryProjection {
        let inventory = try XCTUnwrap(store.observedH2CInventory), context = try h2cContext(inventory)
        return try inventory.project(selections: [.init(materialIndex: 0, amsID: 0, trayID: 3)],
            reviewed: context, current: context, now: .init(receivedAt: h2cReceipt(uptime).receivedAt, receivedUptime: uptime))
    }

    private func connect(_ store: StudioDeviceStore, to endpoint: StudioPrinterEndpoint, code: String, remember: Bool = true) -> Bool {
        store.connect(name: endpoint.name, host: endpoint.host, serial: endpoint.serial, accessCode: code, remember: remember)
    }

    private func json(_ text: String) -> Data { Data(text.utf8) }

    func testRemoteHeatAndJogUseOneControlSendWhileLocalPrintAccessStaysBlocked() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100))
        fixture.usesRemoteAccess = true
        let store = fixture.store
        defer { store.disconnect() }
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","bed_temper":25}}"#)))
        await drainCallbacks()
        await settleDeviceIdentityFixture(store)
        XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.canSendControlCommands)
        XCTAssertFalse(store.canSendLocalPrinterCommands)
        XCTAssertNil(store.localPrintAccess(), "A relayed MQTT session cannot supply direct FTPS upload access")
        do {
            _ = try await store.sendPrinterCommand(["command": "project_file"], timeout: 5)
            XCTFail("The direct print sender must not publish over the remote control route")
        } catch { XCTAssertEqual(error as? StudioLANCommandError, .notConnected) }
        XCTAssertTrue(transport.commands.isEmpty)

        @MainActor func sendResult(_ fields: [String: any Sendable]) async throws -> String? {
            let reply = try await store.sendControlCommand(fields, timeout: 5)
            return reply["result"] as? String
        }
        let commands: [[String: any Sendable]] = [
            ["command": "set_bed_temp", "temp": 60],
            ["command": "xyz_ctrl", "axis": "X", "dir": 1, "mode": 0]
        ]
        for (index, fields) in commands.enumerated() {
            async let reply = sendResult(fields)
            for _ in 0..<50 where transport.commands.count <= index { await drainCallbacks() }
            XCTAssertEqual(transport.commands.count, index + 1)
            let bytes = try XCTUnwrap(transport.commands.last)
            let sent = try XCTUnwrap((try JSONSerialization.jsonObject(with: bytes) as? [String: Any])?["print"] as? [String: Any])
            let name = try XCTUnwrap(fields["command"] as? String)
            XCTAssertEqual(sent["command"] as? String, name)
            var expected: [String: Any] = fields
            let sequence = try XCTUnwrap(sent["sequence_id"] as? String)
            expected["sequence_id"] = sequence
            XCTAssertEqual(try JSONSerialization.data(withJSONObject: sent, options: [.sortedKeys]),
                           try JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys]))
            transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": [
                "command": name, "sequence_id": sequence, "result": "success"
            ]])))
            let answer = try await reply
            XCTAssertEqual(answer, "success")
            XCTAssertEqual(transport.commands.count, index + 1, "Receiving the answer cannot resend the command")
        }
        XCTAssertEqual(fixture.transports.count, 1)
        XCTAssertNil(store.localPrintAccess())
    }

    func testRemoteControlDropReconnectNeverReplaysOrAcceptsRetiredSessionReply() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() })
        fixture.usesRemoteAccess = true
        let store = fixture.store
        defer { store.disconnect() }
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let old = try XCTUnwrap(fixture.transports.first)
        old.emit(.subscribed); old.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks()
        await settleDeviceIdentityFixture(store)
        // Each original sequential command retains its own five-second budget,
        // starting at enqueue and covering handoff plus its interruption/ACK.
        @MainActor func sendWithinCommandBudget(_ temperature: Int, deadline: TimeInterval) async throws -> String? {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw StudioLANCommandError.timeout }
            let reply = try await store.sendControlCommand(["command": "set_bed_temp", "temp": temperature], timeout: remaining)
            return reply["result"] as? String
        }
        let oldSent = expectation(description: "Old explicit command reached the synthetic transport")
        let oldObserver = old.onCommandSent
        old.onCommandSent = { count in oldObserver?(count); if count == 1 { oldSent.fulfill() } }
        defer { old.onCommandSent = oldObserver }
        let oldCommandDeadline = ProcessInfo.processInfo.systemUptime + 5
        async let pending = sendWithinCommandBudget(60, deadline: oldCommandDeadline)
        await fulfillment(of: [oldSent], timeout: max(0, oldCommandDeadline - ProcessInfo.processInfo.systemUptime))
        for _ in 0..<50 where old.commands.isEmpty { await drainCallbacks() }
        XCTAssertEqual(old.commands.count, 1)
        let oldPayload = try XCTUnwrap((try JSONSerialization.jsonObject(with: XCTUnwrap(old.commands.first)) as? [String: Any])?["print"] as? [String: Any])
        let oldSequence = try XCTUnwrap(oldPayload["sequence_id"] as? String)
        old.emit(.interrupted("Synthetic remote interruption after control send"))
        await drainCallbacks()
        do { _ = try await pending; XCTFail("A dropped remote answer must stay unconfirmed") }
        catch { XCTAssertEqual(error as? StudioFilamentCommandError, .connectionLost) }
        XCTAssertEqual(store.phase, .reconnecting)
        XCTAssertFalse(store.canSendControlCommands)

        fixture.clock.advance(2); receipts.set(h2cReceipt(102)); store.checkFreshness()
        XCTAssertEqual(fixture.transports.count, 2)
        let resumed = try XCTUnwrap(fixture.transports.last)
        XCTAssertFalse(old === resumed)
        resumed.emit(.subscribed); resumed.emit(.message(fullStatus(progress: 2)))
        await drainCallbacks()
        XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.canSendControlCommands)
        XCTAssertTrue(resumed.commands.isEmpty, "Reconnect restores monitoring only; it must not replay heat or motion")
        XCTAssertEqual(old.commands.count, 1)

        let newSent = expectation(description: "New explicit command reached the synthetic transport")
        let resumedObserver = resumed.onCommandSent
        resumed.onCommandSent = { count in resumedObserver?(count); if count == 1 { newSent.fulfill() } }
        defer { resumed.onCommandSent = resumedObserver }
        var completed = false
        let newCommandDeadline = ProcessInfo.processInfo.systemUptime + 5
        let explicitNewCommand = Task { @MainActor in
            let result = try await sendWithinCommandBudget(0, deadline: newCommandDeadline)
            completed = true
            return result
        }
        defer { explicitNewCommand.cancel() }
        await fulfillment(of: [newSent], timeout: max(0, newCommandDeadline - ProcessInfo.processInfo.systemUptime))
        for _ in 0..<50 where resumed.commands.isEmpty { await drainCallbacks() }
        XCTAssertEqual(resumed.commands.count, 1, "Only the new explicit command may be sent")
        let newPayload = try XCTUnwrap((try JSONSerialization.jsonObject(with: XCTUnwrap(resumed.commands.first)) as? [String: Any])?["print"] as? [String: Any])
        let newSequence = try XCTUnwrap(newPayload["sequence_id"] as? String)
        XCTAssertNotEqual(oldSequence, newSequence)
        let oldAnswer = try JSONSerialization.data(withJSONObject: ["print": [
            "command": "set_bed_temp", "sequence_id": oldSequence, "result": "success"
        ]])
        let newAnswer = try JSONSerialization.data(withJSONObject: ["print": [
            "command": "set_bed_temp", "sequence_id": newSequence, "result": "success"
        ]])
        // A real late old sequence on the current connection cannot answer this command.
        resumed.emit(.message(oldAnswer))
        // Even a matching new sequence on the retired callback cannot cross generations.
        old.emit(.message(newAnswer))
        for _ in 0..<5 { await drainCallbacks() }
        XCTAssertFalse(completed)
        XCTAssertEqual(store.controlCommandInFlight, "set_bed_temp")
        XCTAssertEqual(resumed.commands.count, 1)
        resumed.emit(.message(newAnswer))
        let result = try await explicitNewCommand.value
        XCTAssertEqual(result, "success")
        XCTAssertTrue(completed)
        XCTAssertEqual(old.commands.count + resumed.commands.count, 2)
        XCTAssertNil(store.localPrintAccess())
    }

    func testLocalPrinterCommandMatchesOnlyItsOwnReply() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertFalse(store.canSendLocalPrinterCommands)
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        XCTAssertTrue(store.canSendLocalPrinterCommands)
        @MainActor func mappingReply() async throws -> (result: String?, mapping: [Int]?) {
            let reply = try await store.sendPrinterCommand(["command": "get_auto_nozzle_mapping", "version": 1], timeout: 5)
            return (reply["result"] as? String, (reply["mapping"] as? [NSNumber])?.map(\.intValue))
        }
        async let reply = mappingReply()
        for _ in 0..<50 where transport.commands.isEmpty { await drainCallbacks() }
        let sent = try XCTUnwrap(transport.commands.first)
        let print = try XCTUnwrap((try JSONSerialization.jsonObject(with: sent) as? [String: Any])?["print"] as? [String: Any])
        XCTAssertEqual(print["command"] as? String, "get_auto_nozzle_mapping")
        let sequence = try XCTUnwrap(print["sequence_id"] as? String)
        // Another client's reply, and a normal report, leave the wait open.
        transport.emit(.message(Data("{\"print\":{\"command\":\"get_auto_nozzle_mapping\",\"sequence_id\":\"1\",\"result\":\"fail\"}}".utf8)))
        transport.emit(.message(fullStatus(progress: 3)))
        transport.emit(.message(Data("{\"print\":{\"command\":\"get_auto_nozzle_mapping\",\"sequence_id\":\"\(sequence)\",\"result\":\"success\",\"mapping\":[16]}}".utf8)))
        let value = try await reply
        XCTAssertEqual(value.result, "success")
        XCTAssertEqual(value.mapping, [16])
        XCTAssertEqual(store.phase, .connected, "A command reply is not a status report and changes nothing else")
        store.disconnect()
    }

    func testAMSDryingWaitsAcrossViewsForFreshTelemetryFromTheCommandedUnit() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        let session = store.activitySessionID
        func report(_ units: [[String: Any]], at uptime: TimeInterval) async throws {
            receipts.set(h2cReceipt(uptime))
            transport.emit(.message(try dryingReport(units)))
            await drainCallbacks()
        }
        let idlePro = dryingUnit(id: 0, type: 3, state: 0)
        let idleHT = dryingUnit(id: 128, type: 4, state: 0)
        transport.emit(.subscribed)
        try await report([idlePro, idleHT], at: 100)
        await settleDeviceIdentityFixture(store)
        XCTAssertNil(store.identityChangeBlock)

        let fields = try StudioFilamentCommand.startDrying(amsID: 128, typeCode: 4, filamentType: "PETG",
                                                        temperature: 65, hours: 6, rotateSpools: false, coolingTemperature: 60)
        let start = Task { try await store.sendAMSDryingCommand(fields, amsID: 128, expectedSession: session) }
        for _ in 0..<50 where transport.commands.isEmpty { await drainCallbacks() }
        let payload = try dryingPayload(transport.commands.first)
        XCTAssertEqual(payload["ams_id"] as? Int, 128)
        XCTAssertEqual(store.dryingCommandState(for: 128), .sending(.start))

        transport.emit(.message(try dryingReply(payload)))
        try await start.value
        XCTAssertEqual(store.dryingCommandState(for: 128), .awaitingReport(.start))
        XCTAssertNil(store.dryingCommandState(for: 0), "Switching sources must not transfer the attempt")

        // A new view can inspect the same pending state after the reply even though no command is in flight.
        XCTAssertNil(store.filamentCommandInFlight)
        do {
            try await store.sendAMSDryingCommand(fields, amsID: 128, expectedSession: session)
            XCTFail("Reopening the same unit must not allow a duplicate Start")
        } catch { XCTAssertEqual(error as? StudioFilamentCommandError, .busy) }
        XCTAssertEqual(transport.commands.count, 1)

        try await report([dryingUnit(id: 0, type: 3, state: 2)], at: 101)
        try await report([idlePro, dryingUnit(id: 128, type: 4, state: 5)], at: 102)
        XCTAssertEqual(store.dryingCommandState(for: 128), .awaitingReport(.start),
                       "Missing AMS, another AMS heating, and a drying fault don't confirm Start")
        receipts.set(h2cReceipt(103))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"bed_temper":56}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.dryingCommandState(for: 128), .awaitingReport(.start))

        fixture.clock.advance(20)
        store.checkFreshness()
        let unconfirmed = try XCTUnwrap(store.dryingCommandState(for: 128))
        XCTAssertEqual(unconfirmed, .unconfirmed(.start, StudioAMSDryingAction.start.reportTimeoutMessage))
        XCTAssertTrue(unconfirmed.blocksSend, "A timer cannot confirm a physical transition")
        try await report([idlePro, dryingUnit(id: 128, type: 4, state: 1)], at: 121)
        XCTAssertNil(store.dryingCommandState(for: 128), "Fresh Checking for the addressed HT settles Start")
        XCTAssertEqual(transport.commands.count, 1)
        store.disconnect()
    }

    func testCheckingHTCannotStartOrStopWithSavedSettingsEvenIfAnotherAMSIsDrying() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        let session = store.activitySessionID
        let pro = dryingUnit(id: 0, type: 3, state: 2)
        var ht = dryingUnit(id: 128, type: 4, state: 1)
        ht["dry_setting"] = ["dry_filament": "PLA", "dry_temperature": 45, "dry_duration": 12]
        let start = try StudioFilamentCommand.startDrying(amsID: 128, typeCode: 4, filamentType: "PLA",
            temperature: 45, hours: 12, rotateSpools: false, coolingTemperature: 50)
        transport.emit(.subscribed)
        for (i, minutes) in [0, 720].enumerated() {
            receipts.set(h2cReceipt(Double(101 + i)))
            ht["dry_time"] = minutes
            transport.emit(.message(try dryingReport([pro, ht])))
            await drainCallbacks()
            let selected = try XCTUnwrap(store.snapshot?.ams.first { $0.id == "128" })
            XCTAssertEqual(StudioDevicePresentation.dryingStatus(selected), "Checking before drying")
            for fields in [start, StudioFilamentCommand.stopDrying(amsID: 128)] {
                do {
                    try await store.sendAMSDryingCommand(fields, amsID: 128, expectedSession: session)
                    XCTFail("A checking AMS must not publish either command")
                } catch { XCTAssertTrue(error is StudioFilamentCommand.InputError) }
            }
        }
        store.checkDryingStatus(for: 128)
        ht.removeValue(forKey: "dry_sf_reason")
        receipts.set(h2cReceipt(103))
        transport.emit(.message(try dryingReport([pro, ht])))
        await drainCallbacks()
        XCTAssertEqual(store.dryingStatusCheck?.result, .answered)
        XCTAssertTrue(transport.commands.isEmpty)
        store.disconnect()
    }

    func testAMSDryingStopRequiresOffOrCoolingAndRetiresOnReconnect() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        let session = store.activitySessionID
        let active = dryingUnit(id: 128, type: 4, state: 2)
        let stopping = dryingUnit(id: 128, type: 4, state: 4)
        let cooling = dryingUnit(id: 128, type: 4, state: 3)
        transport.emit(.subscribed)
        transport.emit(.message(try dryingReport([active])))
        await drainCallbacks()
        await settleDeviceIdentityFixture(store)

        let fields = StudioFilamentCommand.stopDrying(amsID: 128)
        let stop = Task { try await store.sendAMSDryingCommand(fields, amsID: 128, expectedSession: session) }
        for _ in 0..<50 where transport.commands.isEmpty { await drainCallbacks() }
        let payload = try dryingPayload(transport.commands.first)
        receipts.set(h2cReceipt(101))
        transport.emit(.message(try dryingReport([stopping])))
        transport.emit(.message(try dryingReply(payload)))
        try await stop.value
        XCTAssertEqual(store.dryingCommandState(for: 128), .awaitingReport(.stop))

        receipts.set(h2cReceipt(102))
        transport.emit(.message(try dryingReport([cooling])))
        await drainCallbacks()
        XCTAssertNil(store.dryingCommandState(for: 128))

        // A later command still in progress cannot carry its state into another connection.
        receipts.set(h2cReceipt(103))
        transport.emit(.message(try dryingReport([active])))
        await drainCallbacks()
        let retired = Task { try await store.sendAMSDryingCommand(fields, amsID: 128, expectedSession: session) }
        for _ in 0..<50 where transport.commands.count < 2 { await drainCallbacks() }
        XCTAssertEqual(store.dryingCommandState(for: 128), .sending(.stop))
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        do { try await retired.value; XCTFail("The old request lost its connection") } catch {}
        let replacement = try XCTUnwrap(fixture.transports.last)
        XCTAssertFalse(transport === replacement)
        XCTAssertNil(store.dryingCommandState(for: 128))
        receipts.set(h2cReceipt(104))
        replacement.emit(.subscribed)
        replacement.emit(.message(try dryingReport([active])))
        transport.emit(.message(try dryingReport([cooling])))
        await drainCallbacks()
        XCTAssertEqual(store.snapshot?.ams.first?.dryingState, 2)
        do {
            try await store.sendAMSDryingCommand(fields, amsID: 128, expectedSession: session)
            XCTFail("A tap tied to the retired session cannot send")
        } catch { XCTAssertEqual(error as? StudioLANCommandError, .notConnected) }
        XCTAssertTrue(replacement.commands.isEmpty)
        XCTAssertEqual(transport.commands.count, 2)
        store.disconnect()
    }

    func testDryingStatusCheckRequiresFreshSelectedAMSReplyEvenIfUnchanged() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        var ht = dryingUnit(id: 128, type: 4, state: 0)
        ht["dry_sf_reason"] = [9]
        let pro = dryingUnit(id: 0, type: 3, state: 0)
        transport.emit(.subscribed); transport.emit(.message(try dryingReport([pro, ht])))
        await drainCallbacks()
        store.checkDryingStatus(for: 128)
        store.checkDryingStatus(for: 128)
        XCTAssertEqual(transport.fullStatusRequests, 1)
        transport.emit(.message(try dryingReport([pro, ht]))) // Received at the tap boundary.
        await drainCallbacks()
        XCTAssertEqual(store.dryingStatusCheck?.result, .waiting)
        receipts.set(h2cReceipt(101))
        transport.emit(.message(try dryingReport([pro])))
        var partial = ht; partial.removeValue(forKey: "dry_sf_reason")
        transport.emit(.message(try dryingReport([pro, partial])))
        var malformed = ht; malformed["dry_sf_reason"] = ["bad"]
        transport.emit(.message(try dryingReport([pro, malformed])))
        await drainCallbacks()
        XCTAssertEqual(store.dryingStatusCheck?.result, .waiting)
        fixture.clock.advance(11); store.checkFreshness()
        XCTAssertEqual(store.dryingStatusCheck?.result, .noReply)
        receipts.set(h2cReceipt(111))
        transport.emit(.message(try dryingReport([pro, ht])))
        await drainCallbacks()
        XCTAssertEqual(store.dryingStatusCheck?.result, .answered)
        XCTAssertEqual(store.snapshot?.ams.last?.cannotDryReasons, [9])
        fixture.clock.advance(1)
        store.checkDryingStatus(for: 128)
        receipts.set(h2cReceipt(113))
        transport.emit(.message(try dryingReport([pro, ht])))
        await drainCallbacks()
        XCTAssertEqual(store.dryingStatusCheck?.result, .answered, "Identical readings still answer a new check")
        XCTAssertTrue(transport.commands.isEmpty)
        store.disconnect()
        XCTAssertNil(store.dryingStatusCheck)
    }

    func testDryingStatusCheckHonorsScheduledAndUnavailableReads() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        store.checkDryingStatus(for: 128)
        await drainCallbacks()
        XCTAssertEqual(store.dryingStatusCheck?.result, .unavailable)
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(try dryingReport([dryingUnit(id: 128, type: 4, state: 0)])))
        await drainCallbacks()
        transport.fullStatusRequestDecision = .deferred(age: 250, delay: 50)
        store.checkDryingStatus(for: 128)
        await drainCallbacks()
        XCTAssertEqual(store.dryingStatusCheck?.result, .scheduled)
        fixture.clock.advance(11); store.checkFreshness()
        XCTAssertEqual(store.dryingStatusCheck?.result, .scheduled)
        store.dismissDryingStatusCheck(for: 0)
        XCTAssertEqual(store.dryingStatusCheck?.result, .scheduled)
        store.dismissDryingStatusCheck(for: 128)
        XCTAssertNil(store.dryingStatusCheck)
        XCTAssertTrue(transport.commands.isEmpty)
        store.disconnect()
    }

    private func dryingUnit(id: Int, type: Int, state: Int) -> [String: Any] {
        ["id": String(id), "info": String(type | (state << 4), radix: 16),
         "dry_time": state == 2 ? 180 : 0, "dry_sf_reason": [Int]()]
    }

    private func dryingReport(_ units: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "print": ["command": "push_status", "msg": 0, "printer_type": "O1C2",
                      "gcode_state": "IDLE", "fun2": "20", "ams": ["ams": units]]
        ])
    }

    private func dryingPayload(_ command: Data?) throws -> [String: Any] {
        let sent = try XCTUnwrap(command)
        let fields = try JSONSerialization.jsonObject(with: sent) as? [String: Any]
        return try XCTUnwrap(fields?["print"] as? [String: Any])
    }

    private func dryingReply(_ payload: [String: Any]) throws -> Data {
        let sequence = try XCTUnwrap(payload["sequence_id"] as? String)
        return try JSONSerialization.data(withJSONObject: [
            "print": ["command": "ams_filament_drying", "sequence_id": sequence, "result": "success"]
        ])
    }

    func testLocalPrinterCommandFailsClosed() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        do { _ = try await store.sendPrinterCommand(["command": "project_file"], timeout: 1); XCTFail("Not connected") }
        catch { XCTAssertEqual(error as? StudioLANCommandError, .notConnected) }
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        await settleDeviceIdentityFixture(store)
        XCTAssertNil(store.identityChangeBlock)
        do { _ = try await store.sendPrinterCommand(["command": "project_file"], timeout: 0.05); XCTFail("No reply") }
        catch { XCTAssertEqual(error as? StudioLANCommandError, .timeout) }
        transport.acceptsCommands = false
        do { _ = try await store.sendPrinterCommand(["command": "project_file"], timeout: 5); XCTFail("Not sent") }
        catch { XCTAssertEqual(error as? StudioLANCommandError, .sendFailed) }
        transport.acceptsCommands = true
        let thirdSend = expectation(description: "Third command reached the synthetic transport")
        transport.onCommandSent = { count in if count == 3 { thirdSend.fulfill() } }
        @MainActor func waitForCommand() async throws {
            _ = try await store.sendPrinterCommand(["command": "project_file"], timeout: 5)
        }
        async let pending: Void = waitForCommand()
        await fulfillment(of: [thirdSend], timeout: 2)
        XCTAssertEqual(transport.commands.count, 3, "Disconnect only after the pending command has actually been handed off")
        transport.onCommandSent = nil
        store.disconnect()
        do { _ = try await pending; XCTFail("Disconnected") }
        catch { XCTAssertEqual(error as? StudioLANCommandError, .notConnected) }
        XCTAssertFalse(store.canSendLocalPrinterCommands)
        XCTAssertEqual(transport.commands.count, 3, "Each command is sent once; nothing is retried")
    }

    func testPreauthenticationCollisionUsesSavedRemoteAndRetiresLocalCallbacksWithoutCommands() async throws {
        let f = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA]); f.automaticRouting = true
        let store = f.store
        store.enteredForeground()
        let local = try XCTUnwrap(f.transports.first)
        local.emit(.peerRejectedBeforeAuthentication); await drainCallbacks()
        XCTAssertEqual(store.phase, .reconnecting)
        f.clock.advance(2); store.checkFreshness()
        XCTAssertEqual(f.routes, [.local, .remote])
        let remote = try XCTUnwrap(f.transports.last)
        local.emit(.subscribed); local.emit(.message(fullStatus(progress: 99))); await drainCallbacks()
        XCTAssertFalse(store.statusIsFresh)
        remote.emit(.authenticating); remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 4))); await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh); XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertEqual(store.snapshot?.progress, 4)
        local.emit(.peerRejectedBeforeAuthentication); await drainCallbacks()
        XCTAssertEqual(store.phase, .connected); XCTAssertEqual(f.routes, [.local, .remote])
        XCTAssertEqual(f.endpoints.saved, printerA); XCTAssertEqual(f.credentials.codes[printerA.serial], codeA)
        XCTAssertEqual(f.endpoints.removes, 0)
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        store.disconnect()
    }

    func testPeerCollisionWithoutSavedRemoteOrWithRemoteRejectionStopsWithoutLocalBounce() async throws {
        let responses: [StudioLANEvent?] = [nil, .failed(StudioLANConnectionDeadline.certificateFailure),
            .failed("Synthetic access-code refusal"), .peerRejectedBeforeAuthentication, .interrupted("Synthetic remote unavailable")]
        for response in responses {
            let missing = response == nil
            let f = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA]); f.automaticRouting = true
            f.remoteRouteAvailable = !missing
            let store = f.store; store.enteredForeground()
            f.transports[0].emit(.peerRejectedBeforeAuthentication); await drainCallbacks()
            f.clock.advance(2); store.checkFreshness()
            if let response { f.transports.last?.emit(response); await drainCallbacks() }
            XCTAssertEqual(store.phase, .failed)
            f.clock.advance(100); store.checkFreshness()
            XCTAssertEqual(f.routes, [.local, .remote]); XCTAssertEqual(f.transports.count, missing ? 1 : 2)
            XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
            XCTAssertEqual(f.endpoints.saved, printerA); XCTAssertEqual(f.credentials.codes[printerA.serial], codeA)
        }
    }

    func testPostAuthenticationPeerEventAndOrdinaryRefusalsRemainTerminal() async throws {
        for event in [StudioLANEvent.peerRejectedBeforeAuthentication, .failed("Synthetic access-code refusal"),
                      .failed("Synthetic permission denial"), .failed("Synthetic malformed MQTT reply")] {
            let f = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA]); f.automaticRouting = true
            f.store.enteredForeground(); f.transports[0].emit(.authenticating); f.transports[0].emit(event); await drainCallbacks()
            f.clock.advance(100); f.store.checkFreshness()
            XCTAssertEqual(f.routes, [.local]); XCTAssertEqual(f.store.phase, .failed)
            XCTAssertTrue(f.transports[0].commands.isEmpty)
        }
    }

    func testAutomaticRoutesPreferLocalRetainPairingAndDeferReturnUntilQueryAndActivityFinish() async throws {
        let f = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA])
        f.automaticRouting = true
        let store = f.store
        var idle = false; store.automaticRouteChangeAllowed = { idle }
        store.enteredForeground()
        XCTAssertEqual(f.routes, [.local])
        let first = try XCTUnwrap(f.transports.last)
        first.emit(.interrupted("Synthetic local unavailable")); await drainCallbacks()
        f.clock.advance(2); store.checkFreshness()
        XCTAssertEqual(f.routes, [.local, .remote])
        let remote = try XCTUnwrap(f.transports.last)
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 4))); await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh); XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertEqual(f.endpoints.saved, printerA); XCTAssertEqual(f.credentials.codes[printerA.serial], codeA)
        store.requestLocalRouteReevaluation(); store.checkFreshness()
        XCTAssertEqual(f.routes.count, 2, "Cross-store transfer/watch fence holds the remote session")
        idle = true
        let query = Task { _ = try await store.sendPrinterCommand(["command": "get_auto_nozzle_mapping"], timeout: 20, allowRemote: true) }
        for _ in 0..<1000 where remote.commands.isEmpty { await Task.yield() }
        XCTAssertEqual(remote.commands.count, 1)
        store.checkFreshness(); XCTAssertEqual(f.routes.count, 2, "Even a raw pending query holds this transport")
        let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(remote.commands.first)) as? [String: Any])
        let command = try XCTUnwrap(sent["print"] as? [String: Any])
        remote.emit(.message(try JSONSerialization.data(withJSONObject: ["print": ["command": "get_auto_nozzle_mapping",
            "sequence_id": command["sequence_id"]!, "result": "success"]])))
        try await query.value
        store.checkFreshness()
        XCTAssertEqual(f.routes, [.local, .remote, .local]); XCTAssertFalse(store.connectionUsesRemoteAccess)
        XCTAssertFalse(store.statusIsFresh)
        let retainedProgress = store.snapshot?.progress
        remote.emit(.message(fullStatus(progress: 99))); await drainCallbacks()
        XCTAssertEqual(store.snapshot?.progress, retainedProgress, "Retired remote observations cannot populate the local session")
        let local = try XCTUnwrap(f.transports.last)
        local.emit(.subscribed); local.emit(.message(fullStatus(progress: 8))); await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh); XCTAssertTrue(local.commands.isEmpty)
        XCTAssertEqual(remote.commands.count, 1, "Route changes never replay a command")
        XCTAssertEqual(f.endpoints.removes, 0); XCTAssertEqual(f.credentials.codes[printerA.serial], codeA)
        store.disconnect(); store.requestLocalRouteReevaluation(); f.clock.advance(100); store.checkFreshness(); store.enteredForeground()
        XCTAssertEqual(f.routes.count, 3); XCTAssertFalse(f.endpoints.reconnectPreferences[printerA.serial] ?? true)
    }

    func testAutomaticRouteTerminalFailureDoesNotTryRemoteAndMissingPairingKeepsLocalRetries() async throws {
        let rejected = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA]); rejected.automaticRouting = true
        rejected.store.enteredForeground(); rejected.transports[0].emit(.failed("Synthetic certificate or access-code refusal")); await drainCallbacks()
        rejected.clock.advance(100); rejected.store.checkFreshness()
        XCTAssertEqual(rejected.routes, [.local]); XCTAssertEqual(rejected.store.phase, .failed)
        let localOnly = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA])
        localOnly.automaticRouting = true; localOnly.remoteRouteAvailable = false
        localOnly.store.enteredForeground(); localOnly.transports[0].emit(.interrupted("Synthetic unreachable")); await drainCallbacks()
        localOnly.clock.advance(2); localOnly.store.checkFreshness()
        XCTAssertEqual(localOnly.routes, [.local, .remote, .local])
        XCTAssertEqual(localOnly.transports.count, 2); XCTAssertFalse(localOnly.store.connectionUsesRemoteAccess)
        localOnly.store.disconnect()
    }

    func testAutomaticRemoteRouteRefusesOldHostWithoutChangingSavedIdentity() async throws {
        let f = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA]); f.automaticRouting = true
        f.remotePairing = try StudioRemoteAccess.decode(JSONSerialization.data(withJSONObject: [
            "schema_version": 2, "proxy_host": "relay.example.test", "proxy_port": 443,
            "username": "synthetic-route-user", "secret": String(repeating: "a", count: 64),
            "controller_address": "https://controller.local:8443", "controller_certificate_sha256": String(repeating: "b", count: 64),
            "printer_host": "192.168.1.99", "printer_serial_sha256": StudioControllerConfiguration.sha256(Data(printerA.serial.utf8))]))
        let retained = f.remotePairing
        f.store.enteredForeground(); f.transports[0].emit(.interrupted("Synthetic unreachable")); await drainCallbacks()
        f.clock.advance(2); f.store.checkFreshness(); await drainCallbacks()
        XCTAssertEqual(f.store.phase, .failed); XCTAssertEqual(f.routes, [.local, .remote])
        f.clock.advance(100); f.store.checkFreshness()
        XCTAssertEqual(f.routes.count, 2); XCTAssertEqual(f.remotePairing, retained)
        XCTAssertEqual(f.endpoints.saved, printerA); XCTAssertEqual(f.endpoints.removes, 0)
    }

    func testAutomaticRouteForegroundStartsLocallyWithoutReplayingRemoteCommands() async throws {
        let f = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA]); f.automaticRouting = true
        f.store.enteredForeground(); f.transports[0].emit(.interrupted("Synthetic unavailable")); await drainCallbacks()
        f.clock.advance(2); f.store.checkFreshness()
        let remote = try XCTUnwrap(f.transports.last)
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        f.store.enteredBackground(); f.store.enteredForeground()
        XCTAssertEqual(f.routes, [.local, .remote, .local]); XCTAssertFalse(f.store.statusIsFresh)
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        f.store.disconnect()
    }

    private func historyHash(_ serial: String) -> String {
        SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func waitHistory(_ state: StudioModelRestrictionHistory.State, serial: String,
                             history: StudioModelRestrictionHistory) async {
        let hash = historyHash(serial)
        if history.state(for: hash) == state { return }
        let changed = expectation(description: "history reaches \(state)")
        let subscription = history.$revision.dropFirst().sink { _ in
            if history.state(for: hash) == state { changed.fulfill() }
        }
        await fulfillment(of: [changed], timeout: 2)
        withExtendedLifetime(subscription) {}
    }
    func testSharedHistoryDoesNotGrantMissingOrRetiredSessionIdentity() async throws {
        let history = StudioModelRestrictionHistory.fixture(session: UUID())
        let f = DeviceStoreFixture(modelHistory: history), store = f.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let old = try XCTUnwrap(f.transports.last)
        old.emit(.subscribed); old.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#)))
        await drainCallbacks(); await waitHistory(.clear, serial: printerA.serial, history: history)
        do { _ = try await store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
        XCTAssertTrue(old.commands.isEmpty)
        old.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        _ = try await store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false)
        XCTAssertEqual(old.commands.count, 1)
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let current = try XCTUnwrap(f.transports.last)
        current.emit(.subscribed); current.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#)))
        old.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        do { _ = try await store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
        XCTAssertTrue(current.commands.isEmpty)
        store.disconnect()
    }
    func testH3CSharedHistorySurvivesNewStoreAndAddressAndDoesNotRestrictAnotherSerial() async throws {
        let provider = DeviceStoreHistoryMemory()
        let history = StudioModelRestrictionHistory(persistence: provider)
        let first = DeviceStoreFixture(modelHistory: history)
        XCTAssertTrue(connect(first.store, to: printerA, code: codeA))
        let old = try XCTUnwrap(first.transports.last)
        old.emit(.subscribed); old.emit(.message(fullStatus(progress: 1, model: "N10")))
        await drainCallbacks(); await waitHistory(.observedH3C, serial: printerA.serial, history: history)
        first.store.disconnect()
        let recreatedHistory = StudioModelRestrictionHistory(persistence: provider)
        let second = DeviceStoreFixture(modelHistory: recreatedHistory)
        let moved = StudioPrinterEndpoint(name: printerA.name, host: "192.168.1.77", serial: printerA.serial)
        XCTAssertTrue(connect(second.store, to: moved, code: codeA))
        let current = try XCTUnwrap(second.transports.last)
        current.emit(.subscribed); current.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        await waitHistory(.observedH3C, serial: printerA.serial, history: recreatedHistory)
        do { _ = try await second.store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
        XCTAssertTrue(current.commands.isEmpty)
        for command in ["pause", "stop"] { _ = try await second.store.sendControlCommand(["command": command], awaitReply: false) }
        _ = try await second.store.sendControlCommand(["command": "ledctrl"], envelope: "system", awaitReply: false)
        XCTAssertEqual(current.commands.count, 3)
        XCTAssertTrue(recreatedHistory.allowsCurrentIdentity(serialHash: historyHash(printerA.serial), h3cQualified: true))
        XCTAssertEqual(recreatedHistory.state(for: historyHash(printerA.serial)), .observedH3C)
        do { _ = try await second.store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
        XCTAssertEqual(current.commands.count, 3, "Future eligibility is not enabled by history")
        XCTAssertTrue(connect(second.store, to: printerB, code: codeB))
        let replacement = try XCTUnwrap(second.transports.last)
        replacement.emit(.subscribed); replacement.emit(.message(fullStatus(progress: 3)))
        old.emit(.message(fullStatus(progress: 4, model: "N10"))); await drainCallbacks()
        await waitHistory(.clear, serial: printerB.serial, history: recreatedHistory)
        _ = try await second.store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false)
        XCTAssertEqual(replacement.commands.count, 1)
        second.store.disconnect()
    }
    func testHistoryReadFailureBlocksKnownCurrentPrinter() async throws {
        let history = StudioModelRestrictionHistory(persistence: DeviceStoreFailingHistory())
        let f = DeviceStoreFixture(modelHistory: history)
        XCTAssertTrue(connect(f.store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(f.transports.last)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks(); await waitHistory(.unavailable, serial: printerA.serial, history: history)
        do { _ = try await f.store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
        XCTAssertTrue(transport.commands.isEmpty)
        f.store.disconnect()
    }
    func testOtherRouteRestrictionImmediatelyBlocksAnAlreadyIdentifiedLocalStore() async throws {
        let history = StudioModelRestrictionHistory.fixture(session: UUID())
        let f = DeviceStoreFixture(modelHistory: history)
        XCTAssertTrue(connect(f.store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(f.transports.last)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks(); await waitHistory(.clear, serial: printerA.serial, history: history)
        _ = try await f.store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false)
        history.observeH3C(serialHash: historyHash(printerA.serial)) // synthetic other-route observation
        do { _ = try await f.store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
        XCTAssertEqual(transport.commands.count, 1)
        f.store.disconnect()
    }

    private func fullStatus(progress: Int, model: String = "O1C2") -> Data {
        Data("{\"print\":{\"command\":\"push_status\",\"msg\":0,\"printer_type\":\"\(model)\",\"gcode_state\":\"RUNNING\",\"mc_percent\":\(progress),\"bed_temper\":55}}".utf8)
    }

    private func drainCallbacks() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

@MainActor private final class DeviceStoreFixture {
    enum PersistenceFailure { case credentials, endpoint }
    let journal: DeviceStoreJournal
    let clock: DeviceStoreClock
    let credentials: DeviceStoreCredentials
    let endpoints: DeviceStoreEndpoints
    let receiptClock: @Sendable () -> StudioDeviceStore.TransportReceipt
    let jobTrace: StudioPrinterJobTrace.Session?
    let modelHistory: StudioModelRestrictionHistory
    var usesRemoteAccess = false
    var automaticRouting = false, remoteRouteAvailable = true
    var remotePairing: StudioRemoteAccess?
    var routes: [StudioConnectionRoute] = []
    var transports: [DeviceStoreTransport] = []
    /// Happy eyeballs: the Mac's delay after home (nil: no race, one route at a time).
    var raceDelay: TimeInterval?
    var homeLikely = true
    let raceWork = DeviceRaceWork()
    lazy var store = StudioDeviceStore(credentials: credentials, endpoints: endpoints, makeTransport: { [unowned self] in
        let transport = DeviceStoreTransport()
        transport.usesRemoteAccess = usesRemoteAccess
        transports.append(transport)
        return transport
    }, makeAutomaticTransport: automaticRouting ? { [unowned self] route in
        routes.append(route)
        if route == .remote && !remoteRouteAvailable { return nil }
        let transport = DeviceStoreTransport(); transport.usesRemoteAccess = route == .remote
        if route == .remote, let remotePairing { transport.connectionCheck = { host, serial in try remotePairing.validate(printerHost: host, serial: serial) } }
        transports.append(transport); return transport
    } : nil, uptime: { [clock] in clock.uptime }, date: { [clock] in clock.date }, receiptClock: receiptClock, jobTrace: jobTrace,
    routeRace: raceDelay.map { delay in
        StudioRouteRace(remoteDelay: { _ in delay }, localRouteLikely: { [unowned self] _ in homeLikely },
                        schedule: { [raceWork] seconds, work in raceWork.delays.append(seconds); raceWork.pending.append(work) })
    }, modelHistory: modelHistory)

    init(saved: StudioPrinterEndpoint? = nil, codes: [String: String] = [:], receipt: StudioDeviceStore.TransportReceipt? = nil,
         receiptClock: (@Sendable () -> StudioDeviceStore.TransportReceipt)? = nil, jobTrace: StudioPrinterJobTrace.Session? = nil,
         modelHistory: StudioModelRestrictionHistory = .fixture(session: UUID())) {
        self.modelHistory = modelHistory
        let journal = DeviceStoreJournal()
        self.journal = journal; self.jobTrace = jobTrace
        clock = DeviceStoreClock()
        credentials = DeviceStoreCredentials(codes: codes, journal: journal)
        endpoints = DeviceStoreEndpoints(saved: saved, journal: journal)
        if let receiptClock { self.receiptClock = receiptClock }
        else if let receipt { self.receiptClock = { receipt } }
        else { self.receiptClock = { .init(receivedAt: Date(), receivedUptime: ProcessInfo.processInfo.systemUptime) } }
    }
}

/// The race's head start, fired by hand.
@MainActor private final class DeviceRaceWork {
    var delays: [TimeInterval] = []
    var pending: [@MainActor @Sendable () -> Void] = []
    func fire() { let work = pending; pending.removeAll(); work.forEach { $0() } }
}

@MainActor private final class DeviceStoreClock {
    var uptime: TimeInterval = 100
    var date: Date { Date(timeIntervalSince1970: 1_700_000_000 + uptime) }
    func advance(_ seconds: TimeInterval) { uptime += seconds }
}

@MainActor private final class DeviceStoreJournal { var events: [String] = [] }
private enum DeviceStoreSyntheticError: Error { case unavailable }

@MainActor private final class DeviceStoreCredentials: StudioPrinterCredentialStore {
    var codes: [String: String]
    var recoveryEndpoints: [String: StudioPrinterEndpoint] = [:]
    func savedEndpoint(serial: String) throws -> StudioPrinterEndpoint? { recoveryEndpoints[serial] }
    func saveEndpoint(_ endpoint: StudioPrinterEndpoint?, serial: String) throws { recoveryEndpoints[serial] = endpoint }
    var failSave = false
    var removed: [String] = []
    private let journal: DeviceStoreJournal
    init(codes: [String: String], journal: DeviceStoreJournal) { self.codes = codes; self.journal = journal }
    func read(serial: String) throws -> String? { codes[serial] }
    func save(_ accessCode: String, serial: String) throws {
        guard !failSave else { throw DeviceStoreSyntheticError.unavailable }
        codes[serial] = accessCode
        journal.events.append("credential.save:\(serial)")
    }
    func remove(serial: String) throws {
        removed.append(serial)
        codes.removeValue(forKey: serial)
        recoveryEndpoints.removeValue(forKey: serial)
        journal.events.append("credential.remove:\(serial)")
    }
}

@MainActor private final class DeviceStoreEndpoints: StudioPrinterEndpointStore {
    var saved: StudioPrinterEndpoint?
    var failSave = false
    var removes = 0
    var reconnectPreferences: [String: Bool] = [:]
    private let journal: DeviceStoreJournal
    init(saved: StudioPrinterEndpoint?, journal: DeviceStoreJournal) { self.saved = saved; self.journal = journal }
    func read() throws -> StudioPrinterEndpoint? { saved }
    func save(_ endpoint: StudioPrinterEndpoint) throws {
        guard !failSave else { throw DeviceStoreSyntheticError.unavailable }
        saved = endpoint
        journal.events.append("endpoint.save:\(endpoint.serial)")
    }
    func remove() throws { removes += 1; saved = nil }
    func automaticReconnectPreference(serial: String) throws -> Bool? { reconnectPreferences[serial] }
    func setAutomaticReconnect(_ enabled: Bool, serial: String) throws {
        guard !failSave else { throw DeviceStoreSyntheticError.unavailable }; reconnectPreferences[serial] = enabled
    }
}

private final class DeviceStoreTransport: StudioLANTransport {
    var verifiedCertificateChain: [Data]?
    var connectionCheck: ((String, String) throws -> Void)?
    var usesRemoteAccess = false
    var directLinkReady = false
    struct Connection { let host: String; let serial: String; let accessCode: String }
    var connections: [Connection] = []
    var disconnects = 0
    var fullStatusRequests = 0
    var fullStatusRequestDecision: StudioStatusRequestLimiter.Decision? = .sent
    enum BootstrapNotification: Equatable { case full, version }
    var bootstrapNotifications: [BootstrapNotification] = []
    func observeFullPrinterModel(_ model: String?, serial: String, receivedUptime: TimeInterval) { bootstrapNotifications.append(.full) }
    func observeVersionReply(_ data: Data) { bootstrapNotifications.append(.version) }
    private var callback: (@Sendable (StudioLANEvent) -> Void)?

    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        connections.append(Connection(host: host, serial: serial, accessCode: accessCode))
        callback = event
        do { try connectionCheck?(host, serial) } catch { event(.failed(error.localizedDescription)) }
    }
    func disconnect() { disconnects += 1 }
    func requestFullStatus() { fullStatusRequests += 1 }
    func requestFullStatus(completion: @escaping @Sendable (StudioStatusRequestLimiter.Decision?) -> Void) {
        requestFullStatus(); completion(fullStatusRequestDecision)
    }
    var probes = 0
    func probe() { probes += 1 }
    var commands: [Data] = []
    var onCommandSent: ((Int) -> Void)?
    var acceptsCommands = true
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) {
        commands.append(json); onCommandSent?(commands.count); completion(acceptsCommands)
    }
    var holdStop = false
    var queuedStop: (() -> Void)?
    func sendConfirmedStop(_ json: Data, permit: StudioStopPublicationPermit, completion: @escaping @Sendable (Bool) -> Void) {
        let publish = { [weak self] in
            guard let self, let serial = self.connections.last?.serial else { completion(false); return }
            let sent = permit.publish(serial: serial) { self.commands.append(json) }
            completion(sent)
        }
        if holdStop { queuedStop = publish } else { publish() }
    }
    // Keep the old callback after disconnect to simulate late network delivery.
    func emit(_ event: StudioLANEvent) { callback?(event) }
}

private final class H2CReceiptSource: @unchecked Sendable {
    private let lock = NSLock()
    private var value: StudioDeviceStore.TransportReceipt
    init(_ value: StudioDeviceStore.TransportReceipt) { self.value = value }
    func read() -> StudioDeviceStore.TransportReceipt { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ value: StudioDeviceStore.TransportReceipt) { lock.lock(); defer { lock.unlock() }; self.value = value }
}

/// Test barrier runs only on the trace worker. Producer assertions execute while
/// deliberately parked, then release explicitly; there is no main-actor wait.
private final class TraceWriterProbe: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private let blockCall: Int?
    private var calls = 0, blocked = false, released = false, failing = false
    init(blockCall: Int? = nil) { self.blockCall = blockCall }
    var isBlocked: Bool { lock.lock(); defer { lock.unlock() }; return blocked }
    func failWrites() { lock.lock(); failing = true; lock.unlock() }
    func park() {
        lock.lock(); blocked = true; lock.unlock()
        gate.wait()
    }
    func release() {
        lock.lock(); let signal = !released; released = true; lock.unlock()
        if signal { gate.signal() }
    }
    func write(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
        lock.lock(); calls += 1; let shouldBlock = calls == blockCall; lock.unlock()
        if shouldBlock { park() }
        lock.lock(); let fail = failing; lock.unlock()
        if fail { errno = EIO; return -1 }
        return Darwin.write(fd, bytes, count)
    }
}

extension StudioDeviceStoreTests {
    func testCurrentTaskNeedsSubscribedCurrentMessageAndExpiresIndependently() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store,to:printerA,code:codeA)); let transport = try XCTUnwrap(fixture.transports.first)
        let report = json(#"{"print":{"command":"push_status","msg":0,"job_id":123,"task_id":"task-a","gcode_file":"stage-unique.gcode.3mf","gcode_state":"RUNNING"}}"#)
        transport.emit(.message(report)); await drainCallbacks(); XCTAssertNil(store.currentTaskIdentity)
        transport.emit(.subscribed); transport.emit(.message(report)); await drainCallbacks()
        XCTAssertEqual(store.currentTaskIdentity?.jobID,"123")
        fixture.clock.advance(15)
        XCTAssertTrue(store.statusIsFresh); XCTAssertNil(store.currentTaskIdentity)
        store.disconnect()
    }
    private func phoneWarning(job: Int = 37, error: Int = 0x0300_8016, model: String = "O1C2", attr: Int = 0) -> Data {
        let raw: [String: Any] = ["command": "push_status", "msg": 0, "gcode_state": "PAUSE", "printer_type": model,
            "job_id": job, "gcode_file": "sample.gcode", "hms": [], "print_error": error, "job_attr": attr]
        return try! JSONSerialization.data(withJSONObject: ["print": raw])
    }

    // Report delivery, the identity-history lookup, and the user's response task
    // finish independently. Wait for the actual event without advancing fixture time.
    private func waitForPhoneAlertFixture(_ event: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !ready() {
            guard ContinuousClock.now < deadline else { throw StudioProblem.message("Timed out waiting for " + event) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testPhoneAlertRejectsClearedReraisedReplacedStaleAndDisconnectedWarnings() async throws {
        for change in ["cleared", "reraised", "job", "selection", "model", "laser", "expired", "disconnect"] {
            let receipts = H2CReceiptSource(h2cReceipt(100))
            let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed); transport.emit(.message(phoneWarning()))
            try await waitForPhoneAlertFixture("the initial warning before " + change) { store.currentPhoneAlert != nil }
            let binding = try XCTUnwrap(store.currentPhoneAlert?.binding)
            var selected = true
            let requests = transport.fullStatusRequests
            let result = Task { try await store.respondToPhoneAlert(.resume, for: binding, isSelected: { selected }) }
            defer { result.cancel() }
            try await waitForPhoneAlertFixture("the status refresh before " + change) { transport.fullStatusRequests > requests }
            XCTAssertTrue(transport.commands.isEmpty, change)
            fixture.clock.advance(1); receipts.set(h2cReceipt(101))
            switch change {
            case "cleared": transport.emit(.message(phoneWarning(error: 0)))
            case "reraised":
                transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"print_error":0}}"#)))
                transport.emit(.message(phoneWarning()))
            case "job": transport.emit(.message(phoneWarning(job: 38)))
            case "selection": selected = false; transport.emit(.message(phoneWarning()))
            case "model": transport.emit(.message(phoneWarning(model: "N2S")))
            case "laser": transport.emit(.message(phoneWarning(attr: 32)))
            case "expired": fixture.clock.advance(16)
            default: store.disconnect()
            }
            if change != "expired" && change != "disconnect" {
                try await waitForPhoneAlertFixture("the changed report for " + change) {
                    store.latestJobObservation?.receipt.receivedUptime == 101
                }
            }
            do { try await result.value; XCTFail(change) } catch { XCTAssertTrue(transport.commands.isEmpty, change) }
            store.disconnect()
        }
    }

    func testPhoneAlertFiltersUnsafeOrUnboundResponses() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        let cases: [(Int, [StudioPhoneAlertResponse])] = [(0x0300_8044, []), (0x0300_8003, [.stop]), (0x0300_800A, [.resume])]
        for (error, replies) in cases {
            transport.emit(.message(phoneWarning(error: error)))
            try await waitForPhoneAlertFixture("the warning to filter") { store.currentPhoneAlert?.binding.error == error }
            XCTAssertEqual(store.phoneAlertResponses, replies)
        }
        transport.emit(.message(phoneWarning(job: 0)))
        try await waitForPhoneAlertFixture("the anonymous job to invalidate the warning") { store.currentPhoneAlert == nil }
        XCTAssertNil(store.currentPhoneAlert); XCTAssertTrue(transport.commands.isEmpty)
        store.disconnect()
    }

    func testPhoneAlertRejectsConflictingVersionDuringConfirmationOnBothRoutes() async throws {
        for remote in [false, true] {
            let receipts = H2CReceiptSource(h2cReceipt(100))
            let fixture = DeviceStoreFixture(receiptClock: { receipts.read() })
            fixture.usesRemoteAccess = remote
            let store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed); transport.emit(.message(phoneWarning()))
            try await waitForPhoneAlertFixture("the verified H2C warning") { store.currentPhoneAlert != nil }
            let binding = try XCTUnwrap(store.currentPhoneAlert?.binding)
            XCTAssertEqual(store.phoneAlertResponses, [.resume, .stop])
            let response: StudioPhoneAlertResponse = remote ? .stop : .resume
            let requests = transport.fullStatusRequests
            let result = Task { try await store.respondToPhoneAlert(response, for: binding, isSelected: { true }) }
            defer { result.cancel() }
            try await waitForPhoneAlertFixture("the confirmation refresh") { transport.fullStatusRequests > requests }
            fixture.clock.advance(1); receipts.set(h2cReceipt(101))
            transport.emit(.message(json(StudioDeviceUIFixture.a1MiniProjects)))
            transport.emit(.message(phoneWarning()))
            try await waitForPhoneAlertFixture("the repeated warning after conflicting version evidence") {
                store.latestJobObservation?.receipt.receivedUptime == 101
            }
            XCTAssertEqual(store.currentPhoneAlert?.binding, binding, "The warning alone still matches")
            XCTAssertNil(store.snapshot?.productName)
            XCTAssertEqual(store.observedPrinterSyncInventory?.modelConflict, true)
            XCTAssertFalse(store.alertDictionary.isLoaded)
            XCTAssertTrue(store.phoneAlertResponses.isEmpty)
            do {
                try await result.value
                XCTFail("Conflicting printer identity must cancel the pending response")
            } catch {
                XCTAssertNil(store.lastPhoneAlertAttempt)
                XCTAssertTrue(transport.commands.isEmpty)
            }
            store.disconnect()
        }
    }

    func testPhoneAlertRechecksAndRequiresCorrelatedSuccessOnBothRoutes() async throws {
        for remote in [false, true] {
            let receipts = H2CReceiptSource(h2cReceipt(100))
            let fixture = DeviceStoreFixture(receiptClock: { receipts.read() })
            fixture.usesRemoteAccess = remote
            let store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed); transport.emit(.message(phoneWarning()))
            try await waitForPhoneAlertFixture("the initial job-bound warning") { store.currentPhoneAlert != nil }
            let binding = try XCTUnwrap(store.currentPhoneAlert?.binding)
            XCTAssertEqual(store.phoneAlertResponses, [.resume, .stop])
            let response: StudioPhoneAlertResponse = remote ? .stop : .resume
            let requests = transport.fullStatusRequests
            let result = Task { try await store.respondToPhoneAlert(response, for: binding, isSelected: { true }) }
            defer { result.cancel() }
            try await waitForPhoneAlertFixture("the response's fresh status request") { transport.fullStatusRequests > requests }
            XCTAssertTrue(transport.commands.isEmpty)
            fixture.clock.advance(1); receipts.set(h2cReceipt(101))
            transport.emit(.message(phoneWarning()))
            try await waitForPhoneAlertFixture("the command after the fresh report") { !transport.commands.isEmpty }
            let frame = try XCTUnwrap(transport.commands.first)
            let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: [String: String]])
            let sent = try XCTUnwrap(envelope["print"]), seq = try XCTUnwrap(sent["sequence_id"])
            XCTAssertEqual(sent["command"], response.rawValue); XCTAssertEqual(sent["err"], String(binding.error))
            XCTAssertEqual(sent["job_id"], "37"); XCTAssertEqual(sent["param"], "reserve")
            func reply(_ command: String, _ sequence: String, _ result: String) throws -> Data {
                try JSONSerialization.data(withJSONObject: ["print": ["sequence_id": sequence, "command": command,
                    "result": result, "job_id": binding.jobID, "err": String(binding.error)]])
            }
            transport.emit(.delivery(sequence: seq, acknowledged: true))
            transport.emit(.message(try reply("pause", seq, "success")))
            transport.emit(.message(try reply(response.rawValue, "unrelated", "success")))
            await drainCallbacks()
            XCTAssertEqual(store.controlCommandInFlight, response.rawValue)
            transport.emit(.message(try reply(response.rawValue, seq, remote ? "unknown" : "success")))
            do { try await result.value; XCTAssertFalse(remote) } catch { XCTAssertTrue(remote, error.localizedDescription) }
            XCTAssertEqual(transport.commands.count, 1)
            do {
                try await store.respondToPhoneAlert(response, for: binding, isSelected: { true })
                XCTFail("Duplicate response")
            } catch { XCTAssertEqual(transport.commands.count, 1) }
            store.disconnect()
            // A broken session must not grant another response for the very
            // same warning, including when the previous reply was uncertain.
            fixture.clock.advance(1); receipts.set(h2cReceipt(102))
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let replacement = try XCTUnwrap(fixture.transports.last)
            replacement.emit(.subscribed); replacement.emit(.message(phoneWarning()))
            try await waitForPhoneAlertFixture("the repeated warning after reconnect") {
                guard let current = store.currentPhoneAlert else { return false }
                return current.binding.session != binding.session
            }
            let repeated = try XCTUnwrap(store.currentPhoneAlert?.binding)
            XCTAssertEqual(repeated.occurrence, binding.occurrence)
            XCTAssertEqual(store.lastPhoneAlertAttempt, repeated.occurrence)
            do {
                try await store.respondToPhoneAlert(response, for: repeated, isSelected: { true })
                XCTFail("A reconnect must not enable a second command")
            } catch { XCTAssertTrue(replacement.commands.isEmpty) }
            fixture.clock.advance(1); receipts.set(h2cReceipt(103))
            replacement.emit(.message(phoneWarning(error: 0)))
            try await waitForPhoneAlertFixture("the full report clearing the warning") { store.currentPhoneAlert == nil }
            fixture.clock.advance(1); receipts.set(h2cReceipt(104))
            replacement.emit(.message(phoneWarning()))
            try await waitForPhoneAlertFixture("a newly raised warning") { store.currentPhoneAlert != nil }
            XCTAssertNotEqual(store.currentPhoneAlert?.binding.occurrence, repeated.occurrence)
            XCTAssertTrue(replacement.commands.isEmpty)
            store.disconnect()
        }
    }

    private func stopReport(state: String = "PAUSE", task: String = "41027") -> Data {
        json(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","job_id":"0","task_id":"\#(task)","subtask_id":"0","gcode_state":"\#(state)","gcode_file":"bracket.gcode","subtask_name":"Synthetic bracket","mc_percent":0,"total_layer_num":70,"stg_cur":13,"hms":[{"attr":1,"code":2},{"attr":2,"code":3}]}}"#)
    }

    func testStopRecoversPausedH2CAwayAndDirectWithoutReplaying() async throws {
        for away in [true, false] {
            let receipts = H2CReceiptSource(h2cReceipt(100))
            let fixture = DeviceStoreFixture(receiptClock: { receipts.read() })
            fixture.usesRemoteAccess = away
            let store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.message(stopReport())); await drainCallbacks()
            XCTAssertNil(store.currentStopTarget)
            transport.emit(.subscribed); transport.emit(.message(stopReport(state: "RUNNING"))); await drainCallbacks()
            XCTAssertEqual(store.connectionUsesRemoteAccess, away)
            let running = try XCTUnwrap(store.currentStopTarget)
            fixture.clock.advance(1); receipts.set(h2cReceipt(101))
            let pause = json(#"{"print":{"command":"push_status","msg":1,"gcode_state":"PAUSE"}}"#)
            transport.emit(.message(pause)); await drainCallbacks()
            XCTAssertNil(store.currentStopTarget)
            XCTAssertEqual(transport.fullStatusRequests, 1)
            fixture.clock.advance(1); receipts.set(h2cReceipt(102))
            transport.emit(.message(stopReport())); await drainCallbacks()
            let target = try XCTUnwrap(store.currentStopTarget)
            XCTAssertEqual(target.state, "PAUSE")
            XCTAssertEqual(store.snapshot?.progress, 0)
            XCTAssertEqual(store.snapshot?.totalLayers, 70)
            XCTAssertEqual(store.snapshot?.stage, 13)
            XCTAssertEqual(store.snapshot?.hms.count, 2)
            XCTAssertNil(store.currentTaskIdentity, "No new authority for other controls")
            XCTAssertNotEqual(target, running)
            XCTAssertTrue(transport.commands.isEmpty)
            let sent = Task { _ = try await store.stopConfirmedPrint(StudioPrintControlCommand.stop(), expected: target) }
            for _ in 0..<50 where transport.commands.isEmpty { await drainCallbacks() }
            let packet = try JSONDecoder().decode([String: [String: String]].self, from: XCTUnwrap(transport.commands.first))
            let seq = try XCTUnwrap(packet["print"]?["sequence_id"])
            XCTAssertEqual(packet, ["print": ["command": "stop", "param": "", "sequence_id": seq]])
            XCTAssertNil(store.currentStopTarget)
            transport.emit(.delivery(sequence: seq, acknowledged: true))
            transport.emit(.message(json(#"{"print":{"command":"stop","sequence_id":"wrong","result":"success"}}"#)))
            await drainCallbacks()
            XCTAssertNil(store.observedStoppedPrint)
            fixture.clock.advance(1); receipts.set(h2cReceipt(103))
            let terminal = stopReport(state: "FAILED")
            if away { transport.emit(.message(terminal)); await drainCallbacks(); XCTAssertNil(store.observedStoppedPrint) }
            transport.emit(.message(json(#"{"print":{"command":"stop","sequence_id":"\#(seq)","result":"success"}}"#)))
            try await sent.value
            if !away {
                XCTAssertNil(store.observedStoppedPrint)
                transport.emit(.message(terminal)); await drainCallbacks()
            }
            XCTAssertEqual(store.observedStoppedPrint, target)
            do {
                _ = try await store.stopConfirmedPrint(StudioPrintControlCommand.stop(), expected: target)
                XCTFail("A consumed confirmation must not publish twice")
            } catch { XCTAssertEqual(transport.commands.count, 1) }
            store.disconnect()
        }
    }

    func testStopRejectsReplacedExpiredAndReplayedOccurrences() async throws {
        for change in ["same file", "unknown", "partial", "conflict", "placeholder", "stopping", "replay", "expired",
                       "background", "reconnect", "selection", "terminal", "repeat"] {
            let receipts = H2CReceiptSource(h2cReceipt(100))
            let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            var transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed); transport.emit(.message(stopReport())); await drainCallbacks()
            let original = try XCTUnwrap(store.currentStopTarget)
            if change != "replay" { fixture.clock.advance(1); receipts.set(h2cReceipt(101)) }
            switch change {
            case "same file": transport.emit(.message(stopReport(task: "41028")))
            case "unknown": transport.emit(.message(stopReport(state: "UNKNOWN")))
            case "partial": transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"subtask_name":"Synthetic bracket","task_id":"41027","gcode_state":"PAUSE"}}"#)))
            case "conflict": transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"task_id":"41028"}}"#)))
            case "placeholder": transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"job_id":"0","task_id":"41027"}}"#)))
            case "stopping": transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"job":{"job_state":11}}}"#)))
            case "expired":
                fixture.clock.advance(14); store.checkFreshness()
                XCTAssertEqual(transport.fullStatusRequests, 1)
            case "background": store.sceneEnteredBackground()
            case "reconnect":
                store.disconnect()
                XCTAssertTrue(connect(store, to: printerA, code: codeA))
                transport = try XCTUnwrap(fixture.transports.last)
                transport.emit(.subscribed)
            case "selection": store.rotateStopConfirmation()
            case "terminal": transport.emit(.message(stopReport(state: "FINISH")))
            default: transport.emit(.message(stopReport()))
            }
            await drainCallbacks()
            if change == "repeat" {
                XCTAssertEqual(store.currentStopTarget, original, "A matching fresh report should not dismiss the question")
                store.disconnect(); continue
            }
            XCTAssertNotEqual(store.currentStopTarget, original, change)
            fixture.clock.advance(1); receipts.set(h2cReceipt(fixture.clock.uptime))
            transport.emit(.message(stopReport())); await drainCallbacks()
            if change != "background" { XCTAssertNotNil(store.currentStopTarget, change) }
            XCTAssertNotEqual(store.currentStopTarget, original, change)
            do {
                _ = try await store.stopConfirmedPrint(StudioPrintControlCommand.stop(), expected: original, timeout: 0.05)
                XCTFail(change)
            } catch { XCTAssertTrue(fixture.transports.allSatisfy { $0.commands.isEmpty }, change) }
            store.disconnect()
        }
    }

    func testStopPublicationFenceRejectsQueuedInvalidationAndPendingInput() async throws {
        for change in ["pending", "replacement", "selection", "background", "expiry", "gate", "disconnect"] {
            let receipts = H2CReceiptSource(h2cReceipt(100))
            let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed); transport.emit(.message(stopReport())); await drainCallbacks()
            let target = try XCTUnwrap(store.currentStopTarget)
            transport.holdStop = true
            let sent = Task {
                _ = try await store.stopConfirmedPrint(StudioPrintControlCommand.stop(), expected: target, timeout: 30)
            }
            for _ in 0..<50 where transport.queuedStop == nil { await drainCallbacks() }
            let release = try XCTUnwrap(transport.queuedStop)
            fixture.clock.advance(1); receipts.set(h2cReceipt(101))
            switch change {
            case "pending":
                // The callback has arrived, but its batch cannot run on the
                // main actor before we release the transport below.
                transport.emit(.message(stopReport(task: "41028")))
            case "replacement":
                transport.emit(.message(stopReport(task: "41028")))
                fixture.clock.advance(1); receipts.set(h2cReceipt(102))
                transport.emit(.message(stopReport())); await drainCallbacks()
            case "selection": store.rotateStopConfirmation()
            case "background": store.sceneEnteredBackground()
            case "expiry": fixture.clock.advance(14); receipts.set(h2cReceipt(115))
            case "gate":
                transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"job":{"job_state":11}}}"#)))
                await drainCallbacks()
            default: store.disconnect()
            }
            release()
            do { try await sent.value; XCTFail("Queue sent a retired Stop: " + change) } catch {}
            XCTAssertTrue(transport.commands.isEmpty, change)
            store.disconnect()
        }
    }

    func testStopPrePublicationStatusAndReplyCannotRearmOrConfirm() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(stopReport())); await drainCallbacks()
        let target = try XCTUnwrap(store.currentStopTarget)
        fixture.clock.advance(1); receipts.set(h2cReceipt(101))
        transport.holdStop = true
        let sent = Task { _ = try await store.stopConfirmedPrint(StudioPrintControlCommand.stop(), expected: target) }
        for _ in 0..<50 where transport.queuedStop == nil { await drainCallbacks() }
        let release = try XCTUnwrap(transport.queuedStop)
        fixture.clock.advance(2); receipts.set(h2cReceipt(103))
        release()
        let packet = try JSONDecoder().decode([String: [String: String]].self, from: XCTUnwrap(transport.commands.first))
        let sequence = try XCTUnwrap(packet["print"]?["sequence_id"])
        let reply = json(#"{"print":{"command":"stop","sequence_id":"\#(sequence)","result":"success"}}"#)
        // Both callbacks are older than actual publication, but newer than the tap.
        receipts.set(h2cReceipt(102))
        transport.emit(.message(stopReport())); transport.emit(.message(reply)); await drainCallbacks()
        XCTAssertTrue(store.waitingForStop)
        XCTAssertNil(store.currentStopTarget)
        XCTAssertEqual(store.controlCommandInFlight, "stop")
        fixture.clock.advance(1); receipts.set(h2cReceipt(104))
        transport.emit(.message(stopReport(state: "FAILED"))); await drainCallbacks()
        XCTAssertNil(store.observedStoppedPrint)
        fixture.clock.advance(1); receipts.set(h2cReceipt(105))
        transport.emit(.message(reply)); try await sent.value
        XCTAssertEqual(store.observedStoppedPrint, target)
        release()
        XCTAssertEqual(transport.commands.count, 1, "A spent permit cannot publish twice")
        store.disconnect()
    }

    func testStopNeedsSameJobTerminalAfterDispatchAndSuccessfulReply() async throws {
        for change in ["other task", "idle", "finished", "unidentified", "timeout", "late", "conflicting reply"] {
            let receipts = H2CReceiptSource(h2cReceipt(100))
            let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed); transport.emit(.message(stopReport())); await drainCallbacks()
            let target = try XCTUnwrap(store.currentStopTarget)
            let sent = Task {
                _ = try await store.stopConfirmedPrint(StudioPrintControlCommand.stop(), expected: target,
                                                       timeout: change == "timeout" ? 0.15 : 10)
            }
            for _ in 0..<50 where transport.commands.isEmpty { await drainCallbacks() }
            let packet = try JSONDecoder().decode([String: [String: String]].self, from: XCTUnwrap(transport.commands.first))
            let seq = try XCTUnwrap(packet["print"]?["sequence_id"])
            transport.emit(.delivery(sequence: seq, acknowledged: true))
            let reply = json(#"{"print":{"command":"stop","sequence_id":"\#(seq)","result":"success"}}"#)
            if change != "timeout" {
                fixture.clock.advance(1); receipts.set(h2cReceipt(101))
            }
            if change == "conflicting reply" {
                transport.emit(.message(json(#"{"print":{"command":"stop","sequence_id":"\#(seq)","result":"success","task_id":"9"}}"#)))
            } else if change != "timeout" { transport.emit(.message(reply)) }
            do {
                try await sent.value
                XCTAssertFalse(["timeout", "conflicting reply"].contains(change))
            } catch {
                XCTAssertEqual(error as? StudioFilamentCommandError,
                               change == "timeout" ? .receivedUnconfirmed : .unconfirmed)
            }
            XCTAssertNil(store.observedStoppedPrint)
            fixture.clock.advance(change == "late" ? 31 : 1); receipts.set(h2cReceipt(fixture.clock.uptime))
            if change == "timeout" { transport.emit(.message(reply)) }
            switch change {
            case "other task": transport.emit(.message(stopReport(state: "FAILED", task: "41028")))
            case "idle": transport.emit(.message(stopReport(state: "IDLE")))
            case "finished": transport.emit(.message(stopReport(state: "FINISH")))
            case "unidentified": transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"gcode_state":"FAILED"}}"#)))
            default: transport.emit(.message(stopReport(state: "FAILED")))
            }
            await drainCallbacks()
            XCTAssertNil(store.observedStoppedPrint, change)
            XCTAssertEqual(transport.commands.count, 1)
            store.disconnect()
        }
    }

    func testStopManualRecheckOnlyReadsAndThrottleSurvivesMissingIdentity() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(stopReport(task: "0"))); await drainCallbacks()
        XCTAssertNil(store.currentStopTarget)
        store.recheckStopIdentity(); store.recheckStopIdentity()
        XCTAssertEqual(transport.fullStatusRequests, 1)
        fixture.clock.advance(1); receipts.set(h2cReceipt(101))
        transport.emit(.message(stopReport(task: "0"))); await drainCallbacks()
        XCTAssertTrue(store.checkingStopIdentity)
        store.recheckStopIdentity()
        XCTAssertEqual(transport.fullStatusRequests, 1)
        fixture.clock.advance(5); receipts.set(h2cReceipt(106)); store.checkFreshness()
        XCTAssertFalse(store.checkingStopIdentity)
        store.recheckStopIdentity()
        XCTAssertEqual(transport.fullStatusRequests, 2)
        transport.emit(.message(stopReport())); await drainCallbacks()
        XCTAssertNotNil(store.currentStopTarget)
        XCTAssertTrue(transport.commands.isEmpty)
        store.disconnect()
    }

    func testStopConfirmationCannotFollowAnotherRunningJobOrAnUnidentifiedReport() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        let old = json(#"{"print":{"command":"push_status","msg":0,"job_id":31,"gcode_file":"shared.gcode","gcode_state":"RUNNING"}}"#)
        transport.emit(.message(old)); await drainCallbacks()
        let original = try XCTUnwrap(store.currentStopTarget)
        let baseline = transport.commands.count
        for report in [#"{"print":{"command":"push_status","msg":0,"job_id":32,"gcode_file":"shared.gcode","gcode_state":"RUNNING"}}"#,
                       #"{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING"}}"#] {
            transport.emit(.message(json(report))); await drainCallbacks()
            do {
                _ = try await store.stopConfirmedPrint(["command": "stop"], expected: original)
                XCTFail("A replaced or unidentifiable print must not be stopped")
            } catch { XCTAssertEqual(error.localizedDescription, "The print changed. Nothing was sent.") }
            XCTAssertEqual(transport.commands.count, baseline)
        }
        store.disconnect()
    }

    func testCurrentTaskRetiresOnMalformedReportAndBackground() async throws {
        let fixture = DeviceStoreFixture(receipt:h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store,to:printerA,code:codeA)); let transport = try XCTUnwrap(fixture.transports.first)
        let report = json(#"{"print":{"command":"push_status","msg":0,"task_id":"task-a","gcode_file":"unique.gcode","gcode_state":"RUNNING"}}"#)
        transport.emit(.subscribed); transport.emit(.message(report)); await drainCallbacks(); XCTAssertNotNil(store.currentTaskIdentity)
        transport.emit(.message(Data("malformed".utf8))); await drainCallbacks(); XCTAssertNil(store.currentTaskIdentity)
        transport.emit(.message(report)); await drainCallbacks(); XCTAssertNotNil(store.currentTaskIdentity)
        store.enteredBackground(); XCTAssertNil(store.currentTaskIdentity)
        store.disconnect()
    }
    func testControlFollowupRefreshesPartialStateOnSameTransportButNeverAnotherConnection() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        let running = json(#"{"print":{"command":"push_status","msg":0,"job_id":123,"task_id":"task-a","gcode_file":"unique.gcode","gcode_state":"RUNNING"}}"#)
        transport.emit(.subscribed); transport.emit(.message(running)); await drainCallbacks()
        let original = try XCTUnwrap(store.currentTaskIdentity)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"gcode_state":"PAUSE"}}"#)))
        await drainCallbacks(); XCTAssertNil(store.currentTaskIdentity)
        let before = transport.fullStatusRequests
        store.refreshTaskStatus(after: original)
        XCTAssertEqual(transport.fullStatusRequests, before + 1)
        let paused = json(#"{"print":{"command":"push_status","msg":0,"job_id":123,"task_id":"task-a","gcode_file":"unique.gcode","gcode_state":"PAUSE"}}"#)
        transport.emit(.message(paused)); await drainCallbacks()
        XCTAssertEqual(store.currentTaskIdentity?.state, "PAUSE")
        store.enteredBackground(); store.refreshTaskStatus(after: original)
        XCTAssertEqual(transport.fullStatusRequests, before + 1)
        store.enteredForeground()
        let reconnected = try XCTUnwrap(fixture.transports.last)
        reconnected.emit(.subscribed); reconnected.emit(.message(running)); await drainCallbacks()
        let reconnectRequests = reconnected.fullStatusRequests
        store.refreshTaskStatus(after: original)
        XCTAssertEqual(reconnected.fullStatusRequests, reconnectRequests)
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        let other = try XCTUnwrap(fixture.transports.last)
        other.emit(.subscribed); other.emit(.message(running)); await drainCallbacks()
        let otherRequests = other.fullStatusRequests
        store.refreshTaskStatus(after: original)
        XCTAssertEqual(other.fullStatusRequests, otherRequests)
        store.disconnect()
    }
}

extension StudioDeviceStoreTests {
    func testAllPrinterModelsOnDirectAndCompanionTelemetry() async throws {
        let cases = StudioPrinterAcceptanceCases.catalog + [("Bambu Lab N8", "N8")]
        XCTAssertEqual(Set(StudioPrinterAcceptanceCases.catalog.filter { StudioRackPrinter(code: $0.code) == nil }.map(\.model)),
                       StudioPrinterIdentityPolicy.products)
        for (model, code) in cases {
            for remote in [false, true] {
                let route = remote ? "Companion relay" : "Direct"
                let context = "\(model) [\(code)] \(route)"
                let fixture = DeviceStoreFixture(receipt: h2cReceipt(100))
                fixture.usesRemoteAccess = remote
                let store = fixture.store
                XCTAssertTrue(connect(store, to: printerA, code: codeA), context)
                let transport = try XCTUnwrap(fixture.transports.first)
                transport.emit(.subscribed)
                transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": [
                    "command": "push_status", "msg": 0, "printer_type": code, "gcode_state": "IDLE", "bed_temper": 25
                ]])))
                await drainCallbacks()
                XCTAssertTrue(store.statusIsFresh, context)
                XCTAssertEqual(store.connectionUsesRemoteAccess, remote, context)
                XCTAssertEqual(store.snapshot?.printerModel, code, context)
                XCTAssertEqual(store.reportedSetupModel, model, context)
                let state: StudioPrinterIdentityPolicy.State = StudioRackPrinter(code: code) != nil ? .unsupported :
                    (code == "N8" ? .monitoring : .supported)
                XCTAssertEqual(store.printerIdentity, state, context)
                if state == .supported { await settleDeviceIdentityFixture(store) }
                XCTAssertEqual(store.projectPrinterModel, state == .supported ? model : nil, context)
                XCTAssertNil(store.localPrintAccess(), "A status callback alone cannot qualify FTPS: " + context)
                XCTAssertThrowsError(try StudioDirectFileSender(device: store), context)
                XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: genericSyncCatalog()), context)
                // A non-empty chain represents the already verified session at this
                // seam. Construct the sender only. Its TLS and transfer code never runs.
                transport.verifiedCertificateChain = [Data([1])]
                let sender: StudioDirectFileSender?
                if !remote && state == .supported {
                    await waitForPositiveFixtureHistory(store)
                    sender = try StudioDirectFileSender(device: store)
                    XCTAssertTrue(sender?.isCurrent() == true, context)
                } else {
                    XCTAssertThrowsError(try StudioDirectFileSender(device: store), context)
                    sender = nil
                }
                let spool: [String: Any] = ["id": "255", "tray_type": "PLA", "remain": 0]
                for field in ["vt_tray", "vir_slot"] {
                    let spoolValue: Any = field == "vir_slot" ? [spool] : spool
                    transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": [
                        "command": "push_status", "msg": 1, field: spoolValue
                    ]])))
                    await drainCallbacks()
                    let reported = try XCTUnwrap(store.snapshot?.externalSpools.first, context)
                    XCTAssertEqual(reported.externalPhysicalExtruderID, 0, context)
                    XCTAssertNil(reported.isPresent, context)
                    XCTAssertNil(reported.remainingPercent, context)
                    XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: genericSyncCatalog()), context)
                }
                if state == .supported {
                    let conflictingProduct = code == "O1C2" ? "Bambu Lab P1S" : "Bambu Lab H2C"
                    transport.emit(.message(try JSONSerialization.data(withJSONObject: ["info": [
                        "command": "get_version", "module": [["name": "ota", "product_name": conflictingProduct]]
                    ]])))
                    await drainCallbacks()
                    XCTAssertNil(store.reportedSetupModel, context)
                    XCTAssertNil(store.projectPrinterModel, context)
                    if let sender { XCTAssertFalse(sender.isCurrent(), context) }
                    transport.emit(.message(Data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.07.02.00"}]}}"#.utf8)))
                    await drainCallbacks()
                    XCTAssertNil(store.reportedSetupModel, context)
                    XCTAssertNil(store.projectPrinterModel, context)
                    if let sender { XCTAssertFalse(sender.isCurrent(), context) }
                }
                fixture.clock.advance(31)
                store.checkFreshness()
                XCTAssertFalse(store.statusIsFresh, context)
                XCTAssertNil(store.reportedSetupModel, context)
                if let sender { XCTAssertFalse(sender.isCurrent(), context) }
                XCTAssertThrowsError(try StudioDirectFileSender(device: store), context)
                XCTAssertTrue(transport.commands.isEmpty, context)
                store.disconnect()
                print("ALL_PRINTERS_STATUS \(code) \(route), identity, external spool isolation and expiry")
            }
        }
    }

    func testAllModelRoutesExerciseLoadedPartialAndExternalOnlyAMS() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await project.start()
        XCTAssertNil(project.error)

        for (model, code) in StudioPrinterAcceptanceCases.catalog + [("Bambu Lab N8", "N8")] {
            let type: Int
            let binding: Int
            switch code {
            case "N1", "N2S": (type, binding) = (2, 0)
            case "N6": (type, binding) = (3, 14) // Unresolved track switch in the redacted X2D report.
            case "O1D", "O1E": (type, binding) = (3, 1)
            case "O1C2", "N7", "N9", "O1S": (type, binding) = (3, 0)
            default: (type, binding) = (1, 0)
            }
            let preset = project.catalog.printers.first { $0.name == model + " 0.4 nozzle" && $0.system == true }
            let tools = preset?.physicalExtruderMap ?? [0]
            let loaded: [String: Any] = ["ams_exist_bits": "1", "tray_exist_bits": "8", "ams": [
                ["id": "0", "info": String(format: "%x%02x", binding, type),
                 "tray": [["id": "3", "tray_type": "PLA", "tray_info_idx": "GFA00", "tray_color": "FF0000FF"]]]
            ]]
            let empty: [String: Any] = ["ams_exist_bits": "0", "tray_exist_bits": "0", "ams": []]
            let partial = loaded.merging(["tray_exist_bits": "c"]) { _, value in value }
            for remote in [false, true] {
                let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)); fixture.usesRemoteAccess = remote
                let store = fixture.store
                XCTAssertTrue(connect(store, to: printerA, code: codeA), code)
                defer { store.disconnect() }
                let transport = try XCTUnwrap(fixture.transports.first)
                transport.emit(.subscribed)
                func report(_ inventory: [String: Any]) async throws {
                    let fields: [String: Any] = ["command": "push_status", "msg": 0, "gcode_state": "IDLE",
                        "printer_type": code, "fun": "1000000000000000", "nozzle_diameter": "0.4", "ams": inventory,
                        "device": ["extruder": ["state": 2, "info": tools.map { ["id": $0] }]],
                        "vir_slot": [["id": "255", "tray_type": "PLA", "tray_color": "FFFFFFFF"]]]
                    transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": fields])))
                    await drainCallbacks()
                }
                func inventory() throws -> StudioPrinterSyncInventory {
                    try store.printerSyncInventory(.filaments, catalog: project.catalog)
                }
                let unsupported = code == "N8" || StudioRackPrinter(code: code) != nil
                let unresolved = code == "N6"
                try await report(loaded)
                XCTAssertEqual(store.snapshot?.printerModel, code)
                XCTAssertEqual(store.connectionUsesRemoteAccess, remote)
                var mapping = "blocked"
                if unsupported || unresolved {
                    XCTAssertThrowsError(try inventory(), code)
                } else {
                    let observed = try inventory()
                    XCTAssertEqual(observed.model, model)
                    XCTAssertEqual(observed.slots.map(\.id), ["0:3"], code)
                    XCTAssertEqual(observed.slots.map(\.physicalExtruderID), [binding], code)
                    XCTAssertEqual(observed.slots.map(\.material), ["PLA"], code)
                    let expectedLogical = try XCTUnwrap(tools.firstIndex(of: binding), code) + 1
                    XCTAssertEqual(observed.slots.map(\.logicalExtruder), [expectedLogical], code)
                    mapping = "0:3:tool\(expectedLogical)"
                }
                try await report(partial)
                // H2C uses its separately qualified inventory parser. Its
                // partial case is covered by the H2C-specific regression tests.
                if code != "O1C2" { XCTAssertThrowsError(try inventory(), code) }
                try await report(empty)
                if unsupported { XCTAssertThrowsError(try inventory(), code) }
                else { XCTAssertTrue(try inventory().slots.isEmpty, code) }
                fixture.clock.advance(31)
                store.checkFreshness()
                XCTAssertThrowsError(try inventory(), code)
                XCTAssertTrue(transport.commands.isEmpty, code)
                print("SIM_AMS \(code) \(remote ? "companion" : "direct") \(mapping) \(code == "O1C2" ? "separateH2cPartial" : "partialBlocked") \(unsupported ? "inventoryGated" : "externalIsolated") staleBlocked")
            }
        }
    }

    private func genericSyncCatalog(model: String = "Bambu Lab A1 mini", physicalExtruders: [Int] = [0]) -> ProfileCatalogState {
        var state = ProfileCatalogState()
        let capabilities = physicalExtruders.indices.map { index in
            StudioNozzleCapability(logicalExtruder: index + 1, maximumCount: 1, defaultVolumeType: 0,
                flows: [.init(value: 0, label: "Standard", variant: "Direct Drive Standard")])
        }
        state.printers = [StudioPreset(name: model + " 0.4 nozzle", alias: "", compatible: true,
            nozzleCount: physicalExtruders.count, system: true, printerModel: model,
            nozzleDiameters: physicalExtruders.map { _ in 0.4 }, nozzleCapabilities: capabilities,
            physicalExtruderMap: physicalExtruders)]
        return state
    }

    func testCapturedX2DSwitchTraysStayVisibleWithoutInventingToolMappingOnEitherRoute() async throws {
        // Allowlisted fields from ioBroker.bambulab #258. The capture does
        // not contain an exact printer_type. No model or spool IDs unique
        // to the reporting installation are carried into the replay.
        let captured = #"""
        {"command":"push_status","msg":0,"gcode_state":"FINISH","nozzle_diameter":"0.4","nozzle_type":"HS01",
         "device":{"extruder":{"state":274,"info":[{"id":0,"stat":0},{"id":1,"stat":0}]},
                   "nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS01","stat":0},{"id":1,"diameter":0.4,"type":"HS01","stat":0}]},
                   "fila_switch":{"in":[-1,-1],"out":[0,1],"stat":0}},
         "ams":{"ams_exist_bits":"3","tray_exist_bits":"ff","ams":[
           {"id":"0","info":"10001E03","tray":[{"id":"0","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"545454FF"},
             {"id":"1","tray_type":"ASA","tray_info_idx":"GFB01","tray_color":"8A949EFF"},
             {"id":"2","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"FFFFFFFF"},
             {"id":"3","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"00AE42FF"}]},
           {"id":"1","info":"11001E01","tray":[{"id":"0","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"FF9016FF"},
             {"id":"1","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"000000FF"},
             {"id":"2","tray_type":"TPU-AMS","tray_info_idx":"GFU02","tray_color":"000000FF"},
             {"id":"3","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"F4EE2AFF"}]}]},
         "vir_slot":[{"id":"254","tray_type":"","tray_color":"00000000"},{"id":"255","tray_type":"","tray_color":"00000000"}]}
        """#
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(captured.utf8)) as? [String: Any])
        var typed = wire
        typed["printer_type"] = "N6" // Synthetic identity at the test boundary only.
        let model = "Bambu Lab X2D"
        let catalog = genericSyncCatalog(model: model, physicalExtruders: [0, 1])
        for remote in [false, true] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100))
            fixture.usesRemoteAccess = remote
            let store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            defer { store.disconnect() }
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed)
            transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": wire])))
            await drainCallbacks()
            XCTAssertTrue(store.statusIsFresh)
            XCTAssertEqual(store.connectionUsesRemoteAccess, remote)
            XCTAssertNil(store.snapshot?.printerModel)
            XCTAssertEqual(store.snapshot?.ams.map(\.id), ["0", "1"])
            XCTAssertEqual(store.snapshot?.ams.flatMap(\.trays).filter { $0.isPresent == true }.count, 8)
            XCTAssertEqual(store.snapshot?.nozzles.map(\.id), [0, 1])
            XCTAssertEqual(store.snapshot?.nozzles.map(\.diameter), [0.4, 0.4])
            XCTAssertEqual(store.snapshot?.filamentTrackSwitch?.outputs, [0, 1])
            XCTAssertEqual(store.snapshot?.externalSpools.map(\.id), ["254", "255"])
            XCTAssertTrue(store.snapshot?.externalSpools.allSatisfy { $0.isPresent == nil } == true)
            XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog)) { error in
                guard case StudioPrinterSyncError.unsupportedModel = error else { return XCTFail("\(error)") }
            }

            transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": typed])))
            await drainCallbacks()
            XCTAssertEqual(store.snapshot?.printerModel, "N6")
            // The switch is reported, but neither AMS has one fixed physical
            // nozzle. Neither 0xE unit may inherit a side or become a spool proposal.
            XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog)) { error in
                guard case StudioPrinterSyncError.incomplete(let field) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(["nozzle binding for AMS unit 0", "nozzle binding for AMS unit 1"].contains(field), field)
            }
            await settleDeviceIdentityFixture(store)
            XCTAssertEqual(store.projectPrinterModel, "Bambu Lab X2D")
            XCTAssertTrue(transport.commands.isEmpty)
            print("X2D_CAPTURE \(remote ? "Companion relay" : "Direct"): eight spools, two switch outputs, no inferred nozzle mapping")
        }
    }

    func testA2LBothAMSNamespacesAndExternalOnlyAcrossRoutes() async throws {
        let name = "Bambu Lab A2L"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await project.start()
        XCTAssertNil(project.error)
        let catalog = project.catalog
        let preset = try XCTUnwrap(catalog.printers.first { $0.system == true && $0.name == name + " 0.4 nozzle" })
        XCTAssertEqual(preset.printerModel, name)
        XCTAssertEqual(preset.nozzleDiameters, [0.4])
        XCTAssertEqual(preset.physicalExtruderMap, [0])

        // The vendor parser assigns bits 0 and 12 to these units and bits
        // 2 and 26 to their third trays. The IDs and materials are separate
        // even though both feed the same physical nozzle. Synthetic report.
        let pro = #"{"id":"0","info":"40000003","tray":[{"id":"2","tray_type":"PETG","tray_info_idx":"GFG00","tray_color":"000000FF"}]}"#
        let lite = #"{"id":"16","info":"005","tray":[{"id":"2","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"FF0000FF"}]}"#
        let report = #"""
        {"print":{"command":"push_status","msg":0,"printer_type":"N9","gcode_state":"IDLE","nozzle_diameter":"0.4",
         "ams":INVENTORY,"vir_slot":[{"id":"255","tray_type":"PLA","tray_color":"FFFFFFFF","remain":0}]}}
        """#
        let mixed = #"{"ams_exist_bits":"1001","tray_exist_bits":"4000004","ams":[\#(pro),\#(lite)]}"#
        let alias = lite.replacingOccurrences(of: #""id":"16""#, with: #""id":"17""#)
        let ambiguous = #"{"ams_exist_bits":"1001","tray_exist_bits":"4000004","ams":[\#(pro),\#(lite),\#(alias)]}"#
        let externalOnly = #"{"ams_exist_bits":"0","tray_exist_bits":"0","ams":[]}"#
        for remote in [false, true] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)); fixture.usesRemoteAccess = remote
            let store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            defer { store.disconnect() }
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed)
            func emitInventory(_ inventory: String) async {
                transport.emit(.message(Data(report.replacingOccurrences(of: "INVENTORY", with: inventory).utf8)))
                await drainCallbacks()
            }
            await emitInventory(mixed)
            XCTAssertTrue(store.statusIsFresh)
            XCTAssertEqual(store.connectionUsesRemoteAccess, remote)
            XCTAssertEqual(store.snapshot?.printerModel, "N9")
            XCTAssertEqual(store.snapshot?.ams.map(\.id), ["0", "16"])
            XCTAssertEqual(store.snapshot?.ams.map(\.typeCode), [3, 5])
            let spools = try store.printerSyncInventory(.filaments, catalog: catalog)
            XCTAssertEqual(spools.model, name)
            XCTAssertEqual(spools.slots.map(\.id), ["0:2", "16:2"])
            XCTAssertEqual(spools.slots.map(\.material), ["PETG", "PLA"])
            XCTAssertEqual(spools.slots.map(\.physicalExtruderID), [0, 0])
            XCTAssertEqual(spools.slots.map(\.logicalExtruder), [1, 1])

            await emitInventory(ambiguous)
            XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog)) { error in
                guard case StudioPrinterSyncError.incomplete("AMS and spools") = error else { return XCTFail("\(error)") }
            }
            await emitInventory(externalOnly)
            XCTAssertTrue(try store.printerSyncInventory(.filaments, catalog: catalog).slots.isEmpty)
            XCTAssertEqual(store.snapshot?.externalSpools.first?.id, "255")
            XCTAssertNil(store.snapshot?.externalSpools.first?.isPresent)
            XCTAssertNil(store.snapshot?.externalSpools.first?.remainingPercent)
            XCTAssertTrue(transport.commands.isEmpty)
            print("A2L_MIXED \(remote ? "Companion relay" : "Direct"): independent 0:2 and 16:2, alias rejected, external spool isolated")
        }
    }

    func testH2FamilyMapsAMSUnitsUsingBundledTopologyOnBothRoutes() async throws {
        // Allowlisted diagnostics from ha-bambulab #2254. The captured H2D
        // report has a matching OTA label but omits exact printer_type.
        let capturedH2D = #"""
        {"command":"push_status","msg":0,"gcode_state":"IDLE","nozzle_diameter":"0.4","nozzle_type":"HS01",
         "device":{"extruder":{"state":274,"info":[{"id":0,"stat":0},{"id":1,"stat":0}]},
                   "nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS01","stat":0},{"id":1,"diameter":0.4,"type":"HS01","stat":0}]}},
         "ams":{"ams_exist_bits":"11","tray_exist_bits":"1000f","ams":[
           {"id":"0","info":"51001103","tray":[{"id":"0","tray_type":"PETG","tray_info_idx":"GFG01","tray_color":"00000000"},
             {"id":"1","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"0086D6FF"},
             {"id":"2","tray_type":"PLA","tray_info_idx":"GFA10","tray_color":"AFB1AEFF"},
             {"id":"3","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"D1D3D5FF"}]},
           {"id":"128","info":"50002004","tray":[{"id":"0","tray_type":"PLA","tray_info_idx":"GFA01","tray_color":"DE4343FF"}]}]}}
        """#
        let h2dVersion = #"{"info":{"command":"get_version","module":[{"name":"ota","hw_ver":"N/A","product_name":"Bambu Lab H2D","sw_ver":"01.04.20.00"},{"name":"n3f/0","hw_ver":"N3F05","sw_ver":"05.00.22.22"},{"name":"n3s/128","hw_ver":"N3S05","sw_ver":"05.00.22.19"}]}}"#
        // H2D and H2D Pro inherit the same two-extruder physical order.
        // H2S has a single extruder. These report identities and the H2S
        // binding values below are synthetic, from the pinned vendor parser.
        let syntheticH2S = capturedH2D
            .replacingOccurrences(of: #""state":274,"info":[{"id":0,"stat":0},{"id":1,"stat":0}]"#,
                                  with: #""state":1,"info":[{"id":0,"stat":0}]"#)
            .replacingOccurrences(of: #",{"id":1,"diameter":0.4,"type":"HS01","stat":0}"#, with: "")
            .replacingOccurrences(of: "51001103", with: "51001003")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertNil(model.error)
        let catalog = model.catalog
        let cases = [("O1D", "Bambu Lab H2D", capturedH2D, [1, 0]),
                     ("O1E", "Bambu Lab H2D Pro", capturedH2D, [1, 0]),
                     ("O1S", "Bambu Lab H2S", syntheticH2S, [0])]
        for (code, name, report, physicalMap) in cases {
            let preset = try XCTUnwrap(catalog.printers.first { $0.system == true && $0.name == name + " 0.4 nozzle" })
            XCTAssertEqual(preset.printerModel, name)
            XCTAssertEqual(preset.physicalExtruderMap, physicalMap)
            XCTAssertEqual(preset.nozzleDiameters, physicalMap.map { _ in 0.4 })
            let untyped = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any])
            var typed = untyped
            typed["printer_type"] = code
            for remote in [false, true] {
                let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)); fixture.usesRemoteAccess = remote
                let store = fixture.store
                XCTAssertTrue(connect(store, to: printerA, code: codeA))
                defer { store.disconnect() }
                let transport = try XCTUnwrap(fixture.transports.first)
                transport.emit(.subscribed)
                if code == "O1D" {
                    transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": untyped])))
                    transport.emit(.message(Data(h2dVersion.utf8)))
                    await drainCallbacks()
                    XCTAssertTrue(store.statusIsFresh)
                    XCTAssertNil(store.snapshot?.printerModel)
                    XCTAssertEqual(store.snapshot?.productName, name)
                    XCTAssertEqual(store.snapshot?.ams.flatMap(\.trays).filter { $0.isPresent == true }.count, 5)
                    XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog)) { error in
                        guard case StudioPrinterSyncError.unsupportedModel = error else { return XCTFail("\(error)") }
                    }
                }
                transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": typed])))
                await drainCallbacks()
                XCTAssertEqual(store.connectionUsesRemoteAccess, remote)
                XCTAssertEqual(store.snapshot?.printerModel, code)
                XCTAssertEqual(store.snapshot?.ams.map(\.typeCode), [3, 4])
                XCTAssertEqual(store.snapshot?.ams.map(\.boundExtruderID), [physicalMap[0], 0])
                let hardware = try store.printerSyncInventory(.printer, catalog: catalog)
                XCTAssertEqual(hardware.nozzles.compactMap(\.id), physicalMap.sorted())
                let spools = try store.printerSyncInventory(.filaments, catalog: catalog)
                XCTAssertEqual(spools.model, name)
                XCTAssertEqual(spools.slots.map(\.id), ["0:0", "0:1", "0:2", "0:3", "128:0"])
                XCTAssertEqual(spools.slots.map(\.physicalExtruderID), [physicalMap[0], physicalMap[0], physicalMap[0], physicalMap[0], 0])
                XCTAssertEqual(spools.slots.map(\.logicalExtruder), [1, 1, 1, 1, physicalMap.count])
                XCTAssertEqual(spools.slots.first?.color, "#00000000", "A reported material and ID distinguish a configured tray from a cleared one")
                XCTAssertEqual(spools.slots.first?.material, "PETG")
                XCTAssertTrue(transport.commands.isEmpty)
                print("H2_AMS \(code) \(remote ? "Companion relay" : "Direct"): five spools against bundled \(physicalMap) tool order")
            }
        }
    }

    func testDirectPrintReadRequiresAnIdentifiedLocalSessionAndNeverChangesAuthority() async throws {
        for remote in [false, true] {
            for code in ["C12", "N7", "C11", "FUTURE", "version"] {
                let fixture = DeviceStoreFixture(receipt: h2cReceipt(100))
                fixture.usesRemoteAccess = remote
                let store = fixture.store
                XCTAssertTrue(connect(store, to: printerA, code: codeA))
                defer { store.disconnect() }
                let transport = try XCTUnwrap(fixture.transports.first)
                transport.emit(.subscribed)
                if code == "version" {
                    transport.emit(.message(Data(StudioDeviceUIFixture.p1sCapturedStatus.utf8)))
                    await drainCallbacks()
                    XCTAssertNil(store.directPrintReadSession)
                    transport.emit(.message(Data(StudioDeviceUIFixture.p1sCapturedVersion.utf8)))
                } else {
                    transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"\#(code)","gcode_state":"IDLE"}}"#.utf8)))
                }
                await drainCallbacks()
                await settleDeviceIdentityFixture(store)
                let expected = !remote && ["C12", "N7", "version"].contains(code)
                let session = store.activitySessionID
                let before = store.projectPrinterModel
                let reads = transport.fullStatusRequests
                XCTAssertNil(store.requestDirectPrintStatus(.review, session: UUID()))
                XCTAssertEqual(store.requestDirectPrintStatus(.review, session: session), expected ? .sent : nil, code)
                XCTAssertEqual(transport.fullStatusRequests, reads + (expected ? 1 : 0))
                XCTAssertEqual(store.projectPrinterModel, before)
                if code == "N7" {
                    transport.emit(.message(Data(StudioDeviceUIFixture.p1sCapturedVersion.utf8)))
                    await drainCallbacks()
                    XCTAssertEqual(store.observedPrinterSyncInventory?.modelConflict, true)
                    XCTAssertNil(store.requestDirectPrintStatus(.review, session: session))
                }
                store.disconnect()
                XCTAssertNil(store.requestDirectPrintStatus(.afterUpload, session: session))
                XCTAssertTrue(transport.commands.isEmpty)
            }
        }
    }

    func testCapturedP1SNeedsAuthenticatedBoardAndKeepsOriginalInventoryReceipt() async throws {
        let catalog = genericSyncCatalog(model: "Bambu Lab P1S")
        let productOnly = #"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab P1S"}]}}"#
        let wrongBoard = StudioDeviceUIFixture.p1sCapturedVersion.replacingOccurrences(of: "AP04", with: "AP05")
        for remote in [false, true] {
            for versionFirst in [false, true] {
                let receipts = H2CReceiptSource(h2cReceipt(100))
                let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }); fixture.usesRemoteAccess = remote
                let store = fixture.store
                XCTAssertTrue(connect(store, to: printerA, code: codeA))
                defer { store.disconnect() }
                let transport = try XCTUnwrap(fixture.transports.first)
                transport.emit(.subscribed)
                func emit(_ message: String) async {
                    transport.emit(.message(Data(message.utf8)))
                    await drainCallbacks()
                }
                if versionFirst {
                    await emit(StudioDeviceUIFixture.p1sCapturedVersion)
                    XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
                    fixture.clock.advance(1); receipts.set(h2cReceipt(101))
                    await emit(StudioDeviceUIFixture.p1sCapturedStatus)
                } else {
                    await emit(StudioDeviceUIFixture.p1sCapturedStatus)
                    for version in [productOnly, wrongBoard] {
                        await emit(version)
                        XCTAssertTrue(store.statusIsFresh)
                        XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
                    }
                    fixture.clock.advance(1); receipts.set(h2cReceipt(101))
                    await emit(StudioDeviceUIFixture.p1sCapturedVersion)
                }
                XCTAssertEqual(store.connectionUsesRemoteAccess, remote)
                XCTAssertNil(store.snapshot?.printerModel)
                let spools = try store.printerSyncInventory(.filaments, catalog: catalog)
                XCTAssertEqual(spools.model, "Bambu Lab P1S")
                XCTAssertEqual(spools.slots.map(\.id), ["0:0", "0:1", "0:3"])
                XCTAssertEqual(spools.slots.map(\.material), ["PETG", "PETG", "PLA"])
                XCTAssertEqual(spools.slots.map(\.physicalExtruderID), [0, 0, 0])
                let stamp = versionFirst ? 101.0 : 100.0
                XCTAssertEqual(store.observedPrinterSyncInventory?.ams?.receipt.receivedUptime, stamp)
                let delta = StudioDeviceUIFixture.p1sCapturedStatus.replacingOccurrences(of: #""msg":0"#, with: #""msg":1"#)
                fixture.clock.advance(15); receipts.set(h2cReceipt(116))
                await emit(delta)
                XCTAssertEqual(store.observedPrinterSyncInventory?.ams?.receipt.receivedUptime, stamp)
                fixture.clock.advance(16); receipts.set(h2cReceipt(132))
                await emit(delta)
                XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog)) { error in
                    guard case StudioPrinterSyncError.stale = error else { return XCTFail("\(error)") }
                }
                XCTAssertTrue(transport.commands.isEmpty)
                print("P1S_CAPTURE \(remote ? "Companion relay" : "Direct") \(versionFirst ? "version first" : "status first"): three occupied trays, no delta renewal")
            }
        }
    }

    func testLegacyAMSMappingUsesEachBundledPresetOnBothRoutes() async throws {
        // Allowlisted status fields from ha-bambulab #1441. This X1 Carbon
        // capture has no raw printer_type. Its OTA label alone stays unqualified.
        let capture = #"""
        {"command":"push_status","msg":0,"gcode_state":"RUNNING","nozzle_diameter":"0.4","nozzle_type":"HX01",
         "ams":{"ams_exist_bits":"1","tray_exist_bits":"d","ams":[{"id":"0","info":"1003","tray":[
           {"id":"0","tray_type":"PETG","tray_info_idx":"GFG99","tray_color":"000000FF"},{"id":"1"},
           {"id":"2","tray_type":"PETG","tray_info_idx":"GFG99","tray_color":"000000FF"},
           {"id":"3","tray_type":"PETG","tray_info_idx":"GFG02","tray_color":"2850E0FF"}]}]},
         "vt_tray":{"id":"255","tray_type":"","tray_info_idx":"","tray_color":"00000000","remain":0}}
        """#
        let x1Version = #"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab X1-Carbon","hw_ver":"N/A","sw_ver":"01.09.01.00"}]}}"#
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await project.start()
        XCTAssertNil(project.error)
        let catalog = project.catalog
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(capture.utf8)) as? [String: Any])
        for code in ["C11", "C12", "BL-P001", "BL-P002", "C13"] {
            let name = try XCTUnwrap(StudioPrinterAcceptanceCases.catalog.first { $0.code == code }?.model)
            let preset = try XCTUnwrap(catalog.printers.first { $0.system == true && $0.name == name + " 0.4 nozzle" })
            XCTAssertEqual(preset.printerModel, name)
            XCTAssertEqual(preset.physicalExtruderMap, [0])
            XCTAssertEqual(preset.nozzleDiameters, [0.4])
            var typed = wire
            typed["printer_type"] = code // Independent synthetic identity on each route.
            for remote in [false, true] {
                let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)); fixture.usesRemoteAccess = remote
                let store = fixture.store
                XCTAssertTrue(connect(store, to: printerA, code: codeA))
                defer { store.disconnect() }
                let transport = try XCTUnwrap(fixture.transports.first)
                transport.emit(.subscribed)
                if code == "BL-P001" {
                    transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": wire])))
                    transport.emit(.message(Data(x1Version.utf8)))
                    await drainCallbacks()
                    XCTAssertTrue(store.statusIsFresh)
                    XCTAssertNil(store.snapshot?.printerModel)
                    XCTAssertEqual(store.snapshot?.productName, "Bambu Lab X1-Carbon")
                    XCTAssertEqual(store.snapshot?.ams.flatMap(\.trays).filter { $0.isPresent == true }.count, 3)
                    XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
                }
                transport.emit(.message(try JSONSerialization.data(withJSONObject: ["print": typed])))
                await drainCallbacks()
                XCTAssertEqual(store.connectionUsesRemoteAccess, remote)
                XCTAssertEqual(store.snapshot?.printerModel, code)
                let spools = try store.printerSyncInventory(.filaments, catalog: catalog)
                XCTAssertEqual(spools.model, name)
                XCTAssertEqual(spools.slots.map(\.id), ["0:0", "0:2", "0:3"])
                XCTAssertEqual(spools.slots.map(\.logicalExtruder), [1, 1, 1])
                XCTAssertEqual(spools.slots.map(\.physicalExtruderID), [0, 0, 0])
                XCTAssertNil(store.snapshot?.externalSpools.first?.isPresent)
                XCTAssertTrue(transport.commands.isEmpty)
                print("LEGACY_AMS \(code) \(remote ? "Companion relay" : "Direct"): three trays mapped by the bundled single-tool preset")
            }
        }
    }

    func testP2SClearedSpoolCannotBecomeAnUnconfiguredBlackPresetOnEitherRoute() async throws {
        let model = "Bambu Lab P2S", catalog = genericSyncCatalog(model: model)
        for remote in [false, true] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)); fixture.usesRemoteAccess = remote
            let store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            defer { store.disconnect() }
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed)
            transport.emit(.message(StudioDeviceUIFixture.p2sSyncStatus(cleared: true)))
            await drainCallbacks()
            XCTAssertTrue(store.statusIsFresh)
            XCTAssertEqual(store.connectionUsesRemoteAccess, remote)
            XCTAssertEqual(store.snapshot?.printerModel, "N7")
            XCTAssertEqual(store.snapshot?.ams.first?.trays.first?.isPresent, true)
            XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog)) { error in
                XCTAssertTrue(error.localizedDescription.contains("Project filaments are kept"))
            }
            transport.emit(.message(StudioDeviceUIFixture.p2sSyncStatus(cleared: false)))
            await drainCallbacks()
            let result = try store.printerSyncInventory(.filaments, catalog: catalog)
            XCTAssertEqual(result.model, model)
            XCTAssertEqual(result.slots.map(\.id), ["0:0"])
            XCTAssertEqual(result.slots.map(\.color), ["#000000FF"])
            XCTAssertEqual(result.slots.map(\.physicalExtruderID), [0])
            XCTAssertTrue(transport.commands.isEmpty)
            print("P2S_TRAY \(remote ? "Companion relay" : "Direct"): cleared spool blocks Sync, configured black spool maps")
        }
    }

    func testCapturedA1FamilyReportsThroughDirectAndCompanionTelemetry() async throws {
        let cases = [
            ("Bambu Lab A1", "N2S", StudioDeviceUIFixture.a1CapturedStatus,
             StudioDeviceUIFixture.a1CapturedVersion, ["0:0", "0:1"], ["PLA", "PETG"]),
            ("Bambu Lab A1 mini", "N1", StudioDeviceUIFixture.a1MiniCapturedStatus,
             StudioDeviceUIFixture.a1MiniCapturedVersion, ["0:0", "0:1", "0:2", "0:3"], ["PLA", "PLA", "PETG", "PLA"])
        ]
        for (model, code, report, version, slots, materials) in cases {
            for remote in [false, true] {
                for versionFirst in [false, true] {
                    let receipts = H2CReceiptSource(h2cReceipt(100))
                    let fixture = DeviceStoreFixture(receiptClock: { receipts.read() })
                    fixture.usesRemoteAccess = remote
                    let store = fixture.store
                    XCTAssertTrue(connect(store, to: printerA, code: codeA))
                    let transport = try XCTUnwrap(fixture.transports.first)
                    defer { store.disconnect() }
                    transport.emit(.subscribed)
                    func emit(_ message: String) async {
                        transport.emit(.message(Data(message.utf8)))
                        await drainCallbacks()
                    }
                    let catalog = genericSyncCatalog(model: model)
                    if versionFirst {
                        await emit(version)
                        XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
                        fixture.clock.advance(1)
                        receipts.set(h2cReceipt(101))
                        await emit(report)
                    } else {
                        await emit(report)
                        XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
                        fixture.clock.advance(1)
                        receipts.set(h2cReceipt(101))
                        await emit(version)
                    }
                    let inventory = try store.printerSyncInventory(.filaments, catalog: catalog)
                    XCTAssertEqual(store.connectionUsesRemoteAccess, remote)
                    XCTAssertEqual(inventory.model, model)
                    XCTAssertEqual(inventory.slots.map(\.id), slots)
                    XCTAssertEqual(inventory.slots.map(\.material), materials)
                    XCTAssertTrue(inventory.slots.allSatisfy { $0.physicalExtruderID == 0 && $0.logicalExtruder == 1 })
                    XCTAssertEqual(try store.printerSyncInventory(.printer, catalog: catalog).legacyNozzleDiameter, 0.4)
                    XCTAssertEqual(store.observedPrinterSyncInventory?.ams?.receipt.receivedUptime, versionFirst ? 101 : 100)
                    XCTAssertEqual(store.snapshot?.externalSpools.first?.id, "254")
                    XCTAssertNil(store.snapshot?.externalSpools.first?.remainingPercent)
                    XCTAssertNil(store.snapshot?.externalSpools.first?.isPresent)
                    await settleDeviceIdentityFixture(store)
                    XCTAssertEqual(store.projectPrinterModel, code == "N2S" && remote ? nil : model)
                    if code == "N2S" {
                        XCTAssertEqual(store.printerIdentity, .monitoring)
                        XCTAssertNotNil(store.identityChangeBlock, "A version-only Direct print must keep other printer commands restricted")
                        XCTAssertNil(store.reportedSetupModel)
                    }
                    fixture.clock.advance(31)
                    receipts.set(h2cReceipt(132))
                    await emit(version)
                    XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
                    XCTAssertTrue(transport.commands.isEmpty)
                    print("A1_CAPTURE \(code) \(remote ? "Companion relay" : "Direct") \(versionFirst ? "version first" : "status first") \(slots.joined(separator: ","))")
                }
            }
        }
    }

    func testA1ProjectNameAndHardwareMustAgreeBeforeSync() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        defer { store.disconnect() }
        transport.emit(.subscribed)
        transport.emit(.message(Data(StudioDeviceUIFixture.a1CapturedStatus.utf8)))
        let catalog = genericSyncCatalog(model: "Bambu Lab A1")
        let incomplete = #"{"info":{"command":"get_version","module":[{"name":"ota","project_name":"N2S"},{"name":"esp32","hw_ver":"AP05"}]}}"#
        let contradictory = incomplete.replacingOccurrences(of: #""hw_ver":"AP05""#, with: #""hw_ver":"AP05","project_name":"N1""#)
        let wrongBoard = StudioDeviceUIFixture.a1CapturedVersion.replacingOccurrences(of: "AP05", with: "AP00")
        for reply in [incomplete, contradictory, wrongBoard] {
            transport.emit(.message(Data(reply.utf8)))
            await drainCallbacks()
            XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
            XCTAssertNil(store.projectPrinterModel)
        }
        transport.emit(.message(Data(StudioDeviceUIFixture.a1CapturedStatus.utf8)))
        transport.emit(.message(Data(StudioDeviceUIFixture.a1CapturedVersion.utf8)))
        await drainCallbacks()
        XCTAssertEqual(try store.printerSyncInventory(.filaments, catalog: catalog).model, "Bambu Lab A1")
        XCTAssertTrue(transport.commands.isEmpty)
    }
    private var genericSyncFull: Data {
        Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"N1","gcode_state":"IDLE","nozzle_diameter":"0.4","nozzle_type":"hardened_steel","ams":{"ams_exist_bits":"1","tray_exist_bits":"1","ams":[{"id":"0","tray":[{"id":"0","tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"FF0000FF"}]}]}}}"#.utf8)
    }
    func testGenericSyncRequiresSubscribedCurrentSessionAndRetiresOnDisconnect() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.message(genericSyncFull)); await drainCallbacks()
        XCTAssertNil(store.observedPrinterSyncInventory)
        transport.emit(.subscribed); transport.emit(.message(genericSyncFull)); await drainCallbacks()
        let inventory = try store.printerSyncInventory(.printer, catalog: genericSyncCatalog())
        XCTAssertEqual(inventory.legacyNozzleDiameter, 0.4)
        XCTAssertEqual(store.observedPrinterSyncInventory?.legacyNozzle?.receipt.receivedUptime, 100)
        XCTAssertEqual(transport.fullStatusRequests, 0, "Generic observer never requests extra traffic")
        store.disconnect()
        XCTAssertNil(store.observedPrinterSyncInventory)
        transport.emit(.message(genericSyncFull)); await drainCallbacks()
        XCTAssertThrowsError(try store.printerSyncInventory(.printer, catalog: genericSyncCatalog()))
        XCTAssertNil(store.observedPrinterSyncInventory, "Retired callback cannot rebind")
    }
    func testGenericSyncUsesOriginalReceiptAcrossDelayedMainDeliveryAndVersionTraffic() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(genericSyncFull))
        fixture.clock.advance(20); await drainCallbacks()
        XCTAssertEqual(store.observedPrinterSyncInventory?.legacyNozzle?.receipt.receivedUptime, 100)
        receipts.set(h2cReceipt(129)); transport.emit(.message(h2cVersion())); await drainCallbacks()
        XCTAssertEqual(store.observedPrinterSyncInventory?.legacyNozzle?.receipt.receivedUptime, 100)
        fixture.clock.advance(11)
        XCTAssertThrowsError(try store.printerSyncInventory(.printer, catalog: genericSyncCatalog()))
        store.disconnect()
    }
}


extension StudioDeviceStoreTests {
    func testA1MiniVersionEnablesOnlySameSessionFreshCompleteAMSLiteReview() async throws {
        let receipts = H2CReceiptSource(h2cReceipt(100))
        let fixture = DeviceStoreFixture(receiptClock: { receipts.read() }), store = fixture.store
        let catalog = genericSyncCatalog()
        let report = StudioDeviceUIFixture.a1MiniAMS
        let version = StudioDeviceUIFixture.a1MiniVersion
        func emit(_ text: String, to transport: DeviceStoreTransport) async {
            transport.emit(.message(Data(text.utf8))); await drainCallbacks()
        }
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.last)
        defer { store.disconnect() }
        transport.emit(.subscribed)
        await emit(report, to: transport)
        XCTAssertEqual(store.snapshot?.ams.first?.trays.count, 4)
        XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
        await emit(version, to: transport)
        let good = try store.printerSyncInventory(.filaments, catalog: catalog)
        XCTAssertEqual(good.slots.map(\.id), ["0:0", "0:1", "0:2", "0:3"])
        XCTAssertEqual(good.slots.map(\.logicalExtruder), [1, 1, 1, 1])
        XCTAssertEqual(good.slots[1].color, "#0086D6FF")
        XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: ProfileCatalogState()))
        await emit(#"{"print":{"command":"push_status","msg":1,"ams":{"tray_exist_bits":"7"}}}"#, to: transport)
        XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
        await emit(report.replacingOccurrences(of: "0086D6FF", with: ""), to: transport)
        XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
        for model in ["FUTURE", "N2S"] {
            await emit(report.replacingOccurrences(of: #""msg":0"#, with: #""msg":0,"printer_type":"MODEL""#.replacingOccurrences(of: "MODEL", with: model)), to: transport)
            XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog)) {
                XCTAssertTrue($0.localizedDescription.contains("conflicting"))
            }
        }
        await emit(report.replacingOccurrences(of: #""msg":0"#, with: #""msg":0,"printer_type":"N1""#), to: transport)
        XCTAssertNoThrow(try store.printerSyncInventory(.filaments, catalog: catalog))
        fixture.clock.advance(31)
        receipts.set(h2cReceipt(131))
        await emit(version, to: transport)
        XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
        XCTAssertTrue(transport.commands.isEmpty)
        store.disconnect()
        XCTAssertTrue(connect(store, to: printerB, code: codeB))
        let other = try XCTUnwrap(fixture.transports.last)
        other.emit(.subscribed)
        await emit(report, to: other)
        await emit(version, to: transport)
        XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
    }

    func testA1MiniSparseTopologyChangeInvalidatesInventoryBeforeOrAfterVersion() async throws {
        let report = StudioDeviceUIFixture.a1MiniAMS
        let version = StudioDeviceUIFixture.a1MiniVersion
        let topologyChange = #"{"print":{"command":"push_status","msg":1,"flag3":"512"}}"#
        for versionFirst in [true, false] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
            let catalog = genericSyncCatalog()
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.first)
            transport.emit(.subscribed)
            func emit(_ text: String) async {
                transport.emit(.message(Data(text.utf8)))
                await drainCallbacks()
            }
            await emit(report)
            if versionFirst {
                await emit(version)
                XCTAssertEqual(try store.printerSyncInventory(.filaments, catalog: catalog).slots.count, 4)
            }
            await emit(topologyChange)
            if !versionFirst { await emit(version) }
            XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog))
            await emit(report)
            XCTAssertEqual(try store.printerSyncInventory(.filaments, catalog: catalog).slots.count, 4)
            XCTAssertTrue(transport.commands.isEmpty)
            store.disconnect()
        }
    }

    func testA1MiniVersionConflictSurvivesIncompleteVersionReplies() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        let catalog = genericSyncCatalog()
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        defer { store.disconnect() }
        transport.emit(.subscribed)
        func emit(_ text: String) async {
            transport.emit(.message(Data(text.utf8)))
            await drainCallbacks()
        }
        await emit(StudioDeviceUIFixture.sync)
        for reply in [
            StudioDeviceUIFixture.a1MiniVersion,
            #"{"info":{"command":"get_version"}}"#,
            #"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.07.02.00"}]}}"#,
            #"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab A1 mini"}]}}"#,
            #"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab H2C"}]}}"#
        ] {
            await emit(reply)
            XCTAssertEqual(store.observedPrinterSyncInventory?.modelConflict, true, reply)
            XCTAssertThrowsError(try store.printerSyncInventory(.filaments, catalog: catalog)) {
                XCTAssertTrue($0.localizedDescription.contains("conflicting"))
            }
        }
        await emit(StudioDeviceUIFixture.a1MiniVersion)
        XCTAssertEqual(store.observedPrinterSyncInventory?.modelConflict, true)
        await emit(StudioDeviceUIFixture.a1MiniAMS.replacingOccurrences(of: #""msg":0"#, with: #""msg":0,"printer_type":"N1""#))
        XCTAssertEqual(try store.printerSyncInventory(.filaments, catalog: catalog).slots.count, 4)
        XCTAssertTrue(transport.commands.isEmpty)
    }

    func testStaleGenericSyncRetainsReadOnlyRefreshContextWithoutAllowingApply() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(genericSyncFull)); await drainCallbacks()
        let before = try XCTUnwrap(store.printerSyncObservation())
        fixture.clock.advance(31); store.checkFreshness()
        XCTAssertEqual(store.phase, .stale)
        let context = try XCTUnwrap(store.printerSyncObservation())
        XCTAssertEqual(context.binding, before.binding); XCTAssertEqual(context.generation, before.generation)
        XCTAssertEqual(context.nozzleReceipt, before.nozzleReceipt); XCTAssertEqual(context.amsReceipt, before.amsReceipt)
        XCTAssertThrowsError(try store.printerSyncInventory(.printer, catalog: genericSyncCatalog()))
        let requests = transport.fullStatusRequests
        store.refreshInventoryForSync()
        XCTAssertEqual(transport.fullStatusRequests, requests + 1)
        store.disconnect()
    }
}

// MARK: - Happy eyeballs between home and the paired Mac (StudioRouteRace)

extension StudioDeviceStoreTests {
    private func raceFixture(delay: TimeInterval) -> DeviceStoreFixture {
        let f = DeviceStoreFixture(saved: printerA, codes: [printerA.serial: codeA])
        f.automaticRouting = true; f.raceDelay = delay
        return f
    }

    func testRaceAwayStartsTheMacAtOnceAndOnlyTheWinnerIsEverAccepted() async throws {
        let f = raceFixture(delay: 0), store = f.store
        store.enteredForeground()
        XCTAssertEqual(f.routes, [.local, .remote]); XCTAssertTrue(f.raceWork.delays.isEmpty)
        XCTAssertEqual(store.phase, .connecting); XCTAssertNil(store.activeRoute)
        let local = f.transports[0], remote = f.transports[1]
        remote.emit(.authenticating); await drainCallbacks()
        XCTAssertEqual(store.phase, .connecting, "The Mac's TLS alone does not decide the race")
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 4))); await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh); XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertEqual(local.disconnects, 1, "The home attempt closes before the Mac's status is accepted")
        XCTAssertEqual(store.activeRoute, .macRelay)
        remote.directLinkReady = true; store.checkFreshness()
        XCTAssertEqual(store.activeRoute, .macDirect)
        // The closed home leg's late callbacks never reach the session.
        local.emit(.authenticating); local.emit(.subscribed); local.emit(.message(fullStatus(progress: 99)))
        local.emit(.interrupted("Synthetic late home failure")); await drainCallbacks()
        XCTAssertEqual(store.snapshot?.progress, 4); XCTAssertEqual(store.phase, .connected)
        XCTAssertTrue(store.connectionUsesRemoteAccess)
        let query = Task { _ = try await store.sendPrinterCommand(["command": "get_auto_nozzle_mapping"], timeout: 20, allowRemote: true) }
        for _ in 0..<1000 where remote.commands.isEmpty { await Task.yield() }
        XCTAssertEqual(remote.commands.count, 1); XCTAssertTrue(local.commands.isEmpty, "Commands ride the winner only")
        let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(remote.commands.first)) as? [String: Any])
        let command = try XCTUnwrap(sent["print"] as? [String: Any])
        let reply = try JSONSerialization.data(withJSONObject: ["print": ["command": "get_auto_nozzle_mapping",
            "sequence_id": command["sequence_id"]!, "result": "success"]])
        local.emit(.message(reply)); await drainCallbacks()
        XCTAssertFalse(store.canYieldAutomaticRoute, "The loser's copy of a reply cannot answer the winner's command")
        remote.emit(.message(reply)); try await query.value
        XCTAssertEqual(remote.commands.count, 1, "Nothing is ever sent again")
        XCTAssertEqual(f.endpoints.saved, printerA); XCTAssertEqual(f.credentials.codes[printerA.serial], codeA)
        store.disconnect(); XCTAssertNil(store.activeRoute)
    }

    func testRaceAtHomeVerifiedHomeTLSWinsAndTheMacNeverStarts() async throws {
        let f = raceFixture(delay: StudioRouteRace.onLinkHeadStart), store = f.store
        store.enteredForeground()
        XCTAssertEqual(f.routes, [.local]); XCTAssertEqual(f.raceWork.delays, [StudioRouteRace.onLinkHeadStart])
        let local = try XCTUnwrap(f.transports.first)
        local.emit(.authenticating); await drainCallbacks()
        XCTAssertEqual(store.phase, .authenticating)
        f.raceWork.fire()
        XCTAssertEqual(f.routes, [.local], "Once home TLS verified the printer the Mac never starts")
        local.emit(.subscribed); local.emit(.message(fullStatus(progress: 3))); await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh); XCTAssertFalse(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.canSendLocalPrinterCommands); XCTAssertEqual(store.activeRoute, .home)
        store.disconnect()
    }

    func testRaceHomeStillWinsAfterTheHeadStartWhenItsTLSVerifiesFirst() async throws {
        let f = raceFixture(delay: 0.3), store = f.store
        store.enteredForeground(); f.raceWork.fire()
        XCTAssertEqual(f.routes, [.local, .remote])
        let local = f.transports[0], remote = f.transports[1]
        remote.emit(.authenticating); local.emit(.authenticating); await drainCallbacks()
        XCTAssertEqual(remote.disconnects, 1); XCTAssertFalse(store.connectionUsesRemoteAccess)
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 99))); await drainCallbacks()
        XCTAssertNil(store.snapshot); XCTAssertEqual(store.phase, .authenticating)
        local.emit(.subscribed); local.emit(.message(fullStatus(progress: 5))); await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh); XCTAssertEqual(store.snapshot?.progress, 5); XCTAssertEqual(store.activeRoute, .home)
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        store.disconnect()
    }

    func testRaceUnreachableHomeStartsTheMacWithoutWaitingOrBackingOff() async throws {
        let f = raceFixture(delay: 0.3), store = f.store
        store.enteredForeground()
        f.transports[0].emit(.interrupted("Synthetic home unreachable")); await drainCallbacks()
        XCTAssertEqual(f.routes, [.local, .remote]); XCTAssertEqual(store.phase, .connecting)
        f.raceWork.fire()
        XCTAssertEqual(f.routes, [.local, .remote], "The head start cannot start a second Mac leg")
        let remote = f.transports[1]
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 6))); await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh); XCTAssertTrue(store.connectionUsesRemoteAccess)
        store.disconnect()
    }

    func testRaceBothRoutesUnreachableBacksOffThenRacesAgain() async throws {
        let f = raceFixture(delay: 0), store = f.store
        store.enteredForeground()
        f.transports[1].emit(StudioLANFailureClassifier.proxyStartup(StudioRemoteAccessError.proxyUnavailable))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connecting, "Home is still trying")
        f.transports[0].emit(.interrupted("Synthetic home unreachable")); await drainCallbacks()
        XCTAssertEqual(store.phase, .reconnecting)
        f.clock.advance(2); store.checkFreshness()
        XCTAssertEqual(f.routes, [.local, .remote, .local, .remote])
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        store.disconnect()
    }

    func testRaceRejectedHomePeerNeedsTheMacAndNeverBouncesBack() async throws {
        for macAvailable in [true, false] {
            let f = raceFixture(delay: 0.3); f.remoteRouteAvailable = macAvailable
            let store = f.store; store.enteredForeground()
            f.transports[0].emit(.peerRejectedBeforeAuthentication); await drainCallbacks()
            XCTAssertEqual(f.routes, [.local, .remote])
            if macAvailable {
                XCTAssertEqual(store.phase, .connecting)
                f.transports[1].emit(.interrupted("Synthetic Mac unavailable")); await drainCallbacks()
            }
            XCTAssertEqual(store.phase, .failed)
            f.clock.advance(100); store.checkFreshness(); f.raceWork.fire()
            XCTAssertEqual(f.routes, [.local, .remote]); XCTAssertEqual(f.transports.count, macAvailable ? 2 : 1)
            XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
            XCTAssertEqual(f.endpoints.saved, printerA); XCTAssertEqual(f.credentials.codes[printerA.serial], codeA)
        }
    }

    func testRaceTerminalHomeFailureNeverFallsThroughToTheMac() async throws {
        let f = raceFixture(delay: 0), store = f.store
        store.enteredForeground()
        let local = f.transports[0], remote = f.transports[1]
        local.emit(.failed("Synthetic permission denial")); await drainCallbacks()
        XCTAssertEqual(store.phase, .failed); XCTAssertEqual(remote.disconnects, 1)
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 7))); await drainCallbacks()
        XCTAssertFalse(store.statusIsFresh); XCTAssertNil(store.snapshot); XCTAssertNil(store.activeRoute)
        f.clock.advance(100); store.checkFreshness()
        XCTAssertEqual(f.routes, [.local, .remote])
    }

    func testRaceWithoutAMacPairingKeepsHomeAloneWithItsBackoff() async throws {
        let f = raceFixture(delay: 0); f.remoteRouteAvailable = false
        let store = f.store; store.enteredForeground()
        XCTAssertEqual(f.routes, [.local, .remote]); XCTAssertEqual(f.transports.count, 1)
        XCTAssertEqual(store.phase, .connecting)
        f.transports[0].emit(.interrupted("Synthetic home unreachable")); await drainCallbacks()
        XCTAssertEqual(store.phase, .reconnecting); XCTAssertFalse(store.connectionUsesRemoteAccess)
        f.clock.advance(2); store.checkFreshness()
        XCTAssertEqual(f.transports.count, 2)
        f.transports[1].emit(.subscribed); f.transports[1].emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh); XCTAssertEqual(store.activeRoute, .home)
        store.disconnect()
    }

    func testRaceNetworkChangeAwayKeepsTheMacSessionUntilHomeIsOnLink() async throws {
        let f = raceFixture(delay: 0); f.homeLikely = false
        let store = f.store; store.automaticRouteChangeAllowed = { true }
        store.enteredForeground()
        let remote = f.transports[1]
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        XCTAssertEqual(store.activeRoute, .macRelay)
        store.requestLocalRouteReevaluation(); store.checkFreshness()
        XCTAssertEqual(f.routes.count, 2, "Away from home a network change keeps the working Mac session")
        XCTAssertTrue(store.statusIsFresh)
        f.homeLikely = true; f.clock.advance(5); store.checkFreshness()
        XCTAssertEqual(f.routes.count, 2, "Looked at again only after 10 s")
        f.clock.advance(5); store.checkFreshness()
        XCTAssertEqual(f.routes, [.local, .remote, .local, .remote]); XCTAssertNil(store.activeRoute)
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        store.disconnect()
    }

    func testEstablishedNonLocalLossStartsOneImmediateRepairAndKeepsTheRetryCap() async throws {
        for fast in [false, true] {
            let f = raceFixture(delay: 0), store = f.store
            f.homeLikely = false
            store.fastPhoneRecoveryIsActive = { fast }
            store.enteredForeground()
            let old = f.transports[1]
            old.emit(.subscribed); old.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
            XCTAssertEqual(store.activeRoute, .macRelay)
            let lost = f.clock.uptime
            old.emit(.interrupted("Synthetic network interruption")); await drainCallbacks()
            XCTAssertFalse(store.statusIsFresh)
            if !fast {
                XCTAssertEqual(f.transports.count, 2)
                f.clock.advance(2); store.checkFreshness()
            }
            XCTAssertEqual(f.routes, [.local, .remote, .local, .remote])
            XCTAssertEqual(f.clock.uptime - lost, fast ? 0 : 2)
            let replacement = f.transports[3]
            old.emit(.message(fullStatus(progress: 99)))
            replacement.emit(.subscribed); await drainCallbacks()
            XCTAssertFalse(store.statusIsFresh)
            replacement.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
            XCTAssertTrue(store.statusIsFresh)
            XCTAssertEqual(store.snapshot?.progress, 2)
            if fast {
                // A short-lived success cannot refill the immediate retry budget.
                replacement.emit(.interrupted("Brief connection")); await drainCallbacks()
                XCTAssertEqual(f.transports.count, 4)
                XCTAssertEqual(f.raceWork.delays, [2])
                for delay in [2.0, 5, 10, 30, 30] {
                    let before = f.transports.count
                    XCTAssertEqual(f.raceWork.delays.last, delay)
                    f.clock.advance(delay); f.raceWork.fire()
                    XCTAssertEqual(f.transports.count, before + 2)
                    f.transports[before].emit(.interrupted("Local offline"))
                    f.transports[before + 1].emit(.interrupted("Mac offline"))
                    await drainCallbacks()
                }
                store.phoneNetworkChanged(.updated)
                XCTAssertEqual(store.phase, .reconnecting, "An unchanged interface cannot spend another fast attempt")
                let before = f.transports.count
                store.phoneNetworkChanged(.restored)
                XCTAssertEqual(f.transports.count, before + 2, "A usable path wakes the 30-second backoff")
                store.disconnect(); f.clock.advance(30); f.raceWork.fire()
                XCTAssertEqual(f.transports.count, before + 2, "A retired retry cannot undo Disconnect")
            }
            XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
            store.disconnect()
        }
    }

    func testPhoneLocalLossAndNonLocalLossRequireFreshStatusWithoutAPollTick() async throws {
        let f = raceFixture(delay: 0), store = f.store
        store.fastPhoneRecoveryIsActive = { true }
        store.automaticRouteChangeAllowed = { true }
        store.enteredForeground()
        let local = f.transports[0]
        local.emit(.authenticating); local.emit(.subscribed); local.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks()
        XCTAssertEqual(store.activeRoute, .home)
        for (index, event) in ["local-handoff", "non-local-reconnect"].enumerated() {
            let began = ProcessInfo.processInfo.systemUptime
            let tick = f.clock.uptime
            let count = f.transports.count
            if index == 0 {
                f.homeLikely = false
                // A new Wi-Fi network can also be outside the printer's subnet.
                store.phoneNetworkChanged(.updated)
            } else {
                f.transports[count - 1].emit(.interrupted("Synthetic non-local loss"))
                await drainCallbacks()
            }
            XCTAssertEqual(f.transports.count, count + 2)
            let attempt = ProcessInfo.processInfo.systemUptime
            XCTAssertFalse(store.statusIsFresh)
            let remote = f.transports[count + 1]
            remote.emit(.subscribed); await drainCallbacks()
            XCTAssertFalse(store.statusIsFresh)
            remote.emit(.message(fullStatus(progress: 2 + index))); await drainCallbacks()
            XCTAssertTrue(store.statusIsFresh)
            XCTAssertEqual(store.activeRoute, .macRelay)
            XCTAssertEqual(f.clock.uptime, tick)
            let fresh = ProcessInfo.processInfo.systemUptime
            print(String(format: "Synthetic route timing %@ attempt_ms=%.3f fresh_ms=%.3f", event,
                         (attempt - began) * 1000, (fresh - began) * 1000))
        }
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        store.disconnect()
    }

    func testPhoneRemoteRepairSkipsTheLocalHeadStartOnAnOverlappingSubnet() async throws {
        let f = raceFixture(delay: StudioRouteRace.onLinkHeadStart), store = f.store
        store.fastPhoneRecoveryIsActive = { true }
        store.enteredForeground()
        XCTAssertEqual(f.routes, [.local])
        f.raceWork.fire()
        let remote = f.transports[1]
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        remote.emit(.interrupted("Synthetic remote loss")); await drainCallbacks()
        XCTAssertEqual(f.routes, [.local, .remote, .local, .remote])
        XCTAssertEqual(f.raceWork.delays, [StudioRouteRace.onLinkHeadStart], "Only the initial race had a head start")
        store.disconnect()
    }

    func testPhoneQuietStatusProbesTheOpenSocketWithoutFetchingOrReplaying() async throws {
        let f = raceFixture(delay: 0), store = f.store
        store.fastPhoneRecoveryIsActive = { true }
        store.automaticRouteChangeAllowed = { true }
        store.enteredForeground()
        let remote = f.transports[1]
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        f.clock.advance(5); store.checkFreshness()
        XCTAssertEqual(remote.probes, 0)
        remote.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        f.clock.advance(5); store.checkFreshness()
        XCTAssertEqual(remote.probes, 0, "Regular status needs no extra traffic")
        f.clock.advance(1); store.checkFreshness(); store.checkFreshness()
        XCTAssertEqual(remote.probes, 1)
        f.clock.advance(11); store.checkFreshness()
        XCTAssertEqual(remote.probes, 1, "Silence cannot cause a probe every tick")
        store.automaticRouteChangeAllowed = { false }
        f.clock.advance(1); store.checkFreshness()
        XCTAssertEqual(remote.probes, 1, "A fenced operation keeps its existing transport deadline")
        store.automaticRouteChangeAllowed = { true }; store.checkFreshness()
        XCTAssertEqual(remote.probes, 2)
        XCTAssertEqual(remote.fullStatusRequests, 0)
        XCTAssertTrue(remote.commands.isEmpty)
        XCTAssertEqual(store.snapshot?.progress, 2)
        store.sceneEnteredBackground()
        f.clock.advance(12); store.checkFreshness()
        XCTAssertEqual(remote.probes, 2)
        store.disconnect()
    }

    func testPhonePathStartsPendingMacLegAndPreservesAnActiveOperation() async throws {
        let f = raceFixture(delay: 0.3), store = f.store
        store.fastPhoneRecoveryIsActive = { true }
        store.automaticRouteChangeAllowed = { false }
        store.enteredForeground()
        XCTAssertEqual(f.routes, [.local])
        f.homeLikely = false
        store.phoneNetworkChanged(.toCellular)
        XCTAssertEqual(f.routes, [.local, .remote])
        f.raceWork.fire()
        XCTAssertEqual(f.routes, [.local, .remote], "The old head-start callback cannot open a second Mac connection")
        let local = f.transports[0]
        local.emit(.authenticating); local.emit(.subscribed); local.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        store.phoneNetworkChanged(.toCellular)
        XCTAssertEqual(store.activeRoute, .home)
        XCTAssertEqual(f.transports.count, 2, "An elective change cannot retire a fenced session")
        local.emit(.interrupted("Lost local transport")); await drainCallbacks()
        XCTAssertEqual(store.phase, .connecting, "An actual loss reopens monitoring")
        f.raceWork.fire()
        XCTAssertEqual(f.transports.count, 4)
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        store.disconnect()
    }

    func testPhoneWiFiToCellularAndForegroundEachWaitForFreshRemoteStatus() async throws {
        let f = raceFixture(delay: 0), store = f.store
        store.automaticRouteChangeAllowed = { true }
        store.enteredForeground()
        let home = f.transports[0]
        home.emit(.authenticating); home.emit(.subscribed); home.emit(.message(fullStatus(progress: 2)))
        await drainCallbacks()
        XCTAssertEqual(store.activeRoute, .home)

        f.homeLikely = false
        let pathChanged = f.clock.uptime
        store.beginPhoneStatusTiming(.wifiToCellular)
        store.phoneNetworkChanged(.toCellular)
        XCTAssertEqual(f.clock.uptime, pathChanged, "The path change begins a new race without a timer tick")
        XCTAssertEqual(home.probes, 1)
        XCTAssertEqual(f.routes, [.local, .remote, .local, .remote])
        XCTAssertFalse(store.statusIsFresh)
        let away = f.transports[3]
        home.emit(.message(fullStatus(progress: 99))); away.emit(.subscribed)
        await drainCallbacks()
        XCTAssertEqual(store.phase, .awaitingStatus)
        XCTAssertFalse(store.statusIsFresh)
        away.emit(.message(fullStatus(progress: 3)))
        await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertEqual(store.activeRoute, .macRelay)
        XCTAssertEqual(store.snapshot?.progress, 3)

        store.sceneEnteredBackground(); store.enteredBackground()
        XCTAssertEqual(store.phase, .suspended)
        XCTAssertNil(store.activeRoute)
        XCTAssertEqual(away.disconnects, 1)
        store.beginPhoneStatusTiming(.resume)
        store.enteredForeground()
        XCTAssertEqual(f.routes.suffix(2), [.local, .remote])
        XCTAssertFalse(store.statusIsFresh)
        f.clock.advance(1)
        let foreground = try XCTUnwrap(f.transports.last)
        away.emit(.message(fullStatus(progress: 90)))
        foreground.emit(.subscribed); foreground.emit(.message(fullStatus(progress: 4)))
        await drainCallbacks()
        XCTAssertTrue(store.statusIsFresh)
        XCTAssertEqual(store.activeRoute, .macRelay)
        XCTAssertEqual(store.snapshot?.progress, 4)
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        store.disconnect()
    }

    func testStaleRemoteStatusRequestsOneReadAndKeepsTheRecoveredConnection() async throws {
        let f = raceFixture(delay: 0), store = f.store
        f.homeLikely = false
        store.automaticRouteChangeAllowed = { true }
        store.enteredForeground()
        let remote = f.transports[1]
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 2)))
        await drainCallbacks()

        f.clock.advance(31); store.checkFreshness(); store.checkFreshness()
        await drainCallbacks()
        XCTAssertEqual(store.phase, .stale)
        XCTAssertEqual(remote.fullStatusRequests, 1)
        XCTAssertFalse(store.statusIsFresh)
        remote.emit(.message(fullStatus(progress: 3)))
        await drainCallbacks()
        f.clock.advance(11); store.checkFreshness()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(store.snapshot?.progress, 3)
        XCTAssertEqual(remote.disconnects, 0)
        XCTAssertEqual(f.transports.count, 2)
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        store.disconnect()
    }

    func testStaleRemoteStatusWaitsForDeferredReadAndIdleBeforeReopening() async throws {
        let f = raceFixture(delay: 0), store = f.store
        f.homeLikely = false
        store.enteredForeground()
        let remote = f.transports[1]
        remote.fullStatusRequestDecision = .deferred(age: 270, delay: 30)
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 2)))
        await drainCallbacks()

        f.clock.advance(31); store.checkFreshness()
        await drainCallbacks()
        store.automaticRouteChangeAllowed = { true }
        f.clock.advance(39); store.checkFreshness()
        XCTAssertEqual(store.phase, .stale, "Allow both the deferred read and its report window")
        XCTAssertEqual(remote.fullStatusRequests, 1)
        store.automaticRouteChangeAllowed = { false }
        f.clock.advance(1); store.checkFreshness()
        XCTAssertEqual(store.phase, .stale, "An in-flight operation can still fence off route replacement")
        XCTAssertEqual(remote.disconnects, 0)

        store.automaticRouteChangeAllowed = { true }
        store.checkFreshness()
        XCTAssertEqual(store.phase, .reconnecting)
        XCTAssertEqual(remote.disconnects, 1)
        f.clock.advance(2); store.checkFreshness()
        XCTAssertEqual(f.routes, [.local, .remote, .local, .remote])
        let replacement = f.transports[3]
        remote.emit(.message(fullStatus(progress: 99)))
        replacement.emit(.subscribed); replacement.emit(.message(fullStatus(progress: 5)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(store.activeRoute, .macRelay)
        XCTAssertEqual(store.snapshot?.progress, 5)
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        store.disconnect()
    }

    /// Owner, 13 Nov 2026: "the connection takes longer than I like when going in and out of the
    /// local". A dead session used to be noticed only by its keep-alive (up to 30 s), then
    /// waited 2 s more. A network change now asks the session at once and reopens without a pause.
    func testNetworkChangeAsksTheSessionAtOnceAndALostOneReopensWithoutAPause() async throws {
        let f = raceFixture(delay: 0), store = f.store
        store.enteredForeground()
        let home = f.transports[0]
        home.emit(.authenticating); home.emit(.subscribed); home.emit(.message(fullStatus(progress: 3))); await drainCallbacks()
        XCTAssertEqual(store.activeRoute, .home); XCTAssertEqual(home.probes, 0)
        store.networkChanged()
        XCTAssertEqual(home.probes, 1, "The live session is asked whether it still answers")
        XCTAssertEqual(store.phase, .connected, "Asking changes nothing by itself")
        let before = f.transports.count
        home.emit(.interrupted("The printer stopped responding.")); await drainCallbacks()
        XCTAssertEqual(store.phase, .reconnecting)
        store.checkFreshness()
        XCTAssertGreaterThan(f.transports.count, before, "Right after a network change the first try does not wait")
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty }, "Nothing is sent again")
        store.disconnect()
    }

    func testWithoutANetworkChangeALostSessionKeepsItsPause() async throws {
        let f = raceFixture(delay: 0), store = f.store
        store.enteredForeground()
        let home = f.transports[0]
        home.emit(.authenticating); home.emit(.subscribed); home.emit(.message(fullStatus(progress: 3))); await drainCallbacks()
        let before = f.transports.count
        home.emit(.interrupted("Synthetic loss")); await drainCallbacks()
        store.checkFreshness()
        XCTAssertEqual(f.transports.count, before, "A flapping link still waits its 2 s")
        f.clock.advance(2); store.checkFreshness()
        XCTAssertGreaterThan(f.transports.count, before)
        store.disconnect()
    }

    func testReconnectPauseIsShortOnlyRightAfterANetworkChange() {
        typealias S = StudioDeviceStore
        XCTAssertEqual((0...5).map { S.reconnectDelay(attempt: $0, sinceNetworkChange: nil) }, [2, 5, 10, 30, 30, 30])
        XCTAssertEqual((0...5).map { S.reconnectDelay(attempt: $0, sinceNetworkChange: 1) }, [0, 1, 2, 3, 3, 3])
        XCTAssertEqual(S.reconnectDelay(attempt: 0, sinceNetworkChange: S.networkChangeWindow), 0)
        XCTAssertEqual(S.reconnectDelay(attempt: 0, sinceNetworkChange: S.networkChangeWindow + 0.1), 2, "The window closes")
        XCTAssertEqual(S.reconnectDelay(attempt: 1, sinceNetworkChange: -5), 5, "A clock that ran backwards proves nothing")
        XCTAssertEqual(S.reconnectDelay(attempt: -3, sinceNetworkChange: nil), 2)
    }

    func testANewNetworkChangeLooksAtTheHomeRouteAgainWithoutWaiting() async throws {
        let f = raceFixture(delay: 0); f.homeLikely = false
        let store = f.store; store.automaticRouteChangeAllowed = { true }
        store.enteredForeground()
        let remote = f.transports[1]
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 2))); await drainCallbacks()
        XCTAssertEqual(store.activeRoute, .macRelay)
        store.networkChanged()
        XCTAssertEqual(remote.probes, 1)
        XCTAssertEqual(f.routes.count, 2, "Away from home the working Mac session stays")
        // Wi-Fi comes up a moment later: its own path event must not sit out the 10 s spacing.
        f.homeLikely = true; f.clock.advance(1)
        store.networkChanged()
        XCTAssertEqual(f.routes, [.local, .remote, .local, .remote], "The home route is tried at once")
        XCTAssertTrue(f.transports.allSatisfy { $0.commands.isEmpty })
        store.disconnect()
    }

    func testOnLinkCheckUsesInterfaceSubnetsOnly() {
        let home: [(address: [UInt8], mask: [UInt8])] = [(address: [192, 168, 1, 20], mask: [255, 255, 255, 0])]
        XCTAssertTrue(StudioRouteRace.isOnLink([192, 168, 1, 11], subnets: home))
        XCTAssertFalse(StudioRouteRace.isOnLink([192, 168, 2, 11], subnets: home))
        // iPhone hotspot plus a point-to-point cellular address.
        let hotspot: [(address: [UInt8], mask: [UInt8])] = [(address: [172, 20, 10, 2], mask: [255, 255, 255, 240]),
                                                            (address: [10, 44, 3, 9], mask: [255, 255, 255, 255])]
        XCTAssertFalse(StudioRouteRace.isOnLink([192, 168, 1, 11], subnets: hotspot))
        XCTAssertFalse(StudioRouteRace.isOnLink([10, 44, 3, 10], subnets: hotspot))
        XCTAssertFalse(StudioRouteRace.isOnLink([192, 168, 1, 11], subnets: [(address: [192, 168, 1, 20], mask: [0, 0, 0, 0])]),
                       "An interface without a netmask proves nothing")
        XCTAssertFalse(StudioRouteRace.isOnLink([192, 168, 1, 11], subnets: []))
        // Anything but an IPv4 literal never skips the home head start.
        XCTAssertTrue(StudioRouteRace.isOnLink("fe80::1"))
        XCTAssertTrue(StudioRouteRace.isOnLink("printer.local"))
    }
}

// MARK: - Printer reports decoded off the main actor, applied in batches

/// Collects the pipeline's main-actor hops.
@MainActor private final class PipelineBatches {
    var received: [[StudioPrinterReportPipeline.Item]] = []
    var onReceive: (() -> Void)?
}

extension StudioDeviceStoreTests {
    /// Reports that arrive before the main actor runs are applied in arrival
    /// order in one batch (each delta merges onto the one before it, so the
    /// result proves the order). Readings-only changes publish once, with the
    /// newest state; a transition inside the batch (here PAUSE, then RUNNING)
    /// is still published, so observers that follow every snapshot see it.
    func testBatchedReportsApplyInOrderAndPublishOnlyTheLatestSnapshot() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        await settleDeviceIdentityFixture(store)
        var published: [StudioPrinterSnapshot?] = [], inventorySignals = 0, willChange = 0
        let subscriptions = [
            store.$snapshot.dropFirst().sink { published.append($0) },
            store.groupingInventoryChanges.sink { inventorySignals += 1 },
            store.objectWillChange.sink { willChange += 1 }
        ]
        defer { withExtendedLifetime(subscriptions) {}; store.disconnect() }

        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":2,"bed_temper":58}}"#)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":3,"bed_temper":60}}"#)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":4}}"#)))
        XCTAssertTrue(published.isEmpty, "Nothing is applied before the main actor runs the batch")
        await drainCallbacks()
        XCTAssertEqual(published.count, 1, "Readings-only changes publish once for the whole batch")
        XCTAssertEqual(published.last??.progress, 4); XCTAssertEqual(published.last??.bedTemperature, 60)
        XCTAssertEqual(store.snapshot?.progress, 4); XCTAssertEqual(store.snapshot?.bedTemperature, 60)
        XCTAssertEqual(inventorySignals, 1, "Inventory consumers hear a batch once")
        XCTAssertEqual(willChange, 1, "Only the snapshot changed; no other value republished")
        XCTAssertEqual(store.lastStatusDate, fixture.clock.date)

        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":5,"gcode_state":"PAUSE"}}"#)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":6}}"#)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":7,"gcode_state":"RUNNING"}}"#)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":8}}"#)))
        await drainCallbacks()
        XCTAssertEqual(published.dropFirst().map { $0?.state }, ["PAUSE", "RUNNING"], "Each transition is still published, in order")
        XCTAssertEqual(published.dropFirst().map { $0?.progress }, [6, 8], "Each with its newest readings")
        XCTAssertEqual(store.snapshot?.progress, 8); XCTAssertEqual(store.snapshot?.state, "RUNNING")
        XCTAssertEqual(store.localPrinterStatusForDisplay?.state, "RUNNING", "The last reported state is the current one")
        XCTAssertEqual(inventorySignals, 2)

        // A full report replaces the base, and the delta after it merges onto it.
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":50}}"#)))
        transport.emit(.message(fullStatus(progress: 60)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":61}}"#)))
        await drainCallbacks()
        XCTAssertEqual(published.count, 4); XCTAssertEqual(store.snapshot?.progress, 61)
        XCTAssertEqual(store.snapshot?.bedTemperature, 55, "The full report replaced the earlier bed reading")
        XCTAssertEqual(inventorySignals, 3)

        // A malformed report inside a batch is still handled where it stands:
        // the reports before and after it apply, and it asks for one recovery.
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":62}}"#)))
        transport.emit(.message(json("{broken")))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":63}}"#)))
        await drainCallbacks()
        XCTAssertEqual(store.snapshot?.progress, 63)
        XCTAssertEqual(transport.fullStatusRequests, 1)
        XCTAssertEqual(store.phase, .connected)
        XCTAssertNil(store.message, "A usable report after the malformed one restores the normal message")
        XCTAssertTrue(transport.commands.isEmpty)
    }

    /// Replies are matched one at a time, in arrival order, inside a batch:
    /// each waiter gets its own payload, a repeated or foreign reply matches
    /// nothing, and the reports around them are still applied.
    func testBatchedCommandRepliesStillMatchTheirOwnSequenceInOrder() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        defer { store.disconnect() }
        let bothSent = expectation(description: "Both commands reached the synthetic transport")
        let previousSendObserver = transport.onCommandSent
        transport.onCommandSent = { count in
            previousSendObserver?(count)
            if count == 2 { bothSent.fulfill() }
        }
        defer { transport.onCommandSent = previousSendObserver }
        // One monotonic budget covers child start, transport handoff and replies.
        let commandDeadline = ProcessInfo.processInfo.systemUptime + 5
        @MainActor func sendWithinCommandBudget(_ version: Int) async throws -> [Int]? {
            let remaining = commandDeadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw StudioLANCommandError.timeout }
            let reply = try await store.sendPrinterCommand(["command": "get_auto_nozzle_mapping", "version": version], timeout: remaining)
            return (reply["mapping"] as? [NSNumber])?.map(\.intValue)
        }
        async let first = sendWithinCommandBudget(1)
        async let second = sendWithinCommandBudget(2)
        let handoffRemaining = max(0, commandDeadline - ProcessInfo.processInfo.systemUptime)
        await fulfillment(of: [bothSent], timeout: handoffRemaining)
        for _ in 0..<50 where transport.commands.count < 2 { await drainCallbacks() }
        XCTAssertEqual(transport.commands.count, 2)
        var sequences: [Int: String] = [:]
        for bytes in transport.commands {
            let print = try XCTUnwrap((try JSONSerialization.jsonObject(with: bytes) as? [String: Any])?["print"] as? [String: Any])
            sequences[try XCTUnwrap(print["version"] as? Int)] = try XCTUnwrap(print["sequence_id"] as? String)
        }
        let one = try XCTUnwrap(sequences[1]), two = try XCTUnwrap(sequences[2])
        func reply(_ sequence: String, _ mapping: Int) -> Data {
            json("{\"print\":{\"command\":\"get_auto_nozzle_mapping\",\"sequence_id\":\"\(sequence)\",\"result\":\"success\",\"mapping\":[\(mapping)]}}")
        }
        // One batch: another client's reply, the second command's reply, a
        // report, the first command's reply, a repeat of it, another report.
        transport.emit(.message(reply("1", 99)))
        transport.emit(.message(reply(two, 2)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":5}}"#)))
        transport.emit(.message(reply(one, 1)))
        transport.emit(.message(reply(one, 11)))
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"mc_percent":6}}"#)))
        let (a, b) = try await (first, second)
        XCTAssertEqual(a, [1], "The first reply under a sequence answers it")
        XCTAssertEqual(b, [2])
        await drainCallbacks()
        XCTAssertEqual(store.snapshot?.progress, 6, "Reports around replies are still applied, in order")
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(transport.commands.count, 2, "Matching replies never sends anything")
        XCTAssertEqual(transport.fullStatusRequests, 0, "Unmatched replies are not malformed reports")
    }

    /// Repeated reports and a reconnect change nothing the owner can see beyond
    /// the phase and its message, so nothing else publishes: an equal write to
    /// a @Published value would still re-render every observer.
    func testUnchangedValuesNeverPublishAcrossReportsAndReconnects() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        await settleDeviceIdentityFixture(store)
        var willChange = 0, skipWillChange = 0, counts: [String: Int] = [:]
        let subscriptions = [
            store.objectWillChange.sink { willChange += 1 },
            store.skipObjects.objectWillChange.sink { skipWillChange += 1 },
            store.$endpoint.dropFirst().sink { _ in counts["endpoint", default: 0] += 1 },
            store.$savedAccessCodeAvailable.dropFirst().sink { _ in counts["savedCode", default: 0] += 1 },
            store.$flowProfiles.dropFirst().sink { _ in counts["flowProfiles", default: 0] += 1 },
            store.$flowProfilesVersion.dropFirst().sink { _ in counts["flowVersion", default: 0] += 1 },
            store.$connectionUsesRemoteAccess.dropFirst().sink { _ in counts["remote", default: 0] += 1 },
            store.$skipObjectsObservation.dropFirst().sink { _ in counts["skip", default: 0] += 1 },
            store.$snapshot.dropFirst().sink { _ in counts["snapshot", default: 0] += 1 },
            store.$message.dropFirst().sink { _ in counts["message", default: 0] += 1 }
        ]
        defer { withExtendedLifetime(subscriptions) {}; store.disconnect() }

        transport.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        transport.emit(.message(fullStatus(progress: 1))); transport.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks()
        XCTAssertEqual(willChange, 0, "Identical reports re-render nothing")

        transport.emit(.interrupted("Synthetic interruption.")); await drainCallbacks()
        XCTAssertEqual(store.phase, .reconnecting)
        let interrupted = willChange
        store.checkFreshness(); store.checkFreshness()
        XCTAssertEqual(willChange, interrupted, "Waiting out the backoff publishes nothing")
        fixture.clock.advance(2); store.checkFreshness()
        XCTAssertEqual(store.phase, .connecting); XCTAssertEqual(fixture.transports.count, 2)
        let resumed = try XCTUnwrap(fixture.transports.last)
        resumed.emit(.subscribed); resumed.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        XCTAssertEqual(store.phase, .connected); XCTAssertEqual(store.snapshot?.progress, 1)
        for name in ["endpoint", "savedCode", "flowProfiles", "flowVersion", "remote", "skip", "snapshot"] {
            XCTAssertNil(counts[name], "\(name) republished an unchanged value")
        }
        XCTAssertEqual(counts["message"], 2, "Only the reconnect message appeared and cleared")
        XCTAssertEqual(skipWillChange, 0, "Closing an already empty skip-object store publishes nothing")
    }

    /// The pipeline parses and reduces where the transport delivers (here a
    /// background queue), and a read's messages reach the main actor finished,
    /// in order, in one hop.
    func testPipelineDecodesWhereTheTransportDeliversAndHopsOncePerRead() async throws {
        let batches = PipelineBatches()
        let delivered = expectation(description: "One main-actor hop for the read")
        batches.onReceive = { delivered.fulfill() }
        let pipeline = StudioPrinterReportPipeline { items in
            MainActor.assertIsolated()
            batches.received.append(items); batches.onReceive?()
        }
        let receipt = h2cReceipt(100)
        let full = fullStatus(progress: 1)
        let delta = json(#"{"print":{"command":"push_status","msg":1,"mc_percent":2}}"#)
        let reply = json(#"{"print":{"command":"set_bed_temp","sequence_id":"77","result":"success"}}"#)
        let version = json(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.02.00.00"}]}}"#)
        let tooDeep = Data(String(repeating: "[", count: 40).utf8)
        DispatchQueue.global(qos: .utility).async {
            StudioLANReadGroup.perform {
                pipeline.receive(.message(full), receipt: receipt)
                pipeline.receive(.subscribed, receipt: receipt)
                pipeline.receive(.message(full), receipt: receipt)
                pipeline.receive(.message(delta), receipt: receipt)
                pipeline.receive(.message(reply), receipt: receipt)
                pipeline.receive(.message(Data("{".utf8)), receipt: receipt)
                pipeline.receive(.message(version), receipt: receipt)
                pipeline.receive(.message(tooDeep), receipt: receipt)
                pipeline.receive(.delivery(sequence: "77", acknowledged: true), receipt: receipt)
            }
        }
        await fulfillment(of: [delivered], timeout: 10)
        await drainCallbacks()
        XCTAssertEqual(batches.received.count, 1, "The whole read crossed to the main actor once")
        let items = try XCTUnwrap(batches.received.first)
        XCTAssertEqual(items.count, 9)
        XCTAssertNil(items[0].report?.reduction, "Before its SUBACK the connection's reducer sees nothing")
        XCTAssertNotNil(items[0].report, "It is still parsed once, for a possible command reply")
        guard case .subscribed = items[1].event else { return XCTFail("Order changed") }
        XCTAssertNil(items[1].report)
        let fullResult = try XCTUnwrap(items[2].report?.reduction).get()
        XCTAssertEqual(fullResult.update?.snapshot.progress, 1)
        XCTAssertTrue(fullResult.acceptedStatusUpdate); XCTAssertTrue(fullResult.hasFullStatus)
        XCTAssertEqual(fullResult.update?.control, fullResult.update.map { StudioPrintControlReport($0.snapshot) })
        XCTAssertEqual(fullResult.update?.milestone, fullResult.update?.snapshot.milestone)
        XCTAssertEqual(items[2].report?.tree?["print"]?.object?["mc_percent"]?.integer, 1, "One parsed tree is shared")
        XCTAssertNil(items[2].report?.reply, "A status report is never a command reply")
        let deltaResult = try XCTUnwrap(items[3].report?.reduction).get()
        XCTAssertEqual(deltaResult.update?.snapshot.progress, 2)
        XCTAssertEqual(deltaResult.update?.snapshot.bedTemperature, 55, "Merged onto the full report before it")
        XCTAssertEqual(items[4].report?.reply?.route, "print.set_bed_temp")
        XCTAssertEqual(items[4].report?.reply?.sequence, "77")
        XCTAssertEqual(items[4].report?.reply?.payload["result"] as? String, "success")
        XCTAssertThrowsError(try XCTUnwrap(items[5].report?.reduction).get()) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .malformedJSON)
        }
        XCTAssertEqual(items[5].report?.exceedsBounds, false)
        XCTAssertEqual(items[6].report?.isVersionReply, true)
        XCTAssertEqual(try XCTUnwrap(items[6].report?.reduction).get().update?.snapshot.firmware, "01.02.00.00")
        XCTAssertEqual(items[7].report?.exceedsBounds, true, "Over the bounds: not parsed off the main actor")
        guard case .delivery = items[8].event else { return XCTFail("Order changed") }
    }

    /// Everything that arrives while a hop is pending rides along with it;
    /// after the hop runs, the next event schedules a new one.
    func testPipelineCoalescesEverythingThatArrivesBeforeTheMainActorRuns() async throws {
        let batches = PipelineBatches()
        let pipeline = StudioPrinterReportPipeline { batches.received.append($0) }
        // Delivered on the main thread, as the test transports do: the hop
        // cannot run until this test yields.
        pipeline.receive(.subscribed, receipt: h2cReceipt(100))
        for progress in 1...5 { pipeline.receive(.message(fullStatus(progress: progress)), receipt: h2cReceipt(100)) }
        XCTAssertTrue(batches.received.isEmpty)
        await drainCallbacks()
        XCTAssertEqual(batches.received.count, 1)
        XCTAssertEqual(batches.received.first?.compactMap { try? $0.report?.reduction?.get().update?.snapshot.progress },
                       [1, 2, 3, 4, 5])
        pipeline.receive(.message(fullStatus(progress: 6)), receipt: h2cReceipt(100))
        await drainCallbacks()
        XCTAssertEqual(batches.received.count, 2, "After a hop runs, the next message schedules a new one")
        XCTAssertEqual(batches.received.last?.count, 1)
    }

    /// The pipeline reduces every message after SUBACK, while the store may
    /// consume a command reply instead of reducing it. That is equivalent only
    /// because no reply changes reducer state (get_version answers are reduced
    /// either way). This holds for every route the app may publish.
    func testNoCommandReplyChangesReducerState() throws {
        XCTAssertFalse(StudioMQTTCodec.appCommandRoutes.contains("print.push_status"))
        let base = fullStatus(progress: 7)
        let delta = json(#"{"print":{"command":"push_status","msg":1,"mc_percent":8,"bed_temper":61}}"#)
        for route in StudioMQTTCodec.appCommandRoutes.sorted() where route != "info.get_version" {
            let parts = route.split(separator: ".", maxSplits: 1).map(String.init)
            let reply = try JSONSerialization.data(withJSONObject: [parts[0]: [
                "command": parts[1], "sequence_id": "1", "result": "success", "gcode_state": "FAILED", "mc_percent": 99
            ]])
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
            XCTAssertEqual(StudioPrinterReportPipeline.commandReply(object)?.route, route)
            var reference = StudioPrinterTelemetryReducer(), probe = StudioPrinterTelemetryReducer()
            _ = try reference.consume(base); _ = try probe.consume(base)
            XCTAssertNil(try probe.consume(reply), route)
            XCTAssertFalse(probe.acceptedStatusUpdate, route)
            let expected = try reference.consume(delta), actual = try probe.consume(delta)
            XCTAssertEqual(expected, actual, route); XCTAssertEqual(expected?.reportTree, actual?.reportTree, route)
        }
    }

    /// Skip objects read the reducer's parsed envelope instead of the bytes.
    func testSkipObjectContextFromParsedTreeMatchesTheBytes() throws {
        let task = StudioPrinterTaskIdentity(transportSessionID: UUID(), printerSerialSHA256: String(repeating: "a", count: 64),
            jobID: "71", taskID: nil, filename: "opaque-current-file", state: "RUNNING",
            receivedAt: h2cReceipt(100).receivedAt, receivedUptime: 100)
        let fun = String((UInt64(1) << 49) | (UInt64(1) << 31), radix: 16)
        let reports = [
            json("{\"print\":{\"command\":\"push_status\",\"msg\":0,\"job_id\":71,\"gcode_file\":\"opaque-current-file\",\"gcode_state\":\"RUNNING\",\"plate_idx\":2,\"s_obj\":[3],\"fun\":\"\(fun)\",\"print_type\":\"local\",\"device\":{\"type\":1}}}"),
            json(#"{"print":{"command":"push_status","msg":1,"bed_temper":56}}"#),
            json(#"{"print":{"command":"set_bed_temp","sequence_id":"1"}}"#),
            json("{broken")
        ]
        var byData: StudioSkipObjectsContext?, byTree: StudioSkipObjectsContext?
        for data in reports {
            let tree = (try? StudioPrinterTelemetryReducer.parse(data).tree) ?? [:]
            byData = StudioSkipObjectsContext.updated(byData, data: data, task: task, receipt: h2cReceipt(100))
            byTree = StudioSkipObjectsContext.updated(byTree, root: tree, task: task, receipt: h2cReceipt(100))
            XCTAssertEqual(byData, byTree)
        }
        XCTAssertEqual(byTree?.plate, 2); XCTAssertEqual(byTree?.skipped, [3])
        XCTAssertNil(StudioSkipObjectsContext.updated(byTree, root: try StudioPrinterTelemetryReducer.parse(reports[0]).tree,
                                                      task: nil, receipt: h2cReceipt(100)))
    }
}

extension StudioDeviceStoreTests {
    func testFirmwareUpdateBlocksAllActuationRoutesInBothDeliveryModes() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","bed_temper":25,"upgrade_state":{"status":"DOWNLOADING","progress":"10"}}}"#)))
        await drainCallbacks()
        await settleDeviceIdentityFixture(store)
        XCTAssertEqual(store.phase, .connected)
        defer { store.disconnect() }
        let blocked: [[String: Any]] = [
            ["command": "resume"], StudioPrinterErrorCommand.hmsResume(printError: 1, jobID: "1"),
            ["command": "ams_control", "param": "resume"], ["command": "ams_control", "param": "feed"],
            ["command": "print_speed", "param": "2"], ["command": "set_fan"], ["command": "set_airduct"],
            StudioPrinterErrorCommand.hmsIgnore(printError: 1, jobID: "1"),
            StudioPrinterErrorCommand.idleIgnore(printError: 1)
        ]
        for command in blocked {
            for awaitReply in [true, false] {
                do {
                    _ = try await store.sendControlCommand(command, timeout: 0.05, awaitReply: awaitReply)
                    XCTFail("Update must block \(command) (awaitReply: \(awaitReply))")
                } catch { XCTAssertEqual(error as? StudioLANCommandError, .printerUpdating) }
                XCTAssertTrue(transport.commands.isEmpty)
            }
        }
        for command in ["stop", "pause"] {
            _ = try await store.sendControlCommand(["command": command], timeout: 0.05, awaitReply: false)
        }
        XCTAssertEqual(transport.commands.count, 2, "Stop and pause remain available")
    }

    func testLocalDialogCloseStillPassesFirmwareUpdateGate() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.last)
        transport.emit(.subscribed)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","bed_temper":25,"upgrade_state":{"status":"DOWNLOADING","progress":"10"}}}"#)))
        await drainCallbacks()
        await settleDeviceIdentityFixture(store)
        XCTAssertEqual(store.phase, .connected)
        _ = try await store.sendControlCommand(StudioPrinterErrorCommand.closeNotice(printError: 1),
                                              envelope: "system", timeout: 0.05, awaitReply: false)
        XCTAssertEqual(transport.commands.count, 1, "The dialog close notice remains available")
        store.disconnect()
    }

    func testFilamentQuickActionRejectsChangedRoutingAndNozzleBeforeTransport() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.last)
        transport.emit(.subscribed); transport.emit(.message(json(StudioDeviceUIFixture.sync)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        let slot = StudioFilamentSlot(amsID: 0, slotID: 0)
        let current = try XCTUnwrap(StudioFilamentConfirmationScope.capture(slot: slot, device: store))
        let staleRouting = StudioFilamentConfirmationScope(serial: current.serial, session: current.session,
            routing: current.routing + "changed", extruder: current.extruder, nozzleID: current.nozzleID,
            nozzleDiameter: current.nozzleDiameter, nozzleType: current.nozzleType)
        let staleNozzle = StudioFilamentConfirmationScope(serial: current.serial, session: current.session,
            routing: current.routing, extruder: current.extruder, nozzleID: current.nozzleID,
            nozzleDiameter: 99, nozzleType: current.nozzleType)
        for scope in [staleRouting, staleNozzle] {
            let result = await StudioFilamentQuickActions.load(slot, device: store, expectedScope: scope)
            guard case .blocked = result else { XCTFail("Changed scope must block"); continue }
            XCTAssertTrue(transport.commands.isEmpty)
        }
        store.disconnect()
    }

    func testConfirmedFilamentSessionCannotCrossSamePrinterReconnect() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let first = try XCTUnwrap(fixture.transports.last)
        first.emit(.subscribed); first.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        let reviewedSession = store.activitySessionID
        store.disconnect()
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let second = try XCTUnwrap(fixture.transports.last)
        second.emit(.subscribed); second.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        XCTAssertNotEqual(store.activitySessionID, reviewedSession)
        do {
            _ = try await store.sendFilamentCommand(["command": "ams_get_rfid", "ams_id": 0, "slot_id": 0], expectedSession: reviewedSession)
            XCTFail("A retired confirmation must not send")
        } catch { XCTAssertEqual(error as? StudioLANCommandError, .notConnected) }
        XCTAssertTrue(first.commands.isEmpty)
        XCTAssertTrue(second.commands.isEmpty)
        store.disconnect()
    }

    func testPendingControlStillBlocksStopWithoutReplayingEitherCommand() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.last)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 1)))
        await drainCallbacks()
        let pending = Task { _ = try? await store.sendControlCommand(["command": "pause"], timeout: 5) }
        for _ in 0..<50 where transport.commands.isEmpty { await drainCallbacks() }
        XCTAssertEqual(transport.commands.count, 1)
        do {
            _ = try await store.sendControlCommand(["command": "stop"], timeout: 0.05, awaitReply: false)
            XCTFail("Current busy gate must be visible")
        } catch { XCTAssertEqual(error as? StudioFilamentCommandError, .busy) }
        XCTAssertEqual(transport.commands.count, 1, "The blocked stop must not be sent or replayed")
        store.disconnect()
        await pending.value
    }

    /// Firmware upgrade state lives only in the raw report (equality-ignored
    /// reportTree). An upgrade_state-only report must still reach the Firmware
    /// page and, above all, the gate that refuses heat and motion during an update.
    func testUpgradeStateOnlyReportUpdatesTheFirmwareGateAndPublishes() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"sequence_id":"1","printer_type":"O1C2","gcode_state":"IDLE","bed_temper":25,"upgrade_state":{"status":"IDLE","progress":"0","new_version_state":2}}}"#)))
        await drainCallbacks()
        await settleDeviceIdentityFixture(store)
        XCTAssertEqual(store.phase, .connected)
        XCTAssertEqual(store.snapshot?.firmwareUpgradeState.isUpdating, false)
        var published: [StudioPrinterSnapshot?] = []
        let subscription = store.$snapshot.dropFirst().sink { published.append($0) }
        defer { subscription.cancel(); store.disconnect() }

        // An OTA starts: no decoded field changes, only upgrade_state.
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"sequence_id":"2","upgrade_state":{"status":"DOWNLOADING","progress":"10"}}}"#)))
        await drainCallbacks()
        XCTAssertEqual(published.count, 1, "An upgrade_state-only change is a display change")
        XCTAssertEqual(store.snapshot?.firmwareUpgradeState.isUpdating, true)
        XCTAssertEqual(store.snapshot?.firmwareUpgradeState.progress, 10)
        do {
            _ = try await store.sendPrinterCommand(["command": "set_nozzle_temp", "target": 200], timeout: 0.05)
            XCTFail("Heating must be refused while the firmware updates")
        } catch { XCTAssertEqual(error as? StudioLANCommandError, .printerUpdating) }
        XCTAssertTrue(transport.commands.isEmpty, "The refused command is never sent")

        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"sequence_id":"3","upgrade_state":{"progress":"40"}}}"#)))
        await drainCallbacks()
        XCTAssertEqual(published.count, 2, "Firmware progress keeps moving")
        XCTAssertEqual(store.snapshot?.firmwareUpgradeState.progress, 40)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"sequence_id":"4","upgrade_state":{"progress":"40"}}}"#)))
        await drainCallbacks()
        XCTAssertEqual(published.count, 2, "An unchanged upgrade_state is not a display change")

        // The update finishes, again with no decoded change: the gate opens.
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"sequence_id":"5","upgrade_state":{"status":"UPGRADE_SUCCESS","progress":"100"}}}"#)))
        await drainCallbacks()
        XCTAssertEqual(published.count, 3)
        XCTAssertEqual(store.snapshot?.firmwareUpgradeState.isUpdating, false)
        do {
            _ = try await store.sendPrinterCommand(["command": "set_nozzle_temp", "target": 200], timeout: 0.05)
            XCTFail("This synthetic printer never answers")
        } catch { XCTAssertEqual(error as? StudioLANCommandError, .timeout) }
        XCTAssertEqual(transport.commands.count, 1, "After the update the command is sent once")
    }

    /// Print options (xcam), the camera source (ipcam) and job identity are
    /// read from the raw report too: a change to only one of them publishes.
    func testXcamOnlyChangePublishesLikeOtherFeatureFields() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed)
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","bed_temper":25,"xcam":{"printing_monitor":false,"halt_print_sensitivity":"medium"},"ipcam":{"rtsp_url":"disable"},"task_id":"0"}}"#)))
        await drainCallbacks()
        var published = 0
        let subscription = store.$snapshot.dropFirst().sink { _ in published += 1 }
        defer { subscription.cancel(); store.disconnect() }

        let xcam = json(#"{"print":{"command":"push_status","msg":1,"xcam":{"printing_monitor":true}}}"#)
        transport.emit(.message(xcam)); await drainCallbacks()
        XCTAssertEqual(published, 1, "A print-option toggle reported only in xcam must settle")
        XCTAssertEqual(store.snapshot?.reportTree["xcam"]?.object?["printing_monitor"]?.bool, true)
        XCTAssertEqual(store.snapshot?.reportTree["xcam"]?.object?["halt_print_sensitivity"]?.text, "medium")
        transport.emit(.message(xcam)); await drainCallbacks()
        XCTAssertEqual(published, 1, "The same xcam report again is a no-op")

        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"ipcam":{"rtsp_url":"rtsps://192.168.1.10/streaming/live/1"}}}"#)))
        await drainCallbacks()
        XCTAssertEqual(published, 2, "A camera source change reaches the camera views")
        transport.emit(.message(json(#"{"print":{"command":"push_status","msg":1,"task_id":"812"}}"#)))
        await drainCallbacks()
        XCTAssertEqual(published, 3, "Job identity reaches the error dialog")
        XCTAssertEqual(store.snapshot?.reportTree["task_id"]?.scalarText, "812")
        XCTAssertTrue(transport.commands.isEmpty)
    }

    /// sequence_id changes with every message; it is never a display change.
    func testSequenceIDOnlyChangesNeverPublish() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        func full(_ sequence: Int) -> Data {
            json("{\"print\":{\"command\":\"push_status\",\"msg\":0,\"sequence_id\":\"\(sequence)\",\"printer_type\":\"O1C2\",\"gcode_state\":\"IDLE\",\"bed_temper\":25,\"upgrade_state\":{\"status\":\"IDLE\"},\"xcam\":{\"printing_monitor\":true},\"ipcam\":{\"rtsp_url\":\"disable\"}}}")
        }
        transport.emit(.subscribed); transport.emit(.message(full(1)))
        await drainCallbacks()
        XCTAssertEqual(store.phase, .connected)
        await settleDeviceIdentityFixture(store)
        var willChange = 0, published = 0
        let subscriptions = [
            store.objectWillChange.sink { willChange += 1 },
            store.$snapshot.dropFirst().sink { _ in published += 1 }
        ]
        defer { withExtendedLifetime(subscriptions) {}; store.disconnect() }

        for sequence in 2...4 {
            transport.emit(.message(json("{\"print\":{\"command\":\"push_status\",\"msg\":1,\"sequence_id\":\"\(sequence)\"}}")))
            await drainCallbacks()
        }
        transport.emit(.message(full(5))); await drainCallbacks()
        transport.emit(.message(full(6))); transport.emit(.message(full(7))); await drainCallbacks()
        XCTAssertEqual(store.snapshot?.reportTree["sequence_id"]?.scalarText, "1", "Nothing was republished")
        XCTAssertEqual(published, 0); XCTAssertEqual(willChange, 0)
    }

    /// Queued reports keep only what the store reads: a decoded message drops
    /// its bytes, while one over the parse bounds keeps them for the reply parse.
    func testQueuedReportsDropTheirBytesUnlessTheStoreMayReparseThem() async throws {
        let batches = PipelineBatches()
        let pipeline = StudioPrinterReportPipeline { batches.received.append($0) }
        let tooDeep = Data(String(repeating: "[", count: 40).utf8)
        pipeline.receive(.subscribed, receipt: h2cReceipt(100))
        pipeline.receive(.message(fullStatus(progress: 1)), receipt: h2cReceipt(100))
        pipeline.receive(.message(json("{broken")), receipt: h2cReceipt(100))
        pipeline.receive(.message(tooDeep), receipt: h2cReceipt(100))
        await drainCallbacks()
        let items = try XCTUnwrap(batches.received.first)
        let bytes = items.map { item -> Data? in
            if case .message(let data) = item.event { return data }
            return nil
        }
        XCTAssertEqual(bytes, [nil, Data(), Data(), tooDeep])
        XCTAssertEqual(try XCTUnwrap(items[1].report?.reduction).get().update?.snapshot.progress, 1)
        XCTAssertEqual(items[1].report?.tree?["print"]?.object?["mc_percent"]?.integer, 1, "The parsed tree is kept")
    }

    /// A reply over the parse bounds still answers its command: its bytes
    /// survive the queue for the store's unbounded parse.
    func testOverBoundsCommandReplyStillMatchesItsCommand() async throws {
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let transport = try XCTUnwrap(fixture.transports.first)
        transport.emit(.subscribed); transport.emit(.message(fullStatus(progress: 1))); await drainCallbacks()
        defer { store.disconnect() }
        @MainActor func mappingResult() async throws -> String? {
            let reply = try await store.sendPrinterCommand(["command": "get_auto_nozzle_mapping", "version": 1], timeout: 5)
            return reply["result"] as? String
        }
        async let reply = mappingResult()
        for _ in 0..<50 where transport.commands.isEmpty { await drainCallbacks() }
        let sent = try XCTUnwrap(transport.commands.first)
        let print = try XCTUnwrap((try JSONSerialization.jsonObject(with: sent) as? [String: Any])?["print"] as? [String: Any])
        let sequence = try XCTUnwrap(print["sequence_id"] as? String)
        let deep = String(repeating: "[", count: 40) + String(repeating: "]", count: 40)
        let answer = json("{\"print\":{\"command\":\"get_auto_nozzle_mapping\",\"sequence_id\":\"\(sequence)\",\"result\":\"success\",\"deep\":\(deep)}}")
        XCTAssertThrowsError(try StudioPrinterTelemetryReducer.parse(answer)) {
            XCTAssertEqual($0 as? StudioPrinterTelemetryError, .tooDeep)
        }
        transport.emit(.message(answer))
        let value = try await reply
        XCTAssertEqual(value, "success")
        XCTAssertEqual(transport.commands.count, 1)
    }
}


extension StudioDeviceStoreTests {
    func testA2LTypedControlSenderEmitsI3DirectionsAndRejects81BeforeTransport() async throws {
        for mqtt in [false, true] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.last)
            transport.emit(.subscribed)
            let flags = mqtt ? #", "cfg":"0","fun":"c000000000","aux":"0","stat":"0""# : ""
            transport.emit(.message(json(#"{"print":{"command":"push_status","msg":0,"printer_type":"N9","gcode_state":"IDLE","home_flag":7,"bed_temper":25,"bed_target_temper":0"# + flags + "}}")))
            for _ in 0..<50 where !store.canSendControlCommands { await drainCallbacks() }
            XCTAssertTrue(store.canSendControlCommands)
            let fallback = try XCTUnwrap(store.snapshot)
            transport.onCommandSent = { [weak transport] _ in
                guard let transport, let bytes = transport.commands.last,
                      let root = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let fields = root["print"] as? [String: Any],
                      let sequence = fields["sequence_id"] as? String,
                      let command = fields["command"] as? String else { return XCTFail("Expected one synthetic print-envelope command") }
                let reply: [String: Any] = ["print": ["command": command, "sequence_id": sequence, "result": "success"]]
                guard let bytes = try? JSONSerialization.data(withJSONObject: reply) else { return XCTFail("Synthetic reply encoding") }
                transport.emit(.message(bytes))
            }
            var outcome: StudioPrintControlOutcome?
            for axis in [StudioPrintControlAxis.y, .z] {
                for request in [-1, 1] {
                    let previous = transport.commands.count
                    let succeeded: Bool = await withCheckedContinuation { continuation in
                        StudioPrintControlSender.send(.jog(axis, millimetres: request), device: store, fallback: fallback,
                            outcome: .init(get: { outcome }, set: { outcome = $0 }),
                            completion: { continuation.resume(returning: $0) })
                    }
                    XCTAssertTrue(succeeded)
                    XCTAssertEqual(transport.commands.count, previous + 1, "One reviewed action sends once")
                    let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(transport.commands.last)) as? [String: Any])
                    let sent = try XCTUnwrap(root["print"] as? [String: Any])
                    let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: [
                        "model": "N9", "mqtt": mqtt, "axis": axis.rawValue,
                        "requested_mm": request, "actual_command": sent], options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
                    attachment.name = "A2L-fake-transport-\(mqtt ? "mqtt" : "gcode")-\(axis.rawValue)-\(request)"
                    attachment.lifetime = .keepAlways; add(attachment)
                    if mqtt {
                        XCTAssertEqual(sent["command"] as? String, "xyz_ctrl")
                        XCTAssertEqual(sent["dir"] as? Int, -request)
                    } else {
                        XCTAssertEqual(sent["command"] as? String, "gcode_line")
                        XCTAssertTrue((sent["param"] as? String)?.contains("G1 " + axis.rawValue + String(format: "%0.1f", Double(-request)) + " ") == true)
                    }
                }
            }
            for target in [0, 80, 81] {
                let previous = transport.commands.count
                let succeeded: Bool = await withCheckedContinuation { continuation in
                    StudioPrintControlSender.send(.bedTemperature(target), device: store, fallback: fallback,
                        outcome: .init(get: { outcome }, set: { outcome = $0 }),
                        completion: { continuation.resume(returning: $0) })
                }
                XCTAssertEqual(succeeded, target <= 80)
                XCTAssertEqual(transport.commands.count, previous + (target <= 80 ? 1 : 0), "81°C must be rejected before transport; 0/off and80°C retained")
                if target == 81 {
                    guard case .failed(let reason)? = outcome?.phase else { XCTFail("81°C must have a refused outcome"); continue }
                    XCTAssertTrue(reason.contains("80"))
                }
            }
            transport.onCommandSent = nil
            store.disconnect()
        }
    }
}


extension StudioDeviceStoreTests {
    func testKnownFleetBedLimitsRejectBeforeTypedTransport() async throws {
        for (model, maximum) in [("N1", 80), ("N2S", 100), ("N9", 80), ("C11", 100), ("C12", 100), ("C13", 110), ("BL-P001", 110), ("BL-P002", 110), ("N7", 110)] {
        for mqtt in [false, true] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.last)
            transport.emit(.subscribed)
            let flags = mqtt ? #", "cfg":"0","fun":"c000000000","aux":"0","stat":"0""# : ""
            transport.emit(.message(json((#"{"print":{"command":"push_status","msg":0,"printer_type":"MODEL","gcode_state":"IDLE","home_flag":7,"bed_temper":25,"bed_target_temper":0"# + flags + "}}").replacingOccurrences(of: "MODEL", with: model))))
            for _ in 0..<50 where !store.canSendControlCommands { await drainCallbacks() }
            XCTAssertTrue(store.canSendControlCommands)
            await waitForPositiveFixtureHistory(store)
            let fallback = try XCTUnwrap(store.snapshot)
            transport.onCommandSent = { [weak transport] _ in
                guard let transport, let bytes = transport.commands.last,
                      let root = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let fields = root["print"] as? [String: Any],
                      let sequence = fields["sequence_id"] as? String,
                      let command = fields["command"] as? String else { return XCTFail("Expected one synthetic print-envelope command") }
                let reply: [String: Any] = ["print": ["command": command, "sequence_id": sequence, "result": "success"]]
                guard let bytes = try? JSONSerialization.data(withJSONObject: reply) else { return XCTFail("Synthetic reply encoding") }
                transport.emit(.message(bytes))
            }
            var outcome: StudioPrintControlOutcome?
            for target in [0, maximum, maximum + 1] {
                let previous = transport.commands.count
                let succeeded: Bool = await withCheckedContinuation { continuation in
                    StudioPrintControlSender.send(.bedTemperature(target), device: store, fallback: fallback,
                        outcome: .init(get: { outcome }, set: { outcome = $0 }),
                        completion: { continuation.resume(returning: $0) })
                }
                let evidence: [String: Any] = ["model": model, "mqtt": mqtt, "target": target,
                    "maximum": maximum, "sent_delta": transport.commands.count - previous,
                    "actual_packet": transport.commands.count > previous ? String(decoding: transport.commands.last!, as: UTF8.self) : "none"]
                let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
                attachment.name = "Fleet-bed-\(model)-\(mqtt)-\(target)"; attachment.lifetime = .keepAlways; add(attachment)
                XCTAssertEqual(succeeded, target <= maximum)
                XCTAssertEqual(transport.commands.count, previous + (target <= maximum ? 1 : 0), "\(model): over-limit rejected before transport; off and official limit retained")
                if target > maximum {
                    guard case .failed(let reason)? = outcome?.phase else { XCTFail("Over-limit must have a refused outcome"); continue }
                    XCTAssertTrue(reason.contains(String(maximum)))
                }
            }
            transport.onCommandSent = nil
            store.disconnect()
        }
        }
    }
}


private final class A2LHeldHistory: StudioModelRestrictionPersistence, @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    func read(serialHash: String) throws -> Bool { gate.wait(); return false }
    func recordH3C(serialHash: String) throws { XCTFail("Unexpected H3C persistence") }
    func release() { gate.signal() }
}

extension StudioDeviceStoreTests {
    func testA2LUnloadWaitsForHeldIdentityHistoryThenSendsOnce() async throws {
        let persistence = A2LHeldHistory()
        defer { persistence.release() }
        let history = StudioModelRestrictionHistory(persistence: persistence)
        let fixture = DeviceStoreFixture(receipt: h2cReceipt(100), modelHistory: history)
        let store = fixture.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        defer { store.disconnect() }
        let transport = try XCTUnwrap(fixture.transports.last)
        transport.emit(.subscribed)
        transport.emit(.message(try a2lUnloadReport(material: "PLA", filament: "GFA00", subBrand: "PLA Basic", external: true)))
        let deadline = ContinuousClock.now + .seconds(5)
        while !store.canSendControlCommands && ContinuousClock.now < deadline { await drainCallbacks() }
        XCTAssertTrue(store.canSendControlCommands)
        XCTAssertEqual(store.printerIdentity, .supported)
        XCTAssertNotNil(store.identityChangeBlock)
        let slot = StudioFilamentSlot(amsID: 255, slotID: 0)
        let first = await StudioFilamentQuickActions.unload(slot, device: store)
        guard case .failed(let reason) = first else { return XCTFail("Held history must refuse the actual unload: \(first)") }
        XCTAssertEqual(reason, "Waiting to identify this printer before changing it.")
        XCTAssertEqual(transport.commands.count, 0)
        transport.onCommandSent = { [weak transport] _ in
            guard let transport, let data = transport.commands.last,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let fields = root["print"] as? [String: Any], let sequence = fields["sequence_id"] as? String,
                  let command = fields["command"] as? String else { return XCTFail("Expected synthetic command") }
            transport.emit(.message(try! JSONSerialization.data(withJSONObject: ["print": ["command": command, "sequence_id": sequence, "result": "success"]])))
        }
        persistence.release()
        while store.identityChangeBlock != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(store.identityChangeBlock)
        guard store.identityChangeBlock == nil else { return }
        let second = await StudioFilamentQuickActions.unload(slot, device: store)
        XCTAssertEqual(second, .sent)
        XCTAssertEqual(transport.commands.count, 1)
        print("A2L_HELD_HISTORY before=0 after=\(transport.commands.count)")
    }

    func testA2LAutomaticUnloadRejectsSoftUnknownAndExternalTPUBeforeTransport() async throws {
        for (material, filament, brand, external, allowed) in [("TPU", "GFU90", "TPU 90A", true, false),
            ("TPU", "GFU00", "TPU 95A HF", true, false),
            ("TPU", "GFU99", "", true, false),
            ("TPU", "", "", true, false),
            ("TPU-AMS", "GFU98", "TPU for AMS", true, false),
            ("", "", "", true, false),
            ("PLA", "GFU90", "PLA", true, false),
            ("TPU", "GFU90", "TPU 90A", false, false),
            ("TPU-AMS", "GFU98", "TPU for AMS", false, true),
            ("TPU-AMS", "GFU02", "Generic TPU for AMS", false, true),
            ("PLA", "GFA00", "PLA Basic", true, true)] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.last)
            transport.emit(.subscribed)
            transport.emit(.message(try a2lUnloadReport(material: material, filament: filament, subBrand: brand, external: external)))
            for _ in 0..<50 where !store.canSendControlCommands { await drainCallbacks() }
            XCTAssertTrue(store.canSendControlCommands)
            XCTAssertEqual(store.printerIdentity, .supported)
            await waitForPositiveFixtureHistory(store)
            XCTAssertNil(store.identityChangeBlock)
            let snapshot = try XCTUnwrap(store.snapshot)
            let slot = StudioFilamentSlot(amsID: external ? 255 : 0, slotID: 0)
            XCTAssertTrue(snapshot.extruderHasFilament(0)); XCTAssertEqual(snapshot.loadedSlot(extruderID: 0), slot)
            transport.onCommandSent = { [weak transport] _ in
                guard let transport, let data = transport.commands.last,
                    let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let fields = root["print"] as? [String: Any], let sequence = fields["sequence_id"] as? String,
                    let command = fields["command"] as? String else { return XCTFail("Expected synthetic command") }
                transport.emit(.message(try! JSONSerialization.data(withJSONObject: ["print":["command":command,"sequence_id":sequence,"result":"success"]])))
            }
            let outcome = await StudioFilamentQuickActions.unload(slot, device: store)
            let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: ["material":material,"filament":filament,"external":external,"send_count":transport.commands.count,"actual_packet":transport.commands.last.map { String(decoding: $0, as: UTF8.self) } ?? "none"], options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
            attachment.name = "A2L-unload-\(filament)-\(external)"; attachment.lifetime = .keepAlways; add(attachment)
            XCTAssertEqual(transport.commands.count, allowed ? 1 : 0)
            if allowed { XCTAssertEqual(outcome, .sent) }
            else { guard case .blocked(let reason) = outcome else { XCTFail("Unsupported route/material must block before send: \(outcome)"); store.disconnect(); continue }; XCTAssertTrue(reason.contains("manual")) }
            transport.onCommandSent = nil; store.disconnect()
        }
    }

    private func a2lUnloadReport(material: String, filament: String, subBrand: String, external: Bool) throws -> Data {
        let tray: [String: Any] = ["id": external ? "255" : "0", "tray_type": material,
            "tray_info_idx": filament, "tray_sub_brands": subBrand, "tray_color": "FFFFFFFF",
            "nozzle_temp_min": "220", "nozzle_temp_max": "250"]
        let report: [String: Any] = ["command":"push_status", "msg":0, "printer_type":"N9", "gcode_state":"IDLE",
            "cfg":"0", "fun":"c000000000", "aux":"0", "stat":"0", "ams_status":0, "bed_temper":25,
            "device":["extruder":["state":0,"info":[["id":0,"info":2,"snow":external ? 65280 : 0,"star":65535,"temp":25,"hnow":0]]]],
            "ams":["ams_exist_bits":"1","tray_exist_bits":"1","ams":[["id":"0","info":"40000003","tray":external ? [] : [tray]]]],
            "vir_slot":external ? [tray] : []]
        return try JSONSerialization.data(withJSONObject: ["print":report])
    }

}

extension StudioDeviceStoreTests {
    func testP2SV2AliasRejects111BeforeTypedTransport() async throws {
        for (model, maximum) in [("N7-V2", 110)] {
        for mqtt in [false, true] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.last)
            transport.emit(.subscribed)
            let flags = mqtt ? #", "cfg":"0","fun":"c000000000","aux":"0","stat":"0""# : ""
            transport.emit(.message(json((#"{"print":{"command":"push_status","msg":0,"printer_type":"MODEL","gcode_state":"IDLE","home_flag":7,"bed_temper":25,"bed_target_temper":0"# + flags + "}}").replacingOccurrences(of: "MODEL", with: model))))
            for _ in 0..<50 where !store.canSendControlCommands { await drainCallbacks() }
            XCTAssertTrue(store.canSendControlCommands)
            await waitForPositiveFixtureHistory(store)
            let fallback = try XCTUnwrap(store.snapshot)
            transport.onCommandSent = { [weak transport] _ in
                guard let transport, let bytes = transport.commands.last,
                      let root = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let fields = root["print"] as? [String: Any],
                      let sequence = fields["sequence_id"] as? String,
                      let command = fields["command"] as? String else { return XCTFail("Expected one synthetic print-envelope command") }
                let reply: [String: Any] = ["print": ["command": command, "sequence_id": sequence, "result": "success"]]
                guard let bytes = try? JSONSerialization.data(withJSONObject: reply) else { return XCTFail("Synthetic reply encoding") }
                transport.emit(.message(bytes))
            }
            var outcome: StudioPrintControlOutcome?
            for target in [0, maximum, maximum + 1] {
                let previous = transport.commands.count
                let succeeded: Bool = await withCheckedContinuation { continuation in
                    StudioPrintControlSender.send(.bedTemperature(target), device: store, fallback: fallback,
                        outcome: .init(get: { outcome }, set: { outcome = $0 }),
                        completion: { continuation.resume(returning: $0) })
                }
                let evidence: [String: Any] = ["model": model, "mqtt": mqtt, "target": target,
                    "maximum": maximum, "sent_delta": transport.commands.count - previous,
                    "actual_packet": transport.commands.count > previous ? String(decoding: transport.commands.last!, as: UTF8.self) : "none"]
                let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
                attachment.name = "Fleet-bed-\(model)-\(mqtt)-\(target)"; attachment.lifetime = .keepAlways; add(attachment)
                XCTAssertEqual(succeeded, target <= maximum)
                XCTAssertEqual(transport.commands.count, previous + (target <= maximum ? 1 : 0), "\(model): over-limit rejected before transport; off and official limit retained")
                if target > maximum {
                    guard case .failed(let reason)? = outcome?.phase else { XCTFail("Over-limit must have a refused outcome"); continue }
                    XCTAssertTrue(reason.contains(String(maximum)))
                }
            }
            transport.onCommandSent = nil
            store.disconnect()
        }
        }
    }
}


extension StudioDeviceStoreTests {
    func testA2LUnloadNoncanonicalAndContradictoryReportsSendNoBytes() async throws {
        for (material, filament, brand, external, nozzle, unit, type, allowed) in [("   ", "", "", true, "", 0, 3, false),
            (" TPU ", "", "", true, "", 0, 3, false),
            ("UNKNOWN", "", "", true, "", 0, 3, false),
            ("ELASTIC_FUTURE", "", "", true, "", 0, 3, false),
            ("PLA", "gfu90", "", true, "", 0, 3, false),
            ("PLA", " GFU00 ", "", true, "", 0, 3, false),
            ("PLA", "GFA00", "TPU 90A", true, "", 0, 3, false),
            ("PLA", "GFA00", "PLA Basic", true, "GFU90", 0, 3, false),
            ("TPU-AMS", "GFU98", "", false, "GFU90", 0, 3, false),
            ("TPU-AMS", "GFU98", "", false, "", 128, 3, false),
            ("TPU-AMS", "GFU98", "", false, "", 0, 4, false),
            ("TPU-AMS", "GFU98", "", false, "", 0, 15, false),
            ("PLA", "GFA00", "PLA Basic", true, "", 0, 3, true),
            ("PETG", "GFG00", "PETG", true, "", 0, 3, true),
            ("ABS", "GFB00", "ABS", false, "", 0, 3, true),
            ("TPU-AMS", "GFU98", "", false, "", 0, 3, true),
            ("TPU-AMS", "GFU02", "", false, "", 128, 4, true)] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.last)
            transport.emit(.subscribed)
            transport.emit(.message(try a2lReviewedUnloadReport(material: material, filament: filament, brand: brand, external: external, nozzleFilament: nozzle, unitID: unit, unitType: type)))
            for _ in 0..<50 where !store.canSendControlCommands { await drainCallbacks() }
            XCTAssertTrue(store.canSendControlCommands)
            await waitHistory(.clear, serial: printerA.serial, history: store.modelHistory)
            let snapshot = try XCTUnwrap(store.snapshot)
            let slot = StudioFilamentSlot(amsID: external ? 255 : unit, slotID: 0)
            XCTAssertTrue(snapshot.extruderHasFilament(0)); XCTAssertEqual(snapshot.loadedSlot(extruderID: 0), slot)
            transport.onCommandSent = { [weak transport] _ in
                guard let transport, let data = transport.commands.last,
                    let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let fields = root["print"] as? [String: Any], let sequence = fields["sequence_id"] as? String,
                    let command = fields["command"] as? String else { return XCTFail("Expected synthetic command") }
                transport.emit(.message(try! JSONSerialization.data(withJSONObject: ["print":["command":command,"sequence_id":sequence,"result":"success"]])))
            }
            let outcome = await StudioFilamentQuickActions.unload(slot, device: store)
            let evidence: [String:Any] = ["material":material,"filament":filament,"nozzle_filament":nozzle,"external":external,"unit":unit,"type":type,"send_count":transport.commands.count,"packet":transport.commands.last.map { String(decoding:$0,as:UTF8.self) } ?? "none"]
            let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier:"public.json")
            attachment.name = "A2L-reviewed-unload-\(material)-\(unit)-\(type)"; attachment.lifetime = .keepAlways; add(attachment)
            XCTAssertEqual(transport.commands.count, allowed ? 1 : 0)
            if allowed { XCTAssertEqual(outcome,.sent) }
            else { guard case .blocked = outcome else { XCTFail("Malformed or contradictory loaded report must block, not send: \(outcome)"); store.disconnect(); continue } }
            transport.onCommandSent = nil; store.disconnect()
        }
    }

    private func a2lReviewedUnloadReport(material: String, filament: String, brand: String, external: Bool, nozzleFilament: String, unitID: Int, unitType: Int) throws -> Data {
        let bytes = try a2lUnloadReport(material: material, filament: filament, subBrand: brand, external: external)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var report = try XCTUnwrap(root["print"] as? [String: Any])
        var device = try XCTUnwrap(report["device"] as? [String: Any])
        var extruder = try XCTUnwrap(device["extruder"] as? [String: Any])
        var entries = try XCTUnwrap(extruder["info"] as? [[String: Any]])
        entries[0]["snow"] = external ? 65280 : (unitID << 8)
        extruder["info"] = entries; device["extruder"] = extruder
        if !nozzleFilament.isEmpty { device["nozzle"] = ["info":[["id":0,"diameter":0.4,"type":"HS00","fila_id":nozzleFilament]]] }
        report["device"] = device
        var ams = try XCTUnwrap(report["ams"] as? [String: Any])
        var units = try XCTUnwrap(ams["ams"] as? [[String: Any]])
        units[0]["id"] = String(unitID); units[0]["info"] = String(format: "%08x", 0x40000000 | unitType)
        ams["ams"] = units
        ams["ams_exist_bits"] = unitID == 128 ? "10" : "1"
        ams["tray_exist_bits"] = unitID == 128 ? "10000" : "1"
        report["ams"] = ams; root["print"] = report
        return try JSONSerialization.data(withJSONObject: root)
    }

}


extension StudioDeviceStoreTests {
    func testKnownFleetNozzleLimitsRejectBeforeTypedTransport() async throws {
        for (model, maximum) in [("BL-P001", 300), ("BL-P002", 300), ("C11", 300), ("C12", 300), ("C13", 320), ("N1", 300), ("N2S", 300), ("N6", 300), ("N6-V2", 300), ("N7", 300), ("N7-V2", 300), ("N9", 300), ("O1C2", 350), ("O1C2-V2", 350), ("O1D", 350), ("O1D-V2", 350), ("O1E", 350), ("O1E-V2", 350), ("O1S", 350), ("O1S-V2", 350), ("O1C", 350)] {
        for (reported, effective) in [("", maximum), (#", "nozzle_temp_range":[0,400]"#, maximum), (#", "nozzle_temp_range":[0,60]"#, 60)] {
        for mqtt in [false, true] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.last)
            transport.emit(.subscribed)
            let flags = mqtt ? #", "cfg":"0","fun":"c000000000","aux":"0","stat":"0""# : ""
            let dualNozzles = model.hasPrefix("O1C") || model.hasPrefix("O1D") || model.hasPrefix("O1E") || model.hasPrefix("N6")
            let nozzleFixture = dualNozzles ? #", "device":{"extruder":{"state":2,"info":[{"id":0,"info":14,"temp":25},{"id":1,"info":8,"temp":25}]}}"# : #", "device":{"extruder":{"state":1,"info":[{"id":0,"info":8,"temp":25}]}}"#
            transport.emit(.message(json((#"{"print":{"command":"push_status","msg":0,"printer_type":"MODEL","gcode_state":"IDLE","home_flag":7,"nozzle_temper":25,"nozzle_target_temper":0"# + flags + nozzleFixture + reported + "}}").replacingOccurrences(of: "MODEL", with: model))))
            for _ in 0..<50 where !store.canSendControlCommands { await drainCallbacks() }
            XCTAssertTrue(store.canSendControlCommands)
            await waitForPositiveFixtureHistory(store)
            let fallback = try XCTUnwrap(store.snapshot)
            transport.onCommandSent = { [weak transport] _ in
                guard let transport, let bytes = transport.commands.last,
                      let root = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let fields = root["print"] as? [String: Any],
                      let sequence = fields["sequence_id"] as? String,
                      let command = fields["command"] as? String else { return XCTFail("Expected one synthetic print-envelope command") }
                let reply: [String: Any] = ["print": ["command": command, "sequence_id": sequence, "result": "success"]]
                guard let bytes = try? JSONSerialization.data(withJSONObject: reply) else { return XCTFail("Synthetic reply encoding") }
                transport.emit(.message(bytes))
            }
            var outcome: StudioPrintControlOutcome?
            for target in [0, effective, effective + 1] {
                let previous = transport.commands.count
                let succeeded: Bool = await withCheckedContinuation { continuation in
                    StudioPrintControlSender.send(.nozzleTemperature(extruderID: 0, celsius: target), device: store, fallback: fallback,
                        outcome: .init(get: { outcome }, set: { outcome = $0 }),
                        completion: { continuation.resume(returning: $0) })
                }
                let evidence: [String: Any] = ["model": model, "mqtt": mqtt, "target": target,
                    "maximum": maximum, "effective": effective, "reported": reported, "sent_delta": transport.commands.count - previous,
                    "actual_packet": transport.commands.count > previous ? String(decoding: transport.commands.last!, as: UTF8.self) : "none"]
                let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
                attachment.name = "Fleet-nozzle-\(model)-\(mqtt)-\(target)"; attachment.lifetime = .keepAlways; add(attachment)
                XCTAssertEqual(succeeded, target <= effective)
                XCTAssertEqual(transport.commands.count, previous + (target <= effective ? 1 : 0), "\(model): over-limit rejected before transport; off and official limit retained")
                if target > effective {
                    guard case .failed(let reason)? = outcome?.phase else { XCTFail("Over-limit must have a refused outcome"); continue }
                    XCTAssertTrue(reason.contains(String(effective)))
                }
            }
            transport.onCommandSent = nil
            store.disconnect()
        }
        }
        }
    }
}


extension StudioDeviceStoreTests {
    func testH2CBedLowerReportedLimitRejectsBeforeTypedTransport() async throws {
        for (model, maximum) in [("O1C", 60), ("O1C2", 60), ("O1C2-V2", 60)] {
        for mqtt in [false, true] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.last)
            transport.emit(.subscribed)
            let flags = mqtt ? #", "cfg":"0","fun":"c000000000","aux":"0","stat":"0""# : ""
            transport.emit(.message(json((#"{"print":{"command":"push_status","msg":0,"printer_type":"MODEL","gcode_state":"IDLE","home_flag":7,"bed_temper":25,"bed_target_temper":0,"bed_temp_range":[0,60]"# + flags + "}}").replacingOccurrences(of: "MODEL", with: model))))
            for _ in 0..<50 where !store.canSendControlCommands { await drainCallbacks() }
            XCTAssertTrue(store.canSendControlCommands)
            let fallback = try XCTUnwrap(store.snapshot)
            transport.onCommandSent = { [weak transport] _ in
                guard let transport, let bytes = transport.commands.last,
                      let root = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let fields = root["print"] as? [String: Any],
                      let sequence = fields["sequence_id"] as? String,
                      let command = fields["command"] as? String else { return XCTFail("Expected one synthetic print-envelope command") }
                let reply: [String: Any] = ["print": ["command": command, "sequence_id": sequence, "result": "success"]]
                guard let bytes = try? JSONSerialization.data(withJSONObject: reply) else { return XCTFail("Synthetic reply encoding") }
                transport.emit(.message(bytes))
            }
            var outcome: StudioPrintControlOutcome?
            for target in [0, maximum, maximum + 1] {
                let previous = transport.commands.count
                let succeeded: Bool = await withCheckedContinuation { continuation in
                    StudioPrintControlSender.send(.bedTemperature(target), device: store, fallback: fallback,
                        outcome: .init(get: { outcome }, set: { outcome = $0 }),
                        completion: { continuation.resume(returning: $0) })
                }
                let evidence: [String: Any] = ["model": model, "mqtt": mqtt, "target": target,
                    "maximum": maximum, "sent_delta": transport.commands.count - previous,
                    "actual_packet": transport.commands.count > previous ? String(decoding: transport.commands.last!, as: UTF8.self) : "none"]
                let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
                attachment.name = "Fleet-bed-\(model)-\(mqtt)-\(target)"; attachment.lifetime = .keepAlways; add(attachment)
                XCTAssertEqual(succeeded, target <= maximum)
                XCTAssertEqual(transport.commands.count, previous + (target <= maximum ? 1 : 0), "\(model): over-limit rejected before transport; off and official limit retained")
                if target > maximum {
                    guard case .failed(let reason)? = outcome?.phase else { XCTFail("Over-limit must have a refused outcome"); continue }
                    XCTAssertTrue(reason.contains(String(maximum)))
                }
            }
            transport.onCommandSent = nil
            store.disconnect()
        }
        }
    }
}

private struct DeviceStoreFailingHistory: StudioModelRestrictionPersistence {
    func read(serialHash: String) throws -> Bool { throw StudioModelRestrictionError.persistence }
    func recordH3C(serialHash: String) throws { throw StudioModelRestrictionError.persistence }
}

private final class DeviceStoreHistoryMemory: StudioModelRestrictionPersistence, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: Set<String> = []
    func read(serialHash: String) throws -> Bool { lock.withLock { recorded.contains(serialHash) } }
    func recordH3C(serialHash: String) throws { _ = lock.withLock { recorded.insert(serialHash) } }
}

@MainActor private final class SyntheticDeleteBoundary {
    var writes = 0
    var held: CheckedContinuation<Void, Never>?
    var shouldHold = false
    func invoke(_ lease: PrinterSelectionLease, store: StudioDeviceStore) async {
        if shouldHold { await withCheckedContinuation { held = $0 } }
        // Mimics the package's check immediately before DELE, without a socket.
        if lease.isValid { writes += 1 }
    }
}

extension StudioDeviceStoreTests {
    func testLocalDeleteModelFenceAndRevocationAtSyntheticBoundary() async throws {
        for scenario in ["unknown", "supported", "revoked", "browserInvalidated"] {
            let history = StudioModelRestrictionHistory.fixture(session: UUID())
            let fixture = DeviceStoreFixture(modelHistory: history), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.last)
            transport.verifiedCertificateChain = [Data([1])]
            transport.emit(.subscribed)
            transport.emit(.message(scenario == "unknown" ? json(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#) : fullStatus(progress: 1)))
            await drainCallbacks(); await waitHistory(.clear, serial: printerA.serial, history: history)
            let access = try XCTUnwrap(store.localPrintAccess())
            let boundary = SyntheticDeleteBoundary(); boundary.shouldHold = scenario == "revoked" || scenario == "browserInvalidated"
            let browser = try StudioLiveStorageBrowser(device: store, access: access, deleteOperation: { _, lease in await boundary.invoke(lease, store: store) })
            let confirmation = try PrinterStorageDeleteConfirmation(file: PrinterStoragePath(components: ["synthetic.3mf"]))
            let operation = Task { try await browser.delete(confirmation) }
            if scenario == "revoked" || scenario == "browserInvalidated" {
                for _ in 0..<1000 where boundary.held == nil { await Task.yield() }
                let held = try XCTUnwrap(boundary.held); boundary.held = nil
                if scenario == "browserInvalidated" { browser.invalidate() }
                else {
                    transport.emit(.message(fullStatus(progress: 2, model: "FUTURE")))
                    await drainCallbacks()
                }
                held.resume()
            }
            _ = try? await operation.value
            XCTAssertEqual(boundary.writes, scenario == "supported" ? 1 : 0, scenario)
            store.disconnect()
        }
    }
}

private extension StudioDeviceStoreTests {
    /// Positive fixtures only: wait for the actual private history read after
    /// their already-authenticated supported model report.
    func waitForPositiveFixtureHistory(_ store: StudioDeviceStore) async {
        let ready = expectation(description: "synthetic model history loaded")
        ready.assertForOverFulfill = false
        let watch = store.modelHistory.$revision.sink { _ in
            if store.identityChangeBlock == nil { ready.fulfill() }
        }
        await fulfillment(of: [ready], timeout: 5)
        watch.cancel()
        XCTAssertNil(store.identityChangeBlock)
    }
}

extension StudioDeviceStoreTests {
    func testMonitorOnlyReasonsAndActualControlDispatchPreserveEmergencyAndLight() async throws {
        for model in ["FUTURE", "N10"] {
            let fixture = DeviceStoreFixture(receipt: h2cReceipt(100)), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.last)
            transport.emit(.subscribed)
            transport.emit(.message(json((#"{"print":{"command":"push_status","msg":0,"printer_type":"MODEL","gcode_state":"IDLE","home_flag":7,"bed_temper":25,"bed_target_temper":0}}"#).replacingOccurrences(of: "MODEL", with: model))))
            for _ in 0..<50 where !store.canSendControlCommands { await drainCallbacks() }
            XCTAssertTrue(store.canSendControlCommands)
            let reason = try XCTUnwrap(store.identityChangeBlock)
            for action: StudioPrintControlAction in [.home, .bedTemperature(60), .fan(partID: 1, step: 5), .resume] {
                XCTAssertEqual(StudioPrintControlIdentityReason.reason(action, identityBlock: reason), reason)
            }
            for action: StudioPrintControlAction in [.pause, .stop, .chamberLight(on: true)] {
                XCTAssertNil(StudioPrintControlIdentityReason.reason(action, identityBlock: reason))
                XCTAssertEqual(StudioPrintControlIdentityReason.reason(action, identityBlock: reason, existing: "Existing lock"), "Existing lock")
            }
            do {
                _ = try await store.sendControlCommand(StudioPrintControlCommand.bedTemperature(60), awaitReply: false)
                XCTFail("Unqualified printer must not send a heater mutation")
            } catch { XCTAssertTrue(transport.commands.isEmpty) }
            _ = try await store.sendControlCommand(StudioPrintControlCommand.pause(), awaitReply: false)
            _ = try await store.sendControlCommand(StudioPrintControlCommand.stop(), awaitReply: false)
            _ = try await store.sendControlCommand(StudioPrintControlCommand.chamberLight(on: true, node: "chamber_light"), envelope: "system", awaitReply: false)
            XCTAssertEqual(transport.commands.count, 3, "Synthetic pause, stop and light still reach the transport")
            store.disconnect()
        }
        XCTAssertNil(StudioPrintControlIdentityReason.reason(.home, identityBlock: nil))
        XCTAssertEqual(StudioPrintControlIdentityReason.reason(.home, identityBlock: nil, existing: "Firmware lock"), "Firmware lock")
    }
}

extension StudioDeviceStoreTests {
    func testVersionIdentityRequiresCurrentFullBaselineInEitherOrder() async throws {
        for mode in ["versionFirst", "fullFirst", "conflictingCode"] {
            let history = StudioModelRestrictionHistory.fixture(session: UUID())
            let fixture = DeviceStoreFixture(modelHistory: history), store = fixture.store
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            let transport = try XCTUnwrap(fixture.transports.last)
            let version = json(#"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab P1S"}]}}"#)
            let noModel = json(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#)
            let conflict = json(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","printer_type":"FUTURE"}}"#)
            transport.emit(.subscribed)
            if mode == "versionFirst" {
                transport.emit(.message(version)); await drainCallbacks()
                XCTAssertFalse(store.canSendControlCommands)
                do { _ = try await store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
                XCTAssertTrue(transport.commands.isEmpty)
                transport.emit(.message(noModel))
            } else {
                transport.emit(.message(mode == "conflictingCode" ? conflict : noModel)); await drainCallbacks()
                await waitHistory(.clear, serial: printerA.serial, history: history)
                XCTAssertNotNil(store.identityChangeBlock)
                do { _ = try await store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
                XCTAssertTrue(transport.commands.isEmpty)
                if mode == "fullFirst" {
                    let unknown = json(#"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Unknown Future Printer"}]}}"#)
                    transport.emit(.message(unknown)); await drainCallbacks()
                    XCTAssertNotNil(store.identityChangeBlock)
                    do { _ = try await store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
                    XCTAssertTrue(transport.commands.isEmpty)
                }
                transport.emit(.message(version))
            }
            await drainCallbacks(); await waitHistory(.clear, serial: printerA.serial, history: history)
            if mode == "conflictingCode" {
                XCTAssertNotNil(store.identityChangeBlock)
                do { _ = try await store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false) } catch { }
                XCTAssertTrue(transport.commands.isEmpty)
            } else {
                XCTAssertNil(store.identityChangeBlock)
                _ = try await store.sendControlCommand(["command": "set_bed_temp"], awaitReply: false)
                XCTAssertEqual(transport.commands.count, 1)
            }
            store.disconnect()
        }
    }
}

@MainActor private final class NET011Grace: StudioPrinterBackgroundGrace {
    private(set) var begins = 0
    private var expiration: (@MainActor () -> Void)?
    func begin(expired: @escaping @MainActor () -> Void) -> Bool { begins += 1; expiration = expired; return true }
    func end() { expiration = nil }
}

extension StudioDeviceStoreTests {
    /// TEST ONLY: actual unavailable transport, actual Store race and foreground
    /// path; synthetic protected-data availability, never the OS Keychain.
    func testProtectedPairingFailureDuringGraceRetriesAfterUnlockWithoutAuthority() async throws {
        let f = DeviceStoreFixture(), receipts = H2CReceiptSource(.init(receivedAt: Date(timeIntervalSince1970: 1_700_000_100), receivedUptime: 100))
        var locked = false, unavailableFactories = 0
        var locals: [DeviceStoreTransport] = [], remotes: [DeviceStoreTransport] = []
        let store = StudioDeviceStore(credentials: f.credentials, endpoints: f.endpoints,
            makeTransport: { XCTFail("Automatic fixture must not fall through to a default transport"); return StudioRemoteAccessUnavailableTransport() },
            makeAutomaticTransport: { route in
                if route == .remote, locked {
                    unavailableFactories += 1
                    // Exactly the production factory's catch result for an
                    // unavailable protected pairing (LANConnection:237–242).
                    return StudioRemoteAccessUnavailableTransport()
                }
                let transport = DeviceStoreTransport(); transport.usesRemoteAccess = route == .remote
                if route == .remote { remotes.append(transport) } else { locals.append(transport) }
                return transport
            }, uptime: { f.clock.uptime }, date: { f.clock.date }, receiptClock: { receipts.read() },
            routeRace: StudioRouteRace(remoteDelay: { _ in 0 }, localRouteLikely: { _ in false }, schedule: { _, work in work() }),
            modelHistory: f.modelHistory)
        let grace = NET011Grace(), suite = "net011-protected-pairing-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defaults.set(true, forKey: "printAlerts.enabled")
        let alerts = StudioPrintAlerts(defaults: defaults, center: nil, backgroundGrace: grace); alerts.bind(store)
        defer { alerts.returnToScreen(); store.disconnect() }
        func drain() async { for _ in 0..<20 { await drainCallbacks() } }
        func advance(_ seconds: TimeInterval) {
            f.clock.advance(seconds)
            receipts.set(.init(receivedAt: f.clock.date, receivedUptime: f.clock.uptime))
            store.checkFreshness()
        }
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let original = try XCTUnwrap(remotes.first)
        original.emit(.subscribed); original.emit(.message(fullStatus(progress: 1)))
        await drain(); await waitHistory(.clear, serial: printerA.serial, history: f.modelHistory)
        XCTAssertEqual(store.phase, .connected); XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.canSendControlCommands)
        XCTAssertNil(store.localPrintAccess(), "An authenticated remote route never grants local upload authority")
        store.sceneEnteredBackground()
        alerts.leaveScreen { store.enteredBackground() }
        XCTAssertEqual(grace.begins, 1)
        XCTAssertTrue(store.foregroundAuthorityBlocked)
        XCTAssertFalse(store.canSendControlCommands)
        locked = true
        original.emit(.interrupted("Synthetic route interruption during protected-data lock")); await drain()
        XCTAssertEqual(store.phase, .reconnecting)
        advance(2); await drain()
        // Complete the real Store's losing-local/unavailable-remote race.
        locals.last?.emit(.interrupted("Synthetic home route unavailable")); await drain()
        XCTAssertGreaterThan(unavailableFactories, 0)
        let lockedPhase = store.phase, lockedMessageMatches = store.message == StudioRemoteAccessError.unavailable.localizedDescription
        XCTAssertTrue(store.phase == .suspended || store.phase == .reconnecting,
                      "Protected pairing unavailability must remain resumable; actual phase \(store.phase)")
        do { _ = try await store.sendControlCommand(["command": "pause"], awaitReply: false) } catch { }
        XCTAssertEqual((locals + remotes).reduce(0) { $0 + $1.commands.count }, 0)
        let attemptsAtUnlock = remotes.count, unlockedAt = f.clock.uptime
        locked = false
        alerts.returnToScreen(); store.enteredForeground(); await drain()
        for _ in 0..<20 where remotes.count == attemptsAtUnlock { advance(0.25); await drain() }
        let retries = remotes.count - attemptsAtUnlock
        XCTAssertGreaterThan(retries, 0, "Must retry automatically within five seconds after unlock")
        XCTAssertLessThanOrEqual(f.clock.uptime - unlockedAt, 5)
        // A mere replacement transport/subscription/partial state cannot grant
        // authority. Only its own fresh authenticated full report can do so.
        XCTAssertFalse(store.canSendControlCommands)
        if remotes.count > attemptsAtUnlock {
            let resumed = remotes.last!
            resumed.emit(.subscribed); await drain()
            XCTAssertFalse(store.canSendControlCommands)
            resumed.emit(.message(json(#"{"print":{"gcode_state":"RUNNING","mc_percent":2}}"#))); await drain()
            XCTAssertFalse(store.canSendControlCommands)
            advance(0.01) // New full report must be strictly after foreground boundary.
            resumed.emit(.message(fullStatus(progress: 3))); await drain()
            XCTAssertEqual(store.phase, .connected); XCTAssertTrue(store.canSendControlCommands)
            XCTAssertNil(store.localPrintAccess())
        }
        let evidence: [String: Any] = ["protected_availability_is_synthetic": true, "actual_unavailable_transport": true,
            "locked_phase": String(describing: lockedPhase), "locked_message_matches_production": lockedMessageMatches,
            "unavailable_factory_count": unavailableFactories, "retry_transport_count": retries,
            "unlock_to_last_check_fake_seconds": f.clock.uptime - unlockedAt,
            "commands": (locals + remotes).reduce(0) { $0 + $1.commands.count },
            "final_phase": String(describing: store.phase)]
        XCTAssertEqual((locals + remotes).reduce(0) { $0 + $1.commands.count }, 0)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "NET011-protected-pairing-before"; attachment.lifetime = .keepAlways; add(attachment)
    }
}

extension StudioDeviceStoreTests {
    func testProtectedDataAvailabilityAfterEarlyForegroundResumesOnlyPendingSession() async throws {
        let f = DeviceStoreFixture(), receipts = H2CReceiptSource(.init(receivedAt: Date(timeIntervalSince1970: 1_700_000_100), receivedUptime: 100))
        var locked = false, unavailableFactories = 0
        var locals: [DeviceStoreTransport] = [], remotes: [DeviceStoreTransport] = []
        let store = StudioDeviceStore(credentials: f.credentials, endpoints: f.endpoints,
            makeTransport: { XCTFail("Automatic fixture must not fall through to a default transport"); return StudioRemoteAccessUnavailableTransport() },
            makeAutomaticTransport: { route in
                if route == .remote, locked {
                    unavailableFactories += 1
                    // Exactly the production factory's catch result for an
                    // unavailable protected pairing (LANConnection:237–242).
                    return StudioRemoteAccessUnavailableTransport()
                }
                let transport = DeviceStoreTransport(); transport.usesRemoteAccess = route == .remote
                if route == .remote { remotes.append(transport) } else { locals.append(transport) }
                return transport
            }, uptime: { f.clock.uptime }, date: { f.clock.date }, receiptClock: { receipts.read() },
            routeRace: StudioRouteRace(remoteDelay: { _ in 0 }, localRouteLikely: { _ in false }, schedule: { _, work in work() }),
            modelHistory: f.modelHistory)
        let grace = NET011Grace(), suite = "net011-protected-pairing-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defaults.set(true, forKey: "printAlerts.enabled")
        let alerts = StudioPrintAlerts(defaults: defaults, center: nil, backgroundGrace: grace); alerts.bind(store)
        defer { alerts.returnToScreen(); store.disconnect() }
        func drain() async { for _ in 0..<20 { await drainCallbacks() } }
        func advance(_ seconds: TimeInterval) {
            f.clock.advance(seconds)
            receipts.set(.init(receivedAt: f.clock.date, receivedUptime: f.clock.uptime))
            store.checkFreshness()
        }
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let original = try XCTUnwrap(remotes.first)
        original.emit(.subscribed); original.emit(.message(fullStatus(progress: 1)))
        await drain(); await waitHistory(.clear, serial: printerA.serial, history: f.modelHistory)
        XCTAssertEqual(store.phase, .connected); XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.canSendControlCommands)
        XCTAssertNil(store.localPrintAccess(), "An authenticated remote route never grants local upload authority")
        store.sceneEnteredBackground()
        alerts.leaveScreen { store.enteredBackground() }
        XCTAssertEqual(grace.begins, 1)
        XCTAssertTrue(store.foregroundAuthorityBlocked)
        XCTAssertFalse(store.canSendControlCommands)
        locked = true
        original.emit(.interrupted("Synthetic route interruption during protected-data lock")); await drain()
        XCTAssertEqual(store.phase, .reconnecting)
        advance(2); await drain()
        // Complete the real Store's losing-local/unavailable-remote race.
        locals.last?.emit(.interrupted("Synthetic home route unavailable")); await drain()
        XCTAssertGreaterThan(unavailableFactories, 0)
        let lockedPhase = store.phase, lockedMessageMatches = store.message == StudioRemoteAccessError.unavailable.localizedDescription
        XCTAssertTrue(store.phase == .suspended || store.phase == .reconnecting,
                      "Protected pairing unavailability must remain resumable; actual phase \(store.phase)")
        do { _ = try await store.sendControlCommand(["command": "pause"], awaitReply: false) } catch { }
        XCTAssertEqual((locals + remotes).reduce(0) { $0 + $1.commands.count }, 0)
        let attemptsAtUnlock = remotes.count, unlockedAt = f.clock.uptime
        // Scene activation can arrive BEFORE protected data is readable.
        alerts.returnToScreen(); store.enteredForeground(); await drain()
        locals.last?.emit(.interrupted("Synthetic home route unavailable during early foreground")); await drain()
        let earlyForegroundPhase = store.phase
        XCTAssertEqual(earlyForegroundPhase, .suspended, "Pending protected-data recovery must survive an early active-scene callback")
        XCTAssertGreaterThan(unavailableFactories, 1)
        XCTAssertFalse(store.canSendControlCommands)
        locked = false
        store.protectedDataDidBecomeAvailable(); await drain()
        // Repeated availability/foreground events cannot reset an active attempt.
        let afterAvailabilityFactories = remotes.count
        store.protectedDataDidBecomeAvailable(); store.enteredForeground(); await drain()
        XCTAssertEqual(remotes.count, afterAvailabilityFactories)
        for _ in 0..<20 where remotes.count == attemptsAtUnlock { advance(0.25); await drain() }
        let retries = remotes.count - attemptsAtUnlock
        XCTAssertGreaterThan(retries, 0, "Must retry automatically within five seconds after unlock")
        XCTAssertLessThanOrEqual(f.clock.uptime - unlockedAt, 5)
        // A mere replacement transport/subscription/partial state cannot grant
        // authority. Only its own fresh authenticated full report can do so.
        XCTAssertFalse(store.canSendControlCommands)
        if remotes.count > attemptsAtUnlock {
            let resumed = remotes.last!
            resumed.emit(.subscribed); await drain()
            XCTAssertFalse(store.canSendControlCommands)
            resumed.emit(.message(json(#"{"print":{"gcode_state":"RUNNING","mc_percent":2}}"#))); await drain()
            XCTAssertFalse(store.canSendControlCommands)
            advance(0.01) // New full report must be strictly after foreground boundary.
            resumed.emit(.message(fullStatus(progress: 3))); await drain()
            XCTAssertEqual(store.phase, .connected); XCTAssertTrue(store.canSendControlCommands)
            XCTAssertNil(store.localPrintAccess())
            let healthyFactories = remotes.count
            store.protectedDataDidBecomeAvailable(); await drain()
            XCTAssertEqual(remotes.count, healthyFactories)
            XCTAssertEqual(store.phase, .connected); XCTAssertTrue(store.canSendControlCommands)
        }
        let evidence: [String: Any] = ["protected_availability_is_synthetic": true, "actual_unavailable_transport": true,
            "locked_phase": String(describing: lockedPhase), "early_foreground_phase": String(describing: earlyForegroundPhase), "locked_message_matches_production": lockedMessageMatches,
            "unavailable_factory_count": unavailableFactories, "retry_transport_count": retries,
            "unlock_to_last_check_fake_seconds": f.clock.uptime - unlockedAt,
            "commands": (locals + remotes).reduce(0) { $0 + $1.commands.count },
            "final_phase": String(describing: store.phase)]
        XCTAssertEqual((locals + remotes).reduce(0) { $0 + $1.commands.count }, 0)
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "NET011-protected-data-ordering"; attachment.lifetime = .keepAlways; add(attachment)
    }
}

extension StudioDeviceStoreTests {
    func testProtectedDataAvailabilityCannotRestartDisconnectedOrReplacedIntent() async throws {
        for action in ["disconnect", "replace", "routeChange"] {
        let f = DeviceStoreFixture(), receipts = H2CReceiptSource(.init(receivedAt: Date(timeIntervalSince1970: 1_700_000_100), receivedUptime: 100))
        var locked = false, unavailableFactories = 0
        var locals: [DeviceStoreTransport] = [], remotes: [DeviceStoreTransport] = []
        let store = StudioDeviceStore(credentials: f.credentials, endpoints: f.endpoints,
            makeTransport: { XCTFail("Automatic fixture must not fall through to a default transport"); return StudioRemoteAccessUnavailableTransport() },
            makeAutomaticTransport: { route in
                if route == .remote, locked {
                    unavailableFactories += 1
                    // Exactly the production factory's catch result for an
                    // unavailable protected pairing (LANConnection:237–242).
                    return StudioRemoteAccessUnavailableTransport()
                }
                let transport = DeviceStoreTransport(); transport.usesRemoteAccess = route == .remote
                if route == .remote { remotes.append(transport) } else { locals.append(transport) }
                return transport
            }, uptime: { f.clock.uptime }, date: { f.clock.date }, receiptClock: { receipts.read() },
            routeRace: StudioRouteRace(remoteDelay: { _ in 0 }, localRouteLikely: { _ in false }, schedule: { _, work in work() }),
            modelHistory: f.modelHistory)
        let grace = NET011Grace(), suite = "net011-protected-pairing-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defaults.set(true, forKey: "printAlerts.enabled")
        let alerts = StudioPrintAlerts(defaults: defaults, center: nil, backgroundGrace: grace); alerts.bind(store)
        defer { alerts.returnToScreen(); store.disconnect() }
        func drain() async { for _ in 0..<20 { await drainCallbacks() } }
        func advance(_ seconds: TimeInterval) {
            f.clock.advance(seconds)
            receipts.set(.init(receivedAt: f.clock.date, receivedUptime: f.clock.uptime))
            store.checkFreshness()
        }
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let original = try XCTUnwrap(remotes.first)
        original.emit(.subscribed); original.emit(.message(fullStatus(progress: 1)))
        await drain(); await waitHistory(.clear, serial: printerA.serial, history: f.modelHistory)
        XCTAssertEqual(store.phase, .connected); XCTAssertTrue(store.connectionUsesRemoteAccess)
        XCTAssertTrue(store.canSendControlCommands)
        XCTAssertNil(store.localPrintAccess(), "An authenticated remote route never grants local upload authority")
        store.sceneEnteredBackground()
        alerts.leaveScreen { store.enteredBackground() }
        XCTAssertEqual(grace.begins, 1)
        XCTAssertTrue(store.foregroundAuthorityBlocked)
        XCTAssertFalse(store.canSendControlCommands)
        locked = true
        original.emit(.interrupted("Synthetic route interruption during protected-data lock")); await drain()
        XCTAssertEqual(store.phase, .reconnecting)
        advance(2); await drain()
        // Complete the real Store's losing-local/unavailable-remote race.
        locals.last?.emit(.interrupted("Synthetic home route unavailable")); await drain()
        XCTAssertGreaterThan(unavailableFactories, 0)

            alerts.returnToScreen(); store.enteredForeground(); await drain()
            locals.last?.emit(.interrupted("Synthetic home route unavailable before cancellation")); await drain()
            if action == "disconnect" { store.disconnect() }
            else if action == "replace" { XCTAssertTrue(connect(store, to: printerB, code: codeB)) }
            else { _ = store.suspendForSetupRouteChange() }
            locked = false
            alerts.returnToScreen()
            if action != "routeChange" { store.enteredForeground() }
            await drain()
            let afterCancellationFactories = remotes.count
            let afterCancellationPhase = store.phase
            store.protectedDataDidBecomeAvailable(); store.protectedDataDidBecomeAvailable(); await drain()
            XCTAssertEqual(remotes.count, afterCancellationFactories)
            XCTAssertEqual(store.phase, afterCancellationPhase)
            if action == "disconnect" { XCTAssertEqual(store.phase, .disconnected) }
            else if action == "replace" { XCTAssertEqual(store.endpoint, printerB) }
            XCTAssertFalse(store.canSendControlCommands)
            XCTAssertEqual((locals + remotes).reduce(0) { $0 + $1.commands.count }, 0)
        }
    }
}

extension StudioDeviceStoreTests {
    func testProtectedPairingRecoveryDoesNotRecoverMalformedOrPermanentCredentialFailures() async throws {
        for (error, background) in [(StudioRemoteAccessError.invalidPairing, true), (.credentialReadFailed, true), (.unavailable, false)] {
            let f = DeviceStoreFixture(), first = DeviceStoreTransport()
            first.usesRemoteAccess = true
            var factories = 0
            let store = StudioDeviceStore(credentials: f.credentials, endpoints: f.endpoints, makeTransport: {
                factories += 1
                if factories == 1 { return first }
                return StudioRemoteAccessUnavailableTransport(error: error)
            }, uptime: { f.clock.uptime }, date: { f.clock.date }, modelHistory: f.modelHistory)
            XCTAssertTrue(connect(store, to: printerA, code: codeA))
            first.emit(.subscribed); first.emit(.message(fullStatus(progress: 1)))
            for _ in 0..<20 { await drainCallbacks() }
            XCTAssertEqual(store.phase, .connected)
            if background { store.sceneEnteredBackground() }
            first.emit(.interrupted("Synthetic connection interruption"))
            for _ in 0..<20 { await drainCallbacks() }
            f.clock.advance(2); store.checkFreshness()
            for _ in 0..<20 { await drainCallbacks() }
            XCTAssertEqual(store.phase, .failed)
            let failedFactories = factories
            store.enteredForeground(); f.clock.advance(5); store.checkFreshness()
            for _ in 0..<20 { await drainCallbacks() }
            XCTAssertEqual(factories, failedFactories)
            XCTAssertFalse(store.canSendControlCommands); XCTAssertNil(store.localPrintAccess())
            XCTAssertTrue(first.commands.isEmpty)
            store.disconnect()
        }
    }
    func testProtectedPairingRecoveryDoesNotChangeBackgroundAuthenticationFailure() async throws {
        let f = DeviceStoreFixture(); f.usesRemoteAccess = true
        let store = f.store
        XCTAssertTrue(connect(store, to: printerA, code: codeA))
        let remote = try XCTUnwrap(f.transports.first)
        remote.emit(.subscribed); remote.emit(.message(fullStatus(progress: 1)))
        for _ in 0..<20 { await drainCallbacks() }
        XCTAssertEqual(store.phase, .connected)
        store.sceneEnteredBackground()
        remote.emit(.failed("Synthetic authentication refusal"))
        for _ in 0..<20 { await drainCallbacks() }
        XCTAssertEqual(store.phase, .failed)
        store.enteredForeground(); f.clock.advance(5); store.checkFreshness()
        XCTAssertEqual(f.transports.count, 1); XCTAssertTrue(remote.commands.isEmpty)
        XCTAssertFalse(store.canSendControlCommands)
        store.disconnect()
    }
}
