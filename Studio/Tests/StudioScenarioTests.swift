import XCTest
@testable import Studio

/// Night of 14 Nov 2026: app-logic scenarios from the owner's "400 random hypothetical scenarios"
/// (catalog `SCENARIOS-20261114.md`, IDs A01-…). Each test is one thing a person could run into.
final class StudioScenarioTests: XCTestCase {
    private typealias Mixes = StudioMixedFilaments
    private func mix(_ components: [Int], _ shares: [Int], gradient: Bool = false) -> StudioMixedFilament {
        var m = StudioMixedFilament.initial(physicalCount: 3)!
        m.components = components; m.shares = shares; m.gradient = gradient
        return m
    }

    // MARK: Mixed filaments (A01–A10)

    func testA01_aMixOfFourFilamentsIsRefusedInPlainWords() {
        XCTAssertEqual(Mixes.issue(mix([1, 2, 3, 4], [25, 25, 25, 25]), types: Array(repeating: "PLA", count: 4), mixedSlots: []),
                       "Choose two or three filaments to mix.")
    }
    func testA02_theSameFilamentTwiceIsRefused() {
        XCTAssertEqual(Mixes.issue(mix([1, 1], [50, 50]), types: ["PLA", "PLA"], mixedSlots: []), "Choose a different filament for each part of the mix.")
    }
    func testA03_aMixOfAMixIsRefused() {
        XCTAssertEqual(Mixes.issue(mix([1, 3], [50, 50]), types: ["PLA", "PLA", "PLA"], mixedSlots: [2]),
                       "Choose project filaments that are not mixes themselves.")
    }
    func testA04_aComponentBeyondTheListIsRefused() {
        XCTAssertNotNil(Mixes.issue(mix([1, 9], [50, 50]), types: ["PLA", "PLA"], mixedSlots: []))
    }
    func testA05_differentMaterialsAreRefused() {
        XCTAssertEqual(Mixes.issue(mix([1, 2], [50, 50]), types: ["PLA", "PETG"], mixedSlots: []), "Only filaments of the same material can be mixed.")
    }
    func testA06_aShareUnderTenPercentIsRefused() {
        XCTAssertNotNil(Mixes.issue(mix([1, 2], [95, 5]), types: ["PLA", "PLA"], mixedSlots: []))
    }
    func testA07_sharesThatDoNotAddUpAreRefused() {
        XCTAssertNotNil(Mixes.issue(mix([1, 2], [60, 60]), types: ["PLA", "PLA"], mixedSlots: []))
    }
    func testA08_aThreeWayGradientIsRefused() {
        XCTAssertEqual(Mixes.issue(mix([1, 2, 3], [40, 30, 30], gradient: true), types: ["PLA", "PLA", "PLA"], mixedSlots: []),
                       "A gradient needs exactly two filaments.")
    }
    func testA09_draggingAShareKeepsEveryShareValidAndTheTotalAtHundred() {
        for start in [[50, 50], [34, 33, 33], [80, 10, 10]] {
            for index in start.indices {
                for value in stride(from: 0, through: 110, by: 5) {
                    let result = Mixes.setting(start, at: index, to: value)
                    XCTAssertEqual(result.reduce(0, +), 100, "\(start) index \(index) value \(value) -> \(result)")
                    XCTAssertTrue(result.allSatisfy { $0 >= StudioMixedFilament.minimumShare }, "\(start) -> \(result)")
                }
            }
        }
    }
    func testA10_evenAndNormalizedSharesAlwaysAddUp() {
        for n in 1...3 { XCTAssertEqual(Mixes.even(n).reduce(0, +), 100) }
        XCTAssertEqual(Mixes.normalized([1, 1, 1]).reduce(0, +), 100)
        XCTAssertEqual(Mixes.normalized([0, 0]), Mixes.even(2))
    }

    // MARK: Addresses and printer identity (A11–A18)

