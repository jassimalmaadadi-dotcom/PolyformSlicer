import XCTest
import Metal
import simd
@testable import Studio

#if targetEnvironment(simulator)
/// Render the production preview_vertex/preview_fragment, rather than a Swift
/// copy of the clipping math. Only isolated offscreen Metal resources are used.
@MainActor final class StudioPreviewTravelClippingTests: XCTestCase {
    func testTravelAndWipeCrossingEyeRetainExactlyTheVisiblePart() throws {
        let renderer = try Renderer()
        for wipe in [false, true] {
            // Identity MVP lets these endpoints express the post-projection
            // clip coordinates directly. Near-plane intersection is (0,0,0,.25).
            let crossing = try renderer.draw(start: [-0.5, 0, -0.5, -0.5], end: [0.5, 0, 0.5, 1], wipe: wipe)
            let clipped = try renderer.draw(start: [0, 0, 0, 0.25], end: [0.5, 0, 0.5, 1], wipe: wipe)
            XCTAssertTrue(crossing.contains { $0 != 0 }, "The in-front half must stay visible when the other endpoint crosses the eye")
            XCTAssertEqual(crossing, clipped, "Travel and wipe must match the already clipped centerline")
            let reversed = try renderer.draw(start: [0.5, 0, 0.5, 1], end: [-0.5, 0, -0.5, -0.5], wipe: wipe)
            XCTAssertEqual(crossing, reversed)
        }
    }

    func testFrontLinesKeepExactStyleAndFullyClippedLinesStayHidden() throws {
        let renderer = try Renderer()
        for wipe in [false, true] {
            let front = try renderer.draw(start: [-0.5, 0, 0.5, 1], end: [0.5, 0, 0.5, 1], wipe: wipe)
            let colored = stride(from: 0, to: front.count, by: 4).filter { front[$0] != 0 || front[$0 + 1] != 0 || front[$0 + 2] != 0 }
            XCTAssertEqual(colored.count, 64, "The ordinary horizontal travel remains exactly one pixel wide")
            for index in colored {
                XCTAssertEqual(Array(front[index..<(index + 4)]), wipe ? [0, 255, 255, 217] : [191, 166, 140, 71])
            }
            let clipped: [(SIMD4<Float>, SIMD4<Float>)] = [
                ([-0.5, 0, -0.5, 1], [0.5, 0, -0.1, 1]),
                ([-0.5, 0, -0.5, -1], [0.5, 0, -0.1, -1])
            ]
            for endpoints in clipped {
                XCTAssertTrue(try renderer.draw(start: endpoints.0, end: endpoints.1, wipe: wipe).allSatisfy { $0 == 0 })
            }
        }
    }

    @MainActor private final class Renderer {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState

        init() throws {
            device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), "Preview requires Metal")
            queue = try XCTUnwrap(device.makeCommandQueue())
            let library = try device.makeLibrary(source: StudioViewport.Coordinator.thickLineTestShaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = try XCTUnwrap(library.makeFunction(name: "preview_vertex"))
            descriptor.fragmentFunction = try XCTUnwrap(library.makeFunction(name: "preview_fragment"))
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        }

        func draw(start: SIMD4<Float>, end: SIMD4<Float>, wipe: Bool) throws -> [UInt8] {
            let buffers = try XCTUnwrap(StudioViewport.Coordinator.previewTravelTestBuffers(device: device, start: start, end: end, wipe: wipe))
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 128, height: 128, mipmapped: false)
            descriptor.usage = .renderTarget; descriptor.storageMode = .private
            let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            let bytes = 128 * 128 * 4
            let readback = try XCTUnwrap(device.makeBuffer(length: bytes, options: .storageModeShared))
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBuffer(buffers.segments, offset: 0, index: 0)
            encoder.setVertexBuffer(buffers.uniforms, offset: 0, index: 1)
            encoder.setVertexBuffer(buffers.dummy, offset: 0, index: 2)
            encoder.setVertexBuffer(buffers.dummy, offset: 0, index: 3)
            encoder.setVertexBuffer(buffers.dummy, offset: 0, index: 4)
            var neighbours = SIMD2<UInt32>(0, 1); encoder.setVertexBytes(&neighbours, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 5)
            encoder.setFragmentBuffer(buffers.uniforms, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            encoder.endEncoding()
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: 128, height: 128, depth: 1), to: readback, destinationOffset: 0,
                destinationBytesPerRow: 512, destinationBytesPerImage: bytes)
            blit.endEncoding(); command.commit(); command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed, String(describing: command.error))
            return Array(UnsafeBufferPointer(start: readback.contents().assumingMemoryBound(to: UInt8.self), count: bytes))
        }
    }
}
#endif
