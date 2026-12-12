import Foundation
import CryptoKit
import CoreFoundation
import ImageIO
import UniformTypeIdentifiers

/// A local, immutable package copy. The system Files picker owns destination
/// permissions and copying; the app does not load an entire archive into Data.
struct StudioPackageExportRequest: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let x2dPlatePreview: Data?
    let x2dHotends: [Int]
    let x2dAMS: StudioNozzleGrouping.X2DUSBAMS?

    init(url: URL) {
        self.url = url
        x2dPlatePreview = nil
        x2dHotends = []
        x2dAMS = nil
    }

    init(url: URL, x2dPlate: Int, hotends: [Int], ams: StudioNozzleGrouping.X2DUSBAMS? = nil) throws {
        self.url = url
        x2dAMS = ams
        x2dHotends = hotends
        let stem = "Metadata/plate_\(x2dPlate)"
        guard let archive = try? StudioStorageZip(url: url),
              let preview = try? archive.data(stem + ".png", limit: 2 << 20),
              let small = try? archive.data(stem + "_small.png", limit: 256 << 10),
              Self.isPlatePNG(preview, dimension: 512), Self.isPlatePNG(small, dimension: 128) else {
            throw StudioPrintPackageError.invalidPlatePreview
        }
        x2dPlatePreview = preview
    }

    private static func isPlatePNG(_ data: Data, dimension: Int) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
        return image.width == dimension && image.height == dimension
    }

    static func filename(for title: String) -> String {
        let cleaned = title.unicodeScalars.map { scalar -> String in
            if CharacterSet.controlCharacters.contains(scalar) || "/\\:".unicodeScalars.contains(scalar) { return "-" }
            return String(scalar)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        var base = "", bytes = 0
        for character in cleaned {
            let next = String(character)
            let size = max(next.utf8.count, next.decomposedStringWithCanonicalMapping.utf8.count)
            guard bytes + size <= 200 else { break }
            base.append(character); bytes += size
        }
        while base.hasPrefix(".") { base.removeFirst() }
        if base.isEmpty { base = "Print" }
        return base + ".gcode.3mf"
    }
}


/// A verified local artifact, never a statement that a printer accepted it.
struct StudioPrintPackage: Equatable, Sendable {
    let url: URL
    let revision: UInt64
    let archiveSHA256: String
    let gcodeSHA256: String
    let sourceCommit: String

    init(path: String, receipt: [String: Any], expectedRevision: UInt64, sourceCommit: String) throws {
        guard let schema = receipt["schema_version"] as? NSNumber,
              CFGetTypeID(schema) != CFBooleanGetTypeID(), schema.stringValue == "1",
              Self.jsonBool(receipt["structurally_verified"]) == true,
              Self.jsonBool(receipt["physical_print_qualified"]) == false,
              let number = receipt["revision"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.stringValue == String(expectedRevision),
              receipt["source_sha"] as? String == sourceCommit,
              sourceCommit.count == 40, Self.isHex(sourceCommit),
              let hash = receipt["archive_sha256"] as? String, hash.count == 64, Self.isHex(hash),
              let gcodeHash = receipt["gcode_sha256"] as? String, gcodeHash.count == 64, Self.isHex(gcodeHash),
              receipt["path"] as? String == path,
              path.hasPrefix("/"), path.hasSuffix(".gcode.3mf") else {
            throw StudioPrintPackageError.invalidReceipt
        }
        url = URL(fileURLWithPath: path).standardizedFileURL
        revision = expectedRevision
        archiveSHA256 = hash.lowercased(); gcodeSHA256 = gcodeHash.lowercased()
        self.sourceCommit = sourceCommit
    }

    fileprivate static func isHex(_ text: String) -> Bool {
        text.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }
    fileprivate static func jsonBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// Stage a fresh named copy and verify its bytes before presenting Files.
    /// The copy is chunk-hashed, so a large archive does not become one Data.
    /// A failed attempt removes only its newly created export directory.
    func prepareExport(in exports: URL, filename: String) throws -> URL {
        try StudioSlicedArchiveCopy.prepare(url: url, archiveSHA256: archiveSHA256, in: exports, filename: filename)
    }
}


/// Export-only collection identity. There is intentionally no conversion to
/// StudioPrintPackage, no top-level print member, and no print submission API.
struct StudioSlicedPlateCollection: Equatable, Sendable {
    let url: URL
    let revision: UInt64
    let archiveSHA256: String
    let sourceCommit: String
    let plateCount: Int
    let slicedPlates: [Int]

