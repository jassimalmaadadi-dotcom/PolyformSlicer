import Foundation
import CryptoKit

/// Immutable source rows shared by the loader, CPU preparation and viewport.
/// Binary overviews retain one mapped Data value instead of one heap Array per
/// row. Only a requested row is decoded; callers never materialize the collection.
struct StudioPreviewRows: RandomAccessCollection, Equatable, Sendable {
    typealias Index = Int
    typealias Element = [Double]
    private enum Contents: Sendable { case legacy([[Double]]), binary(Data) }
    private final class Storage: Sendable {
        let contents: Contents
        init(_ contents: Contents) { self.contents = contents }
    }
    private let storage: Storage
    private let byteOffset: Int
    private let columns: Int
    let count: Int
    var startIndex: Int { 0 }
    var endIndex: Int { count }
    var indices: Range<Int> { 0..<count }
    func index(after i: Int) -> Int { i + 1 }
    func index(before i: Int) -> Int { i - 1 }
    func index(_ i: Int, offsetBy distance: Int) -> Int { i + distance }
    func distance(from start: Int, to end: Int) -> Int { end - start }

    init(_ rows: [[Double]]) {
        storage = Storage(.legacy(rows)); byteOffset = 0; columns = 0; count = rows.count
    }
    private init(storage: Storage, byteOffset: Int, columns: Int, count: Int) {
        self.storage = storage; self.byteOffset = byteOffset; self.columns = columns; self.count = count
    }
    /// Called only after the overview or archive part has passed its integrity,
    /// schema, numeric-domain and required-order validation. The immutable Data
    /// also supports bounded decompressed archive parts without boxed rows.
    static func validatedBinary(_ data: Data, segments: Int, markers: Int) -> (Self, Self) {
        let storage = Storage(.binary(data))
        return (Self(storage: storage, byteOffset: 32, columns: 20, count: segments),
                Self(storage: storage, byteOffset: 32 + segments * 160, columns: 7, count: markers))
    }
    subscript(position: Int) -> [Double] {
        precondition(position >= 0 && position < count)
        switch storage.contents {
        case .legacy(let rows): return rows[position]
        case .binary(let data):
            return data.withUnsafeBytes { raw in
                let offset = byteOffset + position * columns * 8
                return (0..<columns).map {
                    Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset + $0 * 8, as: UInt64.self)))
                }
            }
        }
    }
    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    /// Tests track the actual immutable owner weakly to detect inactive plate
    /// retention; this exposes no mutable storage or alternate application path.
    var diagnosticStorageOwner: AnyObject { storage }
    #endif
    var isBinaryBacked: Bool {
        if case .binary = storage.contents { return true }
        return false
    }
    /// O(1), including legacy Array copies, so UI updates never scan large data.
    func sharesStorage(with other: Self) -> Bool {
        guard count == other.count else { return false }
        if storage === other.storage { return byteOffset == other.byteOffset && columns == other.columns }
        if case .legacy(let a) = storage.contents, case .legacy(let b) = other.storage.contents {
            return a.withUnsafeBufferPointer { x in b.withUnsafeBufferPointer { x.baseAddress == $0.baseAddress } }
        }
        return false
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sharesStorage(with: rhs) || lhs.elementsEqual(rhs)
    }
}

