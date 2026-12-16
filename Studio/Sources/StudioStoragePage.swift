import AVKit
import Combine
import Compression
import CryptoKit
import CoreGraphics
import Foundation
import ImageIO
import PrinterFileTransfer
import SwiftUI
import UIKit

// Bambu Studio's Device > Storage page (MediaFilePanel / PrinterFileSystem,
// spec 09) for the files on the H2C's USB stick. Bambu's own tunnel can't be
// reproduced, so the page uses the printer's FTPS (implicit TLS on port 990,
// bblp + the LAN access code) through PrinterStorageClient, bound to the
// certificate chain this app's verified MQTT session saw. Home network or the paired Mac storage adapter.
//
// Models (.3mf / .gcode.3mf) and Timelapse (.mp4 / .avi) tabs, folders, date /
// size / name sorting, download + share, delete with a fresh confirmation each
// time, and for 3MF files the plate thumbnail and slice metadata read from the
// downloaded copy (a bounded ZIP reader below; nothing in a file is executed).
//
// Print from storage validates the selected downloaded plate's metadata,
// completed group topology and G-code sequence. Hotend assignments come from
// the printer, with compatible static overrides only. The same file hash,
// inventory, paired storage route and authenticated MQTT session are checked
// again before one project_file. Nothing is retried.

enum StudioStorageCommand {
    /// "envelope.command" routes this feature may publish (StudioMQTTCodec.appCommandRoutes).
    /// Print from storage reuses Bambu's local project_file (a shared print
    /// command); browsing, download and delete travel over FTPS, not MQTT.
    static let routes: Set<String> = ["print.project_file"]
    static let downloadLimit: Int64 = PrinterStorageClient.defaultDownloadLimit
    static let unavailableText = "Printer storage is unavailable. Check the printer connection or Polyform Slicer Companion on your computer."
    static let deleteMessage = "This can't be undone."
    static func deleteTitle(_ name: String) -> String { "Delete \(name) from printer storage?" }
    static func deleteConfirmationMessage(printerName: String?) -> String {
        guard let printerName else { return deleteMessage }
        return "Printer: \(printerName). \(deleteMessage)"
    }
    /// H2C printer_type codes (resources/printers/O1C*.json).
    static let h2cModels: Set<String> = ["O1C", "O1C2", "O1C2-V2"]

    /// Bambu's project_file for a file already on the USB stick, with the
    /// app's option encoding (StudioProjectFile): bed leveling, flow and
    /// nozzle-offset calibration Auto, timelapse off. A current reviewed
    /// printer hotend assignment is attached when this plate needs one.
    static func projectFile(_ plan: StudioStoragePrintPlan) -> [String: Any] {
        let arrays = StudioBridgePrintPlan.mappingArrays(projectFilamentCount: plan.projectFilamentCount, used: plan.filaments)
        let request = StudioProjectFileRequest(taskName: taskName(plan.fileName), plateIndex: plan.plate.index,
            amsMapping: arrays.v0, amsMapping2: arrays.v1, nozzleMapping: plan.nozzleMapping,
            useAMS: plan.filaments.contains { $0.slot.map { !$0.isExternal } ?? false },
            bedLeveling: 2, flowCalibration: 2, nozzleOffsetCalibration: plan.twoNozzles ? 2 : 0, timelapse: false)
        return StudioProjectFile.fields(request, file: plan.path.relativePath)
    }

    /// The project name Bambu sends: the file name before .gcode.3mf / .3mf.
    static func taskName(_ fileName: String) -> String {
        var name = fileName
        for suffix in [".gcode.3mf", ".3mf"] where name.lowercased().hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count)); break
        }
        let clean = String(name.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 }.prefix(100).map(Character.init))
        return clean.isEmpty ? "Studio print" : clean
    }
}

// MARK: - Items

struct StudioStorageItem: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable { case folder, model, timelapse, other }
    let path: PrinterStoragePath
    let kind: Kind
    let size: Int64?
    let modified: Date?
    var id: String { path.relativePath }
    var name: String { path.name ?? "" }

    init(path: PrinterStoragePath, kind: Kind, size: Int64?, modified: Date?) {
        self.path = path; self.kind = kind; self.size = size; self.modified = modified
    }

    init(_ entry: PrinterStorageEntry) {
        self.init(path: entry.path, kind: Self.kind(name: entry.name, entry: entry.kind), size: entry.size, modified: entry.modified)
    }

    static func kind(name: String, entry: PrinterStorageEntryKind) -> Kind {
        let lower = name.lowercased()
        let byName: Kind? = lower.hasSuffix(".3mf") ? .model
            : (lower.hasSuffix(".mp4") || lower.hasSuffix(".avi")) ? .timelapse : nil
        switch entry {
        case .directory: return .folder
        case .file: return byName ?? .other
        // NLST names and symlinks: a known file type is a file, anything else
        // may be a folder (opening one that isn't just fails to list).
        case .unknown: return byName ?? .folder
        }
    }

    /// Folders first (by name), then files by the chosen order. Bambu's
    /// default is newest first.
    static func sorted(_ items: [StudioStorageItem], by order: StudioStorageStore.Sort) -> [StudioStorageItem] {
        items.sorted { a, b in
            if (a.kind == .folder) != (b.kind == .folder) { return a.kind == .folder }
            func byName() -> Bool { a.name.localizedStandardCompare(b.name) == .orderedAscending }
            if a.kind == .folder { return byName() }
            switch order {
            case .date:
                if a.modified != b.modified { return (a.modified ?? .distantPast) > (b.modified ?? .distantPast) }
            case .size:
                if a.size != b.size { return (a.size ?? -1) > (b.size ?? -1) }
            case .name: break
            }
            return byName()
        }
    }
}

// MARK: - Browsing seam

enum StudioStorageError: LocalizedError, Equatable {
    case notFound, exists
    var errorDescription: String? {
        switch self {
        case .notFound: return "That item is no longer on printer storage."
        case .exists: return "The download destination already exists."
        }
    }
}

/// The FTPS operations the page needs. The live implementation is
/// PrinterStorageClient; simulator UI tests use an in-memory stick.
protocol StudioStorageBrowsing: AnyObject, Sendable {
    /// Still bound to the device's current home-network session.
    @MainActor func isCurrent(for device: StudioDeviceStore) -> Bool
    func list(_ directory: PrinterStoragePath) async throws -> [StudioStorageItem]
    func download(_ file: PrinterStoragePath, to destination: URL, maximumBytes: Int64,
                  progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Int64
    func delete(_ confirmation: PrinterStorageDeleteConfirmation) async throws
    /// Cancels anything in flight; the browser is not used again.
    func invalidate()
}

/// FTPS through the qualified transfer package, bound to one verified session.
final class StudioLiveStorageBrowser: StudioStorageBrowsing, @unchecked Sendable {
    let session: UUID
    private let client: PrinterStorageClient
    private let lease: PrinterSelectionLease
    private let accessCode: String
    @MainActor private weak var device: StudioDeviceStore?
    private let host: String
    private let serial: String
    private let deleteOperation: @Sendable (PrinterStorageDeleteConfirmation, PrinterSelectionLease) async throws -> Void
    private let lock = NSLock()
    private var mode: PrinterStorageListingMode = .automatic
    private var invalidated = false
    private var activeWriteLeases: [UUID: PrinterSelectionLease] = [:]

    @MainActor init(device: StudioDeviceStore, access: (host: String, serial: String, accessCode: String, chain: [Data], session: UUID),
                    deleteOperation: (@Sendable (PrinterStorageDeleteConfirmation, PrinterSelectionLease) async throws -> Void)? = nil) throws {
        // Idle phases are bounded at 20 s; the whole-operation bound leaves room
        // for a 200 MB download from the printer's slow FTP server.
        client = try PrinterStorageClient(sourceCertificateChainDER: access.chain,
                                          limits: TransferLimits(wholeOperationSeconds: 1800, idleSeconds: 20))
        lease = try PrinterSelectionLease(serial: access.serial, ipv4: access.host, generation: access.session)
        accessCode = access.accessCode; session = access.session
        self.device = device; host = access.host; serial = access.serial
        let client = self.client, code = access.accessCode
        self.deleteOperation = deleteOperation ?? { confirmation, lease in
            _ = try await client.delete(confirmation, selection: lease, accessCode: code)
        }
    }

    @MainActor func isCurrent(for device: StudioDeviceStore) -> Bool {
        !lock.withLock({ invalidated }) && !device.connectionUsesRemoteAccess && device.localPrintAccess()?.session == session
    }

    func list(_ directory: PrinterStoragePath) async throws -> [StudioStorageItem] {
        let preferred = lock.withLock { mode }
        let listing = try await client.list(directory, mode: preferred, selection: lease, accessCode: accessCode)
        // Remember which command this printer answers (MLSD, LIST or NLST).
        lock.withLock { mode = listing.mode }
        return listing.entries.map(StudioStorageItem.init)
    }

    func download(_ file: PrinterStoragePath, to destination: URL, maximumBytes: Int64,
                  progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Int64 {
        let receipt = try await client.download(file, to: destination, maximumBytes: maximumBytes, selection: lease,
                                                accessCode: accessCode) { progress($0.receivedBytes, $0.declaredBytes) }
        return receipt.byteCount
    }

    func delete(_ confirmation: PrinterStorageDeleteConfirmation) async throws { try await deleteBound(confirmation) }
    @MainActor private func deleteBound(_ confirmation: PrinterStorageDeleteConfirmation) async throws {
        guard let device, isCurrent(for: device) else { throw StudioLANCommandError.notConnected }
        let writeLease = try PrinterSelectionLease(serial: serial, ipv4: host, generation: session)
        let writeID = UUID()
        let admitted = lock.withLock {
            guard !invalidated else { return false }
            activeWriteLeases[writeID] = writeLease
            return true
        }
        guard admitted else { writeLease.invalidate(); throw StudioLANCommandError.notConnected }
        defer {
            _ = lock.withLock { activeWriteLeases.removeValue(forKey: writeID) }
            writeLease.invalidate()
        }
        let token = try device.registerIdentityDeleteLease(writeLease, session: session, host: host, serial: serial)
        defer { device.unregisterIdentityDeleteLease(token) }
        try await deleteOperation(confirmation, writeLease)
    }

    func invalidate() {
        let writes = lock.withLock {
            invalidated = true
            let writes = Array(activeWriteLeases.values)
            activeWriteLeases.removeAll()
            return writes
        }
        lease.invalidate()
        writes.forEach { $0.invalidate() }
    }
}

// MARK: - ZIP (read-only, bounded)

/// A minimal ZIP central-directory reader for 3MF metadata: stored and
/// deflate entries only (Apple's Compression), CRC-checked, size-bounded,
/// no encryption, no multi-disk. It reads bytes; it never runs anything.
final class StudioStorageZip {
    struct Entry: Equatable {
        let flags: UInt16
        let method: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
    }
    enum Failure: Error, Equatable { case notZip, unsupported, corrupt, tooLarge }

    static let maximumEntries: UInt64 = 65_535
    static let maximumDirectoryBytes: UInt64 = 32 << 20

    private let handle: FileHandle
    private let fileSize: UInt64
    private(set) var entries: [String: Entry] = [:]

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        fileSize = try handle.seekToEnd()
        try readDirectory()
    }

    func contains(_ name: String) -> Bool { entries[name] != nil }

    /// The entry's bytes, or nil when the archive doesn't have it.
    func data(_ name: String, limit: Int) throws -> Data? {
        guard let entry = entries[name] else { return nil }
        guard entry.flags & 1 == 0 else { throw Failure.unsupported }
        guard entry.uncompressedSize <= UInt64(max(0, limit)) else { throw Failure.tooLarge }
        let header = try read(entry.localHeaderOffset, 30)
        guard Self.u32(header, 0) == 0x0403_4b50,
              Self.u16(header, 6) == entry.flags, Self.u16(header, 8) == entry.method,
              String(bytes: try read(entry.localHeaderOffset + 30, Int(Self.u16(header, 26))), encoding: .utf8) == name else { throw Failure.corrupt }
        let start = entry.localHeaderOffset + 30 + UInt64(Self.u16(header, 26)) + UInt64(Self.u16(header, 28))
        guard entry.compressedSize <= fileSize, start <= fileSize - entry.compressedSize else { throw Failure.corrupt }
        let expected = Int(entry.uncompressedSize)
        let output: Data
        switch entry.method {
        case 0:
            guard entry.compressedSize == entry.uncompressedSize else { throw Failure.corrupt }
            output = Data(try read(start, expected))
        case 8:
            guard entry.compressedSize <= UInt64(limit) + 65_536 else { throw Failure.tooLarge }
            output = try Self.inflate(try read(start, Int(entry.compressedSize)), expected: expected)
        default: throw Failure.unsupported
        }
        guard Self.crc32(output) == entry.crc32 else { throw Failure.corrupt }
        return output
    }

    private func read(_ offset: UInt64, _ count: Int) throws -> [UInt8] {
        guard count >= 0, offset <= fileSize, UInt64(count) <= fileSize - offset else { throw Failure.corrupt }
        if count == 0 { return [] }
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: count) ?? Data()
        guard data.count == count else { throw Failure.corrupt }
        return [UInt8](data)
    }

    private func readDirectory() throws {
        let tailLength = Int(min(fileSize, 22 + 65_535 + 20))
        guard tailLength >= 22 else { throw Failure.notZip }
        let tail = try read(fileSize - UInt64(tailLength), tailLength)
        var end: Int?
        var index = tail.count - 22
        while index >= 0 {
            if Self.u32(tail, index) == 0x0605_4b50, index + 22 + Int(Self.u16(tail, index + 20)) == tail.count { end = index; break }
            index -= 1
        }
        guard let eocd = end else { throw Failure.notZip }
        var count = UInt64(Self.u16(tail, eocd + 10))
        var size = UInt64(Self.u32(tail, eocd + 12)), offset = UInt64(Self.u32(tail, eocd + 16))
        if count == 0xFFFF || size == 0xFFFF_FFFF || offset == 0xFFFF_FFFF {
            // ZIP64 end record through its locator, 20 bytes before the end record.
            guard eocd >= 20, Self.u32(tail, eocd - 20) == 0x0706_4b50 else { throw Failure.corrupt }
            let record = try read(Self.u64(tail, eocd - 20 + 8), 56)
            guard Self.u32(record, 0) == 0x0606_4b50 else { throw Failure.corrupt }
            count = Self.u64(record, 32); size = Self.u64(record, 40); offset = Self.u64(record, 48)
        } else {
            guard Self.u16(tail, eocd + 4) == 0, Self.u16(tail, eocd + 6) == 0 else { throw Failure.unsupported }
        }
        guard count <= Self.maximumEntries, size <= Self.maximumDirectoryBytes, offset <= fileSize,
              size <= fileSize - offset else { throw Failure.corrupt }
        let directory = try read(offset, Int(size))
        var position = 0
        for _ in 0..<count {
            guard position + 46 <= directory.count, Self.u32(directory, position) == 0x0201_4b50 else { throw Failure.corrupt }
            var compressed = UInt64(Self.u32(directory, position + 20)), uncompressed = UInt64(Self.u32(directory, position + 24))
            var local = UInt64(Self.u32(directory, position + 42))
            let nameLength = Int(Self.u16(directory, position + 28)), extraLength = Int(Self.u16(directory, position + 30))
            let commentLength = Int(Self.u16(directory, position + 32))
            let nameStart = position + 46, extraStart = nameStart + nameLength, extraEnd = extraStart + extraLength
            let next = extraEnd + commentLength
            guard next <= directory.count else { throw Failure.corrupt }
            var field = extraStart
            while field + 4 <= extraEnd {
                let id = Self.u16(directory, field), length = Int(Self.u16(directory, field + 2))
                guard field + 4 + length <= extraEnd else { break }
                if id == 0x0001 {
                    var cursor = field + 4
                    let limit = field + 4 + length
                    if uncompressed == 0xFFFF_FFFF, cursor + 8 <= limit { uncompressed = Self.u64(directory, cursor); cursor += 8 }
                    if compressed == 0xFFFF_FFFF, cursor + 8 <= limit { compressed = Self.u64(directory, cursor); cursor += 8 }
                    if local == 0xFFFF_FFFF, cursor + 8 <= limit { local = Self.u64(directory, cursor) }
                }
                field += 4 + length
            }
            let name = String(decoding: directory[nameStart..<extraStart], as: UTF8.self)
            guard entries[name] == nil else { throw Failure.corrupt }
            if entries[name] == nil {
                entries[name] = Entry(flags: Self.u16(directory, position + 8), method: Self.u16(directory, position + 10),
                    crc32: Self.u32(directory, position + 16), compressedSize: compressed,
                    uncompressedSize: uncompressed, localHeaderOffset: local)
            }
            position = next
        }
    }

