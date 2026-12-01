import XCTest
@testable import Studio

/// The Printer panel's Nozzle box, after Bambu Studio 2.9.1 (owner's screenshot, 12 Nov 2026).
final class StudioNozzleBoxPresentationTests: XCTestCase {
    typealias Box = StudioNozzleBoxPresentation
    private func hotend(_ diameter: Double?, flow: Int? = 0, position: String = "Rack 1") -> StudioNozzleGrouping.Hotend {
        .init(position: position, flow: flow, diameter: diameter, material: nil)
    }

    /// The owner's H2C: 0.4 Std on the left and on R1 to R4, a 0.6 on R5, a 0.2 on R6; 0.4 chosen.
    func testSlotsAreLThenR1ToRnAndOtherSizesAreDimmed() throws {
        let right = [hotend(0.4, position: "Toolhead"), hotend(0.4), hotend(0.4), hotend(0.4), hotend(0.6), hotend(0.2)]
        let slots = try XCTUnwrap(Box.slots(left: hotend(0.4, position: "Toolhead"), right: right, chosen: 0.4))
        XCTAssertEqual(slots.map(\.label), ["L", "R1", "R2", "R3", "R4", "R5", "R6"])
        XCTAssertEqual(slots.map(\.diameter), ["0.4", "0.4", "0.4", "0.4", "0.4", "0.6", "0.2"])
        XCTAssertEqual(slots.map(\.flow), Array(repeating: "Std", count: 7))
        XCTAssertEqual(slots.map(\.dimmed), [false, false, false, false, false, true, true])
        XCTAssertEqual(slots[5].spoken, "Right hotend 5, 0.6 millimeters, Std, not the chosen size")
        XCTAssertNil(Box.slots(left: nil, right: [], chosen: 0.4), "No report, no slots: the project's setup is shown instead")
        // A hotend the printer has not read is still a slot.
        let unknown = try XCTUnwrap(Box.slots(left: nil, right: [hotend(nil, flow: nil)], chosen: 0.4))
        XCTAssertEqual(unknown, [.init(label: "R1", diameter: "?", flow: "", dimmed: false)])
        XCTAssertEqual(Box.flowShort(volumeType: 1), "HF")
        XCTAssertEqual(Box.flowShort(volumeType: 3), "TPU HF")
        XCTAssertEqual(Box.flowShort(volumeType: 4), "TPU", "2.9.1: the 2.85 mm TPU hotend (TPU285)")
        XCTAssertEqual(Box.flowShort(volumeType: 2), "", "Mixed is a mode, never one hotend's type")
    }

    func testWithoutAPrinterTheProjectsOwnNozzlesAreShown() {
        // H2C project: one left nozzle; on the right four standard and two high flow.
        let h2c = Box.slots(configuration: [[(volumeType: 0, count: 1)], [(volumeType: 0, count: 4), (volumeType: 1, count: 2)]],
                            diameters: [0.4, 0.4])
        XCTAssertEqual(h2c.map(\.label), ["L", "R1", "R2", "R3", "R4", "R5", "R6"])
        XCTAssertEqual(h2c.map(\.flow), ["Std", "Std", "Std", "Std", "Std", "HF", "HF"])
        XCTAssertTrue(h2c.allSatisfy { $0.diameter == "0.4" && !$0.dimmed })
        // A one-nozzle printer numbers its single slot.
        XCTAssertEqual(Box.slots(configuration: [[(volumeType: 0, count: 1)]], diameters: [0.4]),
                       [.init(label: "1", diameter: "0.4", flow: "Std", dimmed: false)])
    }

    /// The H3C (Bambu Studio 2.9.1): one tool head, a rack of nine hotends, one of them TPU285.
    func testARackOnOneToolHeadIsNumberedAndNamesItsTPUHotend() {
        let slots = Box.slots(configuration: [[(volumeType: 0, count: 8), (volumeType: 4, count: 1)]], diameters: [0.4])
        XCTAssertEqual(slots.map(\.label), (1...9).map(String.init))
        XCTAssertEqual(slots.map(\.flow), Array(repeating: "Std", count: 8) + ["TPU"])
        XCTAssertEqual(slots[8].spoken, "Hotend 9, 0.4 millimeters, TPU")
        XCTAssertEqual(Set(slots.map(\.id)).count, 9)
    }

