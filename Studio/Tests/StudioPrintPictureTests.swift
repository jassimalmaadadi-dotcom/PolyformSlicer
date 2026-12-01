import Foundation
import PrinterFileTransfer
import UIKit
import XCTest
@testable import Studio

/// The picture of the print on the Device screen: read from the first bytes
/// of the print's file on the printer, once per print.
@MainActor final class StudioPrintPictureTests: XCTestCase {
    // MARK: Fixtures

    private func png(_ side: Int = 48, color: UIColor = .systemOrange) -> Data {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            color.setFill(); context.fill(CGRect(x: side / 4, y: side / 4, width: side / 2, height: side / 2))
        }
    }

    private func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xff), UInt8((value >> 8) & 0xff)] }
    private func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 0xff) } }
    private func be32(_ value: UInt32) -> [UInt8] { (0..<4).reversed().map { UInt8((value >> (8 * $0)) & 0xff) } }

    /// An archive laid out as Bambu's exporter writes it: every entry's sizes
    /// are zero in its header and follow the data in a descriptor.
    private func streamed(_ entries: [(name: String, data: Data, method: Int)], signedDescriptor: Bool = true,
                          descriptorCRC: ((String, UInt32) -> UInt32)? = nil) -> Data {
        var out: [UInt8] = []
        for entry in entries {
            out += [0x50, 0x4b, 3, 4] + le16(20) + le16(0x808) + le16(entry.method) + le16(0) + le16(0)
            out += le32(0) + le32(0) + le32(0) + le16(entry.name.utf8.count) + le16(0)
            out += Array(entry.name.utf8) + Array(entry.data)
            let crc = StudioStorageZip.crc32(entry.data)
            if signedDescriptor { out += [0x50, 0x4b, 7, 8] }
            out += le32(descriptorCRC?(entry.name, crc) ?? crc) + le32(UInt32(entry.data.count)) + le32(UInt32(entry.data.count))
        }
        return Data(out)
    }

    private func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
        let typed = Array(type.utf8) + body
        return be32(UInt32(body.count)) + typed + be32(StudioStorageZip.crc32(Data(typed)))
    }

    private var junk: Data { Data((0..<5000).map { UInt8(($0 * 13 + 5) % 251) }) }

    // MARK: The archive prefix

    func testReadsThePlatePictureFromAPrintFilesFirstBytes() {
        let picture = png()
        let archive = streamed([("[Content_Types].xml", junk, 8), ("Metadata/plate_1.png", picture, 0),
                                ("Metadata/plate_1_small.png", png(16), 0), ("Metadata/plate_1.gcode", junk + junk + junk, 8)])
        XCTAssertEqual(StudioPrintPictureArchive.platePicture(in: archive, plate: 1), picture)
        XCTAssertEqual(StudioPrintPictureArchive.platePicture(in: archive, plate: nil), picture, "One plate picture needs no plate number")
        // The prefix may end anywhere after the picture: inside the G-code, or right at the picture's end.
        let end = archive.range(of: picture)!.upperBound
        XCTAssertEqual(StudioPrintPictureArchive.platePicture(in: archive.prefix(end + 9000), plate: 1), picture)
        XCTAssertEqual(StudioPrintPictureArchive.platePicture(in: archive.prefix(end), plate: 1), picture,
                       "Without the descriptor in reach, the picture's own chunk checksums are the proof")
        XCTAssertEqual(StudioPrintPictureArchive.platePicture(in: streamed([("Metadata/plate_1.png", picture, 0)], signedDescriptor: false), plate: 1), picture)
    }

    func testOnlyTheFullPlatePictureCounts() {
        let archive = streamed([("Metadata/plate_1_small.png", png(16), 0), ("Metadata/top_1.png", png(), 0),
                                ("Metadata/pick_1.png", png(), 0), ("Metadata/plate_no_light_1.png", png(), 0)])
        XCTAssertTrue(StudioPrintPictureArchive.platePictures(in: archive).isEmpty)
        XCTAssertEqual(StudioPrintPictureArchive.plateNumber("Metadata/plate_7.png"), 7)
        XCTAssertEqual(StudioPrintPictureArchive.plateNumber("Metadata/plate_36.png"), 36)
        for name in ["Metadata/plate_0.png", "Metadata/plate_37.png", "Metadata/plate_01.png", "Metadata/plate_1.PNG",
                     "metadata/plate_1.png", "Metadata/plate_1.png.bak", "x/Metadata/plate_1.png", "Metadata/plate_-1.png"] {
            XCTAssertNil(StudioPrintPictureArchive.plateNumber(name), name)
        }
    }

    func testPicksThePrintedPlateAndNeverGuessesBetweenSeveral() {
        let first = png(color: .systemBlue), second = png(color: .systemGreen)
        let archive = streamed([("Metadata/plate_1.png", first, 0), ("Metadata/plate_1_small.png", png(16), 0),
                                ("Metadata/plate_2.png", second, 0)])
        XCTAssertEqual(StudioPrintPictureArchive.platePicture(in: archive, plate: 2), second)
        XCTAssertEqual(StudioPrintPictureArchive.platePicture(in: archive, plate: 1), first)
        XCTAssertNil(StudioPrintPictureArchive.platePicture(in: archive, plate: 3))
        XCTAssertNil(StudioPrintPictureArchive.platePicture(in: archive, plate: nil), "Two plates and no plate number: no picture")
    }

    func testATruncatedOrDamagedPictureIsRefused() {
        let picture = png()
        let archive = streamed([("Metadata/plate_1.png", picture, 0)])
        let start = archive.range(of: picture)!.lowerBound
        XCTAssertNil(StudioPrintPictureArchive.platePicture(in: archive.prefix(start + picture.count - 3), plate: 1), "Cut short")
        var damaged = archive
        damaged[start + picture.count / 2] ^= 0x40
        XCTAssertNil(StudioPrintPictureArchive.platePicture(in: damaged, plate: 1), "A chunk checksum fails")
        let wrongSeal = streamed([("Metadata/plate_1.png", picture, 0)], descriptorCRC: { _, crc in crc ^ 1 })
        XCTAssertNil(StudioPrintPictureArchive.platePicture(in: wrongSeal, plate: 1), "The archive's checksum disagrees")
        XCTAssertNil(StudioPrintPictureArchive.platePicture(in: streamed([("Metadata/plate_1.png", junk, 0)]), plate: 1), "Not a PNG")
        XCTAssertNil(StudioPrintPictureArchive.platePicture(in: Data(), plate: 1))
        XCTAssertNil(StudioPrintPictureArchive.platePicture(in: Data([0x50, 0x4b, 3, 4]), plate: 1))
    }

    func testAbsurdPictureSizesAreRefused() {
        let magic: [UInt8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
        func handmade(width: UInt32, height: UInt32) -> Data {
            Data(magic + chunk("IHDR", be32(width) + be32(height) + [8, 6, 0, 0, 0]) + chunk("IEND", []))
        }
        let fine = handmade(width: 512, height: 512)
        XCTAssertEqual(StudioPrintPictureArchive.pngLength([UInt8](fine), at: 0), fine.count)
        for (width, height) in [(UInt32(0), UInt32(10)), (10, 0), (5000, 10), (10, 70_000)] {
            XCTAssertNil(StudioPrintPictureArchive.pngLength([UInt8](handmade(width: width, height: height)), at: 0), "\(width)x\(height)")
        }
        let noHeader = Data(magic + chunk("IDAT", [1, 2, 3]) + chunk("IEND", []))
        XCTAssertNil(StudioPrintPictureArchive.pngLength([UInt8](noHeader), at: 0), "IHDR must come first")
        let endless = Data(magic + chunk("IHDR", be32(8) + be32(8) + [8, 6, 0, 0, 0]) + chunk("tEXt", Array(repeating: 65, count: 64)))
        XCTAssertNil(StudioPrintPictureArchive.pngLength([UInt8](endless), at: 0), "No IEND in reach")
    }

    func testPicturesWithSizesInTheHeaderAreReadToo() {
        let picture = png()
        let archive = StudioStorageZip.archive([(name: "[Content_Types].xml", data: junk, deflate: true),
                                                (name: "Metadata/plate_3.png", data: picture, deflate: false),
                                                (name: "Metadata/plate_4.png", data: png(color: .systemTeal), deflate: true)])
        XCTAssertEqual(StudioPrintPictureArchive.platePicture(in: archive, plate: 3), picture)
        XCTAssertNotNil(StudioPrintPictureArchive.platePicture(in: archive, plate: 4))
    }

    // MARK: Which file

    func testTheReportedFileComesFirstThenThePrintersCacheFolder() {
        typealias Job = StudioPrintPictureJob
        XCTAssertEqual(Job.candidateFiles(file: "native-1234.gcode.3mf", jobName: "Bracket"),
                       ["native-1234.gcode.3mf", "cache/native-1234.gcode.3mf", "Bracket.gcode.3mf", "cache/Bracket.gcode.3mf"])
        XCTAssertEqual(Job.candidateFiles(file: "/sdcard/cache/Vase.3mf", jobName: nil), ["cache/Vase.3mf"])
        XCTAssertEqual(Job.candidateFiles(file: "/usb/Vase.gcode.3mf", jobName: "Vase.gcode.3mf"), ["Vase.gcode.3mf", "cache/Vase.gcode.3mf"])
        XCTAssertEqual(Job.candidateFiles(file: "/data/Metadata/plate_1.gcode", jobName: "Bracket"),
                       ["Bracket.gcode.3mf", "cache/Bracket.gcode.3mf"], "The printer's working copy is not on its storage")
        XCTAssertEqual(Job.candidateFiles(file: "/data/Metadata/plate_1.gcode", jobName: " "), [])
        XCTAssertEqual(Job.candidateFiles(file: "plate.gcode", jobName: "a/b"), [], "A name with a folder in it is not guessed at")
        XCTAssertNil(Job(printerSerialSHA256: "abc", jobID: nil, taskID: nil, file: "/data/Metadata/plate_1.gcode", jobName: nil, plate: 1))
    }

    func testOnePrintHasOneKeyAcrossReconnects() throws {
        func job(_ file: String, jobID: String? = "7", serial: String = "serial-a") throws -> StudioPrintPictureJob {
            try XCTUnwrap(StudioPrintPictureJob(printerSerialSHA256: serial, jobID: jobID, taskID: nil, file: file, jobName: nil, plate: nil))
        }
        XCTAssertEqual(try job("a.gcode.3mf").key, try job("a.gcode.3mf").key)
        XCTAssertNotEqual(try job("a.gcode.3mf").key, try job("b.gcode.3mf").key)
        XCTAssertNotEqual(try job("a.gcode.3mf").key, try job("a.gcode.3mf", jobID: "8").key)
        XCTAssertNotEqual(try job("a.gcode.3mf").key, try job("a.gcode.3mf", serial: "serial-b").key)
        XCTAssertNotEqual(try job("ab.3mf", jobID: "c").key, try job("b.3mf", jobID: "ca").key, "Parts are length-prefixed")
        XCTAssertEqual(try job("a.gcode.3mf").key.count, 64)
    }

    // MARK: Once per print

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock(); private var values: [String] = []
        func add(_ value: String) { lock.withLock { values.append(value) } }
        var all: [String] { lock.withLock { values } }
    }
    private struct Offline: Error {}

    private func folder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("print-picture-tests-" + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func job(file: String = "native-1.gcode.3mf", name: String? = nil, plate: Int? = 1) -> StudioPrintPictureJob {
        StudioPrintPictureJob(printerSerialSHA256: "serial", jobID: "42", taskID: nil, file: file, jobName: name, plate: plate)!
    }

    func testThePrinterIsAskedOncePerPrintAndTheCopyIsKept() async {
        let directory = folder(), calls = Calls(), picture = png()
        let archive = streamed([("Metadata/plate_1.png", picture, 0), ("Metadata/plate_1.gcode", junk, 8)])
        let reader: StudioPrintPictureStore.Reader = { file, limit in
            calls.add(file.description + " \(limit)"); return archive
        }
        let store = StudioPrintPictureStore(directory: directory, fixture: nil)
        XCTAssertNil(store.image(for: job()))
        await store.load(job(), reader: reader)
        XCTAssertNotNil(store.image(for: job())); XCTAssertTrue(store.isSettled(job()))
        await store.load(job(), reader: reader)
        XCTAssertEqual(calls.all.count, 1, "The second look at the same print asks nothing")
        XCTAssertTrue(calls.all[0].hasSuffix(" \(StudioPrintPictureArchive.prefixBytes)"), "Only the first two megabytes are read")
        XCTAssertNil(store.image(for: job(file: "native-2.gcode.3mf")), "Another print never shows this picture")

        // After a relaunch, and away from home: the saved copy answers.
        let relaunched = StudioPrintPictureStore(directory: directory, fixture: nil)
        await relaunched.load(job(), reader: nil)
        XCTAssertNotNil(relaunched.image(for: job())); XCTAssertEqual(calls.all.count, 1)
    }

    func testAMissingFileMovesOnToTheNextNameThenThePrintIsLeftAlone() async {
        let calls = Calls(), picture = png()
        let archive = streamed([("Metadata/plate_1.png", picture, 0)])
        let found: StudioPrintPictureStore.Reader = { file, _ in
            calls.add(file.description)
            if !file.description.contains("cache/") { throw StudioPrintPictureStore.FileMissing() }
            return archive
        }
        let store = StudioPrintPictureStore(directory: folder(), fixture: nil)
        await store.load(job(), reader: found)
        XCTAssertNotNil(store.image(for: job())); XCTAssertEqual(calls.all.count, 2)

        let nowhere = Calls()
        let missing: StudioPrintPictureStore.Reader = { file, _ in nowhere.add(file.description); throw StudioPrintPictureStore.FileMissing() }
        let other = job(file: "native-9.gcode.3mf", name: "Bracket")
        await store.load(other, reader: missing)
        XCTAssertNil(store.image(for: other)); XCTAssertTrue(store.isSettled(other))
        XCTAssertEqual(nowhere.all.count, 4, "Every likely name once")
        await store.load(other, reader: missing)
        XCTAssertEqual(nowhere.all.count, 4, "The printer answered: it is not asked again")
    }

    func testAFileWithoutAPictureLeavesThePlainBlockAndAsksNoMore() async {
        let calls = Calls(), noPicture = streamed([("Metadata/plate_1.gcode", junk, 8)])
        let reader: StudioPrintPictureStore.Reader = { file, _ in calls.add(file.description); return noPicture }
        let store = StudioPrintPictureStore(directory: folder(), fixture: nil)
        await store.load(job(), reader: reader)
        XCTAssertNil(store.image(for: job())); XCTAssertTrue(store.isSettled(job()))
        let asked = calls.all.count
        await store.load(job(), reader: reader)
        XCTAssertEqual(calls.all.count, asked)
    }

    func testConnectionTroubleIsTriedAgainLaterThreeTimesAtMost() async {
        let calls = Calls()
        let offline: StudioPrintPictureStore.Reader = { file, _ in calls.add(file.description); throw Offline() }
        var clock: TimeInterval = 1000
        let store = StudioPrintPictureStore(directory: folder(), uptime: { clock }, fixture: nil)
        await store.load(job(), reader: offline)
        XCTAssertEqual(calls.all.count, 1, "Trouble with the connection stops this attempt at the first file")
        XCTAssertFalse(store.isSettled(job()))
        await store.load(job(), reader: offline)
        XCTAssertEqual(calls.all.count, 1, "Not again within the minute")
        clock += StudioPrintPictureStore.retrySeconds + 1
        await store.load(job(), reader: offline)
        clock += StudioPrintPictureStore.retrySeconds + 1
        await store.load(job(), reader: offline)
        XCTAssertEqual(calls.all.count, 3); XCTAssertTrue(store.isSettled(job()))
        clock += 10_000
        await store.load(job(), reader: offline)
        XCTAssertEqual(calls.all.count, 3, "Three attempts per print in one run")
    }

    func testWithoutThePrinterInReachNothingIsAskedAndOldCopiesAreDropped() async throws {
        let directory = folder(), picture = png()
        let first = StudioPrintPictureStore(directory: directory, fixture: nil)
        let archive = streamed([("Metadata/plate_1.png", picture, 0)])
        await first.load(job(), reader: { _, _ in archive })
        let saved = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(try Data(contentsOf: saved), picture, "The saved copy is the printer's picture, byte for byte")

        let away = StudioPrintPictureStore(directory: directory, fixture: nil)
        await away.load(job(file: "never-seen.gcode.3mf"), reader: nil)
        XCTAssertNil(away.image(for: job(file: "never-seen.gcode.3mf")))
        XCTAssertFalse(away.isSettled(job(file: "never-seen.gcode.3mf")), "It can still be fetched once the printer is in reach")

        // Four days later the copy is too old to be this print's.
        let later = Date().addingTimeInterval(4 * 86_400)
        let stale = StudioPrintPictureStore(directory: directory, now: { later }, fixture: nil)
        await stale.load(job(), reader: nil)
        XCTAssertNil(stale.image(for: job()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
    }

    func testADamagedSavedCopyIsNotShown() async throws {
        let directory = folder(), picture = png()
        let first = StudioPrintPictureStore(directory: directory, fixture: nil)
        let archive = streamed([("Metadata/plate_1.png", picture, 0)])
        await first.load(job(), reader: { _, _ in archive })
        let saved = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        try Data(picture.prefix(picture.count / 2)).write(to: saved)
        let reopened = StudioPrintPictureStore(directory: directory, fixture: nil)
        await reopened.load(job(), reader: nil)
        XCTAssertNil(reopened.image(for: job()))
    }
}
