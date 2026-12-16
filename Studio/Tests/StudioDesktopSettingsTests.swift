import XCTest
@testable import Studio

final class StudioDesktopSettingsTests: XCTestCase {
    func testDesktopProcessPageAndRowOrder() throws {
        let layout = try XCTUnwrap(StudioDesktopSettingsLayout.bundled)
        let pages = layout.pages.filter { $0.scope == "process" && !$0.fallback }
        XCTAssertEqual(pages.map(\.title), ["Quality", "Strength", "Speed", "Support", "Others"])
        XCTAssertEqual(pages.first?.groups.map(\.title), ["Layer height", "Line width", "Seam", "Precision", "Ironing", "Wall generator", "Advanced"])
        XCTAssertEqual(pages.first?.groups.first?.rows.flatMap(\.options).map(\.key),
                       ["layer_height", "initial_layer_print_height", "enable_mixed_color_sublayer"])
        XCTAssertEqual(pages.first?.groups.dropFirst().first?.rows.first?.label, "Default")
    }

    func testPaintAndEmbeddedSeamAppearBesideTheirRelatedProcessOptions() throws {
        let layout = try XCTUnwrap(StudioDesktopSettingsLayout.bundled)
        let groups = layout.pages.filter { $0.scope == "process" && !$0.fallback }.flatMap(\.groups)
        for (id, previous, key) in [
            ("process.quality.seam", "seam_placement_away_from_overhangs", "seam_embedded_headroom"),
            ("process.strength.top-bottom-shells", "bottom_color_penetration_layers", "cross_part_color_penetration")
        ] {
            let group = try XCTUnwrap(groups.first { $0.id == id })
            let keys = group.rows.flatMap(\.options).map(\.key)
            XCTAssertEqual(try XCTUnwrap(keys.firstIndex(of: key)), try XCTUnwrap(keys.firstIndex(of: previous)) + 1)
        }
    }

    func testTheSourceMisspellingOfBedAdhesionIsCorrectedForDisplayOnly() throws {
        let layout = try XCTUnwrap(StudioDesktopSettingsLayout.bundled)
        let group = try XCTUnwrap(layout.pages.flatMap(\.groups).first { $0.id == "process.others.bed-adhension" })
        XCTAssertEqual(group.title, "Bed adhesion")
        XCTAssertFalse(layout.pages.flatMap(\.groups).contains { $0.title.contains("adhension") })
        XCTAssertEqual(StudioSettingsGroupIcon.symbol(for: group.title), "square.bottomhalf.filled")
    }

    func testFilamentTemperatureRowsKeepDesktopPairsAndOrder() throws {
        let layout = try XCTUnwrap(StudioDesktopSettingsLayout.bundled)
        let page = try XCTUnwrap(layout.pages.first { $0.id == "filament.filament" })
        let group = try XCTUnwrap(page.groups.first { $0.title == "Print temperature" })
        XCTAssertEqual(group.rows.map(\.label), ["Chamber temperature", "Bambu Cool Plate SuperTack", "Cool Plate", "Engineering Plate", "Smooth PEI Plate / High Temp Plate", "Textured PEI Plate", "Nozzle"])
        for row in group.rows.dropFirst() {
            XCTAssertEqual(row.options.map(\.label), ["Initial layer", "Other layers"])
            XCTAssertTrue(row.options.first!.key.hasSuffix("_initial_layer"))
            XCTAssertTrue(row.options.allSatisfy { $0.unit == "°C" })
        }
        XCTAssertEqual(layout.pages.filter { $0.scope == "filament" && !$0.fallback }.map(\.title),
                       ["Filament", "Cooling", "Setting Overrides", "Advanced", "Notes", "Multi Filament"])
    }

    func testH2CUsesSourceExtruderTitlesAndPreservesPrinterPageOrder() throws {
        let layout = try XCTUnwrap(StudioDesktopSettingsLayout.bundled)
        let keys = Set(layout.pages.flatMap(\.groups).flatMap(\.rows).flatMap(\.options).map(\.key))
        let pages = layout.pages(scope: .printer, availableKeys: keys, nozzleCount: 2, printerModel: "Bambu Lab H2C")
            .filter { !$0.fallback }
        XCTAssertEqual(pages.map(\.title), ["Basic information", "Machine gcode", "Motion ability", "Left Extruder", "Right Extruder", "Notes"])
        XCTAssertEqual(pages.compactMap(\.extruderIndex), [0, 1])
        XCTAssertEqual(Set(pages.map(\.id)).count, pages.count)
    }

    func testManifestKeepsUnmappedKeysReachableWithoutCallingThemDesktopRows() throws {
        let layout = try XCTUnwrap(StudioDesktopSettingsLayout.bundled)
        let keys = Set(layout.pages.flatMap(\.groups).flatMap(\.rows).flatMap(\.options).map(\.key))
        XCTAssertEqual(keys.count, 659)
        XCTAssertTrue(layout.pages.filter(\.fallback).allSatisfy { $0.title == "Additional settings" })
        XCTAssertTrue(layout.pages.filter(\.fallback).flatMap(\.groups).flatMap(\.rows).allSatisfy(\.fallback))
        for page in layout.pages {
            XCTAssertEqual(Set(page.groups.map(\.id)).count, page.groups.count)
            for group in page.groups { XCTAssertEqual(Set(group.rows.map(\.id)).count, group.rows.count) }
        }
    }
}