/// Optional source data shared by the JSON overview, the complete archive
/// and its derived chunk index. Keep source moves exact even above Float's
/// integer range. File labels are opaque and may be sparse or start at zero.
struct StudioPreviewMoveInfo: Codable, Sendable {
    struct Filament: Codable, Sendable {
        let slot: Int
        let extruder: Int?
        let group: Int?
        let extrusion_s: Float?
        let silent_extrusion_s: Float?
    }
    private enum CodingKeys: String, CodingKey { case schema_version, filaments, objects }
    private let schema_version: Int
    private let filaments: [Filament]
    private let objects: [[Int]]
    let labels: [Int]
    private let colors: [Int: Int]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema_version = try c.decode(Int.self, forKey: .schema_version)
        let rows = try c.decode([Filament].self, forKey: .filaments)
        let spans = try c.decode([[Int]].self, forKey: .objects)
        let slots = Set(rows.map(\.slot))
        // A duplicate assignment is ambiguous. Keep the geometry readable.
        filaments = schema_version == 1 && slots.count == rows.count && slots.allSatisfy { (0..<255).contains($0) } ? rows : []
        var previous = -1, ids = Set<Int>()
        let valid = schema_version == 1 && spans.count <= 65_536 && spans.allSatisfy { span in
            guard span.count == 3, span[0] > previous, span[0] <= span[1], span[1] < 9_007_199_254_740_992,
                  (0...Int(Int32.max)).contains(span[2]) else { return false }
            previous = span[1]
            ids.insert(span[2])
            return ids.count <= 64
        }
        objects = valid ? spans : []
        labels = valid ? ids.sorted() : []
        colors = Dictionary(uniqueKeysWithValues: labels.enumerated().map { ($0.element, Self.packedColor($0.offset)) })
    }

    func filament(_ slot: Int) -> Filament? { filaments.first { $0.slot == slot } }

    /// Do not transplant current project assignments onto a saved or imported move.
    static func toolLabel(_ row: [Double], info: Self?) -> String {
        guard row.count >= 12, let slot = Int(exactly: row[7]), (0..<255).contains(slot) else {
            return "Nozzle unknown · Filament unknown"
        }
        let material = "Filament \(slot + 1)"
        guard let entry = info?.filament(slot), let extruder = entry.extruder, (1...2).contains(extruder),
              let group = entry.group, (0...255).contains(group) else { return "Nozzle unknown · " + material }
        return "Nozzle \(extruder) · Group \(group) · " + material
    }

    func objectLabel(sourceMove: Int) -> Int? {
        var low = 0, high = objects.count
        while low < high {
            let middle = (low + high) / 2, span = objects[middle]
            if sourceMove < span[0] { high = middle }
            else if sourceMove > span[1] { low = middle + 1 }
            else { return span[2] }
        }
        return nil
    }

    // One RGB24 value fits exactly in a Float. Share the palette between
    // Metal, the legend and OBJ. Unlabelled extrusion stays neutral.
    static let neutral = 0x949CA6
    private static func packedColor(_ index: Int) -> Int {
        let hue = (0.58 + Double(index) * 0.61803398875).truncatingRemainder(dividingBy: 1)
        func channel(_ phase: Double) -> Int {
            let k = (phase + hue * 6).truncatingRemainder(dividingBy: 6)
            return Int((235 - 170 * max(0, min(k, 4 - k, 1))).rounded())
        }
        return (channel(5) << 16) | (channel(3) << 8) | channel(1)
    }
    func packedColor(sourceMove: Int) -> Int {
        guard let label = objectLabel(sourceMove: sourceMove) else { return Self.neutral }
        return colors[label] ?? Self.neutral
    }
    func rgb(label: Int?) -> SIMD3<Float> {
        let value = label.flatMap { colors[$0] } ?? Self.neutral
        return SIMD3(Float(value >> 16), Float((value >> 8) & 255), Float(value & 255)) / 255
    }
}

/// A validated, immutable preview that can cross from a detached loader to the UI.
/// Reads validated preview metadata and its optional lossless binary companion;
/// it never loads the print archive.
struct StudioSliceOutput: Sendable {
    let revision: UInt64
    let layerHeights: [Double]
    let segments: StudioPreviewRows
    let sampled: Bool
    /// Desktop's option markers: x, y, z, layer and move type (Retract 1,
    /// Unretract 2, Seam 3, Tool change 4, Colour change 5, Pause 6, Custom G-code 7).
    /// Current rows append the original processor move index and G-code line.
    let markers: StudioPreviewRows
    let moveInfo: StudioPreviewMoveInfo?

    init(revision: UInt64, layerHeights: [Double], segments: [[Double]], sampled: Bool, markers: [[Double]] = [], moveInfo: StudioPreviewMoveInfo? = nil) {
        self.init(revision: revision, layerHeights: layerHeights, segments: StudioPreviewRows(segments),
                  sampled: sampled, markers: StudioPreviewRows(markers), moveInfo: moveInfo)
    }
    init(revision: UInt64, layerHeights: [Double], segments: StudioPreviewRows, sampled: Bool, markers: StudioPreviewRows = StudioPreviewRows([]), moveInfo: StudioPreviewMoveInfo? = nil) {
        self.revision = revision; self.layerHeights = layerHeights; self.segments = segments
        self.sampled = sampled; self.markers = markers; self.moveInfo = moveInfo
    }

