import XCTest
import Metal
import simd
@testable import Studio

/// Execute the same Metal placement helpers used by marker_vertex. These
/// checks catch depth-bias ghosting without relying on a Swift reimplementation.
@MainActor final class StudioPreviewMarkerGeometryTests: XCTestCase {
    private struct Query {
        var mvp: simd_float4x4
        var eye: SIMD4<Float>
        var point: SIMD4<Float>
        var viewport: SIMD4<Float>
        var style: SIMD4<Float>
        var values: SIMD4<Float>
    }
    private struct Result { var clip: SIMD4<Float>; var info: SIMD4<Float> }

    func testMarkerPlacementStaysWithinSurfaceOffsetAtPlateFitCloseAndNearPlane() throws {
        var queries: [Query] = []
        for distance: Float in [600, 1200, 20, 50] {
            queries.append(query(distance: distance))
        }
        // A point only 0.001 mm beyond the near plane must not be pulled
        // through it by even the bounded surface offset.
        var near = query(distance: 600)
        near.point.z = 600 - (0.6 + 0.001); queries.append(near)
        var clipped = near; clipped.point.z = 600 - (0.6 - 0.01); queries.append(clipped)
        var ordinary = query(distance: 600); ordinary.values.y = 0; queries.append(ordinary)
        // At a large coordinate, adding 0.02 can round outward in Float.
        var largeCoordinate = query(distance: 600)
        largeCoordinate.point.z = 500; queries.append(largeCoordinate)
        let results = try execute(queries)
        XCTAssertEqual(results.count, queries.count)
        guard results.count == queries.count else { return }
        for index in [0, 1, 2, 3, 4, 6, 7] {
            let result = results[index]
            // Read the actual Float-space displacement used by the shared
            // GPU helper. Inverting a distant perspective MVP is ill-conditioned
            // and can manufacture a larger world-space error than the move.
            let displacement = SIMD3(result.info.y, result.info.z, result.info.w)
            XCTAssertLessThanOrEqual(simd_length(displacement), 0.020001, "Rendering must not move a marker beyond 0.02 mm")
            XCTAssertGreaterThanOrEqual(result.clip.z, 0)
            XCTAssertLessThanOrEqual(result.clip.z, result.clip.w)
            XCTAssertTrue([displacement.x, displacement.y, displacement.z, result.info.x].allSatisfy(\.isFinite))
        }
        for index in [0, 1, 7] {
            XCTAssertGreaterThan(simd_length(SIMD3(results[index].info.y, results[index].info.z, results[index].info.w)), 0)
        }
        for index in [0, 1] {
            // At whole-plate distance the old constant clip-depth bias moved
            // a seam about 12/24 mm, through this genuinely nearer surface.
            let wall = queries[index].mvp * SIMD4<Float>(0, 0, 1, 1)
            let marker = results[index].clip
            XCTAssertGreaterThan(marker.z / marker.w, wall.z / wall.w,
                                 "A seam 1 mm behind a wall must remain depth-occluded at plate fit")
        }
        XCTAssertLessThan(results[5].clip.z, 0, "An originally near-clipped marker must stay clipped")
        for index in 0..<5 {
            XCTAssertGreaterThanOrEqual(results[index].info.x, 1)
            XCTAssertLessThanOrEqual(results[index].info.x, 4, "Seams must not exceed two points at Retina scale")
        }
        XCTAssertGreaterThan(results[2].info.x, results[0].info.x, "Seams grow when approaching, up to the small screen cap")
        XCTAssertEqual(results[6].info.x, 8, "Non-seam marker sizes retain the existing four-point style")
    }

    private func query(distance: Float) -> Query {
        let near = max(0.02, distance / 1000), far = max(distance + 1000, 1000)
        let sy: Float = 1 / tan(.pi / 8)
        let projection = simd_float4x4(columns: (SIMD4(sy * 0.75, 0, 0, 0), SIMD4(0, sy, 0, 0),
            SIMD4(0, 0, far / (near - far), -1), SIMD4(0, 0, near * far / (near - far), 0)))
        var view = matrix_identity_float4x4; view.columns.3.z = -distance
        return Query(mvp: projection * view, eye: SIMD4(0, 0, distance, 1), point: SIMD4(0, 0, 0, 1),
            viewport: SIMD4(2400, 1800, sy, 0), style: StudioPreviewMarkerGeometry.parameters(pixelScale: 2),
            values: SIMD4(8, 1, 0, 0))
    }

    private func execute(_ queries: [Query]) throws -> [Result] {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(), "Preview requires a Metal device")
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        \(StudioPreviewMarkerGeometry.metalSource)
        struct Query { float4x4 mvp; float4 eye; float4 point; float4 viewport; float4 style; float4 values; };
        struct Result { float4 clip; float4 info; };
        kernel void marker_geometry_test(const device Query* queries [[buffer(0)]], device Result* results [[buffer(1)]],
                                         constant uint& count [[buffer(2)]], uint index [[thread_position_in_grid]]) {
            if (index >= count) return;
            Query q = queries[index];
            float3 actualOffset;
            float4 clip = preview_marker_clip_measured(q.point.xyz, q.eye.xyz, q.mvp, q.style.x, actualOffset);
            results[index].clip = clip;
            results[index].info = float4(preview_marker_diameter(clip, q.viewport, q.values.x, q.style, q.values.y > 0.5), actualOffset);
        }
        """
        let library = try device.makeLibrary(source: source, options: nil)
        let pipeline = try device.makeComputePipelineState(function: try XCTUnwrap(library.makeFunction(name: "marker_geometry_test")))
        let input = try XCTUnwrap(queries.withUnsafeBufferPointer { buffer in
            device.makeBuffer(bytes: buffer.baseAddress!, length: queries.count * MemoryLayout<Query>.stride, options: .storageModeShared)
        })
        let output = try XCTUnwrap(device.makeBuffer(length: queries.count * MemoryLayout<Result>.stride, options: .storageModeShared))
        let queue = try XCTUnwrap(device.makeCommandQueue()), command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeComputeCommandEncoder())
        var count = UInt32(queries.count)
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(input, offset: 0, index: 0); encoder.setBuffer(output, offset: 0, index: 1)
        encoder.setBytes(&count, length: MemoryLayout<UInt32>.stride, index: 2)
        encoder.dispatchThreads(MTLSize(width: queries.count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.endEncoding(); command.commit(); command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed, String(describing: command.error))
        guard command.status == .completed else { return [] }
        let pointer = output.contents().bindMemory(to: Result.self, capacity: queries.count)
        return Array(UnsafeBufferPointer(start: pointer, count: queries.count))
    }
}
