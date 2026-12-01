import Foundation
import os
import Metal
import UIKit
import simd
#if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
import QuartzCore
#endif

/// Frozen inputs only. A caller must also freeze any base/shell encoder inputs;
/// it must not read a mutable coordinator from callbacks after an await.
struct StudioPreviewStreamStyle: Equatable {
    let mvp: simd_float4x4, eye: SIMD3<Float>
    let width: Int, height: Int, projectionY: Float, pixelScale: Float
    let palette: [SIMD4<Float>], mode: StudioPreviewColorMode, range: SIMD2<Float>, hidden: SIMD4<UInt32>
    let top: Int, lowest: Int?, fraction: Double?, travel: Bool, markers: Set<Int>
    var clear = SIMD4<Double>(0, 0, 0, 1)
    var macroLighting = false
    var macroNearCutoff: Float = 0.12
    /// The camera is moving (StudioPreviewMotion). Over-budget sources use a
    /// bounded native-record overview; the settled frame restores every bead.
    var moving = false
    /// Render size over the displayed size (0.5 while moving). Bead shading
    /// and the macro pass use the displayed size, so a moving frame is lit
    /// like the resting one, only softer.
    var shadingScale: Float = 1
    /// The same paths, colours, layers and markers, whatever the camera,
    /// size or motion quality.
    func sameContent(as other: Self) -> Bool {
        palette == other.palette && mode == other.mode && range == other.range && hidden == other.hidden &&
            top == other.top && lowest == other.lowest && fraction == other.fraction && travel == other.travel &&
            markers == other.markers && clear == other.clear && macroLighting == other.macroLighting
    }
    /// Everything that shapes the opaque beads and plate except how far they
    /// reach: a moving frame that only adds paths can build on this one.
    func sameAccumulation(as other: Self) -> Bool {
        mvp.columns.0 == other.mvp.columns.0 && mvp.columns.1 == other.mvp.columns.1 &&
            mvp.columns.2 == other.mvp.columns.2 && mvp.columns.3 == other.mvp.columns.3 && eye == other.eye &&
            width == other.width && height == other.height && projectionY == other.projectionY && pixelScale == other.pixelScale &&
            palette == other.palette && mode == other.mode && range == other.range && hidden == other.hidden &&
            lowest == other.lowest && clear == other.clear && macroLighting == other.macroLighting &&
            moving == other.moving && shadingScale == other.shadingScale
    }
    static func == (a: Self, b: Self) -> Bool {
        a.mvp.columns.0 == b.mvp.columns.0 && a.mvp.columns.1 == b.mvp.columns.1 &&
        a.mvp.columns.2 == b.mvp.columns.2 && a.mvp.columns.3 == b.mvp.columns.3 && a.eye == b.eye &&
        a.width == b.width && a.height == b.height && a.projectionY == b.projectionY && a.pixelScale == b.pixelScale &&
        a.palette == b.palette && a.mode == b.mode && a.range == b.range && a.hidden == b.hidden &&
        a.macroLighting == b.macroLighting && a.macroNearCutoff == b.macroNearCutoff && a.top == b.top && a.lowest == b.lowest && a.fraction == b.fraction && a.travel == b.travel && a.markers == b.markers && a.clear == b.clear && a.moving == b.moving && a.shadingScale == b.shadingScale
    }
}

/// Frozen, ordered shell/tool-marker draws. Each production batch is capped
/// independently of bead batches; no transparent primitive may change order.
struct StudioPreviewStreamOverlayBatch {
    static let maximumVertices = 300_000 // 100k triangles per shell command.
    struct Span: Equatable { let draw: Int, vertices: Range<Int> }
    let vertexCount: Int
    let encode: (MTLRenderCommandEncoder) -> Void

    /// Counts come from validated triangle mesh buffers, never arbitrary rows.
    /// Partitioning does not copy geometry or visit individual vertices.
    static func partition(vertexCounts: [Int], limit: Int = maximumVertices) -> [[Span]] {
        precondition(limit > 0 && limit <= maximumVertices && limit % 3 == 0)
        precondition(vertexCounts.allSatisfy { $0 >= 0 && $0 % 3 == 0 })
        var result: [[Span]] = [], batch: [Span] = []
        var used = 0
        for (draw, count) in vertexCounts.enumerated() {
            var first = 0
            while first < count {
                let take = min(count - first, limit - used)
                batch.append(Span(draw: draw, vertices: first..<(first + take)))
                first += take; used += take
                if used == limit { result.append(batch); batch = []; used = 0 }
            }
        }
        if !batch.isEmpty { result.append(batch) }
        return result
    }
}

/// A source's verified chunk files on the GPU in draw order (see
/// `StudioPreviewStreamRenderer.makeResidentCopy`). Immutable once made.
struct StudioPreviewResidentCopy: @unchecked Sendable {
    let source: UUID
    let segments: MTLBuffer?, markers: MTLBuffer?
    /// Each marker chunk's verified files, for the top layer's cut.
    let markerFiles: [(gpu: Data, mapping: Data)]
    let bytes: Int
    let uploads: Int, largestRead: Int
    func belongs(to device: MTLDevice) -> Bool {
        [segments, markers].compactMap { $0 }.allSatisfy { $0.device === device }
    }
}

/// Exact resting backend with a bounded moving overview for over-budget
/// complete previews. Ordinary resident previews keep their existing path. One slot is reused only after completion, even
/// when a generation is superseded while GPU work is in flight.
/// Commands of one frame committed back to back: the frame awaits them once.
/// Each completion is recorded before commit, so none can be missed.
final class StudioPreviewFrameCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var outstanding = 0, failure: String?
    private var waiter: CheckedContinuation<Void, Error>?
    func add(_ command: MTLCommandBuffer) {
        lock.lock(); outstanding += 1; lock.unlock()
        command.addCompletedHandler { [self] buffer in
            lock.lock()
            if buffer.status != .completed, failure == nil { failure = String(describing: buffer.error) }
            outstanding -= 1
            let resume = outstanding == 0 ? waiter : nil
            if resume != nil { waiter = nil }
            let failed = failure
            lock.unlock()
            if let resume { if let failed { resume.resume(throwing: StudioPreviewStreamRenderer.Failure.gpu(failed)) } else { resume.resume() } }
        }
    }
    /// Returns when every added command has completed; throws if any failed.
    func wait() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            guard outstanding > 0 else {
                let failed = failure; lock.unlock()
                if let failed { continuation.resume(throwing: StudioPreviewStreamRenderer.Failure.gpu(failed)) } else { continuation.resume() }
                return
            }
            waiter = continuation; lock.unlock()
        }
    }
}