    /// A printer with a hotend rack may ship a mix; one without starts with all of its default type.
    func testDefaultNozzlesFollowThePresetsOwnMix() {
        let flows = [StudioNozzleFlow(value: 0, label: "Standard", variant: "Direct Drive Standard"),
                     StudioNozzleFlow(value: 4, label: "TPU285", variant: "Direct Drive TPU285")]
        let rack = StudioNozzleCapability(logicalExtruder: 1, maximumCount: 9, defaultVolumeType: 0, flows: flows,
                                          defaultMix: [StudioNozzleCount(volumeType: 0, count: 8), StudioNozzleCount(volumeType: 4, count: 1)])
        XCTAssertEqual(rack.defaultConfiguration, [StudioNozzleCount(volumeType: 0, count: 8), StudioNozzleCount(volumeType: 4, count: 1)])
        XCTAssertEqual(rack.defaultMode, 2, "Two types in use is the mixed mode")
        let plain = StudioNozzleCapability(logicalExtruder: 2, maximumCount: 6, defaultVolumeType: 1, flows: flows)
        XCTAssertEqual(plain.defaultConfiguration, [StudioNozzleCount(volumeType: 1, count: 6)])
        XCTAssertEqual(plain.defaultMode, 1)
        let printer = StudioPreset(name: "H3C", alias: "", compatible: true, nozzleCapabilities: [rack])
        XCTAssertEqual(StudioProfileChoice.defaultNozzles(for: printer), [rack.defaultConfiguration])
        XCTAssertEqual(StudioProfileChoice.defaultNozzleModes(for: printer), [2])
        var selection = ProfileSelection()
        selection.printer = "H3C"; selection.filaments = ["PLA"]; selection.filamentMap = [1]; selection.filamentVolumeMap = [0]
        selection.nozzleConfiguration = StudioProfileChoice.defaultNozzles(for: printer)
        selection.nozzleVolumeTypes = StudioProfileChoice.defaultNozzleModes(for: printer)
        var single = printer; single.nozzleCount = 1
        XCTAssertNil(StudioProfileChoice.nozzleIssue(selection, printer: single), "The preset's own mix is a valid setup")
        XCTAssertEqual(StudioNozzleFlow.label(4), "TPU285")
    }

    func testSizePillsAreSortedOnePerSizeAndGreyWhenThePrinterHoldsNone() {
        let variants = [(name: "H2C 0.8", diameter: 0.8), (name: "H2C 0.4", diameter: 0.4), (name: "H2C 0.2", diameter: 0.2), (name: "H2C 0.6", diameter: 0.6)]
        let pills = Box.sizes(variants: variants, selected: "H2C 0.4", held: [0.4, 0.4, 0.6, 0.2])
        XCTAssertEqual(pills.map(\.label), ["0.2", "0.4", "0.6", "0.8"])
        XCTAssertEqual(pills.map(\.selected), [false, true, false, false])
        XCTAssertEqual(pills.map(\.available), [true, true, true, false], "No 0.8 hotend on the printer")
        XCTAssertTrue(Box.sizes(variants: variants, selected: "H2C 0.4", held: nil).allSatisfy(\.available), "Unknown printer: every size can be chosen")
        // The chosen preset stays available even if the printer no longer holds that size.
        XCTAssertEqual(Box.sizes(variants: variants, selected: "H2C 0.8", held: [0.4]).map(\.available), [false, true, false, true])
    }

    func testEachSideShowsItsAMSUnitsWithEmptySlots() {
        func spool(_ ams: Int, _ tray: Int, side: Int, _ color: String) -> StudioPrinterSyncSlot {
            .init(amsID: ams, trayID: tray, physicalExtruderID: side == 1 ? 1 : 0, filamentID: "GFA00", presetID: "", material: "PLA", color: color)
        }
        // The owner's printer: black in slot 4 of the AMS on the right, white in the AMS HT on the left.
        let slots = [spool(0, 3, side: 2, "161616FF"), spool(128, 0, side: 1, "FFFFFFFF")]
        XCTAssertEqual(Box.units(slots, side: 2), [.init(id: 0, colors: [nil, nil, nil, "#161616FF"])])
        XCTAssertEqual(Box.units(slots, side: 1), [.init(id: 128, colors: ["#FFFFFFFF"])])
        XCTAssertEqual(Box.units([], side: 1), [])
    }
}
