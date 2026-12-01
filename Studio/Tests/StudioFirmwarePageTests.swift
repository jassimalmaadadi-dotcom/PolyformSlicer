import XCTest
@testable import Studio

/// Firmware Update page (spec 11): upgrade_state decoding, module grouping with
/// Bambu Studio's names and version texts, and the read-only command surface.
/// No printer, no network.
final class StudioFirmwarePageTests: XCTestCase {
    private func tree(_ json: String) throws -> [String: PrinterJSON] {
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return object.mapValues(PrinterJSON.init)
    }

    private func upgrade(_ fields: String) throws -> StudioFirmwareUpgradeState {
        StudioFirmwareUpgradeState(report: try tree(#"{"upgrade_state":{\#(fields)}}"#))
    }

    private func modules(_ list: [(name: String, version: String?, product: String?)]) -> [String: StudioPrinterFirmwareModule] {
        Dictionary(uniqueKeysWithValues: list.map { ($0.name, StudioPrinterFirmwareModule(firmware: $0.version, productName: $0.product)) })
    }

    // MARK: Command surface

    func testOnlyTheReadOnlyVersionQueryIsRouted() throws {
        XCTAssertEqual(StudioFirmwareCommand.routes, ["info.get_version"])
        XCTAssertEqual(StudioFirmwareCommand.envelope, "info")
        XCTAssertEqual(StudioFirmwareCommand.getVersion() as NSDictionary, ["command": "get_version"] as NSDictionary)
        let forbidden = ["upgrade_confirm", "consistency_confirm", "start", "wtm_upgrade",
                         "holder_nozzle_refresh", "mc_for_ams_firmware_upgrade"]
        // (The Hotends page sends holder_nozzle_refresh, a rack read; this page never does.)
        for command in forbidden {
            for envelope in StudioMQTTCodec.appEnvelopes {
                XCTAssertFalse(StudioFirmwareCommand.routes.contains(envelope + "." + command), envelope + "." + command)
            }
        }
        XCTAssertTrue(StudioFirmwareCommand.routes.isDisjoint(with: StudioFirmwareCommand.neverSent))
        // The owner does not allow the app to change printer firmware: no
        // feature may publish in the upgrade envelope.
        XCTAssertFalse(StudioMQTTCodec.appCommandRoutes.contains { $0.hasPrefix("upgrade.") })
        XCTAssertTrue(StudioMQTTCodec.appCommandRoutes.contains("info.get_version"))
    }

    func testCodecFramesTheVersionQueryAndRejectsFirmwareCommands() throws {
        let query = Data(#"{"info":{"command":"get_version","sequence_id":"30001"}}"#.utf8)
        let packet = try StudioMQTTCodec.appPrinterCommand(serial: "01P00A000000001", json: query)
        XCTAssertNotNil(packet.range(of: query))
        for json in [#"{"upgrade":{"command":"upgrade_confirm","sequence_id":"30002","src_id":1}}"#,
                     #"{"upgrade":{"command":"consistency_confirm","sequence_id":"30003","src_id":1}}"#,
                     #"{"upgrade":{"command":"start","sequence_id":"30004","src_id":1}}"#,
                     #"{"upgrade":{"command":"wtm_upgrade","module":"wtm_all","sequence_id":"30005","src_id":1}}"#,
                     #"{"upgrade":{"command":"mc_for_ams_firmware_upgrade","id":1,"sequence_id":"30006","src_id":1}}"#] {
            XCTAssertThrowsError(try StudioMQTTCodec.appPrinterCommand(serial: "01P00A000000001", json: Data(json.utf8)), json)
        }
    }

    // MARK: upgrade_state

    func testUpgradeStateFields() throws {
        let state = StudioFirmwareUpgradeState(report: try tree(#"""
        {"command":"push_status","cfg":"60003","fun":"0","aux":"0","stat":"0",
         "upgrade_state":{"status":"FLASHING","progress":"45","message":"1.2 MB/s","module":"ams/0","err_code":0,
          "new_version_state":1,"consistency_request":true,"force_upgrade":false,"ota_new_version_number":"",
          "dis_state":2,"ams_new_version_number":"09.09.09.09",
          "new_ver_list":[{"name":"ota","cur_ver":"01.02.00.00","new_ver":"01.03.00.00"},
                          {"name":"n3f/0","cur_ver":"04.00.00.00","new_ver":"04.00.00.00"}]}}
        """#))
        XCTAssertTrue(state.isReported)
        XCTAssertEqual(state.status, "FLASHING")
        XCTAssertEqual(state.progress, 45)
        XCTAssertEqual(state.message, "1.2 MB/s")
        XCTAssertEqual(state.module, "ams/0")
        XCTAssertEqual(state.errorCode, 0)
        XCTAssertEqual(state.newVersionState, 1)
        XCTAssertTrue(state.consistencyRequest)
        XCTAssertFalse(state.forceUpgrade, "cfg 0x60003 has bit 2 clear")
        XCTAssertEqual(state.otaNewVersion, "01.03.00.00", "empty ota_new_version_number falls back to new_ver_list[ota]")
        XCTAssertEqual(state.newVersions["ota"],
                       StudioFirmwareUpgradeState.NewVersion(name: "ota", current: "01.02.00.00", target: "01.03.00.00"))
        XCTAssertEqual(state.newVersions["ota"]?.isNewer, true)
        XCTAssertEqual(state.newVersions["n3f/0"]?.isNewer, false)
        XCTAssertEqual(state.display, .inProgress)
        XCTAssertTrue(state.isUpdating)
        XCTAssertEqual(state.progressTitle, "Updating")
        XCTAssertNil(state.legacyAMSNewVersion, "ams_new_version_number is not read under the new protocol")

        let legacy = StudioFirmwareUpgradeState(report: try tree(#"{"upgrade_state":{"ams_new_version_number":"09.09.09.09"}}"#))
        XCTAssertEqual(legacy.legacyAMSNewVersion, "09.09.09.09")

        let absent = StudioFirmwareUpgradeState(report: try tree(#"{"command":"push_status"}"#))
        XCTAssertFalse(absent.isReported)
        XCTAssertEqual(absent.display, .notReported)
        XCTAssertNil(absent.progressTitle)
    }

    func testForceUpgradeComesFromCfgBit2WheneverCfgIsReported() throws {
        func force(_ json: String) throws -> Bool { StudioFirmwareUpgradeState(report: try tree(json)).forceUpgrade }
        XCTAssertTrue(try force(#"{"cfg":"4","upgrade_state":{"force_upgrade":false}}"#))
        XCTAssertFalse(try force(#"{"cfg":"60003","upgrade_state":{"force_upgrade":true}}"#), "cfg overrides force_upgrade")
        XCTAssertTrue(try force(#"{"upgrade_state":{"force_upgrade":true}}"#))
        XCTAssertTrue(try force(#"{"cfg":"","upgrade_state":{"force_upgrade":true}}"#), "an empty cfg is ignored")
        XCTAssertTrue(try force(#"{"cfg":"6000000000000000004"}"#), "no 16-digit limit (Bambu's stoull would drop it)")
        XCTAssertTrue(try force(#"{"cfg":"C"}"#))
        XCTAssertFalse(try force(#"{"cfg":"3"}"#))
    }

    func testProgressIsParsedLikeStoi() {
        XCTAssertEqual(StudioFirmwareUpgradeState.percent(PrinterJSON("45")), 45)
        XCTAssertEqual(StudioFirmwareUpgradeState.percent(PrinterJSON(" 7%")), 7)
        XCTAssertEqual(StudioFirmwareUpgradeState.percent(PrinterJSON("abc")), 0)
        XCTAssertEqual(StudioFirmwareUpgradeState.percent(PrinterJSON("")), 0)
        XCTAssertEqual(StudioFirmwareUpgradeState.percent(PrinterJSON("99999999999999999999")), 0)
        XCTAssertEqual(StudioFirmwareUpgradeState.percent(PrinterJSON(NSNumber(value: 60))), 60)
        XCTAssertEqual(StudioFirmwareUpgradeState.percent(nil), 0)
        var state = StudioFirmwareUpgradeState()
        state.progress = 150
        XCTAssertEqual(state.displayPercent, 100)
        state.progress = -3
        XCTAssertEqual(state.displayPercent, 0)
    }

    func testDisplayStateAndBambuProgressTexts() throws {
        let refreshing = try upgrade(#""dis_state":2,"status":"HOTEND_INFO_REFRESHING","progress":"10""#)
        XCTAssertEqual(refreshing.progressTitle, "Refreshing hotend information…")
        XCTAssertEqual(try upgrade(#""dis_state":2,"status":"VERSIONG_CHECKING""#).progressTitle, "Checking version…")
        XCTAssertEqual(try upgrade(#""dis_state":2,"status":"DOWNLOADING""#).progressTitle, "Updating")

        let failed = try upgrade(#""dis_state":3,"status":"UPGRADE_FAIL","err_code":-1"#)
        XCTAssertEqual(failed.display, .finished)
        XCTAssertTrue(failed.isFailed)
        XCTAssertEqual(failed.progressTitle, "Updating failed")
        XCTAssertEqual(failed.failureDetail, "Downloading failed.")
        let flash = try upgrade(#""dis_state":3,"status":"FLASH_FAIL","err_code":-2"#)
        XCTAssertEqual(flash.progressTitle, "Updating failed", "every *_FAIL status is a failure")
        XCTAssertEqual(flash.failureDetail, "Verification failed.")
        XCTAssertEqual(try upgrade(#""dis_state":3,"status":"UPGRADE_FAIL","err_code":-4"#).failureDetail, "Update failed.")
        let success = try upgrade(#""dis_state":3,"status":"UPGRADE_SUCCESS","progress":"100""#)
        XCTAssertEqual(success.progressTitle, "Updating successful")
        XCTAssertFalse(success.isFailed)
        XCTAssertNil(success.failureDetail)

        XCTAssertEqual(try upgrade(#""dis_state":1"#).display, .available)
        XCTAssertNil(try upgrade(#""dis_state":1"#).progressTitle)
        XCTAssertEqual(try upgrade(#""dis_state":0"#).display, .unavailable)
        XCTAssertEqual(try upgrade(#""dis_state":-1"#).display, .notReported)
        XCTAssertEqual(try upgrade(#""dis_state":7"#).display, .notReported)

        // Firmware without dis_state: derived from status (DevUpgrade.cpp).
        for status in ["DOWNLOADING", "FLASHING", "UPGRADE_REQUEST", "PRE_FLASH_START", "PRE_FLASH_SUCCESS"] {
            XCTAssertEqual(try upgrade(#""status":"\#(status)""#).display, .inProgress, status)
        }
        for status in ["UPGRADE_SUCCESS", "DOWNLOAD_FAIL", "FLASH_FAIL", "PRE_FLASH_FAIL", "UPGRADE_FAIL"] {
            XCTAssertEqual(try upgrade(#""status":"\#(status)""#).display, .finished, status)
        }
        XCTAssertEqual(try upgrade(#""status":"IDLE","new_version_state":1"#).display, .available)
        XCTAssertEqual(try upgrade(#""status":"IDLE","new_version_state":2"#).display, .unavailable)
        XCTAssertEqual(try upgrade(#""status":"DOWNLOADING","dis_state":"x""#).display, .inProgress,
                       "a non-integer dis_state is read like firmware without it")
    }

    func testNewVersionListEntries() throws {
        let state = try upgrade(#""new_ver_list":[{"cur_ver":"1","new_ver":"2"},{"name":"wtm","cur_ver":"1","new_ver":""},{"name":"wtm/16","cur_ver":"1","new_ver":"2"}]"#)
        XCTAssertEqual(Set(state.newVersions.keys), ["wtm", "wtm/16"], "entries without a name are skipped")
        XCTAssertEqual(state.newVersions["wtm"]?.isNewer, false, "an empty new_ver is not a new version")
        XCTAssertEqual(state.newVersions["wtm/16"]?.isNewer, true)
        XCTAssertTrue(try upgrade(#""status":"IDLE""#).newVersions.isEmpty)
    }

    // MARK: Modules

    func testModuleGroupingAndBambuNames() {
        let inventory = StudioFirmwareInventory(modules: modules([
            ("ota", "01.02.00.00", "Bambu Lab H2C"),
            ("n3f/0", "04.00.00.00", nil), ("n3s/128", "04.00.00.00", nil), ("n3s/129", "04.00.00.00", nil),
            ("ams/1", "00.00.06.40", nil), ("ams/0", "00.00.06.40", nil), ("n3f/2", "04.00.00.00", "AMS 2 Pro"),
            ("ams_f1/0", "00.00.07.00", nil),
            ("wtm", "00.00.06.12", nil), ("wtm/21", "00.00.06.12", nil), ("wtm/16", "00.00.06.12", nil), ("wtm/30", "1", nil),
            ("fts", "01.00.00.01", "Filament Track Switch"), ("pump", "01.00.00.00", "Air Pump"),
            ("hub", "01.00.00.02", "Filament Buffer"),
            ("mc", "00.00.41.08", nil), ("ext", "00.00.01.00", nil), ("xm", nil, nil), ("n3f/x", "1", nil),
        ]), upgrade: StudioFirmwareUpgradeState())

        XCTAssertEqual(inventory.printer?.id, "ota")
        XCTAssertEqual(inventory.printer?.name, "Bambu Lab H2C")
        XCTAssertEqual(inventory.ams.map(\.id), ["ams/0", "ams_f1/0", "n3f/0", "ams/1", "n3f/2", "n3s/128", "n3s/129"],
                       "ascending AMS ID, keyed by full name so ams/0 and n3f/0 both stay")
        XCTAssertEqual(inventory.ams.map(\.name), ["AMS-1", "AMS Lite", "AMS 2 PRO-1", "AMS-2", "AMS 2 Pro", "AMS HT-1", "AMS HT-2"])
        XCTAssertEqual(inventory.accessories.map(\.name), ["Filament Buffer", "Air Pump", "Filament Track Switch"],
                       "Bambu's card order")
        XCTAssertEqual(inventory.hotends.map(\.name), ["Right hotend", "Rack slot 1", "Rack slot 6", "wtm/30"])
        XCTAssertEqual(inventory.other.map(\.id), ["ext", "mc", "n3f/x", "xm"])
        XCTAssertEqual(inventory.other.map(\.name), ["Extension Board", "mc", "n3f/x", "xm"])
        XCTAssertEqual(inventory.other.first { $0.id == "xm" }?.version.bambuText, "-")
        XCTAssertEqual(inventory.rows.count, 19, "every reported module is listed")
        XCTAssertFalse(inventory.hasNewVersion)
    }

    func testClassificationFollowsBambuOrder() {
        XCTAssertEqual(StudioFirmwareInventory.group(name: "ota", productName: nil), .printer)
        XCTAssertEqual(StudioFirmwareInventory.group(name: "n3s/128", productName: "AMS HT"), .ams)
        XCTAssertEqual(StudioFirmwareInventory.group(name: "wtm", productName: "Laser 10W"), .accessory, "Laser is tested before wtm")
        XCTAssertEqual(StudioFirmwareInventory.group(name: "wtm", productName: "Exhaust Fan"), .hotend, "wtm is tested before Exhaust Fan")
        XCTAssertEqual(StudioFirmwareInventory.group(name: "laser", productName: "laser"), .other, "product names match case-sensitively")
        XCTAssertEqual(StudioFirmwareInventory.group(name: "ams", productName: nil), .other)
        XCTAssertEqual(StudioFirmwareInventory.group(name: "ams/-1", productName: nil), .other)
    }

    func testDuplicateAMSProductNamesGetTheirNumber() {
        let inventory = StudioFirmwareInventory(modules: modules([
            ("n3f/0", "04.00.00.00", "AMS 2 Pro"), ("n3f/1", "04.00.00.00", "AMS 2 Pro"), ("n3s/128", "04.00.00.00", "AMS HT"),
        ]), upgrade: StudioFirmwareUpgradeState())
        XCTAssertEqual(inventory.ams.map(\.name), ["AMS 2 Pro-1", "AMS 2 Pro-2", "AMS HT"])
    }

    func testPrinterVersionText() {
        typealias Module = StudioFirmwareReportedModule
        let ota = Module(firmware: "01.02.00.00", productName: "Bambu Lab H2C")
        var state = StudioFirmwareUpgradeState()
        XCTAssertEqual(StudioFirmwareInventory.printerVersion(ota, upgrade: state).bambuText, "01.02.00.00",
                       "no positive report: the version alone, never \"(Latest version)\"")

        // Old protocol: new_version_state + ota_new_version_number.
        state.newVersionState = 1
        state.otaNewVersion = "01.03.00.00"
        let old = StudioFirmwareInventory.printerVersion(ota, upgrade: state)
        XCTAssertEqual(old.bambuText, "01.02.00.00->01.03.00.00")
        XCTAssertTrue(old.hasNewVersion)
        XCTAssertEqual(old.target, "01.03.00.00")
        state.otaNewVersion = ""
        state.newVersionState = 2
        XCTAssertEqual(StudioFirmwareInventory.printerVersion(ota, upgrade: state).bambuText, "01.02.00.00(Latest version)",
                       "new_version_state 2 says there is no new version")
        state.newVersionState = nil

        // The module's own sw_new_ver (get_version reply).
        XCTAssertEqual(StudioFirmwareInventory.printerVersion(Module(firmware: "01.02.00.00", productName: nil, newVersion: "01.05.00.00"),
                                                              upgrade: state).bambuText, "01.02.00.00->01.05.00.00")
        XCTAssertEqual(StudioFirmwareInventory.printerVersion(Module(firmware: "01.02.00.00", productName: nil, newVersion: "01.02.00.00"),
                                                              upgrade: state).bambuText, "01.02.00.00(Latest version)")

        // New protocol: new_ver_list["ota"].
        state.newVersions = ["ota": .init(name: "ota", current: "01.02.00.00", target: "01.04.00.00")]
        XCTAssertEqual(StudioFirmwareInventory.printerVersion(ota, upgrade: state).bambuText, "01.02.00.00->01.04.00.00")
        state.newVersions = ["ota": .init(name: "ota", current: "01.02.00.00", target: "01.02.00.00")]
        XCTAssertEqual(StudioFirmwareInventory.printerVersion(ota, upgrade: state).bambuText, "01.02.00.00(Latest version)")
        state.newVersions = ["n3f/0": .init(name: "n3f/0", current: "1", target: "2")]
        XCTAssertEqual(StudioFirmwareInventory.printerVersion(ota, upgrade: state).bambuText, "01.02.00.00")

        XCTAssertEqual(StudioFirmwareInventory.printerVersion(nil, upgrade: state).bambuText, "-")
        state.display = .inProgress
        XCTAssertEqual(StudioFirmwareInventory.printerVersion(ota, upgrade: state).bambuText, "-", "hidden while updating")
    }

    func testAMSVersionText() {
        typealias Module = StudioFirmwareReportedModule
        let unit = Module(firmware: "04.00.00.00", productName: nil)
        var state = StudioFirmwareUpgradeState()
        // Old protocol: plain version, or ams_new_version_number.
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3f/0", module: unit, upgrade: state).bambuText, "04.00.00.00")
        state.newVersionState = 1
        state.legacyAMSNewVersion = "04.01.00.00"
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3f/0", module: unit, upgrade: state).bambuText, "04.00.00.00->04.01.00.00")
        state.legacyAMSNewVersion = "04.00.00.00"
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3f/0", module: unit, upgrade: state).bambuText, "04.00.00.00")

        // The module's own sw_new_ver comes first (Bambu checks it before new_ver_list).
        let offered = Module(firmware: "04.00.00.00", productName: nil, newVersion: "04.00.03.00")
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3f/0", module: offered, upgrade: state).bambuText, "04.00.00.00->04.00.03.00")
        let same = Module(firmware: "04.00.00.00", productName: nil, newVersion: "04.00.00.00")
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3f/0", module: same, upgrade: state).bambuText, "04.00.00.00(Latest version)")

        // New protocol: the exact module name first.
        state.newVersions = ["n3f/0": .init(name: "n3f/0", current: "04.00.00.00", target: "04.00.01.00")]
        let exact = StudioFirmwareInventory.amsVersion("n3f/0", module: unit, upgrade: state)
        XCTAssertEqual(exact.bambuText, "04.00.00.00->04.00.01.00")
        XCTAssertTrue(exact.hasNewVersion)
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3s/128", module: unit, upgrade: state).bambuText, "04.00.00.00",
                       "no entry for this unit: the version alone")

        // Bambu's own key: "ams/<ams_id>" (128 subtracted for AMS HT).
        state.newVersions = ["ams/0": .init(name: "ams/0", current: "04.00.00.00", target: "04.00.02.00")]
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3s/128", module: unit, upgrade: state).bambuText, "04.00.00.00->04.00.02.00")
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3f/1", module: unit, upgrade: state).bambuText, "04.00.00.00")
        let other = Module(firmware: "05.00.00.00", productName: nil)
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3f/0", module: other, upgrade: state).bambuText, "05.00.00.00",
                       "the fallback entry belongs to a unit on a different version")
        state.newVersions = ["ams/0": .init(name: "ams/0", current: "04.00.00.00", target: "04.00.00.00")]
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("ams/0", module: unit, upgrade: state).bambuText, "04.00.00.00(Latest version)",
                       "an entry with the same version positively says latest")

        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3f/0", module: Module(firmware: nil, productName: nil), upgrade: state).bambuText, "-")
        state.display = .inProgress
        XCTAssertEqual(StudioFirmwareInventory.amsVersion("n3f/0", module: unit, upgrade: state).bambuText, "-")
    }

    func testAccessoryHotendAndOtherVersionText() {
        typealias Module = StudioFirmwareReportedModule
        var state = StudioFirmwareUpgradeState()
        state.newVersions = ["wtm/16": .init(name: "wtm/16", current: "00.00.06.12", target: "00.00.07.00"),
                             "mc": .init(name: "mc", current: "00.00.41.08", target: "00.00.41.08")]
        let inventory = StudioFirmwareInventory(reported: [
            "wtm/16": Module(firmware: "00.00.06.12", productName: nil), "wtm": Module(firmware: "00.00.06.12", productName: nil),
            "wtm/17": Module(firmware: "00.00.06.12", productName: nil, newVersion: "00.00.06.20"),
            "fts": Module(firmware: "01.00.00.01", productName: "Filament Track Switch"),
            "pump": Module(firmware: "01.00.00.00", productName: "Air Pump", newVersion: "01.00.00.00"),
            "mc": Module(firmware: "00.00.41.08", productName: nil), "th": Module(firmware: "00.00.12.03", productName: nil),
        ], upgrade: state)
        XCTAssertEqual(inventory.hotends.map(\.version.bambuText), ["00.00.06.12", "00.00.06.12->00.00.07.00", "00.00.06.12->00.00.06.20"])
        XCTAssertEqual(inventory.accessories.map(\.version.bambuText), ["01.00.00.00(Latest version)", "01.00.00.01"],
                       "Latest version only when sw_new_ver equals the version")
        XCTAssertEqual(inventory.other.map(\.version.bambuText), ["00.00.41.08(Latest version)", "00.00.12.03"])
        XCTAssertTrue(inventory.hasNewVersion)
    }

    // MARK: Version queries

    func testReplyModulesAreParsedWithoutSerials() throws {
        let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(#"""
        {"command":"get_version","sequence_id":"30001","result":"success","module":[
          {"name":"ota","product_name":"Bambu Lab H2C","sw_ver":"01.02.00.00","sw_new_ver":"01.03.00.00","sn":"SERIAL-OTA","hw_ver":"OTA","flag":3},
          {"name":"n3f/0","sw_ver":"04.00.00.00","sw_new_ver":"04.00.09.00","visible":true,"new_ver":"04.00.01.00","sn":"SERIAL-AMS"},
          {"name":"n3f/0","sw_ver":"09.09.09.09"},
          {"sw_ver":"1.0"},
          {"name":"wtm","sw_ver":"00.00.06.12","sw_new_ver":""},
          {"name":"mc","sw_ver":"","new_ver":"00.00.50.00"}]}
        """#.utf8)) as? [String: Any])
        let modules = try XCTUnwrap(StudioFirmwareReportedModule.parse(reply: reply))
        XCTAssertEqual(Set(modules.keys), ["ota", "n3f/0", "wtm", "mc"])
        XCTAssertEqual(modules["ota"], StudioFirmwareReportedModule(firmware: "01.02.00.00", productName: "Bambu Lab H2C", newVersion: "01.03.00.00"))
        XCTAssertEqual(modules["n3f/0"]?.firmware, "04.00.00.00", "the first entry for a name wins")
        XCTAssertEqual(modules["n3f/0"]?.newVersion, "04.00.01.00", "new_ver with visible overrides sw_new_ver")
        XCTAssertNil(modules["wtm"]?.newVersion)
        XCTAssertNil(modules["mc"]?.firmware)
        XCTAssertNil(modules["mc"]?.newVersion, "new_ver without visible is not read")
        XCTAssertFalse(String(describing: modules).contains("SERIAL"), "serials are never kept")
        XCTAssertNil(StudioFirmwareReportedModule.parse(reply: ["command": "get_version", "result": "success"]))
    }

    @MainActor
    func testReplyIsShownUntilTheSnapshotsVersionTableChanges() throws {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.02.00.00"}]}}"#.utf8))
        let snapshot = try XCTUnwrap(try reducer.consume(Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#.utf8)))
        let store = StudioFirmwareVersionStore()
        XCTAssertEqual(store.modules(printer: "P1", snapshot: snapshot)["ota"]?.firmware, "01.02.00.00")

        store.noteQuerySent(printer: "P1", shown: store.modules(printer: "P1", snapshot: snapshot))
        XCTAssertEqual(store.status("P1"), .asking)
        let reply: [String: Any] = ["command": "get_version", "module": [["name": "ota", "sw_ver": "01.03.00.00", "sw_new_ver": "01.03.00.00"]]]
        store.complete(printer: "P1", result: .success(reply), sentVersions: ["ota": "01.02.00.00"],
                       snapshotBaseline: snapshot.firmwareModuleMetadata, automatic: false)
        XCTAssertEqual(store.status("P1"), .updated)
        XCTAssertEqual(store.modules(printer: "P1", snapshot: snapshot)["ota"]?.firmware, "01.03.00.00")
        XCTAssertEqual(store.modules(printer: "P2", snapshot: snapshot)["ota"]?.firmware, "01.02.00.00", "per printer")

        // A newer version table in the snapshot (e.g. after a reconnect) wins.
        _ = try reducer.consume(Data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.04.00.00"}]}}"#.utf8))
        let newer = try XCTUnwrap(try reducer.consume(Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#.utf8)))
        XCTAssertEqual(store.modules(printer: "P1", snapshot: newer)["ota"]?.firmware, "01.04.00.00")
    }

    @MainActor
    func testRefreshStatusFollowsTheReply() {
        let store = StudioFirmwareVersionStore()
        let sent = ["ota": "01.02.00.00", "n3f/0": "04.00.00.00"]
        let same: [String: Any] = ["module": [["name": "ota", "sw_ver": "01.02.00.00"], ["name": "n3f/0", "sw_ver": "04.00.00.00"]]]
        store.complete(printer: "P", result: .success(same), sentVersions: sent, snapshotBaseline: [:], automatic: false)
        XCTAssertEqual(store.status("P"), .unchanged)
        XCTAssertEqual(store.status("P").text, "No change. The printer reported the same versions.")
        store.complete(printer: "P", result: .success(same), sentVersions: sent, snapshotBaseline: [:], automatic: true)
        XCTAssertEqual(store.status("P"), .idle, "an automatic query that changed nothing stays quiet")

        let added: [String: Any] = ["module": [["name": "ota", "sw_ver": "01.02.00.00"], ["name": "n3f/0", "sw_ver": "04.00.00.00"],
                                               ["name": "wtm", "sw_ver": "00.00.06.12"]]]
        store.complete(printer: "P", result: .success(added), sentVersions: sent, snapshotBaseline: [:], automatic: true)
        XCTAssertEqual(store.status("P"), .updated)
        XCTAssertEqual(store.status("P").text, "Versions updated.")

        store.complete(printer: "P", result: .failure(StudioFilamentCommandError.unconfirmed), sentVersions: sent,
                       snapshotBaseline: [:], automatic: false)
        XCTAssertEqual(store.status("P"), .noAnswer)
        XCTAssertEqual(store.status("P").text, "The printer hasn't answered yet.")

        store.complete(printer: "P", result: .success(["result": "success"]), sentVersions: sent, snapshotBaseline: [:], automatic: false)
        XCTAssertEqual(store.status("P"), .failed("The printer didn't send its version list."))
        store.complete(printer: "P", result: .failure(StudioFilamentCommandError.refused("The printer refused the command.")),
                       sentVersions: sent, snapshotBaseline: [:], automatic: false)
        XCTAssertEqual(store.status("P"), .failed("The printer refused the command."))
        store.complete(printer: "P", result: .failure(StudioFilamentCommandError.busy), sentVersions: sent,
                       snapshotBaseline: [:], automatic: true)
        XCTAssertEqual(store.status("P"), .idle)
        XCTAssertTrue(store.wantsQuery("P"), "a query blocked by another command is asked again")
        XCTAssertEqual(StudioFirmwareVersionStore.Status.idle.text, nil)
    }

    @MainActor
    func testLateAnswerThatChangesVersionsCountsAsUpdated() {
        let store = StudioFirmwareVersionStore()
        let before = ["ota": StudioFirmwareReportedModule(firmware: "01.02.00.00", productName: nil)]
        store.noteQuerySent(printer: "P", shown: before)
        store.complete(printer: "P", result: .failure(StudioFilamentCommandError.unconfirmed),
                       sentVersions: ["ota": "01.02.00.00"], snapshotBaseline: [:], automatic: false)
        store.observe(printer: "P", onlineVersion: nil, display: .unavailable, shown: before)
        XCTAssertEqual(store.status("P"), .noAnswer)
        store.observe(printer: "P", onlineVersion: nil, display: .unavailable,
                      shown: ["ota": StudioFirmwareReportedModule(firmware: "01.03.00.00", productName: nil)])
        XCTAssertEqual(store.status("P"), .updated)
    }

    @MainActor
    func testAutomaticQueryTriggers() {
        let store = StudioFirmwareVersionStore()
        let now = Date(timeIntervalSince1970: 1_000_000)
        // Opening the page: once per 30 s per printer.
        store.pageAppeared(printer: "P", now: now)
        XCTAssertTrue(store.wantsQuery("P"))
        store.noteQuerySent(printer: "P", shown: [:], at: now)
        XCTAssertFalse(store.wantsQuery("P"))
        store.pageAppeared(printer: "P", now: now.addingTimeInterval(29))
        XCTAssertFalse(store.wantsQuery("P"))
        store.pageAppeared(printer: "P", now: now.addingTimeInterval(31))
        XCTAssertTrue(store.wantsQuery("P"))
        store.noteQuerySent(printer: "P", shown: [:], at: now.addingTimeInterval(31))

        // online.version: the first value is recorded, a change asks again.
        store.observe(printer: "P", onlineVersion: 4, display: .unavailable, shown: [:])
        XCTAssertFalse(store.wantsQuery("P"))
        store.observe(printer: "P", onlineVersion: 4, display: .unavailable, shown: [:])
        XCTAssertFalse(store.wantsQuery("P"))
        store.observe(printer: "P", onlineVersion: 5, display: .unavailable, shown: [:])
        XCTAssertTrue(store.wantsQuery("P"))
        store.noteQuerySent(printer: "P", shown: [:])

        // An update reaching "finished" asks again (DevUpgrade.cpp).
        store.observe(printer: "P", onlineVersion: 5, display: .inProgress, shown: [:])
        XCTAssertFalse(store.wantsQuery("P"))
        store.observe(printer: "P", onlineVersion: 5, display: .finished, shown: [:])
        XCTAssertTrue(store.wantsQuery("P"))
        store.noteQuerySent(printer: "P", shown: [:])
        store.observe(printer: "P", onlineVersion: 5, display: .finished, shown: [:])
        XCTAssertFalse(store.wantsQuery("P"))

        // A first look at an already finished update doesn't.
        store.observe(printer: "Q", onlineVersion: 1, display: .finished, shown: [:])
        XCTAssertFalse(store.wantsQuery("Q"))
    }

    func testSnapshotHelpers() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(try reducer.consume(Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","fun":"1000000000000000","cfg":"4","online":{"version":7}}}"#.utf8)))
        XCTAssertEqual(snapshot.firmwareModelName, "Bambu Lab H2C")
        XCTAssertTrue(snapshot.firmwareReportsHotendRack, "fun bit 60")
        XCTAssertTrue(snapshot.firmwareUpgradeState.forceUpgrade)
        XCTAssertTrue(snapshot.firmwareInventory.isEmpty)
        XCTAssertEqual(snapshot.firmwareOnlineVersion, 7)
    }

    @MainActor
    func testRowAccessibilityIdentifiers() {
        XCTAssertEqual(StudioFirmwarePage.rowID("n3f/0"), "firmware.module.n3f.0")
        XCTAssertEqual(StudioFirmwarePage.rowID("wtm"), "firmware.module.wtm")
    }

    // MARK: Test printer

    #if targetEnvironment(simulator)
    @MainActor
    func testFixtureAnswersGetVersionAndOffersAnAMSUpdate() throws {
        let fixture = StudioFilamentUIFixture()
        let initial = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(StudioFilamentUIFixture.initial.utf8)) as? [String: Any])
        fixture.report = try XCTUnwrap(initial["print"] as? [String: Any])

        var ignored: [String: Any] = [:]
        XCTAssertFalse(StudioFilamentUIFixture.firmwareFixture(fixture, "upgrade", "upgrade_confirm", [:], &ignored))
        XCTAssertFalse(StudioFilamentUIFixture.firmwareFixture(fixture, "print", "holder_nozzle_refresh", [:], &ignored))
        XCTAssertFalse(StudioFilamentUIFixture.firmwareFixture(fixture, "info", "get_status", [:], &ignored))
        XCTAssertTrue(ignored.isEmpty)
        XCTAssertNil(fixture.report["upgrade_state"])

        var reply: [String: Any] = ["command": "get_version", "sequence_id": "30001", "result": "success"]
        XCTAssertTrue(StudioFilamentUIFixture.firmwareFixture(fixture, "info", "get_version", ["command": "get_version"], &reply))
        let list = try XCTUnwrap(reply["module"] as? [[String: Any]])
        XCTAssertTrue(list.allSatisfy { $0["name"] is String && $0["sw_ver"] is String })
        XCTAssertNotNil(fixture.report["upgrade_state"])

        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(StudioFilamentUIFixture.initial.utf8))
        _ = try reducer.consume(try JSONSerialization.data(withJSONObject: ["info": reply]))
        let snapshot = try XCTUnwrap(try reducer.consume(try JSONSerialization.data(withJSONObject: ["print": fixture.report])))

        let upgrade = snapshot.firmwareUpgradeState
        XCTAssertEqual(upgrade.display, .available)
        XCTAssertNil(upgrade.progressTitle)
        let inventory = snapshot.firmwareInventory
        XCTAssertEqual(inventory.printer?.version.bambuText, "01.02.00.00")
        let ams = try XCTUnwrap(inventory.ams.first { $0.id == "n3f/0" })
        XCTAssertEqual(ams.name, "AMS 2 PRO-1")
        XCTAssertEqual(ams.version.bambuText, "04.00.00.00->04.00.01.00")
        XCTAssertEqual(inventory.ams.first { $0.id == "n3s/128" }?.name, "AMS HT-1")
        XCTAssertEqual(inventory.ams.first { $0.id == "n3s/128" }?.version.bambuText, "04.00.00.00")
        // The page reads the same reply itself, with each module's sw_new_ver.
        let shown = StudioFirmwareInventory(reported: try XCTUnwrap(StudioFirmwareReportedModule.parse(reply: reply)), upgrade: upgrade)
        XCTAssertEqual(shown.ams.map(\.version.bambuText), ["04.00.00.00->04.00.01.00", "04.00.00.00(Latest version)"])
        XCTAssertEqual(shown.printer?.version.bambuText, "01.02.00.00")
        XCTAssertEqual(inventory.hotends.map(\.name), ["Right hotend", "Rack slot 1", "Rack slot 3"])
        XCTAssertEqual(inventory.other.map(\.id), ["mc", "th"])
        XCTAssertTrue(snapshot.firmwareReportsHotendRack)
        XCTAssertFalse(String(describing: snapshot.firmwareModuleMetadata).contains("SYNTHETIC"), "serials are never kept")

        // Later queries answer again without re-adding the upgrade offer.
        fixture.report["upgrade_state"] = ["dis_state": 0] as [String: Any]
        var again: [String: Any] = [:]
        XCTAssertTrue(StudioFilamentUIFixture.firmwareFixture(fixture, "info", "get_version", [:], &again))
        XCTAssertEqual((fixture.report["upgrade_state"] as? [String: Any])?["dis_state"] as? Int, 0)
    }
    #endif
}
