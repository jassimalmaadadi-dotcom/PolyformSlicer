import Foundation
import Metal
import QuartzCore

/// Resource identities + every non-camera scalar consumed by the frozen
/// bed/shell commands. Camera, palette and layer/filter inputs are in Style.
struct StudioPreviewStreamSceneKey: Equatable {
    var resources: [ObjectIdentifier?] = []
    var values: [Float] = []
    var counts: [Int] = []
}

/// The production viewport adapter and its GPU tests use this same owner.
/// A submitted same-owner whole frame may finish while newer unsubmitted input
/// coalesces. Continuous camera/play input cannot starve all new complete frames.
/// Source/project changes still cancel immediately; move callbacks require the
/// exact latest input, even when an older whole frame is displayed as Updating.
@MainActor final class StudioPreviewStreamPresentation {
    private struct Input: Equatable {
        let owner: StudioPreviewStreamRenderer.Owner, source: UUID
        let style: StudioPreviewStreamStyle, scene: StudioPreviewStreamSceneKey
    }
    private struct Request {
        let input: Input, source: StudioPreviewStreamSource
        let base: (MTLRenderCommandEncoder) -> Void
        let overlays: (StudioPreviewCurrentMove?) -> (MTLRenderCommandEncoder) -> Void
        let overlayBatches: ((StudioPreviewCurrentMove?) -> [StudioPreviewStreamOverlayBatch])?
        let changed: () -> Void, deliver: (StudioPreviewCurrentMove?) -> Void
    }
    let renderer: StudioPreviewStreamRenderer
    private var input: Input?, latest: Request?
    private var completedInput: Input?
    private var ownerToken = UUID(), preparationToken = UUID(), rendering: UUID?
    private var task: Task<Void, Never>?
    private var preparing = false
    private(set) var updating = false
    /// Updating content, not only the view: the shown frame has other layers,
    /// colours, markers or shells than the latest input. A camera move or the
    /// full-quality frame after a gesture shows the same content, so the
    /// "Updating preview…" status does not flash for them.
    var updatingContent: Bool {
        guard updating, let input, let completedInput, frame != nil else { return updating }
        return !(completedInput.owner == input.owner && completedInput.source == input.source &&
                 completedInput.scene == input.scene && completedInput.style.sameContent(as: input.style))
    }
    private(set) var issue: String?
    private(set) var move: StudioPreviewCurrentMove?
    var frame: StudioPreviewStreamRenderer.Frame? { renderer.completedFrame }
    /// Called as each frame's GPU work is submitted: a layer drag publishes
    /// its next layer then (StudioPreviewLayerSelection.scrub).
    var started: (() -> Void)?
    init(renderer: StudioPreviewStreamRenderer) { self.renderer = renderer }
    /// A completed blit may report after another input/frame. An older retained
    /// frame (including after a newer render failed) cannot fail the latest view.
    func presentationFailed(frame failed: StudioPreviewStreamRenderer.Frame?) -> Bool {
        guard !updating, let failed, let current = frame, let completedInput, let input,
              completedInput == input, failed.owner == current.owner, failed.source == current.source,
              failed.generation == current.generation, failed.style == current.style else { return false }
        issue = "The completed preview could not be displayed."; return true
    }
    func cancel(clear: Bool = true) {
        ownerToken = UUID(); preparationToken = UUID(); input = nil; latest = nil; completedInput = nil; rendering = nil; preparing = false
        task?.cancel(); task = nil; renderer.cancel(clearFrame: clear)
        move = nil; updating = false; issue = nil
    }
    func request(source: StudioPreviewStreamSource, owner: StudioPreviewStreamRenderer.Owner, style: StudioPreviewStreamStyle,
                 scene: StudioPreviewStreamSceneKey, base: @escaping (MTLRenderCommandEncoder) -> Void,
                 overlays: @escaping (StudioPreviewCurrentMove?) -> (MTLRenderCommandEncoder) -> Void = { _ in { _ in } },
                 overlayBatches: ((StudioPreviewCurrentMove?) -> [StudioPreviewStreamOverlayBatch])? = nil,
                 changed: @escaping () -> Void, deliver: @escaping (StudioPreviewCurrentMove?) -> Void) {
        let next = Input(owner: owner, source: source.identity, style: style, scene: scene)
        guard next != input else { StudioPreviewMotionDiagnostics.note("request_unchanged"); return }
        StudioPreviewMotionDiagnostics.note(rendering == nil && !preparing ? "request_started" : "request_queued")
        let sameOwner = (input?.owner == owner && input?.source == source.identity) || (frame?.owner == owner && frame?.source == source.identity)
        if !sameOwner { cancel() }
        input = next
        latest = Request(input: next, source: source, base: base, overlays: overlays, overlayBatches: overlayBatches, changed: changed, deliver: deliver)
        updating = true; issue = nil; move = nil
        // Never replace the one submitted same-owner generation before it
        // finishes. Retain only one latest unsubmitted immutable request.
        if rendering == nil && !preparing { startLatest() }
    }
    private func startLatest() {
        guard rendering == nil, !preparing, let request = latest else { return }
        latest = nil; task?.cancel(); preparationToken = UUID()
        let preparation = preparationToken, owner = ownerToken
        // A whole layer has no current move to find: submit now. Each Task or
        // await here re-enters the main actor, which a busy main thread delays.
        guard request.input.style.fraction != nil else {
            task = nil
            submit(request, move: nil, owner: owner, started: CACurrentMediaTime())
            return
        }
        task = Task { [weak self] in
            guard let self, ownerToken == owner, preparationToken == preparation, !Task.isCancelled else { return }
            preparing = true
            let started = CACurrentMediaTime()
            do {
                let move = try await request.source.currentMove(top: request.input.style.top,
                    lowest: request.input.style.lowest, fraction: request.input.style.fraction)
                try Task.checkCancellation()
                guard ownerToken == owner, preparationToken == preparation else { return }
                preparing = false; task = nil
                submit(request, move: move, owner: owner, started: started)
            } catch is CancellationError {} catch {
                guard ownerToken == owner, preparationToken == preparation else { return }
                preparing = false; task = nil
                if input == request.input { updating = false; issue = error.localizedDescription; request.deliver(nil) }
                request.changed(); startLatest()
            }
        }
    }

