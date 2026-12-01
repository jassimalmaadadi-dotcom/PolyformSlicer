import XCTest
import Metal
import simd
@testable import Studio

#if targetEnvironment(simulator)
/// Compares the actual extrusion vertex and fragment shaders with the single
/// specular term enabled/disabled, using the identical geometry and depth test.
@MainActor final class StudioPreviewFilamentHighlightTests: XCTestCase {
    func testBlackHighlightIsBoundedWithoutChangingCoverageDepthOrAlpha() throws {
        let result = try renderPair(mode: .material, projectedViewport: 128)
        var improved = 0
        for i in stride(from: 0, to: result.on.count, by: 4) {
            XCTAssertEqual(result.on[i + 3], result.off[i + 3])
            for channel in 0..<3 {
                let delta = Int(result.on[i + channel]) - Int(result.off[i + channel])
                XCTAssertGreaterThanOrEqual(delta, 0)
                XCTAssertLessThanOrEqual(delta, 20) // ceil(0.075 * 255), plus rounding
                if delta > 0 { improved += 1 }
            }
        }
        XCTAssertGreaterThan(improved, 0, "Black extrusion must receive a visible highlight")
        XCTAssertEqual(result.onDepth, result.offDepth, "Lighting must not alter the depth buffer")
    }

    func testSmallProjectedBeadDoesNotGainTopStripesAndFeatureSchemeIsUnchanged() throws {
        let pair = try renderPair(mode: .material, projectedViewport: 1)
        // Compare a central top strip, away from the bead caps and side facets.
        // Distant eye makes view direction effectively constant across this strip.
        let differences = (40..<88).map { x in
            let i = (64 * 128 + x) * 4
            return Int(pair.on[i]) - Int(pair.off[i])
        }
        XCTAssertGreaterThan(differences.min() ?? 0, 0)
        XCTAssertLessThanOrEqual((differences.max() ?? 0) - (differences.min() ?? 0), 2)
        let feature = try renderPair(mode: .feature, projectedViewport: 128)
        XCTAssertEqual(feature.on, feature.off)
        XCTAssertEqual(feature.onDepth, feature.offDepth)
    }

    private func renderPair(mode: StudioPreviewColorMode, projectedViewport: Float) throws -> (on: [UInt8], off: [UInt8], onDepth: [UInt8], offDepth: [UInt8]) {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice()), queue = try XCTUnwrap(device.makeCommandQueue())
        let source = StudioViewport.Coordinator.thickLineTestShaderSource
        let token = "out.world.x = 0.075 * pow(reflected, 20.0);"
        XCTAssertTrue(source.contains(token))
        let baseline = source.replacingOccurrences(of: token, with: "out.world.x = 0.0 * pow(reflected, 20.0);")
        let segment = StudioPreparedPreviewDraw.Segment(start: [-0.8, 0, 0.5, 1], end: [0.8, 0, 0.5, 1],
            materialSlot: [0, 0, 0, 0], feature: [0.4, 0.6, 0.8, 0.8], info: [0.4, 0, 1, 0.2], values: .zero)
        let buffers = try XCTUnwrap(StudioViewport.Coordinator.previewBeadTestBuffers(device: device, segments: [segment],
            palette: [[0.2, 0.2, 0.2, 0.8]], mvp: matrix_identity_float4x4,
            viewport: [128, projectedViewport, 1, 0], mode: mode, eye: [-350, 450, 820]))
        let mesh = StudioPreviewBeadGeometry.octagonal
        let vertices = try XCTUnwrap(mesh.vertices.withUnsafeBufferPointer { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared) })
        let indices = try XCTUnwrap(mesh.indices.withUnsafeBufferPointer { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count * MemoryLayout<UInt16>.stride, options: .storageModeShared) })
        func draw(_ shader: String) throws -> ([UInt8], [UInt8]) {
            let library = try device.makeLibrary(source: shader, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = try XCTUnwrap(library.makeFunction(name: "preview_vertex"))
            descriptor.fragmentFunction = try XCTUnwrap(library.makeFunction(name: "preview_fragment"))
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm; descriptor.depthAttachmentPixelFormat = .depth32Float
            let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            let depthDesc = MTLDepthStencilDescriptor(); depthDesc.isDepthWriteEnabled = true; depthDesc.depthCompareFunction = .greater
            let depthState = try XCTUnwrap(device.makeDepthStencilState(descriptor: depthDesc))
            func texture(_ format: MTLPixelFormat) throws -> MTLTexture {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 128, height: 128, mipmapped: false)
                d.usage = .renderTarget; d.storageMode = .private
                return try XCTUnwrap(device.makeTexture(descriptor: d))
            }
            let color = try texture(.bgra8Unorm), depth = try texture(.depth32Float)
            let colorBytes = try XCTUnwrap(device.makeBuffer(length: 65536, options: .storageModeShared)), depthBytes = try XCTUnwrap(device.makeBuffer(length: 65536, options: .storageModeShared))
            let pass = MTLRenderPassDescriptor(); pass.colorAttachments[0].texture = color
            pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
            pass.depthAttachment.texture = depth; pass.depthAttachment.loadAction = .clear; pass.depthAttachment.clearDepth = 0; pass.depthAttachment.storeAction = .store
            let command = try XCTUnwrap(queue.makeCommandBuffer()), encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.setRenderPipelineState(pipeline); encoder.setDepthStencilState(depthState)
            encoder.setVertexBuffer(buffers.segments, offset: 0, index: 0); encoder.setVertexBuffer(buffers.uniforms, offset: 0, index: 1)
            encoder.setVertexBuffer(vertices, offset: 0, index: 2); encoder.setVertexBuffer(buffers.palette, offset: 0, index: 3)
            encoder.setVertexBuffer(buffers.range, offset: 0, index: 4); encoder.setFragmentBuffer(buffers.uniforms, offset: 0, index: 1)
            var neighbours = SIMD2<UInt32>(0, 1); encoder.setVertexBytes(&neighbours, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 5)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indices.count, indexType: .uint16, indexBuffer: indices, indexBufferOffset: 0)
            encoder.endEncoding()
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            for (texture, buffer) in [(color, colorBytes), (depth, depthBytes)] {
                blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                          sourceSize: .init(width: 128, height: 128, depth: 1), to: buffer, destinationOffset: 0,
                          destinationBytesPerRow: 512, destinationBytesPerImage: 65536)
            }
            blit.endEncoding(); command.commit(); command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed, String(describing: command.error))
            func bytes(_ buffer: MTLBuffer) -> [UInt8] { Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: UInt8.self), count: 65536)) }
            return (bytes(colorBytes), bytes(depthBytes))
        }
        let on = try draw(source), off = try draw(baseline)
        return (on.0, off.0, on.1, off.1)
    }
}
#endif
