import Foundation

/// A path on the printer's storage, relative to the authenticated FTPS login
/// directory (the USB stick's root on H2C). It is built only from validated
/// components: no separators, no "." or "..", no control or bidi-format
/// characters. Remote names are untrusted metadata; they never become local
/// filesystem paths through this type.
public struct PrinterStoragePath: Sendable, Hashable, CustomStringConvertible {
    public static let maximumDepth = 16
    public static let maximumComponentBytes = 255
    public static let maximumPathBytes = 1024
    public static let root = PrinterStoragePath(unchecked: [])

    public let components: [String]

    private init(unchecked components: [String]) { self.components = components }

    public init(components: [String]) throws {
        guard components.count <= Self.maximumDepth, components.allSatisfy(Self.isValidComponent),
              components.joined(separator: "/").utf8.count <= Self.maximumPathBytes else {
            throw TransferFailure(.invalidInput)
        }
        self.components = components
    }

    /// "a/b/c" relative to the login directory; "" is the root. A leading or
    /// doubled "/" is rejected (empty component).
    public init(relativePath: String) throws {
        if relativePath.isEmpty { self = .root; return }
        try self.init(components: relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init))
    }

    public func appending(_ name: String) throws -> PrinterStoragePath { try PrinterStoragePath(components: components + [name]) }
    public var parent: PrinterStoragePath? { components.isEmpty ? nil : PrinterStoragePath(unchecked: Array(components.dropLast())) }
    public var name: String? { components.last }
    public var isRoot: Bool { components.isEmpty }
    /// "a/b/c"; "" for the root.
    public var relativePath: String { components.joined(separator: "/") }
    public var description: String { "/" + relativePath }

    /// The FTP command argument. nil for the root (the command is sent bare,
    /// listing the login directory). Every other path is sent as "./<path>",
    /// so no name can be read as a LIST option ("-…") or expanded by the
    /// server ("~" to the login directory).
    var commandArgument: String? {
        guard !components.isEmpty else { return nil }
        return "./" + relativePath
    }

    public static func isValidComponent(_ name: String) -> Bool {
        let bytes = name.utf8
        guard (1...maximumComponentBytes).contains(bytes.count), name != ".", name != "..",
              !name.allSatisfy({ $0 == " " }) else { return false }
        // No "/", "\", NUL, C0 controls or DEL. String guarantees valid UTF-8.
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 != 0x7f && $0 != 0x2f && $0 != 0x5c }) else { return false }
        // No C1 controls, bidi overrides/zero-width format characters or line
        // separators: they could disguise a name on screen.
        return name.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: return false
            default: return true
            }
        }
    }
}

public enum PrinterStorageEntryKind: String, Sendable {
    /// `unknown`: NLST names and LIST symbolic links, which may be either.
    case file, directory, unknown
}

public struct PrinterStorageEntry: Sendable, Hashable {
    public let path: PrinterStoragePath
    public let kind: PrinterStorageEntryKind
    /// Bytes, when the listing reported it.
    public let size: Int64?
    /// UTC modification time, when the listing reported it. LIST times
    /// without a year or zone are approximate (read as UTC, year inferred).
    public let modified: Date?
    public var name: String { path.name ?? "" }

    public init(path: PrinterStoragePath, kind: PrinterStorageEntryKind, size: Int64?, modified: Date?) {
        self.path = path; self.kind = kind; self.size = size; self.modified = modified
    }
}

/// `automatic` tries MLSD, then LIST, then NLST, each in a fresh session,
/// moving on only when the server answers that the command is not
/// implemented (500/501/502/504).
public enum PrinterStorageListingMode: String, Sendable, CaseIterable {
    case automatic, mlsd, list, nlst
}

public struct PrinterStorageListing: Sendable {
    public let directory: PrinterStoragePath
    public let entries: [PrinterStorageEntry]
    /// The command that produced the listing (never `automatic`).
    public let mode: PrinterStorageListingMode
    /// Lines that were not understood or named something unsafe; never shown.
    public let skippedLines: Int
    public let serverCompletionCode: Int
}

public struct PrinterStorageProgress: Sendable {
    public let receivedBytes: Int64
    /// From SIZE, when the server answers it.
    public let declaredBytes: Int64?
}

public struct PrinterStorageDownloadReceipt: Sendable {
    public let path: PrinterStoragePath
    public let byteCount: Int64
    public let declaredSize: Int64?
    /// SHA-256 of the bytes written locally (the printer supplies no digest).
    public let sha256: String
    public let serverCompletionCode: Int
}

/// The first bytes of one stored file (`PrinterStorageClient.readPrefix`).
public struct PrinterStoragePrefix: Sendable, Equatable {
    public let path: PrinterStoragePath
    public let data: Data
    /// SIZE's answer, when the server gave one.
    public let declaredSize: Int64?
    /// True when the file ended within the bound, so `data` is all of it.
    public let isWholeFile: Bool
}

