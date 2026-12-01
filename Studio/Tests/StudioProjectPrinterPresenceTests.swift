import XCTest
@testable import Studio

/// The project's filament list says, per filament, whether the connected
/// printer holds it (owner, 11 Nov 2026: a four-color project with two spools
/// loaded read as the printer's contents, and it sliced without a word).
final class StudioProjectPrinterPresenceTests: XCTestCase {
    typealias P = StudioProjectPrinterPresence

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
                       "Filament 1 is on the left nozzle, but set to print from the right. Tap Sync to follow the printer.")
        XCTAssertEqual(P.summary([.missing, .otherSide(slot: "AMS A1", extruder: 1), .otherSide(slot: "AMS A4", extruder: 2)]),
                       "1 of this project's 3 filaments is not in the printer. "
                       + "Filaments 2 and 3 are on the other nozzle than the one set to print them.")
    }

    func testAfterASliceASpoolOnTheOtherNozzleIsNotCalledMissing() {
        let owner: [P.State] = [.otherSide(slot: "AMS HT 1", extruder: 1), .here(slot: "AMS A2")]
        XCTAssertEqual(P.sliceNotice(owner, used: [1], followable: true),
                       "Sliced. Filament 1 is loaded on the other nozzle. Tap Sync, then slice again.")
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
