import SwiftUI

struct StudioPreviewDetailManifest: Decodable, Sendable {
    struct Part: Decodable, Sendable { let segments: Int; let markers: Int }
    let schema_version: Int
    let revision: UInt64
    let layer_z: [Double]
    let layers: [[Part]]
    var move_info: StudioPreviewMoveInfo? = nil
}

enum StudioPreviewDetailReader {
    static func load(url: URL, heights: [Double], revision: UInt64, layer: Int, part: Int, ranges: [StudioPreviewColorMode: ClosedRange<Float>]? = nil) throws -> (SlicePreview, Int) {
        try Task.checkCancellation()
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else { throw StudioProblem.message("Detailed preview is unavailable. Slice the plate again.") }
        let archive = try StudioStorageZip(url: url)
        guard let data = try archive.data("manifest.json", limit: 4 << 20) else { throw StudioProblem.message("Detailed preview is incomplete. Slice the plate again.") }
        let manifest = try JSONDecoder().decode(StudioPreviewDetailManifest.self, from: data)
        guard manifest.schema_version == 1, manifest.revision == revision, manifest.layer_z == heights, heights.count <= 60_000,
              manifest.layers.count == heights.count, manifest.layers.indices.contains(layer),
              manifest.layers[layer].indices.contains(part), manifest.layers.allSatisfy({ !$0.isEmpty && $0.allSatisfy { (0...100_000).contains($0.segments) && (0...50_000).contains($0.markers) } }),
              manifest.layers.reduce(0, { $0 + $1.count }) <= 60_000 else { throw StudioProblem.message("The detailed preview does not match this plate.") }
        let counts = manifest.layers[layer][part]
        guard (0...100_000).contains(counts.segments), (0...50_000).contains(counts.markers),
              let binary = try archive.data("layers/\(layer)/\(part).bin", limit: 32 + 100_000*160 + 50_000*56) else {
            throw StudioProblem.message("This preview section could not be read.")
        }
        var preview = try decode(binary, manifest: manifest, layer: layer, part: part, ranges: ranges)
        preview.sourceRowBase = manifest.layers.prefix(layer).reduce(0) { $0 + $1.reduce(0) { $0 + $1.segments } }
            + manifest.layers[layer].prefix(part).reduce(0) { $0 + $1.segments }
        return (preview, manifest.layers[layer].count)
    }
    static func decode(_ data: Data, manifest: StudioPreviewDetailManifest, layer: Int, part: Int, ranges: [StudioPreviewColorMode: ClosedRange<Float>]? = nil) throws -> SlicePreview {
        let rows = try validatedRows(data, manifest: manifest, layer: layer, part: part)
        return SlicePreview(layerHeights: manifest.layer_z, segments: rows.segments, sampled: false, markers: rows.markers, rangesOverride: ranges, moveInfo: manifest.move_info)
    }
    struct ValidatedRows: Sendable {
        let segments: StudioPreviewRows
        let markers: StudioPreviewRows
    }
    /// A shared bounded decoder. Visitors see only fully checked rows; callers
    /// must keep their aggregate transaction private until every part succeeds.
    static func validatedRows(_ data: Data, manifest: StudioPreviewDetailManifest, layer: Int, part: Int,
                              isCancelled: () -> Bool = { Task.isCancelled },
                              visitSegment: ([Double]) throws -> Void = { _ in },
                              visitMarker: ([Double]) throws -> Void = { _ in }) throws -> ValidatedRows {
        func check() throws { try Task.checkCancellation(); if isCancelled() { throw CancellationError() } }
        try check()
        let invalid = StudioProblem.message("Detailed preview is damaged. Slice the plate again.")
        guard manifest.layers.indices.contains(layer), manifest.layers[layer].indices.contains(part), data.count >= 32,
              data.prefix(8) == Data("STLPVW01".utf8) else { throw invalid }
        let counts = manifest.layers[layer][part]
        guard (0...100_000).contains(counts.segments), (0...50_000).contains(counts.markers),
              data.count == 32 + counts.segments*160 + counts.markers*56 else { throw invalid }
        return try data.withUnsafeBytes { bytes in
            func integer(_ offset: Int, _ count: Int) -> UInt64 {
                var value: UInt64 = 0
                for i in 0..<count { value |= UInt64(bytes[offset+i]) << (8*i) }
                return value
            }
            guard integer(8,8) == manifest.revision, integer(16,4) == UInt64(layer),
                  integer(20,4) == UInt64(counts.segments), integer(24,4) == UInt64(counts.markers),
                  integer(28,4) == UInt64(manifest.layer_z.count) else { throw invalid }
            var cursor = 32
            func row(_ count: Int) -> [Double] {
                defer { cursor += count*8 }
                return (0..<count).map { Double(bitPattern: integer(cursor+$0*8,8)) }
            }
            func exact(_ value: Double, below: Double) -> Bool { value >= 0 && value < below && value.rounded(.towardZero) == value }
            var previousSegment: [Double]?
            for i in 0..<counts.segments {
                if i % 1024 == 0 { try check() }
                let value = row(20)
                guard value.allSatisfy({ $0.isFinite && abs($0) <= Double(Float.greatestFiniteMagnitude) }), value[6] == Double(layer), exact(value[7], below: 256), exact(value[8], below: 22),
                      [8.0,9,10].contains(value[9]), value.dropFirst(10).allSatisfy({ $0 >= 0 }),
                      exact(value[18], below: 9_007_199_254_740_992), exact(value[19], below: 9_007_199_254_740_992),
                      previousSegment.map({ $0[19] <= value[19] }) ?? true else { throw invalid }
                previousSegment = value
                try visitSegment(value)
            }
            for i in 0..<counts.markers {
                if i % 1024 == 0 { try check() }
                let value = row(7)
                guard value.allSatisfy({ $0.isFinite && abs($0) <= Double(Float.greatestFiniteMagnitude) }), value[3] == Double(layer), exact(value[4], below: 8), value[4] >= 1, exact(value[5], below: 9_007_199_254_740_992), exact(value[6], below: 9_007_199_254_740_992) else { throw invalid }
                try visitMarker(value)
            }
            try check()
            let (segments, markers) = StudioPreviewRows.validatedBinary(data, segments: counts.segments, markers: counts.markers)
            return ValidatedRows(segments: segments, markers: markers)
        }
    }
}

