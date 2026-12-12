import Foundation
import PrinterFileTransfer
import XCTest
@testable import Studio

/// Device > Storage (spec 09): the command surface, the bounded ZIP / 3MF
/// metadata reader, item classification and order, the delete guard, the
/// print-from-storage plan and its project_file, and (simulator) the store
/// against the in-memory USB stick. No network and no printer.
@MainActor final class StudioStoragePageTests: XCTestCase {
    func testStoredStartEligibilityIsSeparateFromProjectPrint() {
        XCTAssertNil(StudioStoragePrintPlan.storageStartHint(model: "Bambu Lab H2C"))
        for name in ["Bambu Lab A1 mini", "Bambu Lab X2D", "Bambu Lab H3C"] {
            XCTAssertTrue(StudioStoragePrintPlan.storageStartHint(model: name)?.contains("editable project") == true)
        }
        XCTAssertNotNil(StudioStoragePrintPlan.storageStartHint(model: nil))
        XCTAssertFalse(StudioStorageText.storageUnavailableText.contains("formatting"))
    }

    private var scratch: URL?

    /// A private directory for this test, removed when it ends.
    private var directory: URL {
        if let scratch { return scratch }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("storage-tests-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        scratch = url
        return url
    }

    private func write(_ data: Data) throws -> URL {
        let url = directory.appendingPathComponent(UUID().uuidString + ".3mf")
        try data.write(to: url)
        return url
    }
    private func path(_ text: String) -> PrinterStoragePath { try! PrinterStoragePath(relativePath: text) }

    func testStorageCopyUsesVerifiedAvailabilityRatherThanConnectedStatus() {
        typealias P = StudioStorageAvailabilityPresentation
        var context = P.Context(monitoringConnected: true, hasPrinterIdentity: true)
        XCTAssertEqual(P.unavailableReason(context), "Connected for printer status, but local file access is not ready. Reconnect on the printer’s Wi-Fi, or connect your computer for storage.")
        context.localAccessAvailable = true
        XCTAssertNil(P.unavailableReason(context))
        context.localAccessAvailable = false
        context.monitoringUsesRemoteAccess = true
        XCTAssertEqual(P.unavailableReason(context), "Connected via your computer for printer status. Storage needs a ready Polyform Slicer Companion connection.")
        context.remoteIdentityAvailable = true
        XCTAssertNil(P.unavailableReason(context), "A valid helper identity supports storage independently of LAN monitoring")
    }

    func testStorageCopySeparatesMissingUnsupportedAndWrongPrinterHelpers() {
        typealias P = StudioStorageAvailabilityPresentation
        var context = P.Context(hasPrinterIdentity: true, macConfigured: true, macTransportFresh: true)
        let unsupported = "Connected via your computer, but this Polyform Slicer Companion does not provide ready printer storage. Update Polyform Slicer Companion or connect on the printer’s Wi-Fi."
        XCTAssertEqual(P.unavailableReason(context), unsupported)
        context.storageReported = true
        XCTAssertEqual(P.unavailableReason(context), unsupported)
        context.storageMatchesPrinter = false
        XCTAssertEqual(P.unavailableReason(context), "Your computer's storage connection belongs to a different printer. Check connection settings.")
        context.storageMatchesPrinter = true; context.storageUsable = true
        XCTAssertEqual(P.unavailableReason(context), "The computer storage connection is updating. Wait for it to reconnect, then refresh.")
        context.macAPIAvailable = true
        XCTAssertNotNil(P.unavailableReason(context), "A connected phase and advertised helper cannot replace verified identity")
        context.remoteIdentityAvailable = true
        XCTAssertNil(P.unavailableReason(context))
    }

    func testStorageCopyExplainsMissingPrinterAndReconnectWithoutInventingAvailability() {
        typealias P = StudioStorageAvailabilityPresentation
        var context = P.Context(macConfigured: true)
        XCTAssertEqual(P.unavailableReason(context), "Select the printer in Connection setup before browsing its storage.")
        context.hasPrinterIdentity = true; context.reconnecting = true
        XCTAssertEqual(P.unavailableReason(context), "Printer storage is waiting for the connection to finish reconnecting.")
        context.reconnecting = false
        XCTAssertEqual(P.unavailableReason(context), "Connect your computer to browse printer storage, or connect on the printer’s Wi-Fi.")
    }

    // MARK: Command surface

    func testOnlyProjectFileIsRoutedAndTheDeleteTextIsExact() {
        XCTAssertEqual(StudioStorageCommand.routes, ["print.project_file"])
        XCTAssertTrue(StudioStorageCommand.routes.isSubset(of: StudioMQTTCodec.appCommandRoutes))
        XCTAssertEqual(StudioStorageCommand.deleteTitle("Benchy.gcode.3mf") + " " + StudioStorageCommand.deleteMessage,
                       "Delete Benchy.gcode.3mf from printer storage? This can't be undone.")
        XCTAssertEqual(StudioStorageCommand.unavailableText, "Printer storage is unavailable. Check the printer connection or Polyform Slicer Companion on your computer.")
        XCTAssertEqual(StudioStorageCommand.taskName("Benchy.gcode.3mf"), "Benchy")
        XCTAssertEqual(StudioStorageCommand.taskName("Cube.3MF"), "Cube")
        XCTAssertEqual(StudioStorageCommand.taskName(".gcode.3mf"), "Studio print")
        XCTAssertEqual(StudioStorageCommand.downloadLimit, 200 * 1024 * 1024)
    }

    // MARK: ZIP

    func testZipRoundTripsStoredAndDeflatedEntriesWithBounds() throws {
        let repeated = Data(repeating: 65, count: 10_000), small = Data("hello".utf8)
        let url = try write(StudioStorageZip.archive([("a/stored.bin", small, false), ("a/deflated.txt", repeated, true), ("empty", Data(), true)]))
        let zip = try StudioStorageZip(url: url)
        XCTAssertEqual(zip.entries["a/stored.bin"]?.method, 0)
        XCTAssertEqual(zip.entries["a/deflated.txt"]?.method, 8)
        XCTAssertEqual(try zip.data("a/stored.bin", limit: 100), small)
        XCTAssertEqual(try zip.data("a/deflated.txt", limit: 20_000), repeated)
        XCTAssertEqual(try zip.data("empty", limit: 10), Data())
        XCTAssertNil(try zip.data("missing", limit: 10))
        XCTAssertThrowsError(try zip.data("a/deflated.txt", limit: 9_999)) { XCTAssertEqual($0 as? StudioStorageZip.Failure, .tooLarge) }
        XCTAssertEqual(StudioStorageZip.crc32(Data("123456789".utf8)), 0xCBF4_3926)
    }

    func testZipRejectsCorruptionEncryptionTruncationAndNonZip() throws {
        var archive = StudioStorageZip.archive([("x.txt", Data("payload bytes".utf8), false)])
        archive[30 + 5] ^= 0xFF  // first payload byte, after the 30-byte local header and the name
        XCTAssertThrowsError(try StudioStorageZip(url: write(archive)).data("x.txt", limit: 100)) {
            XCTAssertEqual($0 as? StudioStorageZip.Failure, .corrupt)
        }
        var encrypted = StudioStorageZip.archive([("x.txt", Data("payload".utf8), false)])
        encrypted[encrypted.count - 22 - (46 + 5) + 8] |= 1  // central directory flags: encrypted
        XCTAssertThrowsError(try StudioStorageZip(url: write(encrypted)).data("x.txt", limit: 100)) {
            XCTAssertEqual($0 as? StudioStorageZip.Failure, .unsupported)
        }
        XCTAssertThrowsError(try StudioStorageZip(url: write(Data("not a zip archive, only text".utf8)))) {
            XCTAssertEqual($0 as? StudioStorageZip.Failure, .notZip)
        }
        XCTAssertThrowsError(try StudioStorageZip(url: write(Data(archive.prefix(archive.count - 30)))))
    }

    // MARK: 3MF metadata

    private let sliceInfo = """
    <?xml version="1.0" encoding="UTF-8"?>
    <config>
      <header><header_item key="X-BBL-Client-Type" value="slicer"/></header>
      <plate>
        <metadata key="index" value="1"/>
        <metadata key="printer_model_id" value="O1C2"/>
        <metadata key="nozzle_diameters" value="0.4,0.6"/>
        <metadata key="prediction" value="3725"/>
        <metadata key="weight" value="12.34"/>
        <metadata key="enable_filament_dynamic_map" value="false"/>
        <metadata key="filament_maps" value="1 2"/>
        <object identify_id="7" name="Benchy" skipped="false" />
        <filament id="1" tray_info_idx="GFG02" type="PETG" color="#2850E0" used_m="3.2" used_g="9.87" group_id="0"/>
        <filament id="2" tray_info_idx="GFA00" type="PLA" color="#FFFFFF" used_m="1.1" used_g="2.47" group_id="1"/>
      </plate>
      <plate>
        <metadata key="index" value="2"/>
        <metadata key="prediction" value="600"/>
        <metadata key="weight" value="2.5"/>
      </plate>
      <plate>
        <metadata key="index" value="99"/>
      </plate>
    </config>
    """

    func testModelInfoReadsPlatesThumbnailsAndGcodePresence() throws {
        let url = try write(StudioStorageZip.archive([
            ("Metadata/slice_info.config", Data(sliceInfo.utf8), true),
            ("Metadata/plate_1.png", Data("PNG-1".utf8), false),
            ("Metadata/plate_1.gcode", Data("; never executed\n".utf8), true),
            ("Metadata/plate_2.png", Data("PNG-2".utf8), false),
        ]))
        let info = try StudioStorageModelInfo.read(url: url)
        XCTAssertEqual(info.plates.map(\.index), [1, 2])
        XCTAssertEqual(info.slicedPlates.map(\.index), [1])
        let plate = info.plates[0]
        XCTAssertEqual(plate.predictionSeconds, 3725)
        XCTAssertEqual(plate.weightGrams, 12.34)
        XCTAssertEqual(plate.printerModelID, "O1C2")
        XCTAssertEqual(plate.nozzleDiameters, [0.4, 0.6])
        XCTAssertEqual(plate.filamentMaps, [1, 2])
        XCTAssertFalse(plate.dynamicNozzleMap)
        XCTAssertEqual(plate.filaments.map(\.material), ["PETG", "PLA"])
        XCTAssertEqual(plate.filaments.map(\.filamentID), ["GFG02", "GFA00"])
        XCTAssertEqual(plate.filaments.first?.usedGrams, 9.87)
        XCTAssertEqual(plate.objects, ["Benchy"])
        XCTAssertEqual(plate.thumbnail, Data("PNG-1".utf8))
        XCTAssertEqual(info.plates[1].thumbnail, Data("PNG-2".utf8))
        XCTAssertEqual(info.totalSeconds, 4325)
        XCTAssertEqual(info.totalGrams, 14.84, accuracy: 0.0001)
        XCTAssertEqual(StudioStorageText.duration(info.totalSeconds), "1h12m")
        XCTAssertEqual(StudioStorageText.grams(info.totalGrams), "15g")
    }

    func testUnslicedProjectShowsItsCoverAndExternalEntitiesAreNotRead() throws {
        let project = try StudioStorageModelInfo.read(url: write(StudioStorageZip.archive([("Metadata/plate_1.png", Data("COVER".utf8), false)])))
        XCTAssertTrue(project.plates.isEmpty)
        XCTAssertEqual(project.cover, Data("COVER".utf8))
        XCTAssertEqual(project.firstThumbnail, Data("COVER".utf8))

        // The parser files from the stick go through never resolves external entities.
        XCTAssertFalse(StudioSliceInfoReader.parser(for: Data()).shouldResolveExternalEntities)
        // An external entity in an attribute is refused outright: the file isn't read.
        let hostile = """
        <?xml version="1.0"?><!DOCTYPE config [<!ENTITY x SYSTEM "file:///etc/hosts">]>
        <config><plate><metadata key="index" value="1"/><metadata key="printer_model_id" value="&x;"/></plate></config>
        """
        XCTAssertThrowsError(try StudioStorageModelInfo.read(url: write(StudioStorageZip.archive([("Metadata/slice_info.config", Data(hostile.utf8), false)]))))
        // In element content the entity's file (which declares plate 7) is never loaded.
        let entity = try write(Data(#"<plate><metadata key="index" value="7"/></plate>"#.utf8))
        let content = "<?xml version=\"1.0\"?><!DOCTYPE config [<!ENTITY x SYSTEM \"\(entity.absoluteString)\">]>" +
            #"<config><plate><metadata key="index" value="1"/></plate>&x;</config>"#
        XCTAssertThrowsError(try StudioStorageModelInfo.read(url: write(StudioStorageZip.archive([("Metadata/slice_info.config", Data(content.utf8), false)]))))
    }

    // MARK: ZIP64 and bombs

    /// One stored entry in ZIP64 form: 0xFFFFFFFF sizes/offset resolved through
    /// the 0x0001 extra field, and the end record found through its locator.
    private func zip64(_ name: String, _ payload: Data) -> Data {
        var out = Data()
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        let nameBytes = Data(name.utf8), crc = StudioStorageZip.crc32(payload), size = UInt64(payload.count)
        u32(0x0403_4b50); u16(45); u16(0); u16(0); u16(0); u16(0); u32(crc); u32(.max); u32(.max)
        u16(UInt16(nameBytes.count)); u16(20); out.append(nameBytes); u16(1); u16(16); u64(size); u64(size); out.append(payload)
        let directoryOffset = UInt64(out.count)
        u32(0x0201_4b50); u16(45); u16(45); u16(0); u16(0); u16(0); u16(0); u32(crc); u32(.max); u32(.max)
        u16(UInt16(nameBytes.count)); u16(28); u16(0); u16(0); u16(0); u32(0); u32(.max); out.append(nameBytes)
        u16(1); u16(24); u64(size); u64(size); u64(0)
        let directorySize = UInt64(out.count) - directoryOffset, record = UInt64(out.count)
        u32(0x0606_4b50); u64(44); u16(45); u16(45); u32(0); u32(0); u64(1); u64(1); u64(directorySize); u64(directoryOffset)
        u32(0x0706_4b50); u32(0); u64(record); u32(1)
        u32(0x0605_4b50); u16(0xFFFF); u16(0xFFFF); u16(0xFFFF); u16(0xFFFF); u32(.max); u32(.max); u16(0)
        return out
    }

    func testZip64EntriesResolveThroughTheExtraFieldAndLocator() throws {
        let zip = try StudioStorageZip(url: write(zip64("Metadata/slice_info.config", Data("zip64 payload".utf8))))
        XCTAssertEqual(zip.entries["Metadata/slice_info.config"]?.uncompressedSize, 13)
        XCTAssertEqual(zip.entries["Metadata/slice_info.config"]?.localHeaderOffset, 0)
        XCTAssertEqual(try zip.data("Metadata/slice_info.config", limit: 100), Data("zip64 payload".utf8))
    }

    func testZipBombsAndOutOfRangeOffsetsAreRefused() throws {
        // 16 MiB of zeros deflates to a few KiB; the declared size is refused before inflating.
        let bomb = StudioStorageZip.archive([("b", Data(count: 16 << 20), true)])
        XCTAssertLessThan(bomb.count, 100_000)
        XCTAssertThrowsError(try StudioStorageZip(url: write(bomb)).data("b", limit: StudioStorageModelInfo.metadataLimit)) {
            XCTAssertEqual($0 as? StudioStorageZip.Failure, .tooLarge)
        }
        // A stream that inflates past its declared size (here 10 000 of 100 000) is corrupt;
        // the output buffer is bounded by the declared size.
        var lying = StudioStorageZip.archive([("big", Data(repeating: 1, count: 100_000), true)])
        let entry = lying.count - 22 - (46 + 3)
        lying.replaceSubrange((entry + 24)..<(entry + 28), with: [0x10, 0x27, 0, 0])
        XCTAssertThrowsError(try StudioStorageZip(url: write(lying)).data("big", limit: 1 << 20)) {
            XCTAssertEqual($0 as? StudioStorageZip.Failure, .corrupt)
        }
        // Central directory past the end of the file.
        var directory = StudioStorageZip.archive([("x.txt", Data("payload".utf8), false)])
        directory.replaceSubrange((directory.count - 6)..<(directory.count - 2), with: [0xF0, 0xFF, 0xFF, 0x0F])
        XCTAssertThrowsError(try StudioStorageZip(url: write(directory))) { XCTAssertEqual($0 as? StudioStorageZip.Failure, .corrupt) }
        // Local header past the end of the file.
        var local = StudioStorageZip.archive([("x.txt", Data("payload".utf8), false)])
        let header = local.count - 22 - (46 + 5)
        local.replaceSubrange((header + 42)..<(header + 46), with: [0xFF, 0xFF, 0xFF, 0x00])
        XCTAssertThrowsError(try StudioStorageZip(url: write(local)).data("x.txt", limit: 100)) {
            XCTAssertEqual($0 as? StudioStorageZip.Failure, .corrupt)
        }
    }

    func testBambuStyleFormatting() {
        XCTAssertEqual(StudioStorageText.duration(0), "0m")
        XCTAssertEqual(StudioStorageText.duration(45 * 60), "45m")
        XCTAssertEqual(StudioStorageText.duration(3725), "1h2m")
        XCTAssertEqual(StudioStorageText.duration(86_400 + 300), "1d0h5m")
        XCTAssertEqual(StudioStorageText.grams(12.4), "12g")
        XCTAssertEqual(StudioStorageText.listFailure(StudioStorageError.notFound, folder: .root, timelapseRoot: path("timelapse")),
                       StudioStorageText.storageUnavailableText)
        XCTAssertEqual(StudioStorageText.listFailure(StudioStorageError.notFound, folder: path("timelapse"), timelapseRoot: path("timelapse")),
                       "Printer storage has no timelapse folder yet.")
    }

    // MARK: Items

    func testClassificationAndOrder() {
        XCTAssertEqual(StudioStorageItem.kind(name: "a.gcode.3mf", entry: .file), .model)
        XCTAssertEqual(StudioStorageItem.kind(name: "A.3MF", entry: .file), .model)
        XCTAssertEqual(StudioStorageItem.kind(name: "v.mp4", entry: .file), .timelapse)
        XCTAssertEqual(StudioStorageItem.kind(name: "v.AVI", entry: .file), .timelapse)
        XCTAssertEqual(StudioStorageItem.kind(name: "n.txt", entry: .file), .other)
        XCTAssertEqual(StudioStorageItem.kind(name: "cache", entry: .directory), .folder)
        XCTAssertEqual(StudioStorageItem.kind(name: "maybe", entry: .unknown), .folder)
        XCTAssertEqual(StudioStorageItem.kind(name: "y.3mf", entry: .unknown), .model)
        let entry = StudioStorageItem(PrinterStorageEntry(path: path("cache/b.3mf"), kind: .file, size: 9, modified: nil))
        XCTAssertEqual(entry.kind, .model); XCTAssertEqual(entry.name, "b.3mf"); XCTAssertEqual(entry.id, "cache/b.3mf")

        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let items = [
            StudioStorageItem(path: path("b.3mf"), kind: .model, size: 10, modified: day),
            StudioStorageItem(path: path("zeta"), kind: .folder, size: nil, modified: day),
            StudioStorageItem(path: path("a.3mf"), kind: .model, size: 30, modified: day.addingTimeInterval(-60)),
            StudioStorageItem(path: path("c.3mf"), kind: .model, size: 20, modified: day.addingTimeInterval(60)),
            StudioStorageItem(path: path("alpha"), kind: .folder, size: nil, modified: nil),
        ]
        XCTAssertEqual(StudioStorageItem.sorted(items, by: .date).map(\.name), ["alpha", "zeta", "c.3mf", "b.3mf", "a.3mf"])
        XCTAssertEqual(StudioStorageItem.sorted(items, by: .size).map(\.name), ["alpha", "zeta", "a.3mf", "c.3mf", "b.3mf"])
        XCTAssertEqual(StudioStorageItem.sorted(items, by: .name).map(\.name), ["alpha", "zeta", "a.3mf", "b.3mf", "c.3mf"])
    }

    func testDeleteIsBlockedForTheFileBeingPrinted() {
        let benchy = StudioStorageItem(path: path("Benchy.gcode.3mf"), kind: .model, size: 1, modified: nil)
        let bracket = StudioStorageItem(path: path("cache/Bracket.gcode.3mf"), kind: .model, size: 1, modified: nil)
        let video = StudioStorageItem(path: path("timelapse/v.mp4"), kind: .timelapse, size: 1, modified: nil)
        var snapshot = StudioPrinterSnapshot()
        snapshot.state = "IDLE"; snapshot.gcodeFile = "Benchy.gcode.3mf"
        XCTAssertNil(StudioStorageStore.deleteBlock(benchy, snapshot: snapshot))
        snapshot.state = "RUNNING"
        XCTAssertNotNil(StudioStorageStore.deleteBlock(benchy, snapshot: snapshot))
        XCTAssertNil(StudioStorageStore.deleteBlock(bracket, snapshot: snapshot))
        snapshot.gcodeFile = "/sdcard/cache/Bracket.gcode.3mf"
        XCTAssertNotNil(StudioStorageStore.deleteBlock(bracket, snapshot: snapshot))
        snapshot.state = "PAUSE"; snapshot.gcodeFile = "other.3mf"; snapshot.jobName = "Benchy"
        XCTAssertNotNil(StudioStorageStore.deleteBlock(benchy, snapshot: snapshot), "the task name identifies the file")
        snapshot.gcodeFile = nil; snapshot.jobName = nil
        XCTAssertNotNil(StudioStorageStore.deleteBlock(benchy, snapshot: snapshot), "unknown active file: models wait")
        XCTAssertNil(StudioStorageStore.deleteBlock(video, snapshot: snapshot))
    }

    // MARK: Print from storage

    func testStartWatchMatchesOnlyTheExactStoredFile() {
        let benchy = path("Benchy.gcode.3mf")
        XCTAssertTrue(StudioStorageStore.reportNamesFile("Benchy.gcode.3mf", path: benchy))
        XCTAssertTrue(StudioStorageStore.reportNamesFile("/sdcard/Benchy.gcode.3mf", path: benchy))
        XCTAssertFalse(StudioStorageStore.reportNamesFile("MyBenchy.gcode.3mf", path: benchy))
        XCTAssertFalse(StudioStorageStore.reportNamesFile("Benchy.gcode.3mf.bak", path: benchy))
        XCTAssertFalse(StudioStorageStore.reportNamesFile("Benchy", path: benchy))
        XCTAssertFalse(StudioStorageStore.reportNamesFile(nil, path: benchy))
        XCTAssertTrue(StudioStorageStore.reportNamesFile("/mnt/usb/cache/Bracket.gcode.3mf", path: path("cache/Bracket.gcode.3mf")))
    }

    func testStaleOrMissingCopyAndOtherLedgersBlockPrinting() throws {
        let changed = StudioStoragePrintPlan.build(path: path("Benchy.gcode.3mf"), fileName: "Benchy.gcode.3mf", plate: plate(),
                                                   context: ready { $0.fileProblem = StudioStorageStore.changedText })
        XCTAssertEqual(changed.problems, [StudioStorageStore.changedText])
        let blocked = StudioStorageStore(makeBrowser: { _ in nil }, availability: { _ in true }, ledgerBlock: { "Print sheet job." },
                                         downloadsRoot: directory.appendingPathComponent("gate", isDirectory: true))
        XCTAssertEqual(blocked.otherPrintBlocker(), "Print sheet job.", "the persisted ledger without the live one")
        let live = StudioLANPrinter(storageRoot: directory.appendingPathComponent("lan", isDirectory: true))
        blocked.attach(lanPrinter: live, controller: nil)
        XCTAssertNil(blocked.otherPrintBlocker(), "the live, empty Print-sheet ledger is authoritative")
        XCTAssertNil(StudioStorageStore.printFromStorageBlocker)
    }

    private func plate(index: Int = 1, gcode: Bool = true, model: String? = "O1C2", diameters: [Double] = [0.4, 0.4],
                       maps: [Int] = [1, 2], dynamic: Bool = false,
                       filaments: [StudioStorageModelInfo.Filament] = [.init(id: 1, filamentID: "GFG02", material: "PETG", color: "#2850E0", usedGrams: 5)]) -> StudioStorageModelInfo.Plate {
        StudioStorageModelInfo.Plate(index: index, predictionSeconds: 600, weightGrams: 5, printerModelID: model, nozzleDiameters: diameters,
            filamentMaps: maps, dynamicNozzleMap: dynamic, filaments: filaments, objects: ["Part"], hasGcode: gcode, thumbnail: nil)
    }
    private let slots = [
        StudioBridgePrintSlot(amsID: 128, slotID: 0, material: "PETG", color: "2850E0FF", filamentID: "GFG02", extruder: 1),
        StudioBridgePrintSlot(amsID: 1, slotID: 2, material: "PETG", color: "FFFFFFFF", filamentID: "GFG99", extruder: 1),
        StudioBridgePrintSlot(amsID: 0, slotID: 0, material: "PLA", color: "FFFFFFFF", filamentID: "GFA00", extruder: 2),
    ]
    private func ready(_ edit: (inout StudioStoragePrinterContext) -> Void = { _ in }) -> StudioStoragePrinterContext {
        var context = StudioStoragePrinterContext(homeNetwork: true, idle: true, printerIsH2C: true, slots: slots, nozzlesReported: true,
                                                  toolheadDiameters: [0: 0.4, 1: 0.4], hasHotendRack: true, otherPrintBlocks: nil)
        edit(&context)
        return context
    }

    func testPrintablePlateBuildsBambusProjectFileWithTheStoredPath() throws {
        let plan = StudioStoragePrintPlan.build(path: path("Benchy.gcode.3mf"), fileName: "Benchy.gcode.3mf", plate: plate(), context: ready())
        XCTAssertTrue(plan.canPrint, plan.problems.joined(separator: " | "))
        XCTAssertEqual(plan.filaments.first?.slot?.id, "128:0", "same filament ID first (autoMap)")
        XCTAssertEqual(plan.candidates[0]?.map(\.id), ["128:0", "1:2"])
        let fields = StudioStorageCommand.projectFile(plan)
        XCTAssertEqual(fields["command"] as? String, "project_file")
        XCTAssertEqual(fields["url"] as? String, "ftp:///Benchy.gcode.3mf")
        XCTAssertEqual(fields["file"] as? String, "Benchy.gcode.3mf")
        XCTAssertEqual(fields["param"] as? String, "Metadata/plate_1.gcode")
        XCTAssertEqual(fields["subtask_name"] as? String, "Benchy")
        XCTAssertEqual(fields["ams_mapping"] as? [Int], [128, -1])
        XCTAssertEqual(fields["ams_mapping2"] as? [[String: Int]], [["ams_id": 128, "slot_id": 0], ["ams_id": 255, "slot_id": 255]])
        XCTAssertNil(fields["nozzle_mapping"])
        XCTAssertEqual(fields["use_ams"] as? Bool, true)
        XCTAssertEqual(fields["timelapse"] as? Bool, false)
        XCTAssertEqual(fields["auto_bed_leveling"] as? Int, 2)
        XCTAssertEqual(fields["extrude_cali_flag"] as? Int, 2)
        XCTAssertEqual(fields["nozzle_offset_cali"] as? Int, 2)
        XCTAssertNil(fields["sequence_id"], "the device store adds it")

        let chosen = StudioStoragePrintPlan.build(path: path("Benchy.gcode.3mf"), fileName: "Benchy.gcode.3mf", plate: plate(),
                                                  context: ready(), choices: [0: "1:2"])
        XCTAssertEqual(StudioStorageCommand.projectFile(chosen)["ams_mapping"] as? [Int], [6, -1])
    }

    func testPrintIsRefusedWithReasonsOutsideTheVerifiedSubset() {
        func problems(_ plate: StudioStorageModelInfo.Plate, _ context: StudioStoragePrinterContext,
                      at path: String = "Benchy.gcode.3mf") -> [String] {
            StudioStoragePrintPlan.build(path: self.path(path), fileName: "Benchy.gcode.3mf", plate: plate, context: context).problems
        }
        XCTAssertEqual(problems(plate(), ready(), at: "cache/Benchy.gcode.3mf"), [StudioStoragePrintPlan.inFolderText])
        XCTAssertEqual(problems(plate(gcode: false), ready()), [StudioStoragePrintPlan.noGcodeText])
        XCTAssertEqual(problems(plate(model: "C12"), ready()), ["This plate was sliced for another printer model (C12), not the H2C."])
        XCTAssertEqual(problems(plate(model: nil), ready()), ["The file doesn't say which printer it was sliced for."])
        XCTAssertEqual(problems(plate(), ready { $0.homeNetwork = false }), ["Connect to this printer with a current storage and control session to print from storage."])
        XCTAssertEqual(problems(plate(), ready { $0.idle = false }), [StudioLANPrintError.printerBusy.errorDescription!])
        XCTAssertEqual(problems(plate(), ready { $0.otherPrintBlocks = "Other print." }), ["Other print."])
        let missingLiveReport = StudioPhoneLaunch.isPhone
            ? "Your iPhone needs a live report from the printer (Printer tab) to match filaments to AMS slots."
            : "Your iPad needs a live report from the printer (Device tab) to match filaments to AMS slots."
        XCTAssertEqual(problems(plate(), ready { $0.slots = nil }), [missingLiveReport])
        XCTAssertEqual(problems(plate(), ready { $0.slots = [] }), ["No loaded slot on the left nozzle has PETG."])
        XCTAssertEqual(problems(plate(), ready { $0.toolheadDiameters = [0: 0.4, 1: 0.6] }),
                       ["The plate needs a 0.4 mm left nozzle; the printer has 0.6 mm."])
        XCTAssertEqual(problems(plate(), ready { $0.nozzlesReported = false }), ["The printer hasn't reported its nozzles yet."])
        // H2C right-nozzle/dynamic routing needs assignment even if rack entries are missing.
        let right = plate(filaments: [.init(id: 2, filamentID: "GFA00", material: "PLA", color: "#FFFFFF", usedGrams: 1)])
        XCTAssertEqual(problems(right, ready()), [StudioStorageRouting.unavailable])
        XCTAssertEqual(problems(plate(dynamic: true), ready()), [StudioStorageRouting.unavailable])
        XCTAssertEqual(problems(right, ready { $0.hasHotendRack = false }), [StudioStorageRouting.unavailable])
        XCTAssertTrue(problems(plate(), ready { $0.printerIsH2C = false }).contains("Print from storage is only available for the H2C."))
    }

    // MARK: Store against the in-memory USB stick

    #if targetEnvironment(simulator)
    private func waitUntil(_ condition: () -> Bool, _ message: String) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out: " + message); return }
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    func testStoreBrowsesDownloadsReadsAndDeletesWithEvidence() async throws {
        let stick = StudioStorageMemoryBrowser(requiresConnection: false)
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), modelHistory: .fixture(session: UUID()))
        let store = StudioStorageStore(makeBrowser: { _ in stick }, availability: { _ in true }, ledgerBlock: { nil },
                                       downloadsRoot: directory.appendingPathComponent("downloads", isDirectory: true))
        store.refresh(device)
        try await waitUntil({ store.listState == .loaded }, "root listing")
        // The printer's own folders (cache; timelapse has its own tab) aren't model folders.
        XCTAssertEqual(store.visibleItems().items.map(\.name), ["Benchy.gcode.3mf", "Calibration cube.3mf"])
        XCTAssertEqual(store.visibleItems().hidden, 1, "notes.txt is not a model; system folders aren't counted")

        let benchy = try XCTUnwrap(store.visibleItems().items.first { $0.name == "Benchy.gcode.3mf" })
        store.download(benchy, device: device)
        XCTAssertNotNil(store.transfer)
        try await waitUntil({ store.downloads[benchy.path] != nil }, "download")
        let download = try XCTUnwrap(store.downloads[benchy.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: download.url.path))
        XCTAssertEqual(download.url.lastPathComponent, "Benchy.gcode.3mf")
        let info = try XCTUnwrap(download.info)
        XCTAssertEqual(info.slicedPlates.map(\.index), [1, 2])
        XCTAssertNotNil(store.image(benchy.path, plate: 1), "plate thumbnail decodes")
        let slots = [StudioBridgePrintSlot(amsID: 128, slotID: 0, material: "PETG", color: "2850E0FF", filamentID: "GFG02", extruder: 1)]
        let context = StudioStoragePrinterContext(homeNetwork: true, idle: true, printerIsH2C: true, slots: slots, nozzlesReported: true,
                                                  toolheadDiameters: [0: 0.4, 1: 0.4], hasHotendRack: true, otherPrintBlocks: nil)
        XCTAssertTrue(StudioStoragePrintPlan.build(path: benchy.path, fileName: benchy.name, plate: info.plates[0], context: context).canPrint)
        XCTAssertTrue(StudioStoragePrintPlan.build(path: benchy.path, fileName: benchy.name, plate: info.plates[1], context: context)
            .problems.contains(StudioStoragePrintPlan.hotendText))

        store.delete(benchy, device: device)
        XCTAssertEqual(store.deleting, benchy.path)
        try await waitUntil({ store.deleting == nil }, "delete")
        XCTAssertEqual(store.notice?.text, "Deleted Benchy.gcode.3mf from printer storage.")
        XCTAssertFalse(store.visibleItems().items.contains { $0.path == benchy.path })
        XCTAssertNil(store.downloads[benchy.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: download.url.path))

        // Folder browsing still works for any folder (cache is hidden from the Models list only).
        let cache = try XCTUnwrap(store.listings[store.currentFolder]?.first { $0.name == "cache" })
        store.open(cache, device: device)
        try await waitUntil({ store.listState == .loaded && store.listings[cache.path] != nil }, "folder listing")
        XCTAssertEqual(store.currentFolder, cache.path)
        XCTAssertEqual(store.visibleItems().items.map(\.name), ["Bracket.gcode.3mf"])
        store.goUp(device: device)
        XCTAssertEqual(store.currentFolder, .root)

        store.switchTab(.timelapse, device: device)
        try await waitUntil({ store.listState == .loaded && store.listings[self.path("timelapse")] != nil }, "timelapse listing")
        XCTAssertEqual(store.visibleItems().items.map(\.name), ["video_2026-10-17_14-03-22.mp4", "video_2026-10-16_09-12-05.mp4"])
        store.sort = .size
        XCTAssertEqual(store.visibleItems().items.first?.name, "video_2026-10-17_14-03-22.mp4")
    }

    func testChangedFileOnTheStickInvalidatesTheReviewedCopy() async throws {
        let stick = StudioStorageMemoryBrowser(requiresConnection: false)
        let device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(), modelHistory: .fixture(session: UUID()))
        let store = StudioStorageStore(makeBrowser: { _ in stick }, availability: { _ in true }, ledgerBlock: { nil },
                                       downloadsRoot: directory.appendingPathComponent("downloads", isDirectory: true))
        store.refresh(device)
        try await waitUntil({ store.listState == .loaded }, "root listing")
        let benchy = try XCTUnwrap(store.visibleItems().items.first { $0.name == "Benchy.gcode.3mf" })
        store.download(benchy, device: device)
        try await waitUntil({ store.downloads[benchy.path] != nil }, "download")
        let reviewed = try XCTUnwrap(store.downloads[benchy.path])
        XCTAssertEqual(reviewed.size, benchy.size); XCTAssertEqual(reviewed.modified, benchy.modified)
        XCTAssertEqual(reviewed.sha256, try StudioStorageStore.sha256(of: reviewed.url))
        XCTAssertEqual(store.copyMatchesListing(benchy.path), true)
        let verified = await store.verifyStoredCopy(benchy.path, device: device)
        XCTAssertNil(verified, "unchanged file: same entry, same SHA-256")
        XCTAssertNil(store.verifying)

        // Same size and time, different bytes: only the SHA-256 check can see it.
        let original = try Data(contentsOf: reviewed.url)
        var altered = original; altered[altered.count - 1] ^= 0xFF
        stick.replace(benchy.path, data: altered, modified: try XCTUnwrap(benchy.modified))
        let mismatch = await store.verifyStoredCopy(benchy.path, device: device)
        XCTAssertEqual(mismatch, StudioStorageStore.changedText)
        XCTAssertNil(store.downloads[benchy.path], "the reviewed copy no longer stands for the file")

        // A newer file under the same name: the next listing drops the copy.
        store.download(benchy, device: device)
        try await waitUntil({ store.downloads[benchy.path] != nil }, "second download")
        stick.replace(benchy.path, data: original + Data("newer slice".utf8), modified: Date())
        store.refresh(device)
        try await waitUntil({ store.listState == .loaded && store.downloads[benchy.path] == nil }, "stale copy dropped")
        XCTAssertNil(store.copyMatchesListing(benchy.path))
    }