    static func inflate(_ source: [UInt8], expected: Int) throws -> Data {
        if expected == 0 { return Data() }
        guard !source.isEmpty else { throw Failure.corrupt }
        var destination = [UInt8](repeating: 0, count: expected + 1)
        let written = source.withUnsafeBufferPointer { input in
            destination.withUnsafeMutableBufferPointer { output in
                compression_decode_buffer(output.baseAddress!, output.count, input.baseAddress!, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        // One spare byte detects a stream longer than the directory says.
        guard written == expected else { throw Failure.corrupt }
        return Data(destination.prefix(expected))
    }

    static func deflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let input = [UInt8](data)
        var destination = [UInt8](repeating: 0, count: data.count + 1024)
        let written = input.withUnsafeBufferPointer { source in
            destination.withUnsafeMutableBufferPointer { output in
                compression_encode_buffer(output.baseAddress!, output.count, source.baseAddress!, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        return written > 0 ? Data(destination.prefix(written)) : nil
    }

    private static let crcTable: [UInt32] = (0..<256).map { value -> UInt32 in
        var c = UInt32(value)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in data { c = crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }

    /// A small stored/deflate archive (simulator fixture files and tests).
    static func archive(_ files: [(name: String, data: Data, deflate: Bool)]) -> Data {
        var body = ByteWriter(), directory = ByteWriter()
        for file in files {
            let crc = crc32(file.data)
            var payload = file.data, method: UInt16 = 0
            if file.deflate, let packed = deflate(file.data), packed.count < file.data.count { payload = packed; method = 8 }
            let offset = UInt32(body.data.count), name = Data(file.name.utf8)
            body.u32(0x0403_4b50); body.u16(20); body.u16(0x0800); body.u16(method); body.u16(0); body.u16(0x5821)
            body.u32(crc); body.u32(UInt32(payload.count)); body.u32(UInt32(file.data.count))
            body.u16(UInt16(name.count)); body.u16(0); body.bytes(name); body.bytes(payload)
            directory.u32(0x0201_4b50); directory.u16(20); directory.u16(20); directory.u16(0x0800); directory.u16(method)
            directory.u16(0); directory.u16(0x5821); directory.u32(crc); directory.u32(UInt32(payload.count))
            directory.u32(UInt32(file.data.count)); directory.u16(UInt16(name.count)); directory.u16(0); directory.u16(0)
            directory.u16(0); directory.u16(0); directory.u32(0); directory.u32(offset); directory.bytes(name)
        }
        let directoryOffset = UInt32(body.data.count), directorySize = UInt32(directory.data.count)
        body.bytes(directory.data)
        body.u32(0x0605_4b50); body.u16(0); body.u16(0); body.u16(UInt16(files.count)); body.u16(UInt16(files.count))
        body.u32(directorySize); body.u32(directoryOffset); body.u16(0)
        return body.data
    }

    private struct ByteWriter {
        var data = Data()
        mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        mutating func bytes(_ value: Data) { data.append(value) }
    }

    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 { UInt32(u16(b, i)) | UInt32(u16(b, i + 2)) << 16 }
    private static func u64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(u32(b, i)) | UInt64(u32(b, i + 4)) << 32 }
}

// MARK: - 3MF metadata

/// What Bambu Studio's storage tab shows for a model (PrinterFileSystem
/// metadata): per-plate prediction, weight, filaments, printer model,
/// nozzles and thumbnail, read from Metadata/slice_info.config and
/// Metadata/plate_N.png of the downloaded copy.
struct StudioStorageModelInfo: Equatable, Sendable {
    struct Filament: Equatable, Sendable {
        let id: Int              // 1-based project filament
        let filamentID: String   // tray_info_idx
        let material: String
        let color: String
        let usedGrams: Double?
        var groups: [Int] = []
        var diameter: Double? = nil
        var flow: Int? = nil
    }
    struct Plate: Equatable, Sendable, Identifiable {
        var index: Int           // 1-based, as in Metadata/plate_<index>.gcode
        var predictionSeconds: Int?
        var weightGrams: Double?
        var printerModelID: String?
        var nozzleDiameters: [Double] = []
        /// Per project filament: 1 = left nozzle, 2 = right nozzle.
        var filamentMaps: [Int] = []
        var dynamicNozzleMap = false
        var filaments: [Filament] = []
        var objects: [String] = []
        var hasGcode = false
        var thumbnail: Data?
        var routingNozzles: [StudioStorageRouting.Nozzle] = []
        var routing: StudioStorageRouting? = nil
        var routingProblem: String? = nil
        var id: Int { index }
    }

    static let metadataLimit = 4 << 20
    static let thumbnailLimit = 8 << 20

    var plates: [Plate] = []
    /// A thumbnail for files without sliced plates (plate_1.png).
    var cover: Data?

    var slicedPlates: [Plate] { plates.filter(\.hasGcode) }
    var totalSeconds: Int { plates.compactMap(\.predictionSeconds).reduce(0, +) }
    var totalGrams: Double { plates.compactMap(\.weightGrams).reduce(0, +) }
    var firstThumbnail: Data? { slicedPlates.first?.thumbnail ?? plates.first?.thumbnail ?? cover }

    static func read(url: URL) throws -> StudioStorageModelInfo {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber, size.int64Value <= StudioStorageCommand.downloadLimit else { throw StudioStorageZip.Failure.tooLarge }
        let zip = try StudioStorageZip(url: url)
        var info = StudioStorageModelInfo()
        if let xml = try zip.data("Metadata/slice_info.config", limit: metadataLimit) {
            info.plates = try StudioSliceInfoReader.plates(xml)
        }
        let sequenceData = try zip.data("Metadata/filament_sequence.json", limit: metadataLimit)
        let sequences = try sequenceData.map(StudioStorageRouting.sequenceJSON) ?? [:]
        for index in info.plates.indices {
            let number = info.plates[index].index
            info.plates[index].hasGcode = zip.contains("Metadata/plate_\(number).gcode")
            info.plates[index].thumbnail = try? zip.data("Metadata/plate_\(number).png", limit: thumbnailLimit)
            if info.plates[index].hasGcode {
                do {
                    guard let gcode = try zip.data("Metadata/plate_\(number).gcode", limit: StudioStorageRouting.gcodeLimit) else { throw StudioStorageZip.Failure.corrupt }
                    info.plates[index].routing = try StudioStorageRouting.read(plate: info.plates[index], sequences: sequences, gcode: gcode)
                } catch { info.plates[index].routingProblem = info.plates[index].routingProblem ?? StudioStorageRouting.unavailable }
            }
        }
        if info.plates.isEmpty { info.cover = try? zip.data("Metadata/plate_1.png", limit: thumbnailLimit) }
        return info
    }
}

/// slice_info.config (bbs_3mf.cpp _add_slice_info_config_file_to_archive).
/// External entities are never resolved.
final class StudioSliceInfoReader: NSObject, XMLParserDelegate {
    private var plates: [StudioStorageModelInfo.Plate] = []
    private var current: StudioStorageModelInfo.Plate?
    private var metadataKeys = Set<String>()

    /// The only parser configuration used for files from the stick.
    static func parser(for xml: Data) -> XMLParser {
        let parser = XMLParser(data: xml)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        return parser
    }

    static func plates(_ xml: Data) throws -> [StudioStorageModelInfo.Plate] {
        // Reject DTD/entity declarations before XMLParser can expand internal
        // entities. External entity resolution was already disabled.
        guard xml.count <= StudioStorageModelInfo.metadataLimit,
              let text = String(data: xml, encoding: .utf8),
              !text.localizedCaseInsensitiveContains("<!DOCTYPE"), !text.localizedCaseInsensitiveContains("<!ENTITY") else {
            throw StudioStorageZip.Failure.unsupported
        }
        let parser = parser(for: xml)
        let reader = StudioSliceInfoReader()
        parser.delegate = reader
        guard parser.parse() else { throw StudioStorageZip.Failure.corrupt }
        return reader.plates.sorted { $0.index < $1.index }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch elementName {
        case "plate":
            guard current == nil else { parser.abortParsing(); return }
            current = StudioStorageModelInfo.Plate(index: 0); metadataKeys = []
        case "metadata":
            guard current != nil, let key = attributeDict["key"], let value = attributeDict["value"] else { return }
            guard metadataKeys.insert(key).inserted else { parser.abortParsing(); return }
            switch key {
            case "index": current?.index = Int(value) ?? 0
            case "prediction": current?.predictionSeconds = Int(value).flatMap { $0 >= 0 ? $0 : nil }
            case "weight": current?.weightGrams = Double(value).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            case "printer_model_id": current?.printerModelID = String(value.prefix(32))
            case "nozzle_diameters":
                let parts = value.split(separator: ",", omittingEmptySubsequences: false)
                let numbers = parts.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard parts.count <= 8, numbers.count == parts.count else { current?.routingProblem = StudioStorageRouting.unavailable; return }
                current?.nozzleDiameters = numbers
            case "filament_maps":
                guard let values = StudioStorageRouting.integerList(value), values.count <= 64 else { current?.routingProblem = StudioStorageRouting.unavailable; return }
                current?.filamentMaps = values
            case "enable_filament_dynamic_map":
                guard ["true", "false"].contains(value) else { current?.routingProblem = StudioStorageRouting.unavailable; return }
                current?.dynamicNozzleMap = value == "true"
            default: break
            }
        case "filament":
            guard current != nil, (current?.filaments.count ?? 64) < 64,
                  let id = attributeDict["id"].flatMap({ Int($0) }), (1...64).contains(id) else { current?.routingProblem = StudioStorageRouting.unavailable; return }
            current?.filaments.append(.init(id: id, filamentID: String((attributeDict["tray_info_idx"] ?? "").prefix(32)),
                material: String((attributeDict["type"] ?? "").prefix(32)), color: String((attributeDict["color"] ?? "").prefix(16)),
                usedGrams: attributeDict["used_g"].flatMap { Double($0) },
                groups: attributeDict["group_id"].flatMap(StudioStorageRouting.integerList) ?? [],
                diameter: attributeDict["nozzle_diameter"].flatMap(Double.init), flow: StudioStorageRouting.flow(attributeDict["volume_type"])))
        case "mixed_filament":
            current?.routingProblem = "Mixed virtual filaments in stored files are not yet supported. Slice with physical filament assignments."
        case "nozzle":
            guard current != nil, (current?.routingNozzles.count ?? 256) < 256,
                  let group = attributeDict["id"].flatMap(Int.init), let extruder = attributeDict["extruder_id"].flatMap(Int.init),
                  let diameter = attributeDict["nozzle_diameter"].flatMap(Double.init), let flow = StudioStorageRouting.flow(attributeDict["volume_type"]) else {
                current?.routingProblem = StudioStorageRouting.unavailable; return
            }
            current?.routingNozzles.append(.init(group: group, extruder: extruder, flow: flow, diameter: diameter))
        case "object":
            guard current != nil, (current?.objects.count ?? 512) < 512, let name = attributeDict["name"] else { return }
            current?.objects.append(String(name.prefix(120)))
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard elementName == "plate", var plate = current else { return }
        if !Set(["index", "printer_model_id", "nozzle_diameters", "filament_maps", "enable_filament_dynamic_map"]).isSubset(of: metadataKeys) {
            plate.routingProblem = StudioStorageRouting.unavailable
        }
        current = nil
        guard !plates.contains(where: { $0.index == plate.index }) else { parser.abortParsing(); return }
        guard (1...64).contains(plate.index), plates.count < 64 else { return }
        plates.append(plate)
    }
}

// MARK: - Print from storage

/// What the printer reports that print-from-storage depends on.
struct StudioStoragePrinterContext: Equatable {
    /// Current authenticated storage and MQTT control sessions, with fresh status.
    /// Kept as homeNetwork for compatibility with the existing pure plan seam.
    var homeNetwork = false
    var idle = false
    /// nil when the printer hasn't said which model it is.
    var printerIsH2C: Bool?
    /// Loaded AMS slots / spools; nil when no live inventory is available.
    var slots: [StudioBridgePrintSlot]?
    var nozzlesReported = false
    /// Toolhead nozzle diameter by printer position (0 right, 1 left).
    var toolheadDiameters: [Int: Double] = [:]
    var hasHotendRack = false
    /// Another print (Print sheet ledger, or a storage print) still needs checking.
    var otherPrintBlocks: String?
    /// The reviewed copy no longer stands for the file on the stick (changed,
    /// gone, being deleted).
    var fileProblem: String?
}

/// One plate of a stored file, checked against the printer, with filaments
/// matched to slots by the app's own mapping helpers (StudioBridgePrintPlan).
struct StudioStoragePrintPlan {
    let path: PrinterStoragePath
    let fileName: String
    let plate: StudioStorageModelInfo.Plate
    let filaments: [StudioBridgePrintFilament]
    /// Choices per project filament index: loaded slots on the same nozzle with the same material.
    let candidates: [Int: [StudioBridgePrintSlot]]
    let projectFilamentCount: Int
    let twoNozzles: Bool
    let needsNozzleMapping: Bool
    let nozzleMapping: [Int]?
    let problems: [String]
    var canPrint: Bool { problems.isEmpty }
    /// Hotend assignment is obtained inside the review, before its final Print
    /// button can become available. Do not make that review unreachable.
    var canReview: Bool { problems.allSatisfy { $0 == Self.hotendText } }

    /// Project printing and starting a file already on printer storage have
    /// independent capabilities. Unknown identity must never imply H2C.
    static func storageStartHint(model: String?) -> String? {
        guard let model, !model.isEmpty else {
            return "Waiting for the printer model. You can still download the file."
        }
        guard model != "Bambu Lab H2C" else { return nil }
        return "Only H2C can start stored files from this app. To print on this printer, open the editable project on iPad, slice the plate and choose Print."
    }

    static let inFolderText = "Print from storage isn't available yet for files in folders. Polyform Slicer only starts files in the root folder of printer storage."
    static let hotendText = "Ask the printer to assign compatible hotends for this stored plate."
    static let noGcodeText = "This file has no G-code. Slice it and export it again."

    static func side(_ extruder: Int) -> String { extruder == 2 ? "right" : "left" }
    static func millimetres(_ value: Double) -> String { String(format: "%.2g", locale: Locale(identifier: "en_US_POSIX"), value) }

    static func build(path: PrinterStoragePath, fileName: String, plate: StudioStorageModelInfo.Plate,
                      context: StudioStoragePrinterContext, choices: [Int: String] = [:], nozzleMapping: [Int]? = nil) -> StudioStoragePrintPlan {
        var problems: [String] = []
        if path.components.count != 1 { problems.append(inFolderText) }
        if !plate.hasGcode { problems.append(noGcodeText) }
        if let reason = plate.routingProblem { problems.append(reason) }
        if let model = plate.printerModelID, !model.isEmpty {
            if !StudioStorageCommand.h2cModels.contains(model) {
                problems.append("This plate was sliced for another printer model (\(model)), not the H2C.")
            }
        } else { problems.append("The file doesn't say which printer it was sliced for.") }
        if context.printerIsH2C == false { problems.append("Print from storage is only available for the H2C.") }
        if !context.homeNetwork { problems.append("Connect to this printer with a current storage and control session to print from storage.") }
        else if !context.idle { problems.append(StudioLANPrintError.printerBusy.errorDescription ?? "The printer is busy.") }
        if let other = context.otherPrintBlocks { problems.append(other) }
        if let file = context.fileProblem { problems.append(file) }

        let twoNozzles = plate.nozzleDiameters.count == 2
        if plate.nozzleDiameters.isEmpty { problems.append("The file doesn't list its nozzle diameter.") }
        let count = max(plate.filamentMaps.count, plate.filaments.map(\.id).max() ?? 0)
        if count > 32 || Set(plate.filaments.map(\.id)).count != plate.filaments.count ||
            !plate.filaments.allSatisfy({ plate.filamentMaps.indices.contains($0.id - 1) && (1...2).contains(plate.filamentMaps[$0.id - 1]) }) {
            problems.append(StudioStorageRouting.unavailable)
        }
        var filaments = plate.filaments.sorted { $0.id < $1.id }.map { filament -> StudioBridgePrintFilament in
            let map = plate.filamentMaps.indices.contains(filament.id - 1) ? plate.filamentMaps[filament.id - 1] : 1
            return StudioBridgePrintFilament(index: filament.id - 1, presetName: filament.material, material: filament.material,
                filamentID: filament.filamentID, color: filament.color, extruder: twoNozzles && map == 2 ? 2 : 1, slot: nil)
        }
        if filaments.isEmpty { problems.append("The plate doesn't list its filaments.") }
        var candidates: [Int: [StudioBridgePrintSlot]] = [:]
        if let slots = context.slots {
            filaments = StudioBridgePrintPlan.autoMap(filaments, slots: slots)
            for index in filaments.indices {
                let filament = filaments[index]
                let options = slots.filter { $0.extruder == filament.extruder && !$0.material.isEmpty &&
                    $0.material.caseInsensitiveCompare(filament.material) == .orderedSame }
                candidates[filament.index] = options
                if let chosen = choices[filament.index], let slot = options.first(where: { $0.id == chosen }) {
                    filaments[index].slot = slot
                } else if choices[filament.index] == nil, problems.isEmpty, twoNozzles, context.printerIsH2C == true,
                          plate.routing != nil, filament.slot == nil {
                    // Only an explicitly reported, uniquely matching storage
                    // holder is eligible. Never invent an external feed.
                    filaments[index].slot = StudioBridgePrintPlan.reportedStorageHolder(for: filament, options: options)
                }
            }
            for filament in filaments where filament.slot == nil {
                problems.append("No loaded slot on the \(side(filament.extruder)) nozzle has \(filament.material.isEmpty ? "this filament" : filament.material).")
            }
        } else {
            problems.append("Your " + StudioDeviceWord.name + " needs a live report from the printer (" + (StudioDeviceWord.name == "iPhone" ? "Printer" : "Device") + " tab) to match filaments to AMS slots.")
        }
        // Storage printing is H2C-only. A missing rack report is not proof
        // that its right hotend needs no assignment or compatibility check.
        let needsMapping = twoNozzles && (plate.dynamicNozzleMap || filaments.contains { $0.extruder == 2 })
        if twoNozzles {
            if !context.nozzlesReported {
                problems.append("The printer hasn't reported its nozzles yet.")
            } else {
                for extruder in Set(filaments.map(\.extruder)).sorted() where extruder == 1 || !needsMapping {
                    let needed = plate.nozzleDiameters[extruder - 1]
                    guard let fitted = context.toolheadDiameters[extruder == 1 ? 1 : 0] else {
                        problems.append("The printer didn't report its \(side(extruder)) nozzle."); continue
                    }
                    if abs(fitted - needed) > 0.001 {
                        problems.append("The plate needs a \(millimetres(needed)) mm \(side(extruder)) nozzle; the printer has \(millimetres(fitted)) mm.")
                    }
                }
            }
            if needsMapping {
                if let routing = plate.routing {
                    let keys = StudioStorageHotendSelection.requiredKeys(routing, filaments: filaments)
                    if StudioPrintHotendChoice.mapping(["result": "success", "version": routing.dynamic ? 1 : 0,
                        "mapping": nozzleMapping ?? []], dynamic: routing.dynamic, requiredKeys: keys, replacementTarget: nil) == nil { problems.append(hotendText) }
                } else { problems.append(plate.routingProblem ?? StudioStorageRouting.unavailable) }
            }
        }
        return StudioStoragePrintPlan(path: path, fileName: fileName, plate: plate, filaments: filaments,
            candidates: candidates, projectFilamentCount: count, twoNozzles: twoNozzles, needsNozzleMapping: needsMapping,
            nozzleMapping: needsMapping ? nozzleMapping : nil, problems: problems.reduce(into: []) { if !$0.contains($1) { $0.append($1) } })
    }
}

struct StudioStoragePrintJob: Equatable, Identifiable {
    enum State: String, Equatable { case sending, accepted, printing, completed, attention, failed, notSent, uncertain }
    let id: UUID
    let path: PrinterStoragePath
    let fileName: String
    let plateIndex: Int
    var state: State
    var detail: String?
    var acknowledged = false

    /// In flight, or unknown and not yet checked by the owner.
    var blocks: Bool { state == .sending || state == .accepted || (state == .uncertain && !acknowledged) }
    var headline: String {
        switch state {
        case .sending: return "Starting \(fileName), plate \(plateIndex)…"
        case .accepted: return "The printer accepted \(fileName), plate \(plateIndex)"
        case .completed: return "The printer reported \(fileName) finished"
        case .printing: return "Printing was confirmed for \(fileName)"
        case .attention: return "The printer reported an issue with \(fileName)"
        case .failed: return "The print didn't start"
        case .notSent: return "The print command wasn't sent"
        case .uncertain: return "Check the printer"
        }
    }
}

// MARK: - Store

@MainActor final class StudioStorageStore: ObservableObject {
    static let shared = StudioStorageStore(historyURL: StudioStoragePrintHistory.applicationURL)

    enum Tab: String, CaseIterable, Identifiable {
        case models = "Models", timelapse = "Timelapse"
        var id: String { rawValue }
    }
    enum Sort: String, CaseIterable, Identifiable {
        case date = "Date", size = "Size", name = "Name"
        var id: String { rawValue }
    }
    enum ListState: Equatable { case idle, loading, loaded, failed(String) }
    struct Transfer: Equatable {
        let path: PrinterStoragePath
        var received: Int64
        var total: Int64?
    }
    struct Download: Equatable {
        let url: URL
        let info: StudioStorageModelInfo?
        let problem: String?
        /// The listing entry this copy was made from, and the copy's bytes.
        let size: Int64?
        let modified: Date?
        let sha256: String
    }
    struct Notice: Equatable {
        let text: String
        let isError: Bool
        /// A confirmed deletion is already visible in the list; the phone stays quiet.
        var isSuccessfulDeletion = false
    }

    @Published private(set) var tab: Tab = .models
    @Published var sort: Sort = .date
    @Published private(set) var listings: [PrinterStoragePath: [StudioStorageItem]] = [:]
    @Published private(set) var listState: ListState = .idle
    @Published private(set) var listedAt: Date?
    @Published private(set) var transfer: Transfer?
    @Published private(set) var deleting: PrinterStoragePath?
    @Published private(set) var downloads: [PrinterStoragePath: Download] = [:]
    @Published private(set) var notice: Notice?
    @Published private(set) var printJob: StudioStoragePrintJob?
    private let usage: any StudioPrintUsageRecording
    private let pausedUsage = StudioPausedUsage()
    private var pendingPrintUsage: (id: UUID, startedAt: Date, route: StudioUsageSharing.Route)?
    @Published private(set) var printHistoryIssue: String?
    /// The stored file being checked against the reviewed copy before a print.
    @Published private(set) var verifying: Transfer?
    @Published private var modelsFolder = PrinterStoragePath.root
    @Published private var timelapseFolder: PrinterStoragePath?

    private let makeBrowser: @MainActor (StudioDeviceStore) -> (any StudioStorageBrowsing)?
    private let availability: @MainActor (StudioDeviceStore) -> Bool
    private let ledgerBlock: @MainActor () -> String?
    private let downloadsRoot: URL
    private let printHistory: StudioStoragePrintHistory
    private var browser: (any StudioStorageBrowsing)?
    private var printerKey: String?
    /// Used only to label an existing listing while disconnected; never grants access.
    private var listingEndpoint: StudioPrinterEndpoint?
    func hasRetainedListing(for device: StudioDeviceStore) -> Bool {
        guard let endpoint = device.endpoint else { return false }
        return endpoint == listingEndpoint && listedAt != nil
    }
    private var visible = false
    private var listTask: Task<Void, Never>?
    var listingTaskForTesting: Task<Void, Never>? { listTask }
    private var listingRequestID: UUID?
    private var transferTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    private var images: [String: UIImage] = [:]
    /// The app's other print ledgers, from the page (StudioView's shared
    /// StudioLANPrinter and the paired controller). Without them the Print
    /// sheet's persisted ledger file is read instead.
    private weak var lanPrinter: StudioLANPrinter?
    private weak var controller: StudioControllerStore?
    private var controllerObservation: AnyCancellable?
    private var remoteAdmissionRefreshScheduled = false
    @Published private(set) var remoteDeleteAdmissionSignal: String?

    private func refreshRemoteDeleteAdmission() {
        let next: String?
        if let remote = browser as? StudioRemoteStorageBrowser {
            next = controller?.modelIdentityChangeBlock ?? (remote.mutationIsCurrent() ? nil : "Printer connection changed. Refresh before deleting.")
        } else { next = controller?.modelIdentityChangeBlock }
        if remoteDeleteAdmissionSignal != next { remoteDeleteAdmissionSignal = next }
    }
    private func scheduleRemoteAdmissionRefresh() {
        guard !remoteAdmissionRefreshScheduled else { return }
        remoteAdmissionRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            remoteAdmissionRefreshScheduled = false
            refreshRemoteDeleteAdmission()
        }
    }
    /// Presentation only. Uses the route actually selected by this browser;
    /// its existing mutation fence remains authoritative at the write.
    func deleteIdentityBlock(_ device: StudioDeviceStore) -> String? {
        if let remote = browser as? StudioRemoteStorageBrowser {
            if let block = controller?.modelIdentityChangeBlock { return block }
            return remote.mutationIsCurrent() ? nil : "Printer connection changed. Refresh before deleting."
        }
        if let local = browser as? StudioLiveStorageBrowser {
            guard local.isCurrent(for: device) else { return "Printer connection changed. Refresh before deleting." }
            return device.identityChangeBlock
        }
        if browser == nil && availability(device) { return device.identityChangeBlock }
        if browser == nil, !availability(device), let controller { return controller.modelIdentityChangeBlock }
        // Synthetic memory browser has no printer mutation.
        return nil
    }

    init(makeBrowser: @escaping @MainActor (StudioDeviceStore) -> (any StudioStorageBrowsing)? = StudioStorageStore.defaultBrowser,
         availability: @escaping @MainActor (StudioDeviceStore) -> Bool = StudioStorageStore.defaultAvailability,
         ledgerBlock: @escaping @MainActor () -> String? = StudioStorageStore.lanPrintLedgerBlock,
         downloadsRoot: URL = FileManager.default.temporaryDirectory.appendingPathComponent("StudioStorage", isDirectory: true),
         historyURL: URL? = nil, usage: any StudioPrintUsageRecording = StudioUsageSharing.shared) {
        self.usage = usage
        self.makeBrowser = makeBrowser; self.availability = availability; self.ledgerBlock = ledgerBlock
        self.downloadsRoot = downloadsRoot
        printHistory = StudioStoragePrintHistory(url: historyURL)
        printJob = printHistory.restoredJob; printHistoryIssue = printHistory.issue
        if usage.enabled, printHistoryIssue == nil, let interrupted = printHistory.interruptedPrint {
            // The file browser binding cannot prove the MQTT transport.
            usage.printOutcome(.printUnconfirmed, route: .unknown, jobKey: interrupted.id.uuidString, startedAt: interrupted.startedAt)
        }
        // Downloads are session copies for sharing; earlier launches' copies go.
        try? FileManager.default.removeItem(at: downloadsRoot)
    }

    // MARK: Availability and session

    static func defaultAvailability(_ device: StudioDeviceStore) -> Bool {
        guard !device.connectionUsesRemoteAccess else { return false }
        #if targetEnvironment(simulator)
        if StudioDeviceUIFixture.activeName == "filament" { return device.canSendLocalPrinterCommands }
        if StudioDeviceUIFixture.activeName == "dropdown-stream",
           ProcessInfo.processInfo.environment["STUDIO_UI_TEST_DROPDOWN_STORAGE"] == "1" {
            return device.canSendLocalPrinterCommands
        }
        #endif
        return device.localPrintAccess() != nil
    }

    static func defaultBrowser(_ device: StudioDeviceStore) -> (any StudioStorageBrowsing)? {
        guard defaultAvailability(device) else { return nil }
        #if targetEnvironment(simulator)
        if StudioDeviceUIFixture.activeName == "filament" { return StudioStorageMemoryBrowser.shared }
        if StudioDeviceUIFixture.activeName == "dropdown-stream",
           ProcessInfo.processInfo.environment["STUDIO_UI_TEST_DROPDOWN_STORAGE"] == "1" {
            return StudioStorageMemoryBrowser.shared
        }
        #endif
        guard let access = device.localPrintAccess() else { return nil }
        return try? StudioLiveStorageBrowser(device: device, access: access)
    }

    /// Changes when the home-network session changes (for the page's onChange).
    static func sessionToken(_ device: StudioDeviceStore) -> String? {
        guard defaultAvailability(device) else { return nil }
        return device.localPrintAccess()?.session.uuidString ?? "local"
    }

    /// Read-only look at the Print sheet's persisted ledger (StudioLANPrinter):
    /// a print being sent, or one whose outcome is unknown and unchecked, blocks.
    static func lanPrintLedgerBlock() -> String? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let data = try? Data(contentsOf: base.appendingPathComponent("StudioLANPrint/jobs.json")),
              let jobs = try? JSONDecoder().decode([StudioLANPrintJob].self, from: data),
              jobs.contains(where: \.blocks) else { return nil }
        return "Finish or check the last print in the Print sheet first."
    }

    /// For the Print sheet's gate: a print from storage is still starting, or
    /// its outcome is unknown and unchecked. nil when nothing blocks.
    static var printFromStorageBlocker: String? {
        if let issue = shared.printHistoryIssue { return issue }
        return shared.printJob?.blocks == true
            ? "A print started from the printer's storage is still starting or needs checking. Check the printer first." : nil
    }

    func attach(lanPrinter: StudioLANPrinter?, controller: StudioControllerStore?) {
        objectWillChange.send()
        self.lanPrinter = lanPrinter
        if self.controller !== controller {
            controllerObservation?.cancel()
            self.controller = controller
            controllerObservation = controller?.objectWillChange.sink { [weak self] _ in self?.scheduleRemoteAdmissionRefresh() }
            refreshRemoteDeleteAdmission()
        }
    }

    /// Every other print ledger, as the Print sheet's StudioPrintRouteGate reads them.
    func otherPrintBlocker() -> String? {
        if let issue = printHistoryIssue { return issue }
        if printJob?.blocks == true { return "The last print from storage is still starting or needs checking." }
        if let lanPrinter {
            if lanPrinter.fileTransfers.blockingRecord != nil { return "Finish or check the file transfer in the Print sheet first." }
            if let issue = lanPrinter.recordIssue { return issue }
            if lanPrinter.watchingJob != nil { return "The last print from the Print sheet is still starting on the printer. Wait until it reports printing." }
            if lanPrinter.blockingJob != nil { return "Finish or check the last print in the Print sheet first." }
        } else if let reason = ledgerBlock() { return reason }
        if let controller, let reason = StudioPrintRouteGate.controllerLedgerBlocker(of: controller) { return reason }
        return nil
    }

    func isAvailable(_ device: StudioDeviceStore) -> Bool {
        availability(device) || StudioRemoteStorage.identity(controller: controller, device: device) != nil
    }
    /// Copy only. Availability and browser creation continue to use their existing gates.
    func unavailableReason(_ device: StudioDeviceStore) -> String? {
        if !isAvailable(device), let guidance = controller?.additionalPrinterGuidance { return guidance }
        let storage = controller?.status?.printer_storage
        let serial = device.endpoint?.serial
        let matches = storage.flatMap { storage in
            serial.map { StudioRemotePrintPolicy.printerSerialSHA256($0) == storage.printer_serial_sha256 }
        }
        return StudioStorageAvailabilityPresentation.unavailableReason(.init(
            localAccessAvailable: availability(device),
            remoteIdentityAvailable: StudioRemoteStorage.identity(controller: controller, device: device) != nil,
            monitoringConnected: device.phase == .connected,
            monitoringUsesRemoteAccess: device.connectionUsesRemoteAccess,
            reconnecting: device.isBusy || controller?.phase == .connecting || controller?.connectionRecovery == .reconnecting,
            hasPrinterIdentity: serial != nil,
            macConfigured: controller?.configuration != nil,
            macTransportFresh: controller?.transportIsFresh == true,
            storageReported: storage != nil,
            storageUsable: storage?.usable == true,
            storageMatchesPrinter: matches,
            macAPIAvailable: controller?.remotePrintAPI != nil))
    }
    var isBusy: Bool { listTask != nil || transfer != nil || deleting != nil || verifying != nil }
    var isListing: Bool { listTask != nil }
    /// Why storage actions wait right now (nil exactly when `isBusy` is false).
    var busyReason: String? {
        if listTask != nil { return Self.listingReason }
        if transfer != nil { return "Wait for the current transfer to finish." }
        if deleting != nil { return "Wait for the file to finish deleting." }
        if verifying != nil { return "Wait for the file check to finish." }
        return nil
    }
    static let listingReason = "Wait for the file list to finish loading."

    /// The browser for the device's current session; a new session starts a
    /// fresh browser (the old lease is invalidated, cancelling its work).
    private func currentBrowser(_ device: StudioDeviceStore) -> (any StudioStorageBrowsing)? {
        if let browser, browser.isCurrent(for: device) { return browser }
        let previous = browser.map { ObjectIdentifier($0) }
        invalidateListing()
        browser?.invalidate(); browser = nil
        let next: (any StudioStorageBrowsing)?
        if availability(device) { next = makeBrowser(device) }
        else if let controller { next = try? StudioRemoteStorageBrowser(controller: controller, device: device, resumeRoot: StudioRemoteDownloadJournal.productionRoot) }
        else { next = nil }
        guard let next else { return nil }
        browser = next
        refreshRemoteDeleteAdmission()
        listingEndpoint = nil
        let key = device.endpoint?.serial
        if previous != ObjectIdentifier(next) {
            listings = [:]; listState = .idle; listedAt = nil
            modelsFolder = .root; timelapseFolder = nil
        }
        if key != printerKey {
            // Another printer: its local copies say nothing about this one.
            printerKey = key
            for download in downloads.values { try? FileManager.default.removeItem(at: download.url.deletingLastPathComponent()) }
            downloads = [:]; images = [:]
        }
        return next
    }

    func appeared(_ device: StudioDeviceStore) {
        visible = true
        if listings[currentFolder] == nil || currentBrowserIsStale(device) { refresh(device) }
    }

    func disappeared() {
        visible = false
        // Bambu stops the session when the page is hidden; downloads finish.
        invalidateListing()
    }

    private func invalidateListing() {
        listingRequestID = nil
        listTask?.cancel()
        listTask = nil
        if case .loading = listState { listState = listings[currentFolder] == nil ? .idle : .loaded }
    }

    func sessionMayHaveChanged(_ device: StudioDeviceStore) {
        guard visible else { return }
        if currentBrowserIsStale(device) {
            invalidateListing()
            refresh(device)
        }
    }

    private func currentBrowserIsStale(_ device: StudioDeviceStore) -> Bool {
        guard let browser else { return true }
        return !browser.isCurrent(for: device)
    }

    // MARK: Folders and tabs

    var timelapseRoot: PrinterStoragePath {
        if let entry = listings[.root]?.first(where: { $0.kind == .folder && $0.name.lowercased() == "timelapse" }) { return entry.path }
        return (try? PrinterStoragePath(relativePath: "timelapse")) ?? .root
    }
    /// The root was listed and has no timelapse folder.
    var timelapseFolderMissing: Bool {
        guard let root = listings[.root] else { return false }
        return !root.contains { $0.kind == .folder && $0.name.lowercased() == "timelapse" }
    }
    var tabRoot: PrinterStoragePath { tab == .models ? .root : timelapseRoot }
    var currentFolder: PrinterStoragePath { tab == .models ? modelsFolder : (timelapseFolder ?? timelapseRoot) }

    func switchTab(_ next: Tab, device: StudioDeviceStore) {
        guard next != tab else { return }
        tab = next
        if listings[currentFolder] == nil, !(tab == .timelapse && timelapseFolderMissing) { refresh(device) }
        else if listTask == nil { listState = .loaded }
    }

    func open(_ item: StudioStorageItem, device: StudioDeviceStore) {
        guard item.kind == .folder, !isListing else { return }
        if tab == .models { modelsFolder = item.path } else { timelapseFolder = item.path }
        if listings[item.path] == nil { refresh(device) } else { listState = .loaded }
    }

    func goUp(device: StudioDeviceStore) {
        guard currentFolder != tabRoot, let parent = currentFolder.parent, !isListing else { return }
        if tab == .models { modelsFolder = parent } else { timelapseFolder = parent == timelapseRoot ? nil : parent }
        if listings[currentFolder] == nil { refresh(device) } else { listState = .loaded }
    }

    /// The current folder's items for this tab, sorted; plus how many other
    /// files were left out (other types).
    static let systemFolders: Set<String> = ["timelapse", "cache", "logger", "corelogger", "recorder", "ipcam", "log", "logs", "image"]
    func visibleItems() -> (items: [StudioStorageItem], hidden: Int) {
        let all = listings[currentFolder] ?? []
        let wanted: Set<StudioStorageItem.Kind> = tab == .models ? [.folder, .model] : [.folder, .timelapse]
        // The printer's own folders (cache, logs, timelapse, which has its own tab)
        // are not model folders.
        func system(_ item: StudioStorageItem) -> Bool {
            tab == .models && item.kind == .folder && Self.systemFolders.contains(item.name.lowercased())
        }
        let shown = all.filter { wanted.contains($0.kind) && !system($0) }
        // "N other files aren't shown" counts other file types, not the printer's folders.
        return (StudioStorageItem.sorted(shown, by: sort), all.count - shown.count - all.filter(system).count)
    }

    // MARK: Listing

    func refresh(_ device: StudioDeviceStore) {
        guard !isBusy else {
            if listTask == nil { listState = listings[currentFolder] == nil ? .idle : .loaded }
            return
        }
        guard let browser = currentBrowser(device) else { listState = .idle; return }
        if tab == .timelapse, timelapseFolder == nil, timelapseFolderMissing { listState = .loaded; return }
        let folder = currentFolder
        let requestID = UUID()
        let endpoint = device.endpoint
        let session = Self.sessionToken(device)
        let browserID = ObjectIdentifier(browser)
        listingRequestID = requestID
        listState = .loading
        listTask = Task { [weak self] in
            do {
                let items = try await browser.list(folder)
                guard let self, !Task.isCancelled,
                      self.listingRequestID == requestID,
                      self.browser.map({ ObjectIdentifier($0) }) == browserID,
                      device.endpoint == endpoint, Self.sessionToken(device) == session,
                      browser.isCurrent(for: device) else { return }
                self.listingRequestID = nil
                self.listingEndpoint = endpoint
                self.listed(folder, items: items)
            } catch {
                guard let self, !Task.isCancelled,
                      self.listingRequestID == requestID,
                      self.browser.map({ ObjectIdentifier($0) }) == browserID,
                      device.endpoint == endpoint, Self.sessionToken(device) == session,
                      browser.isCurrent(for: device) else { return }
                self.listingRequestID = nil
                self.listFailed(folder, error: error)
            }
        }
    }

    private func listed(_ folder: PrinterStoragePath, items: [StudioStorageItem]) {
        listTask = nil
        store(items, in: folder)
        listState = .loaded
    }

    /// A new listing replaces the old one, and every local copy whose entry
    /// changed size or time, or vanished, is dropped: its plates describe a
    /// file that is no longer on the stick.
    private func store(_ items: [StudioStorageItem], in folder: PrinterStoragePath) {
        listings[folder] = items; listedAt = Date()
        for (path, download) in downloads where (path.parent ?? .root) == folder {
            guard let entry = items.first(where: { $0.path == path }), Self.sameIdentity(download, entry) else {
                discardDownload(path); continue
            }
        }
    }

    nonisolated static func sameIdentity(_ download: Download, _ entry: StudioStorageItem) -> Bool {
        download.size == entry.size && download.modified == entry.modified
    }

    /// true / false when the folder's listing shows the copy's entry
    /// unchanged / changed or gone; nil when the folder isn't listed now.
    func copyMatchesListing(_ path: PrinterStoragePath) -> Bool? {
        guard let download = downloads[path], let listing = listings[path.parent ?? .root] else { return nil }
        guard let entry = listing.first(where: { $0.path == path }) else { return false }
        return Self.sameIdentity(download, entry)
    }

    private func discardDownload(_ path: PrinterStoragePath) {
        if let local = downloads.removeValue(forKey: path) { try? FileManager.default.removeItem(at: local.url.deletingLastPathComponent()) }
        images = images.filter { !$0.key.hasPrefix(path.relativePath + "#") }
    }

    /// SHA-256 of a local file, read in 1 MiB chunks.
    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func listFailed(_ folder: PrinterStoragePath, error: Error) {
        listTask = nil
        if Self.isCancellation(error) { listState = listings[folder] == nil ? .idle : .loaded; return }
        listState = .failed(StudioStorageText.listFailure(error, folder: folder, timelapseRoot: timelapseRoot))
    }

    // MARK: Download

    func download(_ tapped: StudioStorageItem, device: StudioDeviceStore) {
        // The entry as listed now (a detail sheet may hold an older one).
        let item = listings[tapped.path.parent ?? .root]?.first { $0.path == tapped.path } ?? tapped
        guard item.kind != .folder, !isBusy else { return }
        if let size = item.size, size > StudioStorageCommand.downloadLimit {
            notice = Notice(text: StudioStorageText.tooLargeText, isError: true); return
        }
        guard let browser = currentBrowser(device) else { notice = Notice(text: StudioStorageCommand.unavailableText, isError: true); return }
        let directory = downloadsRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { notice = Notice(text: "Polyform Slicer couldn't prepare space for the download.", isError: true); return }
        notice = nil
        transfer = Transfer(path: item.path, received: 0, total: item.size)
        let partial = directory.appendingPathComponent("download.part"), path = item.path
        let report: @Sendable (Int64, Int64?) -> Void = { [weak self] received, total in
            Task { @MainActor [weak self] in self?.progress(path, received: received, total: total) }
        }
        transferTask = Task { [weak self] in
            do {
                _ = try await browser.download(path, to: partial, maximumBytes: StudioStorageCommand.downloadLimit, progress: report)
                // The name is a single validated component (PrinterStoragePath).
                let local = directory.appendingPathComponent(item.name)
                try FileManager.default.moveItem(at: partial, to: local)
                let digest = try await Task.detached(priority: .userInitiated) { try StudioStorageStore.sha256(of: local) }.value
                var info: StudioStorageModelInfo?, problem: String?
                if item.kind == .model {
                    do { info = try await Task.detached(priority: .userInitiated) { try StudioStorageModelInfo.read(url: local) }.value }
                    catch { problem = "This file couldn't be read as a 3MF project, so its plates aren't shown." }
                }
                self?.downloaded(item, url: local, info: info, problem: problem, sha256: digest)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                self?.downloadFailed(item, error: error)
            }
        }
    }

    func cancelDownload() { transferTask?.cancel() }

    func hasRetainedRemoteDownload(_ path: PrinterStoragePath) -> Bool {
        (browser as? StudioRemoteStorageBrowser)?.hasRetainedDownload(path) == true
    }

    private func progress(_ path: PrinterStoragePath, received: Int64, total: Int64?) {
        guard transfer?.path == path else { return }
        transfer?.received = received
        if let total { transfer?.total = total }
    }

    private func downloaded(_ item: StudioStorageItem, url: URL, info: StudioStorageModelInfo?, problem: String?, sha256: String) {
        transfer = nil; transferTask = nil
        if let old = downloads[item.path], old.url != url { try? FileManager.default.removeItem(at: old.url.deletingLastPathComponent()) }
        images = images.filter { !$0.key.hasPrefix(item.path.relativePath + "#") }
        downloads[item.path] = Download(url: url, info: info, problem: problem, size: item.size, modified: item.modified, sha256: sha256)
    }

    private func downloadFailed(_ item: StudioStorageItem, error: Error) {
        transfer = nil; transferTask = nil
        if hasRetainedRemoteDownload(item.path) {
            notice = Notice(text: "Download paused. Resume download continues the same saved copy, even after reopening Polyform Slicer. The printer request is not repeated.", isError: !Self.isCancellation(error)); return
        }
        if Self.isCancellation(error) { notice = Notice(text: "Download stopped.", isError: false); return }
        notice = Notice(text: StudioStorageText.transferFailure(error, name: item.name), isError: true)
    }

    // MARK: Delete

    /// Why this file must not be deleted now, if anything: the file the
    /// printer is printing (deleting it stops the print, spec 09 §4 item 10).
    nonisolated static func deleteBlock(_ item: StudioStorageItem, snapshot: StudioPrinterSnapshot?) -> String? {
        let state = (snapshot?.state ?? "").uppercased()
        guard ["RUNNING", "PAUSE", "PREPARE", "SLICING"].contains(state) else { return nil }
        let reported = snapshot?.gcodeFile ?? ""
        let names = [item.path.relativePath, item.name]
        let matches = !reported.isEmpty && names.contains { reported == $0 || reported.hasSuffix("/" + $0) }
        let byTask = snapshot?.jobName.map { $0 == StudioStorageCommand.taskName(item.name) } ?? false
        if matches || byTask {
            return "\(item.name) is printing. Delete it after the print ends."
        }
        if item.kind == .model && reported.isEmpty {
            return "The printer is printing and hasn't said which file. Wait until it finishes to delete models."
        }
        return nil
    }

    /// Runs after the owner confirmed this one delete. The outcome is judged
    /// from a fresh listing, never from the reply alone; nothing is retried.
    func delete(_ item: StudioStorageItem, device: StudioDeviceStore) {
        guard item.kind != .folder, !isBusy else { return }
        if let block = deleteIdentityBlock(device) { notice = Notice(text: block, isError: true); return }
        if let block = Self.deleteBlock(item, snapshot: device.snapshot) ?? startingPrintBlock(item) {
            notice = Notice(text: block, isError: true); return
        }
        guard let browser = currentBrowser(device),
              let confirmation = try? PrinterStorageDeleteConfirmation(file: item.path) else {
            notice = Notice(text: StudioStorageCommand.unavailableText, isError: true); return
        }
        notice = nil
        deleting = item.path
        let folder = item.path.parent ?? .root
        Task { [weak self] in
            var answer: Error?
            do { try await browser.delete(confirmation) } catch { answer = error }
            var listed: [StudioStorageItem]?
            if !(answer.map(Self.isCancellation) ?? false) { listed = try? await browser.list(folder) }
            self?.deleted(item, folder: folder, error: answer, listing: listed)
        }
    }

    /// Deletes several files after one confirmation with the count. One command
    /// at a time, each judged from a fresh listing; never retried. A blocked
    /// file is skipped and named in the summary.
    func deleteBatch(_ items: [StudioStorageItem], device: StudioDeviceStore) {
        let files = items.filter { $0.kind != .folder }
        guard !isBusy, !files.isEmpty else { return }
        notice = nil
        Task { [weak self] in
            var deletedCount = 0
            var problems: [String] = []
            for item in files {
                guard let self else { return }
                if let block = self.deleteIdentityBlock(device) { problems.append(block); break }
                if let block = Self.deleteBlock(item, snapshot: device.snapshot) ?? self.startingPrintBlock(item) {
                    problems.append(item.name + ": " + block); continue
                }
                guard let browser = self.currentBrowser(device),
                      let confirmation = try? PrinterStorageDeleteConfirmation(file: item.path) else {
                    problems.append(StudioStorageCommand.unavailableText); break
                }
                self.deleting = item.path
                let folder = item.path.parent ?? .root
                var answer: Error?
                do { try await browser.delete(confirmation) } catch { answer = error }
                var listed: [StudioStorageItem]?
                if !(answer.map(Self.isCancellation) ?? false) { listed = try? await browser.list(folder) }
                self.deleted(item, folder: folder, error: answer, listing: listed)
                if listed?.contains(where: { $0.path == item.path }) == false { deletedCount += 1 }
                else if let text = self.notice?.text { problems.append(text) }
                if answer.map(Self.isCancellation) ?? false { break }
            }
            guard let self else { return }
            let summary = Self.batchSummary(deleted: deletedCount, of: files.count)
            self.notice = Notice(text: ([summary] + problems).joined(separator: " "), isError: !problems.isEmpty,
                                 isSuccessfulDeletion: deletedCount == files.count && problems.isEmpty)
        }
    }

    static func batchSummary(deleted: Int, of total: Int) -> String {
        if deleted == total { return total == 1 ? "Deleted 1 file from printer storage." : "Deleted \(total) files from printer storage." }
        return "Deleted \(deleted) of \(total) files."
    }

    /// The printer may be about to read this file: a print of it was just
    /// sent from storage or from the Print sheet and hasn't been seen running.
    private func startingPrintBlock(_ item: StudioStorageItem) -> String? {
        let text = "\(item.name) was just sent to the printer. Wait until the printer reports the print, or settle it first."
        if let job = printJob, job.blocks, job.path == item.path { return text }
        if let lanPrinter, lanPrinter.jobs.contains(where: { ($0.blocks || $0.id == lanPrinter.watchingJob) && $0.remoteFile == item.path.relativePath }) {
            return text
        }
        return nil
    }

    private func deleted(_ item: StudioStorageItem, folder: PrinterStoragePath, error: Error?, listing: [StudioStorageItem]?) {
        deleting = nil
        if let listing { store(listing, in: folder) }
        let stillListed = listing?.contains { $0.path == item.path }
        if stillListed == false {
            discardDownload(item.path)
            notice = Notice(text: "Deleted \(item.name) from printer storage.", isError: false, isSuccessfulDeletion: true)
        } else if let error {
            notice = Notice(text: StudioStorageText.deleteFailure(error, name: item.name), isError: true)
        } else if stillListed == true {
            notice = Notice(text: "The printer answered, but \(item.name) is still listed. Refresh to check again.", isError: true)
        } else {
            notice = Notice(text: "Delete sent, but not confirmed. Refresh to check.", isError: true)
        }
    }

    func clearNotice() { notice = nil }

    // MARK: Thumbnails

    func image(_ path: PrinterStoragePath, plate: Int? = nil) -> UIImage? {
        guard let info = downloads[path]?.info else { return nil }
        let data = plate.flatMap { number in info.plates.first { $0.index == number }?.thumbnail } ?? info.firstThumbnail
        guard let data else { return nil }
        let key = path.relativePath + "#" + (plate.map(String.init) ?? "first")
        if let cached = images[key] { return cached }
        let image = UIImage(data: data)
        images[key] = image
        return image
    }

    // MARK: Print from storage

    func context(_ device: StudioDeviceStore) -> StudioStoragePrinterContext {
        let snapshot = device.snapshot
        var context = StudioStoragePrinterContext()
        let browserCurrent = browser?.isCurrent(for: device) ?? false
        context.homeNetwork = browserCurrent && printBinding(device) != nil
        context.idle = StudioLANPrinter.idleStates.contains((snapshot?.state ?? "").uppercased())
        context.printerIsH2C = device.projectPrinterModel == "Bambu Lab H2C"
        context.slots = (try? device.printerSyncInventory(.filaments))?.slots.map { slot in
            StudioBridgePrintSlot(amsID: slot.amsID, slotID: slot.trayID, material: slot.material, color: slot.color,
                                  filamentID: slot.filamentID, extruder: slot.logicalExtruder)
        }
        context.nozzlesReported = snapshot?.nozzlesReported == true
        for nozzle in snapshot?.nozzles ?? [] where nozzle.location == "extruder" {
            if let position = nozzle.position, let diameter = nozzle.diameter { context.toolheadDiameters[position] = diameter }
        }
        context.hasHotendRack = snapshot?.nozzles.contains { $0.location == "rack" } == true
        context.otherPrintBlocks = otherPrintBlocker()
        return context
    }

    /// Admission seam: current authenticated MQTT session plus the selected
    /// storage route. A remote browser also proves controller/printer/session.
    func printBinding(_ device: StudioDeviceStore) -> StudioStoragePrintBinding? {
        guard browser?.isCurrent(for: device) == true, device.canSendControlCommands, device.statusIsFresh,
              let inventory = try? device.printerSyncInventory(.printer) else { return nil }
        let remote: StudioFileTransferIdentity?
        if device.connectionUsesRemoteAccess {
            guard browser is StudioRemoteStorageBrowser,
                  let value = StudioRemoteStorage.identity(controller: controller, device: device),
                  value.printerSHA256 == inventory.binding.deviceKey else { return nil }
            remote = value
        } else { remote = browser is StudioRemoteStorageBrowser ? StudioRemoteStorage.identity(controller: controller, device: device) : nil }
        return .init(printerSHA256: inventory.binding.deviceKey, mqttSession: inventory.binding.transportSessionID, remoteStorage: remote)
    }

    func hotendReview(_ item: StudioStorageItem, plate: StudioStorageModelInfo.Plate,
                      device: StudioDeviceStore, filaments: [StudioBridgePrintFilament]) -> StudioStorageHotendReview? {
        guard let binding = printBinding(device), let download = downloads[item.path], fileProblem(item.path) == nil,
              download.info?.plates.contains(plate) == true, let inventory = try? device.printerSyncInventory(.printer),
              let ams = try? device.printerSyncInventory(.filaments), let report = try? device.reportedNozzlesForMapping(),
              inventory.binding == ams.binding, StudioPrintHotendChoice.unambiguous(inventory.nozzles, replacementTarget: report.replacementTarget) else { return nil }
        return .init(binding: binding, archiveSHA256: download.sha256, plate: plate, inventory: inventory, ams: ams,
                     filaments: filaments, replacementTarget: report.replacementTarget)
    }

    func plan(_ item: StudioStorageItem, plate: StudioStorageModelInfo.Plate, device: StudioDeviceStore,
              choices: [Int: String], hotends: StudioStorageHotendSelection? = nil) -> StudioStoragePrintPlan {
        var context = context(device)
        context.fileProblem = fileProblem(item.path)
        let initial = StudioStoragePrintPlan.build(path: item.path, fileName: item.name, plate: plate, context: context, choices: choices)
        if initial.twoNozzles && !initial.needsNozzleMapping && initial.canPrint {
            // Static left-only printing needs no mapping query, but still
            // requires the exact slice's flow, size and healthy mounted nozzle.
            guard let review = hotendReview(item, plate: plate, device: device, filaments: initial.filaments),
                  let routing = plate.routing,
                  let completed = try? routing.completed,
                  let slice = StudioPrintHotendChoice.slice(routing: completed, diameters: plate.nozzleDiameters),
                  let fixed = StudioPrintHotendChoice.fixedLeftMapping(slice),
                  StudioPrintHotendChoice.assignmentValid(fixed, slice: slice, nozzles: review.inventory.nozzles,
                      replacementTarget: review.replacementTarget) else {
                context.fileProblem = "The mounted left hotend needs a current, healthy report matching this plate's size and flow."
                return StudioStoragePrintPlan.build(path: item.path, fileName: item.name, plate: plate, context: context, choices: choices)
            }
            // The verification map is internal; project_file retains no mapping.
            return initial
        }
        guard initial.needsNozzleMapping, let hotends else { return initial }
        let review = hotendReview(item, plate: plate, device: device, filaments: initial.filaments)
        guard hotends.valid(for: review) else {
            context.fileProblem = "The printer, storage session or print setup changed. Ask for hotend assignments again."
            return StudioStoragePrintPlan.build(path: item.path, fileName: item.name, plate: plate, context: context, choices: choices)
        }
        return StudioStoragePrintPlan.build(path: item.path, fileName: item.name, plate: plate, context: context,
                                            choices: choices, nozzleMapping: hotends.mapping)
    }

    /// Read-only recommendation. Slot changes, another query, reconnection or
    /// an inventory/file change invalidate it before it can reach project_file.
    func requestHotends(_ item: StudioStorageItem, plate: StudioStorageModelInfo.Plate,
                        device: StudioDeviceStore, choices: [Int: String]) async throws -> StudioStorageHotendSelection {
        let plan = plan(item, plate: plate, device: device, choices: choices)
        guard plan.needsNozzleMapping, plan.problems.allSatisfy({ $0 == StudioStoragePrintPlan.hotendText }),
              plate.routing != nil, let review = hotendReview(item, plate: plate, device: device, filaments: plan.filaments) else {
            throw StudioProblem.message(plan.problems.first ?? StudioStorageRouting.unavailable)
        }
        let reported = try device.reportedNozzlesForMapping()
        return try await StudioStorageHotendSelection.request(review: review, nozzles: reported.nozzles, send: { query in
            try await device.sendPrinterCommand(query, timeout: 15, allowRemote: true)
        }, current: { self.hotendReview(item, plate: plate, device: device, filaments: plan.filaments) })
    }

    static let changedText = "The file on printer storage changed since it was downloaded. Download it again to review it."

    /// Whether the reviewed copy can still stand for the file on the stick.
    private func fileProblem(_ path: PrinterStoragePath) -> String? {
        if deleting == path { return "This file is being deleted." }
        guard downloads[path] != nil else { return "Download the file again to review it." }
        if copyMatchesListing(path) == false { return Self.changedText }
        return nil
    }

    /// Bambu fetches the model from the printer on every Print. Before the
    /// command, the folder is listed again and the file downloaded again:
    /// its entry and SHA-256 must equal the reviewed copy. nil = unchanged.
    func verifyStoredCopy(_ path: PrinterStoragePath, device: StudioDeviceStore) async -> String? {
        guard !isBusy else { return "Another storage operation is still running. Try again when it finishes." }
        guard let reviewed = downloads[path] else { return "Download the file again to review it." }
        let binding = printBinding(device) // startPrint separately requires non-nil admission
        guard let browser = currentBrowser(device) else { return StudioStorageCommand.unavailableText }
        let folder = path.parent ?? .root
        let directory = downloadsRoot.appendingPathComponent("check-" + UUID().uuidString, isDirectory: true)
        verifying = Transfer(path: path, received: 0, total: reviewed.size)
        defer { verifying = nil; try? FileManager.default.removeItem(at: directory) }
        do {
            let items = try await browser.list(folder)
            store(items, in: folder)
            guard downloads[path] == reviewed else { return Self.changedText }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let copy = directory.appendingPathComponent("check.part")
            let report: @Sendable (Int64, Int64?) -> Void = { [weak self] received, total in
                Task { @MainActor [weak self] in
                    guard self?.verifying?.path == path else { return }
                    self?.verifying?.received = received
                    if let total { self?.verifying?.total = total }
                }
            }
            _ = try await browser.download(path, to: copy, maximumBytes: StudioStorageCommand.downloadLimit, progress: report)
            let digest = try await Task.detached(priority: .userInitiated) { try StudioStorageStore.sha256(of: copy) }.value
            guard binding == printBinding(device), downloads[path] == reviewed else { return "The printer or storage session changed. Review the file again." }
            guard digest == reviewed.sha256 else { discardDownload(path); return Self.changedText }
            return nil
        } catch {
            if Self.isCancellation(error) || Task.isCancelled { return "Print canceled. Nothing was sent to the printer." }
            return "Polyform Slicer couldn't confirm the file on printer storage, so nothing was sent. " +
                StudioStorageText.transferFailure(error, name: path.name ?? "")
        }
    }

    /// Sends one project_file after confirming the stick still holds the
    /// reviewed file and checking the plan again against the printer as it is
    /// now, with nothing awaited between that check and the send. Never
    /// resent; the outcome comes from the printer's report. Cancelling the
    /// calling task before the send aborts it.
    func startPrint(_ item: StudioStorageItem, plateIndex: Int, choices: [Int: String], device: StudioDeviceStore,
                    hotends: StudioStorageHotendSelection? = nil) async {
        guard printJob?.blocks != true else { return }
        let admittedAt = Date()
        let optedInAtTap = usage.enabled
        guard let plate = downloads[item.path]?.info?.plates.first(where: { $0.index == plateIndex }) else {
            notice = Notice(text: "Download the file again to review it.", isError: true); return
        }
        let first = plan(item, plate: plate, device: device, choices: choices, hotends: hotends)
        guard let admission = printBinding(device) else { notice = Notice(text: "The printer or storage session changed.", isError: true); return }
        guard first.canPrint else { notice = Notice(text: first.problems[0], isError: true); return }
        let reviewed = hotendReview(item, plate: plate, device: device, filaments: first.filaments)
        guard reviewed != nil else {
            notice = Notice(text: "The printer inventory needs a current report. Review the file again.", isError: true); return
        }
        if let problem = await verifyStoredCopy(item.path, device: device) { notice = Notice(text: problem, isError: true); return }
        guard !Task.isCancelled else { notice = Notice(text: "Print canceled. Nothing was sent to the printer.", isError: false); return }
        // Final check, synchronous up to the send: same reviewed copy, same
        // printer state, LAN session, ledgers and mapping as just confirmed.
        guard admission == printBinding(device), let current = downloads[item.path]?.info?.plates.first(where: { $0.index == plateIndex }), current == plate else {
            notice = Notice(text: Self.changedText, isError: true); return
        }
        let plan = plan(item, plate: current, device: device, choices: choices, hotends: hotends)
        guard plan.filaments == first.filaments,
              reviewed == hotendReview(item, plate: current, device: device, filaments: plan.filaments) else {
            notice = Notice(text: "The hotends or loaded filaments changed while checking the file. Review the assignments again.", isError: true); return
        }
        guard plan.canPrint, printJob?.blocks != true else {
            notice = Notice(text: plan.problems.first ?? "The print couldn't be started.", isError: true); return
        }
        let id = UUID()
        let pending = StudioStoragePrintJob(id: id, path: item.path, fileName: item.name, plateIndex: plateIndex, state: .sending)
        guard let hash = downloads[item.path]?.sha256 else { return }
        do {
            try printHistory.begin(pending, binding: .init(printerSHA256: admission.printerSHA256,
                archiveSHA256: hash, sessionID: admission.mqttSession,
                controllerID: admission.remoteStorage?.controllerID,
                controllerSessionID: admission.remoteStorage?.sessionID))
        } catch {
            printHistoryIssue = StudioStoragePrintHistory.unavailable
            notice = Notice(text: StudioStoragePrintHistory.unavailable, isError: true); return
        }
        printJob = pending
        let baseline = StudioLANStartWatch.Report(device.snapshot)
        pausedUsage.cancel()
        if optedInAtTap && usage.enabled {
            pausedUsage.prepare(device, usage: usage)
            usage.printMilestone(.printAttempt, jobKey: id.uuidString, startedAt: admittedAt)
            pendingPrintUsage = (id, admittedAt, device.storedPrintRoute)
        }
        // The durable sending record now exists. This is the sole submission;
        // a later launch restores uncertainty and cannot replay this command.
        do {
            let reply = try await device.sendControlCommand(StudioStorageCommand.projectFile(plan), envelope: "print", timeout: 20)
            guard (reply["result"] as? String)?.lowercased() == "success" else {
                updateJob(id, .uncertain, "The printer's answer wasn't a clear yes. Check the printer's screen; Polyform Slicer won't resend it.")
                return
            }
            if let pending = pendingPrintUsage, pending.id == id, usage.enabled {
                usage.printMilestone(.printAccepted, jobKey: id.uuidString, startedAt: pending.startedAt)
            }
            updateJob(id, .accepted, "Waiting for the printer to report it's printing this file…")
            watch(id, path: item.path, taskName: StudioStorageCommand.taskName(item.name), baseline: baseline,
                  binding: admission, device: device)
        } catch let error as StudioFilamentCommandError {
            switch error {
            case .busy: updateJob(id, .notSent, error.errorDescription)
            case .refused(let text): updateJob(id, .failed, text)
            case .unconfirmed, .connectionLost, .receivedUnconfirmed, .notAcknowledged: updateJob(id, .uncertain, error.errorDescription)
            }
        } catch let error as StudioLANCommandError {
            // A connection error alone cannot prove the command stayed on the
            // iPad. Only the explicit update guard is known to run before send.
            updateJob(id, error == .printerUpdating ? .notSent : .uncertain, error.errorDescription)
        } catch {
            updateJob(id, .uncertain, "The print command may have reached the printer. Check its screen; Polyform Slicer won't resend it.")
        }
    }

    private func updateJob(_ id: UUID, _ state: StudioStoragePrintJob.State, _ detail: String?, matchedFailure: Bool = false, reason: StudioUsageSharing.PrintMetric? = nil) {
        guard printJob?.id == id else { return }
        printJob?.state = state; printJob?.detail = detail
        if let printJob {
            do { try printHistory.update(printJob) }
            catch { printHistoryIssue = StudioStoragePrintHistory.unavailable }
        }
        guard let pending = pendingPrintUsage, pending.id == id else { return }
        let event: StudioUsageSharing.Event
        switch state {
        case .sending, .accepted: return
        case .printing: event = .printStarted
        case .failed, .notSent: event = .printFailed
        case .attention: event = matchedFailure ? .printFailed : .printUnconfirmed
        case .completed, .uncertain: event = .printUnconfirmed
        }
        pendingPrintUsage = nil
        if reason != .printPaused { pausedUsage.cancel() }
        if usage.enabled {
            let category: StudioUsageSharing.PrintMetric?
            switch state {
            case .notSent: category = .printPreflightFailed
            case .failed: category = .printCommandFailed
            case .attention where matchedFailure: category = .printPrinterFailed
            default: category = reason
            }
            usage.printOutcome(event, route: pending.route, jobKey: id.uuidString, startedAt: pending.startedAt, reason: category)
        }
    }

    /// Whether a report's gcode_file names exactly this stored file (its
    /// relative path, alone or after a directory prefix), not a similar name.
    nonisolated static func reportNamesFile(_ reported: String?, path: PrinterStoragePath) -> Bool {
        guard let reported, !reported.isEmpty, !path.isRoot else { return false }
        let relative = path.relativePath
        return reported == relative || reported.hasSuffix("/" + relative)
    }

    /// Follows the printer's report (read-only) until it runs our file, or
    /// pauses / fails / raises an error, as the Print sheet does
    /// (StudioLANStartWatch). Only reports from the printer and session the
    /// command went to count, and only a gcode_file naming exactly this file.
    private func watch(_ id: UUID, path: PrinterStoragePath, taskName: String, baseline: StudioLANStartWatch.Report,
                       binding: StudioStoragePrintBinding, device: StudioDeviceStore) {
        watchTask?.cancel()
        let marker = path.relativePath
        watchTask = Task { [weak self, weak device] in
            var watch = StudioLANStartWatch(marker: marker, taskName: taskName, baseline: baseline)
            for _ in 0..<(25 * 60) {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, let device, self.printJob?.id == id else { return }
                guard device.endpoint.map({ StudioRemotePrintPolicy.printerSerialSHA256($0.serial) }) == binding.printerSHA256 else {
                    self.updateJob(id, .uncertain, "Polyform Slicer switched to another printer, so it can't see whether this print started. Check the printer's screen; Polyform Slicer won't resend it.")
                    return
                }
                guard self.printBinding(device) == binding else { continue }
                guard device.statusIsFresh, let snapshot = device.snapshot, snapshot.state != nil else { continue }
                var report = StudioLANStartWatch.Report(snapshot)
                if let reported = snapshot.gcodeFile { report.gcodeFile = Self.reportNamesFile(reported, path: path) ? marker : "" }
                switch watch.observe(report) {
                case .completed?:
                    self.updateJob(id, .completed, "The printer reported completion before a running status was seen.")
                    return
                case .printing?:
                    self.updateJob(id, .printing, "Seen in the printer's report: it's running this file.")
                    return
                case .attention(let what)?:
                    let paused = report.state?.uppercased() == "PAUSE"
                    if paused, let pending = self.pendingPrintUsage, pending.id == id {
                        self.pausedUsage.observe(device, usage: self.usage, id: id, created: pending.startedAt,
                                                 serialHash: binding.printerSHA256, session: binding.mqttSession,
                                                 file: marker, stored: true)
                    }
                    self.updateJob(id, .attention, what + (snapshot.errorSummary.map { " " + $0 + "." } ?? "") + " Check the printer's screen.",
                                   matchedFailure: watch.matchedFailure, reason: paused ? .printPaused : nil)
                    return
                case .preparing?:
                    self.updateJob(id, .accepted, "The printer is preparing (heating, leveling, calibrating).")
                case nil: break
                }
            }
            self?.updateJob(id, .uncertain, "The printer accepted the job but hasn't reported printing it. Check its screen.", reason: .printTimeout)
        }
    }

    func acknowledgePrintJob() {
        guard var job = printJob, job.state == .uncertain else { return }
        job.acknowledged = true
        do { try printHistory.update(job); printJob = job }
        catch { printHistoryIssue = StudioStoragePrintHistory.unavailable }
    }

    func dismissPrintJob() {
        guard let job = printJob, !job.blocks else { return }
        do { try printHistory.update(job, dismissed: true) }
        catch { printHistoryIssue = StudioStoragePrintHistory.unavailable; return }
        watchTask?.cancel(); watchTask = nil
        printJob = nil
    }

    nonisolated private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let failure = error as? TransferFailure { return failure.code == .cancelled || failure.code == .staleSelection }
        return false
    }
}

// MARK: - Text

enum StudioStorageText {
    static let tooLargeText = "This file is larger than 200 MB, the most Polyform Slicer downloads from the printer."
    static let storageUnavailableText = "Can't read printer storage. Check that the USB drive or microSD card is inserted and readable on the printer."

    static func size(_ bytes: Int64?) -> String {
        guard let bytes else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func date(_ date: Date?) -> String {
        guard let date else { return "" }
        // The iPad's own date style ("15 Oct 2026, 11:00"), not ISO.
        return date.formatted(.dateTime.day().month(.abbreviated).year().hour().minute())
    }

    /// Bambu's short_time(get_time_dhms): 1d0h5m, 1h23m, 45m.
    static func duration(_ seconds: Int) -> String {
        let total = max(0, seconds)
        let days = total / 86_400, hours = total % 86_400 / 3600, minutes = total % 3600 / 60
        if days > 0 { return "\(days)d\(hours)h\(minutes)m" }
        if hours > 0 { return "\(hours)h\(minutes)m" }
        return "\(minutes)m"
    }

    /// Bambu rounds the model weight to whole grams.
    static func grams(_ value: Double) -> String { "\(Int(value.rounded()))g" }

    /// The same colour as a chip value (`StudioFilamentChip`); grey when unreadable.
    static func chipColor(_ text: String) -> StudioMaterialColors.Value {
        var hex = text.hasPrefix("#") ? String(text.dropFirst()) : text
        if hex.count == 8 { hex = String(hex.prefix(6)) }
        return StudioMaterialColors.Value(hex: "#" + hex) ?? StudioMaterialColors.Value(hex: "#8E8E93")!
    }

    static func color(_ text: String) -> Color {
        var hex = text.hasPrefix("#") ? String(text.dropFirst()) : text
        if hex.count == 8 { hex = String(hex.prefix(6)) }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return .gray }
        return Color(red: Double((value >> 16) & 0xff) / 255, green: Double((value >> 8) & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }

    static func listFailure(_ error: Error, folder: PrinterStoragePath, timelapseRoot: PrinterStoragePath) -> String {
        if error as? StudioStorageError == .notFound || (error as? TransferFailure)?.replyCode == 550 {
            if folder.isRoot { return storageUnavailableText }
            if folder == timelapseRoot { return "Printer storage has no timelapse folder yet." }
            return "This folder is no longer on printer storage. Go back and refresh."
        }
        if (error as? TransferFailure)?.code == .tooLarge { return "This folder has too many files to show." }
        return common(error) ?? "Couldn't load the files. Check the Wi-Fi and try again."
    }

    static func transferFailure(_ error: Error, name: String) -> String {
        if (error as? TransferFailure)?.code == .tooLarge { return tooLargeText }
        if (error as? TransferFailure)?.code == .integrityMismatch {
            return "The download of \(name) was incomplete, so it was discarded. Try again."
        }
        if error as? StudioStorageError == .notFound || (error as? TransferFailure)?.replyCode == 550 {
            return "\(name) is no longer on printer storage. Refresh the list."
        }
        return common(error) ?? "The download of \(name) failed."
    }

    static func deleteFailure(_ error: Error, name: String) -> String {
        if let failure = error as? TransferFailure {
            if failure.code == .remoteRejected, failure.remoteWriteState == .notAttempted, let code = failure.replyCode, code != 530, code != 421 {
                return "The printer refused to delete \(name) (reply \(code))."
            }
            if failure.remoteWriteState == .uncertain {
                return "The printer didn't confirm the delete, and the list couldn't be checked. Refresh to see whether \(name) is still there."
            }
        }
        if error as? StudioStorageError == .notFound { return "\(name) is no longer on printer storage." }
        return common(error) ?? "\(name) couldn't be deleted."
    }

    /// The §3.1 texts where the FTPS outcome means the same thing.
    private static func common(_ error: Error) -> String? {
        guard let failure = error as? TransferFailure else { return (error as? LocalizedError)?.errorDescription }
        switch failure.code {
        case .certificateRejected: return "The printer's identity couldn't be verified, so nothing was read or changed."
        case .connectionFailed: return "The printer didn't accept the storage connection. Check that the " + StudioDeviceWord.name + " is on the printer's network and Developer Mode is on."
        case .timeout: return "Timed out. Try again."
        case .sessionNotResumed: return "The printer's protected data channel wasn't accepted."
        case .operationInProgress: return "Another storage operation is still running. Try again when it finishes."
        case .cancelled, .staleSelection: return "Stopped because the printer connection changed."
        case .dataFailed: return "The connection dropped. Try again."
        case .protocolRejected: return "The printer's answer couldn't be read."
        case .remoteRejected:
            switch failure.replyCode {
            case 530?: return "The printer refused the access code."
            case 421?: return "The printer is busy. Try again later."
            case 450?, 451?, 452?: return "The printer couldn't read its storage. Try again."
            default: return "The printer refused the request" + (failure.replyCode.map { " (reply \($0))." } ?? ".")
            }
        default: return "The storage operation failed (\(failure.code.rawValue))."
        }
    }
}

// MARK: - Page

/// Explains a failed existing storage gate. This model never opens a browser or enables an operation.
enum StudioStorageAvailabilityPresentation {
    struct Context {
        var localAccessAvailable = false
        var remoteIdentityAvailable = false
        var monitoringConnected = false
        var monitoringUsesRemoteAccess = false
        var reconnecting = false
        var hasPrinterIdentity = false
        var macConfigured = false
        var macTransportFresh = false
        var storageReported = false
        var storageUsable = false
        var storageMatchesPrinter: Bool? = nil
        var macAPIAvailable = false
    }

    static func unavailableReason(_ context: Context) -> String? {
        // These are the exact existing availability gates, supplied by the Store.
        if context.localAccessAvailable || context.remoteIdentityAvailable { return nil }
        if !context.hasPrinterIdentity {
            return "Select the printer in Connection setup before browsing its storage."
        }
        if context.macTransportFresh {
            if context.storageMatchesPrinter == false {
                return "Your computer's storage connection belongs to a different printer. Check connection settings."
            }
            if !context.storageReported || !context.storageUsable {
                return "Connected via your computer, but this Polyform Slicer Companion does not provide ready printer storage. Update Polyform Slicer Companion or connect on the printer’s Wi-Fi."
            }
            if !context.macAPIAvailable {
                return "The computer storage connection is updating. Wait for it to reconnect, then refresh."
            }
            return "Storage access has not been verified for this printer. Check connection settings."
        }
        if context.monitoringConnected && !context.monitoringUsesRemoteAccess {
            return "Connected for printer status, but local file access is not ready. Reconnect on the printer’s Wi-Fi, or connect your computer for storage."
        }
        if context.reconnecting {
            return "Printer storage is waiting for the connection to finish reconnecting."
        }
        if context.monitoringConnected && context.monitoringUsesRemoteAccess {
            return "Connected via your computer for printer status. Storage needs a ready Polyform Slicer Companion connection."
        }
        if context.macConfigured {
            return "Connect your computer to browse printer storage, or connect on the printer’s Wi-Fi."
        }
        return "Connect on the printer’s Wi-Fi to browse printer storage."
    }
}

/// The phone keeps file-operation feedback out of the file list's layout.
private struct StudioStoragePhoneNotice {
    let text: String
    let tone: StudioInlineStatus.Tone
    var detail: String? = nil
    var action: StudioNoticeHost.Action? = nil
    var dismissIdentifier: String? = nil
    var dismiss: (() -> Void)? = nil

    @MainActor static func job(_ job: StudioStoragePrintJob, store: StudioStorageStore) -> Self {
        let waiting = job.state == .sending || job.state == .accepted
        let failed = [.attention, .failed, .notSent, .uncertain].contains(job.state)
        let text = job.state == .accepted ? "Waiting for \(job.fileName) to start…"
            : job.state == .printing ? "Printing \(job.fileName)" : job.headline
        var notice = Self(text: text, tone: failed ? .failure : waiting ? .working : .info, detail: job.detail)
        if job.state == .uncertain && !job.acknowledged {
            notice.action = .init(title: "I checked the printer", identifier: "storage.job.acknowledge") {
                store.acknowledgePrintJob()
            }
        }
        if !job.blocks {
            notice.dismissIdentifier = "storage.job.dismiss"
            notice.dismiss = { store.dismissPrintJob() }
        }
        return notice
    }
}

private struct StudioStoragePhoneNoticeBar: ViewModifier {
    let enabled: Bool
    @Environment(\.isPresented) private var isPresented

    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.studioNoticeBar(presented: isPresented) }
        else { content }
    }
}

private struct StudioStoragePhoneWidth: ViewModifier {
    let enabled: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            // The Files tab gives this page 16-point insets inside its ScrollView.
            content.containerRelativeFrame(.horizontal, alignment: .leading) { width, _ in
                max(1, width - 2 * StudioSpace.x16)
            }
        } else { content }
    }
}

struct StudioStoragePage: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var device: StudioDeviceStore
    /// The app's shared Print-sheet ledger and paired controller, so a print
    /// from storage waits for theirs (StudioPrintRouteGate). nil: not passed in.
    var lanPrinter: StudioLANPrinter? = nil
    var controller: StudioControllerStore? = nil
    var openConnectionSetup: (() -> Void)? = nil
    /// Render retained listing only; do not request or mutate remote storage.
    var displayOnly = false
    /// The iPhone's Files tab: the same store and actions, one file per row.
    var compact = false
    var requestedTab: Binding<StudioStorageStore.Tab?> = .constant(nil)
    @ObservedObject private var store = StudioStorageStore.shared
    @State private var selected: StudioStorageItem?
    /// "Print…" from a card's menu: the detail sheet downloads, then opens the print review.
    @State private var printWhenReady = false
    @State private var pendingDelete: StudioStorageItem?
    /// Select mode: several files at once, deleted after one confirmation.
    @State private var selecting = false
    @State private var chosen: Set<String> = []
    @State private var batchDeletion: BatchDeletion?
    @State private var showsFileInfo = false
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13