@MainActor final class StudioPreviewStreamRenderer {
    struct Owner: Equatable { let project: UUID, preview: UUID, revision: UInt64 }
    struct Statistics {
        var slotCapacity = 0, slotWrites = 0, largestRead = 0
        var commands = 0, pending = 0, maximumPending = 0
        var beadInstances = 0, travelInstances = 0, markerInstances = 0, beadTriangles = 0
        var segmentChunks = 0, markerChunks = 0, accumulationBytes = 0
        /// Beads copied from the last moving frame instead of drawn again.
        var accumulatedInstances = 0
        /// The bead pass ran as two occlusion-tested passes (moving frames).
        var occlusionCulled = false
        var overlayCommands = 0, overlayVertices = 0, maximumOverlayVertices = 0
        var macroEnabled = false, macroFallback = false, macroAlbedoBytes = 0
        var generationSeconds: Double = 0
        /// Chunk files read into the resident copy during this frame, whether
        /// the frame drew from it, and the resident total afterwards.
        var residentUploads = 0, residentFrame = false, residentBytes = 0
        var movingOverviewFrame = false, reducedDetail = false
        var overviewUploads = 0, overviewBytes = 0
        /// Where a frame's time went: planning, render targets, the resident
        /// copy, and waiting on GPU completion (summed over its commands).
        var planSeconds: Double = 0, targetSeconds: Double = 0, residentSeconds: Double = 0, awaitSeconds: Double = 0
    }
    struct Frame {
        let owner: Owner, source: UUID, generation: UInt64, style: StudioPreviewStreamStyle
        let texture: MTLTexture
        let statistics: Statistics
    }
    enum Failure: LocalizedError {
        case allocation, invalidStyle, gpu(String)
        var errorDescription: String? {
            switch self {
            case .allocation: return "The complete preview could not allocate graphics memory."
            case .invalidStyle: return "The preview inputs do not match this result."
            case .gpu: return "The graphics processor could not complete this preview frame."
            }
        }
    }
    private struct MacroFailure: Error {}
    private struct Key: Equatable { let owner: Owner, source: UUID, style: StudioPreviewStreamStyle, scene: StudioPreviewStreamSceneKey }
    private struct Request {
        let key: Key, source: StudioPreviewStreamSource, generation: UInt64
        let base: ((MTLRenderCommandEncoder) -> Void)?, overlays: ((MTLRenderCommandEncoder) -> Void)?
        let overlayBatches: [StudioPreviewStreamOverlayBatch]?
        let publish: (Frame) -> Void, fail: (Error) -> Void
    }
    private struct Targets { let color: MTLTexture, depth: MTLTexture, resolved: MTLTexture }
    private let device: MTLDevice, queue: MTLCommandQueue
    private let preview: MTLRenderPipelineState, marker: MTLRenderPipelineState
    private let lighting: StudioPreviewMacroLighting.Pipelines?
    private let thinIndices: MTLBuffer
    private let writeDepth: MTLDepthStencilState, readDepth: MTLDepthStencilState, noDepth: MTLDepthStencilState
    private let beadVertices: MTLBuffer, beadIndices: MTLBuffer, slot: MTLBuffer
    /// The bead pipelines without colour blending, for moving frames whose
    /// colours are all opaque: blending disables the GPU's hidden-surface
    /// removal, so a dense model shaded every hidden layer. (At full opacity the
    /// result differs from blending only by blend-unit rounding, at most a few
    /// 8-bit steps in about 1% of pixels, so resting frames keep blending.)
    private let opaquePreview: MTLRenderPipelineState?
    private let listedOpaquePreview: MTLRenderPipelineState?
    /// Moving frames skip beads hidden behind nearer ones (identical image).
    /// Build 93's masked version drew every instance twice and lost; this one
    /// draws compacted lists (Mac M4 bench, Pumpkin: 82 -> 24 ms per frame).
    private let occlusion: StudioPreviewOcclusion?
    var occlusionCulling = true
    private let movingVertices: MTLBuffer, movingIndices: MTLBuffer, movingIndexCount: Int
    private let beadIndexCount: Int, samples: Int
    private var pending: Request?, currentCancellation: StudioPreviewStreamCancellation?, worker: Task<Void, Never>?
    private var generation: UInt64 = 0, lastKey: Key?
    /// The current source's chunk files, verified once and kept on the GPU in
    /// draw order. Frames then draw the slot path's exact groups (100,000
    /// segments, 50,000 markers, each its own draw) straight from this copy,
    /// one render pass per kind. Reading, hashing and copying every visible chunk into
    /// the slot again for each camera or layer change redrew a large preview
    /// at about one frame a second. Over-budget sources use the slot at rest
    /// and a bounded, explicitly labelled overview while moving.
    private typealias Resident = StudioPreviewResidentCopy
    /// The source whose buried beads are being or have been classified, and its job.
    private var buriedSource: UUID?, buriedJob: StudioPreviewBuried.Work?
    private var buriedWorks: [UUID: StudioPreviewBuried.Work] = [:]
    #if targetEnvironment(simulator)
    var buriedBeforeRunForTesting: (@Sendable () -> Void)?
    #endif
    /// Classifies a source's buried beads once, in the background, from the
    /// resident copy (shared memory); moving frames skip them when it is done.
    private func classifyBuried(_ source: StudioPreviewStreamSource, resident: Resident) {
        guard occlusion != nil, buriedEnabled, buriedSource != source.identity else { return }
        _ = enqueueBuriedCPU(source, resident: resident)
    }
    /// Shared CPU producer ownership, independent of the optional GPU occlusion backend.
    @discardableResult private func enqueueBuriedCPU(_ source: StudioPreviewStreamSource, resident: Resident) -> Bool {
        guard let segments = resident.segments,
              let flags = device.makeBuffer(length: max(1, segments.length / 96), options: .storageModeShared) else { return false }
        buriedJob?.cancel(); buriedSource = source.identity
        let layers = source.index.layers.map { $0.segments.first..<($0.segments.first + $0.segments.count) }
        let job = StudioPreviewBuried.Work(StudioPreviewBuried.Job(segments: segments, flags: flags)), identity = source.identity
        buriedJob = job; buriedWorks[job.id] = job
        #if targetEnvironment(simulator)
        let beforeRun = buriedBeforeRunForTesting
        #endif
        // Seconds of CPU at most: a utility queue, not the concurrency pool.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            #if targetEnvironment(simulator)
            beforeRun?()
            #endif
            let finished = job.run(layers: layers)
            Task { @MainActor [weak self] in
                if finished { self?.buriedFinished(job, source: identity) }
                // Job.run has returned; drop its last segment owner before acknowledgement.
                job.complete(); self?.buriedWorks[job.id] = nil
            }
        }
        return true
    }
    #if targetEnvironment(simulator)
    /// Exercises the real CPU producer/fence with resident Metal buffers without
    /// enabling the intentionally unsupported simulator GPU occlusion pipelines.
    func enqueueBuriedCPUForTesting(_ source: StudioPreviewStreamSource) -> Bool {
        guard !renderingSuspended, let resident, resident.source == source.identity,
              source.index.layers.count >= 3 else { return false }
        return enqueueBuriedCPU(source, resident: resident)
    }
    #endif
    private func buriedFinished(_ job: StudioPreviewBuried.Work, source: UUID) {
        guard !renderingSuspended, buriedJob === job, buriedSource == source, let flags = job.flags else { return }
        buriedJob = nil; occlusion?.setBuried(flags, source: source)
    }
    /// A camera inside the printed volume could see buried beads.
    nonisolated static func eyeInside(_ bounds: StudioPreviewChunkIndex.Bounds?, _ eye: SIMD3<Float>) -> Bool {
        guard let bounds, bounds.minimum.count == 3, bounds.maximum.count == 3 else { return true }
        return (0..<3).allSatisfy { eye[$0] >= bounds.minimum[$0] - 1 && eye[$0] <= bounds.maximum[$0] + 1 }
    }
    /// Beads whose layers below and above are both drawn in full: only these
    /// may be skipped as buried.
    nonisolated static func buriedRange(_ index: StudioPreviewChunkIndex, plan: StudioPreviewStreamSource.Plan) -> Range<Int> {
        let layers = index.layers
        guard layers.indices.contains(plan.top), layers.indices.contains(plan.lowest) else { return 0..<0 }
        let top = layers[plan.top].segments
        let highest = plan.top - (plan.segments.upperBound >= top.first + top.count ? 1 : 2), lowest = plan.lowest + 1
        guard lowest <= highest, layers.indices.contains(highest) else { return 0..<0 }
        let last = layers[highest].segments
        return layers[lowest].segments.first..<(last.first + last.count)
    }
    private struct MovingCopy {
        let source: UUID, overview: StudioPreviewMovingOverview
        let segments: MTLBuffer?, markers: MTLBuffer?
    }
    private var movingCopy: MovingCopy?
    private weak var reusableSource: StudioPreviewStreamSource?
    private var sourceRetirements: [UUID: Task<Void, Never>] = [:]
    private var retiringSources: [UUID: StudioPreviewStreamSource] = [:]
    private func retireReusableSource(cancelWork: Bool) {
        movingCopy = nil
        guard let source = reusableSource else { return }
        reusableSource = nil
        let id = UUID()
        retiringSources[id] = source
        sourceRetirements[id] = Task { @MainActor [weak self] in
            await source.discardReusableData(cancelWork: cancelWork)
            self?.sourceRetirements[id] = nil; self?.retiringSources[id] = nil
        }
    }
    private func awaitSourceRetirement() async {
        while !sourceRetirements.isEmpty { for task in Array(sourceRetirements.values) { await task.value } }
    }
    private func movingCopy(of source: StudioPreviewStreamSource, cancelled: StudioPreviewStreamCancellation) async throws -> MovingCopy? {
        if let movingCopy, movingCopy.source == source.identity { return movingCopy }
        let overview = try await source.movingOverview(cancelled: cancelled)
        try cancelled.check()
        func buffer(_ bytes: Data) -> MTLBuffer? {
            guard !bytes.isEmpty else { return nil }
            return bytes.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: bytes.count, options: .storageModeShared) }
        }
        let segments = buffer(overview.segments.bytes), markers = buffer(overview.markers.bytes)
        guard overview.segments.bytes.isEmpty || segments != nil, overview.markers.bytes.isEmpty || markers != nil else { return nil }
        let made = MovingCopy(source: source.identity, overview: overview, segments: segments, markers: markers)
        movingCopy = made; statistics.overviewUploads += (segments == nil ? 0 : 1) + (markers == nil ? 0 : 1)
        return made
    }
    private var resident: Resident?
    private var renderingSuspended = false
    private var retirementTask: Task<Void, Never>?
    /// Cancellation stops publication; waiting also retires every GPU read.
    func suspendAndRelease() async {
        renderingSuspended = true
        cancel(clearFrame: true)
        retireReusableSource(cancelWork: true)
        if let retirementTask { await retirementTask.value; return }
        let task = Task { @MainActor [self] in
            for source in Array(retiringSources.values) { await source.discardReusableData(cancelWork: true) }
            if let worker { await worker.value }
            if let outstandingFrame {
                self.outstandingFrame = nil
                try? await outstandingFrame.wait()
            }
            frameCompletion = nil
            // Include older workers whose current-job pointer was cleared by a memory warning.
            for job in buriedWorks.values { job.cancel() }
            while !buriedWorks.isEmpty {
                let jobs = Array(buriedWorks.values)
                for job in jobs { await job.wait() }
            }
            releaseResident()
            await awaitSourceRetirement()
        }
        retirementTask = task
        await task.value
        retirementTask = nil
    }
    func resumeAfterRetirement() {
        guard retirementTask == nil else { return }
        renderingSuspended = false
    }
    #if targetEnvironment(simulator)
    /// Real weak-resource witnesses for lifecycle tests; absent from device builds.
    var retirementResourceWitnesses: [AnyObject] {
        var result: [AnyObject] = []
        if let buffer = resident?.segments { result.append(buffer) }
        if let buffer = resident?.markers { result.append(buffer) }
        if let buffer = movingCopy?.segments { result.append(buffer) }
        if let buffer = movingCopy?.markers { result.append(buffer) }
        for target in reusableTargets {
            if let color = target.color { result.append(color) }
            result.append(target.depth)
        }
        result += reusableAlbedos.map { $0 as AnyObject }
        if let accumulation {
            result += [accumulation.color, accumulation.depth]
            if let albedo = accumulation.albedo { result.append(albedo) }
        }
        return result
    }
    #endif
    /// The bead instances and hidden-type masks of the last resident frame,
    /// so a pinch can zoom toward the toolpath under the fingers.
    private var lastDrawn: (source: UUID, segments: Range<Int>, hidden: SIMD4<UInt32>)?
    /// The last moving frame's opaque beads and plate (colour, depth, albedo),
    /// before lighting, travel, markers and overlays. Play and an upward layer
    /// drag copy it and draw only the added paths; resting frames redraw all
    /// and release it.
    private struct Accumulation {
        let owner: Owner, source: UUID, scene: StudioPreviewStreamSceneKey, style: StudioPreviewStreamStyle
        let segments: Range<Int>
        let color: MTLTexture, depth: MTLTexture, albedo: MTLTexture?
    }
    private var accumulation: Accumulation?
    /// The last moving frame's style. A frame keeps its beads only when the
    /// camera and look stayed (a layer drag or Play); orbit frames never pay
    /// for the copy (build 94: orbit 22-27 fps with it).
    private var lastMovingStyle: StudioPreviewStreamStyle?
    /// The budget preview preparation uses for its preloaded copy. A print
    /// that fits is drawn from one exact copy, moving or still, so nothing
    /// changes on screen while it moves; a larger one falls back to the thinned
    /// moving overview. iPads with more memory get room for larger prints
    /// (96 bytes a line: 640 MB holds about 6.9 million lines). The copy is
    /// released before every slice and on a memory warning.
    nonisolated static let defaultResidentBudget = exactCopyBudget(physicalMemory: ProcessInfo.processInfo.physicalMemory)
    nonisolated static func exactCopyBudget(physicalMemory: UInt64) -> Int {
        let gigabyte: UInt64 = 1 << 30
        if physicalMemory >= 14 * gigabyte { return 1536 * 1024 * 1024 }
        if physicalMemory >= 10 * gigabyte { return 1024 * 1024 * 1024 }
        return 640 * 1024 * 1024
    }
    /// Moving (culled) frames draw lines under this many pixels wide as 4-sided
    /// beads (0: every bead keeps its octagon). Diagnostics launches with
    /// STUDIO_PREVIEW_FULL_BEADS=1 start at 0.
    var thinBeadPixels: Float = StudioPreviewStreamRenderer.defaultThinBeadPixels
    /// Moving frames skip buried beads (StudioPreviewBuried). Diagnostics
    /// launches with STUDIO_PREVIEW_NO_BURIED=1 keep them.
    var buriedEnabled = StudioPreviewStreamRenderer.defaultBuriedEnabled
    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    static let defaultBuriedEnabled = ProcessInfo.processInfo.environment["STUDIO_PREVIEW_NO_BURIED"] != "1"
    #else
    static let defaultBuriedEnabled = true
    #endif
    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    static let defaultThinBeadPixels: Float = ProcessInfo.processInfo.environment["STUDIO_PREVIEW_FULL_BEADS"] == "1" ? 0 : 4
    #else
    static let defaultThinBeadPixels: Float = 4
    #endif
    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    /// Launch with STUDIO_PREVIEW_SPLIT_TIMING=1 to time pass 1, the test and pass 2 separately.
    static let splitTiming = ProcessInfo.processInfo.environment["STUDIO_PREVIEW_SPLIT_TIMING"] == "1"
    #else
    static let splitTiming = false
    #endif
    nonisolated(unsafe) private var memoryWarning: NSObjectProtocol?
    /// Bytes a resident copy may use. Tests set 0 to exercise the slot path.
    var residentBudget = StudioPreviewStreamRenderer.defaultResidentBudget
    /// Unpublished multisample and depth targets are reused between frames;
    /// the resolved image each frame publishes is always new. Two sizes are
    /// kept, most recent first: camera and layer moves render at half size
    /// and the resting frame at full size, and each gesture reallocated both.
    private var reusableTargets: [(width: Int, height: Int, depthReadable: Bool, color: MTLTexture?, depth: MTLTexture)] = []
    private var reusableAlbedos: [MTLTexture] = []
    private static let reusableSizes = 2
    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    // Test-only injected failure after a fenced macro command.
    var macroFailureForTesting: (() throws -> Void)?
    #endif
    private(set) var completedFrame: Frame?
    private(set) var statistics = Statistics()
    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    private let renderDiagnostics = StudioPreviewRenderDiagnostics()
    var diagnosticSink: StudioPreviewRenderDiagnostics?
    var diagnosticSourceGeneration: UInt64?
    private var diagnosticSource: UUID?, diagnosticGeneration: UInt64 = 0, diagnosticLayer = 0
    private var encodeStarted: Double = 0, copySeconds: Double = 0
    #endif
    /// The current frame's commands that read only resident or per-frame data.
    /// They are committed back to back and awaited once (each await resumes on
    /// the main actor). Slot commands still await one by one: the slot is reused.
    private var frameCompletion: StudioPreviewFrameCompletion?
    /// Off: resident frames await every command like the slot path (tests of
    /// that one-command-at-a-time contract turn it off).
    var batchesResidentFrames = true
    /// A frame that ended early may leave deferred commands running: the next
    /// frame waits for them before it reuses any target.
    private var outstandingFrame: StudioPreviewFrameCompletion?

    init(device: MTLDevice, queue: MTLCommandQueue? = nil, samples: Int,
         pipelines: (preview: MTLRenderPipelineState, marker: MTLRenderPipelineState)? = nil,
         lighting: StudioPreviewMacroLighting.Pipelines? = nil, opaquePreview: MTLRenderPipelineState? = nil,
         listedOpaquePreview: MTLRenderPipelineState? = nil) throws {
        guard samples == 1 || samples == 4, device.supportsTextureSampleCount(samples),
              MemoryLayout<StudioPreparedPreviewDraw.Segment>.stride == 96,
              MemoryLayout<StudioPreparedPreviewDraw.Marker>.stride == 32 else { throw Failure.invalidStyle }
        self.device = device; self.queue = try Self.required(queue ?? device.makeCommandQueue()); self.samples = samples
        if let pipelines {
            preview = pipelines.preview; marker = pipelines.marker; self.lighting = lighting; self.opaquePreview = opaquePreview
            self.listedOpaquePreview = listedOpaquePreview
        }
        else {
            // The viewport adapter should supply its existing pipelines, so
            // switching to a large result does not compile shaders on main.
            let source = StudioViewport.Coordinator.previewStreamShaderSource
            let library = try device.makeLibrary(source: source, options: nil)
            func pipeline(_ vertex: String, _ fragment: String, blending: Bool = true) throws -> MTLRenderPipelineState {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = try Self.required(library.makeFunction(name: vertex))
                descriptor.fragmentFunction = try Self.required(library.makeFunction(name: fragment))
                descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                descriptor.depthAttachmentPixelFormat = .depth32Float_stencil8
                descriptor.stencilAttachmentPixelFormat = .depth32Float_stencil8; descriptor.rasterSampleCount = samples
                let color = descriptor.colorAttachments[0]!
                color.isBlendingEnabled = blending; color.sourceRGBBlendFactor = .sourceAlpha; color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                color.sourceAlphaBlendFactor = .one; color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                return try device.makeRenderPipelineState(descriptor: descriptor)
            }
            preview = try pipeline("preview_vertex", "preview_fragment"); marker = try pipeline("marker_vertex", "marker_fragment")
            self.opaquePreview = try? pipeline("preview_vertex", "preview_fragment", blending: false)
            self.listedOpaquePreview = try? pipeline("preview_vertex_listed", "preview_fragment", blending: false)
            self.lighting = lighting ?? (try? StudioPreviewMacroLighting.makePipelines(device: device, baselineSource: source, samples: samples))
        }
        let depth = MTLDepthStencilDescriptor(); depth.depthCompareFunction = .lessEqual; depth.isDepthWriteEnabled = true
        writeDepth = try Self.required(device.makeDepthStencilState(descriptor: depth)); depth.isDepthWriteEnabled = false
        readDepth = try Self.required(device.makeDepthStencilState(descriptor: depth))
        noDepth = try Self.required(device.makeDepthStencilState(descriptor: MTLDepthStencilDescriptor()))
        let geometry = StudioPreviewBeadGeometry.octagonal
        beadVertices = try Self.arrayBuffer(geometry.vertices, device: device); beadIndices = try Self.arrayBuffer(geometry.indices, device: device)
        beadIndexCount = geometry.indices.count
        thinIndices = try Self.arrayBuffer(StudioPreviewBeadGeometry.thinIndices, device: device)
        let moving = StudioPreviewBeadGeometry.moving
        movingVertices = try Self.arrayBuffer(moving.vertices, device: device); movingIndices = try Self.arrayBuffer(moving.indices, device: device)
        movingIndexCount = moving.indices.count
        slot = try Self.required(device.makeBuffer(length: 100_000 * 96, options: .storageModeShared))
        occlusion = StudioPreviewOcclusion(device: device)
        memoryWarning = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseResident() }
        }
    }
    deinit { if let memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) } }

    /// Drops the resident copy and reusable targets; frames rebuild them on demand.
    func releaseResident() {
        retireReusableSource(cancelWork: false)
        resident = nil; reusableTargets = []; reusableAlbedos = []; accumulation = nil; lastDrawn = nil; lastMovingStyle = nil; occlusion?.release()
        buriedJob?.cancel(); buriedJob = nil; buriedSource = nil; occlusion?.clearBuried()
    }

    /// The source's resident copy, made on first use when it fits the budget.
    /// Every chunk file passes the source's hash check as it is copied.
    private func residentCopy(of source: StudioPreviewStreamSource, cancelled: StudioPreviewStreamCancellation) async throws -> Resident? {
        if reusableSource?.identity != source.identity {
            retireReusableSource(cancelWork: true)
            await awaitSourceRetirement()
            reusableSource = source
        }
        if let resident, resident.source == source.identity { return resident }
        resident = nil
        // Preparation usually built it while "Loading preview…" was shown, so
        // the first frame needs no reading (no blank canvas after slicing).
        if let preloaded = await source.takePreloadedResident(), preloaded.source == source.identity,
           preloaded.bytes <= residentBudget, preloaded.belongs(to: device) {
            resident = preloaded
            return preloaded
        }
        guard let copy = try await Self.makeResidentCopy(of: source, device: device, budget: residentBudget, cancelled: cancelled) else { return nil }
        statistics.residentUploads += copy.uploads; statistics.largestRead = max(statistics.largestRead, copy.largestRead)
        resident = copy
        return copy
    }

    /// Distance along the ray to the nearest visible bead the last frame drew,
    /// or nil when that frame was not drawn from the resident copy (the caller
    /// then falls back to the printed bounds).
    func surfaceDistance(origin: SIMD3<Float>, direction: SIMD3<Float>) -> Float? {
        guard let resident, let drawn = lastDrawn, drawn.source == resident.source, let buffer = resident.segments,
              !drawn.segments.isEmpty, drawn.segments.lowerBound >= 0, drawn.segments.upperBound * 96 <= buffer.length,
              simd_length_squared(direction) > 0 else { return nil }
        return Self.nearestResidentBead(resident, segments: drawn.segments, hidden: drawn.hidden,
                                        origin: origin, direction: simd_normalize(direction))
    }

    /// The resident copy is immutable once uploaded. Its ownership keeps the
    /// shared Metal buffer alive during every synchronous CPU read.
    private nonisolated static func nearestResidentBead(_ resident: Resident, segments: Range<Int>, hidden: SIMD4<UInt32>,
                                                         origin: SIMD3<Float>, direction: SIMD3<Float>) -> Float? {
        let stripes = max(1, min(ProcessInfo.processInfo.activeProcessorCount, segments.count / 50_000 + 1))
        let per = (segments.count + stripes - 1) / stripes
        let best = OSAllocatedUnfairLock(initialState: Float.infinity)
        DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
            let lower = segments.lowerBound + stripe * per, upper = min(segments.upperBound, lower + per)
            guard lower < upper, let buffer = resident.segments else { return }
            let distance = beadDistance(UnsafeRawPointer(buffer.contents()), segments: lower..<upper,
                                        hidden: hidden, origin: origin, direction: direction)
            best.withLock { $0 = min($0, distance) }
        }
        let distance = best.withLock { $0 }
        return distance.isFinite && distance > 0 ? distance : nil
    }

    /// CPU representation seam for the same capsule calculation used by each
    /// resident worker. The borrowed pointer stays with its caller.
    nonisolated static func nearestBead(_ base: UnsafeRawPointer, segments: Range<Int>, hidden: SIMD4<UInt32>,
                                        origin: SIMD3<Float>, direction: SIMD3<Float>) -> Float? {
        let distance = beadDistance(base, segments: segments, hidden: hidden, origin: origin, direction: direction)
        return distance.isFinite && distance > 0 ? distance : nil
    }

    private nonisolated static func beadDistance(_ base: UnsafeRawPointer, segments: Range<Int>, hidden: SIMD4<UInt32>,
                                                  origin: SIMD3<Float>, direction: SIMD3<Float>) -> Float {
        func masked(_ value: Float, _ low: UInt32, _ high: UInt32) -> Bool {
            guard value >= 0, value < 64 else { return false }
            let bit = UInt32(value)
            return ((bit < 32 ? low >> bit : high >> (bit - 32)) & 1) != 0
        }
        var nearest = Float.infinity
        var index = segments.lowerBound
        while index < segments.upperBound {
            let record = base.advanced(by: index * 96); index += 1
            let info = record.load(fromByteOffset: 64, as: SIMD4<Float>.self)
            guard info.z >= 0.5 else { continue }
            let slot = record.load(fromByteOffset: 32, as: SIMD4<Float>.self)
            if masked(slot.y, hidden.x, hidden.y) || masked(slot.x, hidden.z, hidden.w) { continue }
            let start = record.load(fromByteOffset: 0, as: SIMD4<Float>.self)
            let end = record.load(fromByteOffset: 16, as: SIMD4<Float>.self)
            let a = SIMD3(start.x, start.y, start.z), b = SIMD3(end.x, end.y, end.z)
            let radius = 0.25 * (info.x + info.w)
            let ab = b - a, half = 0.5 * simd_length(ab) + radius
            // Bounding-sphere reject first.
            let toCentre = 0.5 * (a + b) - origin, along = simd_dot(toCentre, direction)
            guard along + half > 0, along - half < nearest,
                  simd_length_squared(toCentre) - along * along <= half * half else { continue }
            // Closest approach of the ray and the segment.
            let w = origin - a, k = simd_dot(direction, ab), length2 = simd_length_squared(ab)
            let denominator = length2 - k * k
            var s = denominator > 1e-9 ? (simd_dot(ab, w) - k * simd_dot(direction, w)) / denominator : 0
            s = min(max(s, 0), 1)
            let t = s * k - simd_dot(direction, w)
            guard t > 0 else { continue }
            let gap = simd_length_squared(w + t * direction - s * ab)
            guard gap <= radius * radius else { continue }
            nearest = min(nearest, t - (radius * radius - gap).squareRoot())
        }
        return nearest
    }

    /// Reads every chunk file of `source` once (each passes the source's hash
    /// check) into one GPU copy in draw order, or nil when it does not fit
    /// `budget` or the chunks are not one contiguous run.
    nonisolated static func makeResidentCopy(of source: StudioPreviewStreamSource, device: MTLDevice, budget: Int,
                                             cancelled: StudioPreviewStreamCancellation) async throws -> StudioPreviewResidentCopy? {
        let index = source.index
        func contiguous(_ chunks: [StudioPreviewChunkIndex.Chunk], total: Int, stride: Int) -> Bool {
            var next = 0
            for chunk in chunks {
                guard chunk.draw.first == next, chunk.draw.count >= 0, chunk.gpu.bytes == chunk.draw.count * stride else { return false }
                next += chunk.draw.count
            }
            return next == total
        }
        let markerFileBytes = index.markerChunks.reduce(0) { $0 + $1.gpu.bytes + $1.mapping.bytes }
        let bytes = index.drawSegments * 96 + index.drawMarkers * 32 + markerFileBytes
        guard budget > 0, bytes <= budget,
              contiguous(index.segmentChunks, total: index.drawSegments, stride: 96),
              contiguous(index.markerChunks, total: index.drawMarkers, stride: 32) else { return nil }
        func buffer(_ length: Int) throws -> MTLBuffer? {
            guard length > 0 else { return nil }
            guard let made = device.makeBuffer(length: length, options: .storageModeShared) else { throw Failure.allocation }
            return made
        }
        var uploads = 0, largestRead = 0
        let segments = try buffer(index.drawSegments * 96), markers = try buffer(index.drawMarkers * 32)
        // Each chunk file is read, verified and copied into its own range of the
        // buffer, on all cores (the ranges never overlap: checked contiguous above).
        let chunks = index.segmentChunks.filter { $0.draw.count > 0 }
        if let segments, !chunks.isEmpty {
            struct Destination: @unchecked Sendable { let base: UnsafeMutableRawPointer }
            let destination = Destination(base: segments.contents())
            let width = max(1, min(ProcessInfo.processInfo.activeProcessorCount, chunks.count))
            try await withThrowingTaskGroup(of: (uploads: Int, largest: Int).self) { group in
                for stripe in 0..<width {
                    group.addTask {
                        var uploads = 0, largest = 0
                        for position in stride(from: stripe, to: chunks.count, by: width) {
                            let chunk = chunks[position]
                            let data = try source.concurrentData(chunk.gpu, cancelled: cancelled)
                            guard data.count == chunk.draw.count * 96 else { throw StudioPreviewStreamSource.Failure.invalidCache }
                            data.withUnsafeBytes { destination.base.advanced(by: chunk.draw.first * 96).copyMemory(from: $0.baseAddress!, byteCount: data.count) }
                            uploads += 1; largest = max(largest, data.count)
                        }
                        return (uploads, largest)
                    }
                }
                for try await result in group { uploads += result.uploads; largestRead = max(largestRead, result.largest) }
            }
        } else if !chunks.isEmpty { throw StudioPreviewStreamSource.Failure.invalidCache }
        var markerFiles: [(gpu: Data, mapping: Data)] = []
        for chunk in index.markerChunks {
            let data = try await source.data(chunk.gpu, cancelled: cancelled)
            let mapping = try await source.data(chunk.mapping, cancelled: cancelled)
            guard data.count == chunk.draw.count * 32 else { throw StudioPreviewStreamSource.Failure.invalidCache }
            if chunk.draw.count > 0, let markers {
                data.withUnsafeBytes { markers.contents().advanced(by: chunk.draw.first * 32).copyMemory(from: $0.baseAddress!, byteCount: data.count) }
            }
            markerFiles.append((data, mapping))
            uploads += 1; largestRead = max(largestRead, data.count)
        }
        try cancelled.check()
        return StudioPreviewResidentCopy(source: source.identity, segments: segments, markers: markers, markerFiles: markerFiles,
                                         bytes: bytes, uploads: uploads, largestRead: largestRead)
    }

    /// Identical input deduplicates. A failed identical input may be retried
    /// explicitly with force. A different project/source never displays the
    /// previous owner's frame; camera/layer replacements keep the last frame.
    func request(source: StudioPreviewStreamSource, owner: Owner, style: StudioPreviewStreamStyle, force: Bool = false, scene: StudioPreviewStreamSceneKey = .init(),
                 base: ((MTLRenderCommandEncoder) -> Void)? = nil, overlays: ((MTLRenderCommandEncoder) -> Void)? = nil,
                 overlayBatches: [StudioPreviewStreamOverlayBatch]? = nil,
                 publish: @escaping (Frame) -> Void, fail: @escaping (Error) -> Void) {
        guard !renderingSuspended else { fail(CancellationError()); return }
        let key = Key(owner: owner, source: source.identity, style: style, scene: scene)
        guard force || key != lastKey else { return }
        if completedFrame?.owner != owner || completedFrame?.source != source.identity { completedFrame = nil }
        generation &+= 1; lastKey = key; currentCancellation?.cancel()
        pending = Request(key: key, source: source, generation: generation, base: base, overlays: overlays, overlayBatches: overlayBatches, publish: publish, fail: fail)
        if worker == nil { worker = Task { [weak self] in guard let self else { return }; await self.drain() } }
    }
    func cancel(clearFrame: Bool = false) {
        generation &+= 1; lastKey = nil; pending = nil; currentCancellation?.cancel()
        if clearFrame { completedFrame = nil }
    }
    private func drain() async {
        defer { worker = nil; currentCancellation = nil }
        while let request = pending {
            pending = nil
            let cancellation = StudioPreviewStreamCancellation(); currentCancellation = cancellation
            do {
                let frame: Frame
                do { frame = try await render(request, cancelled: cancellation, allowMacro: true) }
                catch is MacroFailure {
                    try cancellation.check()
                    guard generation == request.generation, lastKey == request.key else { continue }
                    frame = try await render(request, cancelled: cancellation, allowMacro: false, macroFallback: true)
                }
                try cancellation.check()
                guard generation == request.generation, lastKey == request.key else { continue }
                completedFrame = frame; request.publish(frame)
            } catch is CancellationError {} catch {
                if generation == request.generation { request.fail(error) }
            }
        }
    }

    private func render(_ request: Request, cancelled: StudioPreviewStreamCancellation, allowMacro: Bool, macroFallback: Bool = false) async throws -> Frame {
        if let previous = outstandingFrame { outstandingFrame = nil; try? await previous.wait() }
        await awaitSourceRetirement()
        try cancelled.check()
        frameCompletion = nil
        let started = ProcessInfo.processInfo.systemUptime
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        copySeconds = 0
        #endif
        let style = request.key.style, index = request.source.index
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        if let diagnosticSourceGeneration { diagnosticGeneration = diagnosticSourceGeneration }
        else if diagnosticSource != request.key.source { diagnosticGeneration &+= 1 }
        diagnosticSource = request.key.source
        diagnosticLayer = style.top
        #endif
        let columns = [style.mvp.columns.0, style.mvp.columns.1, style.mvp.columns.2, style.mvp.columns.3]
        guard request.key.owner.revision == index.revision, style.width > 0, style.height > 0,
              !style.palette.isEmpty, style.projectionY.isFinite, style.pixelScale.isFinite, style.pixelScale > 0,
              columns.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && $0.w.isFinite }) else { throw Failure.invalidStyle }
        // A whole layer plans from the index alone; only a move-slider cut reads files.
        let plan = style.fraction == nil ? try request.source.wholeLayerPlan(top: style.top, lowest: style.lowest)
            : try await request.source.plan(top: style.top, lowest: style.lowest, fraction: style.fraction, cancelled: cancelled)
        let planned = ProcessInfo.processInfo.systemUptime
        try cancelled.check()
        let pixels = style.width.multipliedReportingOverflow(by: style.height)
        let bytes = pixels.partialValue.multipliedReportingOverflow(by: 4 * samples)
        // The macro pass reads the render target's pixels; its neighbour radius
        // and millimetres-per-pixel cut-off follow the displayed size.
        let shading = style.shadingScale > 0 && style.shadingScale <= 1 ? style.shadingScale : 1
        let macroUniforms = allowMacro && style.macroLighting ? StudioPreviewMacroLighting.uniforms(mvp: style.mvp, eye: style.eye, width: style.width, height: style.height,
            radius: max(1, (3 * shading).rounded()), nearCutoff: style.macroNearCutoff / shading) : nil
        let eligible = allowMacro && style.macroLighting && (style.mode == .material || style.mode == .feature) && lighting != nil && macroUniforms != nil &&
            style.palette.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && $0.w == 1 } &&
            !pixels.overflow && !bytes.overflow && bytes.partialValue <= 128 * 1024 * 1024
        // Reserve mandatory inputs before optional albedo/targets use memory.
        let opaqueUniforms = try Self.required(StudioViewport.Coordinator.previewStreamUniforms(device: device, style: style, travel: false))
        let travelUniforms = try Self.required(StudioViewport.Coordinator.previewStreamUniforms(device: device, style: style, travel: true))
        let palette = try Self.arrayBuffer(style.palette, device: device)
        // The helper scope releases a failed optional allocation before the
        // baseline targets are allocated. Do not hold two 128 MiB targets.
        func optionalMacroTargets() -> (Targets, MTLTexture)? {
            guard eligible, let albedo = reusableAlbedos.first(where: { $0.width == style.width && $0.height == style.height })
                    ?? makeMacroAlbedo(width: style.width, height: style.height),
                  albedo.allocatedSize <= 128 * 1024 * 1024,
                  let targets = try? makeTargets(width: style.width, height: style.height, depthReadable: true) else { return nil }
            reusableAlbedos.removeAll { $0 === albedo }; reusableAlbedos.insert(albedo, at: 0)
            if reusableAlbedos.count > Self.reusableSizes { reusableAlbedos.removeLast(reusableAlbedos.count - Self.reusableSizes) }
            return (targets, albedo)
        }
        let targetsStarted = ProcessInfo.processInfo.systemUptime
        let macroTargets = optionalMacroTargets()
        // Occlusion culling reads the first pass's depth.
        let opaqueMoving = style.moving && (style.mode != .material || style.palette.allSatisfy { $0.w >= 1 })
        let mayCull = opaqueMoving && occlusionCulling && occlusion != nil
        let targets = try macroTargets?.0 ?? makeTargets(width: style.width, height: style.height, depthReadable: mayCull)
        let activeAlbedo = macroTargets?.1
        statistics = Statistics(slotCapacity: slot.length)
        statistics.planSeconds = max(0, planned - started)
        let residentStarted = ProcessInfo.processInfo.systemUptime
        statistics.targetSeconds = max(0, residentStarted - targetsStarted)
        let resident = try await residentCopy(of: request.source, cancelled: cancelled)
        if let resident { classifyBuried(request.source, resident: resident) }
        // Budget zero remains the exact slot-path oracle used by tests. Normal
        // over-budget moving views use one bounded immutable overview; rest
        // always returns to every exact record below.
        let moving = style.moving && resident == nil && residentBudget > 0
            ? try await movingCopy(of: request.source, cancelled: cancelled) : nil
        statistics.movingOverviewFrame = moving != nil
        statistics.overviewBytes = moving?.overview.bytes ?? 0
        let visibleMarkerSpan = index.layers[plan.lowest].markers.first..<(index.layers[plan.top].markers.first + index.layers[plan.top].markers.count)
        if let moving {
            statistics.reducedDetail = moving.overview.segments.range(plan.segments).count < plan.segments.count ||
                moving.overview.markers.range(visibleMarkerSpan).count < visibleMarkerSpan.count
        }
        statistics.residentSeconds = max(0, ProcessInfo.processInfo.systemUptime - residentStarted)
        if (resident != nil || moving != nil) && batchesResidentFrames {
            let completion = StudioPreviewFrameCompletion()
            frameCompletion = completion; outstandingFrame = completion
        }
        statistics.residentFrame = resident != nil
        lastDrawn = resident.map { ($0.source, plan.segments, style.hidden) }
        statistics.accumulationBytes = targets.color.allocatedSize + targets.depth.allocatedSize + (samples > 1 ? targets.resolved.allocatedSize : 0)
        statistics.macroEnabled = activeAlbedo != nil
        statistics.macroFallback = macroFallback || (eligible && activeAlbedo == nil)
        statistics.macroAlbedoBytes = activeAlbedo?.allocatedSize ?? 0
        statistics.accumulationBytes += statistics.macroAlbedoBytes
        var first = true, firstAlbedo = true
        func encoder(_ command: MTLCommandBuffer, final: Bool = false, opaque: Bool = false) throws -> MTLRenderCommandEncoder {
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            if final { encodeStarted = CACurrentMediaTime() }
            #endif
            let pass = MTLRenderPassDescriptor(), color = pass.colorAttachments[0]!
            color.texture = targets.color; color.loadAction = first ? .clear : .load
            color.clearColor = MTLClearColorMake(style.clear.x, style.clear.y, style.clear.z, style.clear.w)
            color.storeAction = final && samples > 1 ? .multisampleResolve : .store
            if final && samples > 1 { color.resolveTexture = targets.resolved }
            if opaque, let activeAlbedo {
                let mask = pass.colorAttachments[1]!
                mask.texture = activeAlbedo; mask.loadAction = firstAlbedo ? .clear : .load
                mask.clearColor = MTLClearColorMake(0, 0, 0, 0); mask.storeAction = .store
                firstAlbedo = false
            }
            pass.depthAttachment.texture = targets.depth; pass.depthAttachment.loadAction = first ? .clear : .load
            // Nothing reads depth after the final pass, and no preview pipeline
            // tests or writes stencil: neither is kept (4x samples of memory traffic).
            pass.depthAttachment.clearDepth = 1; pass.depthAttachment.storeAction = final ? .dontCare : .store
            pass.stencilAttachment.texture = targets.depth; pass.stencilAttachment.loadAction = first ? .clear : .dontCare
            pass.stencilAttachment.clearStencil = 0; pass.stencilAttachment.storeAction = .dontCare
            let encoder = try Self.required(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.setCullMode(.none)
            if first { request.base?(encoder); first = false }
            return encoder
        }
        func macroAttempt(_ body: () async throws -> Void) async throws {
            do {
                try await body()
                #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                try macroFailureForTesting?()
                #endif
            }
            catch {
                try cancelled.check()
                if let failure = error as? Failure {
                    switch failure { case .allocation, .gpu: throw MacroFailure(); case .invalidStyle: break }
                }
                throw error
            }
        }
        // Moving frames from the resident copy keep their opaque beads. A frame
        // that only adds paths (Play, dragging the layer slider up) starts from
        // the last one and draws only the new beads; the settle frame redraws all.
        let accumulates = style.moving && resident != nil
        let reused = accumulates ? accumulation.flatMap { previous -> Accumulation? in
            previous.owner == request.key.owner && previous.source == request.key.source && previous.scene == request.key.scene &&
                previous.style.sameAccumulation(as: style) && (previous.albedo != nil) == (activeAlbedo != nil) &&
                previous.color.width == targets.color.width && previous.color.height == targets.color.height &&
                previous.segments.lowerBound == plan.segments.lowerBound && previous.segments.upperBound <= plan.segments.upperBound
                ? previous : nil } : nil
        if !accumulates { accumulation = nil }
        let steady = reused != nil || lastMovingStyle?.sameAccumulation(as: style) == true
        lastMovingStyle = style.moving ? style : nil
        if let reused {
            let command = try Self.required(queue.makeCommandBuffer(label: "copy")), blit = try Self.required(command.makeBlitCommandEncoder())
            blit.copy(from: reused.color, to: targets.color); blit.copy(from: reused.depth, to: targets.depth)
            if let albedo = reused.albedo, let activeAlbedo { blit.copy(from: albedo, to: activeAlbedo) }
            blit.endEncoding(); try await complete(command); try cancelled.check()
            first = false; firstAlbedo = false
            statistics.accumulatedInstances = reused.segments.count
        }
        /// Copies the opaque state for the next moving frame (before lighting).
        func keepAccumulation() async throws {
            func twin(_ texture: MTLTexture, of kept: MTLTexture?) throws -> MTLTexture {
                if let kept, kept.width == texture.width, kept.height == texture.height,
                   kept.pixelFormat == texture.pixelFormat, kept.sampleCount == texture.sampleCount { return kept }
                let d = MTLTextureDescriptor()
                d.textureType = texture.textureType; d.pixelFormat = texture.pixelFormat
                d.width = texture.width; d.height = texture.height; d.sampleCount = texture.sampleCount
                d.storageMode = .private; d.usage = .renderTarget
                return try Self.required(device.makeTexture(descriptor: d))
            }
            let previous = accumulation
            accumulation = nil
            let color = try twin(targets.color, of: previous?.color), depth = try twin(targets.depth, of: previous?.depth)
            let albedo = try activeAlbedo.map { try twin($0, of: previous?.albedo) }
            let command = try Self.required(queue.makeCommandBuffer(label: "keep")), blit = try Self.required(command.makeBlitCommandEncoder())
            blit.copy(from: targets.color, to: color); blit.copy(from: targets.depth, to: depth)
            if let albedo, let activeAlbedo { blit.copy(from: activeAlbedo, to: albedo) }
            blit.endEncoding(); try await complete(command); try cancelled.check()
            accumulation = Accumulation(owner: request.key.owner, source: request.key.source, scene: request.key.scene,
                                        style: style, segments: plan.segments, color: color, depth: depth, albedo: albedo)
        }
        if activeAlbedo != nil && reused == nil {
            // Base pipelines have only color(0); finish them before MRT draws.
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            encodeStarted = CACurrentMediaTime()
            #endif
            try await macroAttempt {
                let command = try Self.required(queue.makeCommandBuffer(label: "base")), draw = try encoder(command)
                draw.endEncoding(); try await complete(command); try cancelled.check()
            }
        }
        // Copies only visible records into one GPU slot. No command may be in
        // flight while it is modified; every flush awaits real completion.
        func append(_ bytes: Data, sourceOffset: Int, count: Int, stride: Int, into used: inout Int) throws {
            try cancelled.check()
            guard sourceOffset >= 0, count > 0, sourceOffset + count * stride <= bytes.count,
                  (used + count) * stride <= slot.length else { throw Failure.invalidStyle }
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            let copyStarted = CACurrentMediaTime()
            #endif
            bytes.withUnsafeBytes { raw in
                slot.contents().advanced(by: used * stride).copyMemory(from: raw.baseAddress!.advanced(by: sourceOffset), byteCount: count * stride)
            }
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            copySeconds += max(0, CACurrentMediaTime() - copyStarted)
            #endif
            used += count
            statistics.largestRead = max(statistics.largestRead, bytes.count)
        }
        // Markers. Resident ones (one run of the resident copy) draw at the start
        // of the final pass instead of a pass of their own (same draws in the
        // same order, one less full-size load and store of the targets); in a
        // lit moving frame they draw at the end of the bead pass instead.
        let types = style.markers.subtracting([StudioPreviewMarker.wipe.rawValue])
        func encodeMarkers(_ draw: MTLRenderCommandEncoder, _ buffer: MTLBuffer, _ groups: [(offset: Int, count: Int)],
                           pipeline: MTLRenderPipelineState? = nil) {
            draw.setRenderPipelineState(pipeline ?? marker); draw.setDepthStencilState(readDepth)
            draw.setVertexBuffer(opaqueUniforms, offset: 0, index: 1)
            var size = 4 * style.pixelScale, mask = types.reduce(UInt32(0)) { $0 | (1 << UInt32(max(0, min($1, 31)))) }
            var placement = StudioPreviewMarkerGeometry.parameters(pixelScale: style.pixelScale)
            draw.setVertexBytes(&size, length: MemoryLayout<Float>.stride, index: 2)
            draw.setVertexBytes(&mask, length: MemoryLayout<UInt32>.stride, index: 3)
            draw.setVertexBytes(&placement, length: MemoryLayout<SIMD4<Float>>.stride, index: 4)
            for group in groups {
                draw.setVertexBuffer(buffer, offset: group.offset, index: 0)
                draw.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: group.count)
            }
        }
        var residentMarkers: (encode: (MTLRenderCommandEncoder, MTLRenderPipelineState?) -> Void, count: Int)?
        // Resident: the slot's exact 50,000-marker groups when the visible
        // markers are one run (every layer whole, the top one cut at its end).
        var residentRun: (first: Int, count: Int, chunks: Int)?
        if !types.isEmpty, let moving {
            let overview = moving.overview.markers
            var range = overview.range(visibleMarkerSpan)
            let top = index.layers[plan.top].markers
            let topRange = overview.range(top.first..<(top.first + top.count))
            switch plan.markerCutoff {
            case .all: break
            case .none: range = range.lowerBound..<min(range.upperBound, topRange.lowerBound)
            case .through(let cutoff): range = range.lowerBound..<min(range.upperBound, overview.through(cutoff, in: topRange).upperBound)
            }
            residentRun = (range.lowerBound, range.count, 0)
            if let markers = moving.markers, !range.isEmpty {
                var groups: [(offset: Int, count: Int)] = [], lower = range.lowerBound
                while lower < range.upperBound { let take = min(50_000, range.upperBound - lower); groups.append((lower * 32, take)); lower += take }
                residentMarkers = ({ encodeMarkers($0, markers, groups, pipeline: $1) }, range.count)
            }
        } else if !types.isEmpty, let resident, let markers = resident.markers, resident.markerFiles.count == index.markerChunks.count {
            var run: (first: Int, count: Int, chunks: Int)? = (0, 0, 0), started = false
            for (offset, chunk) in index.markerChunks.enumerated() where chunk.layer >= plan.lowest && chunk.layer <= plan.top {
                let files = resident.markerFiles[offset]
                let count = StudioPreviewStreamSource.markerCount(chunk, plan: plan, gpu: files.gpu, mapping: files.mapping)
                guard count > 0, let current = run else { continue }
                if !started { run = (chunk.draw.first, count, 1); started = true }
                else if current.first + current.count == chunk.draw.first { run = (current.first, current.count + count, current.chunks + 1) }
                else { run = nil }
            }
            if let run, started {
                residentRun = run
                var groups: [(offset: Int, count: Int)] = [], lower = run.first
                while lower < run.first + run.count {
                    let count = min(50_000, run.first + run.count - lower)
                    groups.append((lower * 32, count)); lower += count
                }
                if !groups.isEmpty {
                    residentMarkers = ({ encodeMarkers($0, markers, groups, pipeline: $1) }, groups.reduce(0) { $0 + $1.count })
                }
            } else if started == false { residentRun = (0, 0, 0) }
        }
        // A lit moving frame that keeps no state for the next frame draws its
        // resident markers in the bead pass (lighting then skips them) and, with
        // no travel and no overlays, resolves in the lighting pass: no final pass.
        var markersInBeadPass = false, resolvedInLighting = false
        let finishInLighting = style.moving && samples > 1 && !style.travel && !style.markers.contains(StudioPreviewMarker.wipe.rawValue) &&
            (request.overlayBatches?.allSatisfy { $0.vertexCount == 0 } ?? false)
        // Keep all opaque segments before all travel segments, each in exact
        // source order. Adjacent layer chunks share a single slot/command.
        for travelPass in [false, true] {
            if travelPass && !style.travel && !style.markers.contains(StudioPreviewMarker.wipe.rawValue) { continue }
            var used = 0
            /// One command drawing `groups` (instance offset and count) from
            /// `buffer`: one group from the slot, or every group of the pass from
            /// the resident copy, each still its own draw. One render pass keeps
            /// the multisample targets in tile memory instead of storing and
            /// reloading them for every group.
            /// `groups` are (first instance, count); `drawn` is the range of
            /// instances in `buffer` a bead may join with (its neighbours).
            func drawGroups(_ buffer: MTLBuffer, _ groups: [(offset: Int, count: Int)], drawn: Range<Int>) async throws {
                #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                encodeStarted = CACurrentMediaTime()
                #endif
                try cancelled.check()
                let total = groups.reduce(0) { $0 + $1.count }
                func encodeAndComplete() async throws {
                let command = try Self.required(queue.makeCommandBuffer(label: "beads")), draw = try encoder(command, opaque: !travelPass)
                let uniforms = travelPass ? travelUniforms : opaqueUniforms
                // Moving frames only: resting frames keep the blended pipelines,
                // whose 8-bit rounding the exact pixel contract was qualified on.
                let opaqueColours = style.moving && (style.mode != .material || style.palette.allSatisfy { $0.w >= 1 })
                let lit = activeAlbedo != nil ? (opaqueColours ? lighting!.opaqueBead ?? lighting!.bead : lighting!.bead) : nil
                let plain = opaqueColours ? opaquePreview ?? preview : preview
                draw.setRenderPipelineState(travelPass ? preview : lit ?? plain); draw.setDepthStencilState(travelPass ? readDepth : writeDepth)
                draw.setVertexBuffer(uniforms, offset: 0, index: 1)
                // While the camera moves: the four-sided tube, same shader and ABI.
                // Moving frames draw the full bead too, so nothing changes when the camera stops.
                let unitVertices = beadVertices, unitIndices = beadIndices, indexCount = beadIndexCount
                draw.setVertexBuffer(unitVertices, offset: 0, index: 2); draw.setVertexBuffer(palette, offset: 0, index: 3)
                var range = style.range
                draw.setVertexBytes(&range, length: MemoryLayout<SIMD2<Float>>.stride, index: 4)
                var neighbours = SIMD2<UInt32>(UInt32(drawn.lowerBound), UInt32(drawn.upperBound))
                draw.setVertexBytes(&neighbours, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 5)
                draw.setFragmentBuffer(uniforms, offset: 0, index: 1)
                draw.setVertexBuffer(buffer, offset: 0, index: 0)
                for group in groups {
                    if travelPass {
                        draw.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: group.count, baseInstance: group.offset)
                        statistics.travelInstances += group.count
                    } else {
                        draw.drawIndexedPrimitives(type: .triangle, indexCount: indexCount, indexType: .uint16,
                            indexBuffer: unitIndices, indexBufferOffset: 0, instanceCount: group.count, baseVertex: 0, baseInstance: group.offset)
                        statistics.beadInstances += group.count; statistics.beadTriangles += group.count * (indexCount / 3)
                    }
                }
                draw.endEncoding(); try await complete(command, beads: travelPass ? 0 : total, travels: travelPass ? total : 0, readsSlot: buffer === slot)
                }
                if !travelPass && activeAlbedo != nil { try await macroAttempt { try await encodeAndComplete() } }
                else { try await encodeAndComplete() }
                try cancelled.check()
            }
            func flush() async throws {
                guard used > 0 else { return }
                statistics.slotWrites += 1
                try await drawGroups(slot, [(0, used)], drawn: 0..<used); used = 0
            }
            if let moving, let segments = moving.segments {
                let range = moving.overview.segments.range(plan.segments)
                var groups: [(offset: Int, count: Int)] = [], lower = range.lowerBound
                while lower < range.upperBound { let take = min(100_000, range.upperBound - lower); groups.append((lower, take)); lower += take }
                if !groups.isEmpty { try await drawGroups(segments, groups, drawn: range) }
            } else if let segments = resident?.segments {
                // The slot's exact groups: 100,000 consecutive visible instances each.
                for chunk in index.segmentChunks where chunk.draw.first < plan.segments.upperBound &&
                    chunk.draw.first + chunk.draw.count > plan.segments.lowerBound { statistics.segmentChunks += 1 }
                // Building on kept beads: only the added ones, plus the last kept
                // bead again so it joins its new neighbour.
                var groups: [(offset: Int, count: Int)] = []
                var lower = !travelPass ? reused.map { max(plan.segments.lowerBound, $0.segments.upperBound - 1) } ?? plan.segments.lowerBound
                    : plan.segments.lowerBound
                while lower < plan.segments.upperBound {
                    let count = min(100_000, plan.segments.upperBound - lower)
                    groups.append((lower, count)); lower += count
                }
                let listedPipeline = activeAlbedo != nil ? lighting?.listedOpaqueBead : listedOpaquePreview
                // Occlusion passes require an opaque pipeline. The ordinary
                // draw path below handles the translucent fallback.
                let unlisted: MTLRenderPipelineState? = activeAlbedo != nil ? lighting?.opaqueBead : (opaquePreview ?? preview)
                if !travelPass, reused == nil, mayCull, !groups.isEmpty, let occlusion, let listedPipeline, let unlisted {
                    // Pass 1: the beads the last moving frame found visible. Test
                    // every bead against that depth. Pass 2: the newly visible.
                    func culledPasses() async throws {
                        try cancelled.check()
                        let command = try Self.required(queue.makeCommandBuffer(label: Self.splitTiming ? "pass1" : "culled"))
                        func configure(_ draw: MTLRenderCommandEncoder, pipeline: MTLRenderPipelineState, list: MTLBuffer?) {
                            // A bead's far half is always behind its near half.
                            draw.setCullMode(.front)
                            draw.setRenderPipelineState(pipeline); draw.setDepthStencilState(writeDepth)
                            draw.setVertexBuffer(opaqueUniforms, offset: 0, index: 1)
                            draw.setVertexBuffer(beadVertices, offset: 0, index: 2); draw.setVertexBuffer(palette, offset: 0, index: 3)
                            var range = style.range
                            draw.setVertexBytes(&range, length: MemoryLayout<SIMD2<Float>>.stride, index: 4)
                            var neighbours = SIMD2<UInt32>(UInt32(plan.segments.lowerBound), UInt32(plan.segments.upperBound))
                            draw.setVertexBytes(&neighbours, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 5)
                            if let list { draw.setVertexBuffer(list, offset: 0, index: 6) }
                            draw.setFragmentBuffer(opaqueUniforms, offset: 0, index: 1)
                            draw.setVertexBuffer(segments, offset: 0, index: 0)
                        }
                        func drawAll(_ draw: MTLRenderCommandEncoder) {
                            configure(draw, pipeline: unlisted, list: nil)
                            for group in groups {
                                draw.drawIndexedPrimitives(type: .triangle, indexCount: beadIndexCount, indexType: .uint16, indexBuffer: beadIndices,
                                                           indexBufferOffset: 0, instanceCount: group.count, baseVertex: 0, baseInstance: group.offset)
                            }
                        }
                        // Whole beads where a line ends, only the sides where it joins
                        // its neighbours (those caps lie inside the path).
                        // Thin lines (under thinBeadPixels wide) draw 4-sided.
                        func drawLists(_ draw: MTLRenderCommandEncoder, _ lists: StudioPreviewOcclusion.Lists) {
                            configure(draw, pipeline: listedPipeline, list: lists.list)
                            for k in 0..<4 {
                                var thin: UInt32 = k < 2 ? 0 : 1
                                draw.setVertexBytes(&thin, length: MemoryLayout<UInt32>.stride, index: 7)
                                draw.drawIndexedPrimitives(type: .triangle, indexType: .uint16, indexBuffer: k < 2 ? beadIndices : thinIndices,
                                    indexBufferOffset: 0, indirectBuffer: lists.draws, indirectBufferOffset: lists.offset + k * StudioPreviewOcclusion.argumentStride)
                            }
                        }
                        let first = try encoder(command, opaque: true)
                        if let previous = occlusion.pass1(source: request.key.source, beads: segments.length / 96) {
                            drawLists(first, previous)
                        } else { drawAll(first) }
                        first.endEncoding()
                        // Diagnostics can time the three stages as separate command buffers.
                        func next(_ label: String) throws -> MTLCommandBuffer {
                            guard Self.splitTiming else { return command }
                            return try Self.required(queue.makeCommandBuffer(label: label))
                        }
                        let testCommand = try next("test")
                        if testCommand !== command { try await complete(command) }
                        // The test is its own compute pass, between the two render passes.
                        let test = occlusion.encodeTest(testCommand, depth: targets.depth, segments: segments, uniforms: opaqueUniforms,
                                                        plan: plan.segments, indexCount: beadIndexCount, source: request.key.source,
                                                        thinBelow: thinBeadPixels,
                                                        buriedRange: style.hidden == .zero && !Self.eyeInside(index.printedBounds, style.eye)
                                                            ? Self.buriedRange(request.source.index, plan: plan) : 0..<0)
                        // The lists were swapped for this frame: if it does not complete,
                        // the next one must not draw them.
                        do {
                            let passCommand = try next("pass2")
                            if passCommand !== testCommand { try await complete(testCommand) }
                            let second = try encoder(passCommand, opaque: true)
                            if let test {
                                drawLists(second, test)
                                statistics.occlusionCulled = true
                            } else {
                                // No test buffers: draw every bead (same depth and colours).
                                drawAll(second); occlusion.release()
                            }
                            if !steady, finishInLighting, activeAlbedo != nil, let litMarker = lighting?.marker, let residentMarkers {
                                second.setCullMode(.none)
                                residentMarkers.encode(second, litMarker); statistics.markerInstances += residentMarkers.count
                                markersInBeadPass = true
                            }
                            second.endEncoding()
                            statistics.beadInstances += plan.segments.count; statistics.beadTriangles += plan.segments.count * (beadIndexCount / 3)
                            try await complete(passCommand, beads: plan.segments.count)
                        } catch { occlusion.invalidateLists(); throw error }
                        try cancelled.check()
                    }
                    if activeAlbedo != nil { try await macroAttempt { try await culledPasses() } } else { try await culledPasses() }
                } else if !groups.isEmpty { try await drawGroups(segments, groups, drawn: plan.segments) }
            } else {
            for chunk in index.segmentChunks {
                let start = max(plan.segments.lowerBound, chunk.draw.first), end = min(plan.segments.upperBound, chunk.draw.first + chunk.draw.count)
                guard end > start else { continue }
                try cancelled.check()
                let bytes = try await request.source.data(chunk.gpu, cancelled: cancelled,
                    cache: plan.segments.count <= StudioPreviewMovingOverview.chunkBudget / 96 || chunk.layer == plan.top)
                statistics.segmentChunks += 1
                var cursor = start - chunk.draw.first, remaining = end - start
                while remaining > 0 {
                    let take = min(remaining, 100_000 - used)
                    try append(bytes, sourceOffset: cursor * 96, count: take, stride: 96, into: &used)
                    cursor += take; remaining -= take
                    if used == 100_000 { try await flush() }
                }
            }
            try await flush()
            }
            // Only once the targets hold this frame's plate and beads.
            if !travelPass && accumulates { if first || !steady { accumulation = nil } else { try await keepAccumulation() } }
            if !travelPass, let activeAlbedo, let lighting, var uniforms = macroUniforms, !firstAlbedo {
                // Store opaque depth/albedo, then read them with depth unbound.
                #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                encodeStarted = CACurrentMediaTime()
                #endif
                try cancelled.check()
                try await macroAttempt {
                    let command = try Self.required(queue.makeCommandBuffer(label: "lighting")), pass = MTLRenderPassDescriptor()
                    pass.colorAttachments[0].texture = targets.color
                    pass.colorAttachments[0].loadAction = .load; pass.colorAttachments[0].storeAction = .store
                    if finishInLighting && (types.isEmpty || markersInBeadPass) {
                        pass.colorAttachments[0].storeAction = .multisampleResolve; pass.colorAttachments[0].resolveTexture = targets.resolved
                        resolvedInLighting = true
                    }
                    let draw = try Self.required(command.makeRenderCommandEncoder(descriptor: pass))
                    draw.setRenderPipelineState(lighting.post)
                    draw.setFragmentTexture(targets.depth, index: 0); draw.setFragmentTexture(activeAlbedo, index: 1)
                    draw.setFragmentBytes(&uniforms, length: MemoryLayout<StudioPreviewMacroLighting.Uniforms>.stride, index: 0)
                    draw.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    draw.endEncoding(); try await complete(command); try cancelled.check()
                }
            }
        }
        if !types.isEmpty {
            var used = 0
            func drawMarkers(_ buffer: MTLBuffer, _ groups: [(offset: Int, count: Int)]) async throws {
                #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                encodeStarted = CACurrentMediaTime()
                #endif
                try cancelled.check()
                let count = groups.reduce(0) { $0 + $1.count }
                let command = try Self.required(queue.makeCommandBuffer(label: "markers")), draw = try encoder(command)
                encodeMarkers(draw, buffer, groups)
                statistics.markerInstances += count; draw.endEncoding(); try await complete(command, markers: count, readsSlot: buffer === slot)
                try cancelled.check()
            }
            func flush() async throws {
                guard used > 0 else { return }
                statistics.slotWrites += 1
                try await drawMarkers(slot, [(0, used)]); used = 0
            }
            if let residentRun { statistics.markerChunks += residentRun.chunks } else {
            for chunk in index.markerChunks where chunk.layer >= plan.lowest && chunk.layer <= plan.top {
                let keep = visibleMarkerSpan.count <= StudioPreviewMovingOverview.chunkBudget / 64 || chunk.layer == plan.top
                let bytes = try await request.source.data(chunk.gpu, cancelled: cancelled, cache: keep)
                let mapping = try await request.source.data(chunk.mapping, cancelled: cancelled, cache: keep)
                let count = StudioPreviewStreamSource.markerCount(chunk, plan: plan, gpu: bytes, mapping: mapping)
                guard count > 0 else { continue }
                statistics.markerChunks += 1
                var cursor = 0, remaining = count
                while remaining > 0 {
                    let take = min(remaining, 50_000 - used)
                    try append(bytes, sourceOffset: cursor * 32, count: take, stride: 32, into: &used)
                    cursor += take; remaining -= take
                    if used == 50_000 { try await flush() }
                }
            }
            try await flush()
            }
        }
        try cancelled.check()
        guard request.overlayBatches?.allSatisfy({ $0.vertexCount >= 0 && $0.vertexCount % 3 == 0 &&
            $0.vertexCount <= StudioPreviewStreamOverlayBatch.maximumVertices }) != false else { throw Failure.invalidStyle }
        // Keep the old single-overlay API for existing small callers/oracles.
        // Empty input still needs one pass to finish/resolve a whole frame.
        let legacy = StudioPreviewStreamOverlayBatch(vertexCount: 0, encode: request.overlays ?? { _ in })
        let supplied = request.overlayBatches ?? [legacy]
        let batches = supplied.isEmpty ? [StudioPreviewStreamOverlayBatch(vertexCount: 0, encode: { _ in })] : supplied
        for (index, batch) in batches.enumerated() where !resolvedInLighting {
            try cancelled.check()
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            encodeStarted = CACurrentMediaTime()
            #endif
            let command = try Self.required(queue.makeCommandBuffer(label: "overlay"))
            let overlay = try encoder(command, final: index == batches.count - 1)
            var markerCount = 0
            if index == 0, !markersInBeadPass, let residentMarkers {
                residentMarkers.encode(overlay, nil); markerCount = residentMarkers.count
                statistics.markerInstances += markerCount
                // Overlays start from the pass's default depth state, as before.
                overlay.setDepthStencilState(noDepth)
            }
            batch.encode(overlay); overlay.endEncoding()
            statistics.overlayCommands += 1; statistics.overlayVertices += batch.vertexCount
            statistics.maximumOverlayVertices = max(statistics.maximumOverlayVertices, batch.vertexCount)
            try await complete(command, markers: markerCount); try cancelled.check()
        }
        if let completion = frameCompletion {
            frameCompletion = nil
            let waitStarted = ProcessInfo.processInfo.systemUptime
            // The batch is one awaited unit: at most one is ever in flight.
            statistics.pending += 1; statistics.maximumPending = max(statistics.maximumPending, statistics.pending)
            do { try await completion.wait(); statistics.pending -= 1 }
            catch { statistics.pending -= 1; occlusion?.invalidateLists(); if activeAlbedo != nil { throw MacroFailure() }; throw error }
            if outstandingFrame === completion { outstandingFrame = nil }
            statistics.awaitSeconds += max(0, ProcessInfo.processInfo.systemUptime - waitStarted)
            try cancelled.check()
        }
        statistics.residentBytes = self.resident?.bytes ?? 0
        statistics.generationSeconds = max(0, ProcessInfo.processInfo.systemUptime - started)
        return Frame(owner: request.key.owner, source: request.key.source, generation: request.generation, style: style, texture: targets.resolved, statistics: statistics)
    }

    /// Always await real completion, including errors. A cancel handler must
    /// never release/reuse the slot before this callback has run.
    private func complete(_ command: MTLCommandBuffer, beads: Int = 0, travels: Int = 0, markers: Int = 0, readsSlot: Bool = false) async throws {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        let committed = CACurrentMediaTime(), diagnostics = diagnosticSink ?? renderDiagnostics
        let token = diagnostics.submit(.init(sourceGeneration: diagnosticGeneration, layer: diagnosticLayer, preview: true,
            beadInstances: beads, beadTrianglesPerInstance: beadIndexCount / 3, travelInstances: travels, markerInstances: markers,
            drawableSeconds: 0, encodeSeconds: copySeconds + max(0, committed - encodeStarted)), at: committed)
        copySeconds = 0
        let label = command.label ?? "other"
        command.addCompletedHandler { buffer in
            diagnostics.complete(token, result: .init(completed: buffer.status == .completed,
                latencySeconds: CACurrentMediaTime() - committed, gpuStart: buffer.gpuStartTime, gpuEnd: buffer.gpuEndTime,
                errorCode: (buffer.error as NSError?)?.code))
            let seconds = buffer.gpuEndTime - buffer.gpuStartTime
            Task { @MainActor in StudioPreviewMotionDiagnostics.gpu(label, seconds: seconds) }
        }
        #endif
        if let frameCompletion, !readsSlot {
            statistics.commands += 1
            frameCompletion.add(command)
            command.commit()
            return
        }
        statistics.commands += 1; statistics.pending += 1; statistics.maximumPending = max(statistics.maximumPending, statistics.pending)
        let awaitStarted = ProcessInfo.processInfo.systemUptime
        defer { statistics.pending -= 1; statistics.awaitSeconds += max(0, ProcessInfo.processInfo.systemUptime - awaitStarted) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            command.addCompletedHandler { buffer in
                if buffer.status == .completed { continuation.resume() }
                else { continuation.resume(throwing: Failure.gpu(String(describing: buffer.error))) }
            }
            command.commit()
        }
    }
    private func makeTargets(width: Int, height: Int, depthReadable: Bool) throws -> Targets {
        // Frames render one at a time and await every command, so the
        // unpublished targets are free to reuse. With one sample the color
        // target is the published image and stays per frame.
        if let index = reusableTargets.firstIndex(where: { $0.width == width && $0.height == height && $0.depthReadable == depthReadable }) {
            let reuse = reusableTargets.remove(at: index); reusableTargets.insert(reuse, at: 0)
            let color = try reuse.color ?? makeTargetTexture(.bgra8Unorm, width: width, height: height, samples: samples, depthReadable: depthReadable)
            return Targets(color: color, depth: reuse.depth,
                           resolved: samples == 1 ? color : try makeTargetTexture(.bgra8Unorm, width: width, height: height, samples: 1, depthReadable: depthReadable))
        }
        let targets = try makeFreshTargets(width: width, height: height, depthReadable: depthReadable)
        // One set per size, at most two sizes; albedos only for a kept readable set.
        reusableTargets.removeAll { $0.width == width && $0.height == height }
        reusableTargets.insert((width, height, depthReadable, samples > 1 ? targets.color : nil, targets.depth), at: 0)
        if reusableTargets.count > Self.reusableSizes { reusableTargets.removeLast(reusableTargets.count - Self.reusableSizes) }
        reusableAlbedos.removeAll { albedo in
            !reusableTargets.contains { $0.depthReadable && $0.width == albedo.width && $0.height == albedo.height }
        }
        return targets
    }
    private func makeTargetTexture(_ format: MTLPixelFormat, width: Int, height: Int, samples: Int, depthReadable: Bool) throws -> MTLTexture {
        let p = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        p.sampleCount = samples; p.storageMode = .private
        p.usage = format == .depth32Float_stencil8 && !depthReadable ? .renderTarget : [.renderTarget, .shaderRead]
        if samples > 1 { p.textureType = .type2DMultisample }
        return try Self.required(device.makeTexture(descriptor: p))
    }
    private func makeFreshTargets(width: Int, height: Int, depthReadable: Bool) throws -> Targets {
        func texture(_ format: MTLPixelFormat, samples: Int) throws -> MTLTexture {
            let p = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            p.sampleCount = samples; p.storageMode = .private
            p.usage = format == .depth32Float_stencil8 && !depthReadable ? .renderTarget : [.renderTarget, .shaderRead]
            if samples > 1 { p.textureType = .type2DMultisample }
            return try Self.required(device.makeTexture(descriptor: p))
        }
        let color = try texture(.bgra8Unorm, samples: samples), depth = try texture(.depth32Float_stencil8, samples: samples)
        return Targets(color: color, depth: depth, resolved: samples == 1 ? color : try texture(.bgra8Unorm, samples: 1))
    }
    private func makeMacroAlbedo(width: Int, height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.sampleCount = samples; descriptor.storageMode = .private; descriptor.usage = [.renderTarget, .shaderRead]
        if samples > 1 { descriptor.textureType = .type2DMultisample }
        return device.makeTexture(descriptor: descriptor)
    }
    private static func required<Value>(_ value: Value?) throws -> Value { guard let value else { throw Failure.allocation }; return value }
    private static func arrayBuffer<Value>(_ values: [Value], device: MTLDevice) throws -> MTLBuffer {
        try required(values.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return nil }
            return device.makeBuffer(bytes: base, length: buffer.count * MemoryLayout<Value>.stride, options: .storageModeShared)
        })
    }
}

private extension MTLCommandQueue {
    /// Labels name the frame's stages in GPU diagnostics.
    func makeCommandBuffer(label: String) -> MTLCommandBuffer? {
        let command = makeCommandBuffer(); command?.label = label; return command
    }
}
