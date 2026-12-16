import XCTest
@testable import Studio

/// The local spool inventory (Filament Manager phase 1): RFID recognition with the tray_uuid kept
/// only as a hash, Bambu's matching and mount rules, the remaining-amount precedence, and a file
/// that is never overwritten when it can't be read. Synthetic reports only.
@MainActor final class StudioSpoolInventoryTests: XCTestCase {
    static let printer = StudioRemotePrintPolicy.printerSerialSHA256("STUDIOTEST0001")
    static let otherPrinter = StudioRemotePrintPolicy.printerSerialSHA256("STUDIOTEST0002")
    static let uuid = "0123456789ABCDEF0123456789ABCDEF"
    static let gatedTag = "A1B2C3D4E5F60108"

    static func rfidTray(id: String = "0", tag: String = gatedTag, uuid: String = uuid, remain: Int = 82,
                         grams: Int? = nil, state: Int? = nil) -> [String: Any] {
        var tray: [String: Any] = ["id": id, "tag_uid": tag, "tray_uuid": uuid, "tray_info_idx": "GFA00", "setting_id": "GFSA00",
                                   "tray_type": "PLA", "tray_sub_brands": "PLA Basic", "tray_color": "FFFFFFFF", "cols": ["FFFFFFFF"],
                                   "ctype": 2, "remain": remain, "tray_weight": "1000"]
        if let grams { tray["remain_g"] = grams }
        if let state { tray["state"] = state }
        return tray
    }

    static func thirdPartyTray(id: String = "2", filament: String = "GFG99", color: String = "F98C36FF") -> [String: Any] {
        ["id": id, "tag_uid": "0000000000000000", "tray_info_idx": filament, "setting_id": "", "tray_type": "PETG",
         "tray_color": color, "cols": [color], "remain": -1]
    }

    /// One full H2C-style report: AMS 2 Pro "0" with the given trays, plus optional external spools.
    static func snapshot(_ trays: [[String: Any]], exist: String = "f", reading: String = "0", detection: Bool = true,
                         external: [[String: Any]]? = nil, extra: [String: Any] = [:]) throws -> StudioPrinterSnapshot {
        var print: [String: Any] = ["command": "push_status", "msg": 0, "printer_type": "O1C2", "gcode_state": "IDLE",
            "ams": ["ams_exist_bits": "1", "tray_exist_bits": exist, "tray_reading_bits": reading, "calibrate_remain_flag": detection,
                    "ams": [["id": "0", "info": "40000003", "tray": trays]]] as [String: Any]]
        if let external { print["vir_slot"] = external }
        for (key, value) in extra { print[key] = value }
        var reducer = StudioPrinterTelemetryReducer()
        let data = try JSONSerialization.data(withJSONObject: ["print": print])
        return try XCTUnwrap(reducer.consume(data))
    }