    private struct SelectionScope: Equatable {
        let device: ObjectIdentifier
        let printer: String?
        let tab: StudioStorageStore.Tab
        let folder: PrinterStoragePath
    }

    private struct BatchDeletion {
        let scope: SelectionScope
        let files: [StudioStorageItem]

        var title: String {
            files.count == 1 ? "Delete 1 file from printer storage?" : "Delete \(files.count) files from printer storage?"
        }
    }

    private var labelFont: Font { .system(size: labelSize) }
    private var chosenItems: [StudioStorageItem] {
        store.visibleItems().items.filter { $0.kind != .folder && chosen.contains($0.id) }
    }
    private var selectionScope: SelectionScope {
        SelectionScope(device: ObjectIdentifier(device), printer: device.endpoint?.serial,
                       tab: store.tab, folder: store.currentFolder)
    }
    private var phoneAccessibilityLayout: Bool { compact && dynamicTypeSize.isAccessibilitySize }
    private var phonePrinterName: String? { compact ? device.endpoint?.displayName : nil }

    private func clearSelection() {
        selecting = false
        chosen = []
        batchDeletion = nil
    }

    private func openRequestedTab() {
        guard !displayOnly, !store.isBusy, let destination = requestedTab.wrappedValue else { return }
        requestedTab.wrappedValue = nil
        store.switchTab(destination, device: device)
    }

