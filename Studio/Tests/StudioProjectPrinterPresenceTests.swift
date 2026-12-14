import XCTest
@testable import Studio

/// The project's filament list says, per filament, whether the connected
/// printer holds it (owner, 11 Nov 2026: a four-color project with two spools
/// loaded read as the printer's contents, and it sliced without a word).
final class StudioProjectPrinterPresenceTests: XCTestCase {
    typealias P = StudioProjectPrinterPresence

    @MainActor func testPrintersSwatchesPassRawRGBAndAlphaToTheSpoolDisc() {
        for (input, expected) in [("#218959", "218959FF"), ("218959FF", "218959FF"),
                                  ("#d6abff80", "D6ABFF80"), ("d6abff80", "D6ABFF80")] {
            let color = StudioPrinterSetupPresentation.color(input)
            XCTAssertEqual(color.swatch, expected)
            XCTAssertEqual(color.label, "#" + String(expected.prefix(6)))
            // Exercise the same parser used by SpoolDisc. A leading hash here
            // used to produce the gray control color even for a valid RGB label.
            XCTAssertEqual(SlotColor.hex(SlotColor.color(color.swatch)), String(expected.prefix(6)) + "FF")
        }
        for cleared in [nil, "#00000000", "#ZZZZZZ", "00000"] as [String?] {
            let color = StudioPrinterSetupPresentation.color(cleared)
            XCTAssertNil(color.swatch)
            XCTAssertEqual(color.label, "Color not reported")
        }
    }

    func testPrintersNamesTheFlowOnceAndCountsOnlyReportedSlots() {
        XCTAssertEqual(StudioPrinterSetupPresentation.reportTitle(nil), "Reported by the AMS")
        XCTAssertEqual(StudioPrinterSetupPresentation.reportTitle(1), "Reported by the AMS · 1 loaded slot")
        XCTAssertEqual(StudioPrinterSetupPresentation.reportTitle(4), "Reported by the AMS · 4 loaded slots")
        let pair = StudioPrinterSetupPresentation.hotends([[.init(volumeType: 0, count: 1)], [.init(volumeType: 0, count: 2)]])
        XCTAssertEqual(pair.title, "Standard hotends")
        XCTAssertEqual(pair.value, "1 left · 2 right")
        let mixed = StudioPrinterSetupPresentation.hotends([[.init(volumeType: 1, count: 1)], [.init(volumeType: 0, count: 2)]])
        XCTAssertEqual(mixed.value, "Left 1× High Flow · Right 2× Standard")
    }

    func testPrintersCombinesOnlyOneToOneCurrentOriginsAcrossTheWholePalette() {
        let first = StudioPrinterSyncSlot(amsID: 0, trayID: 0, physicalExtruderID: 0, filamentID: "PLA",
            presetID: "red", material: "PLA", color: "#D90022FF")
        var next = first
        next.trayID = 1
        next.color = "#21895980"
        let colors = ["#218959", "#D90022"]
        let exact = [0: next, 1: first]
        func merged(_ origins: [Int: StudioPrinterSyncSlot], _ slots: [StudioPrinterSyncSlot]) -> [Int: StudioPrinterSyncSlot]? {
            StudioPrinterSetupPresentation.completeOrigins(reported: slots, current: origins, colors: colors, filamentCount: 2)
        }
        XCTAssertEqual(merged(exact, [first, next]), exact, "Row order comes from verified origins")
        XCTAssertNil(merged([0: first, 1: next], [first, next]), "Same slots, wrong project colors")
        XCTAssertNil(merged([0: next], [first, next]))
        XCTAssertNil(merged([0: next, 1: next], [first, next]))
        XCTAssertNil(merged(exact, [first]))
        XCTAssertNil(merged(exact, [first, first]))
        next.material = "PETG"
        XCTAssertNil(merged(exact, [first, next]), "Reused tray with another material")
    }

    func testSlotNamesAreTheOnesTheDeviceScreenUses() {
        XCTAssertEqual(P.slotName(amsID: 0, trayID: 3), "AMS A4")
        XCTAssertEqual(P.slotName(amsID: 1, trayID: 0), "AMS B1")
        XCTAssertEqual(P.slotName(amsID: 128, trayID: 0), "AMS HT 1")
        XCTAssertEqual(P.slotName(amsID: 254, trayID: 0), "External spool")
    }