/// One owner confirmation for one delete. It can be used once only: a second
/// delete needs a new confirmation, so a stale UI state can never repeat it.
public final class PrinterStorageDeleteConfirmation: @unchecked Sendable {
    public let path: PrinterStoragePath
    private let lock = NSLock()
    private var used = false

    public init(file path: PrinterStoragePath) throws {
        guard !path.isRoot else { throw TransferFailure(.invalidInput) }
        self.path = path
    }

    public var isUsed: Bool { lock.lock(); defer { lock.unlock() }; return used }

    func consume() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !used else { return false }
        used = true
        return true
    }
}

public struct PrinterStorageDeleteReceipt: Sendable {
    public let path: PrinterStoragePath
    public let serverCompletionCode: Int
}

/// Pure parsers for MLSD (RFC 3659), Unix and DOS style LIST, and NLST data.
/// Every name is validated as a single path component; anything else is
/// skipped and counted. Nothing in a listing is ever executed or followed.
public enum PrinterStorageListingParser {
    public static let maximumEntries = 4096
    public static let maximumLineBytes = 4096

    public static func parse(_ data: Data, mode: PrinterStorageListingMode, directory: PrinterStoragePath,
                             now: Date = Date()) throws -> (entries: [PrinterStorageEntry], skipped: Int) {
        guard mode != .automatic else { throw TransferFailure(.invalidInput) }
        var entries: [PrinterStorageEntry] = [], seen = Set<String>(), skipped = 0
        for rawLine in data.split(separator: 10, omittingEmptySubsequences: true) {
            var bytes = rawLine
            if bytes.last == 13 { bytes = bytes.dropLast() }
            if bytes.isEmpty { continue }
            guard bytes.count <= maximumLineBytes, let line = String(bytes: bytes, encoding: .utf8) else { skipped += 1; continue }
            let parsed: Parsed
            switch mode {
            case .mlsd: parsed = mlsd(line)
            case .list: parsed = list(line, now: now)
            case .nlst: parsed = nlst(line)
            case .automatic: throw TransferFailure(.invalidInput)
            }
            switch parsed {
            case .ignore: continue
            case .skip: skipped += 1
            case .entry(let name, let kind, let size, let modified):
                guard PrinterStoragePath.isValidComponent(name), let path = try? directory.appending(name) else { skipped += 1; continue }
                guard seen.insert(name).inserted else { skipped += 1; continue }
                guard entries.count < maximumEntries else { throw TransferFailure(.tooLarge) }
                entries.append(PrinterStorageEntry(path: path, kind: kind, size: kind == .directory ? nil : size, modified: modified))
            }
        }
        return (entries, skipped)
    }

    enum Parsed { case ignore, skip, entry(String, PrinterStorageEntryKind, Int64?, Date?) }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    static func mlsd(_ line: String) -> Parsed {
        guard let space = line.firstIndex(of: " ") else { return .skip }
        let name = String(line[line.index(after: space)...])
        var facts: [String: String] = [:]
        for fact in line[..<space].split(separator: ";") {
            let pair = fact.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            facts[pair[0].lowercased()] = String(pair[1])
        }
        let kind: PrinterStorageEntryKind
        switch facts["type"]?.lowercased() {
        case "file"?: kind = .file
        case "dir"?: kind = .directory
        case "cdir"?, "pdir"?: return .ignore
        default: return .skip
        }
        var size: Int64?
        if let text = facts["size"] {
            guard let value = Int64(text), value >= 0 else { return .skip }
            size = value
        }
        return .entry(name, kind, size, facts["modify"].flatMap(mlsdTime))
    }

    /// YYYYMMDDHHMMSS[.sss], UTC (RFC 3659 section 2.3).
    static func mlsdTime(_ text: String) -> Date? {
        let digits = text.split(separator: ".", maxSplits: 1).first.map(String.init) ?? ""
        guard digits.count == 14, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
        func part(_ from: Int, _ count: Int) -> Int {
            let start = digits.index(digits.startIndex, offsetBy: from)
            return Int(digits[start..<digits.index(start, offsetBy: count)]) ?? -1
        }
        let components = DateComponents(year: part(0, 4), month: part(4, 2), day: part(6, 2),
                                         hour: part(8, 2), minute: part(10, 2), second: part(12, 2))
        guard (1...12).contains(components.month ?? 0), (1...31).contains(components.day ?? 0),
              (0...23).contains(components.hour ?? -1), (0...59).contains(components.minute ?? -1),
              (0...60).contains(components.second ?? -1) else { return nil }
        return utc.date(from: components)
    }

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// Tokens with the index where each one ends, so the name keeps its spaces.
    private static func tokens(_ line: String) -> [(text: Substring, end: String.Index)] {
        var result: [(Substring, String.Index)] = []
        var index = line.startIndex
        while index < line.endIndex {
            while index < line.endIndex, line[index] == " " || line[index] == "\t" { index = line.index(after: index) }
            guard index < line.endIndex else { break }
            let start = index
            while index < line.endIndex, line[index] != " ", line[index] != "\t" { index = line.index(after: index) }
            result.append((line[start..<index], index))
        }
        return result
    }