    static let maximumFileBytes = 128 * 1_024 * 1_024
    static let maximumSegments = 200_000
    static let maximumMarkers = 100_000
    private static let segmentSchema = ["x0", "y0", "z0", "x1", "y1", "z1",
                                        "layer", "tool", "role", "type", "width", "height"]
    /// The engine's current rows add desktop's Speed, Fan, Temperature, Flow
    /// and Layer time; older previews keep the first twelve.
    private static let valueSchema = segmentSchema + ["speed", "fan", "temperature", "flow", "layer_time"]
    /// With desktop's AUX Fan Speed (the side fan, M106 P2).
    private static let auxFanSchema = valueSchema + ["aux_fan"]
    /// With the G-code line of each move (desktop's G-code window).
    private static let gcodeLineSchema = auxFanSchema + ["gcode_line"]
    private static let timelineSchema = gcodeLineSchema + ["source_move"]
    private static let markerTimelineSchema = ["x", "y", "z", "layer", "type", "source_move", "gcode_line"]

    static func load(url: URL, expectedRevision: UInt64) throws -> StudioSliceOutput {
        guard url.isFileURL else { throw StudioSliceOutputError.invalidFile }
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let size = properties.fileSize, size > 0 else { throw StudioSliceOutputError.invalidFile }
        guard size <= maximumFileBytes else { throw StudioSliceOutputError.fileTooLarge }

        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        data.reserveCapacity(size)
        // Bound the actual read as well as the earlier metadata: a file can grow.
        while let chunk = try file.read(upToCount: min(65_536, maximumFileBytes - data.count + 1)), !chunk.isEmpty {
            guard chunk.count <= maximumFileBytes - data.count else { throw StudioSliceOutputError.fileTooLarge }
            data.append(chunk)
        }
        let payload = try payload(data: data, expectedRevision: expectedRevision)
        if let binary = payload.binaryOverview, binary.complete {
            return try loadBinary(binary, beside: url, payload: payload)
        }
        return output(payload)
    }

    static func decode(data: Data, expectedRevision: UInt64) throws -> StudioSliceOutput {
        let payload = try payload(data: data, expectedRevision: expectedRevision)
        // A detached JSON descriptor is not a complete preview. Only load(url:)
        // can validate its revision-bound companion before returning geometry.
        guard payload.binaryOverview?.complete != true else { throw StudioSliceOutputError.invalidFile }
        return output(payload)
    }

    private static func output(_ payload: Payload) -> StudioSliceOutput {
        StudioSliceOutput(revision: payload.revision, layerHeights: payload.layers,
                          segments: payload.segments, sampled: payload.sampled, markers: payload.markers, moveInfo: payload.moveInfo)
    }