@MainActor final class StudioPreviewDetail: ObservableObject {
    @Published var enabled = false
    @Published var part = 0
    @Published private(set) var parts = 0
    @Published private(set) var loading = false
    @Published private(set) var issue: String?
    @Published private var preview: SlicePreview?
    private var owner: UUID?
    private var selectedLayer = -1
    private var loadedPart = -1
    private var generation = UUID()
    func display(overview: SlicePreview?, layer: Int) -> SlicePreview? {
        enabled && owner == overview?.id && selectedLayer == layer && loadedPart == part ? preview ?? overview : overview
    }
    func load(overview: SlicePreview?, layer: Int) async {
        let token = UUID(); generation = token
        // Runs on every layer step: assigning an unchanged @Published value still
        // redraws every observer (the whole workspace), so only real changes.
        if preview != nil { preview = nil }
        owner = nil
        if issue != nil { issue = nil }
        if parts != 0 { parts = 0 }
        if loading { loading = false }
        guard enabled, let overview else { return }
        guard let path = overview.detailArchive, let revision = overview.detailRevision else {
            issue = "Slice this plate again to inspect its full layer detail."; return
        }
        loading = true
        let section = part
        let task = Task.detached(priority: .userInitiated) {
            if let stream = overview.stream { return try await stream.layerPart(layer: layer, part: section, ranges: overview.ranges) }
            return try StudioPreviewDetailReader.load(url: path, heights: overview.layerHeights, revision: revision, layer: layer, part: section, ranges: overview.ranges)
        }
        do {
            let (loaded, count) = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            try Task.checkCancellation()
            guard generation == token, enabled else { return }
            preview = loaded; parts = count; owner = overview.id; selectedLayer = layer; loadedPart = section
        } catch is CancellationError {} catch {
            if generation == token { issue = error.localizedDescription }
        }
        if generation == token { loading = false }
    }
}

enum StudioPreviewDetailPresentation {
    static func showsChip(overview: SlicePreview?, detailEnabled: Bool) -> Bool {
        overview?.sampled == true && !detailEnabled
    }
}

/// The overview is only labelled simplified when the slice really was sampled.
struct StudioPreviewDetailChip: View {
    @ObservedObject var detail: StudioPreviewDetail
    var body: some View {
        Button { detail.enabled = true } label: {
            HStack(spacing: StudioSpace.x8) {
                // Information, not a warning: a neutral glyph.
                StudioSymbol("info.circle", size: 14, relativeTo: .footnote, color: StudioColor.textSecondary)
                Text("Simplified view · Show full detail")
                    .studioFont(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(StudioColor.textPrimary)
            .padding(.horizontal, StudioSpace.x12)
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Capsule())
        }
        .buttonStyle(StudioPressStyle(fill: .control, capsule: true))
        .studioChrome()
        .accessibilityIdentifier("preview.fullDetail")
    }
}

/// Full-detail progress and recovery stay reachable even when loading fails.
struct StudioPreviewDetailControl: View {
    @ObservedObject var detail: StudioPreviewDetail
    let layer: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if detail.enabled {
                if detail.loading { HStack { ProgressView(); Text("Loading layer \(layer + 1)…") } }
                else if let issue = detail.issue { Text(issue).foregroundStyle(StudioColor.warning) }
                else {
                    Text(detail.parts > 1 ? "Layer \(layer + 1) · section \(detail.part + 1) of \(detail.parts)" : "Layer \(layer + 1) · full detail")
                        .foregroundStyle(StudioColor.textSecondary)
                }
                if detail.parts > 1 {
                    HStack {
                        Button("Previous", systemImage: "chevron.left") { detail.part -= 1 }.disabled(detail.part == 0)
                        Spacer()
                        Button("Next", systemImage: "chevron.right") { detail.part += 1 }.disabled(detail.part + 1 == detail.parts)
                    }
                    Text("Large layers are divided into sections to keep the iPad responsive. Each section keeps every move and marker.")
                        .font(.caption).foregroundStyle(StudioColor.textTertiary)
                }
                Button("Back to overview", systemImage: "chevron.left") { detail.enabled = false }
                    .frame(minHeight: StudioSize.minimumTarget)
                    .accessibilityIdentifier("preview.detail.cancel")
            }
        }
        .font(.subheadline)
        .padding(12)
        .studioCard()
    }
}
