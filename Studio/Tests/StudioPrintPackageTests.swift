import XCTest
import CryptoKit
@testable import Studio

final class StudioPrintPackageTests: XCTestCase {
    func testCutoutThumbnailWarningExplainsWhichPartFailed() {
        let reason = "Print package: negative-volume thumbnails require resolved surfaces; export the editable project instead"
        let failure = StudioPrintPackageFailurePresentation(reason)
        XCTAssertEqual(failure.technicalDetails, reason)
        XCTAssertEqual(failure.message, "Polyform Slicer couldn’t create the plate image needed for the print file.")
        XCTAssertEqual(StudioEngineMessage.sliceWarning("Print package unavailable: " + reason),
                       "You can preview this slice. Polyform Slicer couldn’t create the plate image needed for the print file.")
    }

    func testKnownPrimeTowerFailureKeepsExactDiagnosticWithoutAdvisingSettingsRemoval() {
        let raw = "Print package: wipe-tower first-layer area/height export is not qualified; disable the tower or export editable project"
        let presentation = StudioPrintPackageFailurePresentation(raw)
        XCTAssertTrue(presentation.message.contains("Prime tower"))
        XCTAssertTrue(presentation.message.contains("Nothing was sent"))
        XCTAssertFalse(presentation.message.contains("disable"))
        XCTAssertEqual(presentation.technicalDetails, raw)
    }

    func testNozzleRoutingFailureIsPlainAndKeepsTheDiagnostic() {
        let raw = "Print package: automatic routing changed a used logical extruder; select Manual material routing before package export"
        let presentation = StudioPrintPackageFailurePresentation(raw)
        XCTAssertTrue(presentation.message.contains("Under Nozzles, choose Custom"))
        XCTAssertTrue(presentation.message.contains("Nothing was sent"))
        XCTAssertFalse(presentation.message.contains("logical extruder"))
        XCTAssertEqual(presentation.technicalDetails, raw)
    }

    func testOtherPackageFailuresRemainUnmodified() {
        for raw in ["The package changed. Slice again.", "Model name: wipe-tower first-layer", ""] {
            let presentation = StudioPrintPackageFailurePresentation(raw)
            XCTAssertEqual(presentation.message, raw)
            XCTAssertNil(presentation.technicalDetails)
        }
    }

    func testProjectAndPaintedPackageFailuresStateWhatWasPreserved() {
        for importDetail in ["Expanded project has ambiguous material row extents",
                             "3MF print setup: ProfileCatalog: nozzle flow/count configuration does not match logical extruder count"] {
            let open = StudioPrintPackageFailurePresentation(importDetail)
            XCTAssertTrue(open.message.contains("saved filament settings"))
            XCTAssertTrue(open.message.contains("Review its print setup in Bambu Studio"))
            XCTAssertTrue(open.message.contains("original 3MF is unchanged"))
            XCTAssertEqual(open.technicalDetails, importDetail)
        }

        let saveDetail = "3MF round-trip verification failed at /config/filament_prime_volume"
        let save = StudioPrintPackageFailurePresentation(saveDetail + "; destination untouched; staging retained for diagnosis")
        XCTAssertTrue(save.message.contains("No file was replaced"))
        XCTAssertEqual(save.technicalDetails, saveDetail)

        let paintedDetail = StudioPrintPackageFailurePresentation.paintedSurfaceError
        let print = StudioPrintPackageFailurePresentation(paintedDetail)
        XCTAssertTrue(print.message.contains("couldn't make a print file"))
        XCTAssertTrue(print.message.contains("model and colors are unchanged"))
        XCTAssertEqual(print.technicalDetails, paintedDetail)
        XCTAssertEqual(StudioEngineMessage.sliceWarning("Print package unavailable: " + paintedDetail),
                       "Preview is ready. Polyform Slicer couldn't make a print file from this painted model.")
    }

