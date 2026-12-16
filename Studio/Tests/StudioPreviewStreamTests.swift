import XCTest
import Metal
import MetalKit
import UIKit
import SwiftUI
import simd
@testable import Studio

#if targetEnvironment(simulator)
@MainActor final class StudioPreviewStreamTests: XCTestCase {
    @MainActor private final class FrameReceipt {
        var frame: StudioPreviewStreamRenderer.Frame?
    }
    private typealias Draw = StudioPreparedPreviewDraw
    private let revision: UInt64 = 7
    private struct Part { let segments: [[Double]], markers: [[Double]] }
    private struct Fixture: Sendable { let prepared: StudioPreparedPreviewChunks, rows: [[Double]], markers: [[Double]] }
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewStream-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    private func fixture(manyLayers: Bool = false, differentRoles: Bool = false, objectLabels: Bool = false) async throws -> Fixture {
        let root = try self.root(), big = 1 << 40
        func row(_ y: Double, layer: Int, move: Int, type: Double = 10, tool: Double = 0, role: Double = 2) -> [Double] {
            [-1, y, (manyLayers ? 0.2 + Double(layer) * 0.001 : Double(layer + 1) * 0.2), 1, y, (manyLayers ? 0.2 + Double(layer) * 0.001 : Double(layer + 1) * 0.2),
             Double(layer), tool, role, type, 0.12, 0.2, 100, 50, 220, 4, 12, 25, Double(move + 10), Double(move)]
        }
        func point(_ type: Double, layer: Int, move: Int) -> [Double] {
            [0, 0, (manyLayers ? 0.2 + Double(layer) * 0.001 : Double(layer + 1) * 0.2), Double(layer), type, Double(move), Double(move + 10)]
        }
        let layers: [[Part]] = manyLayers ? (0..<518).map { layer in
            [Part(segments: [row(-0.4, layer: layer, move: big + layer * 2, role: differentRoles ? 3 : 2), row(0.4, layer: layer, move: big + layer * 2 + 1, type: layer.isMultiple(of: 7) ? 8 : 10, role: differentRoles ? 10 : 2)],
                  markers: [point(1, layer: layer, move: big + layer * 2 + 1)])]
        } : [
            [Part(segments: [row(-0.6, layer: 0, move: big), row(-0.2, layer: 0, move: big + 1)], markers: []),
             Part(segments: [row(0.2, layer: 0, move: big + 1), row(0.6, layer: 0, move: big + 2, type: 8)],
                  markers: [point(3, layer: 0, move: big + 2), point(1, layer: 0, move: big + 3)])],
            [Part(segments: [row(-0.6, layer: 1, move: big + 4, tool: 1)], markers: []),
             Part(segments: [row(0.2, layer: 1, move: big + 5, type: 9), row(0.6, layer: 1, move: big + 6, tool: 1)],
                  markers: [point(3, layer: 1, move: big + 7)])]
        ]
        let heights = manyLayers ? (0..<518).map { 0.2 + Double($0) * 0.001 } : [0.2, 0.4]
        var files: [(name: String, data: Data, deflate: Bool)] = []
        for (layer, parts) in layers.enumerated() {
            for (part, rows) in parts.enumerated() {
                var data = Data("STLPVW01".utf8)
                func integer(_ value: UInt64, _ count: Int) { for i in 0..<count { data.append(UInt8(truncatingIfNeeded: value >> (i * 8))) } }
                integer(revision, 8); integer(UInt64(layer), 4); integer(UInt64(rows.segments.count), 4)
                integer(UInt64(rows.markers.count), 4); integer(UInt64(layers.count), 4)
                for row in rows.segments + rows.markers { for value in row { integer(value.bitPattern, 8) } }
                files.append(("layers/\(layer)/\(part).bin", data, false))
            }
        }
        var manifest: [String: Any] = ["schema_version": 1, "revision": revision, "layer_z": heights,
            "layers": layers.map { $0.map { ["segments": $0.segments.count, "markers": $0.markers.count] } }]
        if objectLabels {
            manifest["move_info"] = ["schema_version": 1, "filaments": [],
                "objects": [[big, big + 1, 400], [big + 4, big + 6, 2]]] as [String: Any]
        }
        files.append(("manifest.json", try JSONSerialization.data(withJSONObject: manifest), false))
        let archive = root.appendingPathComponent("preview-layers.zip")
        try StudioStorageZip.archive(files).write(to: archive)
        let prepared = try await StudioPreviewChunkPreparation.prepare(archive: archive, heights: heights,
            revision: revision, destination: root.appendingPathComponent("prepared"))
        return Fixture(prepared: prepared, rows: layers.flatMap { $0.flatMap(\.segments) }, markers: layers.flatMap { $0.flatMap(\.markers) })
    }
    private func style(top: Int = 1, lowest: Int? = nil, fraction: Double? = nil, green: Bool = false,
                       mode: StudioPreviewColorMode = .material, hidden: SIMD4<UInt32> = .zero,
                       travel: Bool = true, markers: Set<Int> = [1, 3, 9], large: Bool = false, translucent: Bool = false) -> StudioPreviewStreamStyle {
        let eye = large ? SIMD3<Float>(0, -8, 6) : SIMD3<Float>(0, -4, 4)
        let target = large ? SIMD3<Float>(0, 0, 2.1) : SIMD3<Float>(0, 0, 0.3)
        let forward = simd_normalize(target - eye), right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 0, 1)))
        let up = simd_cross(right, forward)
        let view = simd_float4x4(columns: (SIMD4(right.x, up.x, -forward.x, 0), SIMD4(right.y, up.y, -forward.y, 0),
            SIMD4(right.z, up.z, -forward.z, 0), SIMD4(-simd_dot(right, eye), -simd_dot(up, eye), simd_dot(forward, eye), 1)))
        let near: Float = 0.02, far: Float = 100, sy: Float = 1 / tan(.pi / 8)
        let projection = simd_float4x4(columns: (SIMD4(sy, 0, 0, 0), SIMD4(0, sy, 0, 0),
            SIMD4(0, 0, far / (near - far), -1), SIMD4(0, 0, near * far / (near - far), 0)))
        return .init(mvp: projection * view, eye: eye, width: 128, height: 128, projectionY: sy, pixelScale: 2,
            palette: [green ? SIMD4(0.1, 0.8, 0.2, 1) : SIMD4(0.9, 0.4, 0.05, translucent ? 0.5 : 1), SIMD4(0.2, 0.3, 0.9, 1), SIMD4(0.5, 0.5, 0.5, 1)],
            mode: mode, range: SIMD2(0, 200), hidden: hidden, top: top, lowest: lowest, fraction: fraction,
            travel: travel, markers: markers)
    }
    private func render(_ renderer: StudioPreviewStreamRenderer, source: StudioPreviewStreamSource,
                        owner: StudioPreviewStreamRenderer.Owner, style: StudioPreviewStreamStyle) async throws -> StudioPreviewStreamRenderer.Frame {
        let receipt = FrameReceipt()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            renderer.request(source: source, owner: owner, style: style, publish: { frame in
                receipt.frame = frame
                continuation.resume()
            }, fail: { continuation.resume(throwing: $0) })
        }
        return try XCTUnwrap(receipt.frame)
    }
    private func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    private struct ShellFixture {
        let base: (MTLRenderCommandEncoder) -> Void
        let legacy: (MTLRenderCommandEncoder) -> Void
        let batches: [StudioPreviewStreamOverlayBatch]
    }
    /// The exact production mesh shaders, alpha blend, uniform ABI and shell
    /// depth test. Mostly degenerate oversized fixtures still submit every
    /// declared vertex; visible first/last triangles witness batch boundaries.
    private func shellFixture(device: MTLDevice, samples: Int, counts: [Int], limit: Int = StudioPreviewStreamOverlayBatch.maximumVertices) throws -> ShellFixture {
        let library = try device.makeLibrary(source: StudioViewport.Coordinator.thickLineTestShaderSource, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = try XCTUnwrap(library.makeFunction(name: "mesh_vertex"))
        descriptor.fragmentFunction = try XCTUnwrap(library.makeFunction(name: "mesh_fragment"))
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm; descriptor.depthAttachmentPixelFormat = .depth32Float_stencil8
        descriptor.stencilAttachmentPixelFormat = .depth32Float_stencil8; descriptor.rasterSampleCount = samples
        let color = descriptor.colorAttachments[0]!
        color.isBlendingEnabled = true; color.sourceRGBBlendFactor = .sourceAlpha; color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.sourceAlphaBlendFactor = .one; color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let depth = MTLDepthStencilDescriptor(); depth.depthCompareFunction = .lessEqual; depth.isDepthWriteEnabled = true
        let write = try XCTUnwrap(device.makeDepthStencilState(descriptor: depth))
        depth.isDepthWriteEnabled = false; let read = try XCTUnwrap(device.makeDepthStencilState(descriptor: depth))
        let colors: [SIMD4<Float>] = [SIMD4(0.2, 0.3, 0.4, 1), SIMD4(1, 0.1, 0.1, 0.22), SIMD4(0.1, 1, 0.1, 0.22), SIMD4(0.1, 0.1, 1, 0.5)]
        let depths: [Float] = [0.5, 0.25, 0.75, 0.2]
        var values: [(vertices: MTLBuffer, uniforms: MTLBuffer, tint: MTLBuffer, count: Int)] = []
        for (index, count) in ([3] + counts).enumerated() {
            let z = depths[index]
            let vertices: [Float] = [-0.8,-0.8,z,0,0,1, 0.8,-0.8,z,0,0,1, 0,0.8,z,0,0,1]
            let small = try XCTUnwrap(StudioViewport.Coordinator.previewShellTestBuffers(device: device, vertices: vertices, color: colors[index]))
            let buffer = try XCTUnwrap(device.makeBuffer(length: count * 24, options: .storageModeShared))
            _ = buffer.contents().initializeMemory(as: UInt8.self, repeating: 0, count: buffer.length)
            buffer.contents().copyMemory(from: small.vertices.contents(), byteCount: 72)
            if count > 3 { buffer.contents().advanced(by: (count - 3) * 24).copyMemory(from: small.vertices.contents(), byteCount: 72) }
            values.append((buffer, small.uniforms, small.tint, count))
        }
        let frozen = values
        func encode(_ index: Int, _ vertices: Range<Int>, into encoder: MTLRenderCommandEncoder, opaque: Bool = false) {
            let draw = frozen[index]
            encoder.setCullMode(.none); encoder.setRenderPipelineState(pipeline); encoder.setDepthStencilState(opaque ? write : read)
            encoder.setVertexBuffer(draw.vertices, offset: 0, index: 0); encoder.setVertexBuffer(draw.uniforms, offset: 0, index: 1)
            encoder.setFragmentBuffer(draw.uniforms, offset: 0, index: 1); encoder.setFragmentBuffer(draw.tint, offset: 0, index: 2)
            encoder.drawPrimitives(type: .triangle, vertexStart: vertices.lowerBound, vertexCount: vertices.count)
        }
        let base: (MTLRenderCommandEncoder) -> Void = { encode(0, 0..<3, into: $0, opaque: true) }
        let legacy: (MTLRenderCommandEncoder) -> Void = { encoder in
            for index in counts.indices { encode(index + 1, 0..<counts[index], into: encoder) }
        }
        let batches = StudioPreviewStreamOverlayBatch.partition(vertexCounts: counts, limit: limit).map { spans in
            StudioPreviewStreamOverlayBatch(vertexCount: spans.reduce(0) { $0 + $1.vertices.count }) { encoder in
                for span in spans { encode(span.draw + 1, span.vertices, into: encoder) }
            }
        }
        return ShellFixture(base: base, legacy: legacy, batches: batches)
    }
    private func renderOverlays(_ renderer: StudioPreviewStreamRenderer, source: StudioPreviewStreamSource,
                               owner: StudioPreviewStreamRenderer.Owner, style: StudioPreviewStreamStyle,
                               base: ((MTLRenderCommandEncoder) -> Void)? = nil, legacy: ((MTLRenderCommandEncoder) -> Void)? = nil,
                               batches: [StudioPreviewStreamOverlayBatch]? = nil) async throws -> StudioPreviewStreamRenderer.Frame {
        let receipt = FrameReceipt()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            renderer.request(source: source, owner: owner, style: style, force: true, base: base, overlays: legacy, overlayBatches: batches,
                publish: { frame in
                    receipt.frame = frame
                    continuation.resume()
                }, fail: { continuation.resume(throwing: $0) })
        }
        return try XCTUnwrap(receipt.frame)
    }
    func testOrderedShellBatchesMatchOriginalSingleOverlayPixelsAndDepthOcclusionAtOneAndFourSamples() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let style = self.style(hidden: SIMD4(repeating: UInt32.max), travel: false, markers: [])
        for samples in [1, 4] {
            let renderer = try StudioPreviewStreamRenderer(device: device, samples: samples)
            let shells = try shellFixture(device: device, samples: samples, counts: [3, 6, 3], limit: 6)
            let bare = try await renderOverlays(renderer, source: source, owner: owner, style: style)
            let baseline = try await renderOverlays(renderer, source: source, owner: owner, style: style, base: shells.base, legacy: shells.legacy)
            let batched = try await renderOverlays(renderer, source: source, owner: owner, style: style, base: shells.base, batches: shells.batches)
            let actual = try pixels(batched.texture, device: device), expected = try pixels(baseline.texture, device: device)
            XCTAssertTrue(actual == expected, "Strict production-shader RGBA mismatch: samples=\(samples), different bytes=\(zip(actual, expected).filter { $0.0 != $0.1 }.count); opaque base must occlude the green shell across a batch boundary")
            XCTAssertTrue(actual != (try pixels(bare.texture, device: device)), "Visible transparent shell geometry must affect the image")
            XCTAssertEqual(batched.statistics.overlayCommands, 2); XCTAssertEqual(batched.statistics.overlayVertices, 12)
            XCTAssertEqual(batched.statistics.maximumOverlayVertices, 6); XCTAssertEqual(batched.statistics.maximumPending, 1)
            XCTAssertEqual(batched.statistics.commands, baseline.statistics.commands + 1)
        }
    }
    func testOversizedShellCommandsStayBoundedAndHeldSecondBatchCannotPublishRetiredOwner() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 1)
        // This test holds one command and checks nothing else is submitted: the
        // one-command-at-a-time contract (the slot path; resident frames batch).
        renderer.batchesResidentFrames = false
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let style = self.style(hidden: SIMD4(repeating: UInt32.max), travel: false, markers: [])
        let cap = StudioPreviewStreamOverlayBatch.maximumVertices, counts = [cap - 3, 6, cap + 3]
        let plans = StudioPreviewStreamOverlayBatch.partition(vertexCounts: counts)
        XCTAssertEqual(plans.map { $0.reduce(0) { $0 + $1.vertices.count } }, [cap, cap, 6])
        for draw in counts.indices {
            let spans = plans.flatMap { $0 }.filter { $0.draw == draw }.map(\.vertices)
            XCTAssertEqual(spans.first?.lowerBound, 0); XCTAssertEqual(spans.last?.upperBound, counts[draw])
            for pair in zip(spans, spans.dropFirst()) { XCTAssertEqual(pair.0.upperBound, pair.1.lowerBound, "No dropped/duplicated shell triangle") }
        }
        let shells = try shellFixture(device: device, samples: 1, counts: counts)
        let baseline = try await renderOverlays(renderer, source: source, owner: owner, style: style, base: shells.base, legacy: shells.legacy)
        let exact = try await renderOverlays(renderer, source: source, owner: owner, style: style, base: shells.base, batches: shells.batches)
        let saved = try pixels(exact.texture, device: device)
        XCTAssertTrue(saved == (try pixels(baseline.texture, device: device)), "All oversized shell batches must exactly match the original single-overlay pixels")
        XCTAssertEqual(exact.statistics.overlayCommands, 3); XCTAssertEqual(exact.statistics.overlayVertices, counts.reduce(0, +))
        XCTAssertEqual(exact.statistics.maximumOverlayVertices, cap); XCTAssertEqual(exact.statistics.maximumPending, 1)
        XCTAssertEqual(exact.statistics.commands, baseline.statistics.commands + 2)
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        blocker.encodeWaitForEvent(event, value: 1); defer { event.signaledValue = 1 }
        var encoded: [Int] = [], delivered: [StudioPreviewStreamRenderer.Owner] = [], failures = 0
        let held = shells.batches.enumerated().map { index, batch in
            StudioPreviewStreamOverlayBatch(vertexCount: batch.vertexCount) { encoder in
                encoded.append(index)
                if index == 1 { blocker.commit() } // Prior shell command has actually completed.
                batch.encode(encoder)
            }
        }
        renderer.request(source: source, owner: owner, style: style, force: true, base: shells.base, overlayBatches: held,
            publish: { delivered.append($0.owner) }, fail: { _ in failures += 1 })
        let paused = await wait { renderer.statistics.overlayCommands == 2 && renderer.statistics.pending == 1 }; XCTAssertTrue(paused)
        XCTAssertEqual(encoded, [0, 1]); XCTAssertTrue(delivered.isEmpty)
        XCTAssertTrue(renderer.completedFrame?.texture === exact.texture, "A partial shell generation cannot replace the complete image")
        let replacement = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        renderer.request(source: source, owner: replacement, style: style, force: true, base: shells.base, overlayBatches: shells.batches,
            publish: { delivered.append($0.owner) }, fail: { _ in failures += 1 })
        XCTAssertNil(renderer.completedFrame, "A new project cannot display the previous owner's image")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(encoded, [0, 1], "Cancellation must await the held real completion before reaching another overlay")
        event.signaledValue = 1
        let finished = await wait { !delivered.isEmpty || failures > 0 }; XCTAssertTrue(finished)
        XCTAssertEqual(delivered, [replacement]); XCTAssertEqual(failures, 0)
        XCTAssertEqual(encoded, [0, 1], "The retired third shell batch must never encode or publish")
        XCTAssertTrue((try pixels(exact.texture, device: device)) == saved, "The displayed complete texture was never modified")
        XCTAssertEqual(renderer.completedFrame?.statistics.overlayCommands, 3)
        XCTAssertEqual(renderer.completedFrame?.statistics.maximumPending, 1)
    }

    func testHundredsOfSmallLayersUseBatchedCommandsAndMatchExactPixels() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        for samples in [1, 4] {
            let renderer = try StudioPreviewStreamRenderer(device: device, samples: samples)
            for selected in [style(top: 517), style(top: 517, lowest: 123, fraction: 0.5)] {
                let frame = try await render(renderer, source: source, owner: owner, style: selected)
                XCTAssertEqual(try pixels(frame.texture, device: device), try reference(device: device, fixture: fixture, style: selected, samples: samples))
                XCTAssertLessThanOrEqual(frame.statistics.commands, 4, "One opaque, one travel, one marker and one final command")
                XCTAssertGreaterThan(frame.statistics.segmentChunks, 100)
                XCTAssertEqual(frame.statistics.maximumPending, 1)
                XCTAssertLessThanOrEqual(frame.statistics.largestRead, frame.statistics.slotCapacity)
            }
        }
    }

    /// Camera, layer, cut and filter changes redraw the source's verified GPU
    /// copy, made once, with the slot path's exact pixels, instance counts and
    /// command groups, and without reading any chunk file again.
    func testResidentCopyMatchesSlotPixelsAndCommandsAndIsUploadedOncePerSource() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let base = style(top: 517)
        let styles = [base, cameraOnly(base, angle: 0.2), style(top: 517, lowest: 123, fraction: 0.5), style(top: 300, mode: .feature),
                      style(top: 517, hidden: SIMD4(1 << 2, 0, 0, 0)), style(top: 0, fraction: 0.25)]
        for samples in [1, 4] {
            let resident = try StudioPreviewStreamRenderer(device: device, samples: samples)
            let slot = try StudioPreviewStreamRenderer(device: device, samples: samples); slot.residentBudget = 0
            for (index, selected) in styles.enumerated() {
                let actual = try await render(resident, source: source, owner: owner, style: selected)
                let expected = try await render(slot, source: source, owner: owner, style: selected)
                XCTAssertEqual(try pixels(actual.texture, device: device), try pixels(expected.texture, device: device),
                               "samples=\(samples) style=\(index)")
                XCTAssertEqual(try pixels(actual.texture, device: device), try reference(device: device, fixture: fixture, style: selected, samples: samples),
                               "samples=\(samples) style=\(index)")
                XCTAssertEqual(actual.statistics.beadInstances, expected.statistics.beadInstances)
                XCTAssertEqual(actual.statistics.travelInstances, expected.statistics.travelInstances)
                XCTAssertEqual(actual.statistics.markerInstances, expected.statistics.markerInstances)
                XCTAssertEqual(actual.statistics.beadTriangles, expected.statistics.beadTriangles)
                XCTAssertEqual(actual.statistics.segmentChunks, expected.statistics.segmentChunks)
                XCTAssertEqual(actual.statistics.markerChunks, expected.statistics.markerChunks)
                XCTAssertLessThanOrEqual(actual.statistics.commands, expected.statistics.commands,
                                         "The slot's exact draw groups, one render pass per kind")
                XCTAssertEqual(actual.statistics.maximumPending, 1)
                XCTAssertTrue(actual.statistics.residentFrame); XCTAssertFalse(expected.statistics.residentFrame)
                XCTAssertEqual(actual.statistics.slotWrites, 0); XCTAssertGreaterThan(expected.statistics.slotWrites, 0)
                XCTAssertEqual(actual.statistics.residentUploads,
                               index == 0 ? source.index.segmentChunks.filter { $0.draw.count > 0 }.count + source.index.markerChunks.count : 0,
                               "Every chunk file is read and verified once, on the first frame")
                XCTAssertLessThanOrEqual(actual.statistics.residentBytes, resident.residentBudget)
                XCTAssertGreaterThan(actual.statistics.residentBytes, 0)
            }
        }
    }

    /// A copy made during preview preparation is taken by the first renderer:
    /// its first frame reads no chunk file, matches a renderer that read them,
    /// and the source keeps no second copy.
    func testPreloadedCopyDrawsTheFirstFrameWithoutReadingAndIsTakenOnce() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let made = try await StudioPreviewStreamRenderer.makeResidentCopy(of: source, device: device,
            budget: StudioPreviewStreamRenderer.defaultResidentBudget, cancelled: StudioPreviewStreamCancellation())
        let copy = try XCTUnwrap(made)
        XCTAssertEqual(copy.uploads, source.index.segmentChunks.filter { $0.draw.count > 0 }.count + source.index.markerChunks.count)
        await source.setPreloadedResident(copy)
        let preloaded = try StudioPreviewStreamRenderer(device: device, samples: 4)
        let first = try await render(preloaded, source: source, owner: owner, style: style(top: 517))
        XCTAssertTrue(first.statistics.residentFrame); XCTAssertEqual(first.statistics.residentUploads, 0)
        let other = try StudioPreviewStreamRenderer(device: device, samples: 4)
        let read = try await render(other, source: source, owner: owner, style: style(top: 517))
        XCTAssertGreaterThan(read.statistics.residentUploads, 0, "The preloaded copy was handed over once, not shared")
        XCTAssertEqual(try pixels(first.texture, device: device), try pixels(read.texture, device: device))
    }

    /// While the camera moves every visible segment is still drawn, as the
    /// bead's eight sides without end caps; the next resting frame is the
    /// exact bead image again.
    func testMovingFramesDrawEverySegmentWithTheBeadSidesAndRestingFramesStayExact() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        XCTAssertEqual(StudioPreviewBeadGeometry.moving.indices.count, 48)
        XCTAssertEqual(StudioPreviewBeadGeometry.moving.indices, Array(StudioPreviewBeadGeometry.octagonal.indices.prefix(48)))
        for samples in [1, 4] {
            let renderer = try StudioPreviewStreamRenderer(device: device, samples: samples)
            let resting = style(top: 517)
            var moving = cameraOnly(resting, angle: 0.3); moving.moving = true
            let still = try await render(renderer, source: source, owner: owner, style: resting)
            let motion = try await render(renderer, source: source, owner: owner, style: moving)
            XCTAssertEqual(motion.statistics.beadInstances, still.statistics.beadInstances, "Every segment is still drawn")
            // Moving frames draw the full bead (no visible switch when the camera stops).
            XCTAssertEqual(motion.statistics.beadTriangles, motion.statistics.beadInstances * 32)
            XCTAssertEqual(still.statistics.beadTriangles, still.statistics.beadInstances * 32)
            XCTAssertEqual(motion.statistics.travelInstances, still.statistics.travelInstances)
            XCTAssertEqual(motion.statistics.markerInstances, still.statistics.markerInstances)
            XCTAssertTrue(try pixels(motion.texture, device: device).enumerated().contains { $0.offset % 4 != 3 && $0.element > 0 })
            let rest = try await render(renderer, source: source, owner: owner, style: style(top: 516))
            XCTAssertEqual(try pixels(rest.texture, device: device), try reference(device: device, fixture: fixture, style: style(top: 516), samples: samples))
        }
    }

    /// Play and an upward layer drag (moving frames, same camera) build on the
    /// last moving frame and draw only the added beads; going down, or any
    /// camera change, draws everything again.
    func testMovingLayerFramesBuildOnTheLastFrameAndMatchAFullRedraw() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        func moving(_ top: Int) -> StudioPreviewStreamStyle { var value = style(top: top); value.moving = true; return value }
        for samples in [1, 4] {
            let renderer = try StudioPreviewStreamRenderer(device: device, samples: samples)
            // The first frame of a drag only learns the camera is steady; the second keeps its beads.
            _ = try await render(renderer, source: source, owner: owner, style: moving(250))
            let lower = try await render(renderer, source: source, owner: owner, style: moving(300))
            XCTAssertEqual(lower.statistics.accumulatedInstances, 0)
            let upper = try await render(renderer, source: source, owner: owner, style: moving(400))
            XCTAssertGreaterThan(upper.statistics.accumulatedInstances, 0, "Builds on the frame below")
            XCTAssertLessThan(upper.statistics.beadInstances, lower.statistics.beadInstances, "Draws only the added layers")
            let fresh = try await render(try StudioPreviewStreamRenderer(device: device, samples: samples),
                                         source: source, owner: owner, style: moving(400))
            XCTAssertEqual(fresh.statistics.accumulatedInstances, 0)
            let built = try pixels(upper.texture, device: device), full = try pixels(fresh.texture, device: device)
            XCTAssertEqual(built.count, full.count)
            // Only the joint where the kept beads meet the new ones may differ by a pixel or two.
            let differing = stride(from: 0, to: full.count, by: 4).filter { built[$0..<$0 + 4] != full[$0..<$0 + 4] }.count
            XCTAssertLessThanOrEqual(differing, full.count / 4 / 1000, "\(differing) pixels differ")
            let down = try await render(renderer, source: source, owner: owner, style: moving(200))
            XCTAssertEqual(down.statistics.accumulatedInstances, 0, "Removing layers redraws")
            var turned = cameraOnly(moving(250), angle: 0.3); turned.moving = true
            let camera = try await render(renderer, source: source, owner: owner, style: turned)
            XCTAssertEqual(camera.statistics.accumulatedInstances, 0, "A camera change redraws")
            let rest = try await render(renderer, source: source, owner: owner, style: style(top: 400))
            XCTAssertEqual(try pixels(rest.texture, device: device), try reference(device: device, fixture: fixture, style: style(top: 400), samples: samples))
        }
    }

    /// Moving frames skip beads hidden behind nearer ones. Turning the camera
    /// draws what the last frame showed, tests every bead against that depth
    /// and adds what became visible: the image matches drawing every bead.
    func testOcclusionCulledMovingFramesMatchDrawingEveryBead() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Metal Simulator cannot run the occlusion workload; covered on device and by the Mac GPU harness.")
        #else
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        func turned(_ angle: Float, top: Int = 517) -> StudioPreviewStreamStyle { var value = cameraOnly(style(top: top), angle: angle); value.moving = true; return value }
        for samples in [1, 4] {
            let culled = try StudioPreviewStreamRenderer(device: device, samples: samples); culled.occlusionCulling = true
            culled.thinBeadPixels = 0
            let plain = try StudioPreviewStreamRenderer(device: device, samples: samples); plain.occlusionCulling = false
            // Then the slider: pass 1 reuses a list built for another range,
            // whose last bead was joined to beads now hidden.
            for (angle, top) in [(0.0, 517), (0.25, 517), (0.6, 517), (1.4, 517), (1.4, 400), (1.4, 250), (1.4, 517)] as [(Float, Int)] {
                let frame = try await render(culled, source: source, owner: owner, style: turned(angle, top: top))
                let everyBead = try await render(plain, source: source, owner: owner, style: turned(angle, top: top))
                XCTAssertTrue(frame.statistics.occlusionCulled); XCTAssertFalse(everyBead.statistics.occlusionCulled)
                let a = try pixels(frame.texture, device: device), b = try pixels(everyBead.texture, device: device)
                XCTAssertEqual(a.count, b.count)
                // Equal-depth ties between a newly visible bead and an earlier one may resolve the other way.
                let differing = stride(from: 0, to: b.count, by: 4).filter { a[$0..<$0 + 4] != b[$0..<$0 + 4] }.count
                XCTAssertLessThanOrEqual(differing, b.count / 4 / 1000, "angle \(angle), top \(top): \(differing) pixels differ")
            }
            let rest = try await render(culled, source: source, owner: owner, style: style(top: 517))
            XCTAssertFalse(rest.statistics.occlusionCulled, "Resting frames draw every bead")
            XCTAssertEqual(try pixels(rest.texture, device: device), try reference(device: device, fixture: fixture, style: style(top: 517), samples: samples))
        }
        #endif
    }

    /// Moving frames draw thin lines 4-sided: the same pixels are covered, at
    /// the same brightness, as by the octagons (here every line counts as thin).
    func testThinMovingBeadsKeepCoverageAndBrightness() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Metal Simulator cannot run the occlusion workload; covered on device and by the Mac GPU harness.")
        #else
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        func turned(_ angle: Float) -> StudioPreviewStreamStyle { var value = cameraOnly(style(top: 517), angle: angle); value.moving = true; return value }
        for samples in [1, 4] {
            let thin = try StudioPreviewStreamRenderer(device: device, samples: samples); thin.thinBeadPixels = 10_000
            let plain = try StudioPreviewStreamRenderer(device: device, samples: samples); plain.occlusionCulling = false
            for angle: Float in [0.0, 0.6, 1.4] {
                // The second frame draws pass 1 from the first frame's 4-sided lists.
                _ = try await render(thin, source: source, owner: owner, style: turned(angle + 0.01))
                let frame = try await render(thin, source: source, owner: owner, style: turned(angle))
                let a = try pixels(frame.texture, device: device)
                let everyBead = try await render(plain, source: source, owner: owner, style: turned(angle))
                let b = try pixels(everyBead.texture, device: device)
                let background = Array(b[0..<4])
                var covered = 0, mismatched = 0, sumA = 0, sumB = 0
                for p in stride(from: 0, to: b.count, by: 4) {
                    let inA = Array(a[p..<p + 4]) != background, inB = Array(b[p..<p + 4]) != background
                    if inB { covered += 1 }
                    if inA != inB { mismatched += 1 }
                    if inA && inB { sumA += Int(a[p]) + Int(a[p + 1]) + Int(a[p + 2]); sumB += Int(b[p]) + Int(b[p + 1]) + Int(b[p + 2]) }
                }
                XCTAssertGreaterThan(covered, 1000)
                XCTAssertLessThanOrEqual(mismatched, covered / 50, "angle \(angle): \(mismatched) of \(covered) pixels change coverage")
                XCTAssertEqual(Double(sumA) / Double(max(sumB, 1)), 1, accuracy: 0.03, "angle \(angle): brightness")
            }
        }
        #endif
    }

    func testMovingOverviewPreservesNativeRecordsLayerEdgesAndMarkerMoveOrder() throws {
        let layers = [0..<16, 16..<32]
        var segments = try StudioPreviewMovingOverview.Builder(layers: layers, stride: 96, budget: 8 * 96)
        var markers = try StudioPreviewMovingOverview.Builder(layers: layers, stride: 32, budget: 8 * 32)
        let original = Data((0..<(32 * 96)).map { UInt8(truncatingIfNeeded: $0 / 96) })
        var markerBytes = Data(), mapping = Data()
        for index in 0..<32 {
            var record = Data(repeating: UInt8(index), count: 32)
            var type = Float(3).bitPattern.littleEndian
            withUnsafeBytes(of: &type) { record.replaceSubrange(12..<16, with: $0) }
            markerBytes.append(record)
            var map = Data(repeating: 0, count: 32), move = (UInt64(1) << 40) + UInt64(index)
            move = move.littleEndian
            withUnsafeBytes(of: &move) { map.replaceSubrange(8..<16, with: $0) }
            mapping.append(map)
        }
        for layer in layers {
            // Several chunks exercise selection at a chunk boundary.
            for start in stride(from: layer.lowerBound, to: layer.upperBound, by: 4) {
                let chunk = start..<(start + 4)
                try segments.append(gpu: original.subdata(in: (start * 96)..<((start + 4) * 96)), mapping: nil, chunk: chunk, layer: layer)
                try markers.append(gpu: markerBytes.subdata(in: (start * 32)..<((start + 4) * 32)),
                    mapping: mapping.subdata(in: (start * 32)..<((start + 4) * 32)), chunk: chunk, layer: layer)
            }
        }
        let selected = segments.finish(), points = markers.finish()
        XCTAssertEqual(selected.sourceIndices, [0, 8, 15, 16, 24, 31])
        XCTAssertEqual(points.sourceIndices, selected.sourceIndices)
        XCTAssertLessThanOrEqual(selected.bytes.count, 8 * 96)
        XCTAssertLessThanOrEqual(points.bytes.count, 8 * 32)
        for (offset, source) in selected.sourceIndices.enumerated() {
            XCTAssertEqual(selected.bytes.subdata(in: (offset * 96)..<((offset + 1) * 96)), original.subdata(in: (source * 96)..<((source + 1) * 96)))
            XCTAssertEqual(points.bytes.subdata(in: (offset * 32)..<((offset + 1) * 32)), markerBytes.subdata(in: (source * 32)..<((source + 1) * 32)))
            XCTAssertEqual(points.markerOrders[offset], (UInt64(1) << 40) + UInt64(source) - 1)
        }
        XCTAssertEqual(selected.range(9..<25), 2..<5)
        XCTAssertEqual(points.through((UInt64(1) << 40) + 23, in: points.range(16..<32)), 3..<5)
    }

    func testOverBudgetMovingOverviewReusesVerifiedBuffersAndRestoresExactPixels() async throws {
        let fixture = try await self.fixture()
        let source = try await StudioPreviewStreamSource.open(fixture.prepared, overviewThreshold: 0,
            overviewSegmentBudget: 4 * 96, overviewMarkerBudget: 4 * 32)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        renderer.residentBudget = 0
        var frame: StudioPreviewStreamRenderer.Frame? = try await render(renderer, source: source, owner: owner, style: style())
        let exact = try pixels(try XCTUnwrap(frame).texture, device: device)
        renderer.residentBudget = 1
        let reads = await source.gpuFileReads, builds = await source.overviewBuilds
        for large in [false, true, false] {
            var moving = style(large: large); moving.moving = true
            frame = try await render(renderer, source: source, owner: owner, style: moving)
            let current = try XCTUnwrap(frame)
            XCTAssertTrue(current.statistics.movingOverviewFrame)
            XCTAssertTrue(current.statistics.reducedDetail)
            XCTAssertLessThan(current.statistics.beadInstances, source.index.drawSegments)
            XCTAssertEqual(current.statistics.segmentChunks, 0)
            XCTAssertEqual(current.statistics.markerChunks, 0)
            XCTAssertEqual(current.statistics.slotWrites, 0)
            if large { XCTAssertEqual(current.statistics.overviewUploads, 0) }
        }
        let finalReads = await source.gpuFileReads, finalBuilds = await source.overviewBuilds
        XCTAssertEqual(finalReads, reads); XCTAssertEqual(finalBuilds, builds)
        frame = try await render(renderer, source: source, owner: owner, style: style())
        let restored = try XCTUnwrap(frame)
        XCTAssertFalse(restored.statistics.reducedDetail)
        XCTAssertFalse(restored.statistics.movingOverviewFrame)
        XCTAssertEqual(restored.statistics.beadInstances, source.index.drawSegments)
        XCTAssertEqual(restored.statistics.markerInstances, source.index.drawMarkers)
        XCTAssertEqual(try pixels(restored.texture, device: device), exact)
        frame = nil; await renderer.suspendAndRelease()
    }

    func testMovingOverviewRetirementReentryAndCorruptRebuildRemainSafe() async throws {
        let fixture = try await self.fixture()
        let source = try await StudioPreviewStreamSource.open(fixture.prepared, overviewThreshold: 0,
            overviewSegmentBudget: 4 * 96, overviewMarkerBudget: 4 * 32)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        renderer.residentBudget = 1
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        var moving = style(); moving.moving = true
        var frame: StudioPreviewStreamRenderer.Frame? = try await render(renderer, source: source, owner: owner, style: moving)
        XCTAssertTrue(try XCTUnwrap(frame).statistics.reducedDetail)
        let witnesses = renderer.retirementResourceWitnesses.map(WeakRetirementResource.init)
        frame = nil; await renderer.suspendAndRelease()
        let freed = await wait { witnesses.allSatisfy { $0.value == nil } }
        XCTAssertTrue(freed); XCTAssertTrue(renderer.retirementResourceWitnesses.isEmpty)
        let retained = await source.reusablePayloadBytes
        XCTAssertEqual(retained, 0)
        renderer.resumeAfterRetirement()
        frame = try await render(renderer, source: source, owner: owner, style: moving)
        XCTAssertTrue(try XCTUnwrap(frame).statistics.reducedDetail)
        XCTAssertEqual(try XCTUnwrap(frame).statistics.overviewUploads, 2)
        frame = try await render(renderer, source: source, owner: owner, style: style())
        XCTAssertEqual(try pixels(try XCTUnwrap(frame).texture, device: device), try reference(device: device, fixture: fixture, style: style(), samples: 1))
        frame = nil; await renderer.suspendAndRelease(); renderer.resumeAfterRetirement()
        let changed = fixture.prepared.directory.appendingPathComponent(try XCTUnwrap(source.index.segmentChunks.first).gpu.name)
        var bytes = try Data(contentsOf: changed); bytes[0] ^= 1; try bytes.write(to: changed)
        do { _ = try await render(renderer, source: source, owner: owner, style: moving); XCTFail("A retired overview must reverify changed source bytes") }
        catch StudioPreviewStreamSource.Failure.corruptFile {} catch { XCTFail("Expected corruption refusal, got \(error)") }
        await renderer.suspendAndRelease()
    }

    /// Resting frames larger than the budget keep the exact fenced slot.
    /// A print that fits the exact copy never thins out while it moves, so
    /// iPads with more memory get room for larger prints.
    func testExactCopyBudgetGrowsWithDeviceMemory() {
        let gigabyte: UInt64 = 1 << 30, megabyte = 1024 * 1024
        XCTAssertEqual(StudioPreviewStreamRenderer.exactCopyBudget(physicalMemory: 8 * gigabyte), 640 * megabyte)
        XCTAssertEqual(StudioPreviewStreamRenderer.exactCopyBudget(physicalMemory: 12 * gigabyte - 300_000_000), 1024 * megabyte)
        XCTAssertEqual(StudioPreviewStreamRenderer.exactCopyBudget(physicalMemory: 16 * gigabyte - 300_000_000), 1536 * megabyte)
        // The owner's 6-million-line print (about 0.7 GB) must fit on a 16 GB iPad.
        XCTAssertGreaterThan(StudioPreviewStreamRenderer.exactCopyBudget(physicalMemory: 16 * gigabyte - 300_000_000), 6_500_000 * 96 + 100 * megabyte)
        XCTAssertEqual(StudioPreviewStreamRenderer.defaultResidentBudget,
                       StudioPreviewStreamRenderer.exactCopyBudget(physicalMemory: ProcessInfo.processInfo.physicalMemory))
    }

    func testSourceOverTheResidentBudgetUsesTheSlotExactly() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        renderer.residentBudget = source.index.drawSegments * 96 + source.index.drawMarkers * 32 - 1
        for selected in [style(top: 517), style(top: 40), style(top: 517, lowest: 300)] {
            let frame = try await render(renderer, source: source, owner: owner, style: selected)
            XCTAssertEqual(try pixels(frame.texture, device: device), try reference(device: device, fixture: fixture, style: selected, samples: 1))
            XCTAssertFalse(frame.statistics.residentFrame)
            XCTAssertEqual(frame.statistics.residentUploads, 0); XCTAssertEqual(frame.statistics.residentBytes, 0)
            XCTAssertGreaterThan(frame.statistics.slotWrites, 0)
            XCTAssertLessThanOrEqual(frame.statistics.largestRead, frame.statistics.slotCapacity)
        }
    }

    /// A new source never draws or keeps the previous one; a changed chunk
    /// file never reaches the screen: the verified copy keeps drawing, and a
    /// copy made again after release refuses the changed file.
    func testResidentCopyIsPerSourceAndNeverShowsAChangedChunkFile() async throws {
        let fixture = try await self.fixture(manyLayers: true)
        let first = try await StudioPreviewStreamSource.open(fixture.prepared), second = try await StudioPreviewStreamSource.open(fixture.prepared)
        XCTAssertNotEqual(first.identity, second.identity)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let a = try await render(renderer, source: first, owner: owner, style: style(top: 517))
        let b = try await render(renderer, source: second, owner: owner, style: style(top: 517))
        XCTAssertEqual(b.statistics.residentUploads, second.index.segmentChunks.filter { $0.draw.count > 0 }.count + second.index.markerChunks.count,
                       "The new source reads and verifies its own files")
        XCTAssertEqual(b.statistics.residentBytes, a.statistics.residentBytes, "Only the current source stays resident")
        XCTAssertEqual(try pixels(b.texture, device: device), try pixels(a.texture, device: device))
        let last = try XCTUnwrap(fixture.prepared.index.segmentChunks.last)
        let url = fixture.prepared.directory.appendingPathComponent(last.gpu.name)
        var bytes = try Data(contentsOf: url); bytes[0] ^= 1; try bytes.write(to: url)
        let c = try await render(renderer, source: second, owner: owner, style: style(top: 516))
        XCTAssertEqual(c.statistics.residentUploads, 0)
        XCTAssertEqual(try pixels(c.texture, device: device), try reference(device: device, fixture: fixture, style: style(top: 516), samples: 1))
        renderer.releaseResident()
        do { _ = try await render(renderer, source: second, owner: owner, style: style(top: 515)); XCTFail("A changed chunk file must refuse the copy") }
        catch StudioPreviewStreamSource.Failure.corruptFile {} catch { XCTFail("Expected corrupt-file refusal, got \(error)") }
        XCTAssertTrue(renderer.completedFrame?.texture === c.texture, "The last complete frame stays on screen")
    }

    private final class WeakRetirementResource {
        weak var value: AnyObject?
        init(_ value: AnyObject) { self.value = value }
    }
    private final class RealRendererRetirement: StudioPreviewResourceParticipant {
        let renderer: StudioPreviewStreamRenderer
        var suspended = false
        init(_ renderer: StudioPreviewStreamRenderer) { self.renderer = renderer }
        func beginPreviewResourceSuspension() { suspended = true; renderer.cancel(clearFrame: true) }
        func finishPreviewResourceSuspension() async throws { await renderer.suspendAndRelease() }
        func resumePreviewResources() { suspended = false; renderer.resumeAfterRetirement() }
    }

    func testSliceRetirementWaitsForActualGPUReleasesBuffersAndReloadsIdenticalPixels() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 1)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        var warm: StudioPreviewStreamRenderer.Frame? = try await render(renderer, source: source, owner: owner, style: style())
        let originalPixels = try pixels(try XCTUnwrap(warm).texture, device: device)
        XCTAssertGreaterThan(try XCTUnwrap(warm).statistics.residentBytes, 0)
        warm = nil
        let witnesses = renderer.retirementResourceWitnesses.map(WeakRetirementResource.init)
        XCTAssertGreaterThan(witnesses.count, 2, "Actual resident buffers and reusable targets were allocated")
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1; renderer.resumeAfterRetirement() }
        blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        var lateFrames = 0, rejected = 0
        renderer.request(source: source, owner: owner, style: style(green: true), publish: { _ in lateFrames += 1 }, fail: { _ in })
        let submitted = await wait { renderer.statistics.pending > 0 }; XCTAssertTrue(submitted)
        let participant = RealRendererRetirement(renderer), gate = StudioPreviewResourceRetirement()
        gate.register(participant)
        var acknowledged = false
        let retirement = Task { let lease = try await gate.acquire(); acknowledged = true; return lease }
        let suspended = await wait { participant.suspended }; XCTAssertTrue(suspended)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(acknowledged, "The native boundary cannot pass a GPU command held on a real event")
        XCTAssertTrue(witnesses.contains { $0.value != nil }, "GPU ownership is still live before the event completes")
        renderer.request(source: source, owner: owner, style: style(), publish: { _ in lateFrames += 1 }, fail: { error in
            if error is CancellationError { rejected += 1 }
        })
        XCTAssertEqual(rejected, 1, "A suspended renderer cannot repopulate caches")
        event.signaledValue = 1
        let lease = try await retirement.value
        XCTAssertTrue(acknowledged); XCTAssertTrue(gate.isSuspended); XCTAssertEqual(lateFrames, 0)
        let freed = await wait { witnesses.allSatisfy { $0.value == nil } }
        XCTAssertTrue(freed, "Weak references prove actual Metal resource destruction, beyond a zero counter")
        XCTAssertTrue(renderer.retirementResourceWitnesses.isEmpty); XCTAssertNil(renderer.completedFrame)
        gate.release(lease); XCTAssertFalse(gate.isSuspended); XCTAssertFalse(participant.suspended)
        let reloaded = try await render(renderer, source: source, owner: owner, style: style())
        XCTAssertEqual(try pixels(reloaded.texture, device: device), originalPixels)
        XCTAssertGreaterThan(reloaded.statistics.residentUploads, 0, "The preserved archive rebuilds the exact preview")
    }

    func testRepeatedInactiveRetirementFreesActualResourcesAndRestoresExactPixels() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 4)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let gate = StudioPreviewResourceRetirement(), participant = RealRendererRetirement(renderer)
        gate.register(participant)
        var reference: [UInt8]?
        for cycle in 0..<12 {
            var frame: StudioPreviewStreamRenderer.Frame? = try await render(renderer, source: source, owner: owner, style: style(top: 517))
            let actual = try pixels(try XCTUnwrap(frame).texture, device: device)
            if let reference { XCTAssertTrue(actual == reference, "Cycle \(cycle) must preserve every pixel; changed bytes: \(zip(actual, reference).filter { $0.0 != $0.1 }.count)") }
            else { reference = actual }
            let witnesses = renderer.retirementResourceWitnesses.map(WeakRetirementResource.init)
            XCTAssertGreaterThan(witnesses.count, 2); frame = nil
            gate.releaseInactiveResources()
            XCTAssertTrue(participant.suspended, "Leaving Preview fences new draws immediately")
            let finished = await wait { !participant.suspended && gate.pendingDisplacedDrainsForTesting == 0 }
            XCTAssertTrue(finished)
            let freed = await wait { witnesses.allSatisfy { $0.value == nil } }
            XCTAssertTrue(freed, "Cycle \(cycle) retained a real Metal resource")
            XCTAssertNil(renderer.completedFrame); XCTAssertTrue(renderer.retirementResourceWitnesses.isEmpty)
            XCTAssertFalse(gate.isSuspended)
        }
    }

    func testHostedPreviewLeaveReentryReleasesResourcesAndChromeDoesNotRefitManualCamera() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let nextFixture = try await self.fixture(manyLayers: true), next = try await StudioPreviewStreamSource.open(nextFixture.prepared)
        var canvas = StudioViewport(meshes: [], preview: SlicePreview(stream: source), layer: 1,
            selectedObjectID: nil, showPreview: true, bedSize: SIMD2(256, 256), onSelect: { _ in })
        canvas.previewProjectID = UUID()
        let controller = UIHostingController(rootView: canvas)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }, window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 384, height: 384); window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        controller.view.frame = window.bounds; controller.view.layoutIfNeeded()
        var views = [controller.view!], metal: MTKView?
        while let view = views.popLast() { if let value = view as? MTKView { metal = value }; views.append(contentsOf: view.subviews) }
        let metalView = try XCTUnwrap(metal), coordinator = try XCTUnwrap(metalView.delegate as? StudioViewport.Coordinator)
        let initiallyReady = await wait { coordinator.previewStreamTestSource == source.identity }; XCTAssertTrue(initiallyReady)
        let automatic = coordinator.previewCameraTestState
        coordinator.previewTestZoom(by: 0.8, toward: CGPoint(x: 192, y: 192))
        let manual = coordinator.previewCameraTestState
        XCTAssertNotEqual(manual.distance, automatic.distance, "The test must exercise a real camera movement")
        XCTAssertFalse(manual.automatic)
        canvas.previewOcclusion.top += 1; controller.rootView = canvas
        let chromeUpdated = await wait { coordinator.previewCameraTestInsets.top == canvas.previewOcclusion.top }
        XCTAssertTrue(chromeUpdated, "The actual viewport must consume the chrome update before checking camera stability")
        XCTAssertEqual(coordinator.previewCameraTestState.target, manual.target)
        XCTAssertEqual(coordinator.previewCameraTestState.distance, manual.distance)
        XCTAssertFalse(coordinator.previewCameraTestState.automatic, "A tiny chrome measurement cannot reset a manual zoom")
        for cycle in 0..<6 {
            let witnesses = coordinator.previewStreamTestRetirementWitnesses.map(WeakRetirementResource.init)
            XCTAssertFalse(witnesses.isEmpty)
            canvas.showPreview = false; controller.rootView = canvas
            let retired = await wait {
                coordinator.previewStreamTestSource == nil && !coordinator.previewStreamTestRetiring &&
                    coordinator.previewStreamTestRetirementWitnesses.isEmpty
            }
            XCTAssertTrue(retired, "Cycle \(cycle) must release resources without an app restart")
            let freed = await wait { witnesses.allSatisfy { $0.value == nil } }; XCTAssertTrue(freed)
            let chosen = cycle.isMultiple(of: 2) ? next : source
            canvas.preview = SlicePreview(stream: chosen); canvas.layer = cycle.isMultiple(of: 2) ? 517 : 1
            canvas.showPreview = true; controller.rootView = canvas
            let ready = await wait { coordinator.previewStreamTestSource == chosen.identity && !coordinator.previewStreamTestRetiring }
            XCTAssertTrue(ready, "Only the latest source can become visible after reentry")
        }
        // Return with a new source while the old source is still owned by the
        // GPU. A manual camera adjustment made during the drain must survive.
        let device = try XCTUnwrap(metalView.device), queue = try XCTUnwrap(coordinator.previewStreamTestQueue)
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }
        blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        coordinator.previewTestZoom(by: 0.95, toward: CGPoint(x: 192, y: 192))
        let held = await wait { coordinator.previewStreamTestPendingCommands > 0 }; XCTAssertTrue(held)
        canvas.showPreview = false; controller.rootView = canvas
        let leaving = await wait { coordinator.previewStreamTestRetiring }; XCTAssertTrue(leaving)
        canvas.preview = SlicePreview(stream: next); canvas.layer = 517; canvas.showPreview = true; controller.rootView = canvas
        let replaced = await wait { coordinator.previewStreamTestInputSource == next.identity }; XCTAssertTrue(replaced)
        coordinator.previewTestZoom(by: 0.9, toward: CGPoint(x: 192, y: 192))
        let returningCamera = coordinator.previewCameraTestState
        XCTAssertFalse(returningCamera.automatic); XCTAssertNil(coordinator.previewStreamTestSource)
        event.signaledValue = 1
        let returned = await wait { coordinator.previewStreamTestSource == next.identity && !coordinator.previewStreamTestRetiring }
        XCTAssertTrue(returned)
        XCTAssertEqual(coordinator.previewCameraTestState.target, returningCamera.target)
        XCTAssertEqual(coordinator.previewCameraTestState.distance, returningCamera.distance)
        XCTAssertFalse(coordinator.previewCameraTestState.automatic)
    }

    @MainActor private final class FailingRetirementParticipant: StudioPreviewResourceParticipant {
        var shouldFail = true, suspended = false
        func beginPreviewResourceSuspension() { suspended = true }
        func finishPreviewResourceSuspension() async throws {
            if shouldFail { throw NSError(domain: "RetirementFenceTest", code: 1) }
        }
        func resumePreviewResources() { suspended = false }
    }
    func testCurrentParticipantFenceFailureStaysSuspendedUntilSuccessfulRetry() async throws {
        let participant = FailingRetirementParticipant(), gate = StudioPreviewResourceRetirement()
        gate.register(participant)
        do { _ = try await gate.acquire(); XCTFail("A failed graphics fence cannot acknowledge resource retirement") }
        catch { XCTAssertTrue(participant.suspended); XCTAssertFalse(gate.isSuspended) }
        participant.shouldFail = false
        let lease = try await gate.acquire()
        XCTAssertTrue(participant.suspended); gate.release(lease)
        XCTAssertFalse(participant.suspended)
    }
    func testSuccessfullyRetiredFailedOwnerIsReleasedBeforeReplacementResumes() async throws {
        let gate = StudioPreviewResourceRetirement()
        var old: FailingRetirementParticipant? = FailingRetirementParticipant()
        weak let weakOld = old
        gate.register(try XCTUnwrap(old))
        do { _ = try await gate.acquire(); XCTFail("A failed fence cannot succeed") } catch {}
        old?.shouldFail = false
        gate.unregister(try XCTUnwrap(old))
        let next = FailingRetirementParticipant(); next.shouldFail = false
        gate.register(next); old = nil
        XCTAssertTrue(next.suspended, "Replacement must wait for the prior failed owner to finish retiring")
        let resumed = await wait { !next.suspended }; XCTAssertTrue(resumed)
        let freed = await wait { weakOld == nil }; XCTAssertTrue(freed, "Successful retirement must release the old failure ledger's strong owner")
    }

    func testNewViewportWaitsForDisplacedActualGPUWithoutAnySliceLease() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let oldRenderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 1)
        let nextRenderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        _ = try await render(oldRenderer, source: source, owner: owner, style: style())
        let witnesses = oldRenderer.retirementResourceWitnesses.map(WeakRetirementResource.init)
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }
        blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        oldRenderer.request(source: source, owner: owner, style: style(green: true), publish: { _ in XCTFail("Retired source published") }, fail: { _ in })
        let held = await wait { oldRenderer.statistics.pending > 0 }; XCTAssertTrue(held)
        let gate = StudioPreviewResourceRetirement(), old = RealRendererRetirement(oldRenderer), next = RealRendererRetirement(nextRenderer)
        gate.register(old); gate.unregister(old); gate.register(next)
        XCTAssertFalse(gate.isSuspended, "This path deliberately has no native-slice lease")
        XCTAssertTrue(next.suspended, "The new viewport cannot populate another resident cache while the old GPU owns one")
        try await Task.sleep(for: .milliseconds(30)); XCTAssertTrue(next.suspended)
        event.signaledValue = 1
        let resumed = await wait { !next.suspended }; XCTAssertTrue(resumed)
        let freed = await wait { witnesses.allSatisfy { $0.value == nil } }; XCTAssertTrue(freed)
        let frame = try await render(nextRenderer, source: source, owner: owner, style: style())
        XCTAssertEqual(frame.source, source.identity)
    }

    func testModelFailedAndCancelledNewSliceRetiresGPUKeepsOutputsAndUndoThenRetries() async throws {
        let storage = try root(), fixture = try await self.fixture()
        let source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 1)
        let participant = RealRendererRetirement(renderer)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        func bytes(in folder: URL) throws -> [String: Data] {
            guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return [:] }
            var result: [String: Data] = [:]
            for case let file as URL in enumerator where (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true {
                result[file.path] = try Data(contentsOf: file)
            }
            return result
        }
        // No viewport participant or retirement lease: source-identical 124.5
        // start/open establishes the baseline volatile Undo contract independently.
        let controlStorage = try root()
        let control = StudioModel(autosavePolicy: .immediate, storageRoot: controlStorage)
        await control.start(); XCTAssertNil(control.error)
        await control.addShape(.cube, size: 5); XCTAssertNil(control.error)
        await control.rename(try XCTUnwrap(control.objects.first), to: "Baseline cold reopen")
        XCTAssertNil(control.error); XCTAssertTrue(control.canUndo)
        let controlHistory = try bytes(in: controlStorage.appendingPathComponent("Projects"))
        let controlGeometry = control.meshes.map(\.vertices), controlSettings = control.effectiveSettings
        let controlReopened = StudioModel(autosavePolicy: .immediate, storageRoot: controlStorage)
        await controlReopened.start(); XCTAssertNil(controlReopened.error)
        XCTAssertEqual(controlReopened.objects.first?.name, "Baseline cold reopen")
        XCTAssertFalse(controlReopened.canUndo); XCTAssertFalse(controlReopened.canRedo)
        XCTAssertEqual(controlReopened.meshes.map(\.vertices), controlGeometry)
        XCTAssertEqual(studioSettingsDifference(controlSettings, controlReopened.effectiveSettings), [], "Settings changed across a cold reopen")
        XCTAssertEqual(try bytes(in: controlStorage.appendingPathComponent("Projects")), controlHistory)
        var calls = 0, failResult = false
        var observedGate: StudioPreviewResourceRetirement?
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: storage, responseInterceptor: { request, result in
            if ["slice", "slice_package", "slice_all_package"].contains(request["command"] as? String ?? "") {
                calls += 1
                XCTAssertTrue(observedGate?.isSuspended == true)
                XCTAssertTrue(renderer.retirementResourceWitnesses.isEmpty, "Every actual native result occurs within the retired ownership interval")
                if failResult { return ["success": false, "error": "Injected completed-slice result failure"] }
            }
            return result
        })
        observedGate = model.previewResourceRetirement
        await model.start(); XCTAssertNil(model.error)
        await model.addShape(.cube, size: 5); await model.slice(); XCTAssertNil(model.error)
        XCTAssertEqual(calls, 1)
        let originalName = try XCTUnwrap(model.objects.first).name
        let originalGeometry = model.meshes.map(\.vertices), originalSettings = model.effectiveSettings
        let firstOutput = try bytes(in: storage.appendingPathComponent("Slices"))
        XCTAssertFalse(firstOutput.isEmpty)
        await model.slice(); XCTAssertEqual(calls, 1, "Same-revision repeat still reuses the qualified result")
        await model.rename(try XCTUnwrap(model.objects.first), to: "Retirement failure")
        let failedRevision = model.documentRevision
        let historyBefore = try bytes(in: storage.appendingPathComponent("Projects"))
        _ = try await render(renderer, source: source, owner: owner, style: style())
        XCTAssertFalse(renderer.retirementResourceWitnesses.isEmpty)
        model.previewResourceRetirement.register(participant); failResult = true
        await model.slice()
        XCTAssertEqual(calls, 2); XCTAssertNotNil(model.error); XCTAssertFalse(model.slicing)
        XCTAssertFalse(participant.suspended); XCTAssertFalse(model.previewResourceRetirement.isSuspended)
        XCTAssertEqual(model.documentRevision, failedRevision); XCTAssertEqual(model.objects.first?.name, "Retirement failure")
        XCTAssertEqual(try bytes(in: storage.appendingPathComponent("Projects")), historyBefore)
        for (path, data) in firstOutput { XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), data) }
        await model.undo(); XCTAssertEqual(model.objects.first?.name, originalName)
        await model.redo(); XCTAssertEqual(model.objects.first?.name, "Retirement failure")
        await model.rename(try XCTUnwrap(model.objects.first), to: "Retirement cancellation")
        let cancelledRevision = model.documentRevision
        failResult = false
        _ = try await render(renderer, source: source, owner: owner, style: style())
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }
        blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        renderer.request(source: source, owner: owner, style: style(green: true), publish: { _ in XCTFail("Cancelled source published") }, fail: { _ in })
        let held = await wait { renderer.statistics.pending > 0 }; XCTAssertTrue(held)
        let cancelled = Task { await model.slice() }
        let retiring = await wait { model.previewResourceRetirement.isSuspended }; XCTAssertTrue(retiring)
        cancelled.cancel(); event.signaledValue = 1; await cancelled.value
        XCTAssertEqual(calls, 2, "Cancellation during retirement cannot enter native slicing")
        XCTAssertFalse(model.slicing); XCTAssertFalse(participant.suspended); XCTAssertFalse(model.previewResourceRetirement.isSuspended)
        XCTAssertEqual(model.documentRevision, cancelledRevision)
        await model.slice(); XCTAssertNil(model.error); XCTAssertEqual(calls, 3)
        XCTAssertNotNil(model.preview); XCTAssertTrue(model.hasCurrentPrintPackage)
        XCTAssertEqual(model.meshes.map(\.vertices), originalGeometry); XCTAssertEqual(model.effectiveSettings, originalSettings)
        for (path, data) in firstOutput { XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), data) }
        _ = try await render(renderer, source: source, owner: owner, style: style())
        XCTAssertFalse(renderer.retirementResourceWitnesses.isEmpty)
        await model.prepareAllPlatesSlicedPackageExport()
        XCTAssertNil(model.error); XCTAssertEqual(calls, 4, "Direct all-plate native packaging also crosses the retirement fence")
        XCTAssertFalse(model.previewResourceRetirement.isSuspended)
        for (path, data) in firstOutput { XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), data) }
        // Reopen uses the unchanged 124.5 native open contract: persisted versions
        // survive, while its in-memory Undo/Redo stack starts empty.
        let durableHistory = try bytes(in: storage.appendingPathComponent("Projects"))
        XCTAssertTrue(durableHistory.keys.contains { $0.hasSuffix(".json") })
        let reopened = StudioModel(autosavePolicy: .immediate, storageRoot: storage)
        await reopened.start(); XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.objects.first?.name, "Retirement cancellation")
        XCTAssertEqual(reopened.meshes.map(\.vertices), originalGeometry)
        XCTAssertEqual(studioSettingsDifference(originalSettings, reopened.effectiveSettings), [], "Settings changed across a cold reopen")
        XCTAssertEqual(try bytes(in: storage.appendingPathComponent("Projects")), durableHistory)
        XCTAssertFalse(reopened.canUndo); XCTAssertFalse(reopened.canRedo)
        // start() applies the baseline derived-cache sweep. Prior output bytes
        // were verified across failure/cancellation/retry above; Projects and
        // their persisted history sidecars must survive cold reopen byte-exact.
    }

    @MainActor private final class RetirementPause {
        var entered = false
        private var continuation: CheckedContinuation<Void, Never>?
        func pause() async {
            entered = true
            await withCheckedContinuation { continuation = $0 }
        }
        func release() { continuation?.resume(); continuation = nil }
    }

    func testRetirementJoinsBuriedCPUAfterMemoryWarningDropsCurrentJob() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let entered = DispatchSemaphore(value: 0), leave = DispatchSemaphore(value: 0)
        renderer.buriedEnabled = true
        renderer.buriedBeforeRunForTesting = { entered.signal(); leave.wait() }
        defer { leave.signal(); renderer.buriedBeforeRunForTesting = nil; renderer.resumeAfterRetirement() }
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        var warm: StudioPreviewStreamRenderer.Frame? = try await render(renderer, source: source, owner: owner, style: style(top: 517))
        XCTAssertGreaterThan(try XCTUnwrap(warm).statistics.residentBytes, 0); warm = nil
        XCTAssertTrue(renderer.enqueueBuriedCPUForTesting(source), "The production CPU queue owns actual resident buffers; simulator GPU occlusion remains disabled")
        var started = false
        let running = await wait { if !started { started = entered.wait(timeout: .now()) == .success }; return started }
        XCTAssertTrue(running, "Actual buried classification reached its utility-queue work")
        let segment = WeakRetirementResource(try XCTUnwrap(renderer.retirementResourceWitnesses.first))
        renderer.releaseResident() // exactly the independent-pointer path used by a memory warning
        XCTAssertTrue(renderer.retirementResourceWitnesses.isEmpty)
        XCTAssertNotNil(segment.value, "The held CPU producer still owns the actual segments buffer")
        let gate = StudioPreviewResourceRetirement(), participant = RealRendererRetirement(renderer)
        gate.register(participant)
        var acknowledged = false
        let pending = Task { let token = try await gate.acquire(); acknowledged = true; return token }
        let suspended = await wait { participant.suspended }; XCTAssertTrue(suspended)
        try await Task.sleep(for: .milliseconds(30)); XCTAssertFalse(acknowledged)
        leave.signal(); let token = try await pending.value
        let freed = await wait { segment.value == nil }; XCTAssertTrue(freed)
        XCTAssertTrue(acknowledged); gate.release(token)
    }

    func testReplacementCannotLoseDisplacedViewportDrain() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let oldRenderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 1)
        let nextRenderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        _ = try await render(oldRenderer, source: source, owner: owner, style: style())
        let witnesses = oldRenderer.retirementResourceWitnesses.map(WeakRetirementResource.init)
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }
        blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        oldRenderer.request(source: source, owner: owner, style: style(green: true), publish: { _ in XCTFail("Displaced source published") }, fail: { _ in })
        let held = await wait { oldRenderer.statistics.pending > 0 }; XCTAssertTrue(held)
        let gate = StudioPreviewResourceRetirement()
        var old: RealRendererRetirement? = RealRendererRetirement(oldRenderer)
        let next = RealRendererRetirement(nextRenderer)
        gate.register(try XCTUnwrap(old))
        gate.unregister(try XCTUnwrap(old)); gate.register(next); old = nil
        var acknowledged = false
        let pending = Task { let token = try await gate.acquire(); acknowledged = true; return token }
        let suspended = await wait { next.suspended }; XCTAssertTrue(suspended)
        try await Task.sleep(for: .milliseconds(30)); XCTAssertFalse(acknowledged)
        event.signaledValue = 1; let token = try await pending.value
        let freed = await wait { witnesses.allSatisfy { $0.value == nil } }; XCTAssertTrue(freed)
        XCTAssertTrue(acknowledged); gate.release(token); XCTAssertFalse(next.suspended)
    }

    func testCancelledUninstalledProducerIsJoinedAndItsRealPreloadReleased() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), pause = RetirementPause()
        let gate = StudioPreviewResourceRetirement()
        var witness: WeakRetirementResource?
        let producer = Task<SlicePreview, Error> {
            let made = try await StudioPreviewStreamRenderer.makeResidentCopy(of: source, device: device,
                budget: StudioPreviewStreamRenderer.defaultResidentBudget, cancelled: StudioPreviewStreamCancellation())
            let copy = try XCTUnwrap(made)
            witness = WeakRetirementResource(try XCTUnwrap(copy.segments))
            await source.setPreloadedResident(copy)
            await pause.pause() // deliberately completes late despite cancellation
            return SlicePreview(stream: source)
        }
        defer { pause.release() }
        let started = await wait { pause.entered }; XCTAssertTrue(started)
        gate.retainCancelled(producer)
        var acknowledged = false
        let pending = Task { let token = try await gate.acquire(); acknowledged = true; return token }
        let suspending = await wait { gate.isSuspended }; XCTAssertTrue(suspending)
        try await Task.sleep(for: .milliseconds(30)); XCTAssertFalse(acknowledged)
        XCTAssertNotNil(witness?.value, "The source is not installed in any viewport, but owns a real GPU preload")
        pause.release(); let token = try await pending.value
        let freed = await wait { witness?.value == nil }; XCTAssertTrue(freed)
        let retained = await source.takePreloadedResident(); XCTAssertNil(retained)
        XCTAssertTrue(acknowledged); gate.release(token)
    }

    func testNewViewportWaitsForCancelledPreloadProducerWithoutAnySliceLease() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), pause = RetirementPause()
        let gate = StudioPreviewResourceRetirement(), renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let participant = RealRendererRetirement(renderer)
        var witness: WeakRetirementResource?
        let producer = Task<SlicePreview, Error> {
            let made = try await StudioPreviewStreamRenderer.makeResidentCopy(of: source, device: device,
                budget: StudioPreviewStreamRenderer.defaultResidentBudget, cancelled: StudioPreviewStreamCancellation())
            let copy = try XCTUnwrap(made)
            witness = WeakRetirementResource(try XCTUnwrap(copy.segments))
            await source.setPreloadedResident(copy)
            await pause.pause()
            return SlicePreview(stream: source)
        }
        defer { pause.release() }
        let started = await wait { pause.entered }; XCTAssertTrue(started)
        gate.retainCancelled(producer); gate.register(participant)
        XCTAssertFalse(gate.isSuspended, "No native slicing lease is involved")
        XCTAssertTrue(participant.suspended)
        try await Task.sleep(for: .milliseconds(30)); XCTAssertTrue(participant.suspended)
        XCTAssertNotNil(witness?.value)
        pause.release()
        let resumed = await wait { !participant.suspended }; XCTAssertTrue(resumed)
        let freed = await wait { witness?.value == nil }; XCTAssertTrue(freed)
        let preload = await source.takePreloadedResident(); XCTAssertNil(preload)
    }

    @MainActor private final class TwiceRetiredParticipant: StudioPreviewResourceParticipant {
        let first = RetirementPause(), second = RetirementPause()
        var calls = 0, suspended = false
        func beginPreviewResourceSuspension() { suspended = true }
        func finishPreviewResourceSuspension() async throws {
            calls += 1
            if calls == 1 { await first.pause() }
            else { await second.pause() }
        }
        func resumePreviewResources() { suspended = false }
    }
    func testSameOwnerReplacementDrainCannotBeErasedByAnEarlierAwait() async throws {
        let gate = StudioPreviewResourceRetirement(), participant = TwiceRetiredParticipant()
        defer { participant.first.release(); participant.second.release(); gate.afterDisplacedDrainForTesting = nil }
        gate.register(participant); gate.unregister(participant); gate.register(participant)
        let first = await wait { participant.first.entered }; XCTAssertTrue(first)
        var reRegistered = false
        gate.afterDisplacedDrainForTesting = {
            gate.afterDisplacedDrainForTesting = nil
            // Force completion cleanup between the captured await and its removal.
            let removed = await self.wait { gate.pendingDisplacedDrainsForTesting == 0 }
            XCTAssertTrue(removed)
            gate.unregister(participant)
            let second = await self.wait { participant.second.entered }; XCTAssertTrue(second)
            reRegistered = true
        }
        var acknowledged = false, captured = false
        gate.beforeDisplacedDrainForTesting = { captured = true }
        let pending = Task { let token = try await gate.acquire(); acknowledged = true; return token }
        let awaitingFirst = await wait { captured }; XCTAssertTrue(awaitingFirst)
        participant.first.release()
        let replaced = await wait { reRegistered }; XCTAssertTrue(replaced)
        try await Task.sleep(for: .milliseconds(30)); XCTAssertFalse(acknowledged)
        participant.second.release(); let token = try await pending.value
        XCTAssertTrue(acknowledged); gate.release(token)
    }

    func testRealGPUWholeHeightCutsMovesAndMarkersMatchOneBufferBaselineAtOneAndFourSamples() async throws {
        let fixture = try await self.fixture(objectLabels: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        for samples in [1, 4] {
            let renderer = try StudioPreviewStreamRenderer(device: device, samples: samples)
            let styles = [style(), style(top: 1, lowest: 1), style(top: 0, fraction: 0.5), style(top: 0, fraction: 0.75),
                          style(hidden: SIMD4(1 << 2, 0, 0, 0)), style(hidden: SIMD4(0, 0, 1 << 1, 0))]
                + StudioPreviewColorMode.allCases.map { style(mode: $0) }
            for style in styles {
                let frame = try await render(renderer, source: source, owner: owner, style: style)
                let expected = try reference(device: device, fixture: fixture, style: style, samples: samples)
                let actual = try pixels(frame.texture, device: device)
                XCTAssertTrue(actual == expected, "Production pixel mismatch: samples=\(samples), layer=\(style.top), fraction=\(String(describing: style.fraction)); different bytes=\(zip(actual, expected).filter { $0.0 != $0.1 }.count)")
                let draw = try XCTUnwrap(Draw.prepare(segments: fixture.rows, markers: fixture.markers))
                let range = StudioPreviewDraw.range(layers: draw.layers, top: style.top, lowest: style.lowest, moveFraction: style.fraction)
                XCTAssertEqual(frame.statistics.beadInstances, range.count, "Every visible source instance crosses the chunk boundary exactly once")
                XCTAssertEqual(frame.statistics.travelInstances, range.count)
                XCTAssertEqual(frame.statistics.beadTriangles, range.count * StudioPreviewBeadGeometry.octagonal.indices.count / 3)
                XCTAssertEqual(frame.statistics.maximumPending, 1)
                XCTAssertEqual(frame.statistics.slotCapacity, 9_600_000)
                XCTAssertLessThanOrEqual(frame.statistics.largestRead, 9_600_000)
                XCTAssertTrue(actual.enumerated().contains { $0.offset % 4 != 3 && $0.element > 0 })
            }
        }
    }

    func testExactArcMarkerPrefixAcrossPartsKeepsLargeSourceMoveIdentity() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let cancellation = StudioPreviewStreamCancellation()
        let half = try await source.plan(top: 0, lowest: nil, fraction: 0.5, cancelled: cancellation)
        let reached = try await source.plan(top: 0, lowest: nil, fraction: 0.75, cancelled: cancellation)
        XCTAssertEqual(half.segments, 0..<2); XCTAssertEqual(reached.segments, 0..<3)
        if case .through(let move) = half.markerCutoff { XCTAssertEqual(move, UInt64(1 << 40)) }
        else { XCTFail("An incomplete arc must stop before its seam") }
        if case .through(let move) = reached.markerCutoff { XCTAssertEqual(move, UInt64((1 << 40) + 1)) }
        else { XCTFail("The completed arc must reach its seam") }
        let chunk = try XCTUnwrap(fixture.prepared.index.markerChunks.first { $0.layer == 0 })
        let gpu = try await source.data(chunk.gpu, cancelled: cancellation)
        let mapping = try await source.data(chunk.mapping, cancelled: cancellation)
        XCTAssertEqual(StudioPreviewStreamSource.markerCount(chunk, plan: half, gpu: gpu, mapping: mapping), 0)
        XCTAssertEqual(StudioPreviewStreamSource.markerCount(chunk, plan: reached, gpu: gpu, mapping: mapping), 1)
    }

    func testGPUCompletionFencesSlotReuseAndOnlyLatestGenerationPublishes() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 4)
        // The fenced upload slot: the path for chunks outside the resident budget.
        renderer.residentBudget = 0
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let first = try await render(renderer, source: source, owner: owner, style: style())
        let firstBytes = try pixels(first.texture, device: device)
        // A real GPU wait ahead of the stream's first command. No test-only
        // renderer path or fake completion callback is involved.
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }
        blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        var published: [StudioPreviewStreamRenderer.Frame] = [], failures = 0
        renderer.request(source: source, owner: owner, style: style(top: 0), publish: { published.append($0) }, fail: { _ in failures += 1 })
        let held = await wait { renderer.statistics.pending == 1 && renderer.statistics.slotWrites == 1 }
        XCTAssertTrue(held)
        renderer.request(source: source, owner: owner, style: style(green: true), publish: { published.append($0) }, fail: { _ in failures += 1 })
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(renderer.statistics.slotWrites, 1, "A new generation cannot overwrite the leased GPU slot")
        XCTAssertEqual(renderer.statistics.commands, 1)
        XCTAssertTrue(published.isEmpty); XCTAssertEqual(failures, 0)
        XCTAssertTrue(renderer.completedFrame?.texture === first.texture)
        event.signaledValue = 1
        let finished = await wait { published.count == 1 || failures > 0 }
        XCTAssertTrue(finished); XCTAssertEqual(failures, 0); XCTAssertEqual(published.count, 1)
        let latest = try XCTUnwrap(published.first)
        XCTAssertTrue(try pixels(first.texture, device: device) == firstBytes, "Replacement rendering never touches the old displayed frame")
        XCTAssertEqual(latest.style, style(green: true))
        XCTAssertTrue(try pixels(latest.texture, device: device) == reference(device: device, fixture: fixture, style: style(green: true), samples: 4))
        let secondEvent = try XCTUnwrap(device.makeSharedEvent()), secondBlocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { secondEvent.signaledValue = 1 }
        secondBlocker.encodeWaitForEvent(secondEvent, value: 1); secondBlocker.commit()
        renderer.request(source: source, owner: owner, style: style(top: 0), publish: { published.append($0) }, fail: { _ in failures += 1 })
        let heldAgain = await wait { renderer.statistics.pending == 1 && renderer.statistics.slotWrites == 1 }
        XCTAssertTrue(heldAgain)
        renderer.cancel(clearFrame: true); XCTAssertNil(renderer.completedFrame)
        secondEvent.signaledValue = 1
        let retired = await wait { renderer.statistics.pending == 0 }
        XCTAssertTrue(retired); try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(renderer.completedFrame, "A retired owner cannot republish after its real GPU completion")
        XCTAssertEqual(published.count, 1); XCTAssertEqual(failures, 0)
    }

    func testHeldOldBlitFailureCannotFailPendingOrNewFrameButCurrentFrameFailureReports() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 1)
        let presentation = StudioPreviewStreamPresentation(renderer: renderer)
        defer { presentation.cancel() }
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        var deliveries = 0
        func request(_ value: StudioPreviewStreamStyle) {
            presentation.request(source: source, owner: owner, style: value, scene: .init(), base: { _ in },
                overlays: { _ in { _ in } }, changed: {}, deliver: { _ in deliveries += 1 })
        }
        request(style(top: 0, fraction: 0.5))
        let ready = await wait { !presentation.updating && deliveries == 1 }; XCTAssertTrue(ready)
        let a = try XCTUnwrap(presentation.frame)
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }
        blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        let b = style(top: 1, lowest: 1, fraction: 1, green: true); request(b)
        let held = await wait { renderer.statistics.pending == 1 && presentation.updating }; XCTAssertTrue(held)
        let host = StudioViewportHost(), metal = MTKView(frame: .zero, device: device)
        host.install(metal)
        var retries = 0
        XCTAssertFalse(host.showPreviewPresentationFailure(presentation, frame: a, retry: { retries += 1; return true }))
        XCTAssertFalse(host.showPreviewPresentationFailure(presentation, frame: nil, retry: { retries += 1; return true }))
        XCTAssertFalse(metal.isHidden, "An old/placeholder failure must not hide the pending newer view")
        XCTAssertTrue(presentation.updating); XCTAssertNil(presentation.issue)
        XCTAssertEqual(presentation.frame?.generation, a.generation)
        event.signaledValue = 1
        let finished = await wait { !presentation.updating && deliveries == 2 }; XCTAssertTrue(finished)
        let current = try XCTUnwrap(presentation.frame)
        XCTAssertEqual(current.style, b); XCTAssertGreaterThan(current.generation, a.generation)
        XCTAssertFalse(host.showPreviewPresentationFailure(presentation, frame: a, retry: { retries += 1; return true }))
        XCTAssertFalse(host.showPreviewPresentationFailure(presentation, frame: nil, retry: { retries += 1; return true }))
        XCTAssertFalse(metal.isHidden); XCTAssertNil(presentation.issue)
        XCTAssertTrue(host.showPreviewPresentationFailure(presentation, frame: current, retry: { retries += 1; return true }),
            "The actually current completed frame must hide its failed drawable and offer recovery")
        XCTAssertTrue(metal.isHidden)
        XCTAssertEqual(presentation.issue, "The completed preview could not be displayed.")
        let retry = try XCTUnwrap(host.subviews.compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "preview.renderStatus" })
        XCTAssertFalse(retry.isHidden); XCTAssertTrue(retry.isEnabled)
        retry.sendActions(for: .touchUpInside)
        XCTAssertEqual(retries, 1); XCTAssertFalse(metal.isHidden, "The real Retry button restores the drawable after an accepted recovery request")
    }

    func testOldBlitFailureCannotReplaceFailedNewSceneWhenOldFrameIsRetained() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        // Late file corruption injects the failure only where frames read files: the slot path.
        renderer.residentBudget = 0
        let presentation = StudioPreviewStreamPresentation(renderer: renderer)
        defer { presentation.cancel() }
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        func request(_ value: StudioPreviewStreamStyle, scene: StudioPreviewStreamSceneKey = .init()) {
            presentation.request(source: source, owner: owner, style: value, scene: scene, base: { _ in },
                overlays: { _ in { _ in } }, changed: {}, deliver: { _ in })
        }
        request(style(top: 0))
        let ready = await wait { !presentation.updating && presentation.frame != nil }; XCTAssertTrue(ready)
        let a = try XCTUnwrap(presentation.frame)
        let late = try XCTUnwrap(source.index.segmentChunks.last(where: { $0.layer == 0 })).gpu
        let file = fixture.prepared.directory.appendingPathComponent(late.name)
        var bytes = try Data(contentsOf: file); bytes[0] ^= 1; try bytes.write(to: file)
        // The copy verified on the first read is still held in memory and is still good.
        // Drop it, as a memory warning does, so this frame has to read the changed file.
        await source.discardReusableData()
        var scene = StudioPreviewStreamSceneKey(); scene.values = [1]
        request(style(top: 0), scene: scene)
        let refused = await wait { !presentation.updating && presentation.issue != nil }; XCTAssertTrue(refused)
        let expected = try XCTUnwrap(presentation.issue)
        XCTAssertEqual(presentation.frame?.generation, a.generation, "The last whole image is intentionally retained after B fails")
        XCTAssertFalse(presentation.presentationFailed(frame: a), "Not-updating alone does not prove the retained frame belongs to the latest failed input")
        XCTAssertFalse(presentation.presentationFailed(frame: nil))
        XCTAssertEqual(presentation.issue, expected)
    }

    func testMissingLateCacheFileRefusesOpenAndLateCorruptionKeepsLastCompleteFrame() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        // The slot path reads each visible chunk per frame; the resident copy's
        // refusal is covered by testResidentCopyIsPerSourceAndNeverShowsAChangedChunkFile.
        renderer.residentBudget = 0
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let first = try await render(renderer, source: source, owner: owner, style: style())
        let last = try XCTUnwrap(fixture.prepared.index.segmentChunks.last)
        let url = fixture.prepared.directory.appendingPathComponent(last.gpu.name)
        var bytes = try Data(contentsOf: url); bytes[0] ^= 1; try bytes.write(to: url)
        // The copy verified on the first read is still held in memory and is still good.
        // Drop it, as a memory warning does, so this frame has to read the changed file.
        await source.discardReusableData()
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        var macroCommands = 0
        renderer.macroFailureForTesting = { macroCommands += 1 }
        var corruptStyle = style(green: true); corruptStyle.macroLighting = true; corruptStyle.macroNearCutoff = 0.001
        #else
        let corruptStyle = style(green: true)
        #endif
        do { _ = try await render(renderer, source: source, owner: owner, style: corruptStyle); XCTFail("Late corruption must refuse the entire frame") }
        catch StudioPreviewStreamSource.Failure.corruptFile {} catch { XCTFail("Expected corrupt-file refusal, got \(error)") }
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        XCTAssertEqual(macroCommands, 1, "Only the fenced base command ran; corruption must never trigger a retry")
        XCTAssertFalse(renderer.statistics.macroFallback)
        #endif
        XCTAssertTrue(renderer.completedFrame?.texture === first.texture)
        let repaired = try await StudioPreviewStreamSource.rebuild(source.artifact, heights: source.index.layerHeights, revision: revision)
        XCTAssertNotEqual(repaired.artifact.directory, source.artifact.directory)
        XCTAssertEqual(repaired.index.sourceArchiveSHA256, source.index.sourceArchiveSHA256)
        XCTAssertEqual(try Data(contentsOf: url), bytes, "Repair publishes a new cache without replacing the damaged cache or source")
        try FileManager.default.removeItem(at: url)
        do { _ = try await StudioPreviewStreamSource.open(fixture.prepared); XCTFail("A missing late file cannot create a complete source") }
        catch {}
    }

    private func replaceFirstPart(in url: URL, fixture: Fixture) throws {
        let archive = try StudioStorageZip(url: url)
        var files: [(name: String, data: Data, deflate: Bool)] = []
        for part in fixture.prepared.index.parts {
            let name = "layers/\(part.layer)/\(part.part).bin"
            var bytes = try XCTUnwrap(archive.data(name, limit: 18_800_032))
            if part.layer == 0 && part.part == 0 { bytes[32] ^= 1 }
            files.append((name, bytes, false))
        }
        files.append(("manifest.json", try XCTUnwrap(archive.data("manifest.json", limit: 4 << 20)), false))
        try StudioStorageZip.archive(files).write(to: url)
    }

    func testPrivateSnapshotKeepsAcceptedRowsAcrossOriginalReplacementAndGPUCompletion() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 4)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let first = try await render(renderer, source: source, owner: owner, style: style())
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }; blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        var completed: StudioPreviewStreamRenderer.Frame?, failure: Error?
        renderer.request(source: source, owner: owner, style: style(green: true), publish: { completed = $0 }, fail: { failure = $0 })
        let held = await wait { renderer.statistics.pending == 1 }; XCTAssertTrue(held)
        try replaceFirstPart(in: fixture.prepared.sourceArchive, fixture: fixture)
        // File Sharing replaced a valid-CRC original while a real GPU command
        // was held. The independent accepted snapshot still owns raw metadata.
        let resolved = try await source.currentMove(top: 0, lowest: 0, fraction: 0.5)
        XCTAssertEqual(try XCTUnwrap(resolved).row, fixture.rows[1])
        XCTAssertTrue(renderer.completedFrame?.texture === first.texture)
        event.signaledValue = 1
        let finished = await wait { completed != nil || failure != nil }; XCTAssertTrue(finished); XCTAssertNil(failure)
        XCTAssertTrue(try pixels(try XCTUnwrap(completed).texture, device: device) == reference(device: device, fixture: fixture, style: style(green: true), samples: 4))
        let reopened = try await StudioPreviewStreamSource.reopen(source.artifact, heights: source.index.layerHeights, revision: revision)
        XCTAssertEqual(reopened.artifact.snapshot.url, source.artifact.snapshot.url)
        let reopenedMove = try await reopened.currentMove(top: 0, lowest: 0, fraction: 0.5)
        XCTAssertEqual(try XCTUnwrap(reopenedMove).row, fixture.rows[1])
        let repaired = try await StudioPreviewStreamSource.rebuild(source.artifact, heights: source.index.layerHeights, revision: revision)
        let repairedMove = try await repaired.currentMove(top: 0, lowest: 0, fraction: 0.5)
        XCTAssertEqual(try XCTUnwrap(repairedMove).row, fixture.rows[1], "Derived repair uses the accepted snapshot without accepting changed Documents bytes")
    }

    func testPagedSourceRejectsValidCRCReplacementInsidePrivateSnapshotAndRecoversOnlyExpectedBytes() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let pinned = source.artifact.snapshot.url
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pinned.path)
        try replaceFirstPart(in: pinned, fixture: fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: pinned.path)
        // Simulate private-cache corruption with a renewed ZIP CRC. Production
        // never writes the read-only lease; the trusted per-part SHA still wins.
        do { _ = try await source.currentMove(top: 0, lowest: 0, fraction: 0.5); XCTFail("A changed raw part cannot supply move/export data") }
        catch StudioPreviewStreamSource.Failure.corruptFile {} catch { XCTFail("Expected exact part-hash rejection, got \(error)") }
        let repaired = try await StudioPreviewStreamSource.rebuild(source.artifact, heights: source.index.layerHeights, revision: revision)
        XCTAssertNotEqual(repaired.artifact.snapshot.url, pinned)
        let move = try await repaired.currentMove(top: 0, lowest: 0, fraction: 0.5)
        XCTAssertEqual(try XCTUnwrap(move).row, fixture.rows[1])
        try FileManager.default.removeItem(at: fixture.prepared.sourceArchive)
        do { _ = try await StudioPreviewStreamSource.rebuild(source.artifact, heights: source.index.layerHeights, revision: revision); XCTFail("Missing original cannot repair the damaged private snapshot") }
        catch StudioPreviewStreamSource.Failure.corruptFile {} catch { XCTFail("Expected source refusal, got \(error)") }
    }

    func testNewSourceOrProjectClearsPreviousOwnerBeforeItsFirstBatch() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        _ = try await render(renderer, source: source, owner: owner, style: style())
        let reopened = try await StudioPreviewStreamSource.open(fixture.prepared)
        renderer.request(source: reopened, owner: owner, style: style(), publish: { _ in XCTFail("Cancelled source published") }, fail: { _ in XCTFail("Cancelled source failed visibly") })
        XCTAssertNil(renderer.completedFrame, "A distinct validated source cannot inherit the previous source's frame")
        renderer.cancel(clearFrame: true)
        _ = try await render(renderer, source: source, owner: owner, style: style())
        let next = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: owner.preview, revision: revision)
        renderer.request(source: source, owner: next, style: style(), publish: { _ in XCTFail("Cancelled owner published") }, fail: { _ in XCTFail("Cancelled owner failed visibly") })
        XCTAssertNil(renderer.completedFrame, "Project identity fences a frame even when revision and preview ID match")
        renderer.cancel(clearFrame: true)
    }

    func testAboveTwoMillionExactWholeHeightGPUAndBoundedCurrentMovePages() async throws {
        let countersBefore = StudioSliceResourceSampler.readCounters()
        let fixture = try await StudioPreviewLargeFixture.prepare(in: root(), revision: revision)
        let source = try await StudioPreviewStreamSource.open(fixture.prepared), preview = SlicePreview(stream: source)
        XCTAssertNil(preview.segments); XCTAssertNil(preview.markers); XCTAssertNil(preview.preparedDraw)
        XCTAssertTrue(preview.isPrepared); XCTAssertFalse(preview.sampled)
        XCTAssertEqual(preview.sourceSegmentCount, 2_000_001); XCTAssertEqual(preview.drawSegmentCount, 2_000_001)
        XCTAssertEqual(source.index.parts.count, 21); XCTAssertEqual(source.index.segmentChunks.count, 21)
        let firstResolved = try await preview.currentMove(top: 0, lowest: 0, fraction: 0.5)
        let firstMove = try XCTUnwrap(firstResolved)
        XCTAssertEqual(firstMove.sourceRow, 49_999)
        XCTAssertEqual(firstMove.row[19], Double((1 << 40) + 49_999))
        XCTAssertEqual(firstMove.row[18], Double((1 << 40) + 50_009))
        let reads = await source.pageReads
        _ = try await preview.currentMove(top: 0, lowest: 0, fraction: 0.7)
        let repeatedReads = await source.pageReads
        XCTAssertEqual(repeatedReads, reads, "One raw source page serves nearby moves without decoding N rows")
        let lastResolved = try await preview.currentMove(top: 20, lowest: 20, fraction: 1)
        let lastMove = try XCTUnwrap(lastResolved)
        XCTAssertEqual(lastMove.sourceRow, 2_000_000)
        XCTAssertEqual(lastMove.row[19], Double((1 << 40) + 2_000_000))
        let part = try await source.layerPart(layer: 20, part: 0, ranges: preview.ranges)
        let partResolved = try await part.0.currentMove(top: 20, lowest: 20, fraction: 1)
        XCTAssertEqual(try XCTUnwrap(partResolved).sourceRow, 2_000_000, "A bounded detail page preserves the original global source prefix")
        XCTAssertFalse(StudioPreviewDetailPresentation.showsChip(overview: preview, detailEnabled: false))
        let request = try await StudioToolpathExportRequest.resolve(colorMode: .feature, materialPalette: [], preview: preview,
            layer: 20, lowestLayer: 20, hiddenRoles: [4], hiddenTools: [2], moveFraction: 1)
        XCTAssertEqual(request.lastLine, (1 << 40) + 2_000_010)
        XCTAssertEqual(request.firstLayer, 20); XCTAssertEqual(request.lastLayer, 20)
        let largestPage = await source.largestPageBytes
        XCTAssertLessThanOrEqual(largestPage, 18_800_032)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 4)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: preview.id, revision: revision)
        let style = self.style(top: 20, travel: false, markers: [3], large: true)
        let frame = try await render(renderer, source: source, owner: owner, style: style)
        XCTAssertEqual(frame.statistics.beadInstances, 2_000_001, "The real GPU submits every retained source segment above the previous cap")
        XCTAssertEqual(frame.statistics.beadTriangles, 2_000_001 * 32, "The original center-fan octagonal topology remains intact")
        XCTAssertEqual(frame.statistics.travelInstances, 0)
        XCTAssertEqual(frame.statistics.markerInstances, 21)
        XCTAssertEqual(frame.statistics.segmentChunks, 21); XCTAssertEqual(frame.statistics.markerChunks, 21)
        XCTAssertTrue(frame.statistics.generationSeconds.isFinite); XCTAssertGreaterThanOrEqual(frame.statistics.generationSeconds, 0)
        XCTAssertEqual(frame.statistics.maximumPending, 1); XCTAssertEqual(frame.statistics.slotCapacity, 9_600_000)
        let actual = try pixels(frame.texture, device: device)
        // Small metadata/markers describe the fixture. The reference buffer
        // below contains all original records, loaded one bounded chunk at a time.
        let collapsed = Fixture(prepared: fixture.prepared, rows: fixture.referenceRows, markers: fixture.referenceMarkers)
        // The GPU oracle keeps every original record; no sampled/duplicate
        // collapse is used for its geometry or draw count.
        let referenceSegments = try XCTUnwrap(device.makeBuffer(length: source.index.drawSegments * 96, options: .storageModeShared))
        let referenceCancellation = StudioPreviewStreamCancellation()
        for chunk in source.index.segmentChunks {
            let data = try await source.data(chunk.gpu, cancelled: referenceCancellation)
            data.withUnsafeBytes { bytes in
                referenceSegments.contents().advanced(by: chunk.draw.first * 96).copyMemory(from: bytes.baseAddress!, byteCount: data.count)
            }
        }
        let expected = try reference(device: device, fixture: collapsed, style: style, samples: 4,
            exactWholeBuffer: referenceSegments, exactWholeCount: source.index.drawSegments)
        // Keep the original complete4x comparison visible as evidence. Apple
        // M4 also varies these RGB values between identical full-buffer draws;
        // qualify that uncertainty inside this app test, never assume it.
        attachLargeGPUImage(actual, name: "Exact2mActual")
        attachLargeGPUImage(expected, name: "Exact2mReference")
        let original4x = LargeGPUComparison(actual, expected)

        let renderer1x = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let frame1x = try await render(renderer1x, source: source, owner: owner, style: style)
        XCTAssertEqual(frame1x.statistics.beadInstances, 2_000_001)
        XCTAssertEqual(frame1x.statistics.beadTriangles, 2_000_001 * 32)
        XCTAssertEqual(frame1x.statistics.travelInstances, 0); XCTAssertEqual(frame1x.statistics.markerInstances, 21)
        let actual1x = try pixels(frame1x.texture, device: device)
        let expected1x = try reference(device: device, fixture: collapsed, style: style, samples: 1,
            exactWholeBuffer: referenceSegments, exactWholeCount: source.index.drawSegments)
        let exact1x = LargeGPUComparison(actual1x, expected1x)
        attachLargeGPUImage(actual1x, name: "Exact2mActual1x")
        attachLargeGPUImage(expected1x, name: "Exact2mReference1x")
        XCTAssertEqual(exact1x.changedBytes, 0, "All2,000,001 original records must remain byte-exact at1x: \(exact1x.report)")

        var references = [expected]
        for repeatIndex in 1...3 {
            let repeated = try reference(device: device, fixture: collapsed, style: style, samples: 4,
                exactWholeBuffer: referenceSegments, exactWholeCount: source.index.drawSegments)
            references.append(repeated)
            attachLargeGPUImage(repeated, name: "Exact2mReference4xRepeat\(repeatIndex)")
        }
        var referencePairs: [LargeGPUComparison] = [], referenceReports: [[String: Any]] = []
        for first in references.indices {
            for second in references.indices where second > first {
                let comparison = LargeGPUComparison(references[first], references[second])
                referencePairs.append(comparison)
                referenceReports.append(["first": first, "second": second, "difference": comparison.report])
                XCTAssertEqual(comparison.alphaChanges, 0, "An identical reference must retain exact alpha")
                XCTAssertEqual(comparison.coverageChanges, 0, "An identical reference must retain exact foreground coverage")
                XCTAssertLessThanOrEqual(comparison.maximumRGBDifference, 2, "Reference uncertainty exceeds the approved2/255 RGB budget")
            }
        }
        // Alpha alone is255 even on the black background. For this opaque,
        // nonblack orange/blue fixture, coverage is the exact non-clear RGB mask.
        // Stable backends keep strict identity; observed reference RGB variation
        // can qualify ONLY a2/255 color error with alpha and coverage unchanged.
        let accepted4x = LargeGPUComparison.accepts4x(original4x, referencePairs: referencePairs)
        XCTAssertEqual(original4x.alphaChanges, 0); XCTAssertEqual(original4x.coverageChanges, 0)
        XCTAssertTrue(accepted4x,
            "Original4x comparison failed: \(original4x.report); reference RGB variance witnessed=\(referencePairs.contains { $0.rgbChanges > 0 })")
        let qualified4x = original4x.changedBytes > 0 && accepted4x
        let oracleReport: [String: Any] = ["full_records": source.index.drawSegments, "reference_buffer_bytes": referenceSegments.length,
            "bead_triangles": frame.statistics.beadTriangles, "strict1x": exact1x.report, "original4x": original4x.report,
            "reference4x_pairs": referenceReports, "qualified4x_rgb_uncertainty": qualified4x,
            "accepted4x": accepted4x, "comparison_mode4x": !accepted4x ? "failed" : original4x.changedBytes == 0 ? "strict-identical" : "reference-qualified-rgb2-alpha-and-coverage-exact",
            "coverage_definition": "non-clear RGB foreground mask; fixture clear is black and every filament is opaque nonblack",
            "rgb_budget": 2, "small_fixture_gates": "unchanged strict1x/4x"]
        let oracleAttachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: oracleReport, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        oracleAttachment.name = "Exact2mOracleQualification"; oracleAttachment.lifetime = .keepAlways; add(oracleAttachment)

        let reopened = try await StudioPreviewStreamSource.reopen(source.artifact, heights: preview.layerHeights, revision: revision)
        XCTAssertEqual(reopened.index.drawSegments, 2_000_001)
        let countersAfter = StudioSliceResourceSampler.readCounters()
        let evidence: [String: Any] = ["source_segments": preview.sourceSegmentCount, "gpu_instances": frame.statistics.beadInstances,
            "slot_bytes": frame.statistics.slotCapacity, "largest_raw_page_bytes": largestPage,
            "footprint_before": countersBefore.map { $0.physicalFootprint as Any } ?? NSNull(),
            "footprint_after": countersAfter.map { $0.physicalFootprint as Any } ?? NSNull()]
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "ExactStream2mResidency"; attachment.lifetime = .keepAlways; add(attachment)
    }

    private func cameraOnly(_ base: StudioPreviewStreamStyle, angle: Float) -> StudioPreviewStreamStyle {
        let turn = simd_float4x4(simd_quatf(angle: angle, axis: SIMD3(0,0,1)))
        let eye = turn * SIMD4(base.eye, 1)
        var result = StudioPreviewStreamStyle(mvp: base.mvp * turn.transpose, eye: SIMD3(eye.x,eye.y,eye.z),
            width: base.width, height: base.height, projectionY: base.projectionY, pixelScale: base.pixelScale,
            palette: base.palette, mode: base.mode, range: base.range, hidden: base.hidden,
            top: base.top, lowest: base.lowest, fraction: base.fraction, travel: base.travel, markers: base.markers)
        result.clear = base.clear; result.macroLighting = base.macroLighting; result.macroNearCutoff = base.macroNearCutoff
        return result
    }

    func testActualPresentationPublishesWholeCameraFramesDuringContinuousQueuedOrbit() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 1)
        // The fenced upload slot: the path for chunks outside the resident budget.
        renderer.residentBudget = 0
        let presentation = StudioPreviewStreamPresentation(renderer: renderer)
        let firstFence = try XCTUnwrap(device.makeSharedEvent()), secondFence = try XCTUnwrap(device.makeSharedEvent())
        defer { presentation.cancel(); firstFence.signaledValue = 1; secondFence.signaledValue = 1 }
        let blocker = try XCTUnwrap(queue.makeCommandBuffer())
        blocker.encodeWaitForEvent(firstFence, value: 1); blocker.commit()
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let a = style(), b = cameraOnly(a, angle: 0.03), c = cameraOnly(a, angle: 0.06)
        let d = cameraOnly(a, angle: 0.09), e = cameraOnly(a, angle: 0.12), f = cameraOnly(a, angle: 0.15)
        var frames: [StudioPreviewStreamRenderer.Frame] = [], updatingAtPublication: [Bool] = []
        var delivered: [StudioPreviewStreamStyle] = [], secondFenceInstalled = false
        func request(_ style: StudioPreviewStreamStyle) {
            presentation.request(source: source, owner: owner, style: style, scene: .init(), base: { _ in },
                changed: {
                    guard let frame = presentation.frame else { return }
                    frames.append(frame); updatingAtPublication.append(presentation.updating)
                    if frame.style == a && !secondFenceInstalled {
                        guard let nextBlocker = queue.makeCommandBuffer() else { XCTFail("Could not hold next real camera frame"); return }
                        secondFenceInstalled = true
                        nextBlocker.encodeWaitForEvent(secondFence, value: 1); nextBlocker.commit()
                    }
                }, deliver: { _ in delivered.append(style) })
        }
        request(a)
        let heldA = await wait { renderer.statistics.pending == 1 && renderer.statistics.slotWrites == 1 }; XCTAssertTrue(heldA)
        request(b); request(c)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(renderer.statistics.slotWrites, 1); XCTAssertEqual(renderer.statistics.commands, 1)
        XCTAssertTrue(frames.isEmpty); XCTAssertTrue(delivered.isEmpty)
        firstFence.signaledValue = 1
        let heldC = await wait { frames.count == 1 && secondFenceInstalled && renderer.statistics.pending == 1 }
        XCTAssertTrue(heldC, "A must publish while C is still held, despite B/C arriving before A's fence")
        XCTAssertEqual(presentation.frame?.style, a); XCTAssertTrue(presentation.updating)
        request(d); request(e)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(frames.map(\.style), [a]); XCTAssertTrue(delivered.isEmpty)
        secondFence.signaledValue = 1
        let completedE = await wait { frames.count == 3 && !presentation.updating }; XCTAssertTrue(completedE)
        XCTAssertNil(presentation.issue)
        XCTAssertEqual(frames.map(\.style), [a,c,e], "Each already-submitted exact frame publishes; only unsubmitted camera inputs coalesce")
        XCTAssertEqual(updatingAtPublication, [true,true,false]); XCTAssertEqual(delivered, [e])
        request(f)
        let completedF = await wait { frames.count == 4 && !presentation.updating }; XCTAssertTrue(completedF)
        XCTAssertEqual(delivered, [e,f], "A subsequent fresh orbit input remains live")
        for (index,frame) in frames.enumerated() {
            XCTAssertEqual(frame.owner, owner); XCTAssertEqual(frame.source, source.identity)
            XCTAssertEqual(frame.statistics.beadInstances, 7); XCTAssertEqual(frame.statistics.maximumPending, 1)
            XCTAssertEqual(try pixels(frame.texture, device: device), try reference(device: device, fixture: fixture, style: frame.style, samples: 1),
                           "Complete original-32 geometry pixels for camera frame \(index)")
            if index > 0 { XCTAssertGreaterThan(frame.generation, frames[index-1].generation) }
        }
    }

    func testQueuedCameraInputStillRetiresImmediatelyForSourceReplacementOrCancel() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let replacementSource = try await StudioPreviewStreamSource.open(fixture.prepared)
        XCTAssertNotEqual(source.identity, replacementSource.identity)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        for explicitCancel in [false,true] {
            let queue = try XCTUnwrap(device.makeCommandQueue())
            let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 1)
            let presentation = StudioPreviewStreamPresentation(renderer: renderer)
            let fence = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
            defer { presentation.cancel(); fence.signaledValue = 1 }
            blocker.encodeWaitForEvent(fence, value: 1); blocker.commit()
            let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
            var frames: [StudioPreviewStreamRenderer.Frame] = [], deliveries = 0
            func request(_ source: StudioPreviewStreamSource, _ style: StudioPreviewStreamStyle) {
                presentation.request(source: source, owner: owner, style: style, scene: .init(), base: { _ in },
                    changed: { if let frame = presentation.frame { frames.append(frame) } }, deliver: { _ in deliveries += 1 })
            }
            request(source, style())
            let held = await wait { renderer.statistics.pending == 1 }; XCTAssertTrue(held)
            request(source, cameraOnly(style(), angle: 0.03)); request(source, cameraOnly(style(), angle: 0.06))
            if explicitCancel { presentation.cancel() }
            else { request(replacementSource, cameraOnly(style(), angle: 0.09)) }
            XCTAssertNil(presentation.frame); XCTAssertTrue(frames.isEmpty); XCTAssertEqual(deliveries, 0)
            fence.signaledValue = 1
            if explicitCancel {
                let retired = await wait { renderer.statistics.pending == 0 }; XCTAssertTrue(retired)
                try await Task.sleep(for: .milliseconds(30))
                XCTAssertNil(presentation.frame); XCTAssertTrue(frames.isEmpty); XCTAssertEqual(deliveries, 0)
                request(replacementSource, cameraOnly(style(), angle: 0.12))
            }
            let latest = await wait { frames.count == 1 && !presentation.updating }; XCTAssertTrue(latest)
            XCTAssertNil(presentation.issue); XCTAssertEqual(deliveries, 1)
            XCTAssertEqual(frames.first?.source, replacementSource.identity)
            XCTAssertTrue(frames.allSatisfy { $0.owner == owner && $0.source == replacementSource.identity })
        }
    }

    func testStartedGPUFrameCompletesUnderContinuousSameOwnerInputWithoutStaleMoveDelivery() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 4)
        // This test holds one command and checks nothing else is submitted: the
        // one-command-at-a-time contract (the slot path; resident frames batch).
        renderer.batchesResidentFrames = false
        let presentation = StudioPreviewStreamPresentation(renderer: renderer)
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }
        blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        var completed: [(StudioPreviewStreamStyle, Int, Bool)] = [], deliveries: [StudioPreviewCurrentMove?] = []
        func request(_ style: StudioPreviewStreamStyle) {
            presentation.request(source: source, owner: owner, style: style, scene: .init(), base: { _ in }, overlays: { _ in { _ in } },
                changed: { if let frame = presentation.frame { completed.append((frame.style, frame.statistics.beadInstances, presentation.updating)) } },
                deliver: { deliveries.append($0) })
        }
        let first = style(); request(first)
        // One command is in flight (from the slot or the resident copy).
        let held = await wait { renderer.statistics.pending == 1 && renderer.statistics.commands == 1 }
        XCTAssertTrue(held)
        for i in 0..<100 { request(style(top: i % 2, fraction: Double(i % 9) / 10)) }
        let latest = style(top: 0, lowest: 0, fraction: 0.75, green: true); request(latest)
        XCTAssertEqual(renderer.statistics.commands, 1, "Nothing else is submitted while the started command is held")
        XCTAssertTrue(completed.isEmpty); XCTAssertTrue(deliveries.isEmpty)
        event.signaledValue = 1
        let finished = await wait { completed.count >= 2 && !presentation.updating }
        XCTAssertTrue(finished); XCTAssertNil(presentation.issue)
        XCTAssertEqual(completed.count, 2, "An already-started exact frame finishes; 100 unsubmitted inputs coalesce to one latest frame")
        XCTAssertEqual(completed.first?.0, first); XCTAssertEqual(completed.first?.1, 7); XCTAssertEqual(completed.first?.2, true)
        XCTAssertEqual(completed.last?.0, latest); XCTAssertEqual(completed.last?.1, 3); XCTAssertEqual(completed.last?.2, false)
        XCTAssertEqual(deliveries.count, 1)
        let move = try XCTUnwrap(try XCTUnwrap(deliveries.first))
        XCTAssertEqual(move.sourceRow, 2, "The older completed frame cannot supply a stale row to latest text/export state")
        XCTAssertEqual(renderer.statistics.maximumPending, 1)
    }

    func testPresentationProjectReplacementCancelsStartedGPUFrameAndItsMove() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 4)
        // This test holds one command and checks nothing else is submitted: the
        // one-command-at-a-time contract (the slot path; resident frames batch).
        renderer.batchesResidentFrames = false
        let presentation = StudioPreviewStreamPresentation(renderer: renderer)
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }; blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        let old = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let next = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        var owners: [StudioPreviewStreamRenderer.Owner] = [], moves: [StudioPreviewCurrentMove?] = []
        func request(_ owner: StudioPreviewStreamRenderer.Owner, _ style: StudioPreviewStreamStyle) {
            presentation.request(source: source, owner: owner, style: style, scene: .init(), base: { _ in }, overlays: { _ in { _ in } },
                changed: { if let frame = presentation.frame { owners.append(frame.owner) } }, deliver: { moves.append($0) })
        }
        request(old, style(top: 0, fraction: 0.5))
        // One command is in flight (from the slot or the resident copy).
        let held = await wait { renderer.statistics.pending == 1 && renderer.statistics.commands == 1 }; XCTAssertTrue(held)
        request(next, style(top: 1, lowest: 1, fraction: 0.5))
        XCTAssertNil(presentation.frame); XCTAssertTrue(moves.isEmpty)
        event.signaledValue = 1
        let finished = await wait { !presentation.updating && !owners.isEmpty }; XCTAssertTrue(finished)
        XCTAssertEqual(owners, [next]); XCTAssertEqual(moves.count, 1)
        XCTAssertEqual(try XCTUnwrap(try XCTUnwrap(moves.first)).sourceRow, 5)
        XCTAssertEqual(renderer.statistics.maximumPending, 1)
    }

    /// Resident frames commit their commands back to back and await once: the
    /// image and every draw count are the one-command-at-a-time path's, at one
    /// and four samples, with and without macro lighting.
    func testBatchedResidentFramesMatchOneCommandAtATimePixels() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        for samples in [1, 4] {
            for macro in [false, true] {
                var lit = style(); lit.macroLighting = macro; lit.macroNearCutoff = 0.001
                let batched = try StudioPreviewStreamRenderer(device: device, samples: samples)
                let single = try StudioPreviewStreamRenderer(device: device, samples: samples)
                single.batchesResidentFrames = false
                let a = try await render(batched, source: source, owner: owner, style: lit)
                let b = try await render(single, source: source, owner: owner, style: lit)
                XCTAssertTrue(a.statistics.residentFrame); XCTAssertTrue(b.statistics.residentFrame)
                XCTAssertEqual(try pixels(a.texture, device: device), try pixels(b.texture, device: device), "samples=\(samples) macro=\(macro)")
                XCTAssertEqual(a.statistics.commands, b.statistics.commands)
                XCTAssertEqual(a.statistics.beadInstances, b.statistics.beadInstances)
                XCTAssertEqual(a.statistics.markerInstances, b.statistics.markerInstances)
                XCTAssertEqual(a.statistics.macroEnabled, b.statistics.macroEnabled)
                XCTAssertEqual(a.statistics.maximumPending, 1)
            }
        }
    }

    /// A batched frame retired while its whole batch waits on the GPU never
    /// publishes, and the next owner's frame is exact.
    func testRetiredBatchedFrameNeverPublishesAndTheNextFrameIsExact() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 4)
        let reference = try StudioPreviewStreamRenderer(device: device, samples: 4)
        let old = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let next = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let expected = try await render(reference, source: source, owner: next, style: style(top: 1, lowest: 1, green: true))
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }
        blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        var delivered: [StudioPreviewStreamRenderer.Owner] = [], failures = 0
        renderer.request(source: source, owner: old, style: style(), publish: { delivered.append($0.owner) }, fail: { _ in failures += 1 })
        let held = await wait { renderer.statistics.pending == 1 }; XCTAssertTrue(held)
        XCTAssertGreaterThan(renderer.statistics.commands, 1, "The whole batch is committed while the queue is held")
        renderer.request(source: source, owner: next, style: style(top: 1, lowest: 1, green: true),
                         publish: { delivered.append($0.owner) }, fail: { _ in failures += 1 })
        XCTAssertNil(renderer.completedFrame, "A new owner never displays the retired owner's frame")
        event.signaledValue = 1
        let finished = await wait { !delivered.isEmpty || failures > 0 }; XCTAssertTrue(finished)
        XCTAssertEqual(delivered, [next]); XCTAssertEqual(failures, 0)
        let shown = try XCTUnwrap(renderer.completedFrame)
        XCTAssertEqual(try pixels(shown.texture, device: device), try pixels(expected.texture, device: device))
        XCTAssertEqual(shown.statistics.maximumPending, 1)
    }

    func testCompletedFrameAToQueuedBToAKeepsPublishingAndAcceptsLaterC() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let presentation = StudioPreviewStreamPresentation(renderer: renderer)
        defer { presentation.cancel() }
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let a = style(top: 0, fraction: 0.5), b = style(top: 1, lowest: 1, fraction: 0.5)
        let c = style(top: 0, fraction: 0.75, green: true)
        var prepared: [StudioPreviewStreamStyle] = [], delivered: [Int?] = []
        func request(_ value: StudioPreviewStreamStyle) {
            presentation.request(source: source, owner: owner, style: value, scene: .init(), base: { _ in },
                overlays: { move in prepared.append(value); return { _ in } }, changed: {}, deliver: { delivered.append($0?.sourceRow) })
        }
        request(a)
        let firstDone = await wait { !presentation.updating && delivered.count == 1 }; XCTAssertTrue(firstDone)
        let first = try XCTUnwrap(presentation.frame)
        XCTAssertEqual(first.style, a); XCTAssertEqual(delivered, [1])
        // No suspension between B and A: B's real preparation task cannot
        // begin yet. The renderer therefore still has completed A's key.
        request(b); request(a)
        XCTAssertEqual(prepared, [a]); XCTAssertEqual(delivered, [1])
        XCTAssertEqual(presentation.frame?.generation, first.generation)
        let returned = await wait { !presentation.updating && delivered.count == 2 }; XCTAssertTrue(returned)
        XCTAssertNil(presentation.issue); XCTAssertEqual(presentation.frame?.style, a)
        XCTAssertEqual(prepared, [a, a]); XCTAssertEqual(delivered, [1, 1])
        XCTAssertGreaterThan(try XCTUnwrap(presentation.frame).generation, first.generation)
        request(c)
        let later = await wait { !presentation.updating && delivered.count == 3 }; XCTAssertTrue(later)
        XCTAssertNil(presentation.issue); XCTAssertEqual(presentation.frame?.style, c)
        XCTAssertEqual(delivered, [1, 1, 2], "A coalesced return cannot strand rendering or block the next new input")
        XCTAssertEqual(prepared, [a, a, c])
    }

    func testProductionPresentationDiscardsQueuedMoveWorkAndPublishesLatestScene() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let presentation = StudioPreviewStreamPresentation(renderer: renderer)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        var deliveries: [StudioPreviewCurrentMove?] = [], frozenMoves: [Int?] = []
        func request(_ style: StudioPreviewStreamStyle, scene: StudioPreviewStreamSceneKey = .init()) {
            presentation.request(source: source, owner: owner, style: style, scene: scene, base: { _ in },
                overlays: { move in frozenMoves.append(move?.sourceRow); return { _ in } }, changed: {}, deliver: { deliveries.append($0) })
        }
        request(style(top: 0, fraction: 0.5))
        let latest = style(top: 1, lowest: 1, fraction: 0.5, green: true)
        request(latest)
        let finished = await wait { !presentation.updating }
        XCTAssertTrue(finished); XCTAssertNil(presentation.issue)
        XCTAssertEqual(presentation.frame?.style, latest)
        XCTAssertEqual(deliveries.count, 1); XCTAssertEqual(frozenMoves.count, 1)
        let delivered = try XCTUnwrap(try XCTUnwrap(deliveries.first)), frozen = try XCTUnwrap(try XCTUnwrap(frozenMoves.first))
        XCTAssertEqual(delivered.sourceRow, 5)
        XCTAssertEqual(frozen, 5, "Overlay and text use the same frozen global source move")
        var scene = StudioPreviewStreamSceneKey(); scene.values = [1]
        request(latest, scene: scene)
        let changed = await wait { !presentation.updating }
        XCTAssertTrue(changed); XCTAssertEqual(deliveries.count, 2, "A frozen bed/shell change cannot deduplicate as the old frame")
        presentation.cancel(); XCTAssertNil(presentation.frame)
    }

    private struct LargeGPUComparison {
        let changedBytes: Int, rgbChanges: Int, alphaChanges: Int, coverageChanges: Int, maximumRGBDifference: Int
        let examples: [[String: Int]]
        init(_ actual: [UInt8], _ reference: [UInt8]) {
            precondition(actual.count == reference.count && actual.count % 4 == 0)
            var changed = 0, rgb = 0, alpha = 0, coverage = 0, maximum = 0, examples: [[String: Int]] = []
            for pixel in stride(from: 0, to: actual.count, by: 4) {
                if actual[pixel..<(pixel + 3)].contains(where: { $0 != 0 }) != reference[pixel..<(pixel + 3)].contains(where: { $0 != 0 }) { coverage += 1 }
                for channel in 0..<4 where actual[pixel + channel] != reference[pixel + channel] {
                    let index = pixel + channel; changed += 1
                    if channel == 3 { alpha += 1 }
                    else { rgb += 1; maximum = max(maximum, abs(Int(actual[index]) - Int(reference[index]))) }
                    if examples.count < 12 { examples.append(["byte": index, "actual": Int(actual[index]), "reference": Int(reference[index])]) }
                }
            }
            changedBytes = changed; rgbChanges = rgb; alphaChanges = alpha; coverageChanges = coverage
            maximumRGBDifference = maximum; self.examples = examples
        }
        var report: [String: Any] { ["changed_bytes": changedBytes, "rgb_changed_bytes": rgbChanges, "alpha_changes": alphaChanges,
            "foreground_coverage_changes": coverageChanges, "maximum_rgb_difference": maximumRGBDifference, "examples": examples] }
        static func accepts4x(_ actual: Self, referencePairs: [Self]) -> Bool {
            let preserved: (Self) -> Bool = { $0.alphaChanges == 0 && $0.coverageChanges == 0 && $0.maximumRGBDifference <= 2 }
            guard preserved(actual), referencePairs.allSatisfy(preserved) else { return false }
            return actual.changedBytes == 0 || referencePairs.contains { $0.rgbChanges > 0 }
        }
    }
    private func attachLargeGPUImage(_ bytes: [UInt8], name: String) {
        let raw = XCTAttachment(data: Data(bytes), uniformTypeIdentifier: "public.data")
        raw.name = name + "-128x128-bgra8"; raw.lifetime = .keepAlways; add(raw)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(width: 128, height: 128, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 512,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { XCTFail("Could not attach exact large-preview pixels"); return }
        let png = XCTAttachment(image: UIImage(cgImage: cg)); png.name = name; png.lifetime = .keepAlways; add(png)
    }
    func testLargeMSAAOracleNeverRelaxesStableReferencesAlphaCoverageOrErrorsBeyondTwo() {
        let original: [UInt8] = [30,60,100,255, 0,0,0,255]
        var one = original; one[0] += 1
        var two = original; two[0] += 2
        var three = original; three[0] += 3
        let stable = LargeGPUComparison(original, original), witness = LargeGPUComparison(one, original)
        XCTAssertTrue(LargeGPUComparison.accepts4x(stable, referencePairs: [stable]))
        XCTAssertFalse(LargeGPUComparison.accepts4x(witness, referencePairs: [stable]), "A stable backend must remain byte-exact")
        XCTAssertTrue(LargeGPUComparison.accepts4x(LargeGPUComparison(two, original), referencePairs: [witness]),
            "Observed reference variance need not happen to equal the maximum approved budget")
        XCTAssertFalse(LargeGPUComparison.accepts4x(LargeGPUComparison(three, original), referencePairs: [witness]))
        XCTAssertFalse(LargeGPUComparison.accepts4x(witness, referencePairs: [LargeGPUComparison(three, original)]))
        var alpha = one; alpha[3] = 254
        XCTAssertFalse(LargeGPUComparison.accepts4x(LargeGPUComparison(alpha, original), referencePairs: [witness]))
        var coverage = one; coverage[4] = 1
        XCTAssertFalse(LargeGPUComparison.accepts4x(LargeGPUComparison(coverage, original), referencePairs: [witness]))
    }

    /// One-buffer reference: the exact production bead/travel/marker shaders,
    /// one render pass and the existing range/marker-prefix functions.
    private func reference(device: MTLDevice, fixture: Fixture, style: StudioPreviewStreamStyle, samples: Int,
                           exactWholeBuffer: MTLBuffer? = nil, exactWholeCount: Int? = nil) throws -> [UInt8] {
        let draw = try XCTUnwrap(Draw.prepare(segments: StudioPreviewRows(fixture.rows), markers: StudioPreviewRows(fixture.markers),
                                               moveInfo: fixture.prepared.index.moveInfo))
        let library = try device.makeLibrary(source: StudioViewport.Coordinator.previewStreamShaderSource, options: nil)
        func pipeline(_ vertex: String, _ fragment: String) throws -> MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor(); p.vertexFunction = try XCTUnwrap(library.makeFunction(name: vertex)); p.fragmentFunction = try XCTUnwrap(library.makeFunction(name: fragment))
            p.colorAttachments[0].pixelFormat = .bgra8Unorm; p.depthAttachmentPixelFormat = .depth32Float_stencil8
            p.stencilAttachmentPixelFormat = .depth32Float_stencil8; p.rasterSampleCount = samples
            let color = p.colorAttachments[0]!
            color.isBlendingEnabled = true; color.sourceRGBBlendFactor = .sourceAlpha; color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one; color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: p)
        }
        func buffer<Value>(_ values: [Value]) throws -> MTLBuffer {
            try XCTUnwrap(values.withUnsafeBufferPointer { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count * MemoryLayout<Value>.stride, options: .storageModeShared) })
        }
        func texture(_ format: MTLPixelFormat, count: Int) throws -> MTLTexture {
            let p = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 128, height: 128, mipmapped: false)
            p.sampleCount = count; p.storageMode = .private; p.usage = .renderTarget
            if count > 1 { p.textureType = .type2DMultisample }; return try XCTUnwrap(device.makeTexture(descriptor: p))
        }
        let color = try texture(.bgra8Unorm, count: samples), depth = try texture(.depth32Float_stencil8, count: samples), resolved = try texture(.bgra8Unorm, count: 1)
        let pass = MTLRenderPassDescriptor(); pass.colorAttachments[0].texture = color; pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1); pass.colorAttachments[0].storeAction = samples > 1 ? .multisampleResolve : .store
        if samples > 1 { pass.colorAttachments[0].resolveTexture = resolved }
        pass.depthAttachment.texture = depth; pass.depthAttachment.loadAction = .clear; pass.depthAttachment.clearDepth = 1
        pass.stencilAttachment.texture = depth; pass.stencilAttachment.loadAction = .clear; pass.stencilAttachment.clearStencil = 0
        let queue = try XCTUnwrap(device.makeCommandQueue()), command = try XCTUnwrap(queue.makeCommandBuffer()), encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
        let opaque = try XCTUnwrap(StudioViewport.Coordinator.previewStreamUniforms(device: device, style: style, travel: false))
        let travel = try XCTUnwrap(StudioViewport.Coordinator.previewStreamUniforms(device: device, style: style, travel: true))
        let geometry = StudioPreviewBeadGeometry.octagonal, vertices = try buffer(geometry.vertices), indices = try buffer(geometry.indices), palette = try buffer(style.palette)
        let segments: MTLBuffer
        if let exactWholeBuffer { segments = exactWholeBuffer } else { segments = try buffer(draw.segments) }
        let depthState = MTLDepthStencilDescriptor(); depthState.depthCompareFunction = .lessEqual; depthState.isDepthWriteEnabled = true
        let write = try XCTUnwrap(device.makeDepthStencilState(descriptor: depthState)); depthState.isDepthWriteEnabled = false
        let read = try XCTUnwrap(device.makeDepthStencilState(descriptor: depthState))
        let range = exactWholeCount.map { 0..<$0 } ?? StudioPreviewDraw.range(layers: draw.layers, top: style.top, lowest: style.lowest, moveFraction: style.fraction)
        let beadPipeline = try pipeline("preview_vertex", "preview_fragment"), markerPipeline = try pipeline("marker_vertex", "marker_fragment")
        encoder.setCullMode(.none); encoder.setRenderPipelineState(beadPipeline); encoder.setDepthStencilState(write)
        encoder.setVertexBuffer(segments, offset: 0, index: 0); encoder.setVertexBuffer(opaque, offset: 0, index: 1)
        encoder.setVertexBuffer(vertices, offset: 0, index: 2); encoder.setVertexBuffer(palette, offset: 0, index: 3)
        var values = style.range; encoder.setVertexBytes(&values, length: MemoryLayout<SIMD2<Float>>.stride, index: 4); encoder.setFragmentBuffer(opaque, offset: 0, index: 1)
        var neighbours = SIMD2<UInt32>(UInt32(range.lowerBound), UInt32(range.upperBound))
        encoder.setVertexBytes(&neighbours, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 5)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: geometry.indices.count, indexType: .uint16, indexBuffer: indices, indexBufferOffset: 0, instanceCount: range.count, baseVertex: 0, baseInstance: range.lowerBound)
        encoder.setDepthStencilState(read)
        if style.travel || style.markers.contains(9) {
            encoder.setVertexBuffer(travel, offset: 0, index: 1); encoder.setFragmentBuffer(travel, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: range.count, baseInstance: range.lowerBound)
        }
        let markerRange = StudioPreviewDraw.markerRange(layers: draw.markerLayers, sourceMoves: draw.markerMoves, segmentLayers: draw.layers,
            segmentMoves: draw.sourceMoves, top: style.top, lowest: style.lowest, moveFraction: style.fraction)
        let markers = try buffer(draw.markers); var size: Float = 8
        var mask = style.markers.subtracting([9]).reduce(UInt32(0)) { $0 | (1 << UInt32(max(0, min($1, 31)))) }
        var placement = StudioPreviewMarkerGeometry.parameters(pixelScale: 2)
        encoder.setRenderPipelineState(markerPipeline); encoder.setVertexBuffer(markers, offset: 0, index: 0); encoder.setVertexBuffer(opaque, offset: 0, index: 1)
        encoder.setVertexBytes(&size, length: MemoryLayout<Float>.stride, index: 2); encoder.setVertexBytes(&mask, length: MemoryLayout<UInt32>.stride, index: 3)
        encoder.setVertexBytes(&placement, length: MemoryLayout<SIMD4<Float>>.stride, index: 4)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: markerRange.count, baseInstance: markerRange.lowerBound)
        encoder.endEncoding(); command.commit(); command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed, String(describing: command.error))
        return try pixels(samples > 1 ? resolved : color, device: device)
    }
    private func pixels(_ texture: MTLTexture, device: MTLDevice) throws -> [UInt8] {
        let bytes = texture.width * texture.height * 4, output = try XCTUnwrap(device.makeBuffer(length: bytes, options: .storageModeShared))
        let queue = try XCTUnwrap(device.makeCommandQueue()), command = try XCTUnwrap(queue.makeCommandBuffer()), blit = try XCTUnwrap(command.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: output, destinationOffset: 0,
            destinationBytesPerRow: texture.width * 4, destinationBytesPerImage: bytes)
        blit.endEncoding(); command.commit(); command.waitUntilCompleted(); XCTAssertEqual(command.status, .completed)
        return Array(UnsafeBufferPointer(start: output.contents().assumingMemoryBound(to: UInt8.self), count: bytes))
    }
    /// Compile the actual production shader twice, disabling only the new
    /// display-light contribution in the reference. Geometry and all other
    /// lighting stay identical, including the separately approved matte pass.
    private func inspectionLightingRenderer(device: MTLDevice, samples: Int,
                                             darkDisplayLight: Bool) throws -> StudioPreviewStreamRenderer {
        var source = StudioViewport.Coordinator.previewStreamShaderSource
        let contribution = "return shaded + float3(displayLight);"
        XCTAssertEqual(source.components(separatedBy: contribution).count, 2)
        if !darkDisplayLight { source = source.replacingOccurrences(of: contribution, with: "return shaded;") }
        let library = try device.makeLibrary(source: source + "\n" + StudioPreviewMacroLighting.shaderSource, options: nil)
        func pipeline(_ vertex: String, _ fragment: String) throws -> MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor()
            p.vertexFunction = try XCTUnwrap(library.makeFunction(name: vertex))
            p.fragmentFunction = try XCTUnwrap(library.makeFunction(name: fragment))
            p.colorAttachments[0].pixelFormat = .bgra8Unorm
            p.depthAttachmentPixelFormat = .depth32Float_stencil8
            p.stencilAttachmentPixelFormat = .depth32Float_stencil8; p.rasterSampleCount = samples
            let color = p.colorAttachments[0]!
            color.isBlendingEnabled = true; color.sourceRGBBlendFactor = .sourceAlpha
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one; color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: p)
        }
        return try StudioPreviewStreamRenderer(device: device, samples: samples,
            pipelines: (pipeline("preview_vertex", "preview_fragment"), pipeline("marker_vertex", "marker_fragment")),
            lighting: StudioPreviewMacroLighting.makePipelines(device: device, library: library, samples: samples))
    }

    private func inspectionLightingStyle(color: SIMD4<Float>, mode: StudioPreviewColorMode = .material,
                                          macro: Bool) -> StudioPreviewStreamStyle {
        let base = style(top: 517, mode: mode, travel: false, markers: [], large: true)
        var result = StudioPreviewStreamStyle(mvp: base.mvp, eye: base.eye, width: base.width, height: base.height,
            projectionY: base.projectionY, pixelScale: base.pixelScale,
            palette: [color, color, SIMD4(0.5, 0.5, 0.5, 1)], mode: mode, range: base.range,
            hidden: base.hidden, top: base.top, lowest: base.lowest, fraction: base.fraction,
            travel: false, markers: [])
        result.clear = .zero; result.macroLighting = macro; result.macroNearCutoff = 0.001
        return result
    }

    func testDarkOpaqueInspectionShowsSurfaceVariationWithoutChangingGeometryOrAlpha() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        for samples in [1, 4] where device.supportsTextureSampleCount(samples) {
            let baseline = try inspectionLightingRenderer(device: device, samples: samples, darkDisplayLight: false)
            let candidate = try inspectionLightingRenderer(device: device, samples: samples, darkDisplayLight: true)
            for macro in [false, true] {
                let style = inspectionLightingStyle(color: SIMD4(0.02, 0.02, 0.02, 1), macro: macro)
                let old = try await render(baseline, source: source, owner: owner, style: style)
                let new = try await render(candidate, source: source, owner: owner, style: style)
                let a = try pixels(old.texture, device: device), b = try pixels(new.texture, device: device)
                XCTAssertEqual(old.statistics.beadInstances, new.statistics.beadInstances)
                XCTAssertEqual(old.statistics.beadTriangles, new.statistics.beadTriangles)
                XCTAssertEqual(new.statistics.macroEnabled, macro)
                XCTAssertEqual(stride(from: 3, to: a.count, by: 4).filter { a[$0] != b[$0] }.count, 0,
                    "Lighting must preserve exact MSAA alpha and geometry coverage")
                let interior = stride(from: 0, to: a.count, by: 4).filter { a[$0+3] == 255 }
                XCTAssertGreaterThan(interior.count, 0, "This must exercise actual opaque bead surfaces")
                let before = interior.map { Int(a[$0]) }, after = interior.map { Int(b[$0]) }
                let oldMean = Double(before.reduce(0, +)) / Double(max(1, before.count))
                let newMean = Double(after.reduce(0, +)) / Double(max(1, after.count))
                XCTAssertGreaterThan(newMean, oldMean + 3, "A nearly black surface must become readable")
                XCTAssertGreaterThan((after.max() ?? 0) - (after.min() ?? 0), 4,
                    "The surface needs orientation shading, not a flat lifted silhouette (samples \(samples), macro \(macro), "
                    + "lit \(after.min() ?? 0)...\(after.max() ?? 0), unlit \(before.min() ?? 0)...\(before.max() ?? 0), mean \(oldMean) to \(newMean))")
                XCTAssertLessThan(after.max() ?? 255, 80, "Black must remain visibly dark")
                XCTAssertEqual(interior.filter { b[$0] != b[$0+1] || b[$0+1] != b[$0+2] }.count, 0,
                    "Neutral black may gain light but must not acquire a color cast")
            }
            await baseline.suspendAndRelease(); await candidate.suspendAndRelease()
        }
    }

    func testDarkDisplayLightPreservesSaturatedWhiteRangeAndTranslucentPixels() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let cases: [(String, SIMD4<Float>, StudioPreviewColorMode)] = [
            ("saturated dark blue", SIMD4(0.01, 0.03, 0.08, 1), .material),
            ("colored filament", SIMD4(0.98, 0.84, 0.40, 1), .material),
            ("white filament", SIMD4(0.95, 0.95, 0.95, 1), .material),
            ("translucent black", SIMD4(0.02, 0.02, 0.02, 0.5), .material),
            ("speed range", SIMD4(0.02, 0.02, 0.02, 1), .speed),
            ("line type", SIMD4(0.02, 0.02, 0.02, 1), .feature)
        ]
        for samples in [1, 4] where device.supportsTextureSampleCount(samples) {
            let baseline = try inspectionLightingRenderer(device: device, samples: samples, darkDisplayLight: false)
            let candidate = try inspectionLightingRenderer(device: device, samples: samples, darkDisplayLight: true)
            for (name, color, mode) in cases {
                for macro in [false, true] {
                    let style = inspectionLightingStyle(color: color, mode: mode, macro: macro)
                    let old = try await render(baseline, source: source, owner: owner, style: style)
                    let new = try await render(candidate, source: source, owner: owner, style: style)
                    let a = try pixels(old.texture, device: device), b = try pixels(new.texture, device: device)
                    XCTAssertTrue(a == b, "Dark-display light changed \(name); samples=\(samples), macro=\(macro), differing bytes=\(zip(a, b).filter { $0.0 != $0.1 }.count)")
                    if color.w < 1 || mode == .speed { XCTAssertFalse(new.statistics.macroEnabled) }
                }
            }
            await baseline.suspendAndRelease(); await candidate.suspendAndRelease()
        }
    }

    func testMacroStreamPassAndMaterialFallbackKeepGeometryAndAlpha() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        for samples in [1, 4] where device.supportsTextureSampleCount(samples) {
            let renderer = try StudioPreviewStreamRenderer(device: device, samples: samples)
            let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
            let plainStyle = style(top: 517, large: true)
            let baseline = try await render(renderer, source: source, owner: owner, style: plainStyle)
            let oldPixels = try pixels(baseline.texture, device: device)
            var litStyle = plainStyle; litStyle.macroLighting = true; litStyle.macroNearCutoff = 0.001
            let lit = try await render(renderer, source: source, owner: owner, style: litStyle)
            let litPixels = try pixels(lit.texture, device: device)
            XCTAssertTrue(lit.statistics.macroEnabled, "the actual MRT and postpass were admitted")
            XCTAssertGreaterThan(stride(from: 0, to: oldPixels.count, by: 4).filter {
                oldPixels[$0] != litPixels[$0] || oldPixels[$0 + 1] != litPixels[$0 + 1] || oldPixels[$0 + 2] != litPixels[$0 + 2]
            }.count, 0, "the postpass must change visible pixels")
            XCTAssertEqual(lit.statistics.beadInstances, baseline.statistics.beadInstances)
            XCTAssertEqual(lit.statistics.travelInstances, baseline.statistics.travelInstances)
            XCTAssertEqual(lit.statistics.markerInstances, baseline.statistics.markerInstances)
            XCTAssertEqual(lit.statistics.beadTriangles, baseline.statistics.beadTriangles)
            XCTAssertEqual(lit.statistics.maximumPending, 1)
            XCTAssertEqual(stride(from: 3, to: oldPixels.count, by: 4).filter { oldPixels[$0] != litPixels[$0] }.count, 0)
            // A real color-0-only base pipeline must finish before MRT begins.
            let shells = try shellFixture(device: device, samples: samples, counts: [3])
            var baseStyle = style(top: 517, lowest: 1, large: true); baseStyle.macroLighting = true
            let withBase = try await renderOverlays(renderer, source: source, owner: owner, style: baseStyle,
                                                    base: shells.base, batches: shells.batches)
            XCTAssertTrue(withBase.statistics.macroEnabled)
            XCTAssertEqual(withBase.statistics.maximumPending, 1)
            var translucent = style(top: 517, large: true, translucent: true); translucent.macroLighting = true
            let fallback = try await render(renderer, source: source, owner: owner, style: translucent)
            XCTAssertFalse(fallback.statistics.macroEnabled)
            XCTAssertEqual(fallback.statistics.macroAlbedoBytes, 0)
            let fallbackPixels = try pixels(fallback.texture, device: device)
            var translucentPlain = translucent; translucentPlain.macroLighting = false
            let translucentReference = try await render(renderer, source: source, owner: owner, style: translucentPlain)
            XCTAssertEqual(fallbackPixels, try pixels(translucentReference.texture, device: device), "translucent fallback is exact")
            var near = litStyle; near.macroNearCutoff = 1000
            let nearFrame = try await render(renderer, source: source, owner: owner, style: near)
            XCTAssertTrue(nearFrame.statistics.macroEnabled)
            XCTAssertEqual(try pixels(nearFrame.texture, device: device), oldPixels, "near bypass is exact")
            var invalid = litStyle; invalid.macroNearCutoff = -1
            let invalidFallback = try await render(renderer, source: source, owner: owner, style: invalid)
            XCTAssertFalse(invalidFallback.statistics.macroEnabled)
            XCTAssertEqual(invalidFallback.statistics.macroAlbedoBytes, 0)
            var masked = style(top: 517, mode: .material, hidden: SIMD4(1 << 2, 0, 0, 0), large: true)
            masked.macroLighting = true; masked.macroNearCutoff = 0.001
            let filtered = try await render(renderer, source: source, owner: owner, style: masked)
            XCTAssertTrue(filtered.statistics.macroEnabled)
            var maskedReference = masked; maskedReference.macroLighting = false
            let filteredBaseline = try await render(renderer, source: source, owner: owner, style: maskedReference)
            XCTAssertEqual(try pixels(filtered.texture, device: device), try pixels(filteredBaseline.texture, device: device),
                           "hidden role never appears in the material mask")
            var feature = style(top: 517, mode: .speed, large: true); feature.macroLighting = true
            let featureFallback = try await render(renderer, source: source, owner: owner, style: feature)
            XCTAssertFalse(featureFallback.statistics.macroEnabled)
            var featurePlain = feature; featurePlain.macroLighting = false
            let reference = try await render(renderer, source: source, owner: owner, style: featurePlain)
            XCTAssertEqual(try pixels(featureFallback.texture, device: device), try pixels(reference.texture, device: device))
        }
    }

    func testMacroTransparentCoverageAndDepthOccluderMatchBaseline() async throws {
        let fixture = try await self.fixture(manyLayers: true), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        for samples in [1, 4] where device.supportsTextureSampleCount(samples) {
            let renderer = try StudioPreviewStreamRenderer(device: device, samples: samples)
            let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
            let shell = try shellFixture(device: device, samples: samples, counts: [3])
            var plain = style(top: 517, travel: false, markers: [], large: true); plain.clear = .zero
            let baseline = try await renderOverlays(renderer, source: source, owner: owner, style: plain, base: shell.base, batches: [])
            let baselinePixels = try pixels(baseline.texture, device: device)
            var lit = plain; lit.macroLighting = true; lit.macroNearCutoff = 0.001
            let changed = try await renderOverlays(renderer, source: source, owner: owner, style: lit, base: shell.base, batches: [])
            let changedPixels = try pixels(changed.texture, device: device)
            XCTAssertTrue(changed.statistics.macroEnabled)
            XCTAssertEqual(stride(from: 3, to: baselinePixels.count, by: 4).filter { baselinePixels[$0] != changedPixels[$0] }.count, 0,
                           "transparent background and object coverage must be unchanged")
            // Render exactly the same opaque base with every bead role hidden.
            // Pixels where it remains visible in baseline must stay untouched.
            var baseOnly = style(top: 517, hidden: SIMD4(.max, .max, .max, .max), travel: false, markers: [], large: true)
            baseOnly.clear = .zero
            let reference = try await renderOverlays(renderer, source: source, owner: owner, style: baseOnly, base: shell.base, batches: [])
            let basePixels = try pixels(reference.texture, device: device)
            var observed = 0, altered = 0
            for i in stride(from: 0, to: baselinePixels.count, by: 4) where basePixels[i+3] == 255 {
                if (0..<4).allSatisfy({ baselinePixels[i+$0] == basePixels[i+$0] }) {
                    observed += 1
                    if !(0..<4).allSatisfy({ changedPixels[i+$0] == baselinePixels[i+$0] }) { altered += 1 }
                }
            }
            XCTAssertGreaterThan(observed, 0, "base occluder must actually cover pixels")
            XCTAssertEqual(altered, 0, "macro pass cannot shade the depth-occluding base")
        }
    }

    func testMacroMixedPaletteKeepsVisibleColorIdentityAcrossBoundary() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        for samples in [1, 4] where device.supportsTextureSampleCount(samples) {
            let renderer = try StudioPreviewStreamRenderer(device: device, samples: samples)
            let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
            var plain = style(travel: false, markers: []); plain.clear = .zero
            let baseline = try await render(renderer, source: source, owner: owner, style: plain)
            let a = try pixels(baseline.texture, device: device)
            var lit = plain; lit.macroLighting = true; lit.macroNearCutoff = 0.001
            let frame = try await render(renderer, source: source, owner: owner, style: lit)
            XCTAssertTrue(frame.statistics.macroEnabled)
            let b = try pixels(frame.texture, device: device)
            var orange = 0, blue = 0, switched = 0
            for i in stride(from: 0, to: a.count, by: 4) where a[i+3] == 255 {
                let delta = Int(a[i+2]) - Int(a[i]) // BGRA: red minus blue.
                let next = Int(b[i+2]) - Int(b[i])
                if delta > 20 { orange += 1; if next < 0 { switched += 1 } }
                if delta < -20 { blue += 1; if next > 0 { switched += 1 } }
            }
            XCTAssertGreaterThan(orange, 0); XCTAssertGreaterThan(blue, 0)
            XCTAssertEqual(switched, 0, "material boundaries must not borrow the other slot's color")
        }
    }

    func testMacroFeatureRolesPreserveIdentityAndHiddenRoles() async throws {
        let fixture = try await self.fixture(manyLayers: true, differentRoles: true)
        let source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        for samples in [1, 4] where device.supportsTextureSampleCount(samples) {
            let renderer = try StudioPreviewStreamRenderer(device: device, samples: samples)
            let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
            var plain = style(top: 517, mode: .feature, travel: false, markers: [], large: true); plain.clear = .zero
            let original = try await render(renderer, source: source, owner: owner, style: plain)
            let a = try pixels(original.texture, device: device)
            var lit = plain; lit.macroLighting = true; lit.macroNearCutoff = 0.001
            let frame = try await render(renderer, source: source, owner: owner, style: lit)
            let b = try pixels(frame.texture, device: device)
            XCTAssertTrue(frame.statistics.macroEnabled)
            XCTAssertEqual(frame.statistics.beadInstances, original.statistics.beadInstances)
            XCTAssertEqual(frame.statistics.beadTriangles, original.statistics.beadTriangles)
            var red = 0, green = 0, switched = 0, changed = 0
            for i in stride(from: 0, to: a.count, by: 4) where a[i+3] == 255 {
                let delta = Int(a[i+2]) - Int(a[i+1]), next = Int(b[i+2]) - Int(b[i+1])
                if delta > 20 { red += 1; if next < 0 { switched += 1 } }
                if delta < -20 { green += 1; if next > 0 { switched += 1 } }
                if (0..<3).contains(where: { a[i+$0] != b[i+$0] }) { changed += 1 }
            }
            XCTAssertGreaterThan(red, 0); XCTAssertGreaterThan(green, 0)
            XCTAssertGreaterThan(changed, 0, "the feature postpass must change actual interior pixels")
            XCTAssertEqual(switched, 0, "role boundaries cannot borrow the neighbouring role color")
            XCTAssertEqual(stride(from: 3, to: a.count, by: 4).filter { a[$0] != b[$0] }.count, 0)
            var hiddenPlain = style(top: 517, mode: .feature, hidden: SIMD4(1 << 3, 0, 0, 0), travel: false, markers: [], large: true)
            hiddenPlain.clear = .zero
            let hiddenBaseline = try await render(renderer, source: source, owner: owner, style: hiddenPlain)
            let h = try pixels(hiddenBaseline.texture, device: device)
            var hiddenLit = hiddenPlain; hiddenLit.macroLighting = true; hiddenLit.macroNearCutoff = 0.001
            let hiddenFrame = try await render(renderer, source: source, owner: owner, style: hiddenLit)
            let k = try pixels(hiddenFrame.texture, device: device)
            XCTAssertTrue(hiddenFrame.statistics.macroEnabled)
            XCTAssertEqual(stride(from: 3, to: h.count, by: 4).filter { h[$0] != k[$0] }.count, 0)
            XCTAssertEqual(stride(from: 0, to: k.count, by: 4).filter { k[$0+3] == 255 && Int(k[$0+2]) - Int(k[$0+1]) > 20 }.count, 0,
                           "hidden red role must not appear in the mask or output")
        }
    }

    func testHeldMacroBaseCannotPublishAfterCancellation() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let renderer = try StudioPreviewStreamRenderer(device: device, queue: queue, samples: 1)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let first = try await render(renderer, source: source, owner: owner, style: style())
        let event = try XCTUnwrap(device.makeSharedEvent()), blocker = try XCTUnwrap(queue.makeCommandBuffer())
        defer { event.signaledValue = 1 }
        blocker.encodeWaitForEvent(event, value: 1); blocker.commit()
        var publications = 0, failures = 0
        var lit = style(); lit.macroLighting = true; lit.macroNearCutoff = 0.001
        renderer.request(source: source, owner: owner, style: lit,
                         publish: { _ in publications += 1 }, fail: { _ in failures += 1 })
        let held = await wait { renderer.statistics.macroEnabled && renderer.statistics.pending == 1 }
        XCTAssertTrue(held)
        renderer.cancel(); event.signaledValue = 1
        let retired = await wait { renderer.statistics.pending == 0 }
        XCTAssertTrue(retired); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(publications, 0); XCTAssertEqual(failures, 0)
        XCTAssertTrue(renderer.completedFrame?.texture === first.texture)
        XCTAssertFalse(renderer.statistics.macroFallback)
    }

    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    func testMacroOnlyGPUFailureRetriesOnceAndPublishesBaseline() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let plain = style(), baseline = try await render(renderer, source: source, owner: owner, style: plain)
        let original = try pixels(baseline.texture, device: device)
        var failures = 0
        renderer.macroFailureForTesting = { failures += 1; throw StudioPreviewStreamRenderer.Failure.gpu("injected macro failure") }
        var lit = plain; lit.macroLighting = true; lit.macroNearCutoff = 0.001
        let recovered = try await render(renderer, source: source, owner: owner, style: lit)
        XCTAssertEqual(failures, 1)
        XCTAssertTrue(recovered.statistics.macroFallback)
        XCTAssertFalse(recovered.statistics.macroEnabled)
        XCTAssertEqual(recovered.style, lit, "retry preserves the request identity")
        XCTAssertEqual(try pixels(recovered.texture, device: device), original)
        XCTAssertEqual(recovered.statistics.maximumPending, 1)
    }
    func testMacroCancellationIsNotRetriedOrPublished() async throws {
        let fixture = try await self.fixture(), source = try await StudioPreviewStreamSource.open(fixture.prepared)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), renderer = try StudioPreviewStreamRenderer(device: device, samples: 1)
        let owner = StudioPreviewStreamRenderer.Owner(project: UUID(), preview: UUID(), revision: revision)
        let original = try await render(renderer, source: source, owner: owner, style: style())
        var calls = 0, publications = 0, errors = 0
        renderer.macroFailureForTesting = { calls += 1; throw CancellationError() }
        var lit = style(); lit.macroLighting = true; lit.macroNearCutoff = 0.001
        renderer.request(source: source, owner: owner, style: lit,
                         publish: { _ in publications += 1 }, fail: { _ in errors += 1 })
        let didFinish = await wait { calls == 1 && renderer.statistics.pending == 0 }
        XCTAssertTrue(didFinish)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(calls, 1); XCTAssertEqual(publications, 0); XCTAssertEqual(errors, 0)
        XCTAssertFalse(renderer.statistics.macroFallback)
        XCTAssertTrue(renderer.completedFrame?.texture === original.texture)
    }
    #endif

}
#endif
