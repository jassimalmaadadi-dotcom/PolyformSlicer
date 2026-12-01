import XCTest
@testable import Studio

/// Counting a print sent from Studio against its spools: the pure settlement rule, charging once
/// (also across a relaunch), auto-refill overflow, and the print sheet's remaining check using the
/// spool's grams where the printer gives none. Synthetic reports only.
@MainActor final class StudioSpoolUsageTests: XCTestCase {
    private let printer = StudioSpoolInventoryTests.printer
    private let A3 = StudioFilamentSlot(amsID: 0, slotID: 2)
    private let A4 = StudioFilamentSlot(amsID: 0, slotID: 3)
    private let marker = "native-0F0E0D0C"

    private func report(_ state: String, file: String? = nil, progress: Double? = nil, full: Bool = false,
                        printer: String? = nil) -> StudioSpoolSettlement.Report {
        .init(printerSHA256: printer ?? self.printer, state: state, gcodeFile: file ?? marker + ".gcode.3mf", progress: progress, isFull: full)
    }

    /// An inventory with a counted 640 g spool in A3 and a plan of 120 g from it.
    private func prepared(url: URL? = nil, planned: Double = 120) throws -> (StudioSpoolInventory, StudioSpool, StudioSpoolUsage) {
        let inventory = StudioSpoolInventory(url: url)
        let spool = try XCTUnwrap(inventory.add(.init(name: "Generic PETG", filamentID: "GFG99", material: "PETG", colors: ["F98C36FF"],
                                                       remainingGrams: 640), mountOn: A3, printerSHA256: printer))
        var usage = StudioSpoolUsage(jobID: UUID(), printerSHA256: printer, createdAt: Date(),
                                     lines: [.init(slot: A3, plannedGrams: planned, spoolID: spool.id)])
        usage.marker = marker
        XCTAssertTrue(inventory.recordUsage(usage))
        return (inventory, spool, usage)
    }