    private func submit(_ request: Request, move: StudioPreviewCurrentMove?, owner: UUID, started: CFTimeInterval) {
        let generation = UUID(); rendering = generation
        self.started?()
        // This adapter already deduplicates complete Inputs. A → queued
        // B → A may coalesce B before submission, leaving renderer's
        // last key at A; every submitted adapter job needs its callback.
        renderer.request(source: request.source, owner: request.input.owner, style: request.input.style, force: true, scene: request.input.scene,
            base: request.base, overlays: request.overlays(move), overlayBatches: request.overlayBatches?(move), publish: { [weak self] frame in
                guard let self, ownerToken == owner, rendering == generation else { return }
                let stats = frame.statistics
                StudioPreviewMotionDiagnostics.frame(["plan": stats.planSeconds, "targets": stats.targetSeconds,
                    "resident": stats.residentSeconds, "gpu_wait": stats.awaitSeconds, "generation": stats.generationSeconds,
                    "commands_x1000": Double(stats.commands) / 1000, "overlay_commands_x1000": Double(stats.overlayCommands) / 1000,
                    "resident_frame_x1000": stats.residentFrame ? 0.001 : 0, "macro_x1000": stats.macroEnabled ? 0.001 : 0,
                    "slot_writes_x1000": Double(stats.slotWrites) / 1000,
                    "culled_x1000": stats.occlusionCulled ? 0.001 : 0, "accumulated_x1000": stats.accumulatedInstances > 0 ? 0.001 : 0,
                    "megapixels": Double(frame.style.width * frame.style.height) / 1_000_000])
                StudioPreviewMotionDiagnostics.rendered(seconds: CACurrentMediaTime() - started)
                StudioPreviewMotionDiagnostics.note(input == request.input ? "render_current" : "render_superseded")
                rendering = nil; completedInput = request.input
                if input == request.input {
                    latest = nil; updating = false; issue = nil; self.move = move; request.deliver(move)
                }
                // An older completed whole frame remains explicitly
                // Updating; it never supplies the latest move/text row.
                request.changed(); startLatest()
            }, fail: { [weak self] error in
                guard let self, ownerToken == owner, rendering == generation else { return }
                rendering = nil
                if input == request.input {
                    latest = nil; updating = false; issue = error.localizedDescription; request.deliver(nil)
                }
                request.changed(); startLatest()
            })
    }
}

/// The preview while the camera moves. A full-height result is tens of
/// millions of triangles; at full resolution with 4x multisampling the iPad
/// draws it at about ten frames a second. During a camera gesture frames are
/// drawn at half the resolution in each direction (every path is still drawn)
/// and scaled to the screen; a full-quality frame replaces them as soon as the
/// camera has rested for `hold` seconds.
enum StudioPreviewMotion {
    static let hold: Double = 0.15
    /// With fingers still down, the camera counts as resting this long after
    /// its last movement.
    static let heldLimit: Double = 0.5
    /// 0.75 (owner's choice, 2026-11-01): full beads at three-quarter size
    /// while moving, made fast by occlusion culling; 0.5 was a visible switch.
    static let scale: Double = 0.75

    static func renderSize(width: Int, height: Int, moving: Bool) -> (width: Int, height: Int) {
        guard moving else { return (width, height) }
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    enum Presentation: Equatable { case copy, scale, wait }
    /// A frame at the drawable's size is copied; a smaller frame of the same
    /// shape (a moving frame) is scaled up; anything else keeps the image shown
    /// until a matching frame arrives, so a resize never crops or stretches.
    static func presentation(frame: (width: Int, height: Int), drawable: (width: Int, height: Int)) -> Presentation {
        if frame == drawable { return .copy }
        guard frame.width > 0, frame.height > 0, drawable.width > 0, drawable.height > 0,
              frame.width < drawable.width, frame.height < drawable.height else { return .wait }
        let shown = Double(frame.width) / Double(frame.height), screen = Double(drawable.width) / Double(drawable.height)
        return abs(shown - screen) / screen < 0.01 ? .scale : .wait
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct UpscaleOut { float4 position [[position]]; float2 uv; };
    vertex UpscaleOut preview_upscale_vertex(uint id [[vertex_id]]) {
        float2 uv = float2((id << 1) & 2, id & 2);
        UpscaleOut out; out.position = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); out.uv = uv; return out;
    }
    fragment float4 preview_upscale_fragment(UpscaleOut in [[stage_in]], texture2d<float> frame [[texture(0)]]) {
        constexpr sampler linear(filter::linear, address::clamp_to_edge);
        return frame.sample(linear, in.uv);
    }
    """
}
