import Darwin
import XCTest
import Foundation
import simd
@testable import Studio

final class StudioPreviewPreparationTests: XCTestCase {
    private typealias Draw = StudioPreparedPreviewDraw

    private static func row(_ x: Double, layer: Double = 0, move: Int = 1,
                            role: Double = 1, tool: Double = 0, type: Double = 10, columns: Int = 20) -> [Double] {
        Array([x, 1, 0.2, x + 1, 2, 0.2, layer, tool, role, type, 0.42, 0.2,
               60, 50, 220, 4, 12, 25, Double(move + 100), Double(move)].prefix(columns))
    }

    private static func marker(_ x: Double, layer: Double = 0, type: Double = 3, move: Int? = 1) -> [Double] {
        let position = [x, 2, 0.2, layer, type]
        return move.map { position + [Double($0), Double($0 + 100)] } ?? position
    }

    func testPreparedArraysMatchPreviousRendererAcrossTimelineArcTiesAndInvalidRows() throws {
        var source = [Self.row(1, layer: 1, move: 3), Self.row(2, move: 20),
                      Self.row(3, move: 10, role: 3, tool: 2), Self.row(4, move: 10, role: 3, tool: 2),
                      Self.row(5, move: 15, type: 8), Self.row(6, move: 12, type: 9), Self.row(7, move: 9, role: 19)]
        var nonfinite = Self.row(8); nonfinite[0] = .nan
        var zeroLength = Self.row(9); zeroLength[3] = zeroLength[0]; zeroLength[4] = zeroLength[1]
        var zeroWidth = Self.row(10); zeroWidth[10] = 0
        var badRole = Self.row(11); badRole[8] = Double(Int32.max)
        source += [[1, 2, 3], nonfinite, zeroLength, zeroWidth, badRole, Self.row(12, layer: -1), Self.row(13, type: 5)]
        let markers = [Self.marker(1, layer: 1, move: 3), Self.marker(2, type: 1, move: 15),
                       Self.marker(3, type: 3, move: 11), Self.marker(4, type: 4, move: 12), [.nan, 0, 0.2, 0, 3]]
        let prepared = try XCTUnwrap(Draw.prepare(segments: source, markers: markers))
        compare(prepared, Self.reference(segments: source, markers: markers))
        XCTAssertEqual(prepared.sourceRows, [6, 2, 3, 5, 4, 1, 0])
        XCTAssertEqual(prepared.sourceMoves, [9, 10, 10, 12, 15, 20, 3])
        XCTAssertFalse(prepared.segmentsAlreadyOrdered)
        XCTAssertFalse(prepared.markersAlreadyOrdered)
        XCTAssertEqual(prepared.segments[3].info.x, 0, "Wipes retain the travel pass and no bead width")
        XCTAssertEqual(prepared.segments[4].info.z, 0)
    }

    func testNativeChronologicalInputAndArcPiecesSkipThePermutation() throws {
        let source = [Self.row(0, move: 1), Self.row(1, move: 1), Self.row(2, move: 2, type: 8),
                      Self.row(3, layer: 1, move: 3)]
        let markers = [Self.marker(0, move: 2), Self.marker(1, layer: 1, type: 1, move: 3)]
        let prepared = try XCTUnwrap(Draw.prepare(segments: source, markers: markers))
        XCTAssertTrue(prepared.segmentsAlreadyOrdered)
        XCTAssertTrue(prepared.markersAlreadyOrdered)
        XCTAssertEqual(prepared.sourceRows, [0, 1, 2, 3])
        compare(prepared, Self.reference(segments: source, markers: markers))
    }

    func testLegacyMixedSchemasUseStableLayerOrderWithoutInventingMoveIdentities() throws {
        let source = [Self.row(0, layer: 1, move: 30), Self.row(1, move: 90, columns: 12),
                      Self.row(2, move: 5), Self.row(3, layer: 1, move: 1, columns: 19)]
        let markers = [Self.marker(0, layer: 1, move: 30), Self.marker(1, move: nil), Self.marker(2, type: 1, move: 3)]
        let prepared = try XCTUnwrap(Draw.prepare(segments: source, markers: markers))
        compare(prepared, Self.reference(segments: source, markers: markers))
        XCTAssertEqual(prepared.sourceRows, [1, 2, 0, 3])
        XCTAssertEqual(prepared.sourceMoves, [nil, 5, 30, nil])
        XCTAssertEqual(prepared.markerSourceRows, [1, 2, 0])
        XCTAssertEqual(prepared.markerMoves, [nil, 3, 29])
    }