    var body: some View {
        let available = displayOnly ? store.hasRetainedListing(for: device) : store.isAvailable(device)
        let notice = phoneNotice(available: available)
        VStack(alignment: .leading, spacing: 12) {
            header(available: available)
            if compact {
                controls.disabled(!available)
                if selecting { selectionBar.disabled(!available) }
                phoneContent(available: available)
            } else if !available {
                Label(store.unavailableReason(device) ?? "Printer storage access is being checked.", systemImage: "wifi.exclamationmark")
                    .font(labelFont).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioColor.warning.opacity(0.09), in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                    .accessibilityIdentifier("storage.unavailable")
                if let openConnectionSetup {
                    Button("Connection setup", action: openConnectionSetup)
                        .buttonStyle(.studioSecondary).accessibilityIdentifier("storage.connectionSetup")
                }
            } else {
                controls
                if selecting { selectionBar }
                if let job = store.printJob { jobBanner(job) }
                content
            }
        }
        .modifier(StudioStoragePhoneWidth(enabled: compact))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("storage.page")
        // What a file action answered ("Deleted", why it failed): the thin bar, so the list stays put.
        .studioNotice(displayOnly || compact ? nil : store.notice?.text, tone: store.notice?.isError == true ? .failure : .success,
                      identifier: "storage.notice", dismissIdentifier: "storage.notice.dismiss", dismiss: { store.clearNotice() })
        .studioNotice(notice?.text, tone: notice?.tone ?? .info, identifier: "phone.storage.notice",
                      dismissIdentifier: notice?.dismissIdentifier, action: notice?.action, detail: notice?.detail, dismiss: notice?.dismiss)
        .onAppear {
            if !displayOnly {
                store.attach(lanPrinter: lanPrinter, controller: controller)
                store.appeared(device)
                openRequestedTab()
            }
        }
        .onChange(of: requestedTab.wrappedValue) { openRequestedTab() }
        .onChange(of: store.isBusy) { _, busy in if !busy { openRequestedTab() } }
        .onDisappear { requestedTab.wrappedValue = nil; store.disappeared() }
        .onChange(of: selectionScope) { clearSelection(); pendingDelete = nil }
        .onChange(of: displayOnly) { _, retained in
            if retained {
                // A confirmation or file sheet cannot carry stale authority forward.
                clearSelection(); pendingDelete = nil; selected = nil
                store.disappeared()
            } else { store.attach(lanPrinter: lanPrinter, controller: controller); store.appeared(device) }
        }
        .onChange(of: StudioStorageStore.sessionToken(device)) { if !displayOnly { store.sessionMayHaveChanged(device) } }
        .onChange(of: controller?.status?.session_id) { if !displayOnly { store.sessionMayHaveChanged(device) } }
        .onChange(of: controller?.status?.printer_storage?.usable) { if !displayOnly { store.sessionMayHaveChanged(device) } }
        .sheet(item: $selected) { item in
            StudioStorageDetailSheet(device: device, store: store, item: item, printWhenReady: printWhenReady, compact: compact)
        }
        .onChange(of: store.remoteDeleteAdmissionSignal) { _, _ in
            if store.deleteIdentityBlock(device) != nil { pendingDelete = nil; batchDeletion = nil }
        }
        .onChange(of: device.identityChangeBlock) { _, _ in
            if store.deleteIdentityBlock(device) != nil { pendingDelete = nil; batchDeletion = nil }
        }
        .modifier(StudioStorageDeleteAlert(item: $pendingDelete, printerName: phonePrinterName) { store.delete($0, device: device) })
    }

