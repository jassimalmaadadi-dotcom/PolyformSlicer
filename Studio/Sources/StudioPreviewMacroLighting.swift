import Foundation
import Metal
import simd

/// Experimental shader functions only. The caller must separately provide an
/// rgba8Unorm attachment, opaque bead MRT pipeline and correctly ordered pass.
/// Never sample a texture that is also attached for writing in the same pass.
enum StudioPreviewMacroLighting {
    struct Uniforms {
        let inverseMVP: simd_float4x4
        let eye: SIMD4<Float>
        let sizeAndRadius: SIMD4<Float> // physical pixels, radius in pixels, near cutoff mm/pixel
    }
    static func uniforms(mvp: simd_float4x4, eye: SIMD3<Float>, width: Int, height: Int,
                         radius: Float = 3, nearCutoff: Float = 0.12) -> Uniforms? {
        guard width > 0, height > 0, radius.isFinite, (1...5).contains(radius), nearCutoff.isFinite, nearCutoff > 0,
              eye.x.isFinite, eye.y.isFinite, eye.z.isFinite,
              mvp.columns.0.x.isFinite, abs(simd_determinant(mvp)) > 1e-12 else { return nil }
        let inverse = mvp.inverse
        let c = [inverse.columns.0, inverse.columns.1, inverse.columns.2, inverse.columns.3]
        guard c.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && $0.w.isFinite }) else { return nil }
        return Uniforms(inverseMVP: inverse, eye: SIMD4(eye, 1),
                        sizeAndRadius: SIMD4(Float(width), Float(height), radius, nearCutoff))
    }
    struct Pipelines {
        let bead: MTLRenderPipelineState
        let post: MTLRenderPipelineState
        /// `bead` without colour blending, for passes whose colours are all
        /// opaque (identical pixels; the GPU can then skip hidden fragments).
        var opaqueBead: MTLRenderPipelineState? = nil
        /// `opaqueBead` that skips beads the occlusion test hid (moving frames).
        var listedOpaqueBead: MTLRenderPipelineState? = nil
        /// Markers drawn in the bead pass of a moving frame: albedo 0, so the
        /// lighting pass leaves them as if drawn after it.
        var marker: MTLRenderPipelineState? = nil
    }
    /// Compile the optional functions separately so their failure never
    /// prevents the unmodified baseline library from being created.
    static func makePipelines(device: MTLDevice, baselineSource: String, samples: Int) throws -> Pipelines {
        let library = try device.makeLibrary(source: baselineSource + "\n" + shaderSource, options: nil)
        return try makePipelines(device: device, library: library, samples: samples)
    }
    static func makePipelines(device: MTLDevice, library: MTLLibrary, samples: Int) throws -> Pipelines {
        guard (samples == 1 || samples == 4), device.supportsTextureSampleCount(samples),
              let vertex = library.makeFunction(name: "preview_vertex"),
              let beadFragment = library.makeFunction(name: "preview_macro_bead"),
              let postVertex = library.makeFunction(name: "preview_macro_fullscreen"),
              let postFragment = library.makeFunction(name: "preview_macro_post_\(samples)") else {
            throw NSError(domain: "StudioPreviewMacroLighting", code: 1)
        }
        let bead = MTLRenderPipelineDescriptor()
        bead.vertexFunction = vertex; bead.fragmentFunction = beadFragment; bead.rasterSampleCount = samples
        bead.depthAttachmentPixelFormat = .depth32Float_stencil8; bead.stencilAttachmentPixelFormat = .depth32Float_stencil8
        let base = bead.colorAttachments[0]!; base.pixelFormat = .bgra8Unorm; base.isBlendingEnabled = true
        base.sourceRGBBlendFactor = .sourceAlpha; base.destinationRGBBlendFactor = .oneMinusSourceAlpha
        base.sourceAlphaBlendFactor = .one; base.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let mask = bead.colorAttachments[1]!; mask.pixelFormat = .rgba8Unorm; mask.isBlendingEnabled = false
        let post = MTLRenderPipelineDescriptor()
        post.vertexFunction = postVertex; post.fragmentFunction = postFragment; post.rasterSampleCount = samples
        let color = post.colorAttachments[0]!; color.pixelFormat = .bgra8Unorm; color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .sourceAlpha; color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.sourceAlphaBlendFactor = .zero; color.destinationAlphaBlendFactor = .one
        let blendedBead = try device.makeRenderPipelineState(descriptor: bead)
        base.isBlendingEnabled = false
        let opaqueBead = try? device.makeRenderPipelineState(descriptor: bead)
        bead.vertexFunction = library.makeFunction(name: "preview_vertex_listed")
        let listedOpaqueBead = bead.vertexFunction == nil ? nil : try? device.makeRenderPipelineState(descriptor: bead)
        bead.vertexFunction = library.makeFunction(name: "marker_vertex"); bead.fragmentFunction = library.makeFunction(name: "marker_fragment_macro")
        base.isBlendingEnabled = true
        let marker = bead.vertexFunction == nil || bead.fragmentFunction == nil ? nil : try? device.makeRenderPipelineState(descriptor: bead)
        return try Pipelines(bead: blendedBead, post: device.makeRenderPipelineState(descriptor: post), opaqueBead: opaqueBead,
                             listedOpaqueBead: listedOpaqueBead, marker: marker)
    }
    /// Append to the same library as the production Raster/Uniforms declarations.
    static let shaderSource = """
    struct MacroBeadOutput { float4 color [[color(0)]]; float4 albedo [[color(1)]]; };
    fragment MacroBeadOutput preview_macro_bead(Raster in [[stage_in]], constant Uniforms& u [[buffer(1)]]) {
        MacroBeadOutput out;
        if (u.parameters.z > 0.5) { out.color = in.color; out.albedo = float4(0); return out; }
        float3 normal = normalize(in.normal);
        float key = dot(normal, normalize(float3(0.35,-0.45,0.82))) * 0.5 + 0.5;
        float fill = max(dot(normal, normalize(float3(-0.6,0.2,0.5))), 0.0);
        float light = 0.40 + 0.60 * key + 0.06 * fill;
        float3 shaded = min(in.color.rgb * light + in.world.x, float3(1.0));
        if (u.parameters.x < 1.5 && in.color.a >= 0.9999)
            shaded = preview_readable_dark(in.color.rgb, shaded, max(2.0 * key - 1.0, 0.0));
        out.color = float4(shaded, in.color.a);
        // Zero is written, not blended, for a translucent front fragment.
        out.albedo = u.parameters.x < 1.5 && in.color.a >= 0.9999 ? float4(in.color.rgb, 1) : float4(0);
        return out;
    }
    fragment MacroBeadOutput marker_fragment_macro(Raster in [[stage_in]]) {
        if (length(in.world.xy) > 1.0) discard_fragment();
        MacroBeadOutput out; out.color = in.color; out.albedo = float4(0); return out;
    }
    struct MacroUniforms { float4x4 inverseMVP; float4 eye; float4 sizeAndRadius; };
    struct MacroVertex { float4 position [[position]]; };
    vertex MacroVertex preview_macro_fullscreen(uint id [[vertex_id]]) {
        constexpr float2 points[3] = {float2(-1,-1),float2(3,-1),float2(-1,3)};
        MacroVertex out; out.position = float4(points[id],0,1); return out;
    }
    float3 macro_world(uint2 p, float d, constant MacroUniforms &u) {
        float2 ndc = float2((float(p.x)+0.5)*2.0/u.sizeAndRadius.x-1.0,
                            1.0-(float(p.y)+0.5)*2.0/u.sizeAndRadius.y);
        float4 world = u.inverseMVP * float4(ndc,d,1);
        return world.xyz / world.w;
    }
    // TYPE and SAMPLE are specialized below to keep MSAA and single-sample
    // texture bindings explicit and independently verifiable.
    """ + "\n" + singleSource + "\n" + msSource

    private static func specialized(ms: Bool) -> String {
        let textureTypes = ms ? "depth2d_ms<float, access::read> depth [[texture(0)]], texture2d_ms<float, access::read> albedo [[texture(1)]]" : "depth2d<float, access::read> depth [[texture(0)]], texture2d<float, access::read> albedo [[texture(1)]]"
        let samples = ms ? 4 : 1
        let sampleRead = ms ? "depth.read(p, i)" : "depth.read(p)"
        let colorRead = ms ? "albedo.read(p, i)" : "albedo.read(p)"
        return """
        bool macro_read_\(samples)(uint2 p, \(textureTypes.replacingOccurrences(of: " [[texture(0)]]", with: "").replacingOccurrences(of: " [[texture(1)]]", with: "")), thread float &d, thread float4 &c) {
            d = 0; c = \(ms ? "albedo.read(p, 0)" : "albedo.read(p)");
            if (c.a < 0.999) return false;
            for (uint i=0;i<\(samples);++i) {
                float z = \(sampleRead); float4 color = \(colorRead);
                if (!isfinite(z) || z >= 1.0 || any(color != c)) return false;
                d += z;
            }
            d /= float(\(samples)); return true;
        }
        fragment float4 preview_macro_post_\(samples)(MacroVertex in [[stage_in]], \(textureTypes), constant MacroUniforms &u [[buffer(0)]]) {
            uint2 p = uint2(in.position.xy), size = uint2(u.sizeAndRadius.xy); uint r = uint(u.sizeAndRadius.z);
            if (r == 0 || p.x < r || p.y < r || p.x+r >= size.x || p.y+r >= size.y) discard_fragment();
            float z; float4 c;
            if (!macro_read_\(samples)(p,depth,albedo,z,c)) discard_fragment();
            uint2 coords[4] = {p-uint2(r,0),p+uint2(r,0),p-uint2(0,r),p+uint2(0,r)};
            float3 center = macro_world(p,z,u); float3 delta[4]; float dist[4];
            if (!all(isfinite(center))) discard_fragment();
            for (uint j=0;j<4;++j) {
                float v; float4 a;
                if (!macro_read_\(samples)(coords[j],depth,albedo,v,a) || any(a != c)) { dist[j] = INFINITY; continue; }
                float3 q = macro_world(coords[j],v,u); delta[j] = q-center;
                dist[j] = all(isfinite(q)) ? length(delta[j]) : INFINITY;
            }
            uint h = dist[0] <= dist[1] ? 0 : 1, v = dist[2] <= dist[3] ? 2 : 3;
            if (!isfinite(dist[h]) || !isfinite(dist[v])) discard_fragment();
            float pixelMM = min(dist[h],dist[v])/float(r);
            float weight = smoothstep(u.sizeAndRadius.w * 0.5, u.sizeAndRadius.w * 1.5, pixelMM)
                         * (1.0 - smoothstep(2.0, 4.0, max(dist[h],dist[v])));
            if (weight <= 0) discard_fragment();
            float3 dx = h == 0 ? -delta[h] : delta[h]; float3 dy = v == 2 ? -delta[v] : delta[v];
            float3 n = cross(dx,dy); float nlen = length(n); if (!isfinite(nlen) || nlen < 1e-7) discard_fragment();
            n /= nlen; if (dot(n,u.eye.xyz-center) < 0) n = -n;
            float key = max(dot(n,normalize(float3(0.35,-0.45,0.82))),0.0);
            float lighting = 0.50 + 0.50 * key;
            return float4(preview_readable_dark(c.rgb, min(c.rgb * lighting,float3(1)), key),weight);
        }
        """
    }
    private static var singleSource: String { specialized(ms: false) }
    private static var msSource: String { specialized(ms: true) }
}