    func testLegacyTruncationOptionalColumnsAndUnknownRolesKeepExactDrawValues() throws {
        var short = Self.row(0, role: -2.7, tool: 1.9, type: 10.8, columns: 12)
        short[6] = 2.999999999
        var full = Self.row(1, layer: 3, move: 4)
        full[10] = 0.001; full[11] = 0.002; full[17] = -5
        let source = [short, full, Self.row(2, layer: 3, move: 5, type: 8, columns: 17)]
        let prepared = try XCTUnwrap(Draw.prepare(segments: source, markers: []))
        compare(prepared, Self.reference(segments: source, markers: []))
        XCTAssertEqual(prepared.layers, [3, 3, 3], "Preserve the renderer's Float layer conversion")
        XCTAssertEqual(prepared.segments[0].materialSlot, SIMD4(1, -2, 0, 10))
        XCTAssertEqual(prepared.segments[0].values, .zero)
        XCTAssertEqual(prepared.segments[1].info.z, 1, "Negative AUX values must keep the previous clamp")
    }

    func testPrintedBoundsMatchReferenceIncludingCustomFallbackAndInvalidOptionalAttributes() throws {
        var ordinary = Self.row(10); ordinary[3] = 20
        var custom = Self.row(-1000, role: 19); custom[10] = 2; custom[11] = 4
        var optionalInvalid = Self.row(30); optionalInvalid.append(.nan)
        for source in [[custom], [custom, ordinary], [custom, ordinary, optionalInvalid, Self.row(5000, type: 8)]] {
            let preview = SlicePreview(layerHeights: [0.2], segments: source, sampled: false)
            let prepared = try XCTUnwrap(preview.preparedDraw)
            let reference = try XCTUnwrap(StudioPreviewFraming.printedBounds(in: preview))
            XCTAssertEqual(prepared.printedBounds?.minimum, reference.minimum)
            XCTAssertEqual(prepared.printedBounds?.maximum, reference.maximum)
        }
    }

    func testPreparedTimelinePreservesMarkerPlaybackAndRoleToolPayloads() throws {
        let source = [Self.row(0, move: 10, role: 3, tool: 2), Self.row(1, move: 10, role: 3, tool: 2),
                      Self.row(2, move: 12, role: 5, tool: 1)]
        let prepared = try XCTUnwrap(Draw.prepare(segments: source, markers: [Self.marker(0, move: 11)]))
        XCTAssertEqual(StudioPreviewDraw.markerRange(layers: prepared.markerLayers, sourceMoves: prepared.markerMoves,
            segmentLayers: prepared.layers, segmentMoves: prepared.sourceMoves, top: 0, lowest: nil, moveFraction: 1.0 / 3), 0..<0)
        XCTAssertEqual(StudioPreviewDraw.markerRange(layers: prepared.markerLayers, sourceMoves: prepared.markerMoves,
            segmentLayers: prepared.layers, segmentMoves: prepared.sourceMoves, top: 0, lowest: nil, moveFraction: 2.0 / 3), 0..<1)
        XCTAssertEqual(prepared.segments.map { $0.materialSlot.x }, [2, 2, 1])
        XCTAssertEqual(prepared.segments.map { $0.materialSlot.y }, [3, 3, 5])
        XCTAssertEqual(prepared.ends.last, SIMD3(3, 2, 0.2))
    }

    func testEmptyMarkerOnlyAndMalformedNumericMetadataNeverTrapOrFabricateGeometry() throws {
        let empty = try XCTUnwrap(Draw.prepare(segments: [], markers: []))
        XCTAssertTrue(empty.segments.isEmpty); XCTAssertTrue(empty.markers.isEmpty)
        var bad = Self.row(0); bad[9] = .infinity
        let preview = SlicePreview(layerHeights: [0.2], segments: [bad], sampled: false,
            markers: [Self.marker(0), [0, 0, 0.2, .greatestFiniteMagnitude, 3], [0, 0, 0.2, 0, .nan]])
        let prepared = try XCTUnwrap(preview.preparedDraw)
        XCTAssertTrue(prepared.segments.isEmpty)
        XCTAssertEqual(prepared.markers.count, 1)
        XCTAssertEqual(prepared.markerSourceRows, [0])
        XCTAssertTrue(preview.ranges.isEmpty)
    }