    private static func payload(data: Data, expectedRevision: UInt64) throws -> Payload {
        guard !data.isEmpty else { throw StudioSliceOutputError.invalidPreview }
        guard data.count <= maximumFileBytes else { throw StudioSliceOutputError.fileTooLarge }
        let header = try integerHeader(in: data)
        guard header.schema == 1 else { throw StudioSliceOutputError.invalidPreview }
        guard header.revision == expectedRevision else { throw StudioSliceOutputError.staleRevision }
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw StudioSliceOutputError.invalidPreview
        }
        // The lexical header check also rejects fractional spellings that
        // Foundation's integer decoder can round (e.g. 7.0000000000000001).
        guard payload.revision == expectedRevision else { throw StudioSliceOutputError.staleRevision }
        return payload
    }

    private struct BinaryOverview: Decodable {
        let schema_version: Int
        let complete: Bool
        let file: String?
        let sha256: String?
        let segments: Int?
        let markers: Int?
        let bytes: Int?
    }

    static let maximumBinarySegments = 2_000_000
    static let maximumBinaryMarkers = 250_000
    static let maximumBinaryBytes = 32 + maximumBinarySegments * 160 + maximumBinaryMarkers * 56

    private static func loadBinary(_ descriptor: BinaryOverview, beside preview: URL, payload: Payload) throws -> StudioSliceOutput {
        let invalid = StudioSliceOutputError.invalidPreview
        guard descriptor.schema_version == 1, descriptor.file == "preview-overview.bin",
              let count = descriptor.segments, (1...maximumBinarySegments).contains(count),
              let markerCount = descriptor.markers, (0...maximumBinaryMarkers).contains(markerCount),
              let byteCount = descriptor.bytes, byteCount == 32 + count * 160 + markerCount * 56,
              byteCount <= maximumBinaryBytes, let hash = descriptor.sha256, hash.count == 64,
              hash.allSatisfy({ $0.isHexDigit }), !payload.sampled,
              payload.segments.isEmpty, payload.markers.isEmpty else { throw invalid }
        let url = preview.deletingLastPathComponent().appendingPathComponent("preview-overview.bin")
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              properties.fileSize == byteCount else { throw StudioSliceOutputError.invalidFile }
        try Task.checkCancellation()
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == byteCount,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hash.lowercased() else { throw invalid }
        try Task.checkCancellation()
        return try data.withUnsafeBytes { raw in
            func integer(_ offset: Int) -> UInt32 { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
            func wide(_ offset: Int) -> UInt64 { UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
            guard data.prefix(8) == Data("STOVW001".utf8), wide(8) == payload.revision,
                  integer(16) == UInt32(payload.layers.count), integer(20) == UInt32(count),
                  integer(24) == UInt32(markerCount), integer(28) == 20 else { throw invalid }
            var cursor = 32
            func value(_ column: Int) -> Double { Double(bitPattern: wide(cursor + column * 8)) }
            func exact(_ value: Double, below: Double) -> Bool { value >= 0 && value < below && value.rounded(.towardZero) == value }
            // Validate the immutable mapping in place. Constructing a temporary
            // heap array for every row made large previews pay millions of
            // allocations before their first frame, without retaining that array.
            func finite(_ columns: Int) -> Bool {
                for column in 0..<columns {
                    let number = value(column)
                    if !number.isFinite || abs(number) > Double(Float.greatestFiniteMagnitude) { return false }
                }
                return true
            }
            var previousSegment: (layer: Double, move: Double)?
            var previousMarker: (layer: Double, move: Double)?
            for index in 0..<count {
                if index.isMultiple(of: 1024) { try Task.checkCancellation() }
                let layer = value(6), move = value(19), kind = value(9)
                guard finite(20), exact(layer, below: Double(payload.layers.count)), exact(value(7), below: 256),
                      exact(value(8), below: 22), kind == 8 || kind == 9 || kind == 10,
                      (10..<20).allSatisfy({ value($0) >= 0 }),
                      exact(value(18), below: 9_007_199_254_740_992), exact(move, below: 9_007_199_254_740_992),
                      previousSegment.map({ $0.layer < layer || ($0.layer == layer && $0.move <= move) }) ?? true else { throw invalid }
                previousSegment = (layer, move)
                cursor += 160
            }
            for index in 0..<markerCount {
                if index.isMultiple(of: 1024) { try Task.checkCancellation() }
                let layer = value(3), move = value(5)
                guard finite(7), exact(layer, below: Double(payload.layers.count)), exact(value(4), below: 8), value(4) >= 1,
                      exact(move, below: 9_007_199_254_740_992), exact(value(6), below: 9_007_199_254_740_992),
                      previousMarker.map({ $0.layer < layer || ($0.layer == layer && $0.move <= move) }) ?? true else { throw invalid }
                previousMarker = (layer, move)
                cursor += 56
            }
            try Task.checkCancellation()
            let (segments, markers) = StudioPreviewRows.validatedBinary(data, segments: count, markers: markerCount)
            return StudioSliceOutput(revision: payload.revision, layerHeights: payload.layers, segments: segments, sampled: false, markers: markers, moveInfo: payload.moveInfo)
        }
    }

    /// The native producer writes integer tokens for both header fields.
    /// Inspect those tokens without converting through floating point. The full
    /// decoder below remains responsible for JSON syntax and the rest of the
    /// schema. Respect nesting, strings and escaped keys rather than searching
    /// for a matching substring elsewhere in the document.
    static func integerHeader(in data: Data) throws -> (schema: UInt64, revision: UInt64) {
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0, depth = 0
            var schema: UInt64?, revision: UInt64?
            func whitespace(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 || byte == 10 || byte == 13 }
            while index < bytes.count {
                switch bytes[index] {
                case 34:
                    let start = index
                    index += 1
                    var closed = false
                    while index < bytes.count {
                        if bytes[index] == 92 { index += 2; continue }
                        if bytes[index] == 34 { index += 1; closed = true; break }
                        index += 1
                    }
                    guard closed else { throw StudioSliceOutputError.invalidPreview }
                    guard depth == 1 else { continue }
                    var cursor = index
                    while cursor < bytes.count, whitespace(bytes[cursor]) { cursor += 1 }
                    guard cursor < bytes.count, bytes[cursor] == 58 else { continue }
                    let key = try JSONDecoder().decode(String.self, from: Data(bytes[start..<index]))
                    guard key == "schema_version" || key == "revision" else { continue }
                    cursor += 1
                    while cursor < bytes.count, whitespace(bytes[cursor]) { cursor += 1 }
                    let numberStart = cursor
                    var value: UInt64 = 0
                    while cursor < bytes.count, !whitespace(bytes[cursor]), bytes[cursor] != 44, bytes[cursor] != 125 {
                        let byte = bytes[cursor]
                        guard (48...57).contains(byte) else { throw StudioSliceOutputError.invalidPreview }
                        let (scaled, multiplyOverflow) = value.multipliedReportingOverflow(by: 10)
                        let (next, addOverflow) = scaled.addingReportingOverflow(UInt64(byte - 48))
                        guard !multiplyOverflow, !addOverflow else { throw StudioSliceOutputError.invalidPreview }
                        value = next
                        cursor += 1
                    }
                    guard cursor > numberStart else { throw StudioSliceOutputError.invalidPreview }
                    if key == "schema_version" {
                        guard schema == nil else { throw StudioSliceOutputError.invalidPreview }
                        schema = value
                    } else {
                        guard revision == nil else { throw StudioSliceOutputError.invalidPreview }
                        revision = value
                    }
                case 123, 91: depth += 1; index += 1
                case 125, 93: depth -= 1; index += 1
                default: index += 1
                }
            }
            guard let schema, let revision else { throw StudioSliceOutputError.invalidPreview }
            return (schema, revision)
        }
    }

    private struct Payload: Decodable {
        let revision: UInt64
        let layers: [Double]
        let segments: [[Double]]
        let sampled: Bool
        let markers: [[Double]]
        let binaryOverview: BinaryOverview?
        let moveInfo: StudioPreviewMoveInfo?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version", revision, layers = "layer_z", segments
            case segmentSchema = "segment_schema", sampled = "display_only_sampling", markers
            case markerSchema = "marker_schema"
            case binaryOverview = "binary_overview"
            case moveInfo = "move_info"
        }

        init(from decoder: Decoder) throws {
            let object = try decoder.container(keyedBy: CodingKeys.self)
            let schema = try object.decode([String].self, forKey: .segmentSchema)
            guard try object.decode(UInt64.self, forKey: .schemaVersion) == 1,
                  [StudioSliceOutput.segmentSchema, StudioSliceOutput.valueSchema, StudioSliceOutput.auxFanSchema,
                   StudioSliceOutput.gcodeLineSchema, StudioSliceOutput.timelineSchema].contains(schema) else {
                throw StudioSliceOutputError.invalidPreview
            }
            let columns = schema.count
            revision = try object.decode(UInt64.self, forKey: .revision)
            sampled = try object.decode(Bool.self, forKey: .sampled)
            moveInfo = try? object.decode(StudioPreviewMoveInfo.self, forKey: .moveInfo)
            binaryOverview = try object.decodeIfPresent(BinaryOverview.self, forKey: .binaryOverview)
            if let binaryOverview, binaryOverview.schema_version != 1 { throw StudioSliceOutputError.invalidPreview }

            var layerInput = try object.nestedUnkeyedContainer(forKey: .layers)
            var heights: [Double] = []
            while !layerInput.isAtEnd {
                let height = try layerInput.decode(Double.self)
                guard height.isFinite, heights.last.map({ $0 < height }) ?? true else {
                    throw StudioSliceOutputError.invalidPreview
                }
                heights.append(height)
            }
            guard !heights.isEmpty, heights.count <= 60_000 else { throw StudioSliceOutputError.invalidPreview }
            layers = heights

            var segmentInput = try object.nestedUnkeyedContainer(forKey: .segments)
            if let count = segmentInput.count, count > StudioSliceOutput.maximumSegments {
                throw StudioSliceOutputError.invalidPreview
            }
            var rows: [[Double]] = []
            rows.reserveCapacity(min(segmentInput.count ?? 0, StudioSliceOutput.maximumSegments))
            while !segmentInput.isAtEnd {
                guard rows.count < StudioSliceOutput.maximumSegments else { throw StudioSliceOutputError.invalidPreview }
                var fields = try segmentInput.nestedUnkeyedContainer()
                var row: [Double] = []
                row.reserveCapacity(columns)
                for _ in 0..<columns {
                    let value = try fields.decode(Double.self)
                    guard value.isFinite else { throw StudioSliceOutputError.invalidPreview }
                    row.append(value)
                }
                guard fields.isAtEnd,
                      Self.integer(row[6], below: Double(heights.count)),
                      Self.integer(row[7], below: 256),
                      Self.integer(row[8], below: 22),
                      row[9] == 8 || row[9] == 9 || row[9] == 10,
                      row[10] >= 0, row[11] >= 0, row.dropFirst(12).allSatisfy({ $0 >= 0 }) else { throw StudioSliceOutputError.invalidPreview }
                if columns > 18, !Self.integer(row[18], below: 9_007_199_254_740_992) { throw StudioSliceOutputError.invalidPreview }
                if columns > 19, !Self.integer(row[19], below: 9_007_199_254_740_992) { throw StudioSliceOutputError.invalidPreview }
                // DocumentSession.cpp emits Travel (8), Wipe (9) and Extrude (10).
                // GCodeProcessor.hpp stores the tool as unsigned char; pinned
                // ExtrusionEntity.hpp defines roles 0..<erCount (22).
                // Layer references use lower_bound(print_z - 0.0001f), clamped
                // to the last layer. print_z is absent from the wire segment;
                // offsets, travel lifts and arc Z interpolation mean endpoint
                // Z cannot independently prove or invalidate that association.
                rows.append(row)
            }
            guard !rows.isEmpty || binaryOverview?.complete == true else { throw StudioSliceOutputError.invalidPreview }
            segments = rows

            // Markers are optional (older previews have none).
            var found: [[Double]] = []
            if object.contains(.markers) {
                let markerColumns: Int
                if schema == StudioSliceOutput.timelineSchema {
                    guard try object.decodeIfPresent([String].self, forKey: .markerSchema) == StudioSliceOutput.markerTimelineSchema else {
                        throw StudioSliceOutputError.invalidPreview
                    }
                    markerColumns = 7
                } else {
                    guard !object.contains(.markerSchema) else { throw StudioSliceOutputError.invalidPreview }
                    markerColumns = 5
                }
                var markerInput = try object.nestedUnkeyedContainer(forKey: .markers)
                if let count = markerInput.count, count > StudioSliceOutput.maximumMarkers { throw StudioSliceOutputError.invalidPreview }
                while !markerInput.isAtEnd {
                    var fields = try markerInput.nestedUnkeyedContainer()
                    var marker: [Double] = []
                    guard found.count < StudioSliceOutput.maximumMarkers else { throw StudioSliceOutputError.invalidPreview }
                    for _ in 0..<markerColumns {
                        let value = try fields.decode(Double.self)
                        guard value.isFinite else { throw StudioSliceOutputError.invalidPreview }
                        marker.append(value)
                    }
                    guard fields.isAtEnd, Self.integer(marker[3], below: Double(heights.count)),
                          Self.integer(marker[4], below: 8), marker[4] >= 1 else { throw StudioSliceOutputError.invalidPreview }
                    if markerColumns == 7 {
                        guard Self.integer(marker[5], below: 9_007_199_254_740_992),
                              Self.integer(marker[6], below: 9_007_199_254_740_992) else { throw StudioSliceOutputError.invalidPreview }
                    }
                    found.append(marker)
                }
            }
            markers = found
        }

        private static func integer(_ value: Double, below upperBound: Double) -> Bool {
            value >= 0 && value < upperBound && value.rounded(.towardZero) == value
        }
    }
}

enum StudioSliceOutputError: LocalizedError {
    case invalidFile, fileTooLarge, invalidPreview, staleRevision

    var errorDescription: String? {
        switch self {
        case .invalidFile: return "The sliced preview is missing or unreadable. Slice again to create a new preview."
        case .fileTooLarge: return "The sliced preview exceeds the supported file size. Slice again to create a new preview."
        case .invalidPreview: return "The sliced preview is invalid. Slice again to create a new preview."
        case .staleRevision: return "The preview is out of date. Slice again."
        }
    }
}
