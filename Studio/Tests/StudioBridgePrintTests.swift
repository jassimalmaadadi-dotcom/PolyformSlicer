import XCTest
@testable import Studio

final class StudioBridgePrintTests: XCTestCase {
    private func filament(_ index: Int, _ color: String, id: String = "GFA00", setting: String = "GFSA00_22") -> StudioBridgePrintFilament {
        .init(index: index, presetName: "PLA", material: "PLA", filamentID: id, color: color,
              extruder: 1, slot: nil, settingID: setting)
    }

    private func tray(_ slot: Int, _ color: String, id: String = "GFA00", setting: String = "GFSA00_22",
                      side: Int = 1, material: String = "PLA", ams: Int = 0) -> StudioBridgePrintSlot {
        .init(amsID: ams, slotID: slot, material: material, color: color,
              filamentID: id, extruder: side, settingID: setting)
    }

    func testGlobalPairingReservesLaterExactColorBeforeEarlierNearMatch() {
        let near = filament(0, "#FC0000"), exact = filament(1, "#FF0000")
        let red = tray(0, "#FF0000"), alternate = tray(1, "#E00000")
        for slots in [[red, alternate], [alternate, red]] {
            let mapped = StudioBridgePrintPlan.autoMap([near, exact], slots: slots)
            XCTAssertEqual(mapped.map(\.slot), [alternate, red])
            XCTAssertEqual(mapped.map(\.color), [near.color, exact.color])
            let reversed = StudioBridgePrintPlan.autoMap([exact, near], slots: slots, uniqueSlots: true)
            XCTAssertEqual(reversed.map(\.slot), [red, alternate])
        }
    }