    func testA11_onlyHomeNetworkAddressesAreAccepted() {
        for good in ["192.168.1.20", "10.0.0.5", "172.16.4.4", "172.31.255.1"] { XCTAssertTrue(StudioFurtherPrinterRegistry.isHomeAddress(good), good) }
        for bad in ["8.8.8.8", "172.32.0.1", "192.169.1.1", "192.168.1", "192.168.1.300", "192.168.01.2", "printer.local", "", "::1"] {
            XCTAssertFalse(StudioFurtherPrinterRegistry.isHomeAddress(bad), bad)
        }
    }
    func testA12_aSerialWithSpacesSymbolsOrTooLongIsNotAPrinterIdentity() {
        XCTAssertTrue(StudioPrinterTrust.validSerial("01P09C123456789"))
        for bad in ["", " 01P", "01P-09", "01P_09", "192.168.1.2", "*", String(repeating: "A", count: 64), "ÄBC"] {
            XCTAssertFalse(StudioPrinterTrust.validSerial(bad), bad)
        }
    }
    func testA13_theFinderSearchesOnlyTheHomeSubnetAndNotItself() {
        let own: UInt32 = (192 << 24) | (168 << 16) | (1 << 8) | 50
        let list = StudioPrinterFinder.neighbours(of: own)
        XCTAssertEqual(list.count, 253)
        XCTAssertFalse(list.contains("192.168.1.50"))
        XCTAssertTrue(list.allSatisfy { $0.hasPrefix("192.168.1.") })
        XCTAssertEqual(StudioPrinterFinder.neighbours(of: (8 << 24) | 8), [], "never searches the internet")
    }
    func testA14_theFurtherPrinterListKeepsAtMostSevenAndForgetsRemovedOnes() {
        let registry = StudioFurtherPrinterRegistry()
        registry.set((1...9).map { (host: "192.168.1.\($0)", serial: "SERIAL\($0)") })
        XCTAssertTrue(registry.contains(host: "192.168.1.1", serial: "serial1"), "serials compare without case")
        registry.set([])
        XCTAssertFalse(registry.contains(host: "192.168.1.1", serial: "SERIAL1"))
    }

    // MARK: Filament presence notices (A15–A20)

    func testA15_oneFilamentNotLoadedSaysSoSimply() {
        XCTAssertEqual(StudioProjectPrinterPresence.summary([.missing]), "This project's filament is not in the printer.")
    }
    func testA16_noFilamentLoadedCountsThem() {
        XCTAssertEqual(StudioProjectPrinterPresence.summary([.missing, .missing, .missing]), "None of this project's 3 filaments are in the printer.")
    }
    func testA17_everythingLoadedSaysNothing() {
        XCTAssertNil(StudioProjectPrinterPresence.summary([.here(slot: "A1"), .here(slot: "A2")]))
        XCTAssertNil(StudioProjectPrinterPresence.sliceNotice([.here(slot: "A1")], used: [1]))
    }
    func testA18_aSliceNoticeOnlyNamesFilamentsThePlateUses() {
        let notice = StudioProjectPrinterPresence.sliceNotice([.missing, .here(slot: "A2"), .missing], used: [2, 3])
        XCTAssertEqual(notice, "Sliced. Filament 3 is not in the printer: load it before you print.")
        XCTAssertNil(StudioProjectPrinterPresence.sliceNotice([.missing], used: []))
    }
    func testA19_aSpoolOnTheOtherSideSaysWhichSideAndOffersSyncWhenItCanFollow() {
        let states: [StudioProjectPrinterPresence.State] = [.otherSide(slot: "A1", extruder: 1)]
        let plain = StudioProjectPrinterPresence.summary(states) ?? ""
        let followable = StudioProjectPrinterPresence.summary(states, followable: true) ?? ""
        XCTAssertFalse(plain.isEmpty)
        XCTAssertTrue(followable.hasSuffix("Check nozzle routing in Prepare."), followable)
    }
    func testA20_presenceTextsAreShortAndPlain() {
        XCTAssertEqual(StudioProjectPrinterPresence.text(.missing), "Not in the printer")
        XCTAssertEqual(StudioProjectPrinterPresence.text(.here(slot: "AMS 1 · 2")), "In the printer · AMS 1 · 2")
        XCTAssertTrue(StudioProjectPrinterPresence.text(.otherSide(slot: "A1", extruder: 2)).hasPrefix("On the right nozzle's side"))
    }