    @ViewBuilder private func header(available: Bool) -> some View {
        if compact { compactHeader(available: available) } else { regularHeader(available: available) }
    }

    /// The phone keeps the same header while the connection or file list changes.
    private func compactHeader(available: Bool) -> some View {
        let layout = phoneAccessibilityLayout
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        return layout {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                    Text("Printer storage").font(.subheadline.weight(.semibold)).foregroundStyle(StudioColor.textPrimary)
                        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("storage.location")
                    if let phonePrinterName {
                        Text(phonePrinterName).font(.footnote).foregroundStyle(StudioColor.textSecondary)
                            .accessibilityIdentifier("storage.printerName")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                if phoneAccessibilityLayout { Spacer(minLength: 0) }
                fileInfoButton
            }
            if !phoneAccessibilityLayout { Spacer(minLength: 0) }
            compactHeaderActions(available: available)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityIdentifier("storage.header")
    }

    private var fileInfoButton: some View {
        Button { showsFileInfo = true } label: {
            Image(systemName: "info.circle").frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.plain).foregroundStyle(StudioColor.textSecondary)
        .accessibilityLabel("About these files").accessibilityIdentifier("storage.info")
        .popover(isPresented: $showsFileInfo) { fileInfo.padding(20).presentationCompactAdaptation(.popover) }
    }

    private func compactHeaderActions(available: Bool) -> some View {
        HStack(spacing: 10) {
            Button(selecting ? "Done" : "Select") {
                selecting.toggle(); chosen = []
            }
            .buttonStyle(.studioQuiet)
            .disabled(!available)
            .accessibilityIdentifier("storage.select")
            if phoneAccessibilityLayout { Spacer(minLength: 0) }
            Button { store.refresh(device) } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 15, weight: .semibold))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.studioSecondary)
            .accessibilityLabel("Refresh")
            .accessibilityIdentifier("storage.refresh")
            .disabled(!available)
            .studioDisabledReason(store.busyReason)
        }
    }

    private var fileInfo: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Files on printer storage").font(.headline)
            if store.hasRetainedListing(for: device), store.visibleItems().hidden > 0 {
                Text("Only \(store.tab.rawValue.lowercased()) files and folders are shown.")
                    .accessibilityIdentifier("storage.hidden")
            }
            Text("Downloads stay until Polyform Slicer closes. Share to keep a copy.")
                .accessibilityIdentifier("storage.note")
        }
        .font(.subheadline).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 300, alignment: .leading)
    }

    private func phoneNotice(available: Bool) -> StudioStoragePhoneNotice? {
        guard compact, !displayOnly else { return nil }
        if let notice = store.notice, notice.isError {
            return .init(text: notice.text, tone: .failure,
                         dismissIdentifier: "storage.notice.dismiss", dismiss: { store.clearNotice() })
        }
        if let job = store.printJob, job.blocks || [.attention, .failed, .notSent].contains(job.state) {
            return .job(job, store: store)
        }
        if available, case .failed(let text) = store.listState,
           store.hasRetainedListing(for: device), !store.visibleItems().items.isEmpty {
            let retry: StudioNoticeHost.Action? = store.isBusy ? nil
                : .init(title: "Try again", identifier: "storage.retry", run: { store.refresh(device) })
            return .init(text: text, tone: .failure, action: retry)
        }
        if let notice = store.notice, !notice.isSuccessfulDeletion {
            return .init(text: notice.text, tone: .info,
                         dismissIdentifier: "storage.notice.dismiss", dismiss: { store.clearNotice() })
        }
        if let job = store.printJob { return .job(job, store: store) }
        return nil
    }

    @ViewBuilder private func phoneContent(available: Bool) -> some View {
        let retained = store.hasRetainedListing(for: device)
        let items = retained ? store.visibleItems().items : []
        if !available {
            let needsSetup = device.endpoint == nil
            let reason = needsSetup ? "Set up a printer to see its files."
                : (store.unavailableReason(device) ?? "Files aren't available.")
            status(reason, systemImage: "wifi.exclamationmark", identifier: "storage.unavailable")
            if let openConnectionSetup {
                Button(needsSetup ? "Set up printer" : "Connection", action: openConnectionSetup)
                    .buttonStyle(.studioSecondary).accessibilityIdentifier("storage.connectionSetup")
            }
            if !items.isEmpty { fileGrid(items).disabled(true) }
        } else if !items.isEmpty {
            fileGrid(items)
        } else {
            switch store.listState {
            case .loading:
                status("Loading files…", systemImage: nil)
            case .failed(let reason):
                status(reason, systemImage: "exclamationmark.triangle")
                Button("Try again") { store.refresh(device) }
                    .buttonStyle(.studioSecondary).accessibilityIdentifier("storage.retry")
                    .studioDisabledReason(store.busyReason)
            case .loaded where retained && (store.listings[store.currentFolder] != nil ||
                    (store.tab == .timelapse && store.currentFolder == store.tabRoot && store.timelapseFolderMissing)):
                status(store.tab == .timelapse ? "No timelapses yet." : "No model files here.", systemImage: "tray")
            case .idle, .loaded:
                status(store.isBusy ? "Waiting for the current file operation…" : "Refresh to load files.", systemImage: "tray")
            }
        }
    }

    private func regularHeader(available: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("Storage").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Printer storage").font(labelFont).foregroundStyle(StudioColor.textSecondary)
            Spacer()
            if available, let date = store.listedAt {
                Text("Updated " + date.formatted(date: .omitted, time: .shortened))
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
            }
            if available {
                Button(selecting ? "Done" : "Select") {
                    selecting.toggle(); chosen = []
                }
                .buttonStyle(.studioQuiet)
                .accessibilityIdentifier("storage.select")
                Button { store.refresh(device) } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .buttonStyle(.studioSecondary)
                    .help(store.busyReason ?? "Reload file list from printer.")
                    .accessibilityIdentifier("storage.refresh")
                    .studioDisabledReason(store.busyReason)
            }
        }
    }

    private var controls: some View {
        let filterLayout = phoneAccessibilityLayout
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
        return VStack(alignment: .leading, spacing: 10) {
            filterLayout {
                StudioSegmented("Files", selection: Binding(get: { store.tab }, set: { store.switchTab($0, device: device) }),
                                options: StudioStorageStore.Tab.allCases.map { ($0, $0.rawValue) },
                                style: phoneAccessibilityLayout ? .light : .pill, identifierPrefix: "storage.tab",
                                isEnabled: { _ in !store.isListing }, reason: { _ in StudioStorageStore.listingReason })
                .frame(maxWidth: compact ? .infinity : 320, alignment: .leading)
                .accessibilityIdentifier("storage.tab")
                if compact {
                    Menu {
                        Picker("Sort files", selection: $store.sort) {
                            ForEach(StudioStorageStore.Sort.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Sort: \(store.sort.rawValue)").font(.subheadline)
                            Image(systemName: "chevron.down").font(.caption)
                        }
                        .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                        .contentShape(Rectangle())
                    }
                    .tint(StudioColor.textPrimary)
                    .accessibilityLabel("Sort files").accessibilityValue(store.sort.rawValue)
                    .accessibilityIdentifier("storage.sort")
                } else {
                    Spacer()
                    Picker("Sort", selection: $store.sort) {
                        ForEach(StudioStorageStore.Sort.allCases) { Text("Sort by " + $0.rawValue.lowercased()).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .tint(StudioColor.textPrimary)
                    .accessibilityIdentifier("storage.sort")
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain).accessibilityIdentifier("storage.filters")
            // The iPhone's header already says "USB stick": the path shows only inside a folder.
            if !compact || store.currentFolder != store.tabRoot {
            HStack(spacing: 8) {
                if store.currentFolder != store.tabRoot {
                    Button { store.goUp(device: device) } label: { Label("Up", systemImage: "chevron.left") }
                        .buttonStyle(.studioQuiet)
                        .accessibilityIdentifier("storage.path.up")
                        .studioDisabledReason(store.isListing ? StudioStorageStore.listingReason : nil)
                }
                Label(pathTitle, systemImage: "externaldrive")
                    .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
                    .accessibilityIdentifier("storage.path")
            }
            }
        }
    }

    private var selectionBar: some View {
        let files = chosenItems
        let layout = phoneAccessibilityLayout
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x12))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x12))
        return layout {
            Text(files.isEmpty ? "Tap files to select them." : (files.count == 1 ? "1 file selected" : "\(files.count) files selected"))
                .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("storage.selection.count")
            if !phoneAccessibilityLayout { Spacer() }
            Button(role: .destructive) {
                let targets = chosenItems
                guard !targets.isEmpty else { return }
                batchDeletion = BatchDeletion(scope: selectionScope, files: targets)
            } label: {
                Label(files.count > 1 ? "Delete \(files.count) files…" : "Delete…", systemImage: "trash")
            }
            .buttonStyle(.studioSecondary)
            .accessibilityIdentifier("storage.selection.delete")
            .studioDisabledReason(files.isEmpty ? "Select a file first." : (store.deleteIdentityBlock(device) ?? store.busyReason))
        }
        .alert(batchDeletion?.title ?? "", isPresented: Binding(get: { batchDeletion != nil }, set: { if !$0 { batchDeletion = nil } }),
               presenting: batchDeletion) { deletion in
            Button("Delete", role: .destructive) {
                if deletion.scope == selectionScope { store.deleteBatch(deletion.files, device: device) }
                clearSelection()
            }
            .accessibilityIdentifier("storage.selection.confirmDelete")
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text(StudioStorageCommand.deleteConfirmationMessage(printerName: phonePrinterName)) }
    }

    private var pathTitle: String {
        (["Printer storage"] + store.currentFolder.components).joined(separator: " › ")
    }

    @ViewBuilder private var content: some View {
        let visible = store.visibleItems()
        if store.tab == .timelapse, store.timelapseFolderMissing, store.currentFolder == store.timelapseRoot {
            status("Printer storage has no timelapse folder yet.", systemImage: "film")
        } else if visible.items.isEmpty {
            switch store.listState {
            case .loading: status("Loading file list…", systemImage: nil)
            case .failed(let text):
                VStack(alignment: .leading, spacing: 10) {
                    status(text, systemImage: "exclamationmark.triangle")
                    Button("Try again") { store.refresh(device) }
                        .buttonStyle(.studioSecondary)
                        .accessibilityIdentifier("storage.retry")
                        .studioDisabledReason(store.busyReason)
                }
            case .loaded where store.listings[store.currentFolder] != nil:
                status(visible.hidden > 0 ? "No \(store.tab == .models ? "model" : "timelapse") files here" : "No files", systemImage: "tray")
            case .loaded, .idle:
                status(store.isBusy ? "The file list loads when the current transfer finishes. Then tap Refresh." : "Refresh to load the file list.",
                       systemImage: "tray")
            }
        } else {
            if case .failed(let text) = store.listState { status(text, systemImage: "exclamationmark.triangle") }
            if store.listState == .loading { ProgressView().accessibilityIdentifier("storage.loading") }
            fileGrid(visible.items)
        }
        if visible.hidden > 0 {
            Text(visible.hidden == 1 ? "1 other file isn't shown in \(store.tab.rawValue)." : "\(visible.hidden) other files aren't shown in \(store.tab.rawValue).")
                .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("storage.hidden")
        }
        Text("Downloads stay until Polyform Slicer closes. Share to keep a copy.")
            .font(labelFont).foregroundStyle(StudioColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("storage.note")
    }

    private func fileGrid(_ items: [StudioStorageItem]) -> some View {
        LazyVGrid(columns: dynamicTypeSize.isAccessibilitySize || compact
                  ? [GridItem(.flexible(minimum: compact ? 0 : 10))]
                  : [GridItem(.adaptive(minimum: 210, maximum: 320), spacing: 12)], alignment: .leading, spacing: compact ? 8 : 12) {
            ForEach(items) { item in card(item) }
        }
    }

    private func status(_ text: String, systemImage: String?, identifier: String = "storage.status") -> some View {
        HStack(spacing: 10) {
            if let systemImage { Image(systemName: systemImage) } else { ProgressView() }
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(labelFont).foregroundStyle(StudioColor.textSecondary)
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    private func card(_ item: StudioStorageItem) -> some View {
        // A row on the iPhone: a small picture beside the name.
        let thumbnail: CGFloat = compact ? 64 : 132
        let layout = phoneAccessibilityLayout
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : dynamicTypeSize.isAccessibilitySize || compact
            ? AnyLayout(HStackLayout(alignment: compact ? .center : .top, spacing: compact ? 12 : 16))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        return Button {
            if selecting {
                if item.kind != .folder { if chosen.contains(item.id) { chosen.remove(item.id) } else { chosen.insert(item.id) } }
            } else if item.kind == .folder { store.open(item, device: device) } else { printWhenReady = false; selected = item }
        } label: {
            layout {
                StudioStorageThumbnail(image: store.image(item.path), kind: item.kind)
                    .frame(width: dynamicTypeSize.isAccessibilitySize || compact ? thumbnail : nil, height: thumbnail)
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.name).font(.subheadline.weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text([StudioStorageText.date(item.modified), StudioStorageText.size(item.size)].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                    if let info = store.downloads[item.path]?.info, !info.plates.isEmpty {
                        StudioStorageModelSummary(info: info, font: labelFont, wraps: phoneAccessibilityLayout)
                    }
                    if let transfer = store.transfer, transfer.path == item.path {
                        StudioStorageProgress(transfer: transfer)
                    } else if store.deleting == item.path {
                        HStack(spacing: 6) { ProgressView(); Text("Deleting…") }.font(labelFont)
                    }
                }
                .frame(minWidth: phoneAccessibilityLayout ? 0 : nil, maxWidth: .infinity, alignment: .leading)
            }
            .padding(10).frame(minWidth: phoneAccessibilityLayout ? 0 : nil, maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            // Neutral selection (calm spec): a light ring on the chosen files.
            .overlay(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous)
                .strokeBorder(chosen.contains(item.id) ? StudioColor.textPrimary : Color.clear, lineWidth: 2))
            .overlay(alignment: .topTrailing) {
                if selecting, item.kind != .folder {
                    Image(systemName: chosen.contains(item.id) ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(chosen.contains(item.id) ? StudioColor.textPrimary : StudioColor.textTertiary)
                        .padding(StudioSpace.x12)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen.contains(item.id) ? .isSelected : [])
        .contextMenu {
            if item.kind == .folder {
                Button("Open") { store.open(item, device: device) }
            } else {
                if item.kind == .model {
                    if StudioStoragePrintPlan.storageStartHint(model: device.projectPrinterModel) == nil {
                        Button("Print…", systemImage: "printer") { printWhenReady = true; selected = item }
                            .disabled(store.isBusy || (item.size ?? 0) > StudioStorageCommand.downloadLimit)
                    } else {
                        Button("Printing options", systemImage: "info.circle") { printWhenReady = false; selected = item }
                    }
                }
                Button("Details") { printWhenReady = false; selected = item }
                if store.downloads[item.path] == nil {
                    Button("Download") { store.download(item, device: device) }.disabled(store.isBusy)
                }
                Button("Delete…", role: .destructive) { pendingDelete = item }
                    .disabled(store.isBusy).studioDisabledReason(store.deleteIdentityBlock(device))
            }
        }
        .accessibilityIdentifier("storage.item." + item.name)
    }

    private func jobBanner(_ job: StudioStoragePrintJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if job.state == .sending || job.state == .accepted { ProgressView() }
                Text(job.headline).font(.subheadline.weight(.semibold))
            }
            if let detail = job.detail { Text(detail).font(labelFont).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if job.state == .uncertain && !job.acknowledged {
                    Button("I checked the printer") { store.acknowledgePrintJob() }
                        .buttonStyle(.studioSecondary)
                        .accessibilityIdentifier("storage.job.acknowledge")
                }
                if !job.blocks {
                    Button("Dismiss") { store.dismissPrintJob() }
                        .buttonStyle(.studioQuiet)
                        .accessibilityIdentifier("storage.job.dismiss")
                }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("storage.job")
    }
}

private struct StudioStorageThumbnail: View {
    let image: UIImage?
    let kind: StudioStorageItem.Kind
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous).fill(image == nil ? StudioColor.raised : Color(white: 0.46))
            if let image {
                // A neutral well keeps pale and dark transparent thumbnails visible.
                Image(uiImage: image).resizable().scaledToFit().padding(6)
            } else {
                Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(StudioColor.textSecondary)
            }
        }
        .accessibilityHidden(true)
    }
    private var symbol: String {
        switch kind {
        case .folder: return "folder.fill"
        case .model: return "cube"
        case .timelapse: return "film"
        case .other: return "doc"
        }
    }
}

private struct StudioStorageModelSummary: View {
    let info: StudioStorageModelInfo
    let font: Font
    var wraps = false
    var body: some View {
        let layout = wraps ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Label(StudioStorageText.duration(info.totalSeconds), systemImage: "clock")
            Label(StudioStorageText.grams(info.totalGrams), systemImage: "scalemass")
            HStack(spacing: 3) {
                // Project filaments: the app's one chip (radius 7, inner edge).
                ForEach(Array(colors.prefix(8).enumerated()), id: \.offset) { index, color in
                    StudioFilamentChip(number: index + 1, color: StudioStorageText.chipColor(color),
                                       size: StudioSize.swatchSmall, showsNumber: false)
                }
            }
        }
        .font(font).foregroundStyle(StudioColor.textSecondary).lineLimit(wraps ? nil : 1)
    }
    private var colors: [String] {
        var seen = Set<String>()
        return info.plates.flatMap(\.filaments).map(\.color).filter { seen.insert($0.uppercased()).inserted }
    }
}

private struct StudioStorageProgress: View {
    let transfer: StudioStorageStore.Transfer
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let total = transfer.total, total > 0 {
                ProgressView(value: Double(min(transfer.received, total)), total: Double(total))
                Text(verbatim: "Downloading \(Int(Double(transfer.received) * 100 / Double(total)))%…")
            } else {
                ProgressView()
                Text(verbatim: "Downloading \(StudioStorageText.size(transfer.received))…")
            }
        }
        .font(.caption).foregroundStyle(StudioColor.textSecondary)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("storage.progress")
    }
}