    private func temporaryURL() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StudioSpoolUsageTests-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("StudioSpools/spools.json")
    }

    // MARK: Settlement

    func testFinishDeductsThePlannedGramsPerSlot() throws {
        let (inventory, spool, usage) = try prepared()
        inventory.follow(report("RUNNING", progress: 10), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 640, "Nothing is taken while printing")
        inventory.follow(report("FINISH", progress: 100), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 520)
        XCTAssertEqual(inventory.spool(spool.id)?.amount.text, "≈520 g")
        let settled = try XCTUnwrap(inventory.usages.first { $0.jobID == usage.jobID })
        XCTAssertTrue(settled.settled)
        XCTAssertEqual(settled.outcome, .finished)
    }

    func testAFinishInAFullReportSettlesWithoutHavingSeenItRun() throws {
        let (inventory, spool, _) = try prepared()
        inventory.follow(report("FINISH", progress: 100, full: false), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 640, "A merged FINISH with no RUNNING seen proves nothing")
        inventory.follow(report("FINISH", progress: 100, full: true), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 520)
    }

    func testFailedAfterRunningAtFortyPercentDeductsFortyPercent() throws {
        let (inventory, spool, _) = try prepared()
        inventory.follow(report("RUNNING", progress: 25), refillGroups: [])
        inventory.follow(report("RUNNING", progress: 40), refillGroups: [])
        inventory.follow(report("FAILED", progress: 0), refillGroups: [])
        XCTAssertEqual(try XCTUnwrap(inventory.spool(spool.id)?.remainingGrams), 640 - 48, accuracy: 0.001)
        XCTAssertEqual(inventory.usages.first?.outcome, .stopped)
    }

    func testFailedWithoutEverRunningDeductsNothing() throws {
        let (inventory, spool, _) = try prepared()
        inventory.follow(report("PREPARE", progress: 0, full: true), refillGroups: [])
        inventory.follow(report("FAILED", progress: 0, full: true), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 640)
        XCTAssertTrue(inventory.usages.first?.settled == true)
    }

    func testAFailedOrRefusedJobDiscardsItsPlan() throws {
        let (inventory, spool, usage) = try prepared()
        let job = StudioLANPrintJob(id: usage.jobID, createdAt: Date(), state: .failed, taskName: "Cube", remoteFile: nil)
        inventory.followJobs([job])
        XCTAssertEqual(inventory.usages.first?.outcome, .discarded)
        inventory.follow(report("FINISH", progress: 100, full: true), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 640)
    }

    func testTheJobRecordNamesTheMarker() throws {
        let inventory = StudioSpoolInventory(url: nil)
        let usage = StudioSpoolUsage(jobID: UUID(), printerSHA256: printer, createdAt: Date(), lines: [])
        XCTAssertTrue(inventory.recordUsage(usage))
        XCTAssertFalse(inventory.recordUsage(usage), "One plan per job")
        inventory.followJobs([StudioLANPrintJob(id: usage.jobID, createdAt: Date(), state: .uploading, taskName: "Cube", remoteFile: nil)])
        XCTAssertNil(inventory.usages.first?.marker)
        inventory.followJobs([StudioLANPrintJob(id: usage.jobID, createdAt: Date(), state: .sending, taskName: "Cube",
                                                remoteFile: "native-ABC.gcode.3mf")])
        XCTAssertEqual(inventory.usages.first?.marker, "native-ABC")
    }

    func testSettlesOnceAcrossARelaunch() throws {
        let url = temporaryURL()
        let (first, spool, _) = try prepared(url: url)
        first.follow(report("RUNNING", progress: 50), refillGroups: [])
        // Relaunch mid-print: the plan and what was seen are on disk.
        let second = StudioSpoolInventory(url: url)
        XCTAssertEqual(second.usages.first?.sawOurs, true)
        second.follow(report("FINISH", progress: 100), refillGroups: [])
        XCTAssertEqual(second.spool(spool.id)?.remainingGrams, 520)
        // Relaunch again: the printer keeps reporting FINISH with our file until the next job.
        let third = StudioSpoolInventory(url: url)
        third.follow(report("FINISH", progress: 100, full: true), refillGroups: [])
        third.follow(report("FINISH", progress: 100, full: true), refillGroups: [])
        XCTAssertEqual(third.spool(spool.id)?.remainingGrams, 520, "Charged once")
    }

    func testAnotherMarkersFinishIsIgnored() throws {
        let (inventory, spool, _) = try prepared()
        inventory.follow(report("FINISH", file: "native-OTHER.gcode.3mf", progress: 100, full: true), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 640)
        XCTAssertEqual(inventory.usages.first?.settled, false)
    }

    func testSeenRunningThenThePrinterMovedOnChargesTheFullEstimate() throws {
        let (inventory, spool, _) = try prepared()
        inventory.follow(report("RUNNING", progress: 30), refillGroups: [])
        inventory.follow(report("RUNNING", file: "other.gcode.3mf", progress: 5, full: false), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 640, "A delta without our marker settles nothing")
        inventory.follow(report("RUNNING", file: "other.gcode.3mf", progress: 5, full: true), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 520)
        XCTAssertEqual(inventory.usages.first?.outcome, .estimated)
        XCTAssertEqual(inventory.spool(spool.id)?.amount.exact, false, "Still an estimate")
    }

    func testNeverSeenThenThePrinterMovedOnDiscardsThePlan() throws {
        let (inventory, spool, _) = try prepared()
        inventory.follow(report("FINISH", file: "previous.gcode.3mf", progress: 100, full: true), refillGroups: [])
        XCTAssertEqual(inventory.usages.first?.settled, false, "The previous job's FINISH is not news")
        inventory.follow(report("RUNNING", file: "other.gcode.3mf", progress: 3, full: true), refillGroups: [])
        XCTAssertEqual(inventory.usages.first?.outcome, .discarded)
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 640)
    }

    /// "Send it and walk away": the iPad was away for the whole print, and on its return the full
    /// report (FINISH, our file) and a delta arrive in one main-queue turn. The store keeps only the
    /// delta's job fields by the time the ledger reads it, so the ledger hears each full report as
    /// it is handled.
    func testTheLedgerSettlesOnAFullReportFollowedByADeltaInTheSameTurn() async throws {
        let (inventory, spool, _) = try prepared()
        let ledger = StudioSpoolLedger(inventory: inventory)
        let transport = SpoolLedgerTransport()
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                                      makeTransport: { transport }, modelHistory: .fixture(session: UUID()))
        defer { store.disconnect() }
        XCTAssertTrue(store.connect(name: "Offline H2C", host: "192.168.1.20", serial: "STUDIOTEST0001", accessCode: "synthetic", remember: false))
        ledger.bind([store])
        let finished = StudioFilamentUIFixture.initial.replacingOccurrences(of: #""gcode_state":"IDLE","mc_percent":0,"#,
            with: #""gcode_state":"FINISH","mc_percent":100,"gcode_file":"\#(marker).gcode.3mf","#)
        XCTAssertNotEqual(finished, StudioFilamentUIFixture.initial)
        // Delivered back to back, so the store applies both in one batch.
        transport.emit(.subscribed)
        transport.emit(.message(Data(finished.utf8)))
        transport.emit(.message(Data(#"{"print":{"command":"push_status","msg":1,"bed_temper":31}}"#.utf8)))
        for _ in 0..<300 where inventory.usages.first?.settled != true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.snapshot?.state, "FINISH")
        XCTAssertEqual(inventory.usages.first?.outcome, .finished)
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 520)
        XCTAssertTrue(transport.commands.isEmpty, "The ledger sends nothing")
    }

    func testAnotherPrintersReportsAreIgnored() throws {
        let (inventory, spool, _) = try prepared()
        inventory.follow(report("RUNNING", progress: 50, printer: StudioSpoolInventoryTests.otherPrinter), refillGroups: [])
        inventory.follow(report("FINISH", progress: 100, full: true, printer: StudioSpoolInventoryTests.otherPrinter), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 640)
        XCTAssertEqual(inventory.usages.first?.sawOurs, false)
    }

    func testAutoRefillOverflowGoesToTheGroupsSpools() throws {
        let (inventory, spool, _) = try prepared(planned: 700)
        let backup = try XCTUnwrap(inventory.add(.init(name: "Generic PETG", filamentID: "GFG99", material: "PETG", colors: ["F98C36FF"],
                                                        remainingGrams: 1000), mountOn: A4, printerSHA256: printer))
        inventory.follow(report("RUNNING", progress: 50), refillGroups: [[A3, A4]])
        inventory.follow(report("FINISH", progress: 100), refillGroups: [[A3, A4]])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 0)
        XCTAssertEqual(inventory.spool(backup.id)?.remainingGrams, 940, "The 60 g over comes from the backup spool")
        XCTAssertEqual(inventory.spool(spool.id)?.usedUp, false, "Never marked used up by Studio")
    }

    func testValuesStopAtZeroWithoutAutoRefill() throws {
        let (inventory, spool, _) = try prepared(planned: 700)
        inventory.follow(report("RUNNING", progress: 50), refillGroups: [])
        inventory.follow(report("FINISH", progress: 100), refillGroups: [])
        XCTAssertEqual(inventory.spool(spool.id)?.remainingGrams, 0)
    }

    func testRefillGroupsFollowTheBackupBits() throws {
        var snapshot = try StudioSpoolInventoryTests.snapshot([StudioSpoolInventoryTests.thirdPartyTray(id: "2"),
                                                               StudioSpoolInventoryTests.thirdPartyTray(id: "3")], exist: "c")
        snapshot.extruders = [.init(id: 0, side: "right", temperature: nil, targetTemperature: nil, currentNozzleID: nil,
                                    currentAMS: nil, rawInfo: nil, rawState: nil, backupGroups: [0b1100])]
        snapshot.autoRefillEnabled = true
        XCTAssertEqual(StudioFilamentRemainCheck.refillGroups(snapshot), [[A3, A4]])
        snapshot.autoRefillEnabled = false
        XCTAssertEqual(StudioFilamentRemainCheck.refillGroups(snapshot), [])
    }

    // MARK: The print sheet's remaining check

    private func checkSnapshot(grams: Int?) throws -> StudioPrinterSnapshot {
        var third = StudioSpoolInventoryTests.thirdPartyTray(id: "2")
        if let grams { third["remain_g"] = grams }
        var snapshot = try StudioSpoolInventoryTests.snapshot([third], exist: "4")
        snapshot.ams[0].remainingEstimateVersion = 1
        return snapshot
    }

    private var filament: StudioBridgePrintFilament {
        .init(index: 0, presetName: "Generic PETG", material: "PETG", filamentID: "GFG99", color: "#F98C36", extruder: 2,
              slot: .init(amsID: 0, slotID: 2, material: "PETG", color: "#F98C36", filamentID: "GFG99", extruder: 2))
    }

    func testThePrintSheetUsesSpoolGramsWhenThePrinterHasNone() throws {
        let snapshot = try checkSnapshot(grams: nil)
        XCTAssertTrue(StudioFilamentRemainCheck.shortfalls(filaments: [filament], usedGrams: [0: 200], snapshot: snapshot).isEmpty,
                      "Without spool grams the check has nothing to compare")
        let short = StudioFilamentRemainCheck.shortfalls(filaments: [filament], usedGrams: [0: 200], snapshot: snapshot,
                                                         spoolGrams: [A3: 80])
        XCTAssertEqual(short.first?.remainingGrams, 80)
        XCTAssertEqual(short.first?.neededGrams, 200)
        XCTAssertTrue(StudioFilamentRemainCheck.shortfalls(filaments: [filament], usedGrams: [0: 200], snapshot: snapshot,
                                                           spoolGrams: [A3: 640]).isEmpty)
        // The detection gate is about the printer's own figures; a spool's grams still count without it.
        var off = snapshot; off.remainingDetectionEnabled = false
        XCTAssertEqual(StudioFilamentRemainCheck.shortfalls(filaments: [filament], usedGrams: [0: 200], snapshot: off,
                                                            spoolGrams: [A3: 80]).count, 1)
    }

    func testTheCheckNeverUsesACopyOfThePrintersOwnFigure() throws {
        // A Bambu Lab spool in A1 (its 82 % copied as ≈820 g) and a counted third-party spool in A3.
        let tagged = StudioSpoolInventoryTests.rfidTray(id: "0", remain: 82)
        var snapshot = try StudioSpoolInventoryTests.snapshot([tagged, StudioSpoolInventoryTests.thirdPartyTray(id: "2")], exist: "5")
        let inventory = StudioSpoolInventory(url: nil)
        inventory.observe(snapshot, printerSHA256: printer)
        XCTAssertEqual(inventory.spool(on: StudioFilamentSlot(amsID: 0, slotID: 0), printerSHA256: printer)?.isRFID, true)
        let counted = try XCTUnwrap(inventory.add(.init(tray: snapshot.ams[0].trays[1]), mountOn: A3, printerSHA256: printer,
                                                  tray: snapshot.ams[0].trays[1]))
        inventory.setRemaining(counted.id, grams: 80)
        XCTAssertEqual(inventory.countedGrams(printerSHA256: printer), [A3: 80], "Only Studio's own count")
        // The AMS isn't on the accurate estimate: Bambu ignores its figures, and so does the check.
        snapshot.ams[0].remainingEstimateVersion = 0
        let bambu = StudioBridgePrintFilament(index: 0, presetName: "Bambu PLA Basic", material: "PLA", filamentID: "GFA00",
            color: "#FFFFFF", extruder: 2,
            slot: .init(amsID: 0, slotID: 0, material: "PLA", color: "#FFFFFF", filamentID: "GFA00", extruder: 2))
        XCTAssertTrue(StudioFilamentRemainCheck.shortfalls(filaments: [bambu], usedGrams: [0: 900], snapshot: snapshot,
                                                           spoolGrams: inventory.countedGrams(printerSHA256: printer)).isEmpty)
        // A printer-grams copy on an untagged spool is the printer's figure too.
        var weighed = StudioSpoolInventoryTests.thirdPartyTray(id: "2")
        weighed["remain_g"] = 500
        inventory.observe(try StudioSpoolInventoryTests.snapshot([tagged, weighed], exist: "5"), printerSHA256: printer)
        XCTAssertEqual(inventory.spool(counted.id)?.measured, true)
        XCTAssertEqual(inventory.countedGrams(printerSHA256: printer), [:])
    }

    func testThePrintersGramsWinWhenPresent() throws {
        let snapshot = try checkSnapshot(grams: 500)
        XCTAssertTrue(StudioFilamentRemainCheck.shortfalls(filaments: [filament], usedGrams: [0: 200], snapshot: snapshot,
                                                           spoolGrams: [A3: 80]).isEmpty, "500 g reported beats Studio's 80 g")
    }
}

/// Delivers what the test emits; records any command (there must be none).
private final class SpoolLedgerTransport: StudioLANTransport {
    private var callback: (@Sendable (StudioLANEvent) -> Void)?
    var commands: [Data] = []
    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { callback = event }
    func disconnect() {}
    func requestFullStatus() {}
    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) { commands.append(json); completion(false) }
    func emit(_ event: StudioLANEvent) { callback?(event) }
}
