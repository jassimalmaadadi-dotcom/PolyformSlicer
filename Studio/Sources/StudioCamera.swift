import AVFoundation
import SwiftUI
import os
import UIKit

struct StudioCameraSession: Decodable, Sendable {
    let session_id: UUID
    let printer_id: String
    let state: String
}

struct StudioCameraFrame: Sendable {
    let sessionID: UUID
    let printerID: String
    let sequence: UInt64
    let ageMilliseconds: Int
    let jpeg: Data
}

/// `staleFrame`: a valid frame that arrived too old to show (a slow relay).
/// It is skipped; only the watchdog ends a session that stops advancing.
enum StudioCameraError: Error, Equatable { case waiting, unavailable, changedSource, invalidFrame, staleFrame }

/// Route selection never starts a connection or grants an automatic retry.
/// Prefer the companion's single shared source when it is ready.
enum StudioCameraRoute: Equatable {
    case companion, direct, unavailable

    static func select(companionReady: Bool, localReady: Bool, fixture: Bool = false) -> Self {
        if fixture || companionReady { return .companion }
        return localReady ? .direct : .unavailable
    }
}

/// The owner's camera choice outlives a connection. If the camera was on when
/// they last chose (Play on, Stop off), it starts again by itself as soon as a
/// connection can carry it: once per camera source (printer session or Mac
/// session) and foreground visit. A failure in that try is not retried by
/// itself; the next source (a reconnect) or visit gets one new try. Pure.
enum StudioCameraAutoPlay {
    static func shouldStart(wantsLive: Bool, source: String?, alreadyStarted: String?, playersIdle: Bool,
                            foreground: Bool, checkBusy: Bool) -> Bool {
        guard wantsLive, let source, source != alreadyStarted else { return false }
        return playersIdle && foreground && !checkBusy
    }
}

/// What the camera's light button shows on the iPad's own printer connection:
/// from the tap on, the state the owner asked for (while the command is
/// sending and once the printer answered), until a report shows the light.
enum StudioCameraLightPresentation {
    static func state(reported: Bool, outcome: StudioPrintControlOutcome?) -> (isOn: Bool, sending: Bool) {
        guard let outcome, case .chamberLight(let requested) = outcome.action else { return (reported, false) }
        switch outcome.phase {
        case .sending: return (requested, true)
        case .answered where outcome.reportedAt == nil: return (requested, false)
        default: return (reported, false)
        }
    }
}

/// Inactive overlays keep the existing lease; only actual background stops it.
enum StudioCameraScenePolicy {
    static func shouldStop(_ phase: ScenePhase) -> Bool {
        switch phase {
        case .active, .inactive: return false
        case .background: return true
        @unknown default: return true
        }
    }
}

enum StudioAwayCameraPolicy {
    static let playbackSeconds: TimeInterval = 300
    static let playbackLimit: Duration = .seconds(playbackSeconds)
}

@MainActor enum StudioPhoneCameraMetrics {
    private static let logger = Logger(subsystem: "org.polyform.Studio", category: "phone-away-camera-timing")
    static let nominalFramesPerSecond = 15

    static func firstPicture(seconds: TimeInterval, transport: String) {
        logger.info("Watch to first decoded picture h264=\(transport, privacy: .public) seconds=\(seconds, privacy: .public)")
    }

    static func observe(_ layer: AVSampleBufferDisplayLayer, transport: String,
                        dimensions: @escaping @MainActor () -> CGSize?) -> Task<Void, Never> {
        Task { @MainActor [weak layer] in
            var previous: (count: Int, uptime: TimeInterval, fullscreen: Bool)?
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let layer else { return }
                guard let host = layer.superlayer?.delegate as? StudioSampleLayerView.Host,
                      let size = dimensions(), size.width > 0, size.height > 0,
                      let stats = await layer.sampleBufferRenderer.videoPerformanceMetrics,
                      !Task.isCancelled, layer.superlayer?.delegate === host else {
                    previous = nil
                    continue
                }
                let fullscreen = host.fullScreen
                let now = ProcessInfo.processInfo.systemUptime
                let shown = stats.totalNumberOfFrames - stats.numberOfDroppedFrames
                defer { previous = (shown, now, fullscreen) }
                guard let previous, previous.fullscreen == fullscreen,
                      now > previous.uptime, shown >= previous.count else { continue }
                let fps = Double(shown - previous.count) / (now - previous.uptime)
                let surface = fullscreen ? "fullscreen" : "inline"
                logger.info("Displayed H.264 h264=\(transport, privacy: .public) view=\(surface, privacy: .public) width=\(Int(size.width), privacy: .public) height=\(Int(size.height), privacy: .public) fps=\(fps, privacy: .public)")
            }
        }
    }
}

/// A view-only media lease. It never submits a printer command, alters pairing,
/// or recovers a print. A stopped/replaced session cannot repopulate the image.
@MainActor final class StudioCameraStore: ObservableObject {
    enum Phase: Equatable { case stopped, connecting, live, stopping, unavailable }
    enum Request: Equatable { case live, awayLive, awayStill }
    @Published private(set) var phase: Phase = .stopped
    @Published private(set) var image: UIImage?
    @Published private(set) var message: String?
    @Published private(set) var awayStill: UIImage?
    @Published private(set) var capturingAwayStill = false
    @Published private(set) var awayLivePaused = false
    private var awayTimer: Task<Void, Never>?
    private var task: Task<Void, Never>?
    private var retiredTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var generation = UUID()
    private var sequence: UInt64?
    private var lastAdvance: TimeInterval?
    private let uptime: () -> TimeInterval
    private let waitForWatchdogTick: @MainActor () async throws -> Void
    private let nativePlayer: StudioH264CameraPlayer
    @Published private(set) var usesNativeVideo = false
    var videoLayer: AVSampleBufferDisplayLayer? { usesNativeVideo ? nativePlayer.layer : nil }
    /// Playback begins only from an explicit Play action.
    var stoppedByOwner = true