/// A fresh confirmation for every delete (spec 09 §6: no trash on the stick).
private struct StudioStorageDeleteAlert: ViewModifier {
    @Binding var item: StudioStorageItem?
    let printerName: String?
    let perform: (StudioStorageItem) -> Void
    func body(content: Content) -> some View {
        content.alert(item.map { StudioStorageCommand.deleteTitle($0.name) } ?? "",
                      isPresented: Binding(get: { item != nil }, set: { if !$0 { item = nil } }), presenting: item) { target in
            Button("Delete", role: .destructive) { perform(target) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(StudioStorageCommand.deleteConfirmationMessage(printerName: printerName))
        }
    }
}

// MARK: - Details

private struct StudioStorageDetailSheet: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var store: StudioStorageStore
    let item: StudioStorageItem
    var printWhenReady = false
    var compact = false
    @Environment(\.dismiss) private var dismiss
    @State private var plateIndex: Int?
    @State private var openedReview = false
    @State private var pendingDelete: StudioStorageItem?
    @State private var review: Review?
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13

    struct Review: Identifiable {
        let plate: StudioStorageModelInfo.Plate
        var id: Int { plate.index }
    }

    private var isPhoneModel: Bool { StudioPhoneLaunch.isPhone && item.kind == .model }
    private var labelFont: Font { .system(size: labelSize) }
    private var download: StudioStorageStore.Download? { store.downloads[item.path] }
    private var stillListed: Bool {
        guard let listing = store.listings[item.path.parent ?? .root] else { return true }
        return listing.contains { $0.path == item.path }
    }

