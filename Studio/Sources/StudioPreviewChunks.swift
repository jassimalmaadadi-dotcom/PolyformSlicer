import Foundation
import CryptoKit
import Darwin

/// An exact derived cache, not a replacement for the G-code or source archive.
/// File names are relative to directory; records use the current little-endian
/// GPU ABI (segment 96 B, marker 32 B) and UInt64 mapping fields.
struct StudioPreviewChunkIndex: Codable, Sendable {
    struct Span: Codable, Equatable, Sendable { let first: Int; let count: Int }
    struct File: Codable, Equatable, Sendable { let name: String; let bytes: Int; let sha256: String }
    struct Chunk: Codable, Sendable {
        let layer: Int
        let draw: Span
        let gpu: File
        let mapping: File
    }
    struct Part: Codable, Sendable {
        let layer: Int; let part: Int
        let rawSHA256: String
        let segments: Span; let markers: Span
    }
    struct Layer: Codable, Sendable {
        let segments: Span; let markers: Span
        let sourceSegments: Span; let sourceMarkers: Span
    }
    struct RangeValue: Codable, Equatable, Sendable { let mode: Int; let low: Float; let high: Float }
    struct FirstLine: Codable, Equatable, Sendable { let layer: Int; let line: Int }
    struct Metadata: Codable, Equatable, Sendable {
        let ranges: [RangeValue]; let optionTypes: [Int]
        let extrusionTools: [Int]; let extrusionRoles: [Int]
        let firstGcodeLines: [FirstLine]
    }
    struct Bounds: Codable, Equatable, Sendable { let minimum: [Float]; let maximum: [Float] }
    let schemaVersion: Int
    let complete: Bool
    let revision: UInt64
    let sourceArchiveSHA256: String
    let layerHeights: [Double]
    let sourceSegments: Int; let sourceMarkers: Int
    let drawSegments: Int; let drawMarkers: Int
    let parts: [Part]; let layers: [Layer]
    let segmentChunks: [Chunk]; let markerChunks: [Chunk]
    let metadata: Metadata
    let printedBounds: Bounds?
    var moveInfo: StudioPreviewMoveInfo? = nil
}

struct StudioPreparedPreviewChunks: Sendable {
    let directory: URL
    let sourceArchive: URL
    let index: StudioPreviewChunkIndex
    var manifestURL: URL { directory.appendingPathComponent("index.json") }
}

enum StudioPreviewChunkPreparation {
    enum Failure: Error, Equatable { case invalidArchive, invalidOrder, invalidABI, destinationExists, incomplete }
    private typealias Draw = StudioPreparedPreviewDraw
    private typealias Index = StudioPreviewChunkIndex
    private static let partLimit = 32 + 100_000 * 160 + 50_000 * 56
    private static let mergeFanIn = 16
    private static let markerChunkLimit = 50_000

