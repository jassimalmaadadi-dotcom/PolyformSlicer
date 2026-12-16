import XCTest
@testable import Studio

final class StudioDeviceFilamentPresentationTests: XCTestCase {
    private func snapshot() throws -> StudioPrinterSnapshot {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(StudioDeviceUIFixture.version.utf8))
        return try XCTUnwrap(reducer.consume(Data(StudioDeviceUIFixture.monitoring.utf8)))
    }

    private func unit(state: Int?, minutes: Double? = nil, substate: Int? = nil) -> StudioPrinterAMS {
        var result = StudioPrinterAMS(id: "0", typeCode: 1, boundExtruderID: nil, rawInfo: nil,
            temperature: nil, humidityPercent: nil, humidityLevel: nil, remainingDryMinutes: minutes,
            dryingState: state, trays: [], traysReported: false)
        result.dryingSubstate = substate
        return result
    }

    func testPrintingBadgeRequiresFreshRunningReportAndFeedingSlot() throws {
        var report = try snapshot()
        // Source-shaped snow and HasFilamentInExt proof, absent from the
        // general layout fixture. The existing resolver must join both IDs.
        report.extruders = [.init(id: 0, side: "right", temperature: 205, targetTemperature: 210,
            currentNozzleID: nil, currentAMS: .init(amsID: "0", trayID: "0"), rawInfo: "2", rawState: nil)]
        let tray = report.ams[0].trays[0]
        let feeding = StudioDevicePresentation.feedingExtruders(report, tray: tray, unitID: report.ams[0].id)
        XCTAssertFalse(feeding.isEmpty)
        XCTAssertEqual(StudioDeviceFilamentPresentation.printingBadge(snapshot: report, isCurrent: true, feeding: feeding), "Printing · Right")
        XCTAssertNil(StudioDeviceFilamentPresentation.printingBadge(snapshot: report, isCurrent: false, feeding: feeding))
        XCTAssertNil(StudioDeviceFilamentPresentation.printingBadge(snapshot: report, isCurrent: true, feeding: []))
        for state in ["IDLE", "PAUSE", "PREPARE", "FINISH", "FAILED", "UNKNOWN"] {
            report.state = state
            XCTAssertNil(StudioDeviceFilamentPresentation.printingBadge(snapshot: report, isCurrent: true, feeding: feeding), state)
        }
    }

    func testOnlyTheActiveExtruderCanIdentifyAPrintingSlot() throws {
        var report = try snapshot()
        report.physicalExtruderCount = 2
        report.state = "RUNNING"
        let right = StudioPrinterExtruder(id: 0, side: "right", temperature: nil, targetTemperature: nil, currentNozzleID: 0,
            currentAMS: .init(amsID: "0", trayID: "0"), rawInfo: "2", rawState: nil)
        let left = StudioPrinterExtruder(id: 1, side: "left", temperature: nil, targetTemperature: nil, currentNozzleID: 1,
            currentAMS: .init(amsID: "0", trayID: "1"), rawInfo: "2", rawState: nil)
        report.extruders = [right, left]
        report.extruderState = 2 | (1 << 4)
        XCTAssertNil(StudioDeviceFilamentPresentation.printingBadge(snapshot: report, isCurrent: true, feeding: [right]))
        XCTAssertEqual(StudioDeviceFilamentPresentation.printingBadge(snapshot: report, isCurrent: true, feeding: [left]), "Printing · Left")
        report.extruderState = 2 | (15 << 4)
        XCTAssertNil(StudioDeviceFilamentPresentation.printingBadge(snapshot: report, isCurrent: true, feeding: [right, left]))
        report.extruderState = nil
        XCTAssertNil(StudioDeviceFilamentPresentation.printingBadge(snapshot: report, isCurrent: true, feeding: [left]))
    }

    func testColorNamesKeepHexAndDoNotChangeMultiColorOrClearedValues() {
        XCTAssertEqual(SlotColor.summary(["#ff0000"], type: 2), "Red · #FF0000")
        XCTAssertEqual(SlotColor.summary(["218959FF"], type: 2), "Green · #218959")
        XCTAssertEqual(SlotColor.summary(["F98C36FF"], type: 2), "Orange · #F98C36")
        XCTAssertEqual(SlotColor.summary(["FAFAFAFF"], type: 2), "White · #FAFAFA")
        XCTAssertEqual(SlotColor.summary(["000000FF"], type: 2), "Black · #000000")
        XCTAssertEqual(SlotColor.summary(["11223300"], type: 2), "Not set")
        XCTAssertEqual(SlotColor.summary(["FF0000FF", "0000FFFF"], type: 0), "2 colors · gradient")
    }

    func testEmptySlotSuppressesRetainedNameAndRemaining() throws {
        var tray = try snapshot().ams[0].trays[1]
        tray.subBrand = "Previous PLA Basic"
        XCTAssertEqual(tray.isPresent, false)
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotTitle("A2", tray: tray), "A2 · Empty")
        XCTAssertNil(StudioDeviceFilamentPresentation.slotDetail(tray))
    }

    func testReportedNameAndQualifiedRemainingAreShownWithoutRawProfileIDs() throws {
        var tray = try snapshot().ams[0].trays[0]
        tray.subBrand = "Bambu PLA Basic"
        // The detail line names the material, so the title is just the slot.
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotTitle("A1", tray: tray), "A1")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotDetail(tray), "Bambu PLA Basic · ≈42% remaining")
        tray.subBrand = " "
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotTitle("A1", tray: tray), "A1 · PLA")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotDetail(tray), "≈42% remaining")
    }

    func testExternalPlaceholderRemainingStaysUnknown() throws {
        var tray = try snapshot().externalSpools[0]
        tray.subBrand = nil
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotDetail(tray), "Remaining not reported")
    }

    func testCompactRemainingKeepsApproximationAndPrefersReportedGrams() {
        let percent = StudioPrinterTray(id: "0", amsID: "0", material: "PLA", color: nil,
            filamentID: nil, presetID: nil, remainingPercent: 82, remainingGrams: nil)
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotCompactRemaining(percent), "≈82%")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotDetail(percent), "≈82% remaining")
        let grams = StudioPrinterTray(id: "0", amsID: "0", material: "PLA", color: nil,
            filamentID: nil, presetID: nil, remainingPercent: 82, remainingGrams: 123.5)
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotCompactRemaining(grams), "123.5 g")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotDetail(grams), "123.5 g remaining")
    }

    func testCompactNameUsesOnlyReportedHumanReadableName() throws {
        var tray = try snapshot().ams[0].trays[0]
        tray.subBrand = "  Bambu PLA Basic  "
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotReportedName(tray), "Bambu PLA Basic")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotDetail(tray), "Bambu PLA Basic · ≈42% remaining")
        for name in [nil, " ", tray.material] {
            tray.subBrand = name
            XCTAssertNil(StudioDeviceFilamentPresentation.slotReportedName(tray))
        }
        tray.subBrand = "Retained name"
        tray.isPresent = false
        XCTAssertNil(StudioDeviceFilamentPresentation.slotReportedName(tray))
        XCTAssertNil(StudioDeviceFilamentPresentation.slotCompactRemaining(tray))
        XCTAssertNil(StudioDeviceFilamentPresentation.slotDetail(tray))
    }

    func testCompactRemainingDoesNotInventQuantityFromRawValuesOrProfileIDs() {
        var tray = StudioPrinterTray(id: "0", amsID: "0", material: "PLA", color: nil,
            filamentID: "GFA00", presetID: "GFSA00_22", remainingPercent: nil, remainingGrams: nil)
        tray.rawRemainingPercent = 82
        tray.rawRemainingGrams = 820
        XCTAssertNil(StudioDeviceFilamentPresentation.slotCompactRemaining(tray))
        XCTAssertNil(StudioDeviceFilamentPresentation.slotReportedName(tray))
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotDetail(tray), "Remaining not reported")
        tray.subBrand = "PLA Basic"
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotReportedName(tray), "PLA Basic")
        XCTAssertNil(StudioDeviceFilamentPresentation.slotCompactRemaining(tray))
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotDetail(tray), "PLA Basic")
    }

    func testIdleAndActiveDryingLabelsUseReportedMinutes() {
        XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: 0, minutes: 54), isCurrent: true), "Dry…")
        XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: 2, minutes: 54), isCurrent: true), "Drying · 54 min")
        XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: 2, minutes: 120), isCurrent: true), "Drying · 2 h")
        XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: 2, minutes: 185), isCurrent: true), "Drying · 3 h 5 min")
        XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: 2, minutes: 54, substate: 1), isCurrent: true), "Heating for drying · 54 min")
    }

    func testMissingDryingTimeDoesNotLookIdleOrFinished() {
        for minutes in [nil, 0, -1, Double.infinity, Double.nan] as [Double?] {
            XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: 2, minutes: minutes), isCurrent: true), "Drying · time not reported")
        }
        XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: nil), isCurrent: true), "Drying status unknown")
        XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: 99), isCurrent: true), "Drying status unknown")
        XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: nil, minutes: 54), isCurrent: true), "Drying · 54 min")
    }

    func testCoolingStoppingAndAttentionNeverOfferIdleDryLabel() {
        let expected = [1: "Checking before drying", 3: "Cooling", 4: "Stopping drying", 5: "Drying needs attention",
                        6: "Drying heater needs attention", 7: "Factory testing"]
        for (state, label) in expected {
            XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: state, minutes: 54), isCurrent: true), label)
        }
    }

    func testStaleDryingStateIsExplicitlyReported() {
        XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: 0), isCurrent: false), "Dry…")
        XCTAssertEqual(StudioDeviceFilamentPresentation.dryingButton(unit(state: 2, minutes: 54), isCurrent: false), "Drying · 54 min",
                       "The same words when the printer is out of reach: no \"Reported:\" commentary")
    }

    func testUnitInfoUsesReportedValuesAndBoundNozzle() throws {
        let report = try snapshot()
        let text = StudioDeviceFilamentPresentation.unitInfo(report.ams[0], snapshot: report)
        XCTAssertTrue(text.contains("humidity")); XCTAssertTrue(text.contains("°C")); XCTAssertTrue(text.contains("feeds Right nozzle"))
        XCTAssertEqual(StudioDeviceFilamentPresentation.unitInfo(unit(state: nil), snapshot: report), "Unit details not reported")
    }

    func testTrayHeaderOffersShorterWordingsThatSayTheSame() throws {
        let report = try snapshot()
        let header = StudioDeviceFilamentPresentation.trayHeader(report.ams[0], snapshot: report)
        XCTAssertEqual(header.feeds, ["Feeds the right nozzle", "Right nozzle", "Right"])
        let humidity = try XCTUnwrap(header.humidity), temperature = try XCTUnwrap(header.temperature)
        XCTAssertTrue(humidity.hasSuffix("%")); XCTAssertTrue(temperature.hasSuffix("°C"))
        XCTAssertEqual(header.readings, humidity + " humidity · " + temperature)
        XCTAssertEqual(header.spoken, StudioDeviceFilamentPresentation.unitInfo(report.ams[0], snapshot: report))
        // Nothing reported: no nozzle, no readings, and it says so.
        let bare = StudioDeviceFilamentPresentation.trayHeader(unit(state: nil), snapshot: report)
        XCTAssertTrue(bare.feeds.isEmpty); XCTAssertNil(bare.readings); XCTAssertNil(bare.humidity); XCTAssertNil(bare.temperature)
        XCTAssertEqual(bare.spoken, "Unit details not reported")
    }
    /// The printer names a hand-set spool only by its filament ID; the loaded profiles say what that
    /// ID is called and who makes it. A tagged spool's own words always come first.
    @MainActor
    func testSpoolNameAndBrandComeFromThePrinterReport() {
        func preset(_ name: String, alias: String = "", system: Bool, vendor: String, id: String) -> StudioPreset {
            StudioPreset(name: name, alias: alias, compatible: true, nozzleCount: 1, system: system, vendor: "BBL",
                         filamentVendor: vendor, filamentType: "PLA", filamentID: id, settingID: "", inherits: "",
                         printerModel: "", printerVariant: "")
        }
        let names = StudioFilamentNames(presets: [
            preset("My copy of Basic", system: false, vendor: "Me", id: "GFA00"),
            preset("Bambu PLA Basic @BBL H2C", alias: "Bambu PLA Basic", system: true, vendor: "Bambu Lab", id: "GFA00"),
            preset("Generic PETG @BBL H2C 0.4 nozzle", system: true, vendor: "Generic", id: "GFG99"),
            preset("PolyLite PLA @BBL H2C", alias: "PolyLite PLA", system: true, vendor: "Polymaker", id: "GFL00"),
            preset("Workshop PETG", system: false, vendor: "Workshop", id: "Paa8e5ea"),
            preset("No ID", system: true, vendor: "Nobody", id: "")])
        XCTAssertEqual(names.entries["GFA00"], .init(name: "Bambu PLA Basic", brand: "Bambu Lab"), "Bambu's own preset names its ID, not a copy")
        XCTAssertEqual(names.entries.count, 4)

        // Set by hand: no words from the printer, only the ID.
        var tray = StudioPrinterTray(id: "0", amsID: "0", material: "PETG", color: nil, filamentID: "GFG99", presetID: nil,
                                     remainingPercent: 60, remainingGrams: nil)
        XCTAssertNil(StudioDeviceFilamentPresentation.slotReportedName(tray), "Without the profiles an ID is not a name")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotReportedName(tray, names: names), "Generic PETG")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotBrand(tray, names: names), "Generic")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotBrandedName(tray, names: names), "Generic PETG", "The brand is not said twice")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotTitle("A1", tray: tray, names: names), "A1")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotDetail(tray, names: names), "Generic PETG · ≈60% remaining")

        // The owner's own filament, known to the printer only as "P…": named once its preset is on the iPad.
        tray = StudioPrinterTray(id: "0", amsID: "0", material: "PETG", color: nil, filamentID: "Paa8e5ea", presetID: nil,
                                 remainingPercent: nil, remainingGrams: nil)
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotBrandedName(tray, names: names), "Workshop PETG")
        XCTAssertNil(StudioDeviceFilamentPresentation.slotReportedName(tray, names: StudioFilamentNames()))

        // A tagged spool: the printer's own words, with the maker in front where there is room.
        tray = StudioPrinterTray(id: "0", amsID: "0", material: "PLA", color: nil, filamentID: "GFL00", presetID: nil,
                                 remainingPercent: nil, remainingGrams: nil)
        tray.subBrand = "PolyLite PLA Pro"
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotReportedName(tray, names: names), "PolyLite PLA Pro")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotBrandedName(tray, names: names), "Polymaker PolyLite PLA Pro")
        tray = StudioPrinterTray(id: "0", amsID: "0", material: "PLA", color: nil, filamentID: "GFA01", presetID: nil,
                                 remainingPercent: nil, remainingGrams: nil)
        tray.subBrand = "PLA Matte"; tray.isBrandFilament = true
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotBrand(tray, names: names), "Bambu Lab", "Bambu's tag says who made it even for an ID the profiles lack")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotBrandedName(tray, names: names), "Bambu Lab PLA Matte")

        // An empty slot keeps no name or maker from the spool that was there.
        tray.isPresent = false
        XCTAssertNil(StudioDeviceFilamentPresentation.slotReportedName(tray, names: names))
        XCTAssertNil(StudioDeviceFilamentPresentation.slotBrand(tray, names: names))

        // The print sheet's slot tile.
        let slot = StudioBridgePrintSlot(amsID: 0, slotID: 0, material: "PLA", color: "#FFFFFF", filamentID: "GFA00", extruder: 1)
        XCTAssertEqual(StudioPrintSheet.slotFilamentName(slot, names: names), "Bambu PLA Basic")
        XCTAssertEqual(StudioPrintSheet.slotFilamentName(slot, names: StudioFilamentNames()), "PLA")
    }
}