    func testExactSettingThenKnownClassOutrankColorWhileLegacyUnknownUsesNearest() {
        let source = filament(0, "#333333")
        let samePreset = tray(2, "#FFFFFF")
        let sameClass = tray(1, "#AAAAAA", setting: "GFSA00_03")
        let otherClass = tray(0, "#333333", id: "GFA01", setting: "GFSA01_22")
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([source], slots: [otherClass, sameClass, samePreset]).first?.slot, samePreset)
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([source], slots: [otherClass, sameClass]).first?.slot, sameClass)
        let dark = tray(0, "#000000", id: "GFA01", setting: ""), bright = tray(1, "#FFFFFF", setting: "")
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([filament(0, "#333333", setting: "")], slots: [dark, bright]).first?.slot, bright)
        let unknown = filament(0, "#333333", id: "file-id", setting: "")
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([unknown], slots: [dark, bright]).first?.slot, dark)
    }

    func testOpacityBreaksRGBTieAndStablePhysicalSlotBreaksEqualIdentityTie() {
        let source = filament(0, "#33557780")
        let opaque = tray(0, "#335577"), translucent = tray(1, "#33557780"), identical = tray(3, "#33557780")
        XCTAssertEqual(StudioBridgePrintPlan.colorDistance("#33557700", "#335577FF"), 100, accuracy: 0.0001)
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([source], slots: [identical, opaque, translucent]).first?.slot, translucent)
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([source], slots: [translucent, identical], syncedSlots: [0: identical]).first?.slot, identical)
    }

    func testGlobalRankingRespectsSlicedSideMaterialManualChoiceAndNoExternalFallback() {
        let source = filament(0, "#00AA00")
        let exact = tray(0, "#00AA00"), reviewed = tray(1, "#FFDDEE")
        let unavailable = [tray(0, "#00AA00", side: 2), tray(1, "#00AA00", material: "PETG"), tray(0, "#00AA00", ams: 254)]
        XCTAssertNil(StudioBridgePrintPlan.autoMap([source], slots: unavailable).first?.slot)
        var manual = source
        manual.slot = reviewed
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([source], slots: [exact, reviewed],
                                                     manualChoices: [0: manual]).first?.slot, reviewed)
        let changed = tray(1, "#FFDDEE", setting: "GFSA00_44")
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([source], slots: [exact, changed],
                                                     manualChoices: [0: manual]).first?.slot, exact)
        let guarded = StudioBridgePrintPlan.autoMap([source], slots: [exact, reviewed], manualChoices: [0: manual],
                                                   uniqueSlots: true) { _, _ in false }
        XCTAssertNil(guarded.first?.slot)
    }

    func testStorageHolderRequiresUniqueReportedIdentityAndNeverBecomesAProjectFallback() {
        let source = filament(0, "#CF1313")
        let holder = tray(0, "CF1313FF", ams: 254)
        XCTAssertNil(StudioBridgePrintPlan.autoMap([source], slots: [holder]).first?.slot)
        XCTAssertEqual(StudioBridgePrintPlan.reportedStorageHolder(for: source, options: [holder]), holder)
        XCTAssertNil(StudioBridgePrintPlan.reportedStorageHolder(for: source, options: []))
        XCTAssertNil(StudioBridgePrintPlan.reportedStorageHolder(for: source, options: [holder, tray(1, "#CF1313")]))
        XCTAssertNil(StudioBridgePrintPlan.reportedStorageHolder(for: source, options: [tray(0, "#CF1313", id: "GFA01", ams: 254)]))
        XCTAssertNil(StudioBridgePrintPlan.reportedStorageHolder(for: source, options: [tray(0, "#FF1313", ams: 254)]))
        XCTAssertNil(StudioBridgePrintPlan.reportedStorageHolder(for: source, options: [tray(0, "#CF1313", side: 2, ams: 254)]))
    }

    func testSupportAliasMapsAndVerifiesAgainstRawPrinterFeedWithoutAcceptingPlainPLA() throws {
        var catalog = ProfileCatalogState()
        var support = StudioPreset(name: "Support for PLA", alias: "Support for PLA", compatible: true, system: true,
                                   filamentType: "PLA", filamentID: "GFS00")
        support.device["tray_type"] = "PLA-S"
        catalog.filaments = [support]
        let raw = StudioPrinterSyncSlot(amsID: 0, trayID: 1, physicalExtruderID: 1, filamentID: "GFS00",
                                        presetID: "", material: "PLA", color: "#FFFFFF")
        let live = StudioBridgePrintSlot(syncSlot: raw, catalog: catalog)
        XCTAssertEqual(live.material, "PLA-S")
        let required = StudioBridgePrintFilament(index: 0, presetName: support.name, material: "PLA-S",
                                               filamentID: support.filamentID, color: "#FFFFFF", extruder: 1, slot: nil)
        let mapped = try XCTUnwrap(StudioBridgePrintPlan.autoMap([required], slots: [live]).first)
        XCTAssertEqual(mapped.slot, live)
        let feed = try XCTUnwrap(StudioPrintHotendChoice.verifiedAMSFeed(for: mapped, source: raw, catalog: catalog))
        XCTAssertEqual(feed.material, "PLA")
        XCTAssertEqual(feed.physical, 1)
        XCTAssertEqual(feed.slot_id, 1)
        XCTAssertNil(StudioBridgePrintPlan.autoMap([filament(0, "#FFFFFF")], slots: [live]).first?.slot)
        var changed = raw
        changed.material = "PETG"
        XCTAssertNil(StudioPrintHotendChoice.verifiedAMSFeed(for: mapped, source: changed, catalog: catalog))
        changed = raw
        changed.filamentID = "GFA00"
        XCTAssertNil(StudioPrintHotendChoice.verifiedAMSFeed(for: mapped, source: changed, catalog: catalog))
        changed = raw
        changed.physicalExtruderID = 0
        XCTAssertNil(StudioPrintHotendChoice.verifiedAMSFeed(for: mapped, source: changed, catalog: catalog))
        changed = raw
        changed.material = ""
        XCTAssertNil(StudioPrintHotendChoice.verifiedAMSFeed(for: mapped, source: changed, catalog: catalog))
    }

    func testRemainingPercentageBreaksOnlyOtherwiseEqualKnownSpoolTies() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let report = Data("""
        {"print":{"command":"push_status","ams":{"ams_exist_bits":"1","tray_exist_bits":"3",
        "calibrate_remain_flag":true,"ams":[{"id":"0","info":"3","tray":[
        {"id":"0","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"FFFFFFFF","tag_uid":"SYNTHETIC-RFID","remain":70},
        {"id":"1","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"FFFFFFFF","tag_uid":"SYNTHETIC-RFID","remain":15}]}]}}}
        """.utf8)
        let snapshot = try XCTUnwrap(reducer.consume(report))
        let incoming = [0, 1].map { StudioPrinterSyncSlot(amsID: 0, trayID: $0, physicalExtruderID: 1,
            filamentID: "GFA00", presetID: "", material: "PLA", color: "#FFFFFF") }
        let remaining = StudioAMSPairing.remainingBySlotID(snapshot: snapshot, slots: incoming)
        XCTAssertEqual(remaining, ["0:0": 70, "0:1": 15])
        var stale = incoming
        stale[1].color = "#ABCDEF"
        XCTAssertNil(StudioAMSPairing.remainingBySlotID(snapshot: snapshot, slots: stale)["0:1"])
        let source = filament(0, "#FFFFFF", setting: "")
        let slots = incoming.map { StudioBridgePrintSlot(syncSlot: $0, catalog: ProfileCatalogState()) }
        func pick(_ amounts: [String: Int]) -> StudioBridgePrintSlot? {
            StudioBridgePrintPlan.autoMap([source], slots: slots, remainingBySlotID: amounts).first?.slot
        }
        XCTAssertEqual(pick(remaining), slots[1])
        XCTAssertEqual(pick(["0:0": 0, "0:1": 25]), slots[1])
        XCTAssertEqual(pick(["0:0": 20, "0:1": 0]), slots[0])
        XCTAssertEqual(pick(["0:1": 12]), slots[0])
        XCTAssertEqual(pick(["0:0": 90, "0:1": -1]), slots[0])
        XCTAssertEqual(pick([:]), slots[0])
    }

    func testLegacyFallbackUsesRemainingTraysBeforeReusingAndRackRequiresUniqueFeeds() {
        let red = tray(0, "#FF0000"), alternate = tray(1, "#EF0000")
        let rows = [filament(0, "#FF0000"), filament(1, "#F00000"), filament(2, "#F10000")]
        let legacy = StudioBridgePrintPlan.autoMap(rows, slots: [alternate, red])
        XCTAssertEqual(legacy.map(\.slot), [red, alternate, alternate])
        let rack = StudioBridgePrintPlan.autoMap(rows, slots: [alternate, red], uniqueSlots: true)
        XCTAssertEqual(rack.map(\.slot), [red, alternate, nil])
    }
}