    func testFusedMetadataPreservesOriginalSourceRulesBeforeGPUFilteringAndSorting() throws {
        var custom = Self.row(-1000, layer: 1, move: 2, role: 19)
        custom[10] = 9; custom[11] = 5; custom[12] = 120; custom[13] = 100
        custom[14] = 300; custom[15] = 10; custom[16] = 24; custom[17] = 50
        var rejected = Self.row(1, move: 4, role: 5, tool: 3)
        rejected[10] = 0; rejected[11] = 0.3; rejected[12] = .nan; rejected[13] = 20
        rejected[14] = 180; rejected[15] = 2; rejected[16] = 6; rejected[17] = 5
        var fractional = Self.row(2, move: 3, role: 19.5, tool: 1.9, type: 10.8)
        fractional[10] = 8; fractional[11] = 4; fractional[12] = 90; fractional[13] = 75
        fractional[14] = 240; fractional[15] = 6; fractional[16] = 18; fractional[17] = 40
        let legacy = Self.row(3, layer: 1, move: 8, role: 3, tool: 2, columns: 17)
        var shortWipe = Array(Self.row(4, type: 9.7).prefix(10))
        shortWipe[6] = 0
        let source = [custom, rejected, fractional, legacy, shortWipe, [1, 2, 3]]
        let markers = [Self.marker(0, move: 3), [0, 0, 0.2, 0, 5, 99],
                       [.nan, 0, 0.2, 0, 6, 4, 104], [0, 0, 0.2, 0, .nan]]
        let draw = try XCTUnwrap(Draw.prepare(segments: source, markers: markers, metadataMode: .complete))
        compare(draw, Self.reference(segments: source, markers: markers))
        let metadata = try XCTUnwrap(draw.previewMetadata)
        let expectedRanges: [StudioPreviewColorMode: ClosedRange<Float>] = [
            .width: 0...0.42, .height: 0.2...0.3, .speed: 60...120, .fan: 20...100,
            .temperature: 180...300, .flow: 2...10, .layerTime: 6...24, .auxFan: 5...50]
        XCTAssertEqual(metadata.ranges, expectedRanges)
        XCTAssertEqual(metadata.optionTypes, [3, 5, 6, 9], "Rejected marker/short wipe rows still contribute exactly as before")
        XCTAssertEqual(metadata.extrusionTools, [0, 2, 3]); XCTAssertEqual(metadata.extrusionRoles, [3, 5, 19])
        XCTAssertEqual(metadata.firstGcodeLines, [0: 104, 1: 102], "Original source order, including GPU-rejected rows, chooses each first line")
        let preview = SlicePreview(layerHeights: [0.2, 0.4], segments: source, sampled: false, markers: markers)
        XCTAssertEqual(preview.ranges, expectedRanges); XCTAssertEqual(preview.optionTypes, metadata.optionTypes)
        XCTAssertEqual(preview.firstGcodeLines, metadata.firstGcodeLines)
        XCTAssertEqual(preview.extrusionTools, metadata.extrusionTools); XCTAssertEqual(preview.extrusionRoles, metadata.extrusionRoles)
    }

    func testFusedMetadataKeepsCustomOnlyFallbackRangeOverridesAndGeometryOnlyMode() throws {
        var custom = Self.row(0, role: 19); custom[10] = 7; custom[11] = 3
        let source = [custom], markers = [Self.marker(0)]
        let full = try XCTUnwrap(Draw.prepare(segments: source, markers: markers, metadataMode: .complete))
        XCTAssertEqual(full.previewMetadata?.ranges[.width], 7...7)
        XCTAssertEqual(full.previewMetadata?.ranges[.height], 3...3)
        let withoutRanges = try XCTUnwrap(Draw.prepare(segments: source, markers: markers, metadataMode: .exceptRanges))
        XCTAssertTrue(try XCTUnwrap(withoutRanges.previewMetadata).ranges.isEmpty)
        XCTAssertEqual(withoutRanges.previewMetadata?.optionTypes, full.previewMetadata?.optionTypes)
        let override: [StudioPreviewColorMode: ClosedRange<Float>] = [.width: 0.1...0.9, .speed: 5...90]
        let detailed = SlicePreview(layerHeights: [0.2], segments: source, sampled: false, markers: markers, rangesOverride: override)
        XCTAssertEqual(detailed.ranges, override, "Detailed parts must keep the complete overview's exact legend scale")
        let geometryOnly = try XCTUnwrap(Draw.prepare(segments: source, markers: markers))
        XCTAssertNil(geometryOnly.previewMetadata)
        compare(full, Self.reference(segments: source, markers: markers))
        XCTAssertEqual(full.segments, geometryOnly.segments); XCTAssertEqual(full.markers, geometryOnly.markers)
    }

