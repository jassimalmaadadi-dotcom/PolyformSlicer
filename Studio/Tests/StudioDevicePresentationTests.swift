import Foundation
import XCTest
@testable import Studio

final class StudioDevicePresentationTests: XCTestCase {
    private let localSerial = String(repeating: "a", count: 64)
    private func controllerForDisplay(serial: String? = nil, source: String = "connect_selected_device_ui",
                                      schema: Int = 1, identityPresent: Bool = true,
                                      workerConnected: Bool = true, age: Double? = 0,
                                      api: Int = 1, state: String = "unknown") -> StudioControllerStatus {
        .init(api_version: api, controller_id: UUID(), session_id: UUID(),
            worker: .init(connected: workerConnected, heartbeat_age_seconds: age),
            capabilities: ["print": false], printer: .init(id: "synthetic", name: "Same display name",
                state: state, observed_at: Date(), cloud_connected: nil,
                identity: identityPresent ? .init(schema_version: schema, serial_sha256: serial ?? localSerial, source: source) : nil))
    }

    func testDisplayStateUsesExactCurrentPrinterIdentityAndKnownWireState() {
        let report = controllerForDisplay()
        let titles = ["IDLE": "Idle", "RUNNING": "Printing", "PAUSE": "Paused", "PREPARE": "Preparing",
                      "SLICING": "Slicing", "FINISH": "Completed", "FAILED": "Print failed"]
        for (wire, title) in titles {
            XCTAssertEqual(StudioDevicePresentation.localPrinterState(.init(serialSHA256: localSerial, state: wire),
                controller: report, controllerIsFresh: true), title)
        }
        XCTAssertEqual(report.capabilities["print"], false)
        XCTAssertEqual(report.printer?.state, "unknown", "The presentation join must not mutate controller facts")
        XCTAssertNil(report.supervised_print)
    }

    func testActiveJobWarningUsesKnownRawStatesWithoutChangingControllerFacts() {
        let report = controllerForDisplay()
        for state in ["RUNNING", "PAUSE", "PREPARE", "SLICING"] {
            XCTAssertEqual(StudioDevicePresentation.localActiveJobWarning(.init(serialSHA256: localSerial, state: state),
                controller: report, controllerIsFresh: true),
                "The printer is busy with another job.")
        }
        for state in ["IDLE", "FINISH", "FAILED", "unknown", "NEW_FIRMWARE_STATE", "running", ""] {
            XCTAssertNil(StudioDevicePresentation.localActiveJobWarning(.init(serialSHA256: localSerial, state: state),
                controller: report, controllerIsFresh: true))
        }
        XCTAssertEqual(report.capabilities["print"], false)
        XCTAssertEqual(report.printer?.state, "unknown")
        XCTAssertNil(report.supervised_print)
    }

    func testActiveJobWarningRequiresTheExistingFreshExactIdentityJoin() {
        let local = StudioDevicePresentation.LocalPrinterStatus(serialSHA256: localSerial, state: "RUNNING")
        XCTAssertNil(StudioDevicePresentation.localActiveJobWarning(nil, controller: controllerForDisplay(), controllerIsFresh: true))
        XCTAssertNil(StudioDevicePresentation.localActiveJobWarning(local, controller: nil, controllerIsFresh: true))
        XCTAssertNil(StudioDevicePresentation.localActiveJobWarning(local, controller: controllerForDisplay(), controllerIsFresh: false))
        for report in [controllerForDisplay(serial: String(repeating: "b", count: 64)),
                       controllerForDisplay(identityPresent: false), controllerForDisplay(source: "unverified"),
                       controllerForDisplay(schema: 2), controllerForDisplay(serial: "not-a-digest"),
                       controllerForDisplay(workerConnected: false), controllerForDisplay(age: nil),
                       controllerForDisplay(age: -1), controllerForDisplay(age: 15.01),
                       controllerForDisplay(age: .nan), controllerForDisplay(age: .infinity),
                       controllerForDisplay(api: 2), controllerForDisplay(state: "idle")] {
            XCTAssertNil(StudioDevicePresentation.localActiveJobWarning(local, controller: report, controllerIsFresh: true))
        }
    }