    init(path: String, receipt: [String: Any], expectedRevision: UInt64, sourceCommit: String,
         expectedPlateCount: Int, expectedSlicedPlates: [Int]) throws {
        func integer(_ value: Any?) -> UInt64? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let value = UInt64(number.stringValue) else { return nil }
            return value
        }
        guard integer(receipt["schema_version"]) == 2,
              receipt["artifact_kind"] as? String == "sliced_plate_collection",
              StudioPrintPackage.jsonBool(receipt["structurally_verified"]) == true,
              StudioPrintPackage.jsonBool(receipt["physical_print_qualified"]) == false,
              integer(receipt["revision"]) == expectedRevision,
              receipt["source_sha"] as? String == sourceCommit,
              sourceCommit.count == 40, StudioPrintPackage.isHex(sourceCommit),
              let hash = receipt["archive_sha256"] as? String, hash.count == 64, StudioPrintPackage.isHex(hash),
              receipt["path"] as? String == path, path.hasPrefix("/"), path.hasSuffix(".gcode.3mf"),
              (1...36).contains(expectedPlateCount),
              let records = receipt["plates"] as? [[String: Any]], records.count == expectedPlateCount,
              !expectedSlicedPlates.isEmpty, Set(expectedSlicedPlates).count == expectedSlicedPlates.count,
              expectedSlicedPlates.allSatisfy({ (0..<expectedPlateCount).contains($0) }),
              ["gcode_member", "gcode_sha256", "gcode_md5", "plate_index", "plate_number"].allSatisfy({ receipt[$0] == nil }) else {
            throw StudioPrintPackageError.invalidReceipt
        }
        var sliced: [Int] = []
        for (index, record) in records.enumerated() {
            guard integer(record["plate_index"]) == UInt64(index), integer(record["plate_number"]) == UInt64(index + 1),
                  record["name"] is String, let completed = StudioPrintPackage.jsonBool(record["sliced"]) else {
                throw StudioPrintPackageError.invalidReceipt
            }
            if completed {
                guard record["gcode_member"] as? String == "Metadata/plate_\(index + 1).gcode",
                      let hash = record["gcode_sha256"] as? String, hash.count == 64, StudioPrintPackage.isHex(hash),
                      let md5 = record["gcode_md5"] as? String, md5.count == 32, StudioPrintPackage.isHex(md5) else {
                    throw StudioPrintPackageError.invalidReceipt
                }
                sliced.append(index)
            } else if ["gcode_member", "gcode_sha256", "gcode_md5"].contains(where: { record[$0] != nil }) {
                throw StudioPrintPackageError.invalidReceipt
            }
        }
        guard sliced == expectedSlicedPlates.sorted() else { throw StudioPrintPackageError.invalidReceipt }
        url = URL(fileURLWithPath: path).standardizedFileURL; revision = expectedRevision
        archiveSHA256 = hash.lowercased(); self.sourceCommit = sourceCommit
        plateCount = records.count; slicedPlates = sliced
    }
    func prepareExport(in exports: URL, filename: String) throws -> URL {
        try StudioSlicedArchiveCopy.prepare(url: url, archiveSHA256: archiveSHA256, in: exports, filename: filename)
    }
}

