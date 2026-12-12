import XCTest
@testable import Studio

/// Printer errors and the Assistant (spec 10-hms-errors): the bundled H2C HMS
/// dictionary, Bambu's code formats, the error dialog's buttons and the exact
/// recovery commands. No printer, no network.
final class StudioPrinterErrorsTests: XCTestCase {
    /// The staged H2C dictionary when the host app carries it, else an inline
    /// sample with the same entries (texts copied from hms_en_31B.json).
    private var dictionary: StudioHMSDictionary {
        StudioHMSDictionary.bundled.isLoaded ? StudioHMSDictionary.bundled : Self.sample
    }

    private static let sample = StudioHMSDictionary(info: Data(sampleInfo.utf8), actions: Data(sampleActions.utf8))

    private static let sampleInfo = #"""
    {"result":0,"t":1761711923,"ver":202511162200,"data":{
     "device_hms":{"ver":202511162200,"en":[
      {"ecode":"0700F40000020001","intro":"Filament and hotend matching failed. Please verify that the hotend in the hotend rack slot 5 is correctly installed."},
      {"ecode":"1800930000020003","intro":"The AMS-HT A heater 2 cooling fan cannot start because the power adapter is not connected."},
      {"ecode":"1A00210000010002","intro":"Power loss occurred while fetching/nesting the hotend. Please nest the hotend from slot 1 on the rack back onto the toolhead, then move the toolhead to the center of the build plate."},
      {"ecode":"0500030000020012","intro":""}]},
     "device_error":{"ver":202511162200,"en":[
      {"ecode":"03008044","intro":"Fire was detected inside the chamber."},
      {"ecode":"03008003","intro":"Spaghetti defects were detected by the AI Print Monitoring. Please check the quality of the printed model before continuing your print."},
      {"ecode":"0300800A","intro":"A Filament pile-up was detected by AI Print Monitoring. Please clean filament from the waste chute."},
      {"ecode":"07FE8007","intro":"Please observe the nozzle of the left extruder. If the filament has been extruded, select \"Continue\"; if it is not, please push the filament forward slightly, and then select \"Retry\"."},
      {"ecode":"07008036","intro":"Hotend rack coarse homing failed. Please check for obstructions or if the build plate is misaligned."},
      {"ecode":"05024017","intro":"The task failed due to a timeout on the induction hotend switch. Please go to the \"Hotend & Rack\" page and click \"Read All\" to switch manually."},
      {"ecode":"0502C010","intro":"Due to printer power limitations, printing, calibration, controls and other actions cannot be performed during AMS drying. Please stop the drying process before proceeding with any other operation."},
      {"ecode":"07FF8012","intro":"Failed to get AMS mapping table; please select \"Resume\" to retry."},
      {"ecode":"07018007","intro":"Failed to extrude the filament. Please check Assistant for more details."},
      {"ecode":"0500808C","intro":"Detected build plate offset or debris. Please align the build plate with the heatbed."},
      {"ecode":"0500808C","intro":"Detected build plate offset. Please align the build plate with the heatbed."},
      {"ecode":"0502400B","intro":""},{"ecode":"0502400A","intro":""},{"ecode":"05024007","intro":""},
      {"ecode":"0502400C","intro":""},{"ecode":"05024009","intro":""},{"ecode":"05024008","intro":""},
      {"ecode":"05008030","intro":""},{"ecode":"0C008002","intro":""}]}}}
    """#

    private static let sampleActions = #"""
    {"result":0,"t":1761716465,"ver":202511162200,"data":[
     {"ecode":"03008044","image":"","actions":[29,39],"device":"31B"},
     {"ecode":"03008003","image":"278fea69c51afd33a450643e21462345.png","actions":[1,3,5],"device":"31B"},
     {"ecode":"0300800A","image":"","actions":[4,6],"device":"31B"},
     {"ecode":"07FE8007","image":"e38fb2be2bcae43215b99ae028ae551d.png","actions":[7,8],"device":"31B"},
     {"ecode":"07008036","image":"","actions":[39,34,51],"device":"31B"},
     {"ecode":"05024017","image":"","actions":[49],"device":"31B"},
     {"ecode":"0502C010","image":"","actions":[35],"device":"default"},
     {"ecode":"07018007","image":"","actions":[6,4],"device":"31B"}]}
    """#

    /// Bambu's compact JSON with sorted keys, as the store frames it (sequence fixed).
    private func wire(_ envelope: String, _ fields: [String: Any]?) throws -> String {
        var payload = try XCTUnwrap(fields)
        payload["sequence_id"] = "30001"
        let data = try JSONSerialization.data(withJSONObject: [envelope: payload], options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Codes

    func testPrintErrorFormatsAndLevels() {
        XCTAssertEqual(StudioPrinterErrorCode.ecode(50364426), "0300800A")
        XCTAssertEqual(StudioPrinterErrorCode.display(50364426), "0300-800A")
        XCTAssertEqual(StudioPrinterErrorLevel(printError: 50364426), .warning)
        XCTAssertEqual(StudioPrinterErrorCode.ecode(84033559), "05024017")
        XCTAssertEqual(StudioPrinterErrorCode.display(84033559), "0502-4017")
        XCTAssertEqual(StudioPrinterErrorLevel(printError: 84033559).title, "Error")
        XCTAssertEqual(StudioPrinterErrorCode.ecode(84066320), "0502C010")
        XCTAssertEqual(StudioPrinterErrorCode.display(84066320), "0502-C010")
        XCTAssertEqual(StudioPrinterErrorLevel(printError: 84066320).title, "Info")
        XCTAssertEqual(StudioPrinterErrorLevel(printError: 0x0300_FFFF).title, "Unknown")
        XCTAssertEqual(StudioPrinterErrorCode.display(-5), "", "get_error_code_str is empty for negative codes")
        XCTAssertFalse(StudioPrinterErrorCode.isActive(nil))
        XCTAssertFalse(StudioPrinterErrorCode.isActive(0))
        XCTAssertFalse(StudioPrinterErrorCode.isActive(-3))
        XCTAssertFalse(StudioPrinterErrorCode.isActive(0xF000_0001), "Bambu reads print_error as a 32-bit int")
        XCTAssertTrue(StudioPrinterErrorCode.isActive(50364426))
    }

    func testHMSLongCodeLevelModuleAndWiki() {
        let matching = StudioPrinterHMS(attr: 0x0700_F400, code: 0x0002_0001)
        XCTAssertEqual(matching.longCode, "0700F40000020001")
        XCTAssertEqual(matching.severity, .serious)
        XCTAssertEqual(matching.moduleName, "AMS A")
        XCTAssertEqual(matching.text, "0700_F400_0002_0001", "the existing printed form is unchanged")
        XCTAssertEqual(matching.wikiURL, "https://e.bambulab.com/index.php?e=0700F40000020001&s=device_hms&lang=en",
                       "Studio's wiki address without the printer serial")

        let heater = StudioPrinterHMS(attr: 0x1800_9300, code: 0x0002_0003)
        XCTAssertEqual(heater.longCode, "1800930000020003")
        XCTAssertEqual(heater.moduleName, "AMS-HT A")
        let rack = StudioPrinterHMS(attr: 0x1A00_2100, code: 0x0001_0002)
        XCTAssertEqual(rack.longCode, "1A00210000010002")
        XCTAssertEqual(rack.severity, .fatal)
        XCTAssertEqual(rack.moduleName, "Hotend rack")
        let levelFive = StudioPrinterHMS(attr: 0x0700_0100, code: 0x0005_0001)
        XCTAssertEqual(levelFive.longCode, "0700010000000001", "level 5 and above collapse to 00")
        XCTAssertEqual(levelFive.severity, .unknown)
        XCTAssertEqual(StudioPrinterHMS(attr: 0x07FE_0000, code: 0x0003_0001).moduleName, "AMS, left extruder path")
        XCTAssertEqual(StudioPrinterHMS(attr: 0x0C00_0300, code: 0x0004_0001).severity, .info)
    }

    // MARK: Dictionary

    func testDictionaryTextsAndInternalCodes() {
        let dictionary = dictionary
        XCTAssertTrue(dictionary.isLoaded)
        XCTAssertTrue(dictionary.actionsLoaded)
        XCTAssertEqual(dictionary.version, "202511162200")
        XCTAssertEqual(dictionary.text(forPrintError: 0x0300_8044), "Fire was detected inside the chamber.")
        XCTAssertEqual(dictionary.text(forPrintError: 0x0300_800A)?.hasPrefix("A Filament pile-up was detected"), true)
        XCTAssertEqual(dictionary.text(forPrintError: 0x0700_8036)?.hasPrefix("Hotend rack coarse homing failed."), true)
        XCTAssertEqual(dictionary.text(forPrintError: 0x0500_808C)?.hasPrefix("Detected build plate offset or debris."), true,
                       "a duplicate ecode keeps its first text")
        // Appendix B: listed with an empty text, never shown.
        for code in [0x0502_400B, 0x0502_400A, 0x0502_4007, 0x0502_400C, 0x0502_4009, 0x0502_4008, 0x0500_8030, 0x0C00_8002] {
            XCTAssertTrue(dictionary.isInternal(printError: code), StudioPrinterErrorCode.ecode(code))
            XCTAssertNil(dictionary.text(forPrintError: code))
        }
        XCTAssertEqual(dictionary.lookup(printError: 0x0300_FFFF), .unknown, "a missing code is not internal")
        XCTAssertFalse(dictionary.isInternal(printError: 0x0300_FFFF))

        XCTAssertEqual(dictionary.text(forHMS: .init(attr: 0x0700_F400, code: 0x0002_0001))?
            .hasPrefix("Filament and hotend matching failed."), true)
        XCTAssertEqual(dictionary.text(forHMS: .init(attr: 0x1A00_2100, code: 0x0001_0002))?
            .hasPrefix("Power loss occurred while fetching/nesting the hotend."), true)
        XCTAssertEqual(dictionary.lookup(hms: .init(attr: 0x0500_0300, code: 0x0002_0012)), .internalCode)
        XCTAssertEqual(dictionary.lookup(hms: .init(attr: 0x0700_0100, code: 0x0005_0001)), .unknown)
    }

    func testStagedDictionaryIsTheBundledH2CFile() throws {
        guard Bundle.main.url(forResource: "hms_en_31B", withExtension: "json", subdirectory: "CoreResources/hms") != nil else {
            throw XCTSkip("CoreResources/hms is not staged in this host app")
        }
        let bundled = StudioHMSDictionary.bundled
        XCTAssertTrue(bundled.isLoaded)
        XCTAssertTrue(bundled.actionsLoaded)
        XCTAssertEqual(bundled.version, "202511162200")
        XCTAssertEqual(bundled.image(forPrintError: 0x07FE_8007), "e38fb2be2bcae43215b99ae028ae551d.png")
        XCTAssertEqual(bundled.tableActions(forPrintError: 0x0300_8003), [1, 3, 5])
    }

    func testMissingOrEmptyFilesAreUnavailable() {
        let none = StudioHMSDictionary.unavailable
        XCTAssertFalse(none.isLoaded)
        XCTAssertEqual(none.lookup(printError: 0x0300_8044), .unavailable)
        XCTAssertEqual(none.lookup(hms: .init(attr: 0x0700_F400, code: 0x0002_0001)), .unavailable)
        let empty = StudioHMSDictionary(info: Data(#"{"result":0,"ver":1,"data":{}}"#.utf8), actions: nil)
        XCTAssertFalse(empty.isLoaded, "a dictionary without data is not ready")
        let failed = StudioHMSDictionary(info: Data(#"{"result":1,"ver":1,"data":{"device_error":{"en":[]}}}"#.utf8), actions: nil)
        XCTAssertFalse(failed.isLoaded)
        XCTAssertFalse(StudioHMSDictionary(info: Data("not json".utf8), actions: Data("[".utf8)).isLoaded)
        // The bundled 31B dictionary is used for H2C printers only.
        XCTAssertFalse(StudioHMSDictionary.forPrinter(serial: "01P00A000000001", model: "C11").isLoaded)
    }

    func testUnverifiedPrinterWarningsAreReadOnlyAndCannotInheritH2CInstructions() throws {
        for (serial, model, product) in [(nil, nil, nil), ("31BTEST", nil, nil), ("31BTEST", "N1", nil),
                                        ("01PTEST", "O1C", nil), ("31BTEST", "O1C", "Bambu Lab A1"),
                                        ("TEST", "N6", nil), ("TEST", "C12", nil)] as [(String?, String?, String?)] {
            let source = StudioHMSDictionary.forPrinter(serial: serial, model: model, product: product)
            XCTAssertFalse(source.isLoaded)
            for code in [0x07FE_8006, 0x07FF_8012, 0x0300_800A] {
                let alert = try XCTUnwrap(StudioPrinterErrorPresentation(printError: code, dictionary: source))
                XCTAssertTrue(alert.actions.isEmpty)
                XCTAssertTrue(alert.message.contains("Check its screen"))
                XCTAssertFalse(alert.display.isEmpty)
                XCTAssertNotNil(alert.hint)
            }
        }
    }

    func testModelSpecificTextNeverEnablesH2COrGenericRecoveryActions() throws {
        for (prefix, model) in [("20P","N6"), ("22E","N7"), ("26A","N9"), ("32X","N10"),
                                ("094","O1D"), ("093","O1S"), ("239","O1E")] {
            let dictionary = StudioHMSDictionary.forPrinter(serial: prefix + "TEST", model: model)
            XCTAssertTrue(dictionary.isLoaded, model)
            XCTAssertFalse(dictionary.actionsLoaded)
            XCTAssertEqual(dictionary.actions(forPrintError: 0x07FF_8012), [])
            XCTAssertEqual(dictionary.actions(forPrintError: 0x0300_800A), [])
            XCTAssertFalse(StudioHMSDictionary.forPrinter(serial: "31BTEST", model: model).isLoaded)
            XCTAssertFalse(StudioHMSDictionary.forPrinter(serial: prefix + "TEST", model: model,
                                                          product: "Bambu Lab H2C").isLoaded)
        }
        let x2d = StudioHMSDictionary.forPrinter(serial: "20PTEST", model: "N6-V2")
        let h3c = StudioHMSDictionary.forPrinter(serial: "32XTEST", model: "N10")
        let code = 0x07FE_8006
        XCTAssertTrue(try XCTUnwrap(x2d.text(forPrintError: code)).contains("left extruder"))
        XCTAssertNotEqual(x2d.text(forPrintError: code), h3c.text(forPrintError: code))
        XCTAssertTrue(try XCTUnwrap(StudioPrinterErrorPresentation(printError: code, dictionary: x2d)).actions.isEmpty)
    }

    func testOtherLanguageBlocksAreAFallback() {
        let info = #"""
        {"result":0,"ver":2,"data":{"device_error":{"ver":2,
         "de":[{"ecode":"03008044","intro":"Feuer"},{"ecode":"0300404B","intro":"Nur deutsch"},{"ecode":"03004011","intro":""}],
         "en":[{"ecode":"03008044","intro":"Fire"},{"ecode":"03004011","intro":"Calibration failed"},{"ecode":"0300401f"}]}}}
        """#
        let dictionary = StudioHMSDictionary(info: Data(info.utf8), actions: nil)
        XCTAssertEqual(dictionary.text(forPrintError: 0x0300_8044), "Fire")
        XCTAssertEqual(dictionary.text(forPrintError: 0x0300_404B), "Nur deutsch", "any block is scanned after the UI language")
        XCTAssertEqual(dictionary.text(forPrintError: 0x0300_4011), "Calibration failed")
        XCTAssertFalse(dictionary.isInternal(printError: 0x0300_4011), "the UI language decides when it lists the code")
        XCTAssertEqual(dictionary.lookup(printError: 0x0300_401F), .unknown, "an entry without intro does not count")
    }

    // MARK: Dialog buttons

    func testDialogButtonsForWorkedH2CErrors() {
        let dictionary = dictionary
        // W1 fire: one button, no close box.
        XCTAssertEqual(dictionary.actions(forPrintError: 0x0300_8044), [.turnOffFireAlarm])
        XCTAssertFalse(dictionary.allowsClose(forPrintError: 0x0300_8044))
        // W2 spaghetti: id 1 is not a Studio button; View Liveview is added.
        XCTAssertEqual(dictionary.actions(forPrintError: 0x0300_8003), [.resumeDefectsAcceptable, .stopPrinting, .viewLiveview])
        // W3 pile-up.
        XCTAssertEqual(dictionary.actions(forPrintError: 0x0300_800A), [.resumeProblemSolved, .checkAssistant, .viewLiveview])
        XCTAssertTrue(dictionary.allowsClose(forPrintError: 0x0300_800A))
        // W4 left extruder: did the filament come out?
        XCTAssertEqual(dictionary.actions(forPrintError: 0x07FE_8007), [.filamentExtruded, .retryFilamentExtruded])
        // W5 rack homing: no close box.
        XCTAssertEqual(dictionary.actions(forPrintError: 0x0700_8036), [.retryProblemSolved, .abort])
        XCTAssertFalse(dictionary.allowsClose(forPrintError: 0x0700_8036))
        // W6 hotend switch timeout and W7 AMS drying (a "default" row).
        XCTAssertEqual(dictionary.actions(forPrintError: 0x0502_4017), [.okRack])
        XCTAssertEqual(dictionary.actions(forPrintError: 0x0502_C010), [.stopDrying])
        // W8 / W9: the AMS retry codes always get [Retry] [Confirm], whatever the table says.
        XCTAssertEqual(dictionary.actions(forPrintError: 0x07FF_8012), [.confirmRetry, .confirmOK])
        XCTAssertEqual(dictionary.actions(forPrintError: 0x0701_8007), [.confirmRetry, .confirmOK])
        XCTAssertTrue(dictionary.allowsClose(forPrintError: 0x0701_8007))
        // Unknown code: no table buttons.
        XCTAssertEqual(dictionary.actions(forPrintError: 0x0300_FFFF), [])
        // Without a dictionary only the special cases remain.
        XCTAssertEqual(StudioHMSDictionary.unavailable.actions(forPrintError: 0x0300_800A), [.viewLiveview])
        XCTAssertEqual(StudioHMSDictionary.unavailable.actions(forPrintError: 0x07FF_8012), [.confirmRetry, .confirmOK])
        XCTAssertEqual(StudioHMSDictionary.retryConfirmCodes.count, 8)
    }

    func testActionRowsAccumulateForThisPrinterAndDefault() {
        let actions = #"""
        {"result":0,"ver":3,"data":[
         {"ecode":"0300800a","image":"a.png","actions":[4,6],"device":"31B"},
         {"ecode":"0300800A","image":"b.png","actions":[6,2,99],"device":"default"},
         {"ecode":"0300800A","image":"c.png","actions":[5],"device":"094"},
         {"ecode":"0300800A","image":"d.png","actions":[11],"device":"DEFAULT"}]}
        """#
        let dictionary = StudioHMSDictionary(info: Data(Self.sampleInfo.utf8), actions: Data(actions.utf8))
        XCTAssertEqual(dictionary.tableActions(forPrintError: 0x0300_800A), [4, 6, 6, 2, 99])
        XCTAssertEqual(dictionary.actions(forPrintError: 0x0300_800A),
                       [.resumeProblemSolved, .checkAssistant, .resumePrinting, .viewLiveview],
                       "unknown ids are skipped and duplicates keep their first place")
        XCTAssertEqual(dictionary.image(forPrintError: 0x0300_800A), "b.png", "the last matching row's image wins")
    }

    func testPhoneAlertAcknowledgmentChecksAnyEchoedJobAndError() {
        let binding = StudioPhoneAlertBinding(session: UUID(), task: "fixture", jobID: "1", error: 7, occurrence: UUID())
        let good: [String: Any] = ["command": "resume", "result": "SUCCESS", "job_id": 1, "err": "7", "errno": 0]
        XCTAssertTrue(StudioPhoneAlertResponse.resume.acknowledges(good, binding: binding))
        let changes: [(String, Any)] = [("command", "stop"), ("result", "pending"), ("job_id", "2"),
            ("job_id", true), ("err", 7.5), ("err", 8), ("errno", 1), ("err_code", false)]
        for (key, value) in changes {
            var reply = good; reply[key] = value
            XCTAssertFalse(StudioPhoneAlertResponse.resume.acknowledges(reply, binding: binding), key)
        }
    }

    func testPresentationHidesInternalCodesAndExplainsUnknownOnes() throws {
        let dictionary = dictionary
        XCTAssertNil(StudioPrinterErrorPresentation(printError: 0x0C00_8002, dictionary: dictionary), "W10: internal, no banner")
        XCTAssertNil(StudioPrinterErrorPresentation(printError: 0x0500_8030, dictionary: dictionary), "W11")
        XCTAssertNil(StudioPrinterErrorPresentation(printError: 0, dictionary: dictionary))
        XCTAssertNil(StudioPrinterErrorPresentation(printError: -1, dictionary: dictionary))
        XCTAssertNil(StudioPrinterErrorPresentation(printError: nil, dictionary: dictionary))

        let pileUp = try XCTUnwrap(StudioPrinterErrorPresentation(printError: 50364426, dictionary: dictionary))
        XCTAssertEqual(pileUp.display, "0300-800A")
        XCTAssertEqual(pileUp.level, .warning)
        XCTAssertNil(pileUp.hint)
        XCTAssertEqual(pileUp.buttons, [.resumeProblemSolved, .checkAssistant], "live view becomes a hint")
        XCTAssertTrue(pileUp.actions.contains(.viewLiveview))

        let unknown = try XCTUnwrap(StudioPrinterErrorPresentation(printError: 0x0300_FFFF, dictionary: dictionary))
        XCTAssertTrue(unknown.message.contains("Check its screen"))
        XCTAssertTrue(unknown.hint?.contains("Copy the code") == true)
        XCTAssertEqual(unknown.display, "0300-FFFF")
        XCTAssertEqual(unknown.buttons, [])
        XCTAssertTrue(unknown.allowsClose)

        let offline = try XCTUnwrap(StudioPrinterErrorPresentation(printError: 0x0300_8044, dictionary: .unavailable))
        XCTAssertTrue(offline.message.contains("warning"))
        XCTAssertTrue(offline.hint?.contains("no verified description") == true)

        let fire = try XCTUnwrap(StudioPrinterErrorPresentation(printError: 0x0300_8044, dictionary: dictionary))
        XCTAssertEqual(fire.buttons, [.turnOffFireAlarm])
        XCTAssertFalse(fire.allowsClose)
    }

    // MARK: Commands

    func testRecoveryCommandsMatchBambuStudioJSON() throws {
        let pileUp = StudioPrinterErrorContext(printError: 50364426, jobID: "123456", subtaskID: "0")
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.resumeProblemSolved.command(pileUp)),
                       #"{"print":{"command":"resume","err":"50364426","job_id":"123456","param":"reserve","sequence_id":"30001"}}"#)
        for action in [StudioPrinterErrorAction.resumePrinting, .resumeDefectsAcceptable, .filamentLoadedResume, .problemSolvedResume] {
            XCTAssertEqual(try wire("print", action.command(pileUp)), try wire("print", StudioPrinterErrorAction.resumeProblemSolved.command(pileUp)))
        }
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.stopPrinting.command(pileUp)),
                       #"{"print":{"command":"stop","err":"50364426","job_id":"123456","param":"reserve","sequence_id":"30001"}}"#)
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.ignoreAndResume.command(pileUp)),
                       #"{"print":{"command":"ignore","err":"50364426","job_id":"123456","param":"reserve","sequence_id":"30001"}}"#)
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.ignoreDontRemind.command(pileUp)),
                       try wire("print", StudioPrinterErrorAction.ignoreAndResume.command(pileUp)))
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.noReminderNextTime.command(.init(printError: 84066320))),
                       #"{"print":{"command":"idle_ignore","err":"84066320","sequence_id":"30001","type":0}}"#)

        let mapping = StudioPrinterErrorContext(printError: 134184978, subtaskID: "0")
        let clean = #"{"print":{"command":"clean_print_error","print_error":134184978,"sequence_id":"30001","subtask_id":"0"}}"#
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.confirmOK.command(mapping)), clean)
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.ok.command(mapping)), clean)
        XCTAssertEqual(try wire(StudioPrinterErrorCommand.closeNoticeEnvelope, StudioPrinterErrorCommand.closeNotice(printError: 134184978)),
                       #"{"system":{"action":"close","command":"uiop","err":"07FF8012","name":"print_error","sequence_id":"30001","source":1,"type":"dialog"}}"#)

        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.filamentExtruded.command(mapping)),
                       #"{"print":{"command":"ams_control","param":"done","sequence_id":"30001"}}"#)
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.confirmDone.command(mapping)),
                       #"{"print":{"command":"ams_control","param":"done","sequence_id":"30001"}}"#)
        for action in [StudioPrinterErrorAction.retryFilamentExtruded, .finishedContinue, .retryProblemSolved, .confirmRetry] {
            XCTAssertEqual(try wire("print", action.command(mapping)),
                           #"{"print":{"command":"ams_control","param":"resume","sequence_id":"30001"}}"#)
        }
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.abort.command(mapping)),
                       #"{"print":{"command":"ams_control","param":"abort","sequence_id":"30001"}}"#)
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.recheck.command(mapping)),
                       #"{"print":{"command":"refresh_nozzle","sequence_id":"30001"}}"#)
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.turnOffFireAlarm.command(mapping)),
                       #"{"print":{"command":"buzzer_ctrl","mode":0,"sequence_id":"30001"}}"#)
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.stopDrying.command(mapping)),
                       #"{"print":{"command":"auto_stop_ams_dry","sequence_id":"30001"}}"#)
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.disablePurification.command(mapping)),
                       #"{"print":{"command":"close_air_filt","sequence_id":"30001"}}"#)
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.confirmResume.command(.init(printError: 1, gcodeState: "PAUSE"))),
                       #"{"print":{"command":"resume","param":"","sequence_id":"30001"}}"#)
        XCTAssertEqual(try wire("print", StudioPrinterErrorAction.confirmResume.command(.init(printError: 1, gcodeState: "RUNNING"))),
                       #"{"print":{"command":"pause","param":"","sequence_id":"30001"}}"#)

        // Navigation and no-op buttons send nothing themselves.
        for action in [StudioPrinterErrorAction.checkAssistant, .viewLiveview, .okRack, .cancel, .confirmCancel, .loadFilament,
                       .proceed, .dontRemindMe, .removeCloseButton] {
            XCTAssertNil(action.command(mapping), action.identifier)
        }
    }

    func testEveryCommandIsAnAllowedRoute() throws {
        let context = StudioPrinterErrorContext(printError: 50364426, jobID: "1", subtaskID: "0", gcodeState: "PAUSE")
        var routes: Set<String> = ["system.uiop"]
        for action in StudioPrinterErrorAction.allCases {
            guard let fields = action.command(context), let name = fields["command"] as? String else { continue }
            routes.insert("print." + name)
        }
        routes.insert("print.pause")
        XCTAssertEqual(routes, StudioPrinterErrorCommand.routes)
        XCTAssertTrue(routes.isSubset(of: StudioMQTTCodec.appCommandRoutes))
        let notice = try wire("system", StudioPrinterErrorCommand.closeNotice(printError: 50364426))
        XCTAssertNoThrow(try StudioMQTTCodec.appPrinterCommand(serial: "31B00A000000001", json: Data(notice.utf8)))
    }

    func testFieldSourcesComeFromTheReport() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let report = #"""
        {"print":{"command":"push_status","msg":0,"gcode_state":"PAUSE","mc_percent":40,"print_error":50364426,
         "job_id":123456,"subtask_id":"0","project_id":"0","profile_id":"0","job_attr":0}}
        """#
        let snapshot = try XCTUnwrap(try reducer.consume(Data(report.utf8)))
        let context = StudioPrinterErrorContext(snapshot: snapshot, printError: 50364426)
        XCTAssertEqual(context.jobID, "123456", "a numeric job_id is sent as text")
        XCTAssertEqual(context.subtaskID, "0")
        XCTAssertEqual(context.gcodeState, "PAUSE")
        XCTAssertFalse(context.resumeBlocked)

        XCTAssertEqual(StudioPrinterErrorContext.jobID(["job_id": .string("job-7")]), "job-7")
        XCTAssertEqual(StudioPrinterErrorContext.jobID([:]), "", "never reported")
        XCTAssertEqual(StudioPrinterErrorContext.subtaskID(["subtask_id": .string("9"), "project_id": .string("1")]), "",
                       "subtask_id counts only with project_id and profile_id")
    }

    func testResumeGuardAndConfirmations() {
        let laser = StudioPrinterErrorContext(printError: 50364426, gcodeState: "PAUSE", resumeBlocked: true)
        for action in [StudioPrinterErrorAction.resumePrinting, .resumeProblemSolved, .ignoreAndResume, .noReminderNextTime,
                       .retryProblemSolved, .confirmRetry, .confirmResume] {
            XCTAssertTrue(action.isBlockedOnPrinter(laser), action.identifier)
        }
        for action in [StudioPrinterErrorAction.stopPrinting, .ok, .confirmOK, .filamentExtruded, .abort, .turnOffFireAlarm,
                       .stopDrying, .recheck] {
            XCTAssertFalse(action.isBlockedOnPrinter(laser), action.identifier)
        }
        XCTAssertFalse(StudioPrinterErrorAction.confirmResume.isBlockedOnPrinter(.init(printError: 1, gcodeState: "RUNNING", resumeBlocked: true)),
                       "pausing is never blocked")

        // The banner is the printer's question: its answers send on the tap.
        // Only Stop Printing and aborting a filament change ask first.
        for action in [StudioPrinterErrorAction.stopPrinting, .abort] {
            XCTAssertTrue(action.needsConfirmation, action.identifier)
        }
        for action in [StudioPrinterErrorAction.resumePrinting, .resumeDefectsAcceptable, .ignoreAndResume,
                       .noReminderNextTime, .filamentExtruded, .retryFilamentExtruded, .recheck, .disablePurification,
                       .confirmRetry, .confirmDone, .confirmResume, .stopDrying,
                       .ok, .confirmOK, .turnOffFireAlarm, .checkAssistant, .cancel, .okRack] {
            XCTAssertFalse(action.needsConfirmation, action.identifier)
        }
        XCTAssertEqual(StudioPrinterErrorAction.stopDrying.confirmation(laser),
                       .init(title: "Stop drying?", message: "The AMS stops heating.", confirm: "Stop Drying"))
        let stop = StudioPrinterErrorAction.stopPrinting.confirmation(laser)
        XCTAssertEqual(stop.title, "Stop the print? This can't be undone.")
        XCTAssertTrue(StudioPrinterErrorAction.stopPrinting.isDestructive)
        XCTAssertTrue(StudioPrinterErrorAction.abort.isDestructive)
        XCTAssertEqual(StudioPrinterErrorAction.turnOffFireAlarm.title, "Got it, Turn off the Fire Alarm.")
    }

    // MARK: Occurrences

    @MainActor
    func testClosedErrorStaysClosedOnlyForTheSameOccurrence() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let occurrences = StudioPrinterErrorOccurrences(now: { clock })
        let serial = "31B00A000000001"
        occurrences.observe(serial: serial, printError: 0x0300_800A)
        let first = occurrences.occurrence(serial: serial, code: 0x0300_800A)
        occurrences.close(first.id)
        clock += 5
        occurrences.observe(serial: serial, printError: 0x0300_800A)
        XCTAssertEqual(occurrences.occurrence(serial: serial, code: 0x0300_800A), first, "the same report keeps the occurrence")
        XCTAssertTrue(occurrences.isClosed(first.id), "a closed error stays closed, also after leaving the view")

        // A, B, A: the second A is new and shows in full.
        occurrences.observe(serial: serial, printError: 0x0502_C010)
        XCTAssertFalse(occurrences.isClosed(first.id), "an ended occurrence is forgotten")
        clock += 5
        occurrences.observe(serial: serial, printError: 0x0300_800A)
        let again = occurrences.occurrence(serial: serial, code: 0x0300_800A)
        XCTAssertNotEqual(again.id, first.id)
        XCTAssertFalse(occurrences.isClosed(again.id))
        XCTAssertEqual(again.firstSeen, clock)

        // A, 0, A as well.
        occurrences.close(again.id)
        occurrences.observe(serial: serial, printError: 0)
        clock += 5
        occurrences.observe(serial: serial, printError: 0x0300_800A)
        XCTAssertFalse(occurrences.isClosed(occurrences.occurrence(serial: serial, code: 0x0300_800A).id))

        // Each printer has its own occurrence.
        XCTAssertNotEqual(occurrences.occurrence(serial: "31B00A000000002", code: 0x0300_800A).id,
                          occurrences.occurrence(serial: serial, code: 0x0300_800A).id)
        occurrences.reopen("not-closed")
        XCTAssertTrue(occurrences.closed.isEmpty)
    }

    // MARK: Assistant

    func testOnlyTheExactMainboardNoticeIsHidden() {
        let hms = [
            StudioPrinterHMS(attr: 0x0500_0200, code: 0x0003_000A),
            StudioPrinterHMS(attr: 0x0500_0200, code: 0x0002_000A),
            StudioPrinterHMS(attr: 0x0500_0200, code: 0x0003_000B),
            StudioPrinterHMS(attr: 0x0500_0300, code: 0x0003_000A),
        ]
        let notices = StudioHMSNotice.notices(hms, dictionary: .unavailable)
        XCTAssertEqual(notices.shown.map(\.entry), Array(hms.dropFirst()))
        XCTAssertEqual(notices.hidden, 0)
    }

    func testAssistantListsNoticesInReportOrder() {
        let hms = [
            StudioPrinterHMS(attr: 0x1A00_2100, code: 0x0001_0002),
            StudioPrinterHMS(attr: 0x0500_0300, code: 0x0002_0012), // internal: hidden
            StudioPrinterHMS(attr: 0x0700_0100, code: 0x0005_0001), // not in the dictionary
            StudioPrinterHMS(attr: 0x1A00_2100, code: 0x0001_0002), // reported twice: shown twice
        ]
        let notices = StudioHMSNotice.notices(hms, dictionary: dictionary)
        XCTAssertEqual(notices.hidden, 1)
        XCTAssertEqual(notices.shown.map(\.id), [0, 2, 3])
        XCTAssertEqual(notices.shown.map(\.longCode), ["1A00210000010002", "0700010000000001", "1A00210000010002"])
        XCTAssertEqual(notices.shown[0].entry.severity, .fatal)
        XCTAssertTrue(notices.shown[0].text.hasPrefix("Power loss occurred"))
        XCTAssertEqual(notices.shown[1].text, "Polyform Slicer has no description for this notice yet. Check the printer's screen or Bambu's help page.")

        let offline = StudioHMSNotice.notices(hms, dictionary: .unavailable)
        XCTAssertEqual(offline.hidden, 0)
        XCTAssertTrue(offline.shown.first?.text.contains("Check the printer’s screen") == true)
    }

    // MARK: Test printer

    #if targetEnvironment(simulator)
    @MainActor
    func testTestPrinterAnswersErrorCommands() {
        let fixture = StudioFilamentUIFixture.shared
        fixture.attach { _ in }
        defer { fixture.detach() }
        func handle(_ envelope: String, _ fields: [String: Any]) -> Bool {
            var reply: [String: Any] = ["command": fields["command"] ?? "", "sequence_id": "30001", "result": "success"]
            return StudioFilamentUIFixture.printerErrorsFixture(fixture, envelope, fields["command"] as? String ?? "", fields, &reply)
        }

        StudioFilamentUIFixture.injectError(0x0300_800A)
        XCTAssertEqual(fixture.report["print_error"] as? Int, 0x0300_800A)
        XCTAssertEqual((fixture.report["hms"] as? [[String: Any]])?.count, 1)
        XCTAssertTrue(handle("print", StudioPrinterErrorCommand.cleanPrintError(printError: 0x0300_800A, subtaskID: "")))
        XCTAssertEqual(fixture.report["print_error"] as? Int, 0)
        XCTAssertEqual((fixture.report["hms"] as? [[String: Any]])?.count, 0)

        StudioFilamentUIFixture.injectError(0x0300_8044)
        XCTAssertTrue(handle("print", StudioPrinterErrorCommand.silenceAlarm()))
        XCTAssertEqual(fixture.report["print_error"] as? Int, 0x0300_8044, "silencing the alarm leaves the error")
        XCTAssertTrue(handle("system", StudioPrinterErrorCommand.closeNotice(printError: 0x0300_8044)))
        XCTAssertEqual(fixture.report["print_error"] as? Int, 0x0300_8044)

        StudioFilamentUIFixture.injectError(0x0300_8003)
        XCTAssertTrue(handle("print", StudioPrinterErrorCommand.hmsStop(printError: 0x0300_8003, jobID: "")))
        XCTAssertEqual(fixture.report["print_error"] as? Int, 0)
        XCTAssertEqual(fixture.report["gcode_state"] as? String, "FAILED")

        StudioFilamentUIFixture.injectError(0x0300_800A)
        XCTAssertTrue(handle("print", StudioPrinterErrorCommand.hmsResume(printError: 0x0300_800A, jobID: "")))
        XCTAssertEqual(fixture.report["print_error"] as? Int, 0)

        // Left to the filament and print-control fixtures.
        XCTAssertFalse(handle("print", StudioPrinterErrorCommand.amsControl("resume")))
        XCTAssertFalse(handle("print", StudioPrinterErrorCommand.stopDrying()))
        XCTAssertFalse(handle("print", StudioPrinterErrorCommand.taskResume()))
        XCTAssertFalse(handle("print", StudioPrinterErrorCommand.taskPause()))

        StudioFilamentUIFixture.injectError(0)
        XCTAssertEqual(fixture.report["print_error"] as? Int, 0)
    }
    #endif
}