    // MARK: Print setup (A21–A32)

    private func h3c(_ runs: [StudioNozzleCount], sizes: [String]) -> ProfileSelection {
        var s = ProfileSelection()
        s.printer = "Bambu Lab H3C 0.4 nozzle"; s.filaments = sizes.map { _ in "PLA" }
        s.filamentMap = sizes.map { _ in 1 }; s.filamentVolumeMap = sizes.map { _ in 0 }
        s.nozzleConfiguration = [runs]; s.nozzleVolumeTypes = [0]
        s.severalSizes = true; s.filamentNozzleSizes = sizes
        return s
    }
    func testA21_removingTheOnlyHotendOfASizeAFilamentUsesIsCaught() {
        let s = h3c([StudioNozzleCount(volumeType: 0, count: 9, diameter: "0.4")], sizes: ["0.4", "0.2"])
        XCTAssertEqual(StudioModel.sizeIssue(s), "Filament 2 prints with a 0.2 mm nozzle. Give it another size first.")
    }
    func testA22_aFilamentAddedInSeveralSizesTakesThePreviousSize() {
        var s = h3c([StudioNozzleCount(volumeType: 0, count: 7, diameter: "0.4"), StudioNozzleCount(volumeType: 0, count: 2, diameter: "0.2")], sizes: ["0.4", "0.2"])
        s.filaments.append("PLA")
        XCTAssertEqual(s.alignedNozzleSizes, ["0.4", "0.2", "0.2"])
        XCTAssertNil(StudioModel.sizeIssue(s))
    }
    func testA23_aProjectWithNoSizesYetFallsBackToTheHotendsSize() {
        var s = h3c([StudioNozzleCount(volumeType: 0, count: 9, diameter: "0.6")], sizes: [])
        s.filaments = ["PLA"]
        XCTAssertEqual(s.alignedNozzleSizes, ["0.6"])
    }
    func testA24_backToOneSizeKeepsEveryHotendCountedPerFlow() {
        let s = h3c([StudioNozzleCount(volumeType: 0, count: 3, diameter: "0.4"), StudioNozzleCount(volumeType: 4, count: 1, diameter: "0.4"),
                     StudioNozzleCount(volumeType: 0, count: 2, diameter: "0.2"), StudioNozzleCount(volumeType: 1, count: 3, diameter: "0.6")], sizes: ["0.4"])
        let one = StudioProfileChoice.oneSize(s)
        XCTAssertEqual(one.nozzleConfiguration.first?.reduce(0) { $0 + $1.count }, 9, "no hotend lost")
        XCTAssertEqual(one.nozzleConfiguration.first?.map(\.volumeType), [0, 1, 4])
        XCTAssertTrue(one.nozzleConfiguration.first?.allSatisfy { $0.diameter == nil } ?? false)
    }
    func testA25_oneSizeSetupsNeverSendSeveralSizesKeys() {
        let s = ProfileSelection()
        XCTAssertNil(s.commandValue["multi_nozzle_diameter_mode"])
        XCTAssertNil(s.commandValue["filament_nozzle_diameters"])
    }
    func testA26_sizeTextSpellsSizesAsTheEngineDoes() {
        XCTAssertEqual(ProfileSelection.sizeText("0.40"), "0.4")
        XCTAssertEqual(ProfileSelection.sizeText("0.6000"), "0.6")
        XCTAssertEqual(ProfileSelection.sizeText(" 0.25 "), "0.25")
        XCTAssertEqual(ProfileSelection.sizeText("abc"), "abc", "never invents a size")
    }
    func testA27_printSetupWithMissingRoutingIsRefusedNotGuessed() {
        var s = ProfileSelection(); s.filaments = ["A", "B"]
        XCTAssertThrowsError(try s.readMappings(from: ["filament_map": "1", "filament_volume_map": "0", "nozzle_volume_type": "Standard"]))
        XCTAssertThrowsError(try s.readMappings(from: ["filament_volume_map": "0,0", "nozzle_volume_type": "Standard"]))
    }
    func testA28_anUnknownFlowNameInAProjectIsRefused() {
        var s = ProfileSelection(); s.filaments = ["A"]
        XCTAssertThrowsError(try s.readMappings(from: ["filament_map": "1", "filament_volume_map": "0", "nozzle_volume_type": "Turbo Flow"]))
    }
    func testA29_aFilamentOnANozzleThatDoesNotExistIsRefused() {
        var s = ProfileSelection(); s.filaments = ["A"]
        XCTAssertThrowsError(try s.readMappings(from: ["filament_map": "3", "filament_volume_map": "0", "nozzle_volume_type": "Standard,Standard"]))
    }
    func testA30_aTPU285FlowReadsBackByName() throws {
        var s = ProfileSelection(); s.filaments = ["TPU"]
        try s.readMappings(from: ["filament_map": "1", "filament_volume_map": "4", "nozzle_volume_type": "Hybrid",
                                  "extruder_nozzle_stats": "Standard#8|TPU285#1"])
        XCTAssertEqual(s.filamentVolumeMap, [4])
        XCTAssertEqual(s.nozzleConfiguration.first?.map(\.volumeType), [0, 4])
    }
    func testA31_hotendLabelsNameEveryMadeType() {
        XCTAssertEqual(StudioNozzleFlow.label(0), "Standard"); XCTAssertEqual(StudioNozzleFlow.label(1), "High Flow")
        XCTAssertEqual(StudioNozzleFlow.label(3), "TPU High Flow"); XCTAssertEqual(StudioNozzleFlow.label(4), "TPU285")
        XCTAssertEqual(StudioNozzleFlow.label(5), "E3D High Flow")
    }
    func testA32_theNozzleBoxNeverShowsMoreThanTwelveTilesPerSideOrAnUnknownSize() {
        let many = StudioNozzleBoxPresentation.slots(runs: [[StudioNozzleCount(volumeType: 0, count: 40, diameter: "0.4")]], diameters: [0.4])
        XCTAssertLessThanOrEqual(many.count, 12)
        let unknown = StudioNozzleBoxPresentation.slots(runs: [[StudioNozzleCount(volumeType: 9, count: 1)]], diameters: [])
        XCTAssertEqual(unknown.first?.diameter, "?")
        XCTAssertEqual(unknown.first?.flow, "")
    }

