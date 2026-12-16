import Foundation
import Metal
import simd

/// Lightweight inactive-plate ownership. The trusted index hash is captured
/// only after complete preparation/validation; reopening never trusts edited JSON.
struct StudioPreviewChunkArtifact: Sendable {
    let directory: URL, sourceArchive: URL, indexSHA256: String, sourceSHA256: String
    let snapshot: StudioPreviewArchiveSnapshot
}
struct StudioPreviewCurrentMove: Equatable, Sendable {
    let sourceRow: Int
    let row: [Double]
    var end: SIMD3<Float> { SIMD3(Float(row[3]), Float(row[4]), Float(row[5])) }
}

extension SlicePreview {
    func currentMove(top: Int, lowest: Int?, fraction: Double?) async throws -> StudioPreviewCurrentMove? {
        try Task.checkCancellation()
        guard !layerHeights.isEmpty else { return nil }
        let top = max(0, min(top, layerHeights.count - 1))
        if let stream { return try await stream.currentMove(top: top, lowest: lowest, fraction: fraction) }
        guard fraction != nil, let resident, let draw = resident.draw,
              let position = StudioPreviewDraw.currentMoveIndex(layers: draw.layers, top: top, lowest: lowest, moveFraction: fraction),
              draw.sourceRows.indices.contains(position) else { return nil }
        let original = draw.sourceRows[position]
        guard resident.segments.indices.contains(original) else { throw StudioSliceOutputError.invalidPreview }
        return StudioPreviewCurrentMove(sourceRow: sourceRowBase + original, row: resident.segments[original])
    }
}

/// Bound each resident command, independently of the native binary file cap.
/// The exact disk path preserves every source row; this is not a display cap.
/// A missing complete archive fails explicitly rather than reverting to one
/// oversized resident command or a sampled prefix.
enum StudioPreviewPreparation {
    static let maximumResidentSegments = 100_000
    static let maximumResidentMarkers = 50_000
    static func requiresChunks(segments: Int, markers: Int, sampled: Bool, reduceForUITest: Bool = false) -> Bool {
        segments > maximumResidentSegments || markers > maximumResidentMarkers || (sampled && !reduceForUITest)
    }
    static func prepare(_ loaded: StudioSliceOutput, detail: URL?, artifact: StudioPreviewChunkArtifact? = nil,
                        reduceForUITest: Bool = false, preloadGPU: Bool = false) async throws -> SlicePreview {
        try Task.checkCancellation()
        if artifact != nil || requiresChunks(segments: loaded.segments.count, markers: loaded.markers.count,
                                             sampled: loaded.sampled, reduceForUITest: reduceForUITest) {
            guard let detail else { throw StudioSliceOutputError.invalidPreview }
            let source: StudioPreviewStreamSource
            if let artifact {
                guard artifact.sourceArchive.standardizedFileURL == detail.standardizedFileURL else { throw StudioSliceOutputError.invalidPreview }
                source = try await StudioPreviewStreamSource.reopen(artifact, heights: loaded.layerHeights, revision: loaded.revision)
            } else {
                let destination = detail.deletingLastPathComponent().appendingPathComponent("preview-chunks-" + UUID().uuidString, isDirectory: true)
                let chunks = try await StudioPreviewChunkPreparation.prepare(archive: detail, heights: loaded.layerHeights,
                    revision: loaded.revision, destination: destination)
                source = try await StudioPreviewStreamSource.open(chunks)
            }
            try Task.checkCancellation()
            // The preview about to be shown gets its GPU copy now, while the
            // slice is still in progress on screen, instead of on its first frame.
            if preloadGPU, let device = MTLCreateSystemDefaultDevice(),
               let copy = try? await StudioPreviewStreamRenderer.makeResidentCopy(of: source, device: device,
                   budget: StudioPreviewStreamRenderer.defaultResidentBudget, cancelled: StudioPreviewStreamCancellation()) {
                try Task.checkCancellation()
                await source.setPreloadedResident(copy)
            }
            return SlicePreview(stream: source)
        }
        let worker = Task.detached(priority: .userInitiated) {
            let segments = reduceForUITest ? StudioPreviewRows(loaded.segments.enumerated().compactMap { $0.offset.isMultiple(of: 4) ? $0.element : nil }) : loaded.segments
            return SlicePreview(layerHeights: loaded.layerHeights, segments: segments, sampled: loaded.sampled || reduceForUITest,
                markers: loaded.markers, detailArchive: detail, detailRevision: loaded.revision, moveInfo: loaded.moveInfo)
        }
        let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard result.isPrepared else { throw CancellationError() }
        return result
    }
}
