import XCTest
import UIKit
@testable import Studio

/// The iPhone app (owner, 15 Nov 2026): what an iPhone launches (never the slicer), which
/// sections fold and stay folded, and the one line each folded section shows, from the same
/// synthetic printer reports the screen tests use. Offline; nothing reaches a printer.
@MainActor final class StudioPhoneRootTests: XCTestCase {
    func testFilesHandoffExplainsModelsAndSlicedPreviewWithoutReadingTheDocument() {
        for file in ["bracket.3mf", "sample.stl", "part.STEP", "model.obj"] {
            XCTAssertEqual(StudioPhoneFileHandoff(url: URL(fileURLWithPath: "/never-open/" + file)), .project)
        }
        for file in ["part.GCODE.3MF", "toolpath.gcode"] {
            XCTAssertEqual(StudioPhoneFileHandoff(url: URL(fileURLWithPath: "/never-open/" + file)), .preview)
        }
        XCTAssertNil(StudioPhoneFileHandoff(url: URL(string: "https://example.invalid/test.3mf")!))
        XCTAssertNil(StudioPhoneFileHandoff(url: URL(fileURLWithPath: "/never-open/example.txt")))
    }

    func testPhonePathTracksAnOutageEvenWhenTheInterfaceComesBackTheSame() {
        var path = StudioPhoneNetworkPath()
        XCTAssertNil(path.observe(.cellular))
        XCTAssertEqual(path.observe(.cellular), .updated)
        XCTAssertNil(path.observe(.unavailable))
        XCTAssertNil(path.observe(.unavailable))
        XCTAssertEqual(path.observe(.cellular), .restored)
        XCTAssertEqual(path.observe(.cellular), .updated)
        XCTAssertEqual(path.observe(.wifi), .toWiFi)
        XCTAssertNil(path.observe(.unavailable))
        XCTAssertEqual(path.observe(.cellular), .toCellular)
        var initiallyOffline = StudioPhoneNetworkPath()
        XCTAssertNil(initiallyOffline.observe(.unavailable))
        XCTAssertEqual(initiallyOffline.observe(.wifi), .restored)
    }

