import Metal
import simd

/// Occlusion culling for moving Preview frames, without changing the image.
///
/// About 5% of a dense print's beads own a pixel from a usual view. Pass 1
/// draws the beads the last moving frame found visible (a compacted list in
/// source order). A farthest-depth pyramid of that pass tests every bead's
/// box: a bead whose nearest point lies behind the farthest depth already drawn
/// over its footprint cannot show, because later draws only bring depth
/// nearer. Pass 2 draws the beads that became visible. Both passes read the
/// same bead shader through the list (`preview_vertex_listed`), so colours and
/// joins are unchanged. Resting frames never use this.
@MainActor final class StudioPreviewOcclusion {
    /// Matches `MTLDrawIndexedPrimitivesIndirectArguments`.
    static let argumentStride = 20
    static let blockSize = 1024
    private let device: MTLDevice
    private let seedSingle: MTLComputePipelineState, seedMultisample: MTLComputePipelineState, reduce: MTLComputePipelineState
    private let cull: MTLComputePipelineState, count: MTLComputePipelineState, scan: MTLComputePipelineState, scatter: MTLComputePipelineState
    private let caps: MTLComputePipelineState, pack: MTLComputePipelineState
    /// Per source: which beads have an open end (need their caps), the test's
    /// packed copy of each bead, 1 where the
    /// bead was visible in the last moving frame, and that frame's two lists
    /// (capped, uncapped; draws[0] and draws[1] hold their lengths) for pass 1.
    private var state: (source: UUID, capped: MTLBuffer, packed: MTLBuffer, history: MTLBuffer, visible: MTLBuffer,
                        listed: MTLBuffer, next: MTLBuffer, listPlan: Range<Int>, drawn: Bool)?
    private var added: MTLBuffer?, thin: MTLBuffer?, addedList: MTLBuffer?, blockCounts: MTLBuffer?, draws: MTLBuffer?
    /// Per source, 1 where a bead is buried (StudioPreviewBuried), once computed.
    private var buried: (source: UUID, flags: MTLBuffer)?
    private var pyramid: (width: Int, height: Int, texture: MTLTexture, levels: [MTLTexture])?

    struct Uniforms { var first: UInt32, count: UInt32, blocks: UInt32, indexCount: UInt32, thinBelow: Float, buriedFirst: UInt32, buriedEnd: UInt32 }
    /// Four lists in one buffer, each drawn by its own indirect draw (its
    /// baseInstance is the list's start): whole octagons, octagon sides, whole
    /// 4-sided beads and 4-sided sides. Beads with an open end draw whole;
    /// beads joined at both ends draw only their sides (a joined end's cap lies
    /// inside the path). Lines under `thinBelow` pixels wide are 4-sided.
    struct Lists { let list: MTLBuffer, draws: MTLBuffer, offset: Int }

    init?(device: MTLDevice) {
        // Metal Simulator (about an Apple 2 GPU) aborts this workload; real
        // iPads run it. Simulator frames simply draw every bead.
        #if targetEnvironment(simulator)
        return nil
        #else
        let names = ["preview_hiz_seed", "preview_hiz_seed_ms", "preview_hiz_reduce", "preview_list_cull",
                     "preview_list_count", "preview_list_scan", "preview_list_scatter", "preview_list_caps", "preview_list_pack"]
        guard device.supportsFamily(.apple7),
              let library = try? device.makeLibrary(source: StudioViewport.Coordinator.previewStreamShaderSource + "\n" + Self.source, options: nil) else { return nil }
        let states = names.compactMap { library.makeFunction(name: $0) }.compactMap { try? device.makeComputePipelineState(function: $0) }
        // Count and scatter run 1024-thread groups of 32-wide SIMD groups.
        guard states.count == names.count, states[4].maxTotalThreadsPerThreadgroup >= Self.blockSize,
              states[6].maxTotalThreadsPerThreadgroup >= Self.blockSize, states[4].threadExecutionWidth == 32,
              states[6].threadExecutionWidth == 32 else { return nil }
        self.device = device
        seedSingle = states[0]; seedMultisample = states[1]; reduce = states[2]
        cull = states[3]; count = states[4]; scan = states[5]; scatter = states[6]; caps = states[7]; pack = states[8]
        #endif
    }

