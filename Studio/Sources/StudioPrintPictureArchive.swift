import Foundation

/// The plate picture of a sliced print file, read from the file's first bytes.
///
/// Bambu's exporter writes `[Content_Types].xml` and then every plate's
/// pictures before the model and the G-code. Each picture is stored
/// uncompressed, and its sizes travel in a data descriptor after the data
/// (checked on this app's own print packages and on Bambu Studio's). A bounded
/// prefix therefore holds the picture, and the directory at the far end of a
/// file that may be hundreds of megabytes is never needed.
///
/// Nothing here trusts a size it cannot check. The PNG is walked chunk by
/// chunk with every chunk checksum verified, and the archive's own checksum is
/// compared whenever the prefix reaches it. Foundation only, so the same code
/// can be run against real files on a Mac.
enum StudioPrintPictureArchive {
    /// How much of the file is read from the printer.
    static let prefixBytes = 2 << 20
    static let maximumPictureBytes = 1 << 20
    static let maximumDimension = 4096

    /// PNG bytes of `Metadata/plate_<plate>.png`. With `plate` nil, the only
    /// plate picture in the prefix; nil when it has none or several.
    static func platePicture(in prefix: Data, plate: Int?) -> Data? {
        let pictures = platePictures(in: prefix)
        if let plate { return pictures[plate] }
        return pictures.count == 1 ? pictures.first?.value : nil
    }

    /// Every verified plate picture in the prefix, by plate number (1...36).
    static func platePictures(in prefix: Data) -> [Int: Data] {
        let b = [UInt8](prefix)
        var found: [Int: Data] = [:]
        var i = 0
        while i + 30 <= b.count {
            guard b[i] == 0x50, b[i + 1] == 0x4b, b[i + 2] == 3, b[i + 3] == 4 else { i += 1; continue }
            let flags = u16(b, i + 6), method = u16(b, i + 8)
            let headerCRC = u32(b, i + 14), packed = Int(u32(b, i + 18)), size = Int(u32(b, i + 22))
            let nameLength = Int(u16(b, i + 26)), extraLength = Int(u16(b, i + 28))
            let start = i + 30 + nameLength + extraLength
            guard nameLength <= 64, start <= b.count, flags & 1 == 0,
                  let name = String(bytes: b[(i + 30)..<(i + 30 + nameLength)], encoding: .utf8),
                  let number = plateNumber(name) else { i += 4; continue }
            guard let entry = picture(b, start: start, method: method, flags: flags, headerCRC: headerCRC,
                                      packed: packed, size: size) else { i += 4; continue }
            // The first verified picture of a plate stands; an archive has one.
            if found[number] == nil { found[number] = entry.data }
            i = entry.end
        }
        return found
    }