    func testFusedMetadataCancellationNeverPublishesPartialGeometryOrMetadata() {
        let source = (0..<12000).map { Self.row(Double($0), move: $0) }
        for mode in [Draw.MetadataMode.complete, .exceptRanges] {
            for limit in [0, 3, 20] {
                var checks = 0
                let draw = Draw.prepare(segments: source, markers: [], metadataMode: mode,
                    isCancelled: { checks += 1; return checks > limit })
                XCTAssertNil(draw, "Cancellation must discard the full prepared result, including its partial metadata")
            }
        }
    }

    func testGPURecordStrideAlignmentAndFieldOffsetsStayCompatibleWithShaders() {
        XCTAssertEqual(MemoryLayout<Draw.Segment>.stride, 96)
        XCTAssertEqual(MemoryLayout<Draw.Segment>.alignment, 16)
        XCTAssertEqual(MemoryLayout<Draw.Segment>.offset(of: \.start), 0)
        XCTAssertEqual(MemoryLayout<Draw.Segment>.offset(of: \.end), 16)
        XCTAssertEqual(MemoryLayout<Draw.Segment>.offset(of: \.materialSlot), 32)
        XCTAssertEqual(MemoryLayout<Draw.Segment>.offset(of: \.feature), 48)
        XCTAssertEqual(MemoryLayout<Draw.Segment>.offset(of: \.info), 64)
        XCTAssertEqual(MemoryLayout<Draw.Segment>.offset(of: \.values), 80)
        XCTAssertEqual(MemoryLayout<Draw.Marker>.stride, 32)
        XCTAssertEqual(MemoryLayout<Draw.Marker>.offset(of: \.position), 0)
        XCTAssertEqual(MemoryLayout<Draw.Marker>.offset(of: \.color), 16)
    }

    func testSharedStorageReusesBuffersWithoutLargeMainActorValueEquality() {
        let source = (0..<4096).map { Self.row(Double($0), move: $0) }
        let shared = source
        let equalCopy = source.map { $0 }
        XCTAssertTrue(Draw.reusesSource(source, shared))
        XCTAssertEqual(source, equalCopy)
        XCTAssertFalse(Draw.reusesSource(source, equalCopy), "Large new storage uploads its already prepared bytes instead of scanning raw rows on main")
        let small = Array(source.prefix(4))
        XCTAssertTrue(Draw.reusesSource(small, small.map { $0 }))
    }

    func testDetailedRangeOverrideAndPreviewCopiesKeepTheirCompletePreparedStorage() throws {
        let source = [Self.row(0, move: 5), Self.row(1, move: 6, type: 8)]
        let preview = SlicePreview(layerHeights: [0.2], segments: source, sampled: false,
            markers: [Self.marker(0, move: 6)], rangesOverride: [.speed: 5...90])
        var copy = preview
        copy.id = UUID()
        let original = try XCTUnwrap(preview.preparedDraw), copied = try XCTUnwrap(copy.preparedDraw)
        XCTAssertEqual(copy.ranges[.speed], 5...90, "Detailed sections retain the overview's legend scale")
        XCTAssertTrue(Draw.reusesSource(try XCTUnwrap(preview.segments), try XCTUnwrap(copy.segments)))
        XCTAssertTrue(original.segments.withUnsafeBufferPointer { first in
            copied.segments.withUnsafeBufferPointer { first.baseAddress == $0.baseAddress }
        }, "Copying presentation identity must not rebuild immutable render data")
        XCTAssertEqual(copied.sourceRows, [0, 1])
    }

    func testCancellationBeforeAndDuringWorkNeverReturnsPartialPreparedArrays() {
        let source = (0..<12000).map { Self.row(Double($0), move: $0) }
        let markers = (0..<4000).map { Self.marker(Double($0), move: $0) }
        for limit in [0, 3, 20] {
            var checks = 0
            let prepared = Draw.prepare(segments: source, markers: markers, isCancelled: { checks += 1; return checks > limit })
            XCTAssertNil(prepared, "Cancellation at checkpoint \(limit) must discard every local buffer")
        }
    }