    func testDisplayStateRejectsMissingOrDifferentIdentityDespiteSameName() {
        let local = StudioDevicePresentation.LocalPrinterStatus(serialSHA256: localSerial, state: "RUNNING")
        for report in [controllerForDisplay(serial: String(repeating: "b", count: 64)),
                       controllerForDisplay(identityPresent: false), controllerForDisplay(source: "unverified"),
                       controllerForDisplay(schema: 2), controllerForDisplay(serial: "not-a-digest")] {
            XCTAssertNil(StudioDevicePresentation.localPrinterState(local, controller: report, controllerIsFresh: true))
        }
    }

    func testDisplayStateRejectsStaleSelectionWorkerAndUnsupportedReports() {
        let local = StudioDevicePresentation.LocalPrinterStatus(serialSHA256: localSerial, state: "RUNNING")
        XCTAssertNil(StudioDevicePresentation.localPrinterState(local, controller: controllerForDisplay(), controllerIsFresh: false))
        XCTAssertNil(StudioDevicePresentation.localPrinterState(local, controller: nil, controllerIsFresh: true))
        for report in [controllerForDisplay(workerConnected: false), controllerForDisplay(age: nil),
                       controllerForDisplay(age: -1), controllerForDisplay(age: 15.01),
                       controllerForDisplay(age: .nan), controllerForDisplay(age: .infinity), controllerForDisplay(api: 2)] {
            XCTAssertNil(StudioDevicePresentation.localPrinterState(local, controller: report, controllerIsFresh: true))
        }
        XCTAssertNil(StudioDevicePresentation.localPrinterState(nil, controller: controllerForDisplay(), controllerIsFresh: true))
        for state in ["idle", "printing", "paused"] {
            XCTAssertNil(StudioDevicePresentation.localPrinterState(local, controller: controllerForDisplay(state: state), controllerIsFresh: true),
                         "Fill unreported status only; never replace a reported controller state")
        }
        for state in ["unknown", "NEW_FIRMWARE_STATE", "running", ""] {
            XCTAssertNil(StudioDevicePresentation.localPrinterState(.init(serialSHA256: localSerial, state: state),
                controller: controllerForDisplay(), controllerIsFresh: true))
        }
    }

    private func fixture(_ name: String = "monitoring") throws -> StudioPrinterSnapshot {
        var reducer = StudioPrinterTelemetryReducer()
        if name == "monitoring" { _ = try reducer.consume(Data(StudioDeviceUIFixture.version.utf8)) }
        return try XCTUnwrap(reducer.consume(Data((name == "monitoring" ? StudioDeviceUIFixture.monitoring : StudioDeviceUIFixture.unknown).utf8)))
    }

    func testFixtureSelectionRequiresIsolatedSessionAndExactBuiltInName() {
        let environment = ["STUDIO_UI_TEST_DEVICE_FIXTURE": "monitoring"]
        XCTAssertNil(StudioDeviceUIFixture.selectedName(testSession: nil, environment: environment))
        let expiring = ["STUDIO_UI_TEST_DEVICE_FIXTURE": "monitoring-expiring"]
        XCTAssertNil(StudioDeviceUIFixture.selectedName(testSession: nil, environment: expiring))
        #if targetEnvironment(simulator)
        XCTAssertEqual(StudioDeviceUIFixture.selectedName(testSession: UUID(), environment: environment), "monitoring")
        XCTAssertEqual(StudioDeviceUIFixture.selectedName(testSession: UUID(), environment: expiring), "monitoring-expiring")
        #else
        XCTAssertNil(StudioDeviceUIFixture.selectedName(testSession: UUID(), environment: environment))
        XCTAssertNil(StudioDeviceUIFixture.selectedName(testSession: UUID(), environment: expiring))
        #endif
        XCTAssertNil(StudioDeviceUIFixture.selectedName(testSession: UUID(), environment: ["STUDIO_UI_TEST_DEVICE_FIXTURE": "/tmp/status.json"]))
        XCTAssertNil(StudioDeviceUIFixture.selectedName(testSession: UUID(), environment: [:]))
    }