    private func snapshot(_ json: String) throws -> StudioPrinterSnapshot {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(StudioDeviceUIFixture.version.utf8))
        return try XCTUnwrap(try reducer.consume(Data(json.utf8)))
    }
    private func snapshot(_ data: Data) throws -> StudioPrinterSnapshot {
        try snapshot(String(decoding: data, as: UTF8.self))
    }
    private func texts(_ summary: StudioPhoneSummary) -> [String] {
        summary.parts.compactMap { if case .text(let text, _) = $0 { return text } else { return nil } }
    }

    func testPhoneCalibrationDefaultsUseSupportedStepsAndTheExistingWireBits() throws {
        let all: [StudioCalibrationItem] = [.motorNoise, .vibration, .bedLeveling, .highTemperatureBed, .nozzleOffset]
        let withoutMotor = all.filter { $0 != .motorNoise }
        let early = StudioPhoneCalibrationOptions.selection(available: withoutMotor, choices: [:])
        XCTAssertEqual(early, Set([.vibration, .bedLeveling, .nozzleOffset]))
        XCTAssertEqual(try XCTUnwrap(StudioCalibrationCommand.start(early))["option"] as? Int, 22)

        let supported = StudioPhoneCalibrationOptions.selection(available: all, choices: [:])
        XCTAssertEqual(supported, Set([.motorNoise, .vibration, .bedLeveling, .nozzleOffset]))
        XCTAssertFalse(supported.contains(.highTemperatureBed), "Heating is an explicit choice")
        XCTAssertEqual(try XCTUnwrap(StudioCalibrationCommand.start(supported))["option"] as? Int, 30)

        let heated = StudioPhoneCalibrationOptions.selection(available: all, choices: [.highTemperatureBed: true])
        XCTAssertEqual(try XCTUnwrap(StudioCalibrationCommand.start(heated))["option"] as? Int, 62)
        XCTAssertFalse(StudioPhoneCalibrationOptions.selection(available: withoutMotor,
            choices: [.motorNoise: true]).contains(.motorNoise), "A saved choice cannot override a capability report")
    }

    func testPhoneCalibrationKeepsExplicitChoicesWhenCapabilitiesChange() {
        let all: [StudioCalibrationItem] = [.motorNoise, .vibration, .bedLeveling, .highTemperatureBed, .nozzleOffset]
        let choices: [StudioCalibrationItem: Bool] = [.motorNoise: false, .bedLeveling: false, .highTemperatureBed: true]
        let reduced = StudioPhoneCalibrationOptions.selection(available: [.vibration, .nozzleOffset], choices: choices)
        XCTAssertEqual(reduced, Set([.vibration, .nozzleOffset]))
        let restored = StudioPhoneCalibrationOptions.selection(available: all, choices: choices)
        XCTAssertEqual(restored, Set([.vibration, .highTemperatureBed, .nozzleOffset]),
                       "A returning capability must not replace the person's selections")
    }

    // MARK: The slicer stays off

    func testAnIPhoneLaunchesThePrinterAppWithoutTheSlicer() {
        XCTAssertEqual(StudioPhoneLaunch.kind(idiom: .phone), .printerOnly)
        XCTAssertEqual(StudioPhoneLaunch.kind(idiom: .pad), .slicer)
        XCTAssertFalse(StudioPhoneLaunch.createsSlicer(.printerOnly), "No project model on an iPhone, so no slicer bridge or engine")
        XCTAssertTrue(StudioPhoneLaunch.createsSlicer(.slicer), "The iPad keeps the slicer")
        XCTAssertFalse(StudioPhoneLaunch.warmsSlicerTables(.printerOnly), "The iPhone does not decode the slicer's settings tables")
        XCTAssertTrue(StudioPhoneLaunch.warmsSlicerTables(.slicer))
        // These tests run on the simulator they were built for: the decision follows the device.
        XCTAssertEqual(StudioPhoneLaunch.current, UIDevice.current.userInterfaceIdiom == .phone ? .printerOnly : .slicer)
        XCTAssertEqual(StudioDeviceWord.name, UIDevice.current.userInterfaceIdiom == .phone ? "iPhone" : "iPad")
    }

    /// The count the iPhone's screen tests read ("bridges=0") is a real count: every project model
    /// (the only place a slicer bridge is made) adds one.
    func testEveryProjectModelIsCountedAsASlicerBridge() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("StudioPhoneCensus-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let before = StudioEngineCensus.bridges
        let model = StudioModel(storageRoot: root)
        XCTAssertEqual(StudioEngineCensus.bridges, before + 1)
        XCTAssertFalse(model.initialized, "Making the model starts nothing: the engine waits for start()")
    }

    func testPrinterWorkspaceActivityFollowsThePickedMemberAndTab() throws {
        let makeStore: (any StudioPrinterEndpointStore) -> StudioDeviceStore = { endpoints in
            StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                              makeTransport: { StudioUnavailableAutomaticTransport() })
        }
        let fleet = StudioPrinterFleet(first: makeStore(StudioPrinterMemoryEndpoint()), roster: StudioPrinterRosterMemory()) {
            endpoints, _ in makeStore(endpoints)
        }
        let tabs = StudioPhoneTabs()
        // Keep the production closure from the old screen, as SwiftUI does until disappearance.
        let firstActivity = tabs.printerWorkspaceActivity(for: fleet.pickedMember.id, in: fleet)
        XCTAssertTrue(firstActivity())

        let second = try XCTUnwrap(fleet.add())
        let secondActivity = tabs.printerWorkspaceActivity(for: second.id, in: fleet)
        XCTAssertFalse(firstActivity(), "Switching printers deactivates the old camera even while Printer stays selected")
        XCTAssertTrue(StudioDeviceCameraLifetime.shouldStopOnDisappear(presentingFullScreen: false,
                                                                       workspaceActive: firstActivity()))
        XCTAssertTrue(secondActivity())

        XCTAssertEqual(StudioPhoneTab.allCases, [.printer, .files, .tools])
        for tab in [StudioPhoneTab.files, .tools] {
            tabs.tab = tab
            XCTAssertFalse(firstActivity())
            XCTAssertFalse(secondActivity(), "A hidden Printer tab is inactive")
        }
        tabs.tab = .printer
        XCTAssertTrue(secondActivity())

        fleet.pick(StudioPrinterFleet.firstID)
        XCTAssertTrue(firstActivity())
        XCTAssertFalse(secondActivity(), "A removed empty member cannot keep its old workspace active")
    }

    func testPrinterAlertCountUsesShownNoticesWithoutDoubleCountingThePrintError() throws {
        let clean = try snapshot(StudioDeviceUIFixture.sync)
        let error = try snapshot(#"{"print":{"command":"push_status","msg":0,"gcode_state":"PAUSE","print_error":50364426}}"#)
        XCTAssertEqual(error.printError, 50364426)
        let dictionary = StudioHMSDictionary.unavailable
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 0, printError: clean.printError, dictionary: dictionary, isCurrent: true), 0)
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 0, printError: error.printError, dictionary: dictionary, isCurrent: true), 1,
                       "A print error without HMS still opens its existing details")
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 1, printError: error.printError, dictionary: dictionary, isCurrent: true), 1,
                       "The print error is not added again to the printer's shown HMS count")
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 2, printError: error.printError, dictionary: dictionary, isCurrent: true), 2)
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 127, printError: nil, dictionary: dictionary, isCurrent: true), 127,
                       "The accessible count stays exact even when the visible badge says 99+")
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 0, printError: nil, dictionary: dictionary, isCurrent: true), 0)
    }

    func testPhoneNotificationTargetsTheReportingPrinter() throws {
        let makeStore: (any StudioPrinterEndpointStore) -> StudioDeviceStore = { endpoints in
            StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                              makeTransport: { StudioUnavailableAutomaticTransport() })
        }
        let first = StudioPrinterMemoryEndpoint()
        try first.save(.init(name: "Workshop", host: "first.invalid", serial: "fixture-first"))
        let secondID = UUID()
        let roster = StudioPrinterRosterMemory()
        try StudioPrinterRosterSlot(id: secondID, roster: roster)
            .save(.init(name: "Bench", host: "second.invalid", serial: "fixture-second"))
        let fleet = StudioPrinterFleet(first: makeStore(first), roster: roster) { endpoints, _ in makeStore(endpoints) }

        let second = try XCTUnwrap(fleet.printers.first { $0.id == secondID })
        let secondHash = try XCTUnwrap(StudioSpoolPlace.printerSHA256(second.store))
        let secondAlert = StudioPhoneNotificationDestination.printer(secondHash)
        XCTAssertEqual(secondAlert.memberID(in: fleet), secondID)
        fleet.pick(secondID)
        XCTAssertEqual(StudioPhoneNotificationDestination.companion.memberID(in: fleet), StudioPrinterFleet.firstID)
        XCTAssertNil(StudioPhoneNotificationDestination.unknown.memberID(in: fleet))
        fleet.remove(secondID)
        XCTAssertNil(secondAlert.memberID(in: fleet), "A removed printer's alert cannot switch to another printer")
        XCTAssertEqual(StudioPhoneNotificationDestination.unknown.memberID(in: fleet), StudioPrinterFleet.firstID)
    }

    func testStalePrinterAlertCountIgnoresRetainedWarningsAndPrintError() {
        let dictionary = StudioHMSDictionary.unavailable
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 3, printError: 50364426,
                                                     dictionary: dictionary, isCurrent: false), 0)
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 1, printError: nil,
                                                     dictionary: dictionary, isCurrent: true), 1)
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 0, printError: nil,
                                                     dictionary: dictionary, isCurrent: true), 0)
    }

    func testPhoneReadsBundledDryingPresetsForH2CWithoutASlicer() {
        let profiles = Bundle.main.bundleURL.appendingPathComponent("CoreResources/profiles", isDirectory: true)
        let choices = StudioPhoneDryingPresets.read(printer: "Bambu Lab H2C 0.4 nozzle", from: profiles)
        guard let pla = choices.first(where: { $0.filamentID == "GFA00" }) else {
            return XCTFail("The H2C filament presets include Bambu PLA Basic")
        }
        XCTAssertNotNil(pla.dryingDefaults(typeCode: 1))
        XCTAssertNotNil(pla.dryingDefaults(typeCode: 4))
        XCTAssertTrue(StudioPhoneDryingPresets.read(printer: "Unsupported printer", from: profiles).isEmpty)
    }

    func testPhoneFilamentCatalogUsesTheReportedModelAndSlotNozzle() async throws {
        let report = try snapshot(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","device":{"nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS00","stat":0},{"id":1,"diameter":0.6,"type":"HS00","stat":0}]}}}}"#)
        let right = await StudioPhoneFilamentPresets.choices(for: report)
        let petg = try XCTUnwrap(right.first { $0.filamentID == "GFG99" })
        XCTAssertEqual(petg.name, "Generic PETG")
        XCTAssertEqual(petg.settingID, "GFSG99_18")
        XCTAssertEqual(petg.temperatureMin, 220)
        XCTAssertEqual(petg.temperatureMax, 270)
        XCTAssertEqual(petg.physicalExtruderMap, [1, 0])
        XCTAssertEqual(petg.extruderLevel(physicalID: 0), 0)
        XCTAssertTrue(right.contains { $0.filamentID == "GFG96" })

        let left = await StudioPhoneFilamentPresets.choices(for: report, slot: .init(amsID: 254, slotID: 0))
        XCTAssertEqual(left.first { $0.filamentID == petg.filamentID }?.settingID, "GFSG99_19")

        let unknownModel = try snapshot(#"{"print":{"command":"push_status","msg":0,"printer_type":"Unsupported","gcode_state":"IDLE","device":{"nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS00","stat":0}]}}}}"#)
        let missingNozzle = try snapshot(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE"}}"#)
        let unknown = await StudioPhoneFilamentPresets.choices(for: unknownModel)
        let incomplete = await StudioPhoneFilamentPresets.choices(for: missingNozzle)
        XCTAssertTrue(unknown.isEmpty)
        XCTAssertTrue(incomplete.isEmpty)
    }

    func testPrinterAlertCountKeepsInternalPrintErrorsHidden() throws {
        let dictionary = StudioHMSDictionary(info: Data(#"{"result":0,"ver":1,"data":{"device_error":{"en":[{"ecode":"0C008002","intro":""}]}}}"#.utf8), actions: nil)
        XCTAssertTrue(dictionary.isLoaded)
        let internalReport = try snapshot(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","print_error":201359362}}"#)
        XCTAssertEqual(internalReport.printError, 201359362)
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 0, printError: internalReport.printError, dictionary: dictionary, isCurrent: true), 0)
        XCTAssertEqual(StudioPhonePrinterIssue.count(noticeCount: 2, printError: internalReport.printError, dictionary: dictionary, isCurrent: true), 2,
                       "Other shown notices remain available even when print_error is internal")
    }

    // MARK: Folding

    func testCameraAndPrintIgnoreLegacyFoldedPreferences() throws {
        let suite = "StudioPhoneFixedSections." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let environment: [String: String] = [:]
        for section in [StudioPhoneSection.camera, .print] {
            defaults.set(true, forKey: StudioPhoneSection.storageKey(section, environment: environment))
            XCTAssertFalse(section.canFold)
            XCTAssertFalse(StudioPhoneSection.isFolded(section, defaults: defaults, environment: environment),
                           "An older folded preference cannot hide Camera or Print")
        }
        for section in [StudioPhoneSection.temperatures, .filament, .move, .fanLight] {
            XCTAssertTrue(section.canFold)
            defaults.set(true, forKey: StudioPhoneSection.storageKey(section, environment: environment))
            XCTAssertTrue(StudioPhoneSection.isFolded(section, defaults: defaults, environment: environment))
            defaults.set(false, forKey: StudioPhoneSection.storageKey(section, environment: environment))
            XCTAssertFalse(StudioPhoneSection.isFolded(section, defaults: defaults, environment: environment))
        }
    }

    func testSectionsFoldByDefaultAndRememberTheOwnersChoice() throws {
        let suite = "StudioPhoneRootTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let plain: [String: String] = [:]
        // The first overview leaves the camera and job open.
        XCTAssertEqual(StudioPhoneSection.allCases.filter { StudioPhoneSection.isFolded($0, defaults: defaults, environment: plain) },
                       [.temperatures, .filament, .move, .fanLight])
        defaults.set(true, forKey: StudioPhoneSection.storageKey(.temperatures, environment: plain))
        defaults.set(false, forKey: StudioPhoneSection.storageKey(.move, environment: plain))
        defaults.set(false, forKey: StudioPhoneSection.storageKey(.filament, environment: plain))
        XCTAssertTrue(StudioPhoneSection.isFolded(.temperatures, defaults: defaults, environment: plain))
        XCTAssertFalse(StudioPhoneSection.isFolded(.move, defaults: defaults, environment: plain))
        XCTAssertFalse(StudioPhoneSection.isFolded(.filament, defaults: defaults, environment: plain))
        XCTAssertFalse(StudioPhoneSection.isFolded(.camera, defaults: defaults, environment: plain), "One section's choice is its own")
        // One key per section; a screen-test session keeps its own.
        let keys = Set(StudioPhoneSection.allCases.map { StudioPhoneSection.storageKey($0, environment: plain) })
        XCTAssertEqual(keys.count, StudioPhoneSection.allCases.count)
        let session = ["STUDIO_UI_TEST_SESSION": UUID().uuidString]
        XCTAssertNotEqual(StudioPhoneSection.storageKey(.temperatures, environment: session),
                          StudioPhoneSection.storageKey(.temperatures, environment: plain))
        XCTAssertTrue(StudioPhoneSection.isFolded(.filament, defaults: defaults, environment: session),
                      "A fresh session starts from the defaults even when Filament was opened elsewhere")
    }

    func testMoveIsLockedWhilePrintingAndAvailableWhilePaused() throws {
        let printing = StudioPrintControlReport(try snapshot(StudioDeviceUIFixture.monitoring))
        XCTAssertTrue(printing.motionLocked)
        XCTAssertEqual(StudioPhoneSummaries.move(printing, step: 10).spoken, "After print")
        let idle = StudioPrintControlReport(try snapshot(StudioDeviceUIFixture.sync))
        XCTAssertFalse(idle.motionLocked)
        XCTAssertEqual(StudioPhoneSummaries.move(nil, step: 1).spoken, "1 mm steps")
        XCTAssertEqual(StudioPhoneSection.print.title(printing: true), "Print")
        XCTAssertEqual(StudioPhoneSection.print.title(printing: false), "Status")
        XCTAssertEqual(StudioPhoneSection.fanLight.title(printing: false), "Fans")
        #if targetEnvironment(simulator)
        let paused = StudioPrintControlReport(try snapshot(StudioDeviceUIFixture.phase3Report("phase3-paused")))
        XCTAssertFalse(paused.motionLocked, "A paused print can be moved")
        #endif
    }

    // MARK: Summaries from the screen tests' printers

    func testCameraSummaries() {
        XCTAssertEqual(StudioPhoneSummaries.camera(.live).parts, [.liveDot, .text("Live", .plain)])
        XCTAssertEqual(StudioPhoneSummaries.camera(.live).spoken, "Live")
        XCTAssertEqual(StudioPhoneSummaries.camera(.off).spoken, "Off")
        XCTAssertEqual(StudioPhoneSummaries.camera(.unsupported).spoken, "Unsupported video format")
        XCTAssertEqual(StudioPhoneSummaries.camera(.failed).spoken, "Camera unavailable")
        XCTAssertEqual(StudioPhoneSummaries.camera(.connecting).spoken, "Connecting…")
        XCTAssertEqual(StudioPhoneSummaries.camera(.unavailable).spoken, "Not set up")
    }

    func testPrintingSummaries() throws {
        // "monitoring": an H2C printing Bracket sample, 42 %, 86 minutes left, layer 84 of 200.
        let printing = try snapshot(StudioDeviceUIFixture.monitoring)
        XCTAssertEqual(StudioPhoneSummaries.print(printing, isCurrent: false, stopped: false, waiting: "Waiting").spoken, "Status out of date")
        XCTAssertEqual(StudioPhoneSummaries.print(printing, isCurrent: true, stopped: false, waiting: "Waiting").spoken, "42% · 1h 26m left")
        XCTAssertEqual(StudioPhoneSummaries.print(printing, isCurrent: true, stopped: true, waiting: "Waiting").spoken, "Stopped",
                       "A print this app saw stop is not shown as running")
        XCTAssertEqual(StudioPhoneSummaries.print(nil, isCurrent: false, stopped: false, waiting: "Connecting…").spoken, "Connecting…")
        XCTAssertEqual(StudioPhoneJobFacts.timeLeft(86), "1 h 26 min")
        XCTAssertEqual(StudioPhoneJobFacts.timeLeft(38), "38 min")
        XCTAssertNil(StudioPhoneJobFacts.timeLeft(nil))
        XCTAssertEqual(StudioPhoneJobFacts.layer(printing), "Layer 84 / 200")
        let report = StudioPrintControlReport(printing)
        // Left, right, bed, chamber; the right nozzle and the bed are heating.
        let temperatures = StudioPhoneSummaries.temperatures(report, isCurrent: true)
        XCTAssertEqual(texts(temperatures).filter { $0 != "·" }.count, report.heaters.count)
        XCTAssertEqual(report.heaters, [.nozzle(1), .nozzle(0), .bed, .chamber])
        let hot = temperatures.parts.compactMap { part -> String? in if case .text(let text, .hot) = part { return text } else { return nil } }
        XCTAssertTrue(hot.contains("59°"), "The bed heading for 60° is shown hot: \(temperatures.parts)")
        XCTAssertTrue(temperatures.spoken.hasPrefix("Left nozzle "), temperatures.spoken)
        XCTAssertTrue(temperatures.spoken.contains("Bed 59°"), temperatures.spoken)
        XCTAssertTrue(temperatures.spoken.contains("Chamber 32°"), temperatures.spoken)
        let stale = StudioPhoneSummaries.temperatures(report, isCurrent: false)
        XCTAssertFalse(stale.parts.contains { if case .text(_, .hot) = $0 { return true } else { return false } },
                       "A report that is not current is never shown as hot")
        // The first unit's four places (one empty), its name, and one more unit.
        let filament = StudioPhoneSummaries.filament(printing)
        let swatches = filament.parts.filter { if case .swatch = $0 { return true } else { return false } }.count
        let empty = filament.parts.filter { $0 == .emptySwatch }.count
        XCTAssertEqual(swatches + empty, 4)
        XCTAssertEqual(empty, 1, "Tray A2 is reported empty")
        // The fixture's first unit is an AMS 2 Pro; the name is the iPad's own (StudioDevicePresentation.amsName).
        XCTAssertEqual(texts(filament), ["AMS 2 Pro 1", "+1"])
        XCTAssertEqual(filament.spoken, "AMS 2 Pro 1, 3 spools, 1 more unit")
        XCTAssertNil(StudioPhoneSummaries.filamentNote(printing), "Two units: each names itself in the section")
        XCTAssertEqual(StudioPhoneSummaries.move(report, step: 10).spoken, "After print")
    }

    func testIdleSummaries() throws {
        // "sync": an idle H2C with one AMS and one spool.
        let idle = try snapshot(StudioDeviceUIFixture.sync)
        XCTAssertEqual(StudioPhoneSummaries.print(idle, isCurrent: true, stopped: false, waiting: "Waiting").spoken, "Ready")
        XCTAssertEqual(StudioPhoneSummaries.print(idle, isCurrent: false, stopped: false, waiting: "Waiting").spoken, "Idle",
                       "Ready only on a current report")
        let report = StudioPrintControlReport(idle)
        XCTAssertEqual(StudioPhoneSummaries.move(report, step: 10).spoken, "10 mm steps")
        XCTAssertEqual(StudioPhoneSummaries.move(report, step: 1).spoken, "1 mm steps")
        let filament = StudioPhoneSummaries.filament(idle)
        XCTAssertEqual(filament.parts.first, .swatch("218959FF"))
        XCTAssertEqual(texts(filament), ["AMS 2 Pro 1"])
        XCTAssertEqual(StudioPhoneSummaries.filamentNote(idle), "AMS 2 Pro 1", "One unit: its name in the open header")
        XCTAssertEqual(StudioPhoneSummaries.fanLight(report).spoken, "Fan off")
        #if targetEnvironment(simulator)
        // "phase3-finished": the last print by name.
        let finished = try snapshot(StudioDeviceUIFixture.phase3Report("phase3-finished"))
        XCTAssertEqual(StudioPhoneSummaries.print(finished, isCurrent: true, stopped: false, waiting: "Waiting").spoken, "Ready")
        let paused = try snapshot(StudioDeviceUIFixture.phase3Report("phase3-paused"))
        XCTAssertEqual(StudioPhoneSummaries.print(paused, isCurrent: true, stopped: false, waiting: "Waiting").spoken, "Paused · 42%")
        XCTAssertEqual(StudioPhoneSummaries.print(paused, isCurrent: true, stopped: false, waiting: "Waiting").parts.first,
                       .text("Paused · 42%", .attention))
        // The idle layout fixture reports the H2C's part cooling fan.
        let air = StudioPrintControlReport(try snapshot(StudioDeviceUIFixture.motionIdle))
        let fanLight = StudioPhoneSummaries.fanLight(air).spoken
        XCTAssertFalse(fanLight.isEmpty)
        XCTAssertFalse(fanLight.contains("Light"))
        #endif
    }

    func testNothingReportedSaysNothing() {
        XCTAssertEqual(StudioPhoneSummaries.temperatures(nil, isCurrent: true), .none)
        XCTAssertEqual(StudioPhoneSummaries.filament(nil), .none)
        XCTAssertEqual(StudioPhoneSummaries.fanLight(nil), .none)
        XCTAssertEqual(StudioPhoneSummaries.move(nil, step: 10).spoken, "10 mm steps")
    }
}