    private static func remainder(_ line: String, after end: String.Index) -> String {
        String(line[end...].drop(while: { $0 == " " || $0 == "\t" }))
    }

    static func list(_ line: String, now: Date) -> Parsed {
        if line.lowercased().hasPrefix("total ") { return .ignore }
        let parts = tokens(line)
        guard let first = parts.first else { return .ignore }
        if first.text.count >= 8, first.text.contains("-"), first.text.first?.isNumber == true { return dos(line, parts) }
        guard let type = first.text.first, first.text.count >= 10 else { return .skip }
        // perms links owner group size Mon DD HH:MM|YYYY name (owner/group may be absent).
        var monthIndex: Int?
        for index in stride(from: 2, to: parts.count - 3, by: 1) where months.contains(parts[index].text.lowercased()) {
            if parts[index - 1].text.allSatisfy(\.isNumber), Int(parts[index + 1].text).map({ (1...31).contains($0) }) == true {
                monthIndex = index; break
            }
        }
        guard let month = monthIndex, let size = Int64(parts[month - 1].text), size >= 0,
              let monthNumber = months.firstIndex(of: parts[month].text.lowercased()),
              let day = Int(parts[month + 1].text) else { return .skip }
        let stamp = parts[month + 2].text
        var name = remainder(line, after: parts[month + 2].end)
        var components = DateComponents(month: monthNumber + 1, day: day, hour: 0, minute: 0)
        if stamp.contains(":") {
            let clock = stamp.split(separator: ":")
            guard clock.count == 2, let hour = Int(clock[0]), let minute = Int(clock[1]),
                  (0...23).contains(hour), (0...59).contains(minute) else { return .skip }
            components.hour = hour; components.minute = minute
            let year = utc.component(.year, from: now)
            components.year = year
            // "Mon DD HH:MM" means within the last six months: a date more
            // than a day ahead of now belongs to the previous year.
            if let date = utc.date(from: components), date > now.addingTimeInterval(86_400) { components.year = year - 1 }
        } else {
            guard stamp.count == 4, let year = Int(stamp) else { return .skip }
            components.year = year
        }
        let kind: PrinterStorageEntryKind
        switch type {
        case "-": kind = .file
        case "d": kind = .directory
        case "l":
            kind = .unknown
            if let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
        default: return .skip
        }
        guard !name.isEmpty else { return .skip }
        if name == "." || name == ".." { return .ignore }
        return .entry(name, kind, kind == .file ? size : nil, utc.date(from: components))
    }

    /// "10-18-26  10:23AM  <DIR>  name" or "10-18-2026 01:05PM 12345 name".
    private static func dos(_ line: String, _ parts: [(text: Substring, end: String.Index)]) -> Parsed {
        guard parts.count >= 4 else { return .skip }
        let date = parts[0].text.split(separator: "-")
        guard date.count == 3, let month = Int(date[0]), let day = Int(date[1]), var year = Int(date[2]),
              (1...12).contains(month), (1...31).contains(day) else { return .skip }
        if date[2].count == 2 { year += year < 70 ? 2000 : 1900 }
        var clock = parts[1].text.uppercased()
        let pm = clock.hasSuffix("PM"), am = clock.hasSuffix("AM")
        if pm || am { clock = String(clock.dropLast(2)) }
        let hm = clock.split(separator: ":")
        guard hm.count == 2, var hour = Int(hm[0]), let minute = Int(hm[1]), (0...59).contains(minute) else { return .skip }
        if pm || am {
            guard (1...12).contains(hour) else { return .skip }
            hour = hour % 12 + (pm ? 12 : 0)
        }
        guard (0...23).contains(hour) else { return .skip }
        let rest = remainder(line, after: parts[2].end)
        let modified = utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))
        if parts[2].text.uppercased() == "<DIR>" {
            if rest == "." || rest == ".." { return .ignore }
            return rest.isEmpty ? .skip : .entry(rest, .directory, nil, modified)
        }
        guard let size = Int64(parts[2].text), size >= 0, !rest.isEmpty else { return .skip }
        return .entry(rest, .file, size, modified)
    }

    static func nlst(_ line: String) -> Parsed {
        var name = line
        var kind = PrinterStorageEntryKind.unknown
        if name.hasSuffix("/") { name.removeLast(); kind = .directory }
        // Some servers answer "dir/name" for "NLST dir": keep the last component.
        if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
        if name == "." || name == ".." { return .ignore }
        return name.isEmpty ? .skip : .entry(name, kind, nil, nil)
    }
}