    init(uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         nativePlayer: StudioH264CameraPlayer? = nil,
         waitForWatchdogTick: @escaping @MainActor () async throws -> Void = {
             try await Task.sleep(for: .milliseconds(200))
         }) {
        self.uptime = uptime; self.nativePlayer = nativePlayer ?? StudioH264CameraPlayer(clock: uptime)
        self.waitForWatchdogTick = waitForWatchdogTick
    }
    deinit { task?.cancel(); watchdog?.cancel(); awayTimer?.cancel() }

    func start(api: any StudioControllerAPI, controllerID: UUID, controllerSession: UUID, printerID: String,
               nativeVideo: Bool = false, request: Request = .live, measurePhone: Bool = false,
               retryFirstPictureWhile: (() -> Bool)? = nil) {
        guard task == nil, phase != .stopping else { return }
        stop(preservingAwayPreview: request != .live)
        stoppedByOwner = false
        capturingAwayStill = request == .awayStill
        if request == .awayLive { awayLivePaused = false }
        phase = .connecting
        let epoch = generation
        let retiring = retiredTask
        if request == .awayLive {
            limitAwayPlayback(api: api, controllerID: controllerID, session: controllerSession,
                              printerID: printerID, generation: epoch)
        }
        if nativeVideo && request != .awayStill {
            usesNativeVideo = true
            let player = nativePlayer
            let retry = request == .awayLive ? retryFirstPictureWhile : nil
            let watchStarted = retry == nil ? nil : uptime()
            task = Task { [weak self] in
                await retiring?.value
                for attempt in 0..<2 {
                    guard !Task.isCancelled, self?.generation == epoch else { return }
                    guard let stream = player.start(api: api, controller: controllerID, session: controllerSession, printer: printerID,
                        measurePhoneAway: measurePhone && request == .awayLive, watchStartedAt: watchStarted,
                        canRetryFirstPicture: attempt == 0 && retry != nil, update: { [weak self] state, message in
                            guard let self, self.generation == epoch else { return }
                            self.message = message
                            switch state {
                            case .connecting: self.phase = .connecting
                            case .live: self.phase = .live
                            case .stopping: self.phase = .stopping
                            case .stopped: self.phase = .stopped
                            case .unavailable: self.phase = .unavailable
                            }
                        }) else {
                        if let self, self.generation == epoch {
                            self.task = nil; self.phase = .unavailable; self.message = "Camera is still closing. Tap Play again."
                        }
                        return
                    }
                    let outcome = await withTaskCancellationHandler { await stream.value } onCancel: { stream.cancel() }
                    guard case .retryFirstPicture = outcome else { break }
                    if retry?() != true {
                        guard let self, self.generation == epoch else { return }
                        self.phase = .unavailable; self.message = "Camera unavailable. Check the connection and tap Play."
                        break
                    }
                }
                if let self, self.generation == epoch { self.task = nil }
            }
            return
        }
        usesNativeVideo = false
        let started = uptime(), waitForWatchdogTick = self.waitForWatchdogTick
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await waitForWatchdogTick() } catch { return }
                guard !Task.isCancelled, let self, self.generation == epoch else { return }
                let now = self.uptime(), last = self.lastAdvance ?? started
                if now < last || now - last > (self.lastAdvance == nil ? 15 : 3) {
                    self.image = nil; self.phase = .stopping
                    self.message = "The camera stopped updating."
                    self.task?.cancel()
                    return
                }
            }
        }
        task = Task { [weak self] in
            var viewer: StudioCameraSession?
            var gotStill = false
            do {
                // Finish the old lease before opening another: a delayed Stop
                // must never release a new viewer returned by the same server.
                await retiring?.value
                try Task.checkCancellation()
                let opened = try await api.startCamera(controllerID: controllerID, sessionID: controllerSession, printerID: printerID)
                viewer = opened
                guard !Task.isCancelled, self?.generation == epoch,
                      opened.printer_id == printerID, ["awaiting_frame", "available"].contains(opened.state) else {
                    throw StudioCameraError.changedSource
                }
                while !Task.isCancelled, self?.generation == epoch {
                    // Faster GETs retransmit identical pixels and exhaust the
                    // remote relay's admission budget. The producer is 1 fps.
                    do {
                        let frame = try await api.cameraFrame(sessionID: opened.session_id)
                        try Task.checkCancellation()
                        guard self?.generation == epoch else { break }
                        // Decode off the main thread, ready to draw.
                        let jpeg = frame.jpeg
                        let prepared = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                            guard jpeg.count <= 524_288, let image = UIImage(data: jpeg) else { return nil }
                            return await image.byPreparingForDisplay() ?? image
                        }.value
                        try Task.checkCancellation()
                        guard let self, self.generation == epoch else { break }
                        let received = try self.accept(frame, session: opened, prepared: prepared)
                        if received && request == .awayStill {
                            self.awayStill = self.image
                            gotStill = true
                            break
                        }
                    } catch StudioCameraError.waiting {
                        guard !Task.isCancelled, let self, self.generation == epoch else { throw CancellationError() }
                        self.image = nil; self.phase = .connecting
                        self.message = "Waiting for a fresh camera frame…"
                    } catch StudioCameraError.staleFrame {
                        // One late frame is skipped, not the end of the session.
                        guard !Task.isCancelled, self?.generation == epoch else { throw CancellationError() }
                        // Keep the same bounded cadence for late frames.
                    }
                    guard let now = self?.uptime(), self?.generation == epoch else { break }
                    let advance = self?.lastAdvance
                    guard now >= started, now - (advance ?? started) <= (advance == nil ? 15 : 4) else {
                        throw StudioCameraError.unavailable
                    }
                    try await Task.sleep(for: .seconds(1))
                }
            } catch {
                if let self, self.generation == epoch, !Task.isCancelled {
                    self.image = nil; self.phase = .unavailable
                    self.message = (error as? StudioCameraError) == .changedSource
                        ? "The camera source changed. Connect to the selected printer again."
                        : "Camera unavailable. Check the connection and try again."
                }
            }
            if let self, self.generation == epoch { self.watchdog?.cancel(); self.watchdog = nil }
            if let viewer {
                if let self, self.generation == epoch { self.phase = .stopping }
                // Unstructured cleanup is intentionally not cancelled with the
                // old reader. A new start still awaits this task's completion.
                let cleanup = Task { try? await api.stopCamera(sessionID: viewer.session_id) }
                await cleanup.value
            }
            if let self, self.generation == epoch {
                self.task = nil
                self.capturingAwayStill = false
                if request == .awayStill { self.image = nil }
                self.phase = gotStill ? .stopped : .unavailable
            }
        }
    }

    private func limitAwayPlayback(api: any StudioControllerAPI, controllerID: UUID, session: UUID,
                                   printerID: String, generation epoch: UUID) {
        awayTimer = Task { [weak self] in
            do { try await Task.sleep(for: StudioAwayCameraPolicy.playbackLimit) } catch { return }
            guard let self, self.generation == epoch, self.phase == .live || self.phase == .connecting else { return }
            self.awayTimer = nil
            let still = self.image
            let closing = self.stop(preservingAwayPreview: true)
            self.awayLivePaused = true
            if let still { self.awayStill = still }
            let closedGeneration = self.generation
            await closing?.value
            guard self.generation == closedGeneration, self.awayLivePaused, self.phase == .stopped,
                  still == nil else { return }
            // Native H.264 renders directly into its display layer. Fetch one
            // fresh still only after the video connection has closed.
            self.start(api: api, controllerID: controllerID, controllerSession: session,
                       printerID: printerID, request: .awayStill)
        }
    }

    @discardableResult func stop(preservingAwayPreview: Bool = false) -> Task<Void, Never>? {
        stoppedByOwner = true
        awayTimer?.cancel(); awayTimer = nil
        if !preservingAwayPreview { awayStill = nil; awayLivePaused = false }
        capturingAwayStill = false
        // Concurrent callers share the same full cleanup and finalization.
        if task == nil, phase == .stopping, let retiredTask { return retiredTask }
        let retiring = task ?? retiredTask
        let nativeCleanup = nativePlayer.stop()
        generation = UUID(); task?.cancel(); watchdog?.cancel(); watchdog = nil
        task = nil
        image = nil; sequence = nil; lastAdvance = nil; message = nil; usesNativeVideo = false
        guard retiring != nil || nativeCleanup != nil else { phase = .stopped; return nil }
        let epoch = generation
        let closing = Task<Void, Never> { [weak self] in
            await retiring?.value; await nativeCleanup?.value
            guard let self, self.generation == epoch else { return }
            self.retiredTask = nil; self.phase = .stopped
        }
        retiredTask = closing; phase = .stopping
        return closing
    }

    /// Wait for the existing lease to close before an exclusive access check.
    func stopAndWait() async {
        let closing = stop()
        await closing?.value
    }

    /// True when the frame is new and is now shown. `prepared` is the same
    /// JPEG already decoded off the main thread.
    @discardableResult
    func accept(_ frame: StudioCameraFrame, session: StudioCameraSession, prepared: UIImage? = nil) throws -> Bool {
        guard frame.sessionID == session.session_id, frame.printerID == session.printer_id,
              frame.sequence > 0, (0...2500).contains(frame.ageMilliseconds),
              !frame.jpeg.isEmpty, frame.jpeg.count <= 524_288 else { throw StudioCameraError.invalidFrame }
        if let sequence {
            guard frame.sequence >= sequence else { throw StudioCameraError.invalidFrame }
            if frame.sequence == sequence { return false } // A repeated frame does not refresh liveness.
        }
        guard let decoded = prepared ?? UIImage(data: frame.jpeg), decoded.size.width > 0, decoded.size.height > 0,
              decoded.size.width <= 1920, decoded.size.height <= 1080 else { throw StudioCameraError.invalidFrame }
        sequence = frame.sequence; lastAdvance = uptime() - Double(frame.ageMilliseconds) / 1000
        image = decoded; message = nil
        if !capturingAwayStill { phase = .live }
        return true
    }
}