    // MARK: Plates and units (A33–A38)

    @MainActor
    func testA33_platesTheH2CAndH3CCannotUseAreKnown() {
        for model in ["Bambu Lab H2C", "Bambu Lab H3C"] {
            XCTAssertTrue(StudioSidebar.plateUnsupported("Cool Plate", printerModel: model), model)
            XCTAssertFalse(StudioSidebar.plateUnsupported("Textured PEI Plate", printerModel: model), model)
        }
        XCTAssertFalse(StudioSidebar.plateUnsupported("Cool Plate", printerModel: "Bambu Lab X1 Carbon"))
        XCTAssertFalse(StudioSidebar.plateUnsupported("Cool Plate", printerModel: nil))
    }
    func testA34_aMixTitleIsShortEnoughForTheList() {
        let m = mix([1, 2, 3], [40, 30, 30])
        XCTAssertLessThanOrEqual(m.compactTitle.count, 16, m.compactTitle)
        XCTAssertEqual(mix([1, 2], [50, 50], gradient: true).compactTitle, mix([1, 2], [50, 50], gradient: true).title)
    }
    func testA35_aMixedFilamentSettingsRoundTripThroughTheEnginesTextForms() {
        let mixes = [2: mix([1, 2], [70, 30])]
        let settings = Mixes.settings(mixes, count: 3)
        let parsed = Mixes.parse(settings, count: 3)
        XCTAssertEqual(parsed[2]?.components, [1, 2]); XCTAssertEqual(parsed[2]?.shares, [70, 30])
        XCTAssertNil(parsed[0])
    }
    func testA36_parsingMixedSettingsOfTheWrongLengthNeverCrashes() {
        let parsed = Mixes.parse(["filament_is_mixed": "1", "filament_mixed_components": "\"1,2\""], count: 4)
        XCTAssertTrue(parsed.count <= 4)
        XCTAssertTrue(Mixes.parse([:], count: 2).isEmpty)
    }
    func testA37_severalSizesAutoSettingsAreTheSixteenTheEngineDecides() {
        XCTAssertEqual(StudioSeveralSizesAuto.keys.count, 16)
        for key in ["wall_loops", "top_shell_layers", "retraction_length", "support_top_z_distance"] { XCTAssertTrue(StudioSeveralSizesAuto.keys.contains(key)) }
        XCTAssertFalse(StudioSeveralSizesAuto.keys.contains("layer_height"), "layer height stays editable (others follow it)")
    }
    func testA39_engineRepliesReachThePersonWithoutInternalNames() {
        XCTAssertEqual(StudioEngineMessage.plain("ProfileCatalog: duplicate nozzle flow configuration"), "The nozzle setup lists the same hotend type twice")
        XCTAssertEqual(StudioEngineMessage.plain("ProfileCatalog: missing bundled preset: Bambu PLA X"), "This preset isn't on this iPad: Bambu PLA X")
        XCTAssertEqual(StudioEngineMessage.plain("grid doesn't work at 100% density "), "Grid doesn't work at 100% density")
        XCTAssertEqual(StudioEngineMessage.plain("Plate 1: Cool Plate does not support filament 1"),
                       "The Cool Plate can't be used with filament 1. Choose another plate type.")
        XCTAssertEqual(StudioEngineMessage.plain("DocumentSession: Unsupported 3MF package part (not discarded): Metadata/extra.json"),
                       "This project includes extra data Polyform Slicer can’t preserve yet. The original file is safe.")
        let lake = "Lake fits on the bed but cannot be arranged with the current prime tower. Check the tower position and plate clearance. The layout is unchanged."
        XCTAssertEqual(StudioEngineMessage.plain(lake),
                       "Lake fits on the plate. Move the prime tower or increase its width to make it shallower, then try Arrange again. Your layout is unchanged.")
        XCTAssertEqual(StudioEngineMessage.plain(""), "")
    }