    func testEachRowSaysWhereTheFilamentIsOrThatItIsNotThere() {
        XCTAssertEqual(P.text(.here(slot: "AMS A4")), "In the printer · AMS A4")
        XCTAssertEqual(P.text(.missing), "Not in the printer")
        XCTAssertEqual(P.text(.otherSide(slot: "AMS HT 1", extruder: 1)), "On the left nozzle's side · AMS HT 1")
        XCTAssertEqual(P.text(.otherSide(slot: "AMS A4", extruder: 2)), "On the right nozzle's side · AMS A4")
    }

    /// The owner's project: blue, black, red and white; the printer holds black and white.
    func testTheLineAboveTheListCountsWhatIsMissing() {
        let owner: [P.State] = [.missing, .here(slot: "AMS A4"), .missing, .here(slot: "AMS HT 1")]
        XCTAssertEqual(P.summary(owner), "2 of this project's 4 filaments are not in the printer.")
        XCTAssertNil(P.summary([.here(slot: "AMS A1"), .here(slot: "AMS A2")]), "Nothing to say when all of it is there")
        XCTAssertEqual(P.summary([.missing]), "This project's filament is not in the printer.")
        XCTAssertEqual(P.summary([.missing, .missing]), "None of this project's 2 filaments are in the printer.")
    }

    /// Owner, 13 Nov 2026: a white spool on the left, the slice chose the right
    /// nozzle, and the panel said "not in the printer" right after a Sync.
    func testASpoolOnTheOtherNozzleIsInThePrinterAndTheLineSaysWhere() {
        XCTAssertEqual(P.summary([.here(slot: "AMS A1"), .otherSide(slot: "AMS A4", extruder: 2), .here(slot: "AMS A2")]),
                       "Filament 2 is on the right nozzle, but set to print from the left.")
        XCTAssertEqual(P.summary([.otherSide(slot: "AMS HT 1", extruder: 1), .here(slot: "AMS A2")], followable: true),
                       "Filament 1 is on the left nozzle, but set to print from the right. Check nozzle routing in Prepare.")
        XCTAssertEqual(P.summary([.missing, .otherSide(slot: "AMS A1", extruder: 1), .otherSide(slot: "AMS A4", extruder: 2)]),
                       "1 of this project's 3 filaments is not in the printer. "
                       + "Filaments 2 and 3 are on the other nozzle than the one set to print them.")
    }

    func testAfterASliceASpoolOnTheOtherNozzleIsNotCalledMissing() {
        let owner: [P.State] = [.otherSide(slot: "AMS HT 1", extruder: 1), .here(slot: "AMS A2")]
        XCTAssertEqual(P.sliceNotice(owner, used: [1], followable: true),
                       "Sliced. Filament 1 is loaded on the other nozzle. Check nozzle routing in Prepare, then slice again.")
        XCTAssertEqual(P.sliceNotice(owner, used: [1]),
                       "Sliced. Filament 1 is loaded on the other nozzle: move the spool or change Nozzle grouping.")
        XCTAssertNil(P.sliceNotice(owner, used: [2]), "The plate does not use the filament on the other nozzle")
        XCTAssertEqual(P.sliceNotice([.missing, .otherSide(slot: "AMS A1", extruder: 2)], used: [1, 2]),
                       "Sliced. Filament 1 is not in the printer: load it before you print. "
                       + "Filament 2 is loaded on the other nozzle: move the spool or change Nozzle grouping.")
    }

    func testAfterASliceOnlyTheFilamentsThePlateUsesCount() {
        let owner: [P.State] = [.missing, .here(slot: "AMS A4"), .missing, .here(slot: "AMS HT 1")]
        XCTAssertEqual(P.sliceNotice(owner, used: [1, 2, 3, 4]),
                       "Sliced. Filaments 1 and 3 are not in the printer: load them before you print.")
        XCTAssertEqual(P.sliceNotice(owner, used: [2, 3]), "Sliced. Filament 3 is not in the printer: load it before you print.")
        XCTAssertNil(P.sliceNotice(owner, used: [2, 4]), "A plate that uses only what is loaded gets no notice")
        XCTAssertNil(P.sliceNotice(owner, used: []))
        XCTAssertEqual(P.sliceNotice([.missing, .missing, .missing], used: [1, 2, 3]),
                       "Sliced. Filaments 1, 2 and 3 are not in the printer: load them before you print.")
    }
}