    /// `Metadata/plate_7.png` → 7. Not the small, top, pick or unlit variants.
    static func plateNumber(_ name: String) -> Int? {
        let prefix = "Metadata/plate_", suffix = ".png"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
        let digits = name.dropFirst(prefix.count).dropLast(suffix.count)
        guard (1...2).contains(digits.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(digits), (1...36).contains(number), String(number) == digits else { return nil }
        return number
    }

    private static func picture(_ b: [UInt8], start: Int, method: UInt16, flags: UInt16, headerCRC: UInt32,
                                packed: Int, size: Int) -> (data: Data, end: Int)? {
        let streamed = flags & 8 != 0 && packed == 0 && size == 0
        switch method {
        case 0:
            // A PNG ends at its IEND chunk, so its length needs no directory.
            guard let length = pngLength(b, at: start) else { return nil }
            let data = Data(b[start..<(start + length)])
            if streamed {
                guard descriptorAgrees(b, at: start + length, data: data, packed: length) else { return nil }
            } else {
                guard packed == length, size == length, crc32(data) == headerCRC else { return nil }
            }
            return (data, start + length)
        case 8:
            // Deflated pictures are read only when the header states their sizes.
            guard !streamed, packed > 0, (1...maximumPictureBytes).contains(size), packed <= b.count - start,
                  let data = try? StudioStorageZip.inflate(Array(b[start..<(start + packed)]), expected: size),
                  crc32(data) == headerCRC, pngLength([UInt8](data), at: 0) == data.count else { return nil }
            return (data, start + packed)
        default:
            return nil
        }
    }

    /// The data descriptor after a streamed entry, in either of its two forms.
    /// A prefix that ends before the descriptor leaves the PNG's own chunk
    /// checksums as the proof.
    private static func descriptorAgrees(_ b: [UInt8], at end: Int, data: Data, packed: Int) -> Bool {
        let signed = end + 4 <= b.count && u32(b, end) == 0x0807_4b50
        let fields = signed ? end + 4 : end
        guard fields + 12 <= b.count else { return true }
        return u32(b, fields) == crc32(data) && Int(u32(b, fields + 4)) == packed && Int(u32(b, fields + 8)) == packed
    }

    /// The byte length of a well-formed PNG starting at `start`, or nil.
    static func pngLength(_ b: [UInt8], at start: Int) -> Int? {
        let magic: [UInt8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
        guard start >= 0, start + 8 <= b.count, Array(b[start..<(start + 8)]) == magic else { return nil }
        var position = start + 8, chunks = 0
        while position + 12 <= b.count, chunks < 4096 {
            let length = Int(be32(b, position))
            guard length <= maximumPictureBytes, position + 12 + length <= b.count,
                  position + 12 + length - start <= maximumPictureBytes else { return nil }
            let type = b[(position + 4)..<(position + 8)]
            guard crc32(Data(b[(position + 4)..<(position + 8 + length)])) == be32(b, position + 8 + length) else { return nil }
            if chunks == 0 {
                // IHDR first: 13 bytes, a sane size.
                guard Array(type) == Array("IHDR".utf8), length == 13 else { return nil }
                let width = Int(be32(b, position + 8)), height = Int(be32(b, position + 12))
                guard (1...maximumDimension).contains(width), (1...maximumDimension).contains(height) else { return nil }
            }
            position += 12 + length; chunks += 1
            if Array(type) == Array("IEND".utf8) { return length == 0 ? position - start : nil }
        }
        return nil
    }

    static func crc32(_ data: Data) -> UInt32 { StudioStorageZip.crc32(data) }

    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 { UInt32(u16(b, i)) | UInt32(u16(b, i + 2)) << 16 }
    private static func be32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }
}

/// One print, as far as its picture is concerned.
struct StudioPrintPictureJob: Equatable, Sendable {
    /// The same for one print on one printer across reconnects and launches.
    let key: String
    /// Where the print's file may be on the printer's storage, most likely first.
    let files: [String]
    /// The plate being printed, when the printer has said.
    let plate: Int?

    init?(printerSerialSHA256: String, jobID: String?, taskID: String?, file: String, jobName: String?, plate: Int?) {
        let files = Self.candidateFiles(file: file, jobName: jobName)
        guard !printerSerialSHA256.isEmpty, !files.isEmpty else { return nil }
        self.files = files; self.plate = plate
        key = Self.key([printerSerialSHA256, jobID ?? "", taskID ?? "", file])
    }

    /// The reported file first. A print sent over the network names its own
    /// file there ("native-….gcode.3mf" on the storage root). Then the
    /// printer's cache folder, where it keeps files it was sent, by the file's
    /// name and by the job's name. "/data/…" is the printer's own working
    /// copy, which the storage does not hold.
    static func candidateFiles(file: String, jobName: String?) -> [String] {
        var result: [String] = []
        func add(_ path: String) { if !result.contains(path) { result.append(path) } }
        var path = file.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.hasPrefix("/") { path.removeFirst() }
        for mount in ["mnt/sdcard/", "sdcard/", "mnt/usb/", "usb/"] where path.lowercased().hasPrefix(mount) {
            path.removeFirst(mount.count); break
        }
        if path.lowercased().hasSuffix(".3mf"), !path.lowercased().hasPrefix("data/") {
            add(path)
            if !path.contains("/") { add("cache/" + path) }
        }
        if let name = jobName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, !name.contains("/") {
            let named = name.lowercased().hasSuffix(".3mf") ? name : name + ".gcode.3mf"
            add(named); add("cache/" + named)
        }
        return Array(result.prefix(4))
    }

    private static func key(_ parts: [String]) -> String {
        // Length-prefixed, so no two different jobs can spell the same bytes; the hex digest is a safe file name.
        var bytes = Data()
        for part in parts { let value = Data(part.utf8); bytes.append(Data("\(value.count):".utf8)); bytes.append(value) }
        return StudioPrintPictureDigest.hex(bytes)
    }
}