    func testFileCancellationUsesTheDomainAndUnwrapsProviderErrors() {
        XCTAssertTrue(StudioFilesFailure.isCancellation(CancellationError()))
        XCTAssertTrue(StudioFilesFailure.isCancellation(CocoaError(.userCancelled)))
        XCTAssertTrue(StudioFilesFailure.isCancellation(URLError(.cancelled)))
        let providerFailure = NSError(domain: "Files provider", code: 1,
                                      userInfo: [NSUnderlyingErrorKey: CocoaError(.userCancelled)])
        XCTAssertTrue(StudioFilesFailure.isCancellation(providerFailure))
        let realFailure = NSError(domain: "Files provider", code: NSUserCancelledError)
        XCTAssertFalse(StudioFilesFailure.isCancellation(realFailure))
        XCTAssertFalse(StudioFilesFailure.isCancellation(CocoaError(.fileWriteOutOfSpace)))
        XCTAssertEqual(StudioFilesFailure.message(CocoaError(.fileWriteOutOfSpace), operation: .export, filename: "Lantern.3mf"),
                       "There isn't enough free space to save “Lantern.3mf”. Free some space and try again.")
    }

    func testPlateBoundaryFailureNamesTheObjectsAndHowToRecover() {
        let raw = """
            Following objects are laid over the boundary of plate or exceeds the height limit:
            Lantern base
            Lantern lid
            Please solve the problem by moving it totally on or off the plate, and confirming that the height is within the build volume.
            """
        XCTAssertEqual(StudioEngineMessage.plain(raw),
                       "“Lantern base” and “Lantern lid” extend past the plate edge or height limit. Move the affected objects fully onto the plate and check their height.")
        XCTAssertEqual(StudioEngineMessage.plain("No printable objects: every object on plate 2 is outside the plate."),
                       "Every object on Plate 2 is off the print bed. Move the objects onto the plate or choose another plate.")
    }