    func testMotionIdleFixtureRequiresSimulatorAndIsolatedSession() {
        let environment = ["STUDIO_UI_TEST_DEVICE_FIXTURE": "motion-idle"]
        XCTAssertNil(StudioDeviceUIFixture.selectedName(testSession: nil, environment: environment))
        #if targetEnvironment(simulator)
        XCTAssertEqual(StudioDeviceUIFixture.selectedName(testSession: UUID(), environment: environment), "motion-idle")
        #else
        XCTAssertNil(StudioDeviceUIFixture.selectedName(testSession: UUID(), environment: environment))
        #endif
    }

    func testMotionIdleFixtureDecodesColdIdleInventoryWithoutDryingOrPrintProgress() throws {
        #if targetEnvironment(simulator)
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(StudioDeviceUIFixture.version.utf8))
        let snapshot = try XCTUnwrap(reducer.consume(StudioDeviceUIFixture.motionIdle))
        let inventory = try fixture()
        XCTAssertEqual(snapshot.state, "IDLE")
        XCTAssertNil(snapshot.jobName); XCTAssertNil(snapshot.progress)
        XCTAssertNil(snapshot.remainingMinutes); XCTAssertNil(snapshot.currentLayer); XCTAssertNil(snapshot.totalLayers)
        XCTAssertEqual(snapshot.bedTemperature, 25); XCTAssertEqual(snapshot.bedTargetTemperature, 0)
        XCTAssertEqual(snapshot.chamberTemperature, 25); XCTAssertEqual(snapshot.chamberTargetTemperature, 0)
        XCTAssertEqual(snapshot.extruders.count, 2)
        XCTAssertTrue(snapshot.extruders.allSatisfy { $0.temperature == 25 && $0.targetTemperature == 0 })
        XCTAssertEqual(snapshot.nozzles, inventory.nozzles)
        XCTAssertEqual(snapshot.ams.map(\.trays), inventory.ams.map(\.trays))
        XCTAssertEqual(snapshot.ams.map(\.typeCode), inventory.ams.map(\.typeCode))
        XCTAssertEqual(snapshot.ams.map(\.boundExtruderID), inventory.ams.map(\.boundExtruderID))
        XCTAssertEqual(snapshot.ams.count, 2)
        XCTAssertTrue(snapshot.ams.allSatisfy { $0.temperature == 24 && $0.remainingDryMinutes == 0 && $0.dryingState == 0 && $0.dryingSubstate == 0 })
        #else
        throw XCTSkip("The motion-idle fixture exists only in simulator builds.")
        #endif
    }

    func testCompletedAndFailedJobsNeverDisplayZeroMinuteCountdown() throws {
        var snapshot = try fixture("unknown")
        XCTAssertEqual(StudioDevicePresentation.jobState(snapshot.state), "Completed")
        XCTAssertNil(StudioDevicePresentation.remainingTime(snapshot))
        snapshot.state = "FAILED"
        XCTAssertEqual(StudioDevicePresentation.jobState(snapshot.state), "Print failed")
        XCTAssertNil(StudioDevicePresentation.remainingTime(snapshot))
        snapshot.state = "RUNNING"; snapshot.remainingMinutes = 86
        XCTAssertEqual(StudioDevicePresentation.remainingTime(snapshot), "1h 26m remaining")
    }

    func testInternalStageNameDoesNotImplyTheOpenProjectAndRetainsExactDetails() throws {
        var snapshot = try fixture()
        let stage = "stage-e9d4c27f-c224-4382-be1f-79de836b8964.gcode.3mf"
        snapshot.jobName = stage
        XCTAssertEqual(StudioDevicePresentation.jobDisplayTitle(snapshot), "Current print")
        XCTAssertEqual(StudioDevicePresentation.jobDisplayTitle(snapshot, isCurrent: false), "Print")
        XCTAssertEqual(StudioDevicePresentation.jobTitle(snapshot), stage)
        snapshot.state = "FINISH"
        XCTAssertEqual(StudioDevicePresentation.jobDisplayTitle(snapshot), "Completed print")
        snapshot.state = "FAILED"
        XCTAssertEqual(StudioDevicePresentation.jobDisplayTitle(snapshot), "Print failed")
        snapshot.state = "IDLE"
        XCTAssertEqual(StudioDevicePresentation.jobDisplayTitle(snapshot), "No active print")
        snapshot.state = "UNKNOWN"
        XCTAssertEqual(StudioDevicePresentation.jobDisplayTitle(snapshot), "Print file")
    }

    func testUserJobNamesAndUnrecognizedStagingNamesRemainUnchanged() throws {
        var snapshot = try fixture()
        for name in ["Benchy", "stage-my-model.gcode.3mf", "stage-e9d4c27fc2244382be1f79de836b8964.gcode.3mf",
                     "stage-e9d4c27f-c224-4382-be1f-79de836b8964.gcode.3mf.bak"] {
            snapshot.jobName = name
            XCTAssertEqual(StudioDevicePresentation.jobDisplayTitle(snapshot), name)
            XCTAssertFalse(StudioDevicePresentation.isControllerStagedJob(name))
        }
        XCTAssertFalse(StudioDevicePresentation.isControllerStagedJob(nil))
    }

    func testUnknownStatusAndModelNeverExposeWireIdentifiers() throws {
        var snapshot = try fixture("unknown")
        snapshot.state = "NEW_PROTOCOL_STATE"
        XCTAssertEqual(StudioDevicePresentation.jobState(snapshot.state), "Status not reported")
        XCTAssertEqual(StudioDevicePresentation.modelName(snapshot), "Model not recognized")
        snapshot.printerModel = nil
        XCTAssertEqual(StudioDevicePresentation.modelName(snapshot), "Not reported")
        snapshot.printerModel = "O1C2-V2"
        XCTAssertEqual(StudioDevicePresentation.modelName(snapshot), "Bambu Lab H2C")
    }

    func testReportedProductNamesDoNotBecomeHardwareIDs() throws {
        let snapshot = try fixture()
        XCTAssertNil(snapshot.printerModel)
        XCTAssertEqual(StudioDevicePresentation.modelName(snapshot), "Bambu Lab H2C")
        XCTAssertEqual(StudioDevicePresentation.orderedExtruders(snapshot.extruders).map(StudioDevicePresentation.extruderName),
                       ["Left nozzle", "Right nozzle"])
        let unknown = try fixture("unknown")
        XCTAssertEqual(StudioDevicePresentation.extruderName(try XCTUnwrap(unknown.extruders.first)), "Nozzle")
    }

    func testAMSTitlesAndSlotAddressesMatchDesktopNamespaces() throws {
        let snapshot = try fixture()
        let ams = try XCTUnwrap(snapshot.ams.first)
        let ht = try XCTUnwrap(snapshot.ams.last)
        XCTAssertEqual(StudioDevicePresentation.amsName(ams), "AMS 2 Pro 1")
        XCTAssertEqual(StudioDevicePresentation.amsName(ht), "AMS HT 1")
        XCTAssertEqual(ams.trays.map { StudioDevicePresentation.slotName($0, unit: ams) }, ["A1", "A2", "A3", "A4"])
        XCTAssertEqual(StudioDevicePresentation.slotName(try XCTUnwrap(ht.trays.first), unit: ht), "HT-A")
    }

    func testEmptySlotDoesNotShowRetainedProfileOrRemainingFilament() throws {
        let snapshot = try fixture()
        let empty = snapshot.ams[0].trays[1]
        XCTAssertEqual(empty.material, "PLA", "The source retains a former profile even when the slot is empty.")
        XCTAssertEqual(empty.isPresent, false)
        XCTAssertEqual(StudioDevicePresentation.materialName(empty), "Empty")
        XCTAssertNil(StudioDevicePresentation.remainingFilament(empty))
        XCTAssertEqual(StudioDevicePresentation.remainingFilament(snapshot.ams[0].trays[0]), "≈42% remaining")
        XCTAssertEqual(StudioDevicePresentation.remainingFilament(snapshot.ams[0].trays[3]), "≈0% remaining",
                       "An eligible sensor-backed AMS estimate of zero differs from an external placeholder.")
    }

    /// The stage's Print tab with nothing printing (owner's pick, 11 Nov 2026).
    func testIdlePageSaysReadyOnlyOnACurrentIdleReportAndNamesTheLastPrint() throws {
        func report(_ state: String, name: String? = "kromacut-2026-11-09") throws -> StudioPrinterSnapshot {
            var reducer = StudioPrinterTelemetryReducer()
            let job = name.map { #","subtask_name":"\#($0)""# } ?? ""
            return try XCTUnwrap(reducer.consume(Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"\#(state)"\#(job)}}"#.utf8)))
        }
        typealias D = StudioDevicePresentation
        let finished = try XCTUnwrap(D.idle(try report("FINISH"), isCurrent: true, stopped: false))
        XCTAssertEqual(finished, .init(title: "Ready", subtitle: "Nothing is printing",
                                       lastPrint: .init(name: "kromacut-2026-11-09", result: "Finished")))
        let idle = try XCTUnwrap(D.idle(try report("IDLE"), isCurrent: true, stopped: false))
        XCTAssertEqual(idle.title, "Ready")
        XCTAssertNil(idle.lastPrint, "An idle printer names no last print")
        let failed = try XCTUnwrap(D.idle(try report("FAILED"), isCurrent: true, stopped: false))
        XCTAssertEqual(failed.title, "Last print failed", "A failed print is not Ready")
        XCTAssertNil(failed.subtitle)
        XCTAssertEqual(failed.lastPrint, .init(name: "kromacut-2026-11-09", result: "Failed"))
        let stopped = try XCTUnwrap(D.idle(try report("FAILED"), isCurrent: true, stopped: true))
        XCTAssertEqual(stopped.title, "Stopped")
        XCTAssertEqual(stopped.lastPrint, .init(name: "kromacut-2026-11-09", result: "Stopped"))
        // A report that is not current reads the same; the header's dot says it is not live.
        let old = try XCTUnwrap(D.idle(try report("FINISH"), isCurrent: false, stopped: false))
        XCTAssertEqual(old.title, "Idle")
        XCTAssertNil(old.subtitle)
        XCTAssertEqual(D.idle(try report("FINISH", name: nil), isCurrent: true, stopped: false)?.lastPrint, nil)
        XCTAssertNil(D.idle(try report("RUNNING"), isCurrent: true, stopped: false), "A running print has its own page")
        XCTAssertNil(D.idle(try report("PAUSE"), isCurrent: true, stopped: false))
    }

    /// The owner's printer on 11 Nov 2026: one spool in the AMS, and two
    /// external holders, one with white PLA set long ago and one never set.
    /// The rack showed both holders as spools.
    func testExternalHolderIsASettingNotASpoolUnlessItsFilamentIsInANozzle() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let report = """
        {"print":{"command":"push_status","msg":0,"gcode_state":"IDLE",
         "ams":{"ams":[{"id":"0","info":"10001003","tray":[
            {"id":"0","tray_type":"PLA","tray_color":"FF0000FF","tray_info_idx":"GFA00"},
            {"id":"3","tray_type":"PLA","tray_color":"161616FF","tray_info_idx":"GFA00"}]}],
          "ams_exist_bits":"1","tray_exist_bits":"8"},
         "vir_slot":[{"id":"254","tray_type":"PLA","tray_color":"FFFFFFFF","tray_info_idx":"GFL95","remain":0},
                     {"id":"255","tray_type":"","tray_color":"00000000","tray_info_idx":"","remain":0}]}}
        """
        let snapshot = try XCTUnwrap(reducer.consume(Data(report.utf8)))
        typealias P = StudioDeviceFilamentPresentation
        let trays = try XCTUnwrap(snapshot.ams.first).trays
        XCTAssertEqual(trays.map { P.slotLook($0, isExternal: false, feedsNozzle: false) }, [.empty, .spool],
                       "An AMS senses its spools; a retained profile in an empty slot stays empty.")
        XCTAssertEqual(snapshot.externalSpools.count, 2)
        XCTAssertEqual(snapshot.externalSpools.map { P.slotLook($0, isExternal: true, feedsNozzle: false) }, [.setting, .unset])
        // Filament from the holder sitting in a nozzle is the one proof the printer has.
        XCTAssertEqual(P.slotLook(snapshot.externalSpools[0], isExternal: true, feedsNozzle: true), .spool)
        // The same report fields on an AMS slot of unknown presence are still a spool.
        XCTAssertEqual(P.slotLook(snapshot.externalSpools[0], isExternal: false, feedsNozzle: false), .spool)
    }

    func testExternalZeroRemainingStaysUnknownAndUsesPhysicalSideOnlyWhenKnown() throws {
        let snapshot = try fixture()
        XCTAssertEqual(snapshot.externalSpools.map(StudioDevicePresentation.externalSpoolName), ["Left spool", "Right spool"])
        XCTAssertTrue(snapshot.externalSpools.allSatisfy { StudioDevicePresentation.remainingFilament($0) == nil })
        let unknown = try fixture("unknown")
        XCTAssertTrue(unknown.externalSpools.allSatisfy { StudioDevicePresentation.externalSpoolName($0) == "External spool" })
        XCTAssertTrue(unknown.externalSpools.allSatisfy { StudioDevicePresentation.remainingFilament($0) == nil })
        XCTAssertEqual(StudioDevicePresentation.materialName(unknown.ams[0].trays[0]), "Not reported")
    }

    func testHotendGroupsDistinguishPhysicalToolheadFromRackAndUnknownDetails() throws {
        let snapshot = try fixture()
        let groups = StudioDevicePresentation.hotendGroups(snapshot)
        XCTAssertEqual(groups.map(\.title), ["Toolhead", "Hotend rack"])
        XCTAssertEqual(groups[0].nozzles.map { StudioDevicePresentation.hotendLocation($0, snapshot: snapshot) }, ["Left nozzle", "Right nozzle"])
        XCTAssertEqual(groups[1].nozzles.map { StudioDevicePresentation.hotendLocation($0, snapshot: snapshot) },
                       ["Rack slot 1", "Rack slot 2", "Rack slot 3", "Rack slot 4", "Rack slot 5"])
        XCTAssertEqual(StudioDevicePresentation.hotendDetails(groups[0].nozzles[0]), "Tungsten Carbide · High Flow")
        XCTAssertEqual(StudioDevicePresentation.hotendSize(groups[1].nozzles[4]), "Size not reported")
        XCTAssertFalse(try XCTUnwrap(groups[1].nozzles[3].isInfoReliable))
    }

    func testDryingAndTemperatureCopyKeepUnknownsDistinctFromZero() throws {
        let snapshot = try fixture()
        XCTAssertEqual(StudioDevicePresentation.dryingStatus(snapshot.ams[0]), "Drying · 54m remaining")
        XCTAssertNil(StudioDevicePresentation.dryingStatus(snapshot.ams[1]))
        XCTAssertEqual(StudioDevicePresentation.temperature(nil), "—")
        XCTAssertEqual(StudioDevicePresentation.temperature(0), "0 °C")
    }

    func testOnlyCurrentReportsUseCurrentReadingAndPrintLabels() throws {
        let snapshot = try fixture()
        let current = StudioDevicePresentation.ReportContext(phase: .connected)
        XCTAssertTrue(current.isCurrent)
        XCTAssertNil(current.notice)
        XCTAssertEqual(current.jobState(snapshot), "Printing")
        XCTAssertEqual(current.remainingTime(snapshot), "1h 26m remaining")
        XCTAssertEqual(current.currentTemperatureLabel, "Current")
        XCTAssertEqual(current.dryingStatus(snapshot.ams[0]), "Drying · 54m remaining")

        let retainedPhases: [StudioDeviceStore.Phase] = [.stale, .disconnected, .reconnecting, .connecting,
                                                       .authenticating, .awaitingStatus, .suspended, .failed]
        for phase in retainedPhases {
            let retained = StudioDevicePresentation.ReportContext(phase: phase)
            XCTAssertFalse(retained.isCurrent, "\(phase) must not use the green current-report treatment.")
            // No commentary on the screen (owner, 12 Nov 2026): the same words as a live report.
            // The header's dot and word say whether it is live.
            XCTAssertNil(retained.notice)
            XCTAssertEqual(retained.jobState(snapshot), "Printing")
            XCTAssertEqual(retained.remainingTime(snapshot), "1h 26m remaining",
                           "The reported duration stays intact; there is no locally estimated countdown.")
            XCTAssertEqual(retained.currentTemperatureLabel, "Current")
            XCTAssertEqual(retained.dryingStatus(snapshot.ams[0]), "Drying · 54m remaining")
        }
        XCTAssertEqual(snapshot.progress, 42)
        XCTAssertEqual(snapshot.remainingMinutes, 86)
    }

    func testNoConnectionCommentaryIsWrittenOnTheScreen() {
        for phase in [StudioDeviceStore.Phase.reconnecting, .disconnected, .stale, .failed, .suspended] {
            XCTAssertNil(StudioDevicePresentation.ReportContext(phase: phase).notice, "\(phase)")
        }
    }

    func testRetainedCompletedAndUnknownReportsDoNotInventRemainingTimes() throws {
        let snapshot = try fixture("unknown")
        let retained = StudioDevicePresentation.ReportContext(phase: .disconnected)
        XCTAssertEqual(retained.jobState(snapshot), "Completed")
        XCTAssertNil(retained.remainingTime(snapshot))
        XCTAssertNil(retained.dryingStatus(snapshot.ams[0]))
    }

    func testConnectionActionReflectsNewRetainedAndEditedTargetWithStoreNormalization() {
        let endpoint = StudioPrinterEndpoint(name: "Studio printer", host: "192.168.1.12", serial: "TESTPRINTER01")
        func action(_ selected: StudioPrinterEndpoint?, name: String = "Studio printer", host: String = "192.168.1.12",
                    serial: String = "TESTPRINTER01", codeChanged: Bool = false) -> String {
            StudioDevicePresentation.connectionAction(endpoint: selected, name: name, host: host,
                                                       serial: serial, accessCodeChanged: codeChanged)
        }
        XCTAssertEqual(action(nil), "Connect")
        XCTAssertEqual(action(endpoint), "Reconnect", "Retained target intent is the same whether connected or disconnected.")
        XCTAssertEqual(action(endpoint, name: " Studio printer ", host: " 192.168.1.12\n", serial: "TESTPRINTER01 "), "Reconnect")
        XCTAssertEqual(action(endpoint, serial: "testprinter01"), "Update connection")
        XCTAssertEqual(action(endpoint, host: "192.168.1.13"), "Update connection")
        XCTAssertEqual(action(endpoint, serial: "TESTPRINTER02"), "Update connection")
        XCTAssertEqual(action(endpoint, name: "Other name"), "Update connection")
        XCTAssertEqual(action(endpoint, codeChanged: true), "Update connection")
    }

    // MARK: Redesign E1

    @MainActor
    private func job(_ fields: String) throws -> StudioPrinterSnapshot {
        var reducer = StudioPrinterTelemetryReducer()
        let json = #"{"print":{"command":"push_status","msg":0,"# + fields + "}}"
        return try XCTUnwrap(try reducer.consume(Data(json.utf8)))
    }

    @MainActor
    func testFinishTimeCurrentStaleAndAcrossMidnight() throws {
        let zone = TimeZone(identifier: "UTC")!
        let locale = Locale(identifier: "en_US")
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let reported = calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 18, minute: 44))!
        let running = try job(#""gcode_state":"RUNNING","mc_remaining_time":62,"mc_percent":46"#)
        let current = StudioDevicePresentation.finishTime(running, reportedAt: reported, isCurrent: true, now: reported, timeZone: zone, locale: locale)
        XCTAssertEqual(current?.hasPrefix("done "), true)
        XCTAssertEqual(current?.replacingOccurrences(of: "\u{202F}", with: " "), "done 7:46 PM")
        let stale = StudioDevicePresentation.finishTime(running, reportedAt: reported, isCurrent: false, now: reported, timeZone: zone, locale: locale)
        XCTAssertEqual(stale?.replacingOccurrences(of: "\u{202F}", with: " "), "about 7:46 PM")

        let late = calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 23, minute: 30))!
        let overnight = try job(#""gcode_state":"RUNNING","mc_remaining_time":105"#)
        let tomorrow = StudioDevicePresentation.finishTime(overnight, reportedAt: late, now: late, timeZone: zone, locale: locale)
        XCTAssertEqual(tomorrow?.replacingOccurrences(of: "\u{202F}", with: " "), "done 1:15 AM tomorrow")

        let idle = try job(#""gcode_state":"FINISH","mc_remaining_time":0"#)
        XCTAssertNil(StudioDevicePresentation.finishTime(idle, reportedAt: reported, now: reported, timeZone: zone, locale: locale))
        XCTAssertNil(StudioDevicePresentation.finishTime(running, reportedAt: nil))
    }

    @MainActor
    func testIdlePrintCardText() throws {
        XCTAssertEqual(StudioDevicePresentation.idleJobText(try job(#""gcode_state":"IDLE""#)), "No active print")
        XCTAssertEqual(StudioDevicePresentation.idleJobText(try job(#""gcode_state":"FINISH","subtask_name":"Bracket""#)),
                       "Last print: Bracket, Finished")
        XCTAssertEqual(StudioDevicePresentation.idleJobText(try job(#""gcode_state":"FAILED","subtask_name":"Bracket""#)),
                       "Last print: Bracket")
        XCTAssertNil(StudioDevicePresentation.idleJobText(try job(#""gcode_state":"RUNNING","subtask_name":"Bracket""#)))
    }

    func testPrinterModeNeverGuessesTheSettings() {
        XCTAssertEqual(StudioDevicePresentation.printerMode(phase: .connected, remote: false, hasPrinter: true), "Not reported by the printer")
        XCTAssertEqual(StudioDevicePresentation.printerMode(phase: .reconnecting, remote: false, hasPrinter: true), "Not reported by the printer")
        XCTAssertEqual(StudioDevicePresentation.printerMode(phase: .disconnected, remote: false, hasPrinter: true), "Unknown while not connected")
        XCTAssertEqual(StudioDevicePresentation.printerMode(phase: .connected, remote: false, hasPrinter: false), "No printer connected")
    }

    // MARK: Device backlog (2026-10-20)

    @MainActor
    func testEmptyStateButtonConnectsOrReconnects() {
        XCTAssertEqual(StudioDeviceView.emptyStateConnectTitle(hasPrinter: false), "Add printer")
        XCTAssertEqual(StudioDeviceView.emptyStateConnectTitle(hasPrinter: true), "Reconnect")
    }

    @MainActor
    func testAssistantBadgeCountsOnlyUnseenShownNotices() {
        XCTAssertEqual(StudioDeviceView.assistantBadge(shown: ["A", "B"], seen: []), 2)
        XCTAssertEqual(StudioDeviceView.assistantBadge(shown: ["A", "B"], seen: ["A", "B"]), 0, "Cleared once Assistant was opened")
        XCTAssertEqual(StudioDeviceView.assistantBadge(shown: ["A", "B", "C"], seen: ["A", "B"]), 1, "Only new codes light it again")
        XCTAssertEqual(StudioDeviceView.assistantBadge(shown: [], seen: ["A"]), 0)
    }

    func testOneNameForEachSpoolOnEveryScreen() {
        XCTAssertEqual(StudioFilamentSlot(amsID: 254, slotID: 0).displayName(), "Left spool")
        XCTAssertEqual(StudioFilamentSlot(amsID: 255, slotID: 0).displayName(), "Right spool")
        XCTAssertEqual(StudioFilamentSlot(amsID: 255, slotID: 0).displayName(externalCount: 1), "External spool")
        XCTAssertEqual(StudioFilamentSlot(amsID: 0, slotID: 2).displayName(), "A3")
        XCTAssertEqual(StudioFilamentSlot(amsID: 254, slotID: 0).name(), "Ext-L", "Identifiers keep the slot address")
        XCTAssertEqual(StudioDevicePresentation.connectionAction(endpoint: nil, name: "", host: "", serial: "", accessCodeChanged: false), "Connect")
    }

    func testLocalNetworkDenialIsRecognised() {
        XCTAssertTrue(StudioLocalNetworkSettings.isPermissionMessage(StudioLANConnectionDeadline.permissionFailure))
        XCTAssertTrue(StudioLocalNetworkSettings.isPermissionMessage(StudioLANConnectionDeadline.permissionFailure + " Reconnecting automatically…"))
        XCTAssertFalse(StudioLocalNetworkSettings.isPermissionMessage("The printer could not be reached."))
    }
}