    var body: some View {
        let notice = phoneNotice
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    preview
                    if isPhoneModel { printSection }
                    facts
                    actions
                    if !compact, let job = store.printJob, job.path == item.path {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(job.headline).font(.subheadline.weight(.semibold))
                            if let detail = job.detail { Text(detail).font(labelFont).fixedSize(horizontal: false, vertical: true) }
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("storage.detail.job")
                    }
                    if item.kind == .model && !isPhoneModel { printSection }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("storage.detail.close")
                }
            }
        }
        .frame(idealWidth: 640, idealHeight: 760)
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
        .accessibilityIdentifier("storage.detail")
        .studioNotice(compact ? nil : store.notice?.text, tone: store.notice?.isError == true ? .failure : .success,
                      identifier: "storage.detail.notice", dismiss: { store.clearNotice() })
        .studioNotice(notice?.text, tone: notice?.tone ?? .info, identifier: "phone.storage.notice",
                      dismissIdentifier: notice?.dismissIdentifier, action: notice?.action, detail: notice?.detail, dismiss: notice?.dismiss)
        .modifier(StudioStoragePhoneNoticeBar(enabled: compact))
        .onChange(of: store.remoteDeleteAdmissionSignal) { _, _ in
            if store.deleteIdentityBlock(device) != nil { pendingDelete = nil }
        }
        .onChange(of: device.identityChangeBlock) { _, _ in
            if store.deleteIdentityBlock(device) != nil { pendingDelete = nil }
        }
        .modifier(StudioStorageDeleteAlert(item: $pendingDelete, printerName: compact ? device.endpoint?.displayName : nil) {
            store.delete($0, device: device)
        })
        .sheet(item: $review) { target in
            StudioStoragePrintReview(device: device, store: store, item: item, plate: target.plate) { review = nil }
        }
        .onChange(of: stillListed) { _, listed in if !listed { dismiss() } }
        // A model's details load by themselves when the file is small enough.
        .task {
            guard item.kind == .model, download == nil, store.transfer == nil, !store.isBusy,
                  StudioStoragePrintPlan.storageStartHint(model: device.projectPrinterModel) == nil,
                  let size = item.size, size <= StudioStorageCommand.downloadLimit, store.isAvailable(device) else { return }
            store.download(item, device: device)
        }
        .onChange(of: download?.info?.slicedPlates.count, initial: true) { openReviewIfAsked() }
    }

    private var phoneNotice: StudioStoragePhoneNotice? {
        guard compact else { return nil }
        if let notice = store.notice, notice.isError {
            return .init(text: notice.text, tone: .failure, dismiss: { store.clearNotice() })
        }
        if let job = store.printJob, job.path == item.path { return .job(job, store: store) }
        if let notice = store.notice, !notice.isSuccessfulDeletion {
            return .init(text: notice.text, tone: .info, dismiss: { store.clearNotice() })
        }
        return nil
    }

    /// "Print…": once the plates are read, open the print review for the first sliced plate.
    private func openReviewIfAsked() {
        guard printWhenReady, !openedReview, review == nil, let plate = selectedPlate,
              download?.info?.slicedPlates.contains(where: { $0.index == plate.index }) == true,
              store.plan(item, plate: plate, device: device, choices: [:]).canReview else { return }
        openedReview = true
        review = Review(plate: plate)
    }

    private var selectedPlate: StudioStorageModelInfo.Plate? {
        guard let info = download?.info else { return nil }
        let sliced = info.slicedPlates
        if let plateIndex, let plate = sliced.first(where: { $0.index == plateIndex }) { return plate }
        return sliced.first ?? info.plates.first
    }

    private var timelapseVideoURL: URL? {
        guard item.kind == .timelapse, item.name.lowercased().hasSuffix(".mp4") else { return nil }
        return download?.url
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 8) {
            if compact, let timelapseVideoURL {
                StudioStorageVideo(url: timelapseVideoURL).aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .accessibilityIdentifier("storage.detail.play")
            } else {
                StudioStorageThumbnail(image: store.image(item.path, plate: selectedPlate?.index), kind: item.kind)
                    .frame(height: 180)
                    .accessibilityIdentifier("storage.detail.thumbnail")
            }
            if let info = download?.info, info.slicedPlates.count > 1 {
                StudioSegmented("Plate", selection: Binding(get: { selectedPlate?.index ?? 1 }, set: { plateIndex = $0 }),
                                options: info.slicedPlates.map { ($0.index, "Plate \($0.index)") },
                                identifierPrefix: "storage.detail.plate")
                .accessibilityIdentifier("storage.detail.plate")
            }
            if !compact, let timelapseVideoURL {
                StudioStorageVideo(url: timelapseVideoURL).frame(height: 240)
                    .accessibilityIdentifier("storage.detail.play")
            }
        }
    }

    private var facts: some View {
        let filamentLayout = factLayout(alignment: .top)
        return VStack(alignment: .leading, spacing: dynamicTypeSize.isAccessibilitySize ? 14 : 6) {
            row("Size", StudioStorageText.size(item.size))
            row("Modified", StudioStorageText.date(item.modified))
            row("Location", (["Printer storage"] + item.path.components.dropLast()).joined(separator: " › "))
            if let info = download?.info {
                if let plate = selectedPlate {
                    if let seconds = plate.predictionSeconds { row("Print time", StudioStorageText.duration(seconds)) }
                    if let grams = plate.weightGrams { row("Weight", String(format: "%.2f g", grams)) }
                    if let model = plate.printerModelID, !model.isEmpty { row("Sliced for", StudioStorageCommand.h2cModels.contains(model) ? "Bambu Lab H2C (\(model))" : model) }
                    if !plate.nozzleDiameters.isEmpty {
                        row("Nozzles", plate.nozzleDiameters.count == 2
                            ? "Left \(StudioStoragePrintPlan.millimetres(plate.nozzleDiameters[0])) mm · Right \(StudioStoragePrintPlan.millimetres(plate.nozzleDiameters[1])) mm"
                            : "\(StudioStoragePrintPlan.millimetres(plate.nozzleDiameters[0])) mm")
                    }
                    if !plate.filaments.isEmpty {
                        filamentLayout {
                            Text("Filaments").foregroundStyle(StudioColor.textSecondary)
                                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 110, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(plate.filaments, id: \.id) { filament in
                                    HStack(spacing: 6) {
                                        StudioFilamentChip(number: filament.id, color: StudioStorageText.chipColor(filament.color),
                                                           size: StudioSize.swatchMedium)
                                        Text(filament.material.isEmpty ? "Filament \(filament.id)" : filament.material)
                                        if let grams = filament.usedGrams { Text(String(format: "%.2f g", grams)).foregroundStyle(StudioColor.textSecondary) }
                                    }
                                }
                            }
                        }
                    }
                    if !plate.objects.isEmpty { row("Objects", plate.objects.prefix(6).joined(separator: ", ") + (plate.objects.count > 6 ? "…" : "")) }
                }
                if info.plates.count > 1 {
                    row("All plates", StudioStorageText.duration(info.totalSeconds) + " · " + StudioStorageText.grams(info.totalGrams))
                }
            } else if let problem = download?.problem {
                Text(problem).foregroundStyle(StudioColor.textSecondary)
            }
        }
        .font(labelFont)
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("storage.detail.info")
    }

    private func factLayout(alignment: VerticalAlignment) -> AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: alignment))
    }

    private func row(_ label: String, _ value: String) -> some View {
        let layout = factLayout(alignment: .firstTextBaseline)
        return layout {
            Text(label).foregroundStyle(StudioColor.textSecondary)
                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 110, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("storage.detail.fact." + label + ".label")
            Text(value.isEmpty ? "Not reported" : value).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("storage.detail.fact." + label + ".value")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("storage.detail.fact." + label)
    }

    private var downloadButton: some View {
        let title = store.hasRetainedRemoteDownload(item.path) ? "Resume download"
            : isPhoneModel ? "Read print details" : item.kind == .model ? "Download and show details" : "Download"
        return Button { store.download(item, device: device) } label: {
            Label(title, systemImage: "arrow.down.circle")
        }
        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: isPhoneModel))
        .accessibilityIdentifier("storage.detail.download")
        .studioDisabledReason(!store.isAvailable(device) ? Self.connectText
            : (item.size ?? 0) > StudioStorageCommand.downloadLimit ? StudioStorageText.tooLargeText : store.busyReason)
    }

    private var deleteButton: some View {
        Button(role: .destructive) { pendingDelete = item } label: { Label("Delete…", systemImage: "trash") }
            .buttonStyle(.studioSecondary)
            .accessibilityIdentifier("storage.detail.delete")
            .studioDisabledReason(!store.isAvailable(device) ? Self.connectText : (store.deleteIdentityBlock(device) ?? store.busyReason))
    }

    @ViewBuilder private func downloadProgress(_ transfer: StudioStorageStore.Transfer) -> some View {
        StudioStorageProgress(transfer: transfer)
        Button("Stop download") { store.cancelDownload() }
            .buttonStyle(.studioSecondary)
            .accessibilityIdentifier("storage.detail.cancel")
    }

    private var actions: some View {
        let layout = compact && dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        return VStack(alignment: .leading, spacing: 10) {
            if isPhoneModel && download == nil {
                if store.transfer?.path != item.path { deleteButton }
            } else if let transfer = store.transfer, transfer.path == item.path {
                downloadProgress(transfer)
            } else {
                layout {
                    if let download {
                        ShareLink(item: download.url) { Label("Share", systemImage: "square.and.arrow.up") }
                            .buttonStyle(StudioCapsuleButtonStyle(kind: item.kind == .model ? .secondary : .primary))
                            .accessibilityIdentifier("storage.detail.share")
                    } else {
                        downloadButton
                    }
                    deleteButton
                }
                if (item.size ?? 0) > StudioStorageCommand.downloadLimit {
                    Text(StudioStorageText.tooLargeText).font(labelFont).foregroundStyle(StudioColor.textSecondary)
                }
            }
        }
    }

    private static let connectText = "Connect to the printer first."

    @ViewBuilder private var printSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !isPhoneModel { Text("Print from storage").font(.subheadline.weight(.semibold)) }
            if let hint = StudioStoragePrintPlan.storageStartHint(model: device.projectPrinterModel) {
                note(hint).accessibilityIdentifier("storage.detail.startHint")
                if isPhoneModel, download == nil {
                    if let transfer = store.transfer, transfer.path == item.path { downloadProgress(transfer) }
                    else { downloadButton }
                }
            } else if let info = download?.info {
                if info.slicedPlates.isEmpty {
                    note(StudioStoragePrintPlan.noGcodeText)
                } else if let plate = selectedPlate {
                    let plan = store.plan(item, plate: plate, device: device, choices: [:])
                    Button { review = Review(plate: plate) } label: {
                        Label(isPhoneModel ? "Review print" : "Print plate \(plate.index)…", systemImage: "printer")
                    }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: isPhoneModel))
                        .accessibilityIdentifier("storage.detail.print")
                        .studioDisabledReason(plan.canReview ? nil : "Resolve the issues listed below first.")
                    if !plan.canPrint {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(plan.problems, id: \.self) { Text("• " + $0).fixedSize(horizontal: false, vertical: true) }
                        }
                        .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("storage.detail.printUnavailable")
                    }
                }
            } else if download?.problem != nil {
                note("Print from storage isn't available for this file: it couldn't be read.")
            } else if isPhoneModel {
                if let transfer = store.transfer, transfer.path == item.path {
                    downloadProgress(transfer)
                } else {
                    downloadButton
                    if (item.size ?? 0) > StudioStorageCommand.downloadLimit { note(StudioStorageText.tooLargeText) }
                }
            } else {
                note("Download the file to see its plates and whether it can be started from printer storage.")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(labelFont).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("storage.detail.printUnavailable")
    }
}

private struct StudioStorageVideo: View {
    let url: URL
    @State private var player: AVPlayer?
    var body: some View {
        VideoPlayer(player: player)
            .clipShape(RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
            .onAppear { if player == nil { player = AVPlayer(url: url) } }
            .onDisappear { player?.pause() }
    }
}

/// The explicit confirmation before a print from storage: plate, printer,
/// nozzles, filaments → slots and options. One tap sends one command.
private struct StudioStoragePrintReview: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var store: StudioStorageStore
    let item: StudioStorageItem
    let plate: StudioStorageModelInfo.Plate
    let close: () -> Void
    @State private var choices: [Int: String] = [:]
    @State private var hotends: StudioStorageHotendSelection?
    @State private var hotendRequest: UUID?
    @State private var hotendError: String?
    @State private var hotendTask: Task<Void, Never>?
    @State private var sending = false
    @State private var task: Task<Void, Never>?
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13
    private var labelFont: Font { .system(size: labelSize) }

