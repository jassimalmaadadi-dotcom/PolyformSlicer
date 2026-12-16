import Foundation
import Darwin
import CryptoKit
import XCTest
@testable import Studio

final class StudioPreviewChunksTests: XCTestCase {
    private typealias Draw = StudioPreparedPreviewDraw
    private struct Part { var segments: [[Double]] = []; var markers: [[Double]] = [] }
    private let revision: UInt64 = 7
    private let big = 1 << 40
    private func row(_ x: Double, layer: Int = 0, move: Int, role: Int = 1, width: Double = 0.42) -> [Double] {
        [x, 2, Double(layer + 1) * 0.2, x + 1, 2, Double(layer + 1) * 0.2,
         Double(layer), 0, Double(role), 10, width, 0.2, 60, 50, 220, 4, 12, 25, Double(move + 100), Double(move)]
    }
    private func marker(_ type: Double, move: Int, layer: Int = 0) -> [Double] {
        [1, 2, Double(layer + 1) * 0.2, Double(layer), type, Double(move), Double(move + 100)]
    }
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewChunks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func fixture(_ layers: [[Part]], in root: URL, omit: String? = nil,
                         mutatePart: ((Int, Int, inout Data) -> Void)? = nil,
                         mutateManifest: ((inout Data) -> Void)? = nil) throws -> (URL, [Double], Data) {
        let heights = layers.indices.map { Double($0 + 1) * 0.2 }
        var files: [(name: String, data: Data, deflate: Bool)] = []
        for (layer, parts) in layers.enumerated() {
            for (part, rows) in parts.enumerated() {
                let name = "layers/\(layer)/\(part).bin"
                if name == omit { continue }
                var data = Data("STLPVW01".utf8)
                func integer(_ value: UInt64, bytes: Int) { for i in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (8 * i))) } }
                integer(revision, bytes: 8); integer(UInt64(layer), bytes: 4)
                integer(UInt64(rows.segments.count), bytes: 4); integer(UInt64(rows.markers.count), bytes: 4)
                integer(UInt64(layers.count), bytes: 4)
                for row in rows.segments + rows.markers { for value in row { integer(value.bitPattern, bytes: 8) } }
                mutatePart?(layer, part, &data)
                files.append((name, data, false))
            }
        }
        let manifest: [String: Any] = ["schema_version": 1, "revision": revision, "layer_z": heights,
            "layers": layers.map { $0.map { ["segments": $0.segments.count, "markers": $0.markers.count] } }]
        var manifestData = try JSONSerialization.data(withJSONObject: manifest)
        mutateManifest?(&manifestData)
        files.append(("manifest.json", manifestData, false))
        let bytes = StudioStorageZip.archive(files)
        let archive = root.appendingPathComponent("preview-layers.zip")
        try bytes.write(to: archive)
        return (archive, heights, bytes)
    }
    private func bytes<T>(_ values: [T]) -> Data {
        guard !values.isEmpty else { return Data() }
        return values.withUnsafeBufferPointer { Data(bytes: $0.baseAddress!, count: $0.count * MemoryLayout<T>.stride) }
    }
    private func sha(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    private func u64(_ data: Data, _ offset: Int) -> UInt64 {
        data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
    private func read(_ file: StudioPreviewChunkIndex.File, in directory: URL) throws -> Data {
        let data = try Data(contentsOf: directory.appendingPathComponent(file.name))
        XCTAssertEqual(data.count, file.bytes); XCTAssertEqual(sha(data), file.sha256)
        return data
    }
    private func assertNoPublication(_ destination: URL, in root: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), file: file, line: line)
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(entries.contains { $0.hasSuffix(".partial") }, "Unpublished derived files must be removed", file: file, line: line)
    }

    @MainActor
    func testObjectColorsAndToolInfoSurviveArcSplitsStreamReopenAndDetail() async throws {
        let root = try root()
        let rows = [row(0, move: big), row(1, move: big), row(2, move: big + 1), row(3, move: big + 2)]
        let parts = [[Part(segments: [rows[0]]), Part(segments: Array(rows.dropFirst()))]]
        let info: [String: Any] = ["schema_version": 1, "objects": [[big, big, 400], [big + 2, big + 2, 2]],
                                    "filaments": [["slot": 0, "extruder": 1, "group": 0, "extrusion_s": 9]]]
        let (archive, heights, _) = try fixture(parts, in: root, mutateManifest: { data in
            var manifest = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            manifest["move_info"] = info
            data = try! JSONSerialization.data(withJSONObject: manifest)
        })
        let destination = root.appendingPathComponent("prepared")
        let prepared = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: heights, revision: revision, destination: destination)
        let source = try await StudioPreviewStreamSource.open(prepared)
        let reopened = try await StudioPreviewStreamSource.reopen(source.artifact, heights: heights, revision: revision)
        let preview = SlicePreview(stream: reopened)
        let details = try XCTUnwrap(preview.moveInfo)
        XCTAssertEqual(details.labels, [2, 400])
        XCTAssertTrue(StudioPreviewScheme.available(in: preview, printerModel: nil).contains(.object))
        let resident = SlicePreview(layerHeights: heights, segments: StudioPreviewRows(rows), sampled: false, moveInfo: details)
        let draw = try XCTUnwrap(resident.preparedDraw)
        XCTAssertEqual(draw.segments[0].start.w, draw.segments[1].start.w)
        XCTAssertEqual(draw.segments[2].start.w, Float(StudioPreviewMoveInfo.neutral))
        XCTAssertNotEqual(draw.segments[0].start.w, draw.segments[3].start.w)
        var gpu = Data()
        for chunk in prepared.index.segmentChunks { gpu.append(try read(chunk.gpu, in: destination)) }
        XCTAssertEqual(gpu, bytes(draw.segments))
        let (part, _) = try await reopened.layerPart(layer: 0, part: 1, ranges: [:])
        XCTAssertEqual(part.preparedDraw?.segments.first?.start.w, draw.segments[0].start.w)
        XCTAssertEqual(part.moveInfo?.filament(0)?.extrusion_s, 9)
        let exported = StudioToolpathExportRequest(colorMode: .object, materialPalette: [], preview: preview, layer: 0,
            lowestLayer: nil, hiddenRoles: [], hiddenTools: [], moveFraction: nil, currentMoveRow: nil)
        XCTAssertEqual(exported.objectLabels, [2, 400])
        XCTAssertEqual(exported.palette.count, 3)
        XCTAssertEqual(exported.mode, "object")
        XCTAssertFalse(StudioPreviewScheme.available(in: SlicePreview(layerHeights: heights, segments: rows, sampled: false), printerModel: nil).contains(.object))
    }

    @MainActor
    func testEveryPartMatchesWholePreparationBytesMetadataAndExactTimelineMapping() async throws {
        let root = try self.root()
        let custom = row(-1000, move: big + 1, role: 19, width: 9)
        let firstArc = row(0, move: big + 10), secondArc = row(1, move: big + 10)
        var zeroLength = row(5, move: big + 11); zeroLength[3] = zeroLength[0]
        let zeroWidth = row(6, move: big + 12, role: 5, width: 0)
        let upper = row(2, layer: 1, move: big + 20)
        let parts = [[Part(segments: [custom], markers: [marker(4, move: big + 8)]),
                      Part(segments: [firstArc], markers: [marker(3, move: big + 8)]),
                      Part(segments: [secondArc, zeroLength, zeroWidth], markers: [marker(1, move: big + 9)])],
                     [Part(segments: [upper], markers: [marker(3, move: big + 18, layer: 1)])], [Part()]]
        let (archive, heights, original) = try fixture(parts, in: root)
        let destination = root.appendingPathComponent("prepared")
        let thread = PreparationProbe()
        let prepared = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: heights, revision: revision,
            destination: destination, isCancelled: { thread.observeThread(); return false })
        XCTAssertFalse(thread.sawMainThread, "The public API must not decompress or prepare on MainActor")
        let source = parts.flatMap { $0.flatMap(\.segments) }, markers = parts.flatMap { $0.flatMap(\.markers) }
        let full = try XCTUnwrap(Draw.prepare(segments: source, markers: markers, metadataMode: .complete))
        var actualGPU = Data(), actualMap = Data(), markerGPU = Data(), markerMap = Data()
        for chunk in prepared.index.segmentChunks {
            actualGPU.append(try read(chunk.gpu, in: destination)); actualMap.append(try read(chunk.mapping, in: destination))
        }
        for chunk in prepared.index.markerChunks {
            markerGPU.append(try read(chunk.gpu, in: destination)); markerMap.append(try read(chunk.mapping, in: destination))
        }
        XCTAssertEqual(actualGPU, bytes(full.segments)); XCTAssertEqual(markerGPU, bytes(full.markers))
        XCTAssertEqual(actualMap.count, full.segments.count * 24); XCTAssertEqual(markerMap.count, full.markers.count * 32)
        for (i, rowIndex) in full.sourceRows.enumerated() {
            XCTAssertEqual(u64(actualMap, i * 24), UInt64(rowIndex))
            XCTAssertEqual(u64(actualMap, i * 24 + 8), UInt64(source[rowIndex][19]))
            XCTAssertEqual(u64(actualMap, i * 24 + 16), UInt64(source[rowIndex][18]))
        }
        for (i, rowIndex) in full.markerSourceRows.enumerated() {
            XCTAssertEqual(u64(markerMap, i * 32), UInt64(rowIndex))
            XCTAssertEqual(u64(markerMap, i * 32 + 8), UInt64(markers[rowIndex][5]))
            XCTAssertEqual(u64(markerMap, i * 32 + 16), UInt64(markers[rowIndex][6]))
            XCTAssertEqual(u64(markerMap, i * 32 + 24), UInt64(markers[rowIndex][3]))
        }
        XCTAssertEqual(Array(full.markerSourceRows.prefix(3)), [1, 0, 2], "Seam playback must reorder a tie across source-part boundaries")
        let metadata = try XCTUnwrap(full.previewMetadata)
        let ranges = Dictionary(uniqueKeysWithValues: prepared.index.metadata.ranges.map { (StudioPreviewColorMode(rawValue: $0.mode)!, $0.low...$0.high) })
        XCTAssertEqual(ranges, metadata.ranges); XCTAssertEqual(prepared.index.metadata.optionTypes, metadata.optionTypes.sorted())
        XCTAssertEqual(prepared.index.metadata.extrusionTools, metadata.extrusionTools)
        XCTAssertEqual(prepared.index.metadata.extrusionRoles, metadata.extrusionRoles)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: prepared.index.metadata.firstGcodeLines.map { ($0.layer, $0.line) }), metadata.firstGcodeLines)
        let bounds = try XCTUnwrap(full.printedBounds), actualBounds = try XCTUnwrap(prepared.index.printedBounds)
        XCTAssertEqual(actualBounds.minimum, [bounds.minimum.x, bounds.minimum.y, bounds.minimum.z])
        XCTAssertEqual(actualBounds.maximum, [bounds.maximum.x, bounds.maximum.y, bounds.maximum.z])
        XCTAssertGreaterThan(actualBounds.minimum[0], -1, "A custom-only early part must not expand the full model's ordinary bounds")
        XCTAssertEqual(prepared.index.sourceSegments, 6); XCTAssertEqual(prepared.index.drawSegments, 4)
        XCTAssertEqual(prepared.index.layers[0].segments, .init(first: 0, count: 3))
        XCTAssertEqual(prepared.index.layers[1].segments, .init(first: 3, count: 1))
        XCTAssertEqual(prepared.index.layers[2].segments, .init(first: 4, count: 0))
        XCTAssertEqual(prepared.index.layers[0].markers, .init(first: 0, count: 3))
        XCTAssertEqual(prepared.index.parts[2].segments, .init(first: 2, count: 3))
        XCTAssertEqual(prepared.index.sourceArchiveSHA256, sha(original))
        XCTAssertEqual(try Data(contentsOf: archive), original)
        let decoded = try JSONDecoder().decode(StudioPreviewChunkIndex.self, from: Data(contentsOf: prepared.manifestURL))
        XCTAssertTrue(decoded.complete); XCTAssertEqual(decoded.drawSegments, 4); XCTAssertEqual(decoded.drawMarkers, 4); XCTAssertEqual(decoded.layerHeights, heights)
    }

    func testMarkerMergeRemainsExactAcrossMoreThanOneFanInLevel() async throws {
        let root = try self.root()
        let parts = (0..<33).map { Part(markers: [marker($0.isMultiple(of: 2) ? 4 : 3, move: big)]) }
        let (archive, heights, _) = try fixture([parts], in: root)
        let output = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: heights, revision: revision,
            destination: root.appendingPathComponent("prepared"))
        let full = try XCTUnwrap(Draw.prepare(segments: [], markers: parts.flatMap(\.markers)))
        var gpu = Data(), mapping = Data()
        for chunk in output.index.markerChunks { gpu.append(try read(chunk.gpu, in: output.directory)); mapping.append(try read(chunk.mapping, in: output.directory)) }
        XCTAssertEqual(gpu, bytes(full.markers))
        for (i, row) in full.markerSourceRows.enumerated() { XCTAssertEqual(u64(mapping, i * 32), UInt64(row)) }
        XCTAssertEqual(output.index.drawMarkers, 33); XCTAssertEqual(output.index.drawSegments, 0)
    }

    func testMissingLatePartInvalidHeaderDomainAndCrossPartOrderNeverPublish() async throws {
        for variant in 0..<6 {
            let root = try self.root()
            var later = row(2, move: big + 2)
            if variant == 2 { later[7] = 256 }
            if variant == 3 { later[19] = Double(big - 1) }
            var parts = [[Part(segments: [row(0, move: big)]), Part(segments: [later])]]
            if variant == 5 {
                parts[0][0].markers = [marker(4, move: big + 2)]
                parts[0][1].markers = [marker(3, move: big - 1)]
            }
            let (archive, heights, _) = try fixture(parts, in: root,
                omit: variant == 0 ? "layers/0/1.bin" : nil, mutatePart: { _, part, data in
                    if variant == 1 && part == 1 { data[8] ^= 1 }
                })
            if variant == 4 {
                var data = try Data(contentsOf: archive)
                let first = try XCTUnwrap(data.range(of: Data("STLPVW01".utf8)))
                let second = try XCTUnwrap(data.range(of: Data("STLPVW01".utf8), in: first.upperBound..<data.endIndex))
                data[second.lowerBound + 32] ^= 1 // preserve directory CRC to exercise the existing CRC check
                try data.write(to: archive)
            }
            let before = try Data(contentsOf: archive), destination = root.appendingPathComponent("prepared")
            do {
                _ = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: heights, revision: revision, destination: destination)
                XCTFail("Malformed late part \(variant) must not become a complete cache")
            } catch {}
            try assertNoPublication(destination, in: root)
            XCTAssertEqual(try Data(contentsOf: archive), before)
        }
    }

    func testFractionalRevisionSpellingCannotBindAnArchiveToThisRevision() async throws {
        let root = try self.root()
        let (archive, heights, _) = try fixture([[Part(segments: [row(0, move: big)])]], in: root,
            mutateManifest: { data in
                data = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"revision\":7", with: "\"revision\":7.0000000000000001").utf8)
            })
        let destination = root.appendingPathComponent("prepared")
        do {
            _ = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: heights, revision: revision, destination: destination)
            XCTFail("A lexically fractional revision must not round into the expected integer")
        } catch {}
        try assertNoPublication(destination, in: root)
    }

    func testInPlaceChangeToAnAlreadyDecodedPartCannotPassWithRestoredFileMetadata() async throws {
        let root = try self.root()
        let (archive, heights, bytes) = try fixture([[Part(segments: [row(0, move: big)]), Part(segments: [row(1, move: big + 1)])]], in: root)
        let first = try XCTUnwrap(bytes.range(of: Data("STLPVW01".utf8)))
        let attributes = try FileManager.default.attributesOfItem(atPath: archive.path)
        var beforeStat = stat()
        XCTAssertEqual(lstat(archive.path, &beforeStat), 0)
        let originalAccess = beforeStat.st_atimespec, originalModified = beforeStat.st_mtimespec
        let probe = MutationProbe(), destination = root.appendingPathComponent("prepared")
        do {
            _ = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: heights, revision: revision,
                destination: destination, isCancelled: {
                    let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
                    if entries.contains(where: { $0.lastPathComponent.hasSuffix(".partial") &&
                        FileManager.default.fileExists(atPath: $0.appendingPathComponent("segments/0.map").path) }) {
                        probe.once {
                            let file = try FileHandle(forWritingTo: archive)
                            defer { try? file.close() }
                            try file.seek(toOffset: UInt64(first.lowerBound + 32))
                            try file.write(contentsOf: Data([bytes[first.lowerBound + 32] ^ 1]))
                            var times = [originalAccess, originalModified]
                            guard futimens(file.fileDescriptor, &times) == 0 else { throw POSIXError(.EIO) }
                            try file.close()
                        }
                    }
                    return false
                })
            XCTFail("A changed already-decoded source part cannot be published as one coherent snapshot")
        } catch {}
        XCTAssertTrue(probe.succeeded)
        let after = try FileManager.default.attributesOfItem(atPath: archive.path)
        XCTAssertEqual(after[.systemFileNumber] as? NSNumber, attributes[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(after[.size] as? NSNumber, attributes[.size] as? NSNumber)
        var afterStat = stat()
        XCTAssertEqual(lstat(archive.path, &afterStat), 0)
        XCTAssertEqual(afterStat.st_mtimespec.tv_sec, originalModified.tv_sec)
        XCTAssertEqual(afterStat.st_mtimespec.tv_nsec, originalModified.tv_nsec)
        XCTAssertNotEqual(try Data(contentsOf: archive), bytes)
        try assertNoPublication(destination, in: root)
    }

    func testConcurrentPreparationHasOneExclusiveCompletePublisher() async throws {
        let root = try self.root()
        let parts = (0..<33).map { Part(segments: [row(Double($0), move: big + $0)], markers: [marker(3, move: big + $0)]) }
        let (archive, heights, _) = try fixture([parts], in: root)
        let destination = root.appendingPathComponent("prepared"), revision = self.revision
        let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        _ = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: heights, revision: revision, destination: destination)
                        return true
                    } catch StudioPreviewChunkPreparation.Failure.destinationExists { return false }
                    catch { XCTFail("Unexpected concurrent preparation error: \(error)"); return false }
                }
            }
            var values: [Bool] = []
            for await value in group { values.append(value) }
            return values
        }
        XCTAssertEqual(results.filter { $0 }.count, 1)
        let index = try JSONDecoder().decode(StudioPreviewChunkIndex.self, from: Data(contentsOf: destination.appendingPathComponent("index.json")))
        XCTAssertTrue(index.complete); XCTAssertEqual(index.drawSegments, 33); XCTAssertEqual(index.drawMarkers, 33)
        for chunk in index.segmentChunks + index.markerChunks {
            _ = try read(chunk.gpu, in: destination); _ = try read(chunk.mapping, in: destination)
        }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".partial") })
    }

    func testLateCancellationCleansOnlyUnpublishedDerivedFilesAndExistingDestinationIsKept() async throws {
        let root = try self.root()
        let (archive, heights, original) = try fixture([[Part(segments: [row(0, move: big)]), Part(segments: [row(1, move: big + 1)])]], in: root)
        let destination = root.appendingPathComponent("prepared"), probe = PreparationProbe()
        do {
            _ = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: heights, revision: revision,
                destination: destination, isCancelled: {
                    let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
                    let wroteFirst = entries.contains { $0.lastPathComponent.hasSuffix(".partial") &&
                        FileManager.default.fileExists(atPath: $0.appendingPathComponent("segments/0.map").path) }
                    if wroteFirst { probe.markCancelled() }
                    return wroteFirst
                })
            XCTFail("Cancellation after writing the first part must not publish a partial cache")
        } catch is CancellationError {} catch { XCTFail("Expected cancellation, got \(error)") }
        XCTAssertTrue(probe.cancelledAfterFirstPart)
        try assertNoPublication(destination, in: root)
        XCTAssertEqual(try Data(contentsOf: archive), original)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let sentinel = destination.appendingPathComponent("keep")
        try Data("existing".utf8).write(to: sentinel)
        do {
            _ = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: heights, revision: revision, destination: destination)
            XCTFail("Existing cache destination cannot be overwritten")
        } catch StudioPreviewChunkPreparation.Failure.destinationExists {} catch { XCTFail("Unexpected error \(error)") }
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("existing".utf8))
    }
}

private final class PreparationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var main = false, cancelled = false
    var sawMainThread: Bool { lock.lock(); defer { lock.unlock() }; return main }
    var cancelledAfterFirstPart: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func observeThread() { lock.lock(); main = main || Thread.isMainThread; lock.unlock() }
    func markCancelled() { lock.lock(); cancelled = true; lock.unlock() }
}

private final class MutationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var attempted = false, success = false
    var succeeded: Bool { lock.lock(); defer { lock.unlock() }; return success }
    func once(_ body: () throws -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !attempted else { return }
        attempted = true
        do { try body(); success = true } catch { success = false }
    }
}