    /// Always decompresses, validates and prepares on a detached worker.
    /// The destination appears only after every source part and derived file is
    /// complete. Cancellation deletes only this invocation's unpublished cache.
    static func prepare(archive: URL, heights: [Double], revision: UInt64, destination: URL,
                        isCancelled: @escaping @Sendable () -> Bool = { false }) async throws -> StudioPreparedPreviewChunks {
        let worker = Task.detached(priority: .userInitiated) {
            try await prepareOffMain(archive: archive, heights: heights, revision: revision,
                                     destination: destination, isCancelled: isCancelled)
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    private static func prepareOffMain(archive url: URL, heights: [Double], revision: UInt64, destination: URL,
                                       isCancelled: @escaping @Sendable () -> Bool) async throws -> StudioPreparedPreviewChunks {
        func check() throws { try Task.checkCancellation(); if isCancelled() { throw CancellationError() } }
        try check()
        guard pthread_main_np() == 0, MemoryLayout<Draw.Segment>.stride == 96,
              MemoryLayout<Draw.Marker>.stride == 32, UInt16(littleEndian: 0x0102) == 0x0102 else { throw Failure.invalidABI }
        guard url.isFileURL, destination.isFileURL, !heights.isEmpty, heights.count <= 60_000,
              heights.allSatisfy(\.isFinite), zip(heights, heights.dropFirst()).allSatisfy({ $0.0 < $0.1 }) else { throw Failure.invalidArchive }
        let fm = FileManager.default
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { throw Failure.invalidArchive }
        let sourceIdentity = try fm.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
        guard sourceIdentity != nil else { throw Failure.invalidArchive }
        let parent = destination.deletingLastPathComponent()
        let parentAttributes = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard parentAttributes.isDirectory == true, parentAttributes.isSymbolicLink != true else { throw Failure.invalidArchive }
        guard !fm.fileExists(atPath: destination.path) else { throw Failure.destinationExists }
        let originalHash = try hashFile(url, check: check)
        let staging = parent.appendingPathComponent("." + destination.lastPathComponent + "." + UUID().uuidString + ".partial", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        var published = false
        defer { if !published { try? fm.removeItem(at: staging) } }
        for name in ["segments", "markers", "runs"] { try fm.createDirectory(at: staging.appendingPathComponent(name), withIntermediateDirectories: false) }
        let archiveReader = try StudioStorageZip(url: url)
        guard let manifestData = try archiveReader.data("manifest.json", limit: 4 << 20) else { throw Failure.incomplete }
        let header = try StudioSliceOutput.integerHeader(in: manifestData)
        guard header.schema == 1, header.revision == revision else { throw Failure.invalidArchive }
        let manifest = try JSONDecoder().decode(StudioPreviewDetailManifest.self, from: manifestData)
        guard manifest.schema_version == 1, manifest.revision == revision, manifest.layer_z == heights,
              manifest.layers.count == heights.count, manifest.layers.allSatisfy({ !$0.isEmpty }),
              manifest.layers.reduce(0, { $0 + $1.count }) <= 60_000 else { throw Failure.invalidArchive }
        // Every archive part is read, validated, converted, hashed and written on
        // its own, on all cores; the parts are then assembled in archive order
        // exactly as one sequential pass would: the same files, offsets and merged
        // metadata, and the same ordering checks across part boundaries.
        var plannedJobs: [PartJob] = []
        var sourceTotal = 0, markerTotal = 0
        for layer in manifest.layers.indices {
            for part in manifest.layers[layer].indices {
                let counts = manifest.layers[layer][part]
                guard (0...100_000).contains(counts.segments), (0...50_000).contains(counts.markers) else { throw Failure.invalidArchive }
                plannedJobs.append(PartJob(layer: layer, part: part, ordinal: plannedJobs.count, segments: counts.segments,
                                    markers: counts.markers, sourceFirst: sourceTotal, markerFirst: markerTotal))
                sourceTotal += counts.segments; markerTotal += counts.markers
            }
        }
        let jobs = plannedJobs
        let width = max(1, min(ProcessInfo.processInfo.activeProcessorCount, jobs.count))
        let prepared = try await withThrowingTaskGroup(of: [(Int, PreparedPart)].self) { group in
            for stripe in 0..<width {
                group.addTask {
                    // The reader seeks one file handle, so each worker has its own.
                    let reader = try StudioStorageZip(url: url)
                    var done: [(Int, PreparedPart)] = []
                    for index in stride(from: stripe, to: jobs.count, by: width) {
                        let result = preparePart(jobs[index], reader: reader, manifest: manifest, staging: staging, isCancelled: isCancelled)
                        done.append((index, result))
                        if result.failure != nil { break }
                    }
                    return done
                }
            }
            var all = [PreparedPart?](repeating: nil, count: jobs.count)
            for try await batch in group { for (index, result) in batch { all[index] = result } }
            return all
        }
        var metadata = Draw.MetadataAccumulator(includeRanges: true)
        var ordinaryBounds: Draw.PrintedBounds?, allBounds: Draw.PrintedBounds?
        var sourceSegments = 0, sourceMarkers = 0, drawSegments = 0
        var previousSegment: OrderKey?, previousMarker: OrderKey?
        var parts: [Index.Part] = [], layers: [Index.Layer] = [], segments: [Index.Chunk] = []
        var markerRuns: [URL] = []
        var next = 0
        for layer in manifest.layers.indices {
            let sourceStart = sourceSegments, markerStart = sourceMarkers, drawStart = drawSegments
            for part in manifest.layers[layer].indices {
                try check()
                let job = jobs[next]
                // A worker stops after its first failure; that part comes first here.
                guard job.layer == layer, job.part == part, let result = prepared[next] else { throw Failure.incomplete }
                next += 1
                // The sequential pass compared each part's first row with the
                // previous part's last before anything later in the part.
                if let previous = previousSegment, let first = result.firstSegment, previous.after(first) { throw Failure.invalidOrder }
                if let previous = previousMarker, let first = result.firstMarker, previous.after(first) { throw Failure.invalidOrder }
                if let failure = result.failure { throw failure }
                previousSegment = result.lastSegment ?? previousSegment
                previousMarker = result.lastMarker ?? previousMarker
                metadata.merge(result.metadata)
                ordinaryBounds = Draw.PrintedBounds.union(ordinaryBounds, result.ordinaryBounds)
                allBounds = Draw.PrintedBounds.union(allBounds, result.allBounds)
                if let chunk = result.segmentFiles {
                    segments.append(Index.Chunk(layer: layer, draw: .init(first: drawSegments, count: result.drawCount),
                                                gpu: chunk.gpu, mapping: chunk.mapping))
                }
                if let run = result.run { markerRuns.append(run) }
                parts.append(Index.Part(layer: layer, part: part, rawSHA256: result.rawSHA256, segments: .init(first: sourceSegments, count: job.segments),
                                        markers: .init(first: sourceMarkers, count: job.markers)))
                sourceSegments += job.segments; sourceMarkers += job.markers; drawSegments += result.drawCount
            }
            layers.append(Index.Layer(segments: .init(first: drawStart, count: drawSegments - drawStart),
                markers: .init(first: markerStart, count: sourceMarkers - markerStart),
                sourceSegments: .init(first: sourceStart, count: sourceSegments - sourceStart),
                sourceMarkers: .init(first: markerStart, count: sourceMarkers - markerStart)))
        }
        // Each part is already stably sorted by the existing preparation code.
        // Merge all runs by layer/playback move/original row, including ties at
        // part boundaries (seam playback shifts its raw move by one).
        var generation = 0
        while markerRuns.count > 1 {
            var next: [URL] = []
            for first in stride(from: 0, to: markerRuns.count, by: mergeFanIn) {
                try check()
                let group = Array(markerRuns[first..<min(first + mergeFanIn, markerRuns.count)])
                if group.count == 1 { next.append(group[0]); continue }
                let output = staging.appendingPathComponent("runs/merge-\(generation)-\(first).bin")
                try merge(group, to: output, check: check)
                for old in group { try fm.removeItem(at: old) }
                next.append(output)
            }
            markerRuns = next; generation += 1
        }
        let markers = try splitMarkers(markerRuns.first, count: sourceMarkers, in: staging, check: check)
        try fm.removeItem(at: staging.appendingPathComponent("runs"))
        let sourceHash = try hashFile(url, check: check)
        guard sourceHash == originalHash else { throw Failure.invalidArchive }
        let after = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        let finalIdentity = try fm.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
        guard after.isRegularFile == true, after.isSymbolicLink != true, finalIdentity == sourceIdentity,
              after.fileSize == attributes.fileSize, after.contentModificationDate == attributes.contentModificationDate else { throw Failure.invalidArchive }
        let values = metadata.result
        let bounds = (ordinaryBounds ?? allBounds).map { Index.Bounds(minimum: [$0.minimum.x, $0.minimum.y, $0.minimum.z], maximum: [$0.maximum.x, $0.maximum.y, $0.maximum.z]) }
        let rangeValues: [Index.RangeValue] = values.ranges.map {
            Index.RangeValue(mode: $0.key.rawValue, low: $0.value.lowerBound, high: $0.value.upperBound)
        }.sorted { $0.mode < $1.mode }
        let firstLines: [Index.FirstLine] = values.firstGcodeLines.map {
            Index.FirstLine(layer: $0.key, line: $0.value)
        }.sorted { $0.layer < $1.layer }
        let displayMetadata = Index.Metadata(ranges: rangeValues, optionTypes: values.optionTypes.sorted(),
            extrusionTools: values.extrusionTools, extrusionRoles: values.extrusionRoles, firstGcodeLines: firstLines)
        let index = Index(schemaVersion: 2, complete: true, revision: revision, sourceArchiveSHA256: sourceHash, layerHeights: heights,
            sourceSegments: sourceSegments, sourceMarkers: sourceMarkers, drawSegments: drawSegments, drawMarkers: sourceMarkers,
            parts: parts, layers: layers, segmentChunks: segments, markerChunks: markers, metadata: displayMetadata, printedBounds: bounds, moveInfo: manifest.move_info)
        let encoded = try JSONEncoder().encode(index)
        guard encoded.count <= 64 << 20 else { throw Failure.incomplete }
        try encoded.write(to: staging.appendingPathComponent("index.json"), options: .withoutOverwriting)
        try check()
        guard !fm.fileExists(atPath: destination.path) else { throw Failure.destinationExists }
        // Same public exclusive-rename primitive as SliceArtifactTransaction:
        // an intervening parallel publisher cannot be replaced by this commit.
        guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            let failure = errno
            if failure == EEXIST || failure == ENOTEMPTY { throw Failure.destinationExists }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure))
        }
        published = true
        return StudioPreparedPreviewChunks(directory: destination, sourceArchive: url, index: index)
    }

