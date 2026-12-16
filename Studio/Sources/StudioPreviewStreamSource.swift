import Foundation
import CryptoKit

/// The complete Stage-2 cache is validated off main before a renderer can own
/// it. Each later visible batch read is hash checked too; a private accepted
/// archive snapshot owns raw paging. Unread derived chunks are checked at open,
/// then when read, rather than claimed revalidated every frame.
actor StudioPreviewStreamSource {
    enum Failure: LocalizedError {
        case invalidCache, corruptFile
        var errorDescription: String? { "The complete preview cache is missing, damaged or belongs to another result. Reload the plate preview." }
    }
    enum MarkerCutoff: Sendable { case all, none, through(UInt64) }
    struct Plan: Sendable {
        let segments: Range<Int>, top: Int, lowest: Int, markerCutoff: MarkerCutoff
    }
    nonisolated let index: StudioPreviewChunkIndex
    nonisolated let identity = UUID()
    nonisolated let artifact: StudioPreviewChunkArtifact
    private var rawPage: (ordinal: Int, rows: StudioPreviewDetailReader.ValidatedRows)?
    /// A GPU copy made while the preview was prepared, handed to the first
    /// renderer that asks; taking it leaves nothing held here.
    private var preloadedResident: StudioPreviewResidentCopy?
    func setPreloadedResident(_ copy: StudioPreviewResidentCopy?) { preloadedResident = copy }
    func discardPreloadedResident() async { preloadedResident = nil; await discardReusableData(cancelWork: true) }
    func takePreloadedResident() -> StudioPreviewResidentCopy? {
        defer { preloadedResident = nil }
        return preloadedResident
    }
    private(set) var pageReads = 0, largestPageBytes = 0
    private let directory: URL
    private var overview: StudioPreviewMovingOverview?
    private var overviewWork: Task<StudioPreviewMovingOverview, Error>?
    private var overviewEpoch: UInt = 0
    private(set) var overviewBuilds = 0
    var reusablePayloadBytes: Int { gpuCacheBytes + (overview?.bytes ?? 0) }
    private let overviewSegmentBudget: Int, overviewMarkerBudget: Int
    private var recentGPU: [(file: StudioPreviewChunkIndex.File, data: Data)] = []
    private(set) var gpuCacheBytes = 0, gpuCacheHits = 0, gpuFileReads = 0
    private let manifest: StudioPreviewDetailManifest
    private init(_ prepared: StudioPreparedPreviewChunks, manifestHash: String, snapshot: StudioPreviewArchiveSnapshot, overview: StudioPreviewMovingOverview?, segmentBudget: Int, markerBudget: Int) {
        self.overview = overview; overviewBuilds = overview == nil ? 0 : 1; overviewSegmentBudget = segmentBudget; overviewMarkerBudget = markerBudget
        index = prepared.index; directory = prepared.directory.resolvingSymlinksInPath()
        var layers = prepared.index.layers.map { _ in [StudioPreviewDetailManifest.Part]() }
        for part in prepared.index.parts { layers[part.layer].append(.init(segments: part.segments.count, markers: part.markers.count)) }
        manifest = StudioPreviewDetailManifest(schema_version: 1, revision: prepared.index.revision, layer_z: prepared.index.layerHeights, layers: layers)
        artifact = StudioPreviewChunkArtifact(directory: prepared.directory, sourceArchive: prepared.sourceArchive, indexSHA256: manifestHash, sourceSHA256: prepared.index.sourceArchiveSHA256, snapshot: snapshot)
    }

    static func open(_ prepared: StudioPreparedPreviewChunks, snapshot: StudioPreviewArchiveSnapshot? = nil,
                     overviewThreshold: Int = StudioPreviewStreamRenderer.defaultResidentBudget,
                     overviewSegmentBudget: Int = StudioPreviewMovingOverview.segmentBudget,
                     overviewMarkerBudget: Int = StudioPreviewMovingOverview.markerBudget) async throws -> StudioPreviewStreamSource {
        let task = Task.detached(priority: .userInitiated) {
            let index = prepared.index
            let directoryInfo = try prepared.directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard directoryInfo.isDirectory == true, directoryInfo.isSymbolicLink != true,
                  index.complete, index.schemaVersion == 2, !index.layerHeights.isEmpty, index.layerHeights.count <= 60_000,
                  index.layerHeights.allSatisfy(\.isFinite), zip(index.layerHeights, index.layerHeights.dropFirst()).allSatisfy({ $0.0 < $0.1 }),
                  index.layerHeights.count == index.layers.count,
                  index.parts.count <= 60_000, index.segmentChunks.count <= 60_000, index.markerChunks.count <= 60_000,
                  index.drawSegments >= 0, index.drawMarkers >= 0,
                  index.sourceSegments >= index.drawSegments, index.sourceMarkers >= index.drawMarkers,
                  index.sourceSegments <= 6_000_000_000, index.sourceMarkers <= 3_000_000_000 else { throw Failure.invalidCache }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let manifest = try boundedData(prepared.manifestURL, limit: 64 << 20)
            let decoded = try JSONDecoder().decode(StudioPreviewChunkIndex.self, from: manifest)
            guard try encoder.encode(decoded) == encoder.encode(index) else { throw Failure.invalidCache }
            let pinned: StudioPreviewArchiveSnapshot
            do {
                if let snapshot { pinned = try snapshot.verified(orCapture: prepared.sourceArchive, expectedSHA: index.sourceArchiveSHA256) }
                else { pinned = try StudioPreviewArchiveSnapshot.capture(prepared.sourceArchive, expectedSHA: index.sourceArchiveSHA256) }
            } catch is CancellationError { throw CancellationError() }
            catch { throw Failure.corruptFile }
            let residentBytes = index.drawSegments * 96 + index.drawMarkers * 32 + index.markerChunks.reduce(0) { $0 + $1.gpu.bytes + $1.mapping.bytes }
            let needsOverview = residentBytes > overviewThreshold
            var segmentOverview = needsOverview ? try StudioPreviewMovingOverview.Builder(layers: index.layers.map { $0.segments.first..<($0.segments.first + $0.segments.count) }, stride: 96, budget: overviewSegmentBudget) : nil
            var markerOverview = needsOverview ? try StudioPreviewMovingOverview.Builder(layers: index.layers.map { $0.markers.first..<($0.markers.first + $0.markers.count) }, stride: 32, budget: overviewMarkerBudget) : nil
            var names = Set<String>()
            func validate(_ chunks: [StudioPreviewChunkIndex.Chunk], total: Int, stride: Int, mappingStride: Int,
                          maximum: Int, folder: String, layerSpan: (StudioPreviewChunkIndex.Layer) -> StudioPreviewChunkIndex.Span) throws {
                var next = 0
                for chunk in chunks {
                    try Task.checkCancellation()
                    guard index.layers.indices.contains(chunk.layer), chunk.draw.first == next,
                          chunk.draw.count > 0, chunk.draw.count <= maximum, chunk.draw.count <= total - next else { throw Failure.invalidCache }
                    let span = layerSpan(index.layers[chunk.layer])
                    guard chunk.draw.first >= span.first, chunk.draw.count <= span.first + span.count - chunk.draw.first,
                          chunk.gpu.bytes == chunk.draw.count * stride,
                          chunk.mapping.bytes == chunk.draw.count * mappingStride else { throw Failure.invalidCache }
                    for file in [chunk.gpu, chunk.mapping] {
                        guard file.name.hasPrefix(folder + "/"), names.insert(file.name).inserted else { throw Failure.invalidCache }
                    }
                    try autoreleasepool {
                        let gpu = try checkedData(chunk.gpu, directory: prepared.directory, limit: maximum * max(stride, mappingStride))
                        let mapping = try checkedData(chunk.mapping, directory: prepared.directory, limit: maximum * max(stride, mappingStride))
                        let range = chunk.draw.first..<(chunk.draw.first + chunk.draw.count), layer = span.first..<(span.first + span.count)
                        if stride == 96 { try segmentOverview?.append(gpu: gpu, mapping: nil, chunk: range, layer: layer) }
                        else { try markerOverview?.append(gpu: gpu, mapping: mapping, chunk: range, layer: layer) }
                    }
                    next += chunk.draw.count
                }
                guard next == total else { throw Failure.invalidCache }
            }
            var segmentEnd = 0, markerEnd = 0
            for layer in index.layers {
                guard layer.segments.first == segmentEnd, layer.markers.first == markerEnd,
                      layer.segments.count >= 0, layer.markers.count >= 0,
                      layer.segments.count <= index.drawSegments - segmentEnd,
                      layer.markers.count <= index.drawMarkers - markerEnd else { throw Failure.invalidCache }
                segmentEnd += layer.segments.count; markerEnd += layer.markers.count
            }
            guard segmentEnd == index.drawSegments, markerEnd == index.drawMarkers else { throw Failure.invalidCache }
            try validate(index.segmentChunks, total: index.drawSegments, stride: 96, mappingStride: 24, maximum: 100_000,
                folder: "segments", layerSpan: { $0.segments })
            try validate(index.markerChunks, total: index.drawMarkers, stride: 32, mappingStride: 32, maximum: 50_000,
                folder: "markers", layerSpan: { $0.markers })
            var sourceEnd = 0, sourceMarkerEnd = 0, ordinal = 0
            for layer in index.layers.indices {
                try Task.checkCancellation()
                var part = 0
                while ordinal < index.parts.count && index.parts[ordinal].layer == layer {
                    let value = index.parts[ordinal]
                    guard value.part == part, value.rawSHA256.count == 64,
                          value.segments.first == sourceEnd, value.markers.first == sourceMarkerEnd,
                          (0...100_000).contains(value.segments.count), (0...50_000).contains(value.markers.count),
                          value.segments.count <= index.sourceSegments - sourceEnd,
                          value.markers.count <= index.sourceMarkers - sourceMarkerEnd else { throw Failure.invalidCache }
                    sourceEnd += value.segments.count; sourceMarkerEnd += value.markers.count; ordinal += 1; part += 1
                }
                guard part > 0, index.layers[layer].sourceSegments.first + index.layers[layer].sourceSegments.count == sourceEnd,
                      index.layers[layer].sourceMarkers.first + index.layers[layer].sourceMarkers.count == sourceMarkerEnd else { throw Failure.invalidCache }
            }
            guard ordinal == index.parts.count, sourceEnd == index.sourceSegments, sourceMarkerEnd == index.sourceMarkers else { throw Failure.invalidCache }
            try Task.checkCancellation()
            let overview = segmentOverview.flatMap { segments in markerOverview.map { StudioPreviewMovingOverview(segments: segments.finish(), markers: $0.finish()) } }
            return StudioPreviewStreamSource(prepared, manifestHash: SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined(), snapshot: pinned,
                overview: overview, segmentBudget: overviewSegmentBudget, markerBudget: overviewMarkerBudget)
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    func data(_ file: StudioPreviewChunkIndex.File, cancelled: StudioPreviewStreamCancellation, cache: Bool = true) throws -> Data {
        try cancelled.check()
        if let position = recentGPU.firstIndex(where: { $0.file == file }) {
            let hit = recentGPU.remove(at: position); recentGPU.insert(hit, at: 0); gpuCacheHits += 1
            return hit.data
        }
        let bytes = try concurrentData(file, cancelled: cancelled); gpuFileReads += 1
        if cache, bytes.count <= StudioPreviewMovingOverview.chunkBudget {
            while gpuCacheBytes + bytes.count > StudioPreviewMovingOverview.chunkBudget, let oldest = recentGPU.popLast() { gpuCacheBytes -= oldest.data.count }
            recentGPU.insert((file, bytes), at: 0); gpuCacheBytes += bytes.count
        }
        return bytes
    }

    /// Work is shared across camera requests; a superseded frame does not
    /// restart a complete scan. Retirement owns cancellation and acknowledgement.
    func movingOverview(cancelled: StudioPreviewStreamCancellation) async throws -> StudioPreviewMovingOverview {
        try cancelled.check()
        if let overview { return overview }
        let epoch = overviewEpoch
        let task: Task<StudioPreviewMovingOverview, Error>
        if let work = overviewWork { task = work }
        else {
            let index = index, directory = directory, segmentBudget = overviewSegmentBudget, markerBudget = overviewMarkerBudget
            task = Task.detached(priority: .userInitiated) {
                var segments = try StudioPreviewMovingOverview.Builder(layers: index.layers.map { $0.segments.first..<($0.segments.first + $0.segments.count) }, stride: 96, budget: segmentBudget)
                var markers = try StudioPreviewMovingOverview.Builder(layers: index.layers.map { $0.markers.first..<($0.markers.first + $0.markers.count) }, stride: 32, budget: markerBudget)
                for chunk in index.segmentChunks {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        let bytes = try Self.checkedData(chunk.gpu, directory: directory, limit: 100_000 * 96)
                        let layer = index.layers[chunk.layer].segments
                        try segments.append(gpu: bytes, mapping: nil, chunk: chunk.draw.first..<(chunk.draw.first + chunk.draw.count), layer: layer.first..<(layer.first + layer.count))
                    }
                }
                for chunk in index.markerChunks {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        let bytes = try Self.checkedData(chunk.gpu, directory: directory, limit: 50_000 * 32)
                        let mapping = try Self.checkedData(chunk.mapping, directory: directory, limit: 50_000 * 32)
                        let layer = index.layers[chunk.layer].markers
                        try markers.append(gpu: bytes, mapping: mapping, chunk: chunk.draw.first..<(chunk.draw.first + chunk.draw.count), layer: layer.first..<(layer.first + layer.count))
                    }
                }
                return StudioPreviewMovingOverview(segments: segments.finish(), markers: markers.finish())
            }
            overviewBuilds += 1; overviewWork = task
        }
        do {
            let result = try await task.value
            if epoch == overviewEpoch { overview = result; overviewWork = nil }
            try cancelled.check(); return result
        } catch { if epoch == overviewEpoch { overviewWork = nil }; throw error }
    }

    func discardReusableData(cancelWork: Bool = false) async {
        overviewEpoch &+= 1; overview = nil; recentGPU = []; gpuCacheBytes = 0; recentMappings = []
        let task = overviewWork
        if cancelWork { task?.cancel() }
        if let task { _ = await task.result }
        overviewWork = nil; overview = nil; recentGPU = []; gpuCacheBytes = 0
    }
    /// Recently read mapping chunks, already hash-checked. Each move-slider
    /// or Play step reads the same chunk four or five times (planning the cut,
    /// finding the current move, then the renderer's own plan), each read
    /// hashing up to 2.4 MB again.
    private var recentMappings: [(file: StudioPreviewChunkIndex.File, data: Data)] = []
    private func mappingData(_ file: StudioPreviewChunkIndex.File, cancelled: StudioPreviewStreamCancellation) throws -> Data {
        if let index = recentMappings.firstIndex(where: { $0.file == file }) {
            try cancelled.check()
            let hit = recentMappings.remove(at: index); recentMappings.insert(hit, at: 0)
            return hit.data
        }
        let bytes = try data(file, cancelled: cancelled)
        recentMappings.insert((file, bytes), at: 0)
        if recentMappings.count > 4 { recentMappings.removeLast() }
        return bytes
    }
    /// The same checked read, callable from several tasks at once: it touches
    /// only the immutable directory and index (the resident copy reads in parallel).
    nonisolated func concurrentData(_ file: StudioPreviewChunkIndex.File, cancelled: StudioPreviewStreamCancellation) throws -> Data {
        try cancelled.check()
        let bytes = try autoreleasepool {
            try Self.checkedData(file, directory: directory, limit: 100_000 * 96, check: { try cancelled.check() })
        }
        try cancelled.check(); return bytes
    }

    /// `plan` for a whole top layer: index arithmetic only, callable without
    /// a hop to this actor (each frame of a layer drag or camera move plans).
    nonisolated func wholeLayerPlan(top: Int, lowest: Int?) throws -> Plan {
        guard index.layers.indices.contains(top) else { throw Failure.invalidCache }
        let low = min(top, max(0, lowest ?? 0)), layer = index.layers[top].segments
        let end = layer.first + layer.count
        let first = min(index.layers[low].segments.first, end)
        return Plan(segments: first..<end, top: top, lowest: low, markerCutoff: .all)
    }

    func plan(top: Int, lowest: Int?, fraction: Double?, cancelled: StudioPreviewStreamCancellation) throws -> Plan {
        guard let fraction else { return try wholeLayerPlan(top: top, lowest: lowest) }
        guard index.layers.indices.contains(top), fraction.isFinite else { throw Failure.invalidCache }
        let low = min(top, max(0, lowest ?? 0)), layer = index.layers[top].segments
        let partial = min(1, max(0, fraction))
        let end = layer.first + Int((Double(layer.count) * partial).rounded())
        let first = min(index.layers[low].segments.first, end)
        var cutoff = MarkerCutoff.all
        if partial < 1 {
            if end <= layer.first { cutoff = .none }
            else {
                let last = try sourceMove(at: end - 1, cancelled: cancelled)
                if end < layer.first + layer.count, try sourceMove(at: end, cancelled: cancelled) == last {
                    cutoff = last == 0 ? .none : .through(last - 1)
                } else { cutoff = .through(last) }
            }
        }
        return Plan(segments: first..<end, top: top, lowest: low, markerCutoff: cutoff)
    }
    private func sourceMove(at row: Int, cancelled: StudioPreviewStreamCancellation) throws -> UInt64 {
        var low = 0, high = index.segmentChunks.count
        while low < high {
            let middle = (low + high) / 2, span = index.segmentChunks[middle].draw
            if span.first + span.count <= row { low = middle + 1 } else { high = middle }
        }
        guard index.segmentChunks.indices.contains(low) else { throw Failure.invalidCache }
        let chunk = index.segmentChunks[low]
        guard row >= chunk.draw.first else { throw Failure.invalidCache }
        let bytes = try mappingData(chunk.mapping, cancelled: cancelled)
        return bytes.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: (row - chunk.draw.first) * 24 + 8, as: UInt64.self)) }
    }
    nonisolated static func markerCount(_ chunk: StudioPreviewChunkIndex.Chunk, plan: Plan, gpu: Data, mapping: Data) -> Int {
        guard chunk.layer >= plan.lowest, chunk.layer <= plan.top else { return 0 }
        guard chunk.layer == plan.top else { return chunk.draw.count }
        switch plan.markerCutoff {
        case .all: return chunk.draw.count
        case .none: return 0
        case .through(let cutoff):
            return gpu.withUnsafeBytes { points in mapping.withUnsafeBytes { ids in
                var low = 0, high = chunk.draw.count
                while low < high {
                    let middle = (low + high) / 2
                    let raw = UInt64(littleEndian: ids.loadUnaligned(fromByteOffset: middle * 32 + 8, as: UInt64.self))
                    let type = Float(bitPattern: UInt32(littleEndian: points.loadUnaligned(fromByteOffset: middle * 32 + 12, as: UInt32.self)))
                    let order = type == 3 && raw > 0 ? raw - 1 : raw
                    if order <= cutoff { low = middle + 1 } else { high = middle }
                }
                return low
            } }
        }
    }

    static func reopen(_ artifact: StudioPreviewChunkArtifact, heights: [Double], revision: UInt64) async throws -> StudioPreviewStreamSource {
        let worker = Task.detached(priority: .userInitiated) {
            let data = try boundedData(artifact.directory.appendingPathComponent("index.json"), limit: 64 << 20)
            guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == artifact.indexSHA256 else { throw Failure.invalidCache }
            let index = try JSONDecoder().decode(StudioPreviewChunkIndex.self, from: data)
            guard index.layerHeights == heights, index.revision == revision, index.sourceArchiveSHA256 == artifact.sourceSHA256 else { throw Failure.invalidCache }
            return StudioPreparedPreviewChunks(directory: artifact.directory, sourceArchive: artifact.sourceArchive, index: index)
        }
        let prepared = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        return try await open(prepared, snapshot: artifact.snapshot)
    }
    static func rebuild(_ artifact: StudioPreviewChunkArtifact, heights: [Double], revision: UInt64) async throws -> StudioPreviewStreamSource {
        // Retry derives from the private accepted snapshot. A purged snapshot
        // can be recaptured only if the original still matches the expected SHA.
        let worker = Task.detached(priority: .userInitiated) {
            do { return try artifact.snapshot.verified(orCapture: artifact.sourceArchive, expectedSHA: artifact.sourceSHA256) }
            catch is CancellationError { throw CancellationError() }
            catch { throw Failure.corruptFile }
        }
        let pinned = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        let destination = artifact.directory.deletingLastPathComponent().appendingPathComponent("preview-chunks-" + UUID().uuidString)
        let rebuilt = try await StudioPreviewChunkPreparation.prepare(archive: pinned.url, heights: heights,
            revision: revision, destination: destination)
        guard rebuilt.index.sourceArchiveSHA256 == artifact.sourceSHA256 else { throw Failure.corruptFile }
        let prepared = StudioPreparedPreviewChunks(directory: rebuilt.directory, sourceArchive: artifact.sourceArchive, index: rebuilt.index)
        try Task.checkCancellation(); return try await open(prepared, snapshot: pinned)
    }
    func currentMove(top: Int, lowest: Int?, fraction: Double?) throws -> StudioPreviewCurrentMove? {
        guard fraction != nil else { return nil }
        let cancellation = StudioPreviewStreamCancellation()
        let visible = try plan(top: top, lowest: lowest, fraction: fraction, cancelled: cancellation)
        guard let drawRow = visible.segments.last else { return nil }
        var low = 0, high = index.segmentChunks.count
        while low < high {
            let middle = (low + high) / 2, span = index.segmentChunks[middle].draw
            if span.first + span.count <= drawRow { low = middle + 1 } else { high = middle }
        }
        guard index.segmentChunks.indices.contains(low) else { throw Failure.invalidCache }
        let chunk = index.segmentChunks[low], bytes = try mappingData(chunk.mapping, cancelled: cancellation)
        let identity = bytes.withUnsafeBytes { raw -> (UInt64, UInt64, UInt64) in
            let offset = (drawRow - chunk.draw.first) * 24
            return (UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)),
                    UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self)),
                    UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 16, as: UInt64.self)))
        }
        guard identity.0 <= UInt64(Int.max) else { throw Failure.invalidCache }
        let original = Int(identity.0), row = try sourceRow(original)
        guard row[19] == Double(identity.1), row[18] == Double(identity.2) else { throw Failure.invalidCache }
        return StudioPreviewCurrentMove(sourceRow: original, row: row)
    }
    func layerPart(layer: Int, part: Int, ranges: [StudioPreviewColorMode: ClosedRange<Float>]) throws -> (SlicePreview, Int) {
        guard manifest.layers.indices.contains(layer), manifest.layers[layer].indices.contains(part),
              let ordinal = index.parts.firstIndex(where: { $0.layer == layer && $0.part == part }) else { throw Failure.invalidCache }
        let rows = try page(ordinal)
        var preview = SlicePreview(layerHeights: index.layerHeights, segments: rows.segments, sampled: false,
            markers: rows.markers, detailArchive: artifact.sourceArchive, detailRevision: index.revision, rangesOverride: ranges, moveInfo: index.moveInfo)
        preview.sourceRowBase = index.parts[ordinal].segments.first
        try Task.checkCancellation()
        guard preview.isPrepared else { throw CancellationError() }
        return (preview, manifest.layers[layer].count)
    }
    private func sourceRow(_ row: Int) throws -> [Double] {
        guard row >= 0, row < index.sourceSegments else { throw Failure.invalidCache }
        var low = 0, high = index.parts.count
        while low < high {
            let middle = (low + high) / 2, span = index.parts[middle].segments
            if span.first + span.count <= row { low = middle + 1 } else { high = middle }
        }
        guard index.parts.indices.contains(low) else { throw Failure.invalidCache }
        let part = index.parts[low], rows = try page(low)
        guard rows.segments.indices.contains(row - part.segments.first) else { throw Failure.invalidCache }
        return rows.segments[row - part.segments.first]
    }
    private func page(_ ordinal: Int) throws -> StudioPreviewDetailReader.ValidatedRows {
        try Task.checkCancellation()
        if let rawPage, rawPage.ordinal == ordinal { return rawPage.rows }
        // Release the previous page before decoding a replacement. Renderer GPU
        // reads and this one raw page are independently bounded.
        rawPage = nil
        let part = index.parts[ordinal]
        let rows = try autoreleasepool {
            let archive = try StudioStorageZip(url: artifact.snapshot.url)
            guard let bytes = try archive.data("layers/\(part.layer)/\(part.part).bin", limit: 32 + 100_000 * 160 + 50_000 * 56),
                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == part.rawSHA256 else { throw Failure.corruptFile }
            pageReads += 1; largestPageBytes = max(largestPageBytes, bytes.count)
            return try StudioPreviewDetailReader.validatedRows(bytes, manifest: manifest, layer: part.layer, part: part.part)
        }
        try Task.checkCancellation(); rawPage = (ordinal, rows); return rows
    }

    private static func checkedData(_ file: StudioPreviewChunkIndex.File, directory: URL, limit: Int,
                                    check: () throws -> Void = { try Task.checkCancellation() }) throws -> Data {
        guard file.bytes > 0, file.bytes <= limit, !file.name.hasPrefix("/"),
              !file.name.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { throw Failure.invalidCache }
        let url = directory.resolvingSymlinksInPath().appendingPathComponent(file.name)
        guard url.resolvingSymlinksInPath().standardizedFileURL == url.standardizedFileURL else { throw Failure.invalidCache }
        let bytes = try boundedData(url, limit: file.bytes, check: check)
        guard bytes.count == file.bytes, SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == file.sha256 else { throw Failure.corruptFile }
        return bytes
    }
    private static func boundedData(_ url: URL, limit: Int, check: () throws -> Void = { try Task.checkCancellation() }) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize,
              size >= 0, size <= limit else { throw Failure.corruptFile }
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var bytes = Data(); bytes.reserveCapacity(size)
        while let part = try file.read(upToCount: min(65_536, limit - bytes.count + 1)), !part.isEmpty {
            try check(); guard part.count <= limit - bytes.count else { throw Failure.corruptFile }; bytes.append(part)
        }
        try check(); return bytes
    }

}

final class StudioPreviewStreamCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    func check() throws {
        lock.lock(); let stopped = stopped; lock.unlock()
        if stopped || Task.isCancelled { throw CancellationError() }
    }
}
