import Foundation
import CryptoKit
import Darwin
import XCTest
@testable import Studio

/// The one-core preview chunk preparation exactly as shipped through build 65,
/// kept only to prove the parallel version writes byte-identical output.

enum StudioPreviewChunkPreparationSequentialReference {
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
            try prepareOffMain(archive: archive, heights: heights, revision: revision,
                               destination: destination, isCancelled: isCancelled)
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    private static func prepareOffMain(archive url: URL, heights: [Double], revision: UInt64, destination: URL,
                                       isCancelled: () -> Bool) throws -> StudioPreparedPreviewChunks {
        func check() throws { try Task.checkCancellation(); if isCancelled() { throw CancellationError() } }
        try check()
        guard !Thread.isMainThread, MemoryLayout<Draw.Segment>.stride == 96,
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
        var metadata = Draw.MetadataAccumulator(includeRanges: true)
        var ordinaryBounds: Draw.PrintedBounds?, allBounds: Draw.PrintedBounds?
        var sourceSegments = 0, sourceMarkers = 0, drawSegments = 0
        var previousSegment: (layer: Double, move: Double)?, previousMarker: (layer: Double, move: Double)?
        var parts: [Index.Part] = [], layers: [Index.Layer] = [], segments: [Index.Chunk] = []
        var markerRuns: [URL] = []
        for layer in manifest.layers.indices {
            let sourceStart = sourceSegments, markerStart = sourceMarkers, drawStart = drawSegments
            for part in manifest.layers[layer].indices {
                try check()
                let counts = manifest.layers[layer][part]
                guard (0...100_000).contains(counts.segments), (0...50_000).contains(counts.markers) else { throw Failure.invalidArchive }
                let sourceFirst = sourceSegments, markerFirst = sourceMarkers, drawFirst = drawSegments
                let ordinal = parts.count
                let result: (Index.Chunk?, URL?, Int, String) = try autoreleasepool {
                    guard let bytes = try archiveReader.data("layers/\(layer)/\(part).bin", limit: partLimit) else { throw Failure.incomplete }
                    var gcodeLines: [UInt64] = [], markerIdentities: [SIMD2<UInt64>] = []
                    gcodeLines.reserveCapacity(counts.segments); markerIdentities.reserveCapacity(counts.markers)
                    let rows = try StudioPreviewDetailReader.validatedRows(bytes, manifest: manifest, layer: layer, part: part,
                        isCancelled: { isCancelled() || Task.isCancelled }, visitSegment: { row in
                            if let previousSegment, previousSegment.layer > row[6] ||
                                (previousSegment.layer == row[6] && previousSegment.move > row[19]) { throw Failure.invalidOrder }
                            previousSegment = (row[6], row[19])
                            metadata.includeSegment(row)
                            Draw.includePrintedBounds(row, ordinary: &ordinaryBounds, all: &allBounds)
                            gcodeLines.append(UInt64(row[18]))
                        }, visitMarker: { row in
                            if let previousMarker, previousMarker.layer > row[3] ||
                                (previousMarker.layer == row[3] && previousMarker.move > row[5]) { throw Failure.invalidOrder }
                            previousMarker = (row[3], row[5])
                            metadata.includeMarker(row); markerIdentities.append(SIMD2(UInt64(row[5]), UInt64(row[6])))
                        })
                    guard let draw = Draw.prepare(segments: rows.segments, markers: rows.markers,
                        isCancelled: { isCancelled() || Task.isCancelled }) else { throw CancellationError() }
                    guard draw.markers.count == counts.markers else { throw Failure.incomplete }
                    var segmentChunk: Index.Chunk?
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
                        segmentChunk = Index.Chunk(layer: layer, draw: .init(first: drawFirst, count: draw.segments.count),
                            gpu: gpu, mapping: try write(mapping, name: mapName, in: staging))
                    }
                    var run: URL?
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
                        run = staging.appendingPathComponent(name)
                    }
                    return (segmentChunk, run, draw.segments.count, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
                }
                if let chunk = result.0 { segments.append(chunk) }
                if let run = result.1 { markerRuns.append(run) }
                parts.append(Index.Part(layer: layer, part: part, rawSHA256: result.3, segments: .init(first: sourceFirst, count: counts.segments),
                                        markers: .init(first: markerFirst, count: counts.markers)))
                sourceSegments += counts.segments; sourceMarkers += counts.markers; drawSegments += result.2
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
            parts: parts, layers: layers, segmentChunks: segments, markerChunks: markers, metadata: displayMetadata, printedBounds: bounds)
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


final class StudioPreviewChunkParallelEquivalenceTests: XCTestCase {
    private func files(in directory: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey])!
        for case let url as URL in enumerator where (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
            result[String(url.path.dropFirst(directory.path.count))] = try Data(contentsOf: url)
        }
        return result
    }
    private func assertSameOutput(archive: URL, prepared: StudioPreparedPreviewChunks? = nil,
                                  file: StaticString = #filePath, line: UInt = #line) async throws {
        let reader = try StudioStorageZip(url: archive)
        let manifest = try JSONDecoder().decode(StudioPreviewDetailManifest.self,
                                                from: try XCTUnwrap(reader.data("manifest.json", limit: 4 << 20)))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chunk-equivalence-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let parallel: StudioPreparedPreviewChunks
        if let prepared {
            parallel = prepared
        } else {
            parallel = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: manifest.layer_z,
                revision: manifest.revision, destination: root.appendingPathComponent("parallel"))
        }
        let sequential = try await StudioPreviewChunkPreparationSequentialReference.prepare(archive: archive, heights: manifest.layer_z,
            revision: manifest.revision, destination: root.appendingPathComponent("sequential"))
        let a = try files(in: parallel.directory), b = try files(in: sequential.directory)
        XCTAssertEqual(Set(a.keys), Set(b.keys), file: file, line: line)
        XCTAssertGreaterThan(a.count, 3, file: file, line: line)
        // JSONEncoder's key order is unspecified (it can differ between two runs
        // of the same code), so the index compares as decoded JSON.
        let index = try XCTUnwrap(a["/index.json"]), referenceIndex = try XCTUnwrap(b["/index.json"])
        XCTAssertEqual(try JSONSerialization.jsonObject(with: index) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: referenceIndex) as? NSDictionary, file: file, line: line)
        XCTAssertEqual(index.count, referenceIndex.count, file: file, line: line)
        for (name, bytes) in a where name != "/index.json" && b[name] != bytes {
            let other = b[name] ?? Data()
            let first = (0..<min(bytes.count, other.count)).first { bytes[bytes.startIndex + $0] != other[other.startIndex + $0] } ?? min(bytes.count, other.count)
            func around(_ data: Data) -> String { String(decoding: data[max(0, first - 120)..<min(data.count, first + 120)], as: UTF8.self) }
            XCTFail("Differs: \(name) at \(first) of \(bytes.count)/\(other.count)\nparallel:   \(around(bytes))\nsequential: \(around(other))",
                    file: file, line: line)
        }
        XCTAssertEqual(parallel.index.drawSegments, sequential.index.drawSegments, file: file, line: line)
    }

    /// A >2 m-segment archive of many full parts.
    func testParallelPreparationMatchesTheSequentialPassOnALargeArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chunk-large-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await StudioPreviewLargeFixture.prepare(in: root, revision: 77)
        XCTAssertEqual(fixture.prepared.index.drawSegments, StudioPreviewLargeFixture.segmentCount)
        try await assertSameOutput(archive: fixture.prepared.sourceArchive, prepared: fixture.prepared)
    }

    /// The owner's real 863-layer Pumpkin+bowl preview (simulator, when present).
    func testParallelPreparationMatchesTheSequentialPassOnARealSlice() async throws {
        guard let path = ProcessInfo.processInfo.environment["STUDIO_TEST_LARGE_PREVIEW_ARCHIVE"],
              !path.isEmpty, FileManager.default.fileExists(atPath: path) else { throw XCTSkip("Real slice archive not staged") }
        let archive = URL(fileURLWithPath: path)
        try await assertSameOutput(archive: archive)
    }
}