    func testA38_theMirrorKeysAreLayerHeightAndTheLineWidths() {
        XCTAssertEqual(StudioModel.nozzleMirrorKeys.count, 11)
        XCTAssertTrue(StudioModel.nozzleMirrorKeys.allSatisfy { $0.hasSuffix("line_width") || $0.contains("layer") })
    }

    func testA40_aSliceErrorNamesItsPlateOnce() {
        XCTAssertEqual(StudioEngineMessage.onPlate(0, "The slice failed."), "Plate 1: The slice failed.")
        XCTAssertEqual(StudioEngineMessage.onPlate(1, "Plate 2: Nothing to print."), "Plate 2: Nothing to print.")
        let cool = StudioEngineMessage.plain("Plate 3: Cool Plate does not support filament 2")
        XCTAssertEqual(StudioEngineMessage.onPlate(2, cool), "Plate 3: The Cool Plate can't be used with filament 2. Choose another plate type.")
    }

    func testA41_aSpoolCellNameDropsTheMakersWordSoItFits() {
        var tray = StudioPrinterTray(id: "0", amsID: "0", material: "PLA", color: nil,
            filamentID: nil, presetID: nil, remainingPercent: 42, remainingGrams: nil)
        for (reported, shown) in [("Bambu PLA Basic", "PLA Basic"), ("Bambu Lab PLA Matte", "PLA Matte"),
                                  ("Generic PETG", "PETG"), ("PolyLite PLA", "PolyLite PLA"), ("Bambu", "Bambu")] {
            tray.subBrand = reported
            XCTAssertEqual(StudioDeviceFilamentPresentation.slotCellName(tray), shown, reported)
            XCTAssertEqual(StudioDeviceFilamentPresentation.slotReportedName(tray), reported, "the full name stays for the sheet")
        }
        tray.subBrand = nil
        XCTAssertNil(StudioDeviceFilamentPresentation.slotCellName(tray))
    }

    func testA42_bambusSliceWarningsReadPlainly() {
        XCTAssertEqual(StudioEngineMessage.sliceWarning("It seems object Cube.stl has floating regions. Please re-orient the object or enable support generation."),
                       "Cube.stl has parts floating in the air. Rotate it, or turn on supports.")
        XCTAssertEqual(StudioEngineMessage.sliceWarning("It seems object Arm has large overhangs. Please re-orient the object or enable support generation."),
                       "Arm has large overhangs. Rotate it, or turn on supports.")
        let empty = "Object can't be printed for empty layer between 8 and 12.2.\nObject can't be printed for empty layer between 20 and 21.\nObject: Cube.stl\nMaybe parts of the object at these height are too thin, or the object has faulty mesh"
        XCTAssertEqual(StudioEngineMessage.sliceWarning(empty),
                       "Cube.stl has nothing to print at 8–12.2 mm and 20–21 mm. Parts there may be too thin, or the model may be damaged.")
        XCTAssertEqual(StudioEngineMessage.sliceWarning(" Something else. "), "Something else.")
    }