private enum StudioSlicedArchiveCopy {
    static func prepare(url: URL, archiveSHA256: String, in exports: URL, filename: String) throws -> URL {
        guard exports.isFileURL, !filename.isEmpty,
              URL(fileURLWithPath: filename).lastPathComponent == filename,
              filename.hasSuffix(".gcode.3mf") else { throw StudioPrintPackageError.invalidDestination }
        let manager = FileManager.default
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let bytes = properties.fileSize, bytes > 0, bytes <= 1_073_741_824 else {
            throw StudioPrintPackageError.missingArtifact
        }
        try manager.createDirectory(at: exports, withIntermediateDirectories: true)
        let folder = exports.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        let destination = folder.appendingPathComponent(filename, isDirectory: false)
        do {
            try manager.copyItem(at: url, to: destination)
            let file = try FileHandle(forReadingFrom: destination)
            defer { try? file.close() }
            var digest = SHA256(), readBytes = 0
            while let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty {
                readBytes += chunk.count
                guard readBytes <= 1_073_741_824 else { throw StudioPrintPackageError.changedArtifact }
                digest.update(data: chunk)
            }
            let observed = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard readBytes == bytes, observed == archiveSHA256 else { throw StudioPrintPackageError.changedArtifact }
            return destination
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }
}

/// Present the diagnosed project and package failures in the existing notice.
struct StudioPrintPackageFailurePresentation {
    static let paintedSurfaceError = "Print package: painted thumbnails require a consistently oriented manifold surface"
    static func concernsPlateImage(_ reason: String) -> Bool {
        reason.hasPrefix("Print package: ") &&
            (reason.contains("thumbnail") || reason.contains("sliced object image") || reason.contains("sliced contour"))
    }
    let message: String
    let technicalDetails: String?

    init(_ raw: String) {
        if raw == "Print package: wipe-tower first-layer area/height export is not qualified; disable the tower or export editable project" {
            message = "Prime tower printing isn’t supported yet. Your project and slice are unchanged. Nothing was sent."
            technicalDetails = raw
        } else if raw.contains("automatic routing changed a used logical extruder") {
            message = "This slice put a filament on a different nozzle than planned. Under Nozzles, choose Custom, "
                + "slice again, then print. Nothing was sent."
            technicalDetails = raw
        } else if raw == Self.paintedSurfaceError {
            message = "Polyform Slicer couldn't make a print file from this painted model. Your model and colors are unchanged."
            technicalDetails = raw
        } else if Self.concernsPlateImage(raw) {
            message = "Polyform Slicer couldn’t create the plate image needed for the print file."
            technicalDetails = raw
        } else if raw.hasPrefix("3MF print setup: ") || raw == "Expanded project has ambiguous material row extents" {
            message = "Polyform Slicer couldn't read this project's saved filament settings or nozzle setup. "
                + "Review its print setup in Bambu Studio. Your original 3MF is unchanged."
            technicalDetails = raw
        } else if raw.hasPrefix("3MF round-trip verification failed at "),
                  let end = raw.range(of: "; destination untouched") {
            message = "Polyform Slicer couldn't verify that the saved copy matches the project. No file was replaced."
            technicalDetails = String(raw[..<end.lowerBound])
        } else {
            message = raw
            technicalDetails = nil
        }
    }
}

enum StudioPrintPackageError: LocalizedError {
    case invalidReceipt, invalidDestination, missingArtifact, changedArtifact, invalidPlatePreview
    var errorDescription: String? {
        switch self {
        case .invalidReceipt: return "The sliced package could not be verified. Slice again to create a new package."
        case .invalidDestination: return "A valid local export filename is required."
        case .missingArtifact: return "The sliced package is missing or unreadable. Slice again to create a new package."
        case .changedArtifact: return "The sliced package changed after verification. Slice again before exporting it."
        case .invalidPlatePreview: return "The X2D plate preview could not be verified. Slice again before saving to USB."
        }
    }
}