    private func temporaryURL() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StudioSpoolTests-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("StudioSpools/spools.json")
    }

    private let A1 = StudioFilamentSlot(amsID: 0, slotID: 0)
    private let A2 = StudioFilamentSlot(amsID: 0, slotID: 1)
    private let A3 = StudioFilamentSlot(amsID: 0, slotID: 2)
    private let A4 = StudioFilamentSlot(amsID: 0, slotID: 3)

    // MARK: RFID recognition and privacy

    func testRFIDTrayCreatesOneSpoolAndTheFileHoldsNoRawTag() throws {
        let url = try temporaryURL()
        let inventory = StudioSpoolInventory(url: url)
        let report = try Self.snapshot([Self.rfidTray()])
        XCTAssertNotNil(report.ams[0].trays[0].tagDigest)
        inventory.observe(report, printerSHA256: Self.printer)
        inventory.observe(report, printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.count, 1, "The same tray seen twice is one spool")
        let spool = try XCTUnwrap(inventory.spools.first)
        XCTAssertTrue(spool.isRFID)
        XCTAssertEqual(spool.mount?.slot, A1)
        XCTAssertEqual(spool.name, "Bambu Lab PLA Basic")
        XCTAssertEqual(spool.remainingGrams, 820, "Weight × qualified percentage")
        XCTAssertFalse(spool.measured, "A percentage copy is an estimate")
        let text = try XCTUnwrap(String(data: Data(contentsOf: url), encoding: .utf8))
        for raw in [Self.uuid, Self.uuid.lowercased(), Self.gatedTag, "STUDIOTEST0001"] {
            XCTAssertFalse(text.contains(raw), "The file never holds " + raw)
        }
        XCTAssertTrue(text.contains(Self.printer), "Printers appear only as the serial's SHA-256")
    }

    func testTwoTagsWithTheSameTrayUUIDAreOneSpool() throws {
        let inventory = StudioSpoolInventory(url: nil)
        inventory.observe(try Self.snapshot([Self.rfidTray(id: "0", tag: "A1B2C3D4E5F60108")]), printerSHA256: Self.printer)
        // The same spool's other tag, read in the next slot.
        inventory.observe(try Self.snapshot([Self.thirdPartyTray(id: "0"), Self.rfidTray(id: "1", tag: "FFEEDDCCBBAA0199")]),
                          printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.filter(\.isRFID).count, 1)
        XCTAssertEqual(inventory.spools.first?.mount?.slot, A2, "Moved with the spool, not duplicated")
    }

    func testAnAllZeroUUIDOrATagFailingTheGateGivesNoDigest() throws {
        XCTAssertNil(StudioSpoolMatching.tagDigest(tagUID: "A1B2C3D4E5F60708", trayUUID: Self.uuid), "\"07\" fails Bambu's \"01\" gate")
        XCTAssertNil(StudioSpoolMatching.tagDigest(tagUID: Self.gatedTag, trayUUID: String(repeating: "0", count: 32)))
        XCTAssertNil(StudioSpoolMatching.tagDigest(tagUID: Self.gatedTag, trayUUID: ""))
        XCTAssertNil(StudioSpoolMatching.tagDigest(tagUID: "A1B2C3D4E5F601", trayUUID: Self.uuid), "16 characters")
        XCTAssertEqual(StudioSpoolMatching.tagDigest(tagUID: Self.gatedTag, trayUUID: Self.uuid.lowercased()),
                       StudioSpoolMatching.tagDigest(tagUID: Self.gatedTag, trayUUID: Self.uuid), "Case does not make a new spool")
        let report = try Self.snapshot([Self.rfidTray(id: "0", tag: "A1B2C3D4E5F60708"),
                                        Self.rfidTray(id: "1", uuid: String(repeating: "0", count: 32))])
        XCTAssertNil(report.ams[0].trays[0].tagDigest)
        XCTAssertNil(report.ams[0].trays[1].tagDigest)
        let inventory = StudioSpoolInventory(url: nil)
        inventory.observe(report, printerSHA256: Self.printer)
        XCTAssertTrue(inventory.spools.isEmpty, "Without a digest nothing is created")
    }

    // MARK: Remaining precedence

    func testPrinterGramsBeatThePercent() throws {
        let inventory = StudioSpoolInventory(url: nil)
        inventory.observe(try Self.snapshot([Self.rfidTray(remain: 82, grams: 640)]), printerSHA256: Self.printer)
        let spool = try XCTUnwrap(inventory.spools.first)
        XCTAssertEqual(spool.remainingGrams, 640)
        XCTAssertTrue(spool.measured)
        XCTAssertEqual(spool.amount.text, "640 g", "The printer's own grams read exactly")
    }

    func testRFIDPercentTimesWeightIsCopiedAndNeverDeducted() throws {
        let inventory = StudioSpoolInventory(url: nil)
        let report = try Self.snapshot([Self.rfidTray(remain: 50)])
        inventory.observe(report, printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.amount.text, "≈500 g")
        let filament = StudioBridgePrintFilament(index: 0, presetName: "Bambu PLA Basic", material: "PLA", filamentID: "GFA00",
            color: "#FFFFFF", extruder: 2,
            slot: .init(amsID: 0, slotID: 0, material: "PLA", color: "#FFFFFF", filamentID: "GFA00", extruder: 2))
        let usage = inventory.plan(jobID: UUID(), printerSHA256: Self.printer, filaments: [filament], usedGrams: [0: 120], snapshot: report)
        XCTAssertEqual(usage.lines.count, 1)
        XCTAssertNil(usage.lines[0].spoolID, "The printer measures this slot, so Studio never charges it")
    }

    func testPrinterValuesBeyondAnySpoolAreNotCopiedAndNothingTraps() throws {
        let inventory = StudioSpoolInventory(url: nil)
        var huge = Self.rfidTray(remain: 82)
        huge["remain_g"] = 1e19; huge["tray_weight"] = "1e19"
        inventory.observe(try Self.snapshot([huge]), printerSHA256: Self.printer)
        let spool = try XCTUnwrap(inventory.spools.first)
        XCTAssertEqual(spool.fullGrams, StudioSpoolMatching.defaultFullGrams, "A malformed weight is no weight")
        XCTAssertLessThanOrEqual(spool.remainingGrams, StudioSpoolInventory.maximumGrams)
        XCTAssertFalse(spool.measured, "A malformed remain_g is not the printer's grams")
        // A sane report, then a malformed one: the sane value stays.
        inventory.observe(try Self.snapshot([Self.rfidTray(remain: 82, grams: 640)]), printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.remainingGrams, 640)
        inventory.observe(try Self.snapshot([huge]), printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.remainingGrams, 640)
        // Values read back from an older file are drawn without trapping.
        XCTAssertEqual(StudioSpoolAmount(grams: 1e19, exact: false, fraction: nil).text, "≈100000 g")
        XCTAssertEqual(StudioSpoolAmount(grams: .infinity, exact: true, fraction: nil).text, "Unknown")
        XCTAssertEqual(StudioGramsRow.format(-1e300), "0")
        XCTAssertEqual(StudioGramsRow.format(.nan), "0")
    }

    func testNothingUpdatesWhileReadingOrWhileTheAmountIsBeingFetched() throws {
        let inventory = StudioSpoolInventory(url: nil)
        inventory.observe(try Self.snapshot([Self.rfidTray(remain: 82)]), printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.remainingGrams, 820)
        inventory.observe(try Self.snapshot([Self.rfidTray(remain: 70)], reading: "1"), printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.remainingGrams, 820, "Tag being read")
        inventory.observe(try Self.snapshot([Self.rfidTray(remain: 70, state: 1 << 5)]), printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.remainingGrams, 820, "Fetch status 1: refreshing")
        inventory.observe(try Self.snapshot([Self.rfidTray(remain: 70, state: 4 << 5)]), printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.remainingGrams, 820, "Fetch status 4: initialising")
        inventory.observe(try Self.snapshot([Self.rfidTray(remain: 70, state: 2 << 5)]), printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.remainingGrams, 700, "Done or another status: copied")
    }

    // MARK: Mount rules

    func testUnmountAfterFiveEmptyReportsAndNotAfterFour() throws {
        let inventory = StudioSpoolInventory(url: nil)
        inventory.observe(try Self.snapshot([Self.rfidTray()]), printerSHA256: Self.printer)
        let empty = try Self.snapshot([Self.rfidTray()], exist: "0")
        for _ in 0..<4 { inventory.observe(empty, printerSHA256: Self.printer) }
        XCTAssertEqual(inventory.spools.first?.mount?.slot, A1, "Held for four empty reports")
        inventory.observe(empty, printerSHA256: Self.printer)
        XCTAssertNil(inventory.spools.first?.mount, "Gone after the fifth")
        XCTAssertEqual(inventory.spools.first?.lastMount?.slot, A1, "Where it was is remembered")
        // Back in the slot: the tag mounts it again, with the count reset.
        inventory.observe(try Self.snapshot([Self.rfidTray()]), printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.mount?.missingReports, 0)
    }

    func testAnEmptyReportBetweenFullOnesResetsTheHold() throws {
        let inventory = StudioSpoolInventory(url: nil)
        inventory.observe(try Self.snapshot([Self.rfidTray()]), printerSHA256: Self.printer)
        let empty = try Self.snapshot([Self.rfidTray()], exist: "0")
        for _ in 0..<4 { inventory.observe(empty, printerSHA256: Self.printer) }
        inventory.observe(try Self.snapshot([Self.rfidTray()]), printerSHA256: Self.printer)
        for _ in 0..<4 { inventory.observe(empty, printerSHA256: Self.printer) }
        XCTAssertNotNil(inventory.spools.first?.mount, "Four, a present report, four more: never five in a row")
    }

    func testAnExternalBindingSurvivesWithNoSensor() throws {
        let inventory = StudioSpoolInventory(url: nil)
        let left: [String: Any] = ["id": "254", "tag_uid": "0000000000000000", "tray_info_idx": "GFU99", "tray_type": "TPU",
                                   "tray_color": "0ACC38FF", "remain": 0]
        let report = try Self.snapshot([], external: [left])
        let slot = try XCTUnwrap(StudioFilamentSlot(external: report.externalSpools[0]))
        let spool = try XCTUnwrap(inventory.add(.init(tray: report.externalSpools[0]), mountOn: slot, printerSHA256: Self.printer,
                                                tray: report.externalSpools[0]))
        for _ in 0..<10 { inventory.observe(report, printerSHA256: Self.printer) }
        XCTAssertEqual(inventory.spool(spool.id)?.mount?.slot, slot, "No presence sensor: reports alone never unbind it")
        var changed = left; changed["tray_info_idx"] = "GFL99"; changed["tray_type"] = "PLA"
        inventory.observe(try Self.snapshot([], external: [changed]), printerSHA256: Self.printer)
        XCTAssertNil(inventory.spool(spool.id)?.mount, "A filament change on the holder unbinds it")
    }

    func testAPutBackIsOnlyForTheSpoolThatLeftWhenItsSlotStayedEmpty() throws {
        let inventory = StudioSpoolInventory(url: nil)
        let present = try Self.snapshot([Self.thirdPartyTray(id: "2")])
        let empty = try Self.snapshot([Self.thirdPartyTray(id: "2")], exist: "0")
        let tray = present.ams[0].trays[0]
        let draft = StudioSpoolDraft(tray: tray)
        // A spool on the shelf with the slot's filament and colour, never in the slot: never bound by itself.
        let shelf = try XCTUnwrap(inventory.add(draft))
        for _ in 0..<3 { inventory.observe(present, printerSHA256: Self.printer) }
        XCTAssertNil(inventory.spool(shelf.id)?.mount, "A spool that was never in the slot is the owner's to bind")
        // The owner's spool leaves the emptied slot after five reports...
        let bound = try XCTUnwrap(inventory.add(draft, mountOn: A3, printerSHA256: Self.printer, tray: tray))
        for _ in 0..<5 { inventory.observe(empty, printerSHA256: Self.printer) }
        XCTAssertNil(inventory.spool(bound.id)?.mount)
        XCTAssertEqual(inventory.spool(bound.id)?.lastMount?.leftEmpty, true)
        // ...and goes back when the slot reports its filament and colour again; the shelf spool doesn't.
        inventory.observe(present, printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spool(bound.id)?.mount?.slot, A3, "Put back")
        XCTAssertNil(inventory.spool(shelf.id)?.mount)
        // Emptied again, then the slot comes back with another colour: another spool, so nothing is put back.
        for _ in 0..<5 { inventory.observe(empty, printerSHA256: Self.printer) }
        inventory.observe(try Self.snapshot([Self.thirdPartyTray(id: "2", color: "000000FF")]), printerSHA256: Self.printer)
        XCTAssertNil(inventory.spool(bound.id)?.mount)
        XCTAssertNil(inventory.spool(shelf.id)?.mount)
    }

    func testDontTrackThisSlotStaysUntracked() throws {
        let inventory = StudioSpoolInventory(url: nil)
        let present = try Self.snapshot([Self.thirdPartyTray(id: "2")])
        let tray = present.ams[0].trays[0]
        let spool = try XCTUnwrap(inventory.add(.init(tray: tray), mountOn: A3, printerSHA256: Self.printer, tray: tray))
        XCTAssertTrue(inventory.untrack(A3, printerSHA256: Self.printer))
        for _ in 0..<6 { inventory.observe(present, printerSHA256: Self.printer) }
        XCTAssertNil(inventory.spool(on: A3, printerSHA256: Self.printer), "The owner's choice holds while the slot keeps reporting")
        XCTAssertNil(inventory.spool(spool.id)?.mount)
        // A spool that left the slot empty earlier doesn't come back once the owner has untracked the slot.
        let empty = try Self.snapshot([Self.thirdPartyTray(id: "2")], exist: "0")
        XCTAssertTrue(inventory.mount(spool.id, on: A3, printerSHA256: Self.printer, tray: tray))
        for _ in 0..<5 { inventory.observe(empty, printerSHA256: Self.printer) }
        let other = try XCTUnwrap(inventory.add(.init(tray: tray), mountOn: A3, printerSHA256: Self.printer, tray: tray))
        XCTAssertTrue(inventory.untrack(A3, printerSHA256: Self.printer))
        for _ in 0..<3 { inventory.observe(present, printerSHA256: Self.printer) }
        XCTAssertNil(inventory.spool(on: A3, printerSHA256: Self.printer))
        XCTAssertNil(inventory.spool(other.id)?.mount)
    }

    func testMountingElsewhereReleasesTheOldSlotAndTheSlotsPreviousSpool() throws {
        let inventory = StudioSpoolInventory(url: nil)
        let report = try Self.snapshot([Self.thirdPartyTray(id: "2"), Self.thirdPartyTray(id: "3", filament: "GFL99", color: "161616FF")])
        let moving = try XCTUnwrap(inventory.add(.init(tray: report.ams[0].trays[0]), mountOn: A3, printerSHA256: Self.printer,
                                                 tray: report.ams[0].trays[0]))
        let sitting = try XCTUnwrap(inventory.add(.init(tray: report.ams[0].trays[1]), mountOn: A4, printerSHA256: Self.printer,
                                                  tray: report.ams[0].trays[1]))
        XCTAssertTrue(inventory.mount(moving.id, on: A4, printerSHA256: Self.printer, tray: report.ams[0].trays[1]))
        XCTAssertEqual(inventory.spool(moving.id)?.mount?.slot, A4)
        XCTAssertEqual(inventory.spool(moving.id)?.lastMount?.slot, A3)
        XCTAssertNil(inventory.spool(sitting.id)?.mount, "The slot's previous spool goes back on the shelf")
        XCTAssertNil(inventory.spool(on: A3, printerSHA256: Self.printer), "The old slot is free")
        // The same spool seen on another printer: one mount per spool, the latest wins.
        inventory.mount(moving.id, on: A1, printerSHA256: Self.otherPrinter, tray: nil)
        XCTAssertNil(inventory.spool(on: A4, printerSHA256: Self.printer))
        XCTAssertEqual(inventory.spool(moving.id)?.mount?.printerSHA256, Self.otherPrinter)
    }

    func testABindingStaysWhileTheSlotKeepsItsFilamentAndGoesWhenItChanges() throws {
        let inventory = StudioSpoolInventory(url: nil)
        let report = try Self.snapshot([Self.thirdPartyTray(id: "2")])
        let spool = try XCTUnwrap(inventory.add(.init(tray: report.ams[0].trays[0]), mountOn: A3, printerSHA256: Self.printer,
                                                tray: report.ams[0].trays[0]))
        inventory.observe(report, printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spool(spool.id)?.mount?.slot, A3)
        inventory.observe(try Self.snapshot([Self.thirdPartyTray(id: "2", color: "FFFFFFFF")]), printerSHA256: Self.printer)
        XCTAssertNil(inventory.spool(spool.id)?.mount, "Another colour in the slot is another spool")
    }

    func testAnotherPrintersReportsLeaveThisPrintersSpoolsAlone() throws {
        let inventory = StudioSpoolInventory(url: nil)
        inventory.observe(try Self.snapshot([Self.rfidTray()]), printerSHA256: Self.printer)
        for _ in 0..<6 { inventory.observe(try Self.snapshot([], exist: "0"), printerSHA256: Self.otherPrinter) }
        XCTAssertEqual(inventory.spools.first?.mount?.printerSHA256, Self.printer)
    }

    // MARK: The file

    func testAnUnreadableFileIsNeverOverwritten() throws {
        let url = try temporaryURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data("{\"schema\": 1, \"spools\": [ this is not json".utf8)
        try garbage.write(to: url)
        let inventory = StudioSpoolInventory(url: url)
        XCTAssertEqual(inventory.issue, StudioSpoolInventory.unreadable)
        XCTAssertFalse(inventory.canChange)
        XCTAssertNil(inventory.add(.init(name: "Generic PLA", filamentID: "GFL99", material: "PLA", colors: ["FFFFFFFF"])))
        inventory.observe(try Self.snapshot([Self.rfidTray()]), printerSHA256: Self.printer)
        XCTAssertFalse(inventory.recordUsage(StudioSpoolUsage(jobID: UUID(), printerSHA256: Self.printer, createdAt: Date(), lines: [])))
        XCTAssertTrue(inventory.spools.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), garbage, "The unreadable bytes stay exactly as they were")
    }

    func testAFutureSchemaIsLeftAlone() throws {
        let url = try temporaryURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let future = Data(#"{"schema":2,"spools":[],"usages":[]}"#.utf8)
        try future.write(to: url)
        let inventory = StudioSpoolInventory(url: url)
        XCTAssertNotNil(inventory.issue)
        XCTAssertNil(inventory.add(.init(name: "Generic PLA", filamentID: "GFL99", material: "PLA", colors: [])))
        XCTAssertEqual(try Data(contentsOf: url), future)
    }

    func testTheFileIsWrittenWithCompleteUntilFirstAuthenticationProtection() throws {
        let url = try temporaryURL()
        let inventory = StudioSpoolInventory(url: url)
        XCTAssertNotNil(inventory.add(.init(name: "Generic PLA", filamentID: "GFL99", material: "PLA", colors: ["FFFFFFFF"])))
        XCTAssertTrue(StudioSpoolInventory.writeOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        XCTAssertTrue(StudioSpoolInventory.writeOptions.contains(.atomic))
        // The simulator's file system keeps no protection class (the attribute reads nil there); where
        // one is reported, it must be the one asked for.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
        }
        // And it reads back as written.
        let reloaded = StudioSpoolInventory(url: url)
        XCTAssertNil(reloaded.issue)
        XCTAssertEqual(reloaded.spools, inventory.spools)
    }

    func testTypedAmountsReplaceTheCountAndBadValuesAreIgnored() throws {
        let inventory = StudioSpoolInventory(url: nil)
        let spool = try XCTUnwrap(inventory.add(.init(name: "Generic PETG", filamentID: "GFG99", material: "PETG", colors: ["F98C36FF"])))
        XCTAssertEqual(spool.remainingGrams, 1000, "A new spool starts full (1000 g when the printer gives no weight)")
        XCTAssertTrue(inventory.setRemaining(spool.id, grams: 640))
        XCTAssertEqual(inventory.spool(spool.id)?.amount.text, "≈640 g")
        inventory.setRemaining(spool.id, grams: -5)
        inventory.setRemaining(spool.id, grams: .nan)
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 640)
    }

    func testNotesFollowTheSpoolAcrossSlotsAndRelaunch() throws {
        let url = try temporaryURL()
        let inventory = StudioSpoolInventory(url: url)
        let start = try Self.snapshot([Self.rfidTray()])
        inventory.observe(start, printerSHA256: Self.printer)
        let first = try XCTUnwrap(inventory.noteSpool(on: A1, printerSHA256: Self.printer, tray: start.ams[0].trays[0]))
        XCTAssertNil(first.note)
        XCTAssertTrue(inventory.update(first.id) { $0.note = "Dry before use" })
        let swapped = try Self.snapshot([Self.rfidTray(uuid: "ABCDEF012345"), Self.rfidTray(id: "1")])
        XCTAssertNil(inventory.noteSpool(on: A1, printerSHA256: Self.printer, tray: swapped.ams[0].trays[0]), "A held mount cannot leak the old note")
        inventory.observe(swapped, printerSHA256: Self.printer)
        let copy = StudioSpoolInventory(url: url)
        XCTAssertNil(copy.noteSpool(on: A1, printerSHA256: Self.printer, tray: swapped.ams[0].trays[0])?.note)
        XCTAssertEqual(copy.noteSpool(on: A2, printerSHA256: Self.printer, tray: swapped.ams[0].trays[1])?.note, "Dry before use")
        XCTAssertNil(copy.noteSpool(on: A2, printerSHA256: Self.otherPrinter, tray: swapped.ams[0].trays[1]))
        XCTAssertTrue(copy.update(first.id) { $0.note = nil })
        XCTAssertNil(StudioSpoolInventory(url: url).spool(first.id)?.note)
    }

    func testLocalNoteRequiresTheTrackedSpoolAndMatchingTray() throws {
        let inventory = StudioSpoolInventory(url: nil)
        let tray = try Self.snapshot([Self.thirdPartyTray()]).ams[0].trays[0]
        let spool = try XCTUnwrap(inventory.add(.init(tray: tray), mountOn: A3, printerSHA256: Self.printer, tray: tray))
        inventory.update(spool.id) { $0.note = "Sample" }
        XCTAssertEqual(inventory.noteSpool(on: A3, printerSHA256: Self.printer, tray: tray)?.note, "Sample")
        let replacement = try Self.snapshot([Self.thirdPartyTray(color: "303030FF")]).ams[0].trays[0]
        XCTAssertNil(inventory.noteSpool(on: A3, printerSHA256: Self.printer, tray: replacement))
        var empty = tray
        empty.isPresent = false
        XCTAssertNil(inventory.noteSpool(on: A3, printerSHA256: Self.printer, tray: empty))
    }

    func testUnknownTaggedAmountNeverLooksFullOrEmptyAndQualifiedZeroStaysZero() throws {
        let inventory = StudioSpoolInventory(url: nil)
        let blank = try Self.snapshot([Self.rfidTray(remain: 0, grams: 0)], detection: false)
        inventory.observe(blank, printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.amount.text, "Unknown")
        XCTAssertNil(inventory.amounts(printerSHA256: Self.printer)[A1])
        inventory.observe(try Self.snapshot([Self.rfidTray(remain: 0)]), printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.amount.text, "≈0 g")
        inventory.observe(try Self.snapshot([Self.rfidTray(remain: 0, grams: 238)]), printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.amount.text, "238 g")
        inventory.observe(blank, printerSHA256: Self.printer)
        XCTAssertEqual(inventory.spools.first?.remainingGrams, 238, "The last good measurement is retained")
        XCTAssertEqual(inventory.spools.first?.amount.text, "Unknown")
    }

    // MARK: Device presentation

    func testDeviceShowsTheSpoolAmountOnlyWhereThePrinterGivesNone() throws {
        let report = try Self.snapshot([Self.rfidTray(remain: 82), Self.thirdPartyTray(id: "2")], exist: "5")
        let rfid = report.ams[0].trays[0], third = report.ams[0].trays[1]
        let counted = StudioSpoolAmount(grams: 640, exact: false, fraction: 0.64)
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotCompactRemaining(third), nil)
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotCompactRemaining(third, spool: counted), "≈640 g")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotDetail(third, spool: counted), "≈640 g remaining")
        XCTAssertEqual(StudioDevicePresentation.remainingFilament(third, spool: counted), "≈640 g remaining")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotCompactRemaining(rfid, spool: counted), "≈82%", "The printer's own figure wins")
        XCTAssertEqual(StudioDeviceFilamentPresentation.slotCompactRemaining(rfid), "≈82%", "Unchanged without a spool")
    }
}