    private struct PartJob: Sendable {
        let layer: Int, part: Int, ordinal: Int, segments: Int, markers: Int
        /// Global first source rows, from the manifest counts before this part.
        let sourceFirst: Int, markerFirst: Int
    }
    private struct OrderKey: Sendable {
        let layer: Double, move: Double
        func after(_ next: OrderKey) -> Bool { layer > next.layer || (layer == next.layer && move > next.move) }
    }
    private struct PreparedPart: @unchecked Sendable {
        var segmentFiles: (gpu: Index.File, mapping: Index.File)?
        var run: URL?
        var drawCount = 0, rawSHA256 = ""
        var metadata = Draw.MetadataAccumulator(includeRanges: true)
        var ordinaryBounds: Draw.PrintedBounds?, allBounds: Draw.PrintedBounds?
        var firstSegment: OrderKey?, lastSegment: OrderKey?, firstMarker: OrderKey?, lastMarker: OrderKey?
        var failure: (any Error)?
    }
    /// One archive part, as the sequential pass prepared it: rows checked in
    /// order within the part, converted, its files written under its ordinal.
    private static func preparePart(_ job: PartJob, reader archiveReader: StudioStorageZip, manifest: StudioPreviewDetailManifest,
                                    staging: URL, isCancelled: @escaping @Sendable () -> Bool) -> PreparedPart {
        func check() throws { try Task.checkCancellation(); if isCancelled() { throw CancellationError() } }
        var result = PreparedPart()
        do {
            try check()
            let layer = job.layer, part = job.part, ordinal = job.ordinal
            let sourceFirst = job.sourceFirst, markerFirst = job.markerFirst
            try autoreleasepool {
                guard let bytes = try archiveReader.data("layers/\(layer)/\(part).bin", limit: partLimit) else { throw Failure.incomplete }
                var gcodeLines: [UInt64] = [], markerIdentities: [SIMD2<UInt64>] = []
                gcodeLines.reserveCapacity(job.segments); markerIdentities.reserveCapacity(job.markers)
                var previousSegment: OrderKey?, previousMarker: OrderKey?
                let rows = try StudioPreviewDetailReader.validatedRows(bytes, manifest: manifest, layer: layer, part: part,
                    isCancelled: { isCancelled() || Task.isCancelled }, visitSegment: { row in
                        let key = OrderKey(layer: row[6], move: row[19])
                        if let previousSegment, previousSegment.after(key) { throw Failure.invalidOrder }
                        previousSegment = key
                        if result.firstSegment == nil { result.firstSegment = key }
                        result.metadata.includeSegment(row)
                        Draw.includePrintedBounds(row, ordinary: &result.ordinaryBounds, all: &result.allBounds)
                        gcodeLines.append(UInt64(row[18]))
                    }, visitMarker: { row in
                        let key = OrderKey(layer: row[3], move: row[5])
                        if let previousMarker, previousMarker.after(key) { throw Failure.invalidOrder }
                        previousMarker = key
                        if result.firstMarker == nil { result.firstMarker = key }
                        result.metadata.includeMarker(row); markerIdentities.append(SIMD2(UInt64(row[5]), UInt64(row[6])))
                    })
                result.lastSegment = previousSegment; result.lastMarker = previousMarker
                guard let draw = Draw.prepare(segments: rows.segments, markers: rows.markers, moveInfo: manifest.move_info,
                    isCancelled: { isCancelled() || Task.isCancelled }) else { throw CancellationError() }
                guard draw.markers.count == job.markers else { throw Failure.incomplete }
                if !draw.segments.isEmpty {
                    let gpuName = "segments/\(ordinal).gpu", mapName = "segments/\(ordinal).map"
                    let gpuBytes = draw.segments.withUnsafeBufferPointer { Data(bytes: $0.baseAddress!, count: $0.count * 96) }
                    let gpu = try write(gpuBytes, name: gpuName, in: staging)
                    var mapping = Data(); mapping.reserveCapacity(draw.sourceRows.count * 24)
                    for (position, row) in draw.sourceRows.enumerated() {
                        if position.isMultiple(of: 1024) { try check() }
                        guard let move = draw.sourceMoves[position] else { throw Failure.incomplete }
                        mapping.appendLE(UInt64(sourceFirst + row)); mapping.appendLE(UInt64(move)); mapping.appendLE(gcodeLines[row])
                    }
                    result.segmentFiles = (gpu, try write(mapping, name: mapName, in: staging))
                }
                if !draw.markers.isEmpty {
                    let name = "runs/\(ordinal).bin"
                    var records = Data(); records.reserveCapacity(draw.markers.count * 64)
                    for (position, row) in draw.markerSourceRows.enumerated() {
                        if position.isMultiple(of: 1024) { try check() }
                        var marker = draw.markers[position]
                        Swift.withUnsafeBytes(of: &marker) { records.append(contentsOf: $0) }
                        records.appendLE(UInt64(markerFirst + row)); records.appendLE(markerIdentities[row].x)
                        records.appendLE(markerIdentities[row].y); records.appendLE(UInt64(layer))
                    }
                    _ = try write(records, name: name, in: staging)
                    result.run = staging.appendingPathComponent(name)
                }
                result.drawCount = draw.segments.count
                result.rawSHA256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            }
        } catch { result.failure = error }
        return result
    }