    func testFixtureStickAnswersOnlyKnownFilesAndDeletesOnce() async throws {
        let stick = StudioStorageMemoryBrowser(requiresConnection: false)
        XCTAssertTrue(stick.contains(path("Benchy.gcode.3mf")))
        let confirmation = try PrinterStorageDeleteConfirmation(file: path("notes.txt"))
        try await stick.delete(confirmation)
        do { try await stick.delete(try PrinterStorageDeleteConfirmation(file: path("notes.txt"))); XCTFail("Deleted twice") }
        catch { XCTAssertEqual(error as? StudioStorageError, .notFound) }
        do { _ = try await stick.list(path("missing")); XCTFail("Listed a missing folder") }
        catch { XCTAssertEqual(error as? StudioStorageError, .notFound) }
    }
    #endif

    func testBatchDeleteSummaryCountsWhatTheListingConfirmed() {
        XCTAssertEqual(StudioStorageStore.batchSummary(deleted: 3, of: 3), "Deleted 3 files from printer storage.")
        XCTAssertEqual(StudioStorageStore.batchSummary(deleted: 1, of: 1), "Deleted 1 file from printer storage.")
        XCTAssertEqual(StudioStorageStore.batchSummary(deleted: 1, of: 3), "Deleted 1 of 3 files.")
    }
}