    var body: some View {
        let plan = store.plan(item, plate: plate, device: device, choices: choices, hotends: hotends)
        let checking = store.verifying.flatMap { $0.path == item.path ? $0 : nil }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 14) {
                        StudioStorageThumbnail(image: store.image(item.path, plate: plate.index), kind: .model)
                            .frame(width: 150, height: 150)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.name).font(.headline).lineLimit(2)
                            Text("Plate \(plate.index)" + (plate.predictionSeconds.map { " · " + StudioStorageText.duration($0) } ?? "") +
                                 (plate.weightGrams.map { " · " + String(format: "%.2f g", $0) } ?? ""))
                            Text("Printer: " + (device.snapshot?.printerName ?? device.endpoint?.displayName ?? "H2C"))
                            if plan.twoNozzles {
                                Text("Nozzles: left \(StudioStoragePrintPlan.millimetres(plate.nozzleDiameters[0])) mm, right \(StudioStoragePrintPlan.millimetres(plate.nozzleDiameters[1])) mm")
                            }
                        }
                        .font(labelFont).fixedSize(horizontal: false, vertical: true)
                    }
                    filamentMapping(plan)
                    Text("Bed leveling: Auto · Flow dynamics calibration: Auto" + (plan.twoNozzles ? " · Nozzle offset calibration: Auto" : "") + " · Timelapse: Off")
                        .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    Label("The printer will heat and move as soon as it accepts the job. Check that the build plate is clear and the plate type matches the file.",
                          systemImage: "exclamationmark.triangle")
                        .font(labelFont).fixedSize(horizontal: false, vertical: true)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioColor.warning.opacity(0.09), in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                    if !plan.canPrint {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(plan.problems, id: \.self) { Text("• " + $0).fixedSize(horizontal: false, vertical: true) }
                        }
                        .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("storage.print.problems")
                    }
                    if let checking {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(verbatim: "Checking that the file on printer storage is the one reviewed here…" +
                                 (checking.total.map { $0 > 0 ? " \(Int(Double(checking.received) * 100 / Double($0)))%" : "" } ?? ""))
                        }
                        .font(labelFont)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("storage.print.verifying")
                    }

                }
                .padding(20)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack {
                    Button("Cancel") {
                        // Before the command is sent this stops it; afterwards it only closes.
                        task?.cancel()
                        close()
                    }
                        .buttonStyle(.studioSecondary)
                        .accessibilityIdentifier("storage.print.cancel")
                    Spacer()
                    Button {
                        sending = true
                        task = Task {
                            await store.startPrint(item, plateIndex: plate.index, choices: choices, device: device, hotends: hotends)
                            sending = false
                            close()
                        }
                    } label: {
                        if sending { ProgressView() } else { Text("Print plate \(plate.index)") }
                    }
                    .buttonStyle(.studioPrimary)
                    .accessibilityIdentifier("storage.print.confirm")
                    .studioDisabledReason(sending ? Self.sendingText : plan.canPrint ? nil : "Resolve the issues listed above first.")
                }
                .padding(20)
                .background(StudioColor.surface)
            }
            .navigationTitle("Print from storage")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: choices) { _, _ in
            hotendRequest = nil; hotendTask?.cancel(); hotendTask = nil; hotends = nil; hotendError = nil
        }
        .onDisappear { hotendRequest = nil; hotendTask?.cancel() }
        .interactiveDismissDisabled(sending)
        .accessibilityIdentifier("storage.print.review")
    }

    private func filamentMapping(_ plan: StudioStoragePrintPlan) -> some View {
        let assigned = hotends.flatMap { selection in
            plan.needsNozzleMapping && selection.valid(for: store.hotendReview(item, plate: plate, device: device, filaments: plan.filaments))
                ? selection : nil
        }
        return VStack(alignment: .leading, spacing: 10) {
            Text("Filament mapping").font(.subheadline.weight(.semibold))
            ForEach(plan.filaments) { filament in
                filamentRow(filament, options: plan.candidates[filament.index] ?? [],
                            twoNozzles: plan.twoNozzles, selection: assigned)
            }
            if plan.needsNozzleMapping { hotendSection(plan, selection: assigned) }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
    }

    @ViewBuilder private func hotendSection(_ plan: StudioStoragePrintPlan, selection: StudioStorageHotendSelection?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let selection {
                if plate.dynamicNozzleMap {
                    Text("Automatic hotend switching uses the printer's assignment. Individual choices are locked.")
                        .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    ForEach(plate.routing?.nozzles ?? [], id: \.group) { nozzle in
                        if selection.mapping.indices.contains(nozzle.group) {
                            Text("Group \(nozzle.group): " + StudioPrintHotendChoice.name(displayPosition(selection.mapping[nozzle.group], selection)))
                                .font(labelFont)
                        }
                    }
                } else {
                    if selection.mapping != selection.recommended {
                        Button("Use printer recommendation") { hotends?.mapping = selection.recommended }
                            .accessibilityIdentifier("storage.print.hotends.reset")
                        Text("Changing hotends can use extra flushing material. This stored file doesn't provide a qualified flushing estimate.")
                            .font(labelFont).foregroundStyle(StudioColor.textSecondary)
                    }
                }
            }
            if let hotendError { Text(hotendError).font(labelFont).foregroundStyle(StudioColor.textSecondary) }
            Button {
                let token = UUID(); hotendRequest = token; hotends = nil; hotendError = nil
                hotendTask?.cancel()
                hotendTask = Task {
                    do {
                        let result = try await store.requestHotends(item, plate: plate, device: device, choices: choices)
                        guard hotendRequest == token, !Task.isCancelled else { return }
                        hotends = result; hotendRequest = nil
                    } catch {
                        guard hotendRequest == token, !Task.isCancelled else { return }
                        hotendError = (error as? LocalizedError)?.errorDescription ?? "The printer didn't answer. Ask again."
                        hotendRequest = nil
                    }
                }
            } label: {
                if hotendRequest != nil { ProgressView() } else { Text(hotends == nil ? "Ask printer for hotends" : "Refresh assignment") }
            }
            .buttonStyle(.studioSecondary)
            .accessibilityIdentifier("storage.print.hotends.query")
            .studioDisabledReason(hotendQueryReason(plan))
        }
    }
    private static let sendingText = "Wait for the print to finish sending."
    /// Why "Ask printer for hotends" can't be tapped now (nil when it can).
    private func hotendQueryReason(_ plan: StudioStoragePrintPlan) -> String? {
        if sending { return Self.sendingText }
        if hotendRequest != nil { return "Wait for the printer to answer." }
        if plate.routing == nil || !plan.problems.allSatisfy({ $0 == StudioStoragePrintPlan.hotendText }) {
            return "Resolve the issues listed below first."
        }
        return nil
    }
    private func displayPosition(_ position: Int, _ selection: StudioStorageHotendSelection) -> Int {
        position == selection.review.replacementTarget ? 0 : position
    }
    private func hotendPicker(_ filament: StudioBridgePrintFilament, selection: StudioStorageHotendSelection) -> some View {
        let originalPosition = displayPosition(selection.recommended[filament.index], selection)
        let original = selection.review.inventory.nozzles.first { $0.id == originalPosition }
        let options = selection.review.inventory.nozzles.filter {
            StudioPrintHotendChoice.refusal(candidate: $0, selected: original, dynamic: false) == nil
        }
        let selectedPosition = displayPosition(selection.mapping[filament.index], selection)
        let selected = selection.review.inventory.nozzles.first { $0.id == selectedPosition }
        var actions: [String: () -> Void] = [:]
        let entries = options.compactMap { nozzle -> StudioNativeMenuButton.Item? in
            guard let id = nozzle.id else { return nil }
            let position = StudioPrintHotendChoice.wirePosition(id, replacementTarget: selection.review.replacementTarget)
            let key = "stored-hotend-\(filament.index)-\(position)"
            actions[key] = {
                guard var next = hotends else { return }
                next.mapping[filament.index] = position
                guard next.valid(for: store.hotendReview(item, plate: plate, device: device, filaments: selection.review.filaments)) else { return }
                hotends = next
            }
            return .init(id: key, title: StudioPrintHotendChoice.name(id), selected: position == selection.mapping[filament.index])
        }
        return choiceButton(title: "Filament \(filament.index + 1) hotend",
            value: StudioPrintHotendChoice.name(selectedPosition),
            detail: selected.map(StudioPrintHotendChoice.detail), entries: entries, actions: actions,
            identifier: "storage.print.hotend.\(filament.index)")
    }

    private func choiceButton(title: String, value: String, detail: String? = nil,
                              entries: [StudioNativeMenuButton.Item], actions: [String: () -> Void], identifier: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(labelFont).foregroundStyle(StudioColor.textSecondary)
                Text(value).font(.body)
                if let detail { Text(detail).font(labelFont).foregroundStyle(StudioColor.textSecondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.up.chevron.down").font(.caption)
        }
        .padding(10).frame(minHeight: StudioSize.minimumTarget)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field))
        .allowsHitTesting(false).accessibilityHidden(true)
        .overlay {
            StudioNativeMenuButton(sections: [entries], actions: actions, accessibilityLabel: title,
                accessibilityValue: value + (detail.map { " · " + $0 } ?? ""), identifier: identifier)
        }
    }

    private func filamentRow(_ filament: StudioBridgePrintFilament, options: [StudioBridgePrintSlot], twoNozzles: Bool, selection: StudioStorageHotendSelection?) -> some View {
        let stackChoices = dynamicTypeSize.isAccessibilitySize || (StudioPhoneLaunch.isPhone && horizontalSizeClass == .compact && selection != nil)
        let layout = stackChoices
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            HStack(alignment: .top, spacing: 8) {
                StudioFilamentChip(number: filament.index + 1, color: StudioStorageText.chipColor(filament.color),
                                   size: StudioSize.swatchMedium)
                VStack(alignment: .leading, spacing: 3) {
                    Text(filament.material.isEmpty ? "Filament \(filament.index + 1)" : filament.material)
                    if twoNozzles { Text(filament.extruder == 1 ? "Left nozzle" : "Right nozzle").foregroundStyle(StudioColor.textSecondary) }
                    if let slot = filament.slot, !StudioProjectSpoolMatcher.coloursMatch(filament.color, slot.color) {
                        Text("Closest loaded color. Review before printing.").foregroundStyle(StudioColor.warning)
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            if options.count > 1 {
                slotPicker(filament, options: options)
            } else if let slot = filament.slot {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: dynamicTypeSize.isAccessibilitySize ? "arrow.turn.down.right" : "arrow.right")
                        .foregroundStyle(StudioColor.textSecondary)
                    Circle().fill(StudioStorageText.color(slot.color)).frame(width: 14, height: 14)
                        .overlay(Circle().strokeBorder(StudioColor.swatchEdge, lineWidth: 0.5))
                    Text(slot.label + " · " + slot.material).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("No matching slot").foregroundStyle(StudioColor.dangerText)
            }
            if !plate.dynamicNozzleMap, let selection, selection.recommended.indices.contains(filament.index) {
                hotendPicker(filament, selection: selection)
            }
        }
        .font(labelFont)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("storage.print.filament.\(filament.index + 1)")
    }
    private func slotPicker(_ filament: StudioBridgePrintFilament, options: [StudioBridgePrintSlot]) -> some View {
        var actions: [String: () -> Void] = [:]
        let entries = options.map { slot in
            let key = "stored-slot-\(filament.index)-\(slot.id)"
            actions[key] = { choices[filament.index] = slot.id }
            return StudioNativeMenuButton.Item(id: key, title: slot.label + " · " + slot.material, selected: slot.id == filament.slot?.id)
        }
        return choiceButton(title: "AMS slot", value: filament.slot.map { $0.label + " · " + $0.material } ?? "Choose slot",
            entries: entries, actions: actions, identifier: "storage.print.slot.\(filament.index)")
    }

}

// MARK: - Test printer (simulator only)

#if targetEnvironment(simulator)
extension StudioFilamentUIFixture {
    /// Test-printer behaviour for this feature's command: Bambu's project_file
    /// for a file on the in-memory USB stick, answered success, then the
    /// report moves to PREPARE and RUNNING with that file. false = not handled.
    static let storageFixture: FeatureHandler = { fixture, envelope, name, command, reply in
        // Read-only synthetic V0 recommendation for stored-file review UI.
        // No report/print state changes, no forwarding to a real transport.
        if envelope == "print", name == "get_auto_nozzle_mapping" {
            guard command["version"] == nil, let rows = command["fila_info"] as? [[String: Any]],
                  !rows.isEmpty, rows.count <= 32 else { reply["result"] = "fail"; return true }
            var mapping = Array(repeating: -1, count: 32)
            var seen = Set<Int>()
            for row in rows {
                guard let id = row["id"] as? Int, (1...32).contains(id), seen.insert(id).inserted,
                      let side = row["direction"] as? Int, [1, 2].contains(side),
                      row["nozzle_d"] as? String == "0.40", let flow = row["nozzle_v"] as? String else {
                    reply["result"] = "fail"; return true
                }
                if side == 1 && flow == "Standard" { mapping[id - 1] = 1 }
                else if side == 2 && flow == "Standard" { mapping[id - 1] = 0 }
                else if side == 2 && flow == "High Flow" { mapping[id - 1] = 16 }
                else { reply["result"] = "fail"; return true }
            }
            reply["version"] = 0; reply["mapping"] = mapping
            return true
        }
        guard envelope == "print", name == "project_file", let file = command["file"] as? String,
              command["url"] as? String == "ftp:///" + file,
              let path = try? PrinterStoragePath(relativePath: file),
              StudioStorageMemoryBrowser.shared.contains(path) else { return false }
        fixture.report["gcode_state"] = "PREPARE"
        fixture.report["gcode_file"] = file
        fixture.report["subtask_name"] = command["subtask_name"] as? String ?? ""
        fixture.report["mc_percent"] = 0
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard fixture.report["gcode_file"] as? String == file else { return }
            fixture.report["gcode_state"] = "RUNNING"
            fixture.report["mc_percent"] = 1
            fixture.publish()
        }
        return true
    }
}

/// An in-memory USB stick for simulator UI tests ("filament" fixture): two
/// sliced 3MF projects (one in a folder), an unsliced project, a note and
/// two timelapse videos. Synthetic bytes; no network, no printer.
final class StudioStorageMemoryBrowser: StudioStorageBrowsing, @unchecked Sendable {
    static let shared = StudioStorageMemoryBrowser(requiresConnection: true)

    private struct File { let data: Data; let modified: Date }
    private let lock = NSLock()
    private let requiresConnection: Bool
    private var files: [PrinterStoragePath: File] = [:]
    private var folders: [PrinterStoragePath: Date] = [:]

    init(requiresConnection: Bool) {
        self.requiresConnection = requiresConnection
        seed()
    }

    @MainActor func isCurrent(for device: StudioDeviceStore) -> Bool {
        !requiresConnection || (device.canSendLocalPrinterCommands && !device.connectionUsesRemoteAccess)
    }

    func contains(_ path: PrinterStoragePath) -> Bool { lock.withLock { files[path] != nil } }

    /// Tests: the stick's file is replaced (as Bambu Studio's send does).
    func replace(_ path: PrinterStoragePath, data: Data, modified: Date) {
        lock.withLock { files[path] = File(data: data, modified: modified) }
    }

    func list(_ directory: PrinterStoragePath) async throws -> [StudioStorageItem] {
        try await Task.sleep(for: .milliseconds(150))
        return try lock.withLock { () throws -> [StudioStorageItem] in
            guard directory.isRoot || folders[directory] != nil else { throw StudioStorageError.notFound }
            let subfolders = folders.filter { $0.key.parent == directory }.map {
                StudioStorageItem(path: $0.key, kind: .folder, size: nil, modified: $0.value)
            }
            let contents = files.filter { $0.key.parent == directory }.map {
                StudioStorageItem(path: $0.key, kind: StudioStorageItem.kind(name: $0.key.name ?? "", entry: .file),
                                  size: Int64($0.value.data.count), modified: $0.value.modified)
            }
            return subfolders + contents
        }
    }

    func download(_ file: PrinterStoragePath, to destination: URL, maximumBytes: Int64,
                  progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> Int64 {
        let data = lock.withLock { files[file]?.data }
        guard let data else { throw StudioStorageError.notFound }
        let total = Int64(data.count)
        progress(0, total)
        try await Task.sleep(for: .milliseconds(300))
        progress(total / 2, total)
        try await Task.sleep(for: .milliseconds(300))
        do { try data.write(to: destination, options: .withoutOverwriting) } catch { throw StudioStorageError.exists }
        progress(total, total)
        return total
    }

    func delete(_ confirmation: PrinterStorageDeleteConfirmation) async throws {
        try await Task.sleep(for: .milliseconds(200))
        let removed = lock.withLock { files.removeValue(forKey: confirmation.path) != nil }
        guard removed else { throw StudioStorageError.notFound }
    }

    func invalidate() {}

    private func seed() {
        func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            return calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute)) ?? Date(timeIntervalSince1970: 0)
        }
        func path(_ text: String) -> PrinterStoragePath { (try? PrinterStoragePath(relativePath: text)) ?? .root }
        folders[path("cache")] = at(15, 8, 0)
        folders[path("timelapse")] = at(17, 14, 3)
        files[path("Benchy.gcode.3mf")] = File(data: Self.project(plates: [
            .init(index: 1, seconds: 3725, grams: 12.34, maps: [1, 2], filaments: [(1, "GFG02", "PETG", "#2850E0", 12.34)],
                  objects: ["3DBenchy"], color: (0.16, 0.31, 0.88)),
            .init(index: 2, seconds: 1820, grams: 6.1, maps: [1, 2], filaments: [(2, "GFA00", "PLA", "#FFFFFF", 6.1)],
                  objects: ["3DBenchy (copy)"], color: (0.92, 0.92, 0.92)),
        ]), modified: at(18, 9, 30))
        files[path("Calibration cube.3mf")] = File(data: Self.project(plates: [], cover: (0.95, 0.55, 0.21)), modified: at(16, 11, 5))
        files[path("cache/Bracket.gcode.3mf")] = File(data: Self.project(plates: [
            .init(index: 1, seconds: 5400, grams: 30.5, maps: [1], filaments: [(1, "GFG02", "PETG", "#2850E0", 30.5)],
                  objects: ["Bracket"], color: (0.2, 0.6, 0.35)),
        ]), modified: at(15, 8, 0))
        files[path("notes.txt")] = File(data: Data("Synthetic note.\n".utf8), modified: at(14, 10, 0))
        files[path("timelapse/video_2026-10-17_14-03-22.mp4")] = File(data: Data(count: 48_000), modified: at(17, 14, 3))
        files[path("timelapse/video_2026-10-16_09-12-05.mp4")] = File(data: Data(count: 32_000), modified: at(16, 9, 12))
    }

    struct SamplePlate {
        let index: Int
        let seconds: Int
        let grams: Double
        let maps: [Int]
        let filaments: [(id: Int, filamentID: String, material: String, color: String, grams: Double)]
        let objects: [String]
        let color: (Double, Double, Double)
    }

    /// A Bambu-shaped 3MF: slice_info.config (deflated), plate thumbnails and
    /// synthetic routing G-code (never executed), for offline UI/model fixtures.
    static func project(plates: [SamplePlate], cover: (Double, Double, Double)? = nil) -> Data {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<config>\n  <header>\n    <header_item key=\"X-BBL-Client-Type\" value=\"slicer\"/>\n  </header>\n"
        var files: [(name: String, data: Data, deflate: Bool)] = []
        var sequences: [String: Any] = [:]
        for plate in plates {
            xml += "  <plate>\n    <metadata key=\"index\" value=\"\(plate.index)\"/>\n"
            xml += "    <metadata key=\"printer_model_id\" value=\"O1C2\"/>\n    <metadata key=\"nozzle_diameters\" value=\"0.4,0.4\"/>\n"
            xml += "    <metadata key=\"prediction\" value=\"\(plate.seconds)\"/>\n    <metadata key=\"weight\" value=\"\(String(format: "%.2f", plate.grams))\"/>\n"
            xml += "    <metadata key=\"enable_filament_dynamic_map\" value=\"false\"/>\n"
            xml += "    <metadata key=\"filament_maps\" value=\"\(plate.maps.map(String.init).joined(separator: " "))\"/>\n"
            for object in plate.objects { xml += "    <object identify_id=\"1\" name=\"\(object)\" skipped=\"false\" />\n" }
            for filament in plate.filaments {
                xml += "    <filament id=\"\(filament.id)\" tray_info_idx=\"\(filament.filamentID)\" type=\"\(filament.material)\" color=\"\(filament.color)\" used_m=\"3.21\" used_g=\"\(String(format: "%.2f", filament.grams))\" group_id=\"\(filament.id - 1)\" nozzle_diameter=\"0.40\" volume_type=\"Standard\"/>\n"
            }
            for filament in plate.filaments {
                let side = plate.maps[filament.id - 1]
                xml += "    <nozzle id=\"\(filament.id - 1)\" extruder_id=\"\(side)\" nozzle_diameter=\"0.4\" volume_type=\"Standard\"/>\n"
            }
            xml += "  </plate>\n"
            files.append(("Metadata/plate_\(plate.index).png", thumbnail(plate.color), false))
            let ids = plate.filaments.map(\.id)
            sequences["plate_\(plate.index)"] = ["sequence": ids, "nozzle_sequence": ids.map { $0 - 1 }, "optimal_assignment": []]
            let types = plate.maps.indices.map { index in plate.filaments.first { $0.id == index + 1 }?.material ?? "PLA" }.joined(separator: ";")
            let profileIDs = plate.maps.indices.map { index in plate.filaments.first { $0.id == index + 1 }?.filamentID ?? "GFA00" }.joined(separator: ";")
            let colors = plate.maps.indices.map { index in plate.filaments.first { $0.id == index + 1 }?.color ?? "#FFFFFF" }.joined(separator: ";")
            let gcode = "; Synthetic offline fixture; never executed\n; CONFIG_BLOCK_START\n; filament_map_mode = Manual\n" +
                "; filament_type = " + types + "\n; filament_ids = " + profileIDs + "\n; filament_colour = " + colors + "\n" +
                "; filament_map = " + plate.maps.map(String.init).joined(separator: ",") + "\n; nozzle_diameter = 0.4,0.4\n" +
                "; filament_nozzle_map = " + plate.maps.indices.map(String.init).joined(separator: ",") + "\n" +
                "; filament_volume_map = " + plate.maps.map { _ in "0" }.joined(separator: ",") + "\n; CONFIG_BLOCK_END\n" +
                ids.map { "T\($0 - 1) H\($0 - 1)\nG1 X1 Y1 E1\n" }.joined()
            files.append(("Metadata/plate_\(plate.index).gcode", Data(gcode.utf8), true))
        }
        xml += "</config>\n"
        files.append(("Metadata/filament_sequence.json", try! JSONSerialization.data(withJSONObject: sequences), true))
        if let cover { files.append(("Metadata/plate_1.png", thumbnail(cover), false)) }
        files.insert(("Metadata/slice_info.config", Data(xml.utf8), true), at: 0)
        files.insert(("[Content_Types].xml", Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><Types/>".utf8), false), at: 0)
        return StudioStorageZip.archive(files)
    }

    /// A small boat silhouette (Core Graphics + ImageIO, any thread).
    static func thumbnail(_ rgb: (Double, Double, Double)) -> Data {
        let size = 160
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Data() }
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.setFillColor(CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1))
        let hull = CGMutablePath()
        hull.move(to: CGPoint(x: 20, y: 70)); hull.addLine(to: CGPoint(x: 140, y: 70))
        hull.addLine(to: CGPoint(x: 120, y: 36)); hull.addLine(to: CGPoint(x: 36, y: 36)); hull.closeSubpath()
        context.addPath(hull); context.fillPath()
        context.fill(CGRect(x: 56, y: 70, width: 50, height: 34))
        context.fill(CGRect(x: 92, y: 104, width: 12, height: 22))
        guard let image = context.makeImage() else { return Data() }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return Data() }
        return output as Data
    }
}
#endif