    func testCancelledSlicePreviewCannotPublishPreparedDrawAndValuesRemainSendable() async {
        let task = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            return SlicePreview(layerHeights: [0.2], segments: [Self.row(0)], sampled: false)
        }
        task.cancel()
        let preview = await task.value
        XCTAssertNil(preview.preparedDraw)
        XCTAssertEqual(preview.segments?.count, 1, "Cancellation does not manufacture a shortened source preview")
        func acceptsSendable<T: Sendable>(_ value: T) {}
        acceptsSendable(preview)
        acceptsSendable(SceneMesh(id: "m", objectID: "o", instanceID: "i", vertices: [], colorIndex: 0))
        acceptsSendable(StudioInstance(id: "i", offset: [0, 0, 0], rotation: [0, 0, 0], scale: [1, 1, 1]))
        acceptsSendable(StudioViewportTransform(objectID: "o", instanceID: "i", offset: [0, 0, 0], rotation: [0, 0, 0], scale: [1, 1, 1]))
    }

    func testLargeNativeTimelinePreparationRunsOffMainAndRecordsTiming() async throws {
        let count = 100_000, markerCount = 10_000
        let result = await Task.detached(priority: .userInitiated) {
            let source = (0..<count).map { Self.row(Double($0 % 200), layer: Double($0 / 10000), move: $0) }
            let markers = (0..<markerCount).map { Self.marker(Double($0), layer: Double($0 / 1000), move: $0 * 10) }
            let start = ProcessInfo.processInfo.systemUptime
            let preview = SlicePreview(layerHeights: (1...10).map { Double($0) * 0.2 }, segments: source, sampled: false, markers: markers)
            return (preview, ProcessInfo.processInfo.systemUptime - start, pthread_main_np() != 0)
        }.value
        let prepared = try XCTUnwrap(result.0.preparedDraw)
        XCTAssertFalse(result.2)
        XCTAssertEqual(prepared.segments.count, count); XCTAssertEqual(prepared.markers.count, markerCount)
        XCTAssertEqual(prepared.sourceRows.first, 0); XCTAssertEqual(prepared.sourceRows.last, count - 1)
        XCTAssertTrue(prepared.segmentsAlreadyOrdered); XCTAssertTrue(prepared.markersAlreadyOrdered)
        recordTiming(kind: "native_ordered_full_slice_preview", segments: count, markers: markerCount, seconds: result.1)
    }

    func testLargeLegacyIndexPermutationPreservesEveryMoveAndRecordsTiming() async throws {
        let count = 30_000
        let result = await Task.detached(priority: .userInitiated) {
            let source = (0..<count).map { Self.row(Double($0), move: count - $0) }
            let start = ProcessInfo.processInfo.systemUptime
            return (Draw.prepare(segments: source, markers: []), ProcessInfo.processInfo.systemUptime - start)
        }.value
        let prepared = try XCTUnwrap(result.0)
        XCTAssertFalse(prepared.segmentsAlreadyOrdered)
        XCTAssertEqual(prepared.sourceRows, Array((0..<count).reversed()))
        XCTAssertEqual(prepared.sourceMoves, (1...count).map { Optional($0) })
        recordTiming(kind: "legacy_index_permutation", segments: count, markers: 0, seconds: result.1)
    }

    private func recordTiming(kind: String, segments: Int, markers: Int, seconds: TimeInterval) {
        XCTAssertTrue(seconds.isFinite && seconds >= 0)
        let text = "kind=\(kind) segments=\(segments) markers=\(markers) seconds=\(seconds) environment=SDK_test_only"
        let attachment = XCTAttachment(string: text)
        attachment.name = "preview-preparation-timing"; attachment.lifetime = .keepAlways; add(attachment)
        print("PREVIEW-PREPARATION " + text)
    }

    private struct Reference {
        let segments: [Draw.Segment], rows: [Int], moves: [Int?], ends: [SIMD3<Float>], layers: [Int]
        let markers: [Draw.Marker], markerRows: [Int], markerMoves: [Int?], markerLayers: [Int]
    }

    /// Retained old renderer algorithm as an independent reference. Its large
    /// zipped values are used only for these small adversarial fixtures.
    private static func reference(segments source: [[Double]], markers: [[Double]]) -> Reference {
        var segments: [Draw.Segment] = [], rows: [Int] = []
        for (index, row) in source.enumerated() {
            guard row.count >= 12, row.allSatisfy(\.isFinite), row[6] >= 0,
                  row[6] < Double(Int32.max), abs(row[7]) < Double(Int32.max),
                  abs(row[8]) < Double(Int32.max), abs(row[9]) < Double(Int32.max) else { continue }
            let start = SIMD3<Float>(Float(row[0]), Float(row[1]), Float(row[2]))
            let end = SIMD3<Float>(Float(row[3]), Float(row[4]), Float(row[5]))
            guard [start.x, start.y, start.z, end.x, end.y, end.z].allSatisfy(\.isFinite),
                  simd_length_squared(end - start) > 0.00000001 else { continue }
            let extrusion = Int(row[9]) == 10
            guard extrusion || Int(row[9]) == 8 || Int(row[9]) == 9 else { continue }
            func column(_ index: Int) -> Float { index < row.count ? Float(row[index]) : 0 }
            let width = extrusion ? Float(row[10]) : 0, height = extrusion ? Float(row[11]) : 0
            guard !extrusion || (width.isFinite && height.isFinite && width > 0 && height > 0) else { continue }
            let palette = StudioViewportPalette.featurePalette
            segments.append(.init(start: SIMD4(start, 1), end: SIMD4(end, 1),
                materialSlot: SIMD4(Float(Int(row[7])), Float(Int(row[8])), column(16), Float(Int(row[9]))),
                feature: palette[abs(Int(row[8]) % palette.count)],
                info: SIMD4(width, Float(row[6]), extrusion ? 1 + max(column(17), 0) : 0, height),
                values: SIMD4(column(12), column(13), column(14), column(15))))
            rows.append(index)
        }
        let ordered = StudioPreviewDraw.stableTimelineOrder(Array(zip(segments, rows)),
            layer: { Int($0.0.info.y) }, sourceOrder: { StudioPreviewDraw.segmentOrder(source[$0.1]) })
        let sourceRows = ordered.map(\.1), drawn = ordered.map(\.0)
        let markerRows = StudioPreviewDraw.stableTimelineOrder(markers.indices.filter {
            let marker = markers[$0]
            return (marker.count == 5 || marker.count == 7) && marker.allSatisfy(\.isFinite)
                && Int(exactly: marker[3].rounded(.towardZero)) != nil && Int(exactly: marker[4].rounded(.towardZero)) != nil
        }, layer: { Int(markers[$0][3]) }, sourceOrder: { StudioPreviewDraw.markerPlaybackOrder(markers[$0]) })
        return Reference(segments: drawn, rows: sourceRows, moves: sourceRows.map { StudioPreviewDraw.sourceMove(source[$0]) },
            ends: drawn.map { SIMD3($0.end.x, $0.end.y, $0.end.z) }, layers: drawn.map { Int($0.info.y) },
            markers: markerRows.map { index in
                let marker = markers[index]
                return .init(position: SIMD4(Float(marker[0]), Float(marker[1]), Float(marker[2]), Float(marker[4])),
                             color: StudioPreviewMarker(rawValue: Int(marker[4]))?.rgba ?? SIMD4(0.886, 0.825, 0.262, 1))
            }, markerRows: markerRows, markerMoves: markerRows.map { StudioPreviewDraw.markerPlaybackOrder(markers[$0]) },
            markerLayers: markerRows.map { Int(markers[$0][3]) })
    }

    private func compare(_ actual: Draw, _ expected: Reference, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.segments, expected.segments, file: file, line: line)
        XCTAssertEqual(actual.sourceRows, expected.rows, file: file, line: line)
        XCTAssertEqual(actual.sourceMoves, expected.moves, file: file, line: line)
        XCTAssertEqual(actual.ends, expected.ends, file: file, line: line)
        XCTAssertEqual(actual.layers, expected.layers, file: file, line: line)
        XCTAssertEqual(actual.markers, expected.markers, file: file, line: line)
        XCTAssertEqual(actual.markerSourceRows, expected.markerRows, file: file, line: line)
        XCTAssertEqual(actual.markerMoves, expected.markerMoves, file: file, line: line)
        XCTAssertEqual(actual.markerLayers, expected.markerLayers, file: file, line: line)
    }
}