    func release() { state = nil; added = nil; thin = nil; addedList = nil; blockCounts = nil; draws = nil; pyramid = nil }
    func clearBuried() { buried = nil }
    func setBuried(_ flags: MTLBuffer, source: UUID) { buried = (source, flags) }
    /// After a frame whose test was encoded but did not complete: the swapped
    /// lists were never written, so the next frame's pass 1 draws every bead.
    func invalidateLists() { state?.drawn = false }

    /// Pass 1's list for `source`, or nil before a moving frame has built one
    /// (then pass 1 draws every bead).
    func pass1(source: UUID, beads: Int) -> Lists? {
        guard let state, state.source == source, state.drawn, state.history.length >= beads, let draws else { return nil }
        return Lists(list: state.listed, draws: draws, offset: 0)
    }

    /// Encodes the depth pyramid, the bead test and the lists after pass 1.
    /// Returns pass 2's lists and their indirect draws. Visible lines under
    /// `thinBelow` pixels wide go to the 4-sided lists (0: none). Buried beads
    /// within `buriedRange` (where their neighbouring layers are drawn) are skipped.
    func encodeTest(_ command: MTLCommandBuffer, depth: MTLTexture, segments: MTLBuffer, uniforms: MTLBuffer,
                    plan: Range<Int>, indexCount: Int, source: UUID, thinBelow: Float, buriedRange: Range<Int>) -> Lists? {
        let beads = segments.length / 96, width = depth.width, height = depth.height
        guard width > 0, height > 0, !plan.isEmpty, plan.lowerBound >= 0, plan.upperBound <= beads,
              let levels = levels(width: width, height: height), let pyramid else { return nil }
        if state?.source != source || (state?.history.length ?? 0) < beads {
            guard let capped = device.makeBuffer(length: beads, options: .storageModePrivate),
                  let packed = device.makeBuffer(length: beads * 32, options: .storageModePrivate),
                  let history = device.makeBuffer(length: Self.multipleOf4(beads), options: .storageModeShared),
                  let visible = device.makeBuffer(length: Self.multipleOf4(beads), options: .storageModePrivate),
                  let listed = device.makeBuffer(length: beads * 4, options: .storageModePrivate),
                  let next = device.makeBuffer(length: beads * 4, options: .storageModePrivate),
                  let marking = command.makeComputeCommandEncoder() else { state = nil; return nil }
            memset(history.contents(), 0, history.length)
            // Once per source: caps (the join rule of preview_vertex_body) and the packed beads.
            var total = UInt32(beads)
            marking.setComputePipelineState(caps); marking.setBuffer(segments, offset: 0, index: 0)
            marking.setBytes(&total, length: MemoryLayout<UInt32>.stride, index: 1); marking.setBuffer(capped, offset: 0, index: 2)
            marking.dispatchThreadgroups(MTLSize(width: (beads + 255) / 256, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            marking.setComputePipelineState(pack); marking.setBuffer(packed, offset: 0, index: 2)
            marking.dispatchThreadgroups(MTLSize(width: (beads + 255) / 256, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            marking.endEncoding()
            state = (source, capped, packed, history, visible, listed, next, 0..<0, false)
        }
        let blocks = (plan.count + Self.blockSize - 1) / Self.blockSize
        if (added?.length ?? 0) < beads { added = device.makeBuffer(length: beads, options: .storageModePrivate) }
        if (thin?.length ?? 0) < beads { thin = device.makeBuffer(length: beads, options: .storageModePrivate) }
        if (addedList?.length ?? 0) < beads * 4 { addedList = device.makeBuffer(length: beads * 4, options: .storageModePrivate) }
        if (blockCounts?.length ?? 0) < blocks * 32 { blockCounts = device.makeBuffer(length: max(32, blocks * 32), options: .storageModePrivate) }
        if draws == nil { draws = device.makeBuffer(length: 8 * Self.argumentStride, options: .storageModePrivate) }
        guard let current = state, let added, let thin, thin.length >= beads, let addedList, addedList.length >= beads * 4,
              let blockCounts, let draws else { return nil }
        // Pass 1 drew only its lists' range. A bead outside it was not drawn,
        // whatever an older frame's history says, so it is tested as new.
        // (Blit ranges are 4-byte multiples, rounded into the lists' range:
        // a bead cleared there is only tested, and drawn, once more.)
        if current.drawn, current.listPlan != 0..<beads {
            guard let clear = command.makeBlitCommandEncoder() else { return nil }
            let low = Self.multipleOf4(current.listPlan.lowerBound), high = current.listPlan.upperBound & ~3, length = current.history.length
            if low > 0 { clear.fill(buffer: current.history, range: 0..<min(low, length), value: 0) }
            if high < length { clear.fill(buffer: current.history, range: high..<length, value: 0) }
            clear.endEncoding()
        }
        guard let compute = command.makeComputeCommandEncoder() else { return nil }
        func dispatch2D(_ pipeline: MTLComputePipelineState, _ w: Int, _ h: Int) {
            compute.setComputePipelineState(pipeline)
            compute.dispatchThreadgroups(MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        }
        compute.setTexture(depth, index: 0); compute.setTexture(levels[0], index: 1)
        dispatch2D(depth.sampleCount > 1 ? seedMultisample : seedSingle, width, height)
        for level in 1..<levels.count {
            compute.setTexture(levels[level - 1], index: 0); compute.setTexture(levels[level], index: 1)
            dispatch2D(reduce, levels[level].width, levels[level].height)
        }
        let buriedFlags = buried?.source == source && (buried?.flags.length ?? 0) >= beads ? buried?.flags : nil
        let skip = buriedFlags == nil ? 0..<0 : buriedRange.clamped(to: plan)
        var list = Uniforms(first: UInt32(plan.lowerBound), count: UInt32(plan.count), blocks: UInt32(blocks), indexCount: UInt32(indexCount),
                            thinBelow: thinBelow.isFinite ? max(0, thinBelow) : 0,
                            buriedFirst: UInt32(skip.lowerBound), buriedEnd: UInt32(skip.upperBound))
        var size = SIMD2<Float>(Float(width), Float(height))
        compute.setComputePipelineState(cull)
        compute.setBuffer(current.packed, offset: 0, index: 0); compute.setBuffer(uniforms, offset: 0, index: 1)
        compute.setBytes(&list, length: MemoryLayout<Uniforms>.stride, index: 2)
        compute.setBuffer(current.history, offset: 0, index: 7); compute.setBuffer(current.visible, offset: 0, index: 8)
        compute.setBuffer(added, offset: 0, index: 9); compute.setBytes(&size, length: MemoryLayout<SIMD2<Float>>.stride, index: 10)
        compute.setBuffer(thin, offset: 0, index: 12); compute.setBuffer(buriedFlags ?? thin, offset: 0, index: 13)
        compute.setTexture(pyramid.texture, index: 0)
        compute.dispatchThreadgroups(MTLSize(width: (plan.count + 255) / 256, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        compute.setComputePipelineState(count)
        compute.setBuffer(current.visible, offset: 0, index: 0); compute.setBuffer(added, offset: 0, index: 1)
        compute.setBytes(&list, length: MemoryLayout<Uniforms>.stride, index: 2); compute.setBuffer(blockCounts, offset: 0, index: 3)
        compute.setBuffer(current.capped, offset: 0, index: 11)
        compute.dispatchThreadgroups(MTLSize(width: blocks, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: Self.blockSize, height: 1, depth: 1))
        compute.setComputePipelineState(scan); compute.setBuffer(draws, offset: 0, index: 4)
        compute.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: min(1024, scan.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        compute.setComputePipelineState(scatter)
        compute.setBuffer(current.next, offset: 0, index: 5); compute.setBuffer(addedList, offset: 0, index: 6)
        compute.dispatchThreadgroups(MTLSize(width: blocks, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: Self.blockSize, height: 1, depth: 1))
        compute.endEncoding()
        // This frame's visible flags are next frame's history.
        // (Rounded out to 4-byte multiples; beads copied outside the plan are
        // outside the next lists' range, which the next frame clears.)
        guard let blit = command.makeBlitCommandEncoder() else { return nil }
        let low = plan.lowerBound & ~3, high = min(Self.multipleOf4(plan.upperBound), current.history.length, current.visible.length)
        blit.copy(from: current.visible, sourceOffset: low, to: current.history, destinationOffset: low, size: high - low)
        blit.endEncoding()
        // This frame's full list is next frame's pass 1.
        state = (current.source, current.capped, current.packed, current.history, current.visible, current.next, current.listed, plan, true)
        return Lists(list: addedList, draws: draws, offset: 4 * Self.argumentStride)
    }

    static func multipleOf4(_ value: Int) -> Int { (value + 3) & ~3 }

    /// Farthest-depth pyramid, one view per level (Metal's floor-halved mip sizes).
    private func levels(width: Int, height: Int) -> [MTLTexture]? {
        if let pyramid, pyramid.width == width, pyramid.height == height { return pyramid.levels }
        var count = 1, w = width, h = height
        while w > 1 || h > 1 { w = max(1, w / 2); h = max(1, h / 2); count += 1 }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: width, height: height, mipmapped: true)
        descriptor.mipmapLevelCount = count; descriptor.storageMode = .private; descriptor.usage = [.shaderRead, .shaderWrite]
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        var views: [MTLTexture] = []
        for level in 0..<count {
            guard let view = texture.makeTextureView(pixelFormat: .r32Float, textureType: .type2D,
                                                     levels: level..<(level + 1), slices: 0..<1) else { return nil }
            views.append(view)
        }
        pyramid = (width, height, texture, views)
        return views
    }

    /// Appended to the Preview shader source (PreviewSegment, Uniforms, preview_masked).
    static let source = """
    struct ListUniforms { uint first; uint count; uint blocks; uint indexCount; float thinBelow; uint buriedFirst; uint buriedEnd; };
    struct ListDraw { uint indexCount; uint instanceCount; uint indexStart; int baseVertex; uint baseInstance; };

    kernel void preview_hiz_seed(depth2d<float, access::read> depth [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        out.write(float4(depth.read(gid)), gid);
    }
    // Farthest of a pixel's samples: a bead behind it is behind every sample.
    kernel void preview_hiz_seed_ms(depth2d_ms<float, access::read> depth [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                                    uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        float farthest = 0;
        for (uint s = 0; s < depth.get_num_samples(); s++) farthest = max(farthest, depth.read(gid, s));
        out.write(float4(farthest), gid);
    }
    // Mip sizes halve down, so an odd level's last texel has no parent of its
    // own: 3x3 (clamped) keeps every source texel under some parent.
    kernel void preview_hiz_reduce(texture2d<float, access::read> source [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                                   uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        uint2 limit = uint2(source.get_width() - 1, source.get_height() - 1), base = gid * 2;
        float farthest = 0;
        for (uint y = 0; y < 3; y++)
            for (uint x = 0; x < 3; x++) farthest = max(farthest, source.read(min(base + uint2(x, y), limit)).x);
        out.write(float4(farthest), gid);
    }
    // visible: this frame; added: visible but not drawn in pass 1 (history 0).
    // What the test reads, packed once per source: 32 bytes instead of 96
    // (the test is memory-bound). Sizes round up, so the box never shrinks.
    struct PackedBead { packed_float3 start; packed_float3 end; half width; half height; uint flags; };
    static uint preview_pack_slot(float v) { return v >= 0 && v < 64 ? uint(v) : 255u; }
    kernel void preview_list_pack(const device PreviewSegment* segments [[buffer(0)]], constant uint& total [[buffer(1)]],
                                  device PackedBead* packed [[buffer(2)]], uint i [[thread_position_in_grid]]) {
        if (i >= total) return;
        PreviewSegment s = segments[i];
        PackedBead p;
        p.start = s.start.xyz; p.end = s.end.xyz;
        p.width = half(s.info.x * 1.001 + 1e-4); p.height = half(s.info.w * 1.001 + 1e-4);
        p.flags = (s.info.z >= 0.5 ? 1u : 0u) | (preview_pack_slot(s.materialSlot.x) << 8) | (preview_pack_slot(s.materialSlot.y) << 16);
        packed[i] = p;
    }
    static bool preview_pack_masked(uint v, uint low, uint high) { return v < 64 && ((v < 32 ? low >> v : high >> (v - 32)) & 1u) != 0; }
    kernel void preview_list_cull(const device PackedBead* beads [[buffer(0)]], constant Uniforms& view [[buffer(1)]],
                                  constant ListUniforms& u [[buffer(2)]], const device uchar* history [[buffer(7)]],
                                  device uchar* visibleNow [[buffer(8)]], device uchar* added [[buffer(9)]],
                                  constant float2& size [[buffer(10)]], device uchar* thin [[buffer(12)]],
                                  const device uchar* buried [[buffer(13)]],
                                  texture2d<float, access::read> pyramid [[texture(0)]], uint index [[thread_position_in_grid]]) {
        if (index >= u.count) return;
        uint i = u.first + index;
        // Enclosed by lines beside, above and below it, all drawn: never seen
        // (decided before reading the bead, a 32-byte record).
        if (i >= u.buriedFirst && i < u.buriedEnd && buried[i] != 0) { visibleNow[i] = 0; added[i] = 0; thin[i] = 0; return; }
        PackedBead s = beads[i];
        bool thinBead = false;
        uint slotX = (s.flags >> 8) & 255u, slotY = (s.flags >> 16) & 255u;
        bool visible = (s.flags & 1u) != 0 && !preview_pack_masked(slotY, view.hidden.x, view.hidden.y) &&
                       !preview_pack_masked(slotX, view.hidden.z, view.hidden.w);
        if (visible) {
            // The bead's own box: along the path (plus its end), across by half
            // a width (widened for mitred joins), from the path down by its height.
            float3 start = s.start, end = s.end;
            float3 along = end - start;
            float len = length(along);
            float3 axis = len > 1e-6 ? along / len : float3(1, 0, 0);
            float3 right = float3(axis.y, -axis.x, 0);
            right = dot(right, right) > 0.000001 ? normalize(right) : float3(1, 0, 0);
            float3 up = normalize(cross(right, axis));
            float hw = 0.5 * float(s.width) * 1.16 + 0.02, hh = 0.5 * float(s.height) + 0.02;
            // Width in pixels as preview_vertex_body measures it (viewport.z: projection y scale).
            float4 middle = view.mvp * float4(0.5 * (start + end), 1);
            thinBead = middle.w > 0.00001 && 0.5 * float(s.width) * view.viewport.y * view.viewport.z < u.thinBelow * middle.w;
            float2 lo = float2(INFINITY), hi = float2(-INFINITY);
            float nearest = INFINITY; bool behind = false;
            for (uint c = 0; c < 8; c++) {
                float3 corner = ((c & 1) ? end + axis * hw : start - axis * hw) + ((c & 2) ? hw : -hw) * right
                    + ((c & 4) ? 0.02 : -2.0 * hh) * up;
                float4 clip = view.mvp * float4(corner, 1);
                if (clip.w <= 0.00001) { behind = true; break; }
                float3 ndc = clip.xyz / clip.w;
                float2 pixel = float2((ndc.x * 0.5 + 0.5) * size.x, (0.5 - ndc.y * 0.5) * size.y);
                lo = min(lo, pixel); hi = max(hi, pixel); nearest = min(nearest, ndc.z);
            }
            if (!behind) {
                if (hi.x < 0 || hi.y < 0 || lo.x >= size.x || lo.y >= size.y || nearest > 1) visible = false;
                else if (nearest >= 0) {
                    uint2 a = uint2(clamp(lo, float2(0), size - 1)), b = uint2(clamp(hi, float2(0), size - 1));
                    uint extent = max(b.x - a.x, b.y - a.y) + 1;
                    uint level = min(uint(ceil(log2(max(float(extent) / 6.0, 1.0)))), pyramid.get_num_mip_levels() - 1);
                    // Pixels past a floor-halved level's last texel belong to it.
                    uint2 last = uint2(pyramid.get_width(level), pyramid.get_height(level)) - 1;
                    uint2 ta = min(a >> level, last), tb = min(b >> level, last);
                    if (tb.x - ta.x <= 8 && tb.y - ta.y <= 8) {
                        float farthest = 0;
                        for (uint y = ta.y; y <= tb.y; y++)
                            for (uint x = ta.x; x <= tb.x; x++) farthest = max(farthest, pyramid.read(uint2(x, y), level).x);
                        if (nearest > farthest) visible = false;
                    }
                }
            }
        }
        visibleNow[i] = visible ? 1 : 0;
        added[i] = visible && history[i] == 0 ? 1 : 0;
        thin[i] = visible && thinBead ? 1 : 0;
    }
    // Once per source: 1 where a bead has an open end (needs its caps), by the
    // same join rule as preview_vertex_body. Joined ends' caps lie inside the path.
    static bool preview_list_joined(const device PreviewSegment* segments, uint i, uint j, bool atStart) {
        PreviewSegment s = segments[i], n = segments[j];
        float3 direction = normalize(s.end.xyz - s.start.xyz);
        float3 shared = atStart ? n.end.xyz : n.start.xyz, here = atStart ? s.start.xyz : s.end.xyz;
        float3 along = n.end.xyz - n.start.xyz;
        if (!(n.info.z >= 0.5 && all(abs(shared - here) < 0.0005) && dot(along, along) > 1e-12)) return false;
        float3 tangent = normalize(normalize(along) + direction);
        float turn = dot(tangent, direction);
        float3 side = float3(tangent.y, -tangent.x, 0);
        return turn > 0.866 && dot(side, side) > 0.000001;
    }
    kernel void preview_list_caps(const device PreviewSegment* segments [[buffer(0)]], constant uint& total [[buffer(1)]],
                                  device uchar* capped [[buffer(2)]], uint i [[thread_position_in_grid]]) {
        if (i >= total) return;
        bool startJoined = i > 0 && preview_list_joined(segments, i, i - 1, true);
        bool endJoined = i + 1 < total && preview_list_joined(segments, i, i + 1, false);
        capped[i] = startJoined && endJoined ? 0 : 1;
    }
    // Eight lists, four to a buffer: this frame's visible beads (next frame's
    // pass 1) and the newly visible ones (pass 2). In each, list k = (thin ? 2
    // : 0) + (whole ? 0 : 1). The drawn range's first and last bead keep their
    // caps (their ends are open).
    static void preview_list_flags(const device uchar* visibleNow, const device uchar* added, const device uchar* capped,
                                   const device uchar* thin, constant ListUniforms& u, uint index, uint i,
                                   thread uint4& v, thread uint4& a) {
        v = 0; a = 0;
        if (index >= u.count) return;
        // The range's ends may have been joined in the last frame's range,
        // so pass 1 drew them without caps: pass 2 redraws them whole.
        bool edge = index == 0 || index + 1 == u.count;
        // A joined neighbour of the other shape leaves the larger end open.
        uint t = thin[i];
        bool mixed = (index > 0 && thin[i - 1] != t) || (index + 1 < u.count && thin[i + 1] != t);
        uint k = (t != 0 ? 2 : 0) + (capped[i] != 0 || edge || mixed ? 0 : 1);
        uint4 one = uint4(uint4(k) == uint4(0, 1, 2, 3));
        if (visibleNow[i] != 0) v = one;
        if (edge ? visibleNow[i] != 0 : added[i] != 0) a = one;
    }
    static uint4 preview_simd_sum(uint4 f) { return uint4(simd_sum(f.x), simd_sum(f.y), simd_sum(f.z), simd_sum(f.w)); }
    static uint4 preview_simd_before(uint4 f) {
        return uint4(simd_prefix_exclusive_sum(f.x), simd_prefix_exclusive_sum(f.y), simd_prefix_exclusive_sum(f.z), simd_prefix_exclusive_sum(f.w));
    }
    // Per block of 1024 beads: the size of each list (blockCounts[2b]: visible, [2b + 1]: newly visible).
    kernel void preview_list_count(const device uchar* visibleNow [[buffer(0)]], const device uchar* added [[buffer(1)]],
                                   constant ListUniforms& u [[buffer(2)]], device uint4* blockCounts [[buffer(3)]],
                                   const device uchar* capped [[buffer(11)]], const device uchar* thin [[buffer(12)]],
                                   uint index [[thread_position_in_grid]], uint local [[thread_position_in_threadgroup]],
                                   uint block [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]],
                                   uint simd [[simdgroup_index_in_threadgroup]], uint simds [[simdgroups_per_threadgroup]]) {
        threadgroup uint4 partial[32][2];
        uint4 v, a; preview_list_flags(visibleNow, added, capped, thin, u, index, u.first + index, v, a);
        uint4 sv = preview_simd_sum(v), sa = preview_simd_sum(a);
        if (lane == 0) { partial[simd][0] = sv; partial[simd][1] = sa; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (local == 0) {
            uint4 tv = 0, ta = 0;
            for (uint s = 0; s < simds; s++) { tv += partial[s][0]; ta += partial[s][1]; }
            blockCounts[block * 2] = tv; blockCounts[block * 2 + 1] = ta;
        }
    }
    // Exclusive block offsets (after the lists before it in its buffer) and
    // the eight indirect draws: the whole octagon, its 48 side indices, the
    // whole 4-sided bead (48) and its 24 side indices. One threadgroup; each
    // thread scans a run of blocks (a serial scan is slow on the iPad).
    kernel void preview_list_scan(device uint4* blockCounts [[buffer(3)]], constant ListUniforms& u [[buffer(2)]],
                                  device ListDraw* draws [[buffer(4)]], uint t [[thread_position_in_threadgroup]],
                                  uint threads [[threads_per_threadgroup]], uint lane [[thread_index_in_simdgroup]],
                                  uint simd [[simdgroup_index_in_threadgroup]], uint simds [[simdgroups_per_threadgroup]]) {
        threadgroup uint4 simdTotals[32][2];
        uint per = (u.blocks + threads - 1) / threads, first = min(t * per, u.blocks), last = min(first + per, u.blocks);
        uint4 mine[2] = { uint4(0), uint4(0) };
        for (uint b = first; b < last; b++) { mine[0] += blockCounts[b * 2]; mine[1] += blockCounts[b * 2 + 1]; }
        uint4 before[2] = { preview_simd_before(mine[0]), preview_simd_before(mine[1]) };
        uint4 sums[2] = { preview_simd_sum(mine[0]), preview_simd_sum(mine[1]) };
        if (lane == 0) { simdTotals[simd][0] = sums[0]; simdTotals[simd][1] = sums[1]; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint4 totals[2] = { uint4(0), uint4(0) };
        for (uint s = 0; s < simds; s++) {
            for (uint g = 0; g < 2; g++) { uint4 x = simdTotals[s][g]; if (s < simd) before[g] += x; totals[g] += x; }
        }
        uint indices[4] = { u.indexCount, u.indexCount / 2, u.indexCount / 2, u.indexCount / 4 };
        for (uint g = 0; g < 2; g++) {
            uint4 total = totals[g];
            uint4 start = uint4(0, total.x, total.x + total.y, total.x + total.y + total.z), running = start + before[g];
            for (uint b = first; b < last; b++) { uint4 c = blockCounts[b * 2 + g]; blockCounts[b * 2 + g] = running; running += c; }
            if (t != 0) continue;
            uint counts[4] = { total.x, total.y, total.z, total.w }, starts[4] = { start.x, start.y, start.z, start.w };
            for (uint k = 0; k < 4; k++) {
                draws[g * 4 + k].indexCount = indices[k]; draws[g * 4 + k].instanceCount = counts[k];
                draws[g * 4 + k].indexStart = 0; draws[g * 4 + k].baseVertex = 0; draws[g * 4 + k].baseInstance = starts[k];
            }
        }
    }
    // Each listed bead's index at its list's block offset plus its rank (source order).
    kernel void preview_list_scatter(const device uchar* visibleNow [[buffer(0)]], const device uchar* added [[buffer(1)]],
                                     constant ListUniforms& u [[buffer(2)]], const device uint4* blockOffsets [[buffer(3)]],
                                     device uint* visibleList [[buffer(5)]], device uint* addedList [[buffer(6)]],
                                     const device uchar* capped [[buffer(11)]], const device uchar* thin [[buffer(12)]],
                                     uint index [[thread_position_in_grid]], uint block [[threadgroup_position_in_grid]],
                                     uint lane [[thread_index_in_simdgroup]], uint simd [[simdgroup_index_in_threadgroup]]) {
        threadgroup uint4 partial[32][2];
        uint i = u.first + index;
        uint4 v, a; preview_list_flags(visibleNow, added, capped, thin, u, index, i, v, a);
        uint4 bv = preview_simd_before(v), ba = preview_simd_before(a);
        uint4 sv = preview_simd_sum(v), sa = preview_simd_sum(a);
        if (lane == 0) { partial[simd][0] = sv; partial[simd][1] = sa; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint4 ov = blockOffsets[block * 2], oa = blockOffsets[block * 2 + 1];
        for (uint s = 0; s < simd; s++) { ov += partial[s][0]; oa += partial[s][1]; }
        // At most one list of each set holds the bead.
        uint4 pv = (ov + bv) * v, pa = (oa + ba) * a;
        if (any(v != 0)) visibleList[pv.x + pv.y + pv.z + pv.w] = i;
        if (any(a != 0)) addedList[pa.x + pa.y + pa.z + pa.w] = i;
    }
    """
}