struct StudioAwayCameraTile: View {
    @ObservedObject var companion: StudioCameraStore
    @ObservedObject var direct: StudioLANCameraPlayer
    let usesDirect: Bool
    let source: String?
    let loadInitialStill: Bool
    let startingLive: Bool
    let liveVideo: () -> AnyView
    let refresh: () -> Void
    let watch: () -> Void
    let close: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.studioCameraCornerRadius) private var cornerRadius
    @Environment(\.studioPhoneCameraInline) private var phoneInline

    private var hasStill: Bool { usesDirect ? direct.awayStillAvailable : companion.awayStill != nil }
    private var paused: Bool { usesDirect ? direct.awayLivePaused : companion.awayLivePaused }
    private var refreshing: Bool { usesDirect ? direct.capturingAwayStill : companion.capturingAwayStill }
    private var closing: Bool { usesDirect ? direct.phase == .stopping : companion.phase == .stopping }
    private var unavailable: Bool { usesDirect ? direct.phase == .unavailable : companion.phase == .unavailable }
    private var showingVideo: Bool {
        guard !refreshing else { return false }
        if usesDirect { return direct.phase == .live || direct.phase == .connecting }
        return companion.phase == .live || companion.phase == .connecting
    }

    private struct InitialStillTrigger: Equatable {
        let source: String?
        let ready: Bool
    }

    private var initialStill: InitialStillTrigger {
        InitialStillTrigger(source: source,
                            ready: loadInitialStill && !startingLive && scenePhase == .active && !hasStill && !showingVideo &&
                            !refreshing && !closing && !unavailable && !paused)
    }

    var body: some View {
        let trigger = initialStill
        // Keep a stable container. Applying onDisappear to a Group would
        // close the stream when its still and video children swap places.
        VStack(spacing: 0) {
            if phoneInline && usesDirect {
                // The still, connecting and live states share one inline layer
                // host. A view transition must never move the display layer.
                Rectangle().fill(.black).aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        StudioSampleLayerView(layer: direct.layer)
                            .accessibilityIdentifier("device.camera.direct.image")
                            .accessibilityHidden(!hasStill && direct.phase != .live)
                    }
                    .overlay {
                        if showingVideo {
                            liveVideo().environment(\.studioPhoneAwayPictureHosted, true)
                        } else {
                            stillTile
                        }
                    }
            } else if showingVideo {
                liveVideo()
            } else {
                stillTile
            }
        }
        .task(id: trigger) {
            guard trigger.ready, trigger.source != nil else { return }
            refresh()
        }
        .onDisappear(perform: close)
    }

    private var stillTile: some View {
        Rectangle().fill(phoneInline && usesDirect && hasStill ? Color.clear : StudioColor.raised)
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if usesDirect && phoneInline {
                    if !hasStill { placeholder }
                } else if usesDirect {
                    // Give the decoder a display host before waiting for its
                    // first picture. Mask it until the one-shot capture ends.
                    StudioSampleLayerView(layer: direct.layer)
                        .overlay { if !hasStill { placeholder } }
                        .accessibilityHidden(!hasStill)
                } else if let image = companion.awayStill {
                    Image(uiImage: image).resizable().scaledToFit()
                        .accessibilityLabel("Still image from the printer camera")
                } else {
                    placeholder
                }
            }
            .overlay(alignment: .topLeading) { statusBadge }
            .overlay(alignment: .bottom) { actions.padding(StudioSpace.x12) }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius ?? StudioRadius.panel))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("device.camera.away")
    }

    private var placeholder: some View {
        StudioColor.raised.overlay {
            Image(systemName: "camera")
                .font(.title2).foregroundStyle(StudioColor.textSecondary)
        }
        .accessibilityHidden(true)
    }

    private var badge: String {
        if phoneInline && startingLive { return "Connecting…" }
        if refreshing { return "Refreshing…" }
        if paused { return "Live paused" }
        if hasStill { return "Still image" }
        return unavailable ? "Camera unavailable" : phoneInline ? "Preview" : "Camera"
    }

    @ViewBuilder private var statusBadge: some View {
        let label = Text(badge).font(.caption.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
            .background(Color.black.opacity(0.72), in: Capsule())
            .padding(StudioSpace.x12)
        if phoneInline {
            label
                .accessibilityLabel("Camera")
                .accessibilityValue("Open")
                .accessibilityHint(badge)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("phone.section.camera")
                .preference(key: StudioPhoneCameraHasSetupHeading.self, value: true)
        } else {
            label
        }
    }

    private var actions: some View {
        HStack(spacing: StudioSpace.x8) {
            Button(action: refresh) {
                Image(systemName: "arrow.clockwise")
                    .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                    .background(.black.opacity(0.72), in: Capsule())
                    .foregroundStyle(.white)
            }
            .accessibilityLabel("Refresh still image")
            .accessibilityIdentifier("device.camera.refreshStill")
            .disabled(refreshing || closing || startingLive)

            Button(action: watch) {
                Label(paused ? "Keep watching" : "Watch live", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.studioPrimary)
            .accessibilityIdentifier("device.camera.watchLive")
            .disabled(startingLive || (closing && !refreshing))
        }
    }
}

struct StudioCameraView: View {
    @ObservedObject var camera: StudioCameraStore
    let available: Bool
    let play: () -> Void
    /// Timelapse / Recording open the printer's storage (the desktop opens its media browser there).
    var openTimelapse: (() -> Void)? = nil
    var openRecording: (() -> Void)? = nil
    var light: StudioCameraLightControl? = nil
    /// Full screen view (lan-camera.md §1); the button stays hidden until it exists.
    var onFullScreen: (() -> Void)? = nil
    /// "Set up" when the camera isn't available (it works through the Mac).
    var onSetup: (() -> Void)? = nil
    /// The owner tapped Stop: their choice to keep the camera off. Leaving the
    /// page or the background stop the camera without calling this.
    var onOwnerStop: (() -> Void)? = nil
    /// False on the Device page, which keeps the camera playing across its pages and
    /// stops it itself when the workspace goes away (so switching pages never restarts it).
    var stopsOnDisappear = true
    var preservesAwayPreview = false
    /// The hairline above the section (left out when it is the first in its column).
    var divider = false
    /// The Device overview supplies its own surface container.
    var onSurface = false
    /// Device overview: image and controls share one 16:9 presentation.
    var hero = false
    @Environment(\.scenePhase) private var scenePhase

    private var running: Bool { camera.phase == .live || camera.phase == .connecting }
    /// Why Play / Stop can't be tapped right now (nil when it can).
    private var playReason: String? {
        if camera.phase == .stopping { return "Wait for the camera to stop." }
        if !available && camera.phase == .stopped { return "Set up a camera connection first." }
        return nil
    }
    /// Nothing to show and nothing to start: one short row instead of a black box.
    private var unavailableRow: Bool { !available && camera.image == nil && (camera.phase == .stopped || camera.phase == .unavailable) }

    var body: some View {
        VStack(spacing: 0) {
            if hero {
                heroVideo
            } else {
                standardCamera
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.camera.availability")
        // Viewing starts only with Play. Navigation, reconnecting and returning
        // from the background must never consume another camera session.
        .onDisappear { if stopsOnDisappear { camera.stop() } }
        .onChange(of: scenePhase) { _, phase in if StudioCameraScenePolicy.shouldStop(phase) { camera.stop() } }
        .onChange(of: available) { _, ready in if !ready { camera.stop() } }
    }

    private var standardCamera: some View {
        StudioDeviceSection(divider: divider, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                header
                if unavailableRow {
                    HStack(spacing: StudioSpace.x12) {
                        StudioSymbol("video.slash", size: 18, color: StudioColor.textMuted).accessibilityHidden(true)
                        Text(camera.message ?? "Set up a camera connection to see the live view.")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: StudioSpace.x8)
                        if let onSetup {
                            Button("Set up", action: onSetup)
                                .buttonStyle(.studioSecondary)
                                .accessibilityIdentifier("device.camera.setup")
                        }
                    }
                    .padding(.bottom, StudioSpace.x8)
                } else {
                    video
                }
            }
        }
    }

    private var heroVideo: some View {
        StudioCameraHero(live: camera.phase == .live, connecting: camera.phase == .connecting,
                         stopping: camera.phase == .stopping, unavailable: !available || camera.phase == .unavailable,
                         message: camera.message, imageIdentifier: "device.camera.image",
                         play: { camera.stoppedByOwner = false; play() },
                         stop: { onOwnerStop?(); camera.stop(preservingAwayPreview: preservesAwayPreview) }, onSetup: onSetup,
                         onFullScreen: onFullScreen, openTimelapse: openTimelapse, openRecording: openRecording, light: light) {
            if let layer = camera.videoLayer {
                StudioSampleLayerView(layer: layer)
            } else if let image = camera.image {
                Image(uiImage: image).resizable().scaledToFit()
                    .accessibilityLabel("Printer camera image")
            }
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: StudioSpace.x8) { cameraTitle; Spacer(minLength: StudioSpace.x8); headerActions }
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                cameraTitle
                HStack(spacing: StudioSpace.x8) { headerActions; Spacer(minLength: 0) }
            }
        }
        .frame(minHeight: StudioSize.minimumTarget)
        .background(onSurface ? StudioColor.surface : StudioColor.window)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.camera.header")
    }

    private var cameraTitle: some View {
        Text("Camera").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
            .accessibilityAddTraits(.isHeader).fixedSize()
    }

    @ViewBuilder private var headerActions: some View {
        if let openTimelapse { textButton("Timelapse", id: "device.camera.timelapse", action: openTimelapse) }
        if let openRecording { textButton("Recording", id: "device.camera.recording", action: openRecording) }
        Button {
            if running { onOwnerStop?(); camera.stoppedByOwner = true; camera.stop() } else { camera.stoppedByOwner = false; play() }
        } label: {
            if camera.phase == .stopping {
                Text("Stopping…").studioFont(.footnote).frame(minHeight: StudioSize.minimumTarget)
            } else {
                Label(running ? "Stop" : "Play", systemImage: running ? "video.slash" : "play.fill")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textPrimary)
                    .padding(.horizontal, StudioSpace.x12)
                    .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
            }
        }
        .help(playReason ?? (running ? "Stop camera" : "Play camera"))
        .buttonStyle(StudioPressStyle(fill: .clear))
        .accessibilityLabel(camera.phase == .stopping ? "Stopping camera" : running ? "Stop camera" : "Play camera")
        .accessibilityIdentifier("device.camera.play")
        .studioDisabledReason(playReason)
        .fixedSize(horizontal: true, vertical: false)
        if let onFullScreen {
            StudioIconButton("Full screen", symbol: "arrow.up.left.and.arrow.down.right",
                             identifier: "device.camera.fullScreen", action: onFullScreen)
        }
    }

    private func textButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .padding(.horizontal, StudioSpace.x12).frame(minHeight: StudioSize.minimumTarget)
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: .clear))
        .accessibilityIdentifier(id)
    }

    private var video: some View {
        ZStack(alignment: .topLeading) {
            Rectangle().fill(Color.black)
            if let layer = camera.videoLayer {
                StudioSampleLayerView(layer: layer)
            } else if let image = camera.image {
                Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Printer camera image")
            } else {
                VStack(spacing: StudioSpace.x8) {
                    if camera.phase == .connecting || camera.phase == .stopping { StudioCameraWaitingSymbol(tint: .white) }
                    else { Image(systemName: "video.slash").font(.title2) }
                    Text(camera.message ?? (camera.phase == .stopping ? "Stopping camera…" : available ? "Tap Play to view your printer." : "Camera connection is not ready."))
                        .studioFont(.footnote).multilineTextAlignment(.center)
                }
                .foregroundStyle(.white).padding(StudioSpace.x16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if camera.phase == .live {
                HStack(spacing: StudioSpace.x8) {
                    Circle().fill(StudioColor.liveDot).frame(width: 8, height: 8)
                    Text("Live").studioFont(.caption, weight: .semibold)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x4)
                .background(Color.black.opacity(0.55), in: Capsule())
                .padding(StudioSpace.x16)
                .accessibilityElement(children: .combine)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        // Large rounded corners (calm spec).
        .clipShape(RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
        .accessibilityIdentifier("device.camera.image")
    }
}

/// Presentation only: the existing route's player owns all start/stop and
/// availability decisions. A single image host stays mounted through phases.
/// The chamber light beside the camera, where Bambu Handy keeps it. Device
/// supplies it only when the printer reports its light, and `toggle` uses the
/// same one-tap send as Controls › Chamber light.
struct StudioCameraLightControl {
    let isOn: Bool
    let busy: Bool
    let reason: String?
    /// While busy, `isOn` is already the state the owner asked for.
    var showsRequestedState = false
    let toggle: () -> Void
}

/// The camera sits in a tile of its own (the Device board): nothing overlaps its lower part, so
/// the "camera is off" message is centred in the whole tile.
private struct StudioCameraOwnTileKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var studioCameraOwnTile: Bool {
        get { self[StudioCameraOwnTileKey.self] }
        set { self[StudioCameraOwnTileKey.self] = newValue }
    }
}

/// The picture's corner radius; nil keeps the panel radius (the iPad).
private struct StudioCameraCornerRadiusKey: EnvironmentKey { static let defaultValue: CGFloat? = nil }
extension EnvironmentValues {
    var studioCameraCornerRadius: CGFloat? {
        get { self[StudioCameraCornerRadiusKey.self] }
        set { self[StudioCameraCornerRadiusKey.self] = newValue }
    }
}

private struct StudioPhoneCameraInlineKey: EnvironmentKey { static let defaultValue = false }
private struct StudioPhoneAwayPictureHostedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var studioPhoneCameraInline: Bool {
        get { self[StudioPhoneCameraInlineKey.self] }
        set { self[StudioPhoneCameraInlineKey.self] = newValue }
    }

    var studioPhoneAwayPictureHosted: Bool {
        get { self[StudioPhoneAwayPictureHostedKey.self] }
        set { self[StudioPhoneAwayPictureHostedKey.self] = newValue }
    }
}

struct StudioPhoneCameraHasSetupHeading: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct StudioCameraHero<ImageContent: View>: View {
    let live: Bool
    let connecting: Bool
    let stopping: Bool
    let unavailable: Bool
    let message: String?
    let imageIdentifier: String
    let play: () -> Void
    let stop: () -> Void
    var onSetup: (() -> Void)? = nil
    var onFullScreen: (() -> Void)? = nil
    var openTimelapse: (() -> Void)? = nil
    var openRecording: (() -> Void)? = nil
    var light: StudioCameraLightControl? = nil
    /// When unavailable: offer this retry (Play) instead of setup. The route
    /// exists; only this attempt failed.
    var retryTitle: String? = nil
    /// The connection that carries the camera is still coming up: one status
    /// line with a spinner and nothing to tap, never a separate setup step.
    var waitingTitle: String? = nil
    /// Replaces LIVE while the picture shows but a new session is getting back to live.
    var liveNote: String? = nil
    @ViewBuilder var image: () -> ImageContent
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.studioCameraOwnTile) private var ownTile
    @Environment(\.studioPhoneCameraInline) private var phoneInline
    @Environment(\.studioPhoneAwayPictureHosted) private var pictureHosted
    /// The phone's camera card rounds the picture with the card itself.
    @Environment(\.studioCameraCornerRadius) private var cornerRadius
    @ScaledMetric(relativeTo: .body) private var placeholderDetailHeight: CGFloat = 128

    private var waitingForConnection: Bool { waitingTitle != nil && !live && !connecting && !stopping }
    private var waiting: Bool { connecting || stopping || waitingForConnection }
    private var canRetry: Bool { unavailable && retryTitle != nil }
    private var placeholderTitle: String {
        if stopping { return "Stopping camera…" }
        if connecting { return "Connecting to the camera…" }
        if waitingForConnection, let waitingTitle { return waitingTitle }
        return unavailable ? "Camera unavailable" : "Camera is off"
    }

    private var placeholderFill: RadialGradient {
        RadialGradient(colors: [StudioColor.surfaceHeader, StudioColor.raised],
                       center: .center, startRadius: 0, endRadius: 520)
    }

    var body: some View {
        if phoneInline, unavailable, !waiting, !live, !canRetry, message == nil, let onSetup {
            compactSetup(onSetup)
                .preference(key: StudioPhoneCameraHasSetupHeading.self, value: true)
        } else {
            video
        }
    }

    private var setupHeading: some View {
        Text("Camera").font(.headline).foregroundStyle(StudioColor.textPrimary)
            .accessibilityAddTraits(.isHeader).accessibilityValue("Open")
            .accessibilityIdentifier("phone.section.camera")
    }

    private func setupButton(_ action: @escaping () -> Void) -> some View {
        Button("Set up", action: action).buttonStyle(.studioSecondary)
            .accessibilityLabel("Set up camera").accessibilityIdentifier("device.camera.setup")
    }

    private func compactSetup(_ action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            HStack(spacing: StudioSpace.x8) {
                setupHeading
                if !dynamicTypeSize.isAccessibilitySize { setupButton(action) }
                Spacer(minLength: 0)
                controls
            }
            if dynamicTypeSize.isAccessibilitySize { setupButton(action) }
        }
        .padding(.horizontal, StudioSpace.x12)
        .padding(.vertical, StudioSpace.x8)
        .frame(minHeight: 64)
        .background(StudioColor.raised)
        .accessibilityElement(children: .contain)
    }

    private var video: some View {
        Rectangle().fill(live ? AnyShapeStyle(pictureHosted ? Color.clear : .black)
                         : AnyShapeStyle(placeholderFill))
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if pictureHosted {
                    Color.clear.accessibilityHidden(true)
                } else if phoneInline {
                    // Keep the UIKit video host at full opacity while the decoder
                    // becomes ready. Cover the connecting image in SwiftUI.
                    image().frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityHidden(!live).accessibilityIdentifier(imageIdentifier)
                    if !live { Rectangle().fill(placeholderFill).allowsHitTesting(false).accessibilityHidden(true) }
                } else {
                    image().frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(live ? 1 : 0).accessibilityHidden(!live)
                        .accessibilityIdentifier(imageIdentifier)
                }
            }
            .overlay {
                // The whole off picture turns the camera on, not just its button.
                if !live, !waiting, !unavailable || canRetry {
                    Color.clear.contentShape(Rectangle()).onTapGesture(perform: play).accessibilityHidden(true)
                }
            }
            .overlay {
                if !live {
                    GeometryReader { geometry in
                        // In a tile of its own the message is centred: the buttons only take a corner.
                        let top = ownTile ? StudioSpace.x16 : StudioSize.minimumTarget + StudioSpace.x16
                        // The overview places its normal-size job summary over
                        // the image bottom. At accessibility sizes it moves below.
                        let bottom = ownTile || dynamicTypeSize.isAccessibilitySize ? StudioSpace.x16
                            : min(CGFloat(150), geometry.size.height * 0.4)
                        let height = max(1, geometry.size.height - top - bottom)
                        let detailHeight = placeholderDetailHeight * (message == nil ? 1 : 1.5)
                        // Only one action exists in the view tree. A compact
                        // placeholder keeps it clear when text or chrome needs room.
                        placeholder(showDetail: height >= detailHeight)
                            .padding(.horizontal, StudioSpace.x20)
                            .frame(width: geometry.size.width, height: height)
                            .position(x: geometry.size.width / 2, y: top + height / 2)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if live {
                    HStack(spacing: StudioSpace.x8) {
                        Circle().fill(liveNote == nil ? StudioColor.liveDot : StudioColor.warning).frame(width: 8, height: 8)
                        Text(liveNote ?? "LIVE").font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
                    .background(Color.black.opacity(0.65), in: Capsule())
                    .padding(StudioSpace.x12)
                    .accessibilityElement(children: .ignore).accessibilityLabel(liveNote ?? "Camera live")
                    .accessibilityIdentifier("device.camera.live")
                }
            }
            .overlay(alignment: .topTrailing) { controls.padding(StudioSpace.x8) }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius ?? StudioRadius.panel, style: .continuous))
            .accessibilityElement(children: .contain)
    }

    private func placeholder(showDetail: Bool) -> some View {
        VStack(spacing: StudioSpace.x8) {
            if showDetail {
                if waiting { StudioCameraWaitingSymbol(tint: StudioColor.textSecondary) }
                else {
                    StudioSymbol("video.slash", size: 24, color: StudioColor.textSecondary)
                        .frame(width: 60, height: 60)
                        .background(StudioColor.surface.opacity(0.85), in: Circle())
                        .overlay(Circle().strokeBorder(StudioColor.hairline, lineWidth: 0.5))
                        .padding(.bottom, StudioSpace.x4)
                        .accessibilityHidden(true)
                }
                Text(placeholderTitle).studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                if let message, !message.isEmpty, message != placeholderTitle {
                    Text(message).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
            } else if waiting {
                ProgressView().tint(StudioColor.textSecondary)
                    .accessibilityLabel(placeholderTitle)
            }
            if !waiting {
                if unavailable {
                    if let retryTitle {
                        Button(action: play) { Label(retryTitle, systemImage: "arrow.clockwise") }
                            .buttonStyle(.studioSecondary)
                            .accessibilityHint(message ?? "Starts the camera again.")
                            .accessibilityIdentifier("device.camera.retry")
                    } else if let onSetup {
                        Button("Set up camera", action: onSetup)
                            .buttonStyle(.studioSecondary)
                            .accessibilityIdentifier("device.camera.setup")
                            .accessibilityHint(message ?? "Set up a connection to view the printer camera.")
                    } else if !showDetail {
                        Text(placeholderTitle).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    }
                } else {
                    Button(action: play) { Label("Turn on", systemImage: "play.fill") }
                        .buttonStyle(.studioSecondary)
                        .accessibilityLabel("Turn on camera")
                        .accessibilityIdentifier("device.camera.play")
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var controls: some View {
        HStack(spacing: StudioSpace.x4) {
            if openTimelapse != nil || openRecording != nil {
                Menu {
                    if let openTimelapse {
                        Button("Timelapse", systemImage: "timelapse", action: openTimelapse)
                            .accessibilityIdentifier("device.camera.timelapse")
                    }
                    if let openRecording {
                        Button("Recording", systemImage: "video", action: openRecording)
                            .accessibilityIdentifier("device.camera.recording")
                    }
                } label: { controlSymbol("ellipsis") }
                .menuStyle(.borderlessButton)
                .accessibilityLabel("Camera options")
                .accessibilityIdentifier("device.camera.options")
            }
            if live || connecting || stopping {
                Button(action: stop) {
                    if stopping { ProgressView().tint(.white).frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                        .background(Color.black.opacity(0.65), in: Circle()) }
                    else { controlSymbol("video.slash") }
                }
                .buttonStyle(.plain).disabled(stopping)
                .accessibilityLabel(stopping ? "Stopping camera" : "Stop camera")
                .accessibilityIdentifier("device.camera.play")
            }
            if let light { StudioCameraLightButton(light: light, overPicture: live) }
            // Full screen only has something to show once a picture is on its way.
            if !unavailable, live || connecting, let onFullScreen {
                Button(action: onFullScreen) { controlSymbol("arrow.up.left.and.arrow.down.right") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Full screen")
                    .accessibilityIdentifier("device.camera.fullScreen")
            }
        }
    }

    /// Dark discs over the picture; quiet ones on the plain tile while there is no picture.
    private func controlSymbol(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
            .foregroundStyle(live ? Color.white : StudioColor.textPrimary)
            .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
            .background(live ? Color.black.opacity(0.65) : StudioColor.control, in: Circle())
            .contentShape(Circle())
    }
}

/// The camera filling the screen: pinch or double-tap to zoom, Done to go back.
struct StudioCameraFullScreen: View {
    @ObservedObject var camera: StudioCameraStore
    let available: Bool
    let play: () -> Void
    let close: () -> Void
    var light: StudioCameraLightControl? = nil
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let layer = camera.videoLayer {
                StudioSampleLayerView(layer: layer, fullScreen: true)
                    .scaleEffect(min(4, max(1, zoom * pinch)))
                    .gesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }
                        .onEnded { value in zoom = min(4, max(1, zoom * value.magnification)) })
                    .onTapGesture(count: 2) { withAnimation(.snappy) { zoom = zoom > 1 ? 1 : 2 } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("device.camera.fullScreen.image")
            } else if let image = camera.image {
                Image(uiImage: image).resizable().scaledToFit()
                    .scaleEffect(min(4, max(1, zoom * pinch)))
                    .gesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }
                        .onEnded { value in zoom = min(4, max(1, zoom * value.magnification)) })
                    .onTapGesture(count: 2) { withAnimation(.snappy) { zoom = zoom > 1 ? 1 : 2 } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Printer camera image")
                    .accessibilityIdentifier("device.camera.fullScreen.image")
            } else {
                VStack(spacing: StudioSpace.x8) {
                    if camera.phase == .connecting { ProgressView().tint(.white) }
                    Text(camera.message ?? (available ? "Camera is off. Return to Device and tap Play." : "No camera connection is available."))
                        .studioFont(.footnote).foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: StudioSpace.x8) {
                if let light { StudioCameraLightButton(light: light) }
                Button(action: close) {
                    Text("Done").studioFont(.bodyStrong).foregroundStyle(.white)
                        .padding(.horizontal, StudioSpace.x16)
                        .frame(minHeight: StudioSize.minimumTarget)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("device.camera.fullScreen.done")
            }
            .padding(StudioSpace.x20)
        }
        // Full screen presents the existing lease; it never opens or reopens one.
        .onChange(of: camera.awayLivePaused) { _, paused in
            if paused { close() }
        }
        .onChange(of: scenePhase) { _, phase in
            if StudioCameraScenePolicy.shouldStop(phase) { camera.stop() }
        }
    }
}

/// One round dark button, like the other camera controls; the bulb is filled
/// and yellow while the light is on.
struct StudioCameraLightButton: View {
    let light: StudioCameraLightControl
    /// A dark disc over the picture; a quiet one on the plain tile while there is no picture.
    var overPicture = true

    var body: some View {
        let ink = overPicture ? Color.white : StudioColor.textPrimary
        return Button(action: light.toggle) {
            Group {
                if light.busy && !light.showsRequestedState { ProgressView().tint(ink) }
                else {
                    // From the tap on, the bulb shows the commanded state; a small
                    // spinner says the printer hasn't answered yet.
                    Image(systemName: light.isOn ? "lightbulb.fill" : "lightbulb")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(light.isOn ? (overPicture ? Color.yellow : StudioColor.warning) : ink)
                        .overlay(alignment: .bottomTrailing) {
                            if light.busy {
                                ProgressView().controlSize(.mini).tint(ink).offset(x: 8, y: 6)
                            }
                        }
                }
            }
            .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
            .background(overPicture ? Color.black.opacity(0.65) : StudioColor.control, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(light.busy)
        .studioDisabledReason(light.busy ? nil : light.reason)
        .accessibilityLabel("Chamber light")
        .accessibilityValue(!light.busy ? (light.isOn ? "On" : "Off")
                            : !light.showsRequestedState ? "Changing" : (light.isOn ? "Turning on" : "Turning off"))
        .accessibilityIdentifier("device.camera.light")
    }
}