    private let source = String(repeating: "a", count: 40)
    private func fixture(_ data: Data) throws -> (URL, StudioPrintPackage, [String: Any]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("package-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("slice.gcode.3mf")
        try data.write(to: url)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let receipt: [String: Any] = ["schema_version": 1, "structurally_verified": true, "physical_print_qualified": false,
                                      "revision": 7, "source_sha": source, "archive_sha256": hash,
                                      "gcode_sha256": String(repeating: "b", count: 64), "path": url.path]
        return (folder, try StudioPrintPackage(path: url.path, receipt: receipt, expectedRevision: 7, sourceCommit: source), receipt)
    }
    func testVerifiedCopyMatchesBytesAndKeepsSource() throws {
        let data = Data((0..<200_000).map { UInt8($0 % 251) })
        let (folder, package, _) = try fixture(data)
        let copied = try package.prepareExport(in: folder.appendingPathComponent("Exports"), filename: "Benchy.gcode.3mf")
        XCTAssertEqual(try Data(contentsOf: copied), data)
        XCTAssertEqual(try Data(contentsOf: package.url), data)
        XCTAssertNotEqual(copied, package.url)
        XCTAssertEqual(copied.lastPathComponent, "Benchy.gcode.3mf")
    }
    func testChangedPackageRejectsAndCleansOnlyOwnedCopy() throws {
        let (folder, package, _) = try fixture(Data("verified".utf8))
        let exports = folder.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: false)
        let previous = exports.appendingPathComponent("previous.gcode.3mf")
        try Data("prior".utf8).write(to: previous)
        try Data("tampered".utf8).write(to: package.url)
        XCTAssertThrowsError(try package.prepareExport(in: exports, filename: "New.gcode.3mf"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: exports.path), ["previous.gcode.3mf"])
        XCTAssertEqual(try Data(contentsOf: previous), Data("prior".utf8))
    }
    func testStaleOrUnverifiedReceiptsReject() throws {
        let (_, package, receipt) = try fixture(Data("test".utf8))
        XCTAssertThrowsError(try StudioPrintPackage(path: package.url.path, receipt: receipt, expectedRevision: 8, sourceCommit: source))
        for (key, value) in [("structurally_verified", false as Any), ("physical_print_qualified", true as Any),
                             ("structurally_verified", 1 as Any), ("schema_version", true as Any),
                             ("archive_sha256", "bad" as Any), ("source_sha", "other" as Any), ("path", "/different.gcode.3mf" as Any)] {
            var invalid = receipt; invalid[key] = value
            XCTAssertThrowsError(try StudioPrintPackage(path: package.url.path, receipt: invalid, expectedRevision: 7, sourceCommit: source))
        }
    }
    func testExportNameCannotEscapeDirectory() throws {
        let (folder, package, _) = try fixture(Data("test".utf8))
        for name in ["../Other.gcode.3mf", "/Other.gcode.3mf", "wrong.gcode", ""] {
            XCTAssertThrowsError(try package.prepareExport(in: folder.appendingPathComponent("Exports"), filename: name))
        }
    }
    func testUnicodeExportNameFitsAndRetainsFormat() {
        XCTAssertEqual(StudioPackageExportRequest.filename(for: "Benchy"), "Benchy.gcode.3mf")
        XCTAssertEqual(StudioPackageExportRequest.filename(for: "../a/b\n"), "-a-b-.gcode.3mf")
        XCTAssertEqual(StudioPackageExportRequest.filename(for: "..."), "Print.gcode.3mf")
        let name = StudioPackageExportRequest.filename(for: String(repeating: "🛶é", count: 100))
        XCTAssertTrue(name.hasSuffix(".gcode.3mf"))
        XCTAssertLessThanOrEqual(name.decomposedStringWithCanonicalMapping.utf8.count, 210)
        XCTAssertFalse(name.contains("/"))
    }
    private func collectionFixture() throws -> (URL, StudioSlicedPlateCollection, [String: Any]) {
        let (folder, single, old) = try fixture(Data("verified all-plate archive fixture".utf8))
        var receipt = old
        receipt["schema_version"] = 2; receipt["artifact_kind"] = "sliced_plate_collection"
        receipt.removeValue(forKey: "gcode_sha256")
        receipt["plates"] = [
            ["plate_index": 0, "plate_number": 1, "name": "Empty", "sliced": false],
            ["plate_index": 1, "plate_number": 2, "name": "Mixed flow", "sliced": true,
             "gcode_member": "Metadata/plate_2.gcode", "gcode_sha256": String(repeating: "c", count: 64), "gcode_md5": String(repeating: "D", count: 32)]
        ] as [[String: Any]]
        let collection = try StudioSlicedPlateCollection(path: single.url.path, receipt: receipt, expectedRevision: 7,
            sourceCommit: source, expectedPlateCount: 2, expectedSlicedPlates: [1])
        return (folder, collection, receipt)
    }
    func testCollectionExportsVerifiedBytesButCannotBecomeSinglePrintPackage() throws {
        let (folder, collection, receipt) = try collectionFixture()
        XCTAssertEqual(collection.plateCount, 2); XCTAssertEqual(collection.slicedPlates, [1])
        let copy = try collection.prepareExport(in: folder.appendingPathComponent("Exports"), filename: "All plates.gcode.3mf")
        XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: collection.url))
        XCTAssertNotEqual(copy, collection.url)
        XCTAssertThrowsError(try StudioPrintPackage(path: collection.url.path, receipt: receipt, expectedRevision: 7, sourceCommit: source))
        var wrongSchema = receipt; wrongSchema["schema_version"] = 1
        XCTAssertThrowsError(try StudioPrintPackage(path: collection.url.path, receipt: wrongSchema, expectedRevision: 7, sourceCommit: source))
        let (_, single, singleReceipt) = try fixture(Data("single".utf8))
        XCTAssertThrowsError(try StudioSlicedPlateCollection(path: single.url.path, receipt: singleReceipt, expectedRevision: 7,
            sourceCommit: source, expectedPlateCount: 1, expectedSlicedPlates: [0]))
    }
    func testCollectionRejectsStaleMissingDuplicateOrReorderedPlateIdentity() throws {
        let (_, collection, receipt) = try collectionFixture()
        func check(_ candidate: [String: Any], revision: UInt64 = 7, indices: [Int] = [1]) {
            XCTAssertThrowsError(try StudioSlicedPlateCollection(path: collection.url.path, receipt: candidate, expectedRevision: revision,
                sourceCommit: source, expectedPlateCount: 2, expectedSlicedPlates: indices))
        }
        check(receipt, revision: 8); check(receipt, indices: [0]); check(receipt, indices: [1, 1])
        for (key, value) in [("schema_version", true as Any), ("physical_print_qualified", true as Any),
                             ("structurally_verified", 1 as Any), ("artifact_kind", "print" as Any),
                             ("gcode_member", "Metadata/plate_2.gcode" as Any), ("archive_sha256", "bad" as Any)] {
            var bad = receipt; bad[key] = value; check(bad)
        }
        let original = try XCTUnwrap(receipt["plates"] as? [[String: Any]])
        var bad = receipt; bad["plates"] = Array(original.reversed()); check(bad)
        bad["plates"] = [original[1], original[1]]; check(bad)
        bad["plates"] = [original[1]]; check(bad)
        for (key, value) in [("gcode_member", "Metadata/plate_1.gcode" as Any), ("gcode_sha256", "bad" as Any),
                             ("gcode_md5", "bad" as Any), ("sliced", 1 as Any)] {
            var rows = original; rows[1][key] = value; bad = receipt; bad["plates"] = rows; check(bad)
        }
        var rows = original; rows[0]["gcode_member"] = "Metadata/plate_1.gcode"
        bad = receipt; bad["plates"] = rows; check(bad)
    }
    func testCollectionChangedBytesRefuseFilesCopyAndPreservePreviousExport() throws {
        let (folder, collection, _) = try collectionFixture()
        let exports = folder.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: false)
        let prior = exports.appendingPathComponent("previous.gcode.3mf")
        try Data("prior".utf8).write(to: prior)
        try Data("changed".utf8).write(to: collection.url)
        XCTAssertThrowsError(try collection.prepareExport(in: exports, filename: "All plates.gcode.3mf"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: exports.path), ["previous.gcode.3mf"])
        XCTAssertEqual(try Data(contentsOf: prior), Data("prior".utf8))
    }

}