    private static func write(_ data: Data, name: String, in directory: URL) throws -> Index.File {
        try data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        return Index.File(name: name, bytes: data.count, sha256: hash(data))
    }
    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func hashFile(_ url: URL, check: () throws -> Void) throws -> String {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var digest = SHA256()
        while let bytes = try file.read(upToCount: 65_536), !bytes.isEmpty { try check(); digest.update(data: bytes) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct MarkerKey: Comparable {
        let layer: UInt64; let move: UInt64; let row: UInt64
        static func < (a: Self, b: Self) -> Bool {
            if a.layer != b.layer { return a.layer < b.layer }
            if a.move != b.move { return a.move < b.move }
            return a.row < b.row
        }
    }
    private final class RunReader {
        let file: FileHandle
        private var remaining: UInt64
        private var buffer = Data()
        private var cursor = 0
        private(set) var record: Data?
        private(set) var key: MarkerKey?
        init(_ url: URL) throws {
            file = try FileHandle(forReadingFrom: url); remaining = try file.seekToEnd()
            guard remaining.isMultiple(of: 64) else { throw Failure.incomplete }
            try file.seek(toOffset: 0); try advance()
        }
        deinit { try? file.close() }
        func advance() throws {
            if cursor == buffer.count {
                guard remaining > 0 else { record = nil; key = nil; return }
                let count = Int(min(remaining, 65_536))
                buffer = try file.read(upToCount: count) ?? Data(); cursor = 0
                guard buffer.count == count else { throw Failure.incomplete }
                remaining -= UInt64(count)
            }
            let value = buffer.subdata(in: cursor..<(cursor + 64)); cursor += 64
            record = value
            let rawMove = value.le64(40), layer = value.le64(56)
            let type = Float(bitPattern: value.le32(12))
            guard layer < 60_000, type >= 1, type <= 7, type.rounded(.towardZero) == type else { throw Failure.incomplete }
            key = MarkerKey(layer: layer, move: type == 3 && rawMove > 0 ? rawMove - 1 : rawMove, row: value.le64(32))
        }
    }
    private static func merge(_ inputs: [URL], to output: URL, check: () throws -> Void) throws {
        let readers = try inputs.map { try RunReader($0) }
        var heap: [Int] = []
        func less(_ a: Int, _ b: Int) -> Bool { readers[a].key! < readers[b].key! }
        func push(_ item: Int) {
            heap.append(item); var position = heap.count - 1
            while position > 0 {
                let parent = (position - 1) / 2
                guard less(heap[position], heap[parent]) else { break }
                heap.swapAt(position, parent); position = parent
            }
        }
        func pop() -> Int {
            let first = heap[0], last = heap.removeLast()
            if !heap.isEmpty {
                heap[0] = last; var position = 0
                while position * 2 + 1 < heap.count {
                    let left = position * 2 + 1, right = left + 1
                    let child = right < heap.count && less(heap[right], heap[left]) ? right : left
                    guard less(heap[child], heap[position]) else { break }
                    heap.swapAt(child, position); position = child
                }
            }
            return first
        }
        for i in readers.indices where readers[i].record != nil { push(i) }
        try Data().write(to: output, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: output); defer { try? file.close() }
        var pending = Data(); pending.reserveCapacity(65_536)
        var count = 0
        while !heap.isEmpty {
            if count.isMultiple(of: 1024) { try check() }
            let i = pop(); pending.append(readers[i].record!); count += 1
            try readers[i].advance()
            if readers[i].record != nil { push(i) }
            if pending.count == 65_536 { try file.write(contentsOf: pending); pending.removeAll(keepingCapacity: true) }
        }
        if !pending.isEmpty { try file.write(contentsOf: pending) }
        try check()
    }
    private static func splitMarkers(_ input: URL?, count expected: Int, in directory: URL,
                                     check: () throws -> Void) throws -> [Index.Chunk] {
        guard let input else { guard expected == 0 else { throw Failure.incomplete }; return [] }
        let reader = try RunReader(input)
        var chunks: [Index.Chunk] = [], gpu = Data(), mapping = Data()
        var layer: Int?, first = 0, count = 0
        func flush() throws {
            guard count > 0, let layer else { return }
            let ordinal = chunks.count
            chunks.append(Index.Chunk(layer: layer, draw: .init(first: first, count: count),
                gpu: try write(gpu, name: "markers/\(ordinal).gpu", in: directory),
                mapping: try write(mapping, name: "markers/\(ordinal).map", in: directory)))
            first += count; count = 0
            gpu.removeAll(keepingCapacity: true); mapping.removeAll(keepingCapacity: true)
        }
        while let record = reader.record, let key = reader.key {
            if count.isMultiple(of: 1024) { try check() }
            if layer != Int(key.layer) || count == markerChunkLimit { try flush(); layer = Int(key.layer) }
            gpu.append(record.prefix(32)); mapping.append(record.suffix(32)); count += 1
            try reader.advance()
        }
        try flush()
        guard first == expected else { throw Failure.incomplete }
        return chunks
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt64) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
    func le64(_ offset: Int) -> UInt64 { withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) } }
    func le32(_ offset: Int) -> UInt32 { withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) } }
}