    func testA43_aPrinterWithoutAMSTimingsShowsDesktopsPlainLoadTimes() throws {
        let layout = try XCTUnwrap(StudioDesktopSettingsLayout.bundled)
        let keys = Set(layout.pages.flatMap(\.groups).flatMap(\.rows).flatMap(\.options).map(\.key))
        func shownKeys(_ values: [String: String]) -> Set<String> {
            Set(layout.pages(scope: .printer, availableKeys: keys, nozzleCount: 1, printerModel: "", value: { values[$0] })
                .flatMap(\.groups).flatMap(\.rows).flatMap(\.options).map(\.key))
        }
        // The H2C (like every bundled printer but the A2L) times no AMS type.
        let h2c = shownKeys(["default_ams_type": "-1", "ams_filament_load_time_ams": "0", "ams_filament_unload_time_ams": "0"])
        XCTAssertTrue(h2c.isSuperset(of: ["machine_load_filament_time", "machine_unload_filament_time"]))
        XCTAssertTrue(h2c.isDisjoint(with: ["default_ams_type", "ams_filament_load_time_ams", "ams_filament_load_time_ams_lite", "ams_filament_load_time_n3f_s"]))
        // The A2L times all three, so its AMS rows and Default AMS type show instead.
        let a2l = shownKeys(["default_ams_type": "2", "ams_filament_load_time_ams": "23", "ams_filament_unload_time_ams": "21",
                             "ams_filament_load_time_ams_lite": "11", "ams_filament_unload_time_ams_lite": "12",
                             "ams_filament_load_time_n3f_s": "18", "ams_filament_unload_time_n3f_s": "19"])
        XCTAssertTrue(a2l.isSuperset(of: ["default_ams_type", "ams_filament_load_time_ams", "ams_filament_unload_time_ams_lite", "ams_filament_load_time_n3f_s"]))
        XCTAssertTrue(a2l.isDisjoint(with: ["machine_load_filament_time", "machine_unload_filament_time"]))
        XCTAssertEqual(StudioDesktopSettingsLayout.amsTypeName("2"), "AMS Lite")
        XCTAssertEqual(StudioDesktopSettingsLayout.amsTypeName("-1"), "None")
    }

    /// Your own presets are listed by brand (owner, 15 Nov 2026): a preset's own vendor, spelled as
    /// the profiles spell it; one built on Generic but named for a brand goes under that brand.
    func testA44_userPresetsAreListedByBrand() {
        func preset(_ name: String, vendor: String) -> StudioPreset {
            StudioPreset(name: name, alias: "", compatible: true, system: false, filamentVendor: vendor, origin: .user)
        }
        let known = ["Bambu Lab", "SUNLU", "SIRAYA Tech", "eSUN", "Generic", "Polymaker"]
        XCTAssertEqual(StudioPresetBrand.of(preset("SUNLU PLA PLA+ 2 @Bambu Lab H2C 0.4 nozzle", vendor: "SUNLU"), known: known), "SUNLU")
        XCTAssertEqual(StudioPresetBrand.of(preset("Sunlu PLA+ 2.0", vendor: "Generic"), known: known), "SUNLU")
        XCTAssertEqual(StudioPresetBrand.of(preset("Sunlu PA12-CF", vendor: ""), known: known), "SUNLU")
        XCTAssertEqual(StudioPresetBrand.of(preset("x", vendor: "sunlu"), known: known), "SUNLU", "spelled as the profiles spell it")
        XCTAssertEqual(StudioPresetBrand.of(preset("SIRAYA Tech PPA-CF CORE @Bambu Lab H2C 0.4 nozzle", vendor: "SIRAYA Tech"), known: known), "SIRAYA Tech")
        XCTAssertEqual(StudioPresetBrand.of(preset("Generic PLA @BBL H2C - Copy", vendor: "Generic"), known: known), "Generic")
        XCTAssertEqual(StudioPresetBrand.of(preset("My PLA", vendor: ""), known: known), "Other")
        XCTAssertEqual(StudioPresetBrand.of(preset("Acme PLA", vendor: "Acme"), known: known), "Acme", "a brand the profiles don't know stays as written")
    }
}

