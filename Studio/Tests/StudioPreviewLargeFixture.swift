import Foundation
import CryptoKit
@testable import Studio

/// Generates a real complete >2m archive a part at a time. No test harness
/// array retains millions of rows, GPU records or ZIP payloads.
enum StudioPreviewLargeFixture {
    static let segmentCount = 2_000_001
    struct Result: Sendable {
        let prepared: StudioPreparedPreviewChunks
        let referenceRows: [[Double]], referenceMarkers: [[Double]]
    }
    private struct Raw: Sendable { let archive: URL, heights: [Double], rows: [[Double]], markers: [[Double]] }
    static func prepare(in root: URL, revision: UInt64, segments: Int = StudioPreviewLargeFixture.segmentCount) async throws -> Result {
        let task = Task.detached(priority: .userInitiated) { try archive(in: root, revision: revision, segments: segments) }
        let raw = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        let prepared = try await StudioPreviewChunkPreparation.prepare(archive: raw.archive, heights: raw.heights,
            revision: revision, destination: root.appendingPathComponent("prepared"))
        return Result(prepared: prepared, referenceRows: raw.rows, referenceMarkers: raw.markers)
    }
    private static func archive(in root: URL, revision: UInt64, segments: Int) throws -> Raw {
        guard (1...6_000_000).contains(segments) else { throw StudioSliceOutputError.invalidPreview }
        let url = root.appendingPathComponent("preview-layers.zip")
        var zip = try Writer(url), first = 0, reference: [[Double]] = [], markers: [[Double]] = []
        let heights = (1...((segments + 99_999) / 100_000)).map { Double($0) * 0.2 }, big = 1 << 40
        defer { try? zip.file.close() }
        for layer in heights.indices {
            try Task.checkCancellation()
            let count = min(100_000, segments - first), move = big + first
            let row: [Double] = [-1, 0, heights[layer], 1, 0, heights[layer], Double(layer), layer == heights.count - 1 ? 1 : 0,
                2, 10, 0.12, 0.2, 100, 50, 220, 4, 12, 25, Double(move + 10), Double(move)]
            let point: [Double] = [-1, 0, heights[layer], Double(layer), 3, Double(move + count), Double(move + count + 10)]
            reference.append(row); markers.append(point)
            var bytes = Data(count: 32 + count * 160 + 56)
            bytes.replaceSubrange(0..<8, with: Data("STLPVW01".utf8))
            bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                raw.storeBytes(of: revision.littleEndian, toByteOffset: 8, as: UInt64.self)
                for (offset, value) in [(16, layer), (20, count), (24, 1), (28, heights.count)] {
                    raw.storeBytes(of: UInt32(value).littleEndian, toByteOffset: offset, as: UInt32.self)
                }
                let template = row.map { $0.bitPattern.littleEndian }
                template.withUnsafeBytes { source in
                    for i in 0..<count {
                        let offset = 32 + i * 160
                        raw.baseAddress!.advanced(by: offset).copyMemory(from: source.baseAddress!, byteCount: 160)
                        raw.storeBytes(of: Double(move + i + 10).bitPattern.littleEndian, toByteOffset: offset + 144, as: UInt64.self)
                        raw.storeBytes(of: Double(move + i).bitPattern.littleEndian, toByteOffset: offset + 152, as: UInt64.self)
                    }
                }
                for (column, value) in point.enumerated() {
                    raw.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: 32 + count * 160 + column * 8, as: UInt64.self)
                }
            }
            try zip.add("layers/\(layer)/0.bin", bytes)
            first += count
        }
        let manifest: [String: Any] = ["schema_version": 1, "revision": revision, "layer_z": heights,
            "layers": heights.indices.map { [["segments": min(100_000, segments - $0 * 100_000), "markers": 1]] }]
        try zip.add("manifest.json", JSONSerialization.data(withJSONObject: manifest)); try zip.finish()
        return Raw(archive: url, heights: heights, rows: reference, markers: markers)
    }
    /// An actual native-schema unsampled binary overview derived from the
    /// same exact archive. Used only for below-native-cap admission regression.
    static func binaryOverview(_ fixture: Result) throws -> URL {
        let index = fixture.prepared.index
        guard index.sourceSegments <= StudioSliceOutput.maximumBinarySegments else { throw StudioSliceOutputError.invalidPreview }
        let archive = try StudioStorageZip(url: fixture.prepared.sourceArchive)
        var binary = Data("STOVW001".utf8)
        func integer(_ value: UInt64, bytes: Int) { for i in 0..<bytes { binary.append(UInt8(truncatingIfNeeded: value >> (8 * i))) } }
        integer(index.revision, bytes: 8); integer(UInt64(index.layerHeights.count), bytes: 4)
        integer(UInt64(index.sourceSegments), bytes: 4); integer(UInt64(index.sourceMarkers), bytes: 4); integer(20, bytes: 4)
        for part in index.parts {
            guard let bytes = try archive.data("layers/\(part.layer)/\(part.part).bin", limit: 18_800_032) else { throw StudioSliceOutputError.invalidPreview }
            binary.append(bytes[32..<(32 + part.segments.count * 160)])
        }
        for part in index.parts {
            guard let bytes = try archive.data("layers/\(part.layer)/\(part.part).bin", limit: 18_800_032) else { throw StudioSliceOutputError.invalidPreview }
            binary.append(bytes.suffix(part.markers.count * 56))
        }
        let root = fixture.prepared.sourceArchive.deletingLastPathComponent(), file = root.appendingPathComponent("preview.json")
        try binary.write(to: root.appendingPathComponent("preview-overview.bin"))
        let metadata: [String: Any] = ["schema_version": 1, "revision": index.revision, "layer_z": index.layerHeights,
            "segment_schema": ["x0","y0","z0","x1","y1","z1","layer","tool","role","type","width","height","speed","fan","temperature","flow","layer_time","aux_fan","gcode_line","source_move"],
            "segments": [], "markers": [], "marker_schema": ["x","y","z","layer","type","source_move","gcode_line"],
            "display_only_sampling": false, "binary_overview": ["schema_version": 1, "complete": true, "file": "preview-overview.bin",
                "sha256": SHA256.hash(data: binary).map { String(format: "%02x", $0) }.joined(), "bytes": binary.count,
                "segments": index.sourceSegments, "markers": index.sourceMarkers]]
        try JSONSerialization.data(withJSONObject: metadata).write(to: file)
        return file
    }

    private struct Writer {
        let file: FileHandle
        var directory = Data(), offset: UInt32 = 0, count: UInt16 = 0
        init(_ url: URL) throws { FileManager.default.createFile(atPath: url.path, contents: Data()); file = try FileHandle(forWritingTo: url) }
        mutating func add(_ name: String, _ bytes: Data) throws {
            try autoreleasepool {
                let payload = StudioStorageZip.deflate(bytes) ?? bytes, name = Data(name.utf8), crc = StudioStorageZip.crc32(bytes)
                let method: UInt16 = payload.count < bytes.count ? 8 : 0, body = method == 8 ? payload : bytes
                var header = Data()
                func word(_ v: UInt16) { var v = v.littleEndian; withUnsafeBytes(of: &v) { header.append(contentsOf: $0) } }
                func integer(_ v: UInt32) { var v = v.littleEndian; withUnsafeBytes(of: &v) { header.append(contentsOf: $0) } }
                integer(0x04034b50); word(20); word(0x0800); word(method); word(0); word(0x5821)
                integer(crc); integer(UInt32(body.count)); integer(UInt32(bytes.count)); word(UInt16(name.count)); word(0); header.append(name)
                try file.write(contentsOf: header); try file.write(contentsOf: body)
                header = Data(); integer(0x02014b50); word(20); word(20); word(0x0800); word(method); word(0); word(0x5821)
                integer(crc); integer(UInt32(body.count)); integer(UInt32(bytes.count)); word(UInt16(name.count)); word(0); word(0); word(0); word(0); integer(0); integer(offset); header.append(name)
                directory.append(header); offset += UInt32(30 + name.count + body.count); count += 1
            }
        }
        mutating func finish() throws {
            try file.write(contentsOf: directory)
            var end = Data()
            func word(_ v: UInt16) { var v = v.littleEndian; withUnsafeBytes(of: &v) { end.append(contentsOf: $0) } }
            func integer(_ v: UInt32) { var v = v.littleEndian; withUnsafeBytes(of: &v) { end.append(contentsOf: $0) } }
            integer(0x06054b50); word(0); word(0); word(count); word(count); integer(UInt32(directory.count)); integer(offset); word(0)
            try file.write(contentsOf: end)
        }
    }
    /// Real G-code for the actual model/native/open path, streamed to disk.
    /// Reversals prevent the ordinary straight-run coalescer merging moves.
    static func gcode(_ url: URL, validTemplate: URL) throws {
        // The native-produced template supplies Bambu's actual header and full
        // configuration block; never relax the production G-code validation.
        let template = try String(contentsOf: validTemplate, encoding: .utf8)
        guard let header = template.components(separatedBy: .newlines).first(where: { $0.hasPrefix("; BambuStudio") }),
              let start = template.range(of: "; CONFIG_BLOCK_START"),
              let end = template.range(of: "; CONFIG_BLOCK_END", range: start.lowerBound..<template.endIndex) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let configuration = String(template[start.lowerBound..<end.upperBound])
        FileManager.default.createFile(atPath: url.path, contents: Data())
        let file = try FileHandle(forWritingTo: url); defer { try? file.close() }
        try file.write(contentsOf: Data((header + "\n; generated by BambuStudio\nG90\nM83\nM104 S220\n; FEATURE: Outer wall\n; LAYER_HEIGHT: 0.2\n; LINE_WIDTH: 0.42\nG1 X100 Y100 F6000\n").utf8))
        var first = 0
        for layer in 0..<21 {
            try Task.checkCancellation()
            try file.write(contentsOf: Data("; CHANGE_LAYER\n; Z_HEIGHT:\(Double(layer + 1) * 0.2)\nG1 Z\(Double(layer + 1) * 0.2)\n".utf8))
            let count = min(100_000, segmentCount - first)
            let pair = "G1 X101 Y100 E0.04 F6000\nG1 X100 Y100 E0.04 F6000\n"
            let block = Data(String(repeating: pair, count: 1_000).utf8)
            for _ in 0..<(count / 2_000) { try Task.checkCancellation(); try file.write(contentsOf: block) }
            let remainder = count % 2_000
            try file.write(contentsOf: Data((String(repeating: pair, count: remainder / 2) + (remainder % 2 == 1 ? "G1 X101 Y100 E0.04 F6000\n" : "")).utf8))
            first += count
        }
        try file.write(contentsOf: Data(("\n" + configuration + "\n").utf8))
    }
}
