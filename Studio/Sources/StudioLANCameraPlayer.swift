import AVFoundation
import CoreMedia
import Network
import Security
import SwiftUI
import os

/// H.264 access units → sample buffers for an AVSampleBufferDisplayLayer
/// (AVCC with 4-byte lengths; shown as they arrive).
struct StudioH264SampleMaker {
    private(set) var format: CMVideoFormatDescription?
    private var formatSPS: Data?, formatPPS: Data?

    mutating func sample(_ unit: StudioH264Assembler.AccessUnit, sps: Data, pps: Data) -> CMSampleBuffer? {
        if format == nil || sps != formatSPS || pps != formatPPS {
            format = Self.makeFormat(sps: sps, pps: pps); formatSPS = sps; formatPPS = pps
        }
        guard let format else { return nil }
        var avcc = Data()
        for nal in unit.nalUnits {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
            avcc.append(nal)
        }
        let count = avcc.count
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: count, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return nil }
        let copied = avcc.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var sample: CMSampleBuffer?
        var size = count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
            if !unit.isIDR { first[kCMSampleAttachmentKey_NotSync] = true }
        }
        return sample
    }

    /// Bounded: a picture over 3840 × 2160 is refused.
    static func makeFormat(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var format: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { s in
            pps.withUnsafeBytes { p -> OSStatus in
                guard let sBase = s.bindMemory(to: UInt8.self).baseAddress, let pBase = p.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let pointers = [sBase, pBase], sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                                                           parameterSetPointers: pointers, parameterSetSizes: sizes,
                                                                           nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
        }
        guard status == noErr, let format else { return nil }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        guard dimensions.width > 0, dimensions.height > 0, dimensions.width <= 3840, dimensions.height <= 2160 else { return nil }
        return format
    }
}

/// Diagnostics builds only: what the owner sees, measured where the stream is
/// read (off the main actor). Every five seconds: pictures per second handed
/// to the display, the longest pause between them, the longest wait of the
/// player's batched main-actor step (StudioCameraFrameSink; pictures never
/// wait for it), bitrate, picture size, the furthest the picture fell behind
/// live (StudioCameraLatencyCap), pictures left out up to a keyframe
/// (StudioCameraBacklog) and whether the route is too slow for the stream.
struct StudioCameraPaceMeter {
    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    private var windowStart: TimeInterval
    private var lastShown: TimeInterval?
    private var pictures = 0, skipped = 0, bytes = 0, longestGap = 0.0, worstLag = 0.0
    private var width: Int32 = 0, height: Int32 = 0

    init(now: TimeInterval) { windowStart = now }
    mutating func received(_ count: Int) { bytes += count }
    /// One batch handed to the display at `now`.
    mutating func arrived(shown: Int, skipped: Int, sample: CMSampleBuffer?, at now: TimeInterval) {
        self.skipped += skipped
        guard shown > 0 else { return }
        pictures += shown
        if let lastShown { longestGap = max(longestGap, now - lastShown) }
        lastShown = now
        if let sample, let format = CMSampleBufferGetFormatDescription(sample) {
            let size = CMVideoFormatDescriptionGetDimensions(format); width = size.width; height = size.height
        }
    }
    mutating func lag(_ seconds: TimeInterval) { worstLag = max(worstLag, seconds) }
    mutating func report(at now: TimeInterval, longestMainWait: @autoclosure () -> TimeInterval, slowLink: Bool) -> String? {
        let span = now - windowStart
        guard span >= 5 else { return nil }
        let line = String(format: "Direct camera pace: fps=%.1f longestGapMs=%.0f longestMainWaitMs=%.0f kbps=%.0f size=%dx%d lagMs=%.0f skipped=%d slow=%d",
                          Double(pictures) / span, longestGap * 1000, longestMainWait() * 1000, Double(bytes) * 8 / span / 1000,
                          width, height, worstLag * 1000, skipped, slowLink ? 1 : 0)
        windowStart = now; pictures = 0; skipped = 0; bytes = 0; longestGap = 0; worstLag = 0
        return line
    }
    #else
    init(now: TimeInterval) {}
    mutating func received(_ count: Int) {}
    mutating func arrived(shown: Int, skipped: Int, sample: CMSampleBuffer?, at now: TimeInterval) {}
    mutating func lag(_ seconds: TimeInterval) {}
    mutating func report(at now: TimeInterval, longestMainWait: @autoclosure () -> TimeInterval, slowLink: Bool) -> String? { nil }
    #endif
}

/// Keeps the direct camera near real time. The camera stamps every picture
/// with its capture time (RTP, 90 kHz); the time it arrives minus that stamp
/// is its delay. The smallest delay seen in one RTSP session counts as live.
/// A route slower than the camera's bitrate (the v1 relay) makes the delay
/// grow without end, so once pictures stay more than `maximumLag` behind live
/// for `sustained` seconds the stream starts a new RTSP session, which begins
/// at a fresh keyframe and leaves the backlog queued along the route behind.
/// At most one restart per `minimumRestartInterval`. That plain restart is for
/// a passing stall. Pure: the caller supplies the clock.
///
/// A route that can't carry the stream at all (2 Nov 2026 field: v1 relay
/// ≈ 1.6 Mbps, camera ≈ 2 Mbps) would restart every ten seconds and look
/// choppy. Such a link is recognised when two catch-up restarts less than
/// `slowLinkWindow` apart were each followed by a session that fell behind
/// again within `quickRefall` of its first picture. From then on (`slowLink`)
/// the stream keeps playing every picture as soon as it arrives, as live as
/// the route allows, and restarts only once the delay passes
/// `slowLinkMaximumLag` (before the route's own buffers fill and the printer
/// starts dropping data), at most once per `slowLinkRestartInterval`. It ends
/// after `calmPeriod` with the delay within `calmLag`: the route carries the
/// stream again (for example the direct link took over after a reconnect).
struct StudioCameraLatencyCap: Sendable {
    enum Decision: Equatable, Sendable { case keep, restart }
    static let maximumLag: TimeInterval = 2.5
    static let sustained: TimeInterval = 2
    static let minimumRestartInterval: TimeInterval = 10
    /// RFC 6184: H.264 over RTP always uses a 90 kHz clock.
    static let clockRate = 90_000.0
    static let quickRefall: TimeInterval = 15
    static let slowLinkWindow: TimeInterval = 60
    static let slowLinkMaximumLag: TimeInterval = 8
    static let slowLinkRestartInterval: TimeInterval = 30
    static let calmLag: TimeInterval = 1
    static let calmPeriod: TimeInterval = 60

    private var lastTimestamp: UInt32?
    /// Capture time since this session's first picture (RTP clock, unwrapped).
    private var media: TimeInterval = 0
    private var origin: TimeInterval?
    /// The smallest delay seen this session: live.
    private var liveDelay: TimeInterval?
    private var behindSince: TimeInterval?
    private var lastRestart: TimeInterval?
    /// How far behind live the latest picture was, in seconds.
    private(set) var lag: TimeInterval = 0
    /// The route can't carry the stream: restarts are limited (see above).
    private(set) var slowLink = false
    /// This session's first picture.
    private var sessionStart: TimeInterval?
    /// This session began right after a catch-up restart (`lastRestart`).
    private var followsCatchUp = false
    /// When this session first fell more than `maximumLag` behind.
    private var firstBehind: TimeInterval?
    /// Catch-up restarts whose next session fell behind again quickly (the last two).
    private var quickRefalls: [TimeInterval] = []
    private var calmSince: TimeInterval?
    private var reportedSlowLink = false

    /// A new RTSP session: its clock starts again. The last restart time and
    /// what is known about the route are kept. `afterCatchUp`: it follows a
    /// restart this cap asked for.
    mutating func newSession(afterCatchUp: Bool = false) {
        lastTimestamp = nil; media = 0; origin = nil; liveDelay = nil; behindSince = nil; lag = 0
        sessionStart = nil; followsCatchUp = afterCatchUp; firstBehind = nil; calmSince = nil
    }

    /// One picture arriving at `now` (a monotonic clock).
    mutating func observe(timestamp: UInt32, shownAt now: TimeInterval) -> Decision {
        if let lastTimestamp {
            // Wrapping difference: the 32-bit clock wraps about every 13 hours.
            let step = Double(Int32(bitPattern: timestamp &- lastTimestamp)) / Self.clockRate
            guard step >= -1, step <= 5 else {
                // The camera's clock jumped: nothing to compare against, so
                // measure again from this picture.
                self.lastTimestamp = timestamp; media = 0; origin = now; liveDelay = nil; behindSince = nil; lag = 0
                calmSince = nil
                return .keep
            }
            media += step
        } else {
            origin = now
            if sessionStart == nil { sessionStart = now }
        }
        lastTimestamp = timestamp
        let delay = (now - (origin ?? now)) - media
        let live = Swift.min(liveDelay ?? delay, delay)
        liveDelay = live
        lag = delay - live
        noteCalm(at: now)
        if lag > Self.maximumLag, firstBehind == nil { firstBehind = now }
        let limit = slowLink ? Self.slowLinkMaximumLag : Self.maximumLag
        guard lag > limit else { behindSince = nil; return .keep }
        let since = behindSince ?? now
        behindSince = since
        guard now - since >= Self.sustained else { return .keep }
        let interval = slowLink ? Self.slowLinkRestartInterval : Self.minimumRestartInterval
        if let lastRestart, now - lastRestart < interval { return .keep }
        if !slowLink, routeTooSlow() {
            // No third restart: keep playing (a later one only past the slow-link cap).
            slowLink = true; behindSince = nil
            return .keep
        }
        lastRestart = now; behindSince = nil
        return .restart
    }

    /// The route's state when it changed since the last call (for the owner's note).
    mutating func slowLinkChange() -> Bool? {
        guard slowLink != reportedSlowLink else { return nil }
        reportedSlowLink = slowLink
        return slowLink
    }

    /// Once per session, when it would restart: did it fall behind again
    /// quickly after a catch-up restart, for the second time within the window?
    private mutating func routeTooSlow() -> Bool {
        guard followsCatchUp, let restartedAt = lastRestart else { return false }
        followsCatchUp = false
        guard let sessionStart, let firstBehind, firstBehind - sessionStart <= Self.quickRefall else {
            // This session kept up for a while: the earlier restarts were passing stalls.
            quickRefalls.removeAll()
            return false
        }
        quickRefalls = Array((quickRefalls + [restartedAt]).suffix(2))
        guard quickRefalls.count == 2 else { return false }
        return quickRefalls[1] - quickRefalls[0] <= Self.slowLinkWindow
    }

    private mutating func noteCalm(at now: TimeInterval) {
        guard slowLink, lag <= Self.calmLag else { calmSince = nil; return }
        let since = calmSince ?? now
        calmSince = since
        guard now - since >= Self.calmPeriod else { return }
        slowLink = false; calmSince = nil; quickRefalls.removeAll()
    }
}

/// Which decoded pictures go to the display (2 Nov 2026). Pure; one per sink.
/// Pictures are only ever left out up to a keyframe (IDR), whole and in
/// decode order, so the decoder always restarts from a complete picture and
/// H.264 stays valid (never a picture whose reference was left out):
/// - A batch that holds a keyframe after older pictures starts at its newest
///   keyframe. The older ones would only flash past on their way to it.
/// - While the display reports a backlog (not ready for more), at most
///   `maximumBacklog` seconds of pictures go in; later pictures wait for the
///   next keyframe.
/// - When the display may hold stale pictures (it reported a backlog, or
///   pictures were left out while waiting), its queue is flushed right before
///   that keyframe. The picture on screen stays until the keyframe replaces it.
struct StudioCameraBacklog: Sendable {
    struct Picture: Equatable, Sendable {
        let keyframe: Bool
        /// Capture time (RTP, 90 kHz).
        let timestamp: UInt32
    }
    struct Plan: Equatable, Sendable {
        /// The pictures to enqueue, by index into the batch, in order.
        var keep: Range<Int>
        /// Drop what the display has queued before the first kept picture.
        var flushFirst = false
        /// Pictures of this batch left out.
        var skipped = 0
    }
    static let maximumBacklog: TimeInterval = 2.5

    private var waitingForKeyframe = false
    /// Capture time of the first picture enqueued while the display reported a backlog.
    private var backlogFrom: UInt32?

    mutating func plan(_ batch: [Picture], displayBacklogged: Bool) -> Plan {
        guard !batch.isEmpty else { return Plan(keep: 0..<0) }
        var start = 0, flush = false
        if let newest = batch.lastIndex(where: \.keyframe) {
            start = newest
            flush = waitingForKeyframe || displayBacklogged
            waitingForKeyframe = false
            backlogFrom = nil
        } else if waitingForKeyframe {
            return Plan(keep: batch.count..<batch.count, skipped: batch.count)
        }
        var end = batch.count
        if displayBacklogged, !flush {
            let from = backlogFrom ?? batch[start].timestamp
            backlogFrom = from
            if let over = batch.indices[start...].first(where: { Self.seconds(from: from, to: batch[$0].timestamp) > Self.maximumBacklog }) {
                end = over; waitingForKeyframe = true; backlogFrom = nil
            }
        } else if !displayBacklogged {
            backlogFrom = nil
        }
        return Plan(keep: start..<end, flushFirst: flush, skipped: batch.count - (end - start))
    }

    /// Wrapping difference of two capture times.
    static func seconds(from: UInt32, to: UInt32) -> TimeInterval {
        Double(Int32(bitPattern: to &- from)) / StudioCameraLatencyCap.clockRate
    }
}

/// Where the sink puts pictures. The real one is the display layer's renderer.
struct StudioCameraDisplayTarget: @unchecked Sendable {
    let enqueue: (CMSampleBuffer) -> Void
    /// Drops queued pictures; the picture on screen stays.
    let flush: () -> Void
    /// The renderer holds more than it wants (not ready for more media data).
    let isBacklogged: () -> Bool
    let hasFailed: () -> Bool

    /// AVSampleBufferDisplayLayer.h: `sampleBufferRenderer` "allows the client
    /// to safely enqueue sample buffers from a background thread"; its
    /// readiness and status are read the same way.
    static func renderer(_ renderer: AVSampleBufferVideoRenderer) -> Self {
        Self(enqueue: { renderer.enqueue($0) },
             flush: { renderer.flush() },
             isBacklogged: { !renderer.isReadyForMoreMediaData },
             hasFailed: { renderer.status == .failed })
    }
}

/// The display end of the direct camera (2 Nov 2026). The stream reader runs
/// off the main actor; it hands each read's decoded pictures here and goes
/// straight back to reading. The pictures go to the display layer's renderer
/// on the reader's own thread (StudioCameraDisplayTarget), after
/// StudioCameraBacklog has chosen them. Only the player's bookkeeping (live,
/// the stall watchdog, the end of a catch-up) reaches the main actor: at most
/// one step pending, at most one per `minimumStepInterval` unless it matters
/// now (the first pictures of a sink or session, or a renderer failure).
/// Nothing waits for the main actor per read or per picture, and whether the
/// player still wants pictures (`isOpen`) is a lock read, not a hop. In the
/// field (b116) a busy main thread had held single pictures back for up to
/// 200 ms at home.
///
/// Closing is checked before each batch. A batch already past that check when
/// the player stops can still reach the renderer: the player hides the layer
/// while it stops and flushes it again (removing the picture) once the reader
/// has returned, before any new session can start.
final class StudioCameraFrameSink: @unchecked Sendable {
    struct Picture: @unchecked Sendable {
        let sample: CMSampleBuffer
        /// Capture time (RTP, 90 kHz).
        let timestamp: UInt32
        let keyframe: Bool
    }
    /// What one main-actor step tells the player.
    struct Delivery: Equatable, Sendable {
        /// Pictures enqueued since the previous step.
        var pictures = 0
        /// Pictures that arrived but were left out up to a keyframe
        /// (StudioCameraBacklog) since the previous step: the camera is still sending.
        var skipped = 0
        /// The renderer failed; nothing more was enqueued.
        var failed = false
        var dimensions: CGSize? = nil
    }
    struct Submitted: Equatable, Sendable {
        /// False once the player no longer wants pictures, or the renderer failed.
        var accepted: Bool
        var shown = 0
        var skipped = 0
        /// The renderer failed: the session ends with that reason, not as a plain stop.
        var failed = false
    }
    /// Main actor; false when the player no longer wants pictures.
    typealias Delivered = @MainActor (Delivery) -> Bool
    /// Runs a main-actor step after `delay` seconds; the step must run on the main thread.
    typealias Scheduler = @Sendable (_ delay: TimeInterval, _ step: @escaping @Sendable () -> Void) -> Void
    static let minimumStepInterval: TimeInterval = 0.1
    static let mainQueue: Scheduler = { delay, step in
        if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: step) }
        else { DispatchQueue.main.async(execute: step) }
    }

    private let lock = NSLock()
    private let display: StudioCameraDisplayTarget
    private let delivered: Delivered
    private let schedule: Scheduler
    private let clock: @Sendable () -> TimeInterval
    private var open = true
    private var backlog = StudioCameraBacklog()
    private var pending = Delivery()
    private var stepScheduled = false
    private var stepDue: TimeInterval = 0
    private var lastStep: TimeInterval?
    private var urgent = true
    private var longestWait: TimeInterval = 0

    init(display: StudioCameraDisplayTarget, delivered: @escaping Delivered,
         schedule: @escaping Scheduler = StudioCameraFrameSink.mainQueue,
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.display = display; self.delivered = delivered; self.schedule = schedule; self.clock = clock
    }

    /// Whether the player still wants pictures. A lock read; never a hop.
    var isOpen: Bool { lock.withLock { open } }

    func close() { lock.withLock { open = false } }

    /// A new RTSP session (it starts at a keyframe): its first pictures are reported at once.
    func newSession() {
        lock.withLock { backlog = StudioCameraBacklog(); urgent = true }
    }

    /// Reader side: one read's pictures, in decode order. Never waits for the main actor.
    @discardableResult
    func submit(_ pictures: [Picture]) -> Submitted {
        guard !pictures.isEmpty else { return Submitted(accepted: isOpen) }
        let failed = display.hasFailed()
        let backlogged = !failed && display.isBacklogged()
        lock.lock()
        guard open else { lock.unlock(); return Submitted(accepted: false) }
        let plan = failed ? nil : backlog.plan(pictures.map { .init(keyframe: $0.keyframe, timestamp: $0.timestamp) },
                                                displayBacklogged: backlogged)
        lock.unlock()
        if let plan {
            if plan.flushFirst, !plan.keep.isEmpty { display.flush() }
            for index in plan.keep { display.enqueue(pictures[index].sample) }
        }
        let shown = plan?.keep.count ?? 0, skipped = plan?.skipped ?? 0
        let dimensions = plan?.keep.last.flatMap { pictures[$0].sample.formatDescription }.map {
            let size = CMVideoFormatDescriptionGetDimensions($0)
            return CGSize(width: Int(size.width), height: Int(size.height))
        }
        record(Delivery(pictures: shown, skipped: skipped, failed: failed, dimensions: dimensions))
        return Submitted(accepted: !failed, shown: shown, skipped: skipped, failed: failed)
    }

    /// Runs any pending bookkeeping now. The stream calls this before a stream
    /// event, so an earlier session's pictures can never be booked after it
    /// (they would end a "Catching up…" note before the new session shows anything).
    @MainActor func settle() { runStep() }

    /// The longest wait of a main-actor step since the last call (diagnostics).
    func takeLongestWait() -> TimeInterval {
        lock.withLock { defer { longestWait = 0 }; return longestWait }
    }

    private func record(_ delivery: Delivery) {
        guard delivery.pictures > 0 || delivery.skipped > 0 || delivery.failed else { return }
        let now = clock()
        var delay: TimeInterval?
        lock.lock()
        pending.pictures += delivery.pictures
        pending.skipped += delivery.skipped
        if let dimensions = delivery.dimensions { pending.dimensions = dimensions }
        pending.failed = pending.failed || delivery.failed
        if open, !stepScheduled {
            let soon = urgent || pending.failed
            let due = soon ? now : Swift.max(now, (lastStep ?? now) + Self.minimumStepInterval)
            stepScheduled = true; stepDue = due
            delay = due - now
        }
        lock.unlock()
        guard let delay else { return }
        // Already on the main thread (tests, or a caller on the main actor): no hop needed.
        if Thread.isMainThread { MainActor.assumeIsolated { runStep() }; return }
        schedule(delay) { [self] in MainActor.assumeIsolated { self.runStep() } }
    }

    @MainActor private func runStep() {
        let now = clock()
        lock.lock()
        let delivery = pending
        if stepScheduled { longestWait = Swift.max(longestWait, now - stepDue); stepScheduled = false }
        pending = Delivery(); lastStep = now
        if delivery.pictures > 0 { urgent = false }
        let wanted = open
        lock.unlock()
        guard wanted, delivery.pictures > 0 || delivery.skipped > 0 || delivery.failed else { return }
        if !delivered(delivery) { close() }
    }
}

/// The printer camera over the printer connection's own route (lan-camera.md):
/// the home network, or away from home the paired relay or direct link.
/// RTSPS DESCRIBE, SETUP (RTP over the same TCP connection) and PLAY, then
/// H.264 into a display layer. One answer to the access-code challenge per
/// request; no automatic retry after a refusal. The stream may open a new
/// RTSP session by itself only to get back to live (StudioCameraLatencyCap) or
/// after its connection drops mid-stream; the picture stays up meanwhile
/// (`recovery`). On a route too slow for the stream it keeps playing and says
/// so (`slowConnection`). Pictures reach the display without the main actor
/// (StudioCameraFrameSink). View-only: it never sends a printer command.
@MainActor final class StudioLANCameraPlayer: ObservableObject {
    enum Phase: Equatable { case stopped, connecting, live, stopping, unavailable }
    /// Budget from Play to the first displayed picture.
    nonisolated static let firstPictureSeconds: Double = 10
    /// Away from home the same steps take several relay round trips (and may
    /// first wait for the direct link), so a slow but working start gets longer.
    nonisolated static let remoteFirstPictureSeconds: Double = 20
    struct Request: Sendable {
        let host: String, serial: String, accessCode: String, chain: [Data], url: String
        /// The printer session runs over the paired relay (away from home).
        var remote = false
    }
    struct RenderState {
        var firstFrameReady: Bool
        var failed: Bool
    }
    /// Counts compressed samples submitted, not pictures witnessed by the owner.
    /// No endpoint, credentials, images or raw decoder errors are retained here.
    struct Diagnostics: Equatable {
        var enqueuedSamples = 0
        var firstFrameReadyAfterSeconds: TimeInterval?
        var endedAfterSeconds: TimeInterval?
        var ended = false
        /// New RTSP sessions the stream opened by itself (catch-up or reconnect).
        var recoveries = 0
    }
    /// What a stream reports besides pictures. The last picture stays on
    /// screen until the new session's first picture replaces it.
    enum StreamEvent: Equatable, Sendable {
        /// The picture fell too far behind real time: a new session gets back to live.
        case catchingUp
        /// The connection dropped mid-stream: a new session over the same route.
        case reconnecting
        /// The route can't carry the stream (true), or carries it again (false):
        /// the stream plays as live as the route allows instead of restarting
        /// every few seconds (StudioCameraLatencyCap).
        case slowConnection(Bool)
    }
    typealias StreamEvents = @MainActor @Sendable (StreamEvent) -> Void
    typealias StreamRunner = @MainActor (Request, StudioCameraFrameSink) async -> String
    typealias EventStreamRunner = @MainActor (Request, StudioCameraFrameSink, @escaping StreamEvents) async -> String

    /// Live and present but not ready for display this long ends playback. A
    /// flush before a keyframe (StudioCameraBacklog) may clear readiness until
    /// that keyframe is decoded; that must not end a working stream.
    nonisolated static let notReadyGrace: TimeInterval = 1

    @Published private(set) var phase: Phase = .stopped
    @Published private(set) var message: String?
    /// Set from a catch-up or reconnect until the new session's first picture.
    @Published private(set) var recovery: StreamEvent?
    /// The route can't carry the stream: the picture may run a few seconds behind.
    @Published private(set) var slowConnection = false
    @Published private(set) var awayStillAvailable = false
    @Published private(set) var capturingAwayStill = false
    @Published private(set) var awayLivePaused = false
    private var remotePlayback = false
    private(set) var diagnostics = Diagnostics()
    let layer: AVSampleBufferDisplayLayer
    private let runStream: EventStreamRunner
    private let display: StudioCameraDisplayTarget
    private let renderState: @MainActor () -> RenderState
    private let resetRenderer: @MainActor () async -> Void
    private let uptime: @MainActor () -> TimeInterval
    private let pollInterval: Duration
    private let scheduleStep: StudioCameraFrameSink.Scheduler
    private var task: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var playbackMetrics: Task<Void, Never>?
    private var measuresPhoneAway = false
    @Published private(set) var dimensions: CGSize?
    private var sink: StudioCameraFrameSink?
    private var generation = UUID()
    private var activeSession: UUID?
    private var startedAt: TimeInterval?
    /// The latest booked picture from the camera, shown or left out up to a
    /// keyframe (StudioCameraBacklog): the 3 s stall rule.
    private var lastArrivalAt: TimeInterval?
    private var notReadySince: TimeInterval?
    private var terminalPhase: Phase = .stopped
    private var terminalMessage: String?
    private var recoverySince: TimeInterval?
    private var firstPictureBudget = StudioLANCameraPlayer.firstPictureSeconds
    private static let log = Logger(subsystem: "org.polyform.Studio", category: "camera-playback")
    /// The player itself starts only from `start`. Backgrounding, leaving Device,
    /// a refusal, or a failure consumes that intent; the player never retries
    /// (Device decides whether the owner's saved choice starts it again).
    var stoppedByOwner = true

    /// `runEventStream` (tests) also receives the stream's events; `runStream`
    /// is the same without events. Neither: the real RTSPS stream. `display`:
    /// where pictures go (tests); by default the layer's renderer.
    /// `scheduleStep`: when the sink's batched bookkeeping step runs (tests);
    /// by default on the main queue.
    init(runStream: StreamRunner? = nil,
         runEventStream: EventStreamRunner? = nil,
         display: StudioCameraDisplayTarget? = nil,
         renderState: (@MainActor () -> RenderState)? = nil,
         resetRenderer: (@MainActor () async -> Void)? = nil,
         uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         pollInterval: Duration = .milliseconds(100),
         scheduleStep: @escaping StudioCameraFrameSink.Scheduler = StudioCameraFrameSink.mainQueue) {
        let video = AVSampleBufferDisplayLayer()
        video.videoGravity = .resizeAspect
        layer = video
        if let runEventStream {
            self.runStream = runEventStream
        } else if let runStream {
            self.runStream = { request, sink, _ in await runStream(request, sink) }
        } else {
            self.runStream = { request, sink, events in
                await StudioLANCameraStream.run(host: request.host, serial: request.serial,
                                               accessCode: request.accessCode, chain: request.chain,
                                               url: request.url, remote: request.remote,
                                               sink: sink, events: events)
            }
        }
        self.display = display ?? .renderer(video.sampleBufferRenderer)
        self.renderState = renderState ?? {
            // SDK: isReadyForDisplay means the first frame has user-visible
            // content ready. Enqueueing or creating a format alone does not.
            RenderState(firstFrameReady: video.isReadyForDisplay && video.sampleBufferRenderer.status == .rendering,
                        failed: video.sampleBufferRenderer.status == .failed)
        }
        self.resetRenderer = resetRenderer ?? {
            await withCheckedContinuation { continuation in
                video.sampleBufferRenderer.flush(removingDisplayedImage: true) { continuation.resume() }
            }
        }
        self.uptime = uptime
        self.pollInterval = pollInterval
        self.scheduleStep = scheduleStep
    }

    deinit { task?.cancel(); monitor?.cancel(); playbackMetrics?.cancel() }

    func start(host: String, serial: String, accessCode: String, chain: [Data], url: String,
               remote: Bool = false, still: Bool = false, measurePhone: Bool = false) {
        guard task == nil, phase != .stopping, !still || remote else { return }
        if !still { awayLivePaused = false }
        awayStillAvailable = false
        capturingAwayStill = still
        remotePlayback = remote
        measuresPhoneAway = measurePhone && remote && !still
        dimensions = nil
        let epoch = UUID(); generation = epoch; activeSession = epoch
        stoppedByOwner = false
        phase = .connecting; message = nil
        diagnostics = Diagnostics(); startedAt = uptime(); lastArrivalAt = nil; notReadySince = nil
        recovery = nil; recoverySince = nil; slowConnection = false
        firstPictureBudget = remote ? Self.remoteFirstPictureSeconds : Self.firstPictureSeconds
        Self.log.info("Direct camera Play requested")
        terminalPhase = .unavailable; terminalMessage = nil
        let request = Request(host: host, serial: serial, accessCode: accessCode, chain: chain, url: url, remote: remote)
        let run = runStream, reset = resetRenderer
        // Pictures go straight to the display from the reader; this step only
        // keeps the books, in batches (StudioCameraFrameSink).
        let sink = StudioCameraFrameSink(display: display, delivered: { [weak self] delivery in
            guard let self, self.generation == epoch, self.phase != .stopping else { return false }
            if delivery.failed || self.renderState().failed {
                self.endPlayback(message: StudioLANCameraFailureText.display)
                return false
            }
            // Pictures left out while the display waits for a keyframe still
            // arrived: a long GOP is not a stalled stream.
            self.lastArrivalAt = self.uptime()
            guard delivery.pictures > 0 else { return true }
            self.diagnostics.enqueuedSamples += delivery.pictures
            if let dimensions = delivery.dimensions, self.dimensions != dimensions { self.dimensions = dimensions }
            // The new session's first picture (a keyframe) is live again.
            if self.recovery != nil { self.recovery = nil; self.recoverySince = nil }
            return true
        }, schedule: scheduleStep)
        self.sink = sink
        task = Task { [weak self] in
            // Await the flush so the previous session's display-ready state
            // cannot acknowledge this session's first compressed sample.
            await reset()
            let outcome: String
            if Task.isCancelled { outcome = "" }
            else {
                outcome = await run(request, sink, { [weak self] event in
                    guard let self, self.generation == epoch, self.phase != .stopping else { return }
                    switch event {
                    case .catchingUp, .reconnecting:
                        self.recovery = event; self.recoverySince = self.uptime()
                        self.diagnostics.recoveries += 1
                    case .slowConnection(let slow):
                        if self.slowConnection != slow { self.slowConnection = slow }
                        Self.log.info("Direct camera route slow=\(slow, privacy: .public)")
                    }
                })
            }
            await self?.finish(session: epoch, outcome: outcome)
        }
        let interval = pollInterval
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, self.generation == epoch else { return }
                self.checkPlaybackHealth()
            }
        }
    }

    private func checkPlaybackHealth() {
        // The reader feeds the display without the main actor, so after a
        // main-thread hitch its pictures may still wait for their step: book
        // them first (or a renderer failure), never judge a stall from stale books.
        sink?.settle()
        guard phase == .connecting || phase == .live, let startedAt else { return }
        let now = uptime(), state = renderState()
        if state.failed { endPlayback(message: StudioLANCameraFailureText.display); return }
        if remotePlayback, now - startedAt >= StudioAwayCameraPolicy.playbackSeconds {
            retire(to: .stopped, message: nil, preservingAwayPicture: state.firstFrameReady)
            awayLivePaused = true
            return
        }
        if let recoverySince {
            // A new session to get back to live: the last picture stays up, and
            // the new session gets the same budget as a first picture.
            if now - recoverySince >= firstPictureBudget {
                endPlayback(message: recovery == .reconnecting ? "The camera connection ended."
                            : "The camera couldn't catch up with the live picture.")
            }
            return
        }
        // Connecting, signing in, SETUP, PLAY and waiting for the first keyframe
        // all fit in this budget; five seconds could end a slow but working start.
        if diagnostics.firstFrameReadyAfterSeconds == nil, now - startedAt >= firstPictureBudget {
            endPlayback(message: firstPictureBudget > Self.firstPictureSeconds
                        ? "The camera didn't show a picture within twenty seconds."
                        : "The camera didn't show a picture within ten seconds.")
            return
        }
        if diagnostics.enqueuedSamples > 0, state.firstFrameReady {
            if diagnostics.firstFrameReadyAfterSeconds == nil {
                let elapsed = max(0, now - startedAt)
                diagnostics.firstFrameReadyAfterSeconds = elapsed
                Self.log.info("Direct camera first frame ready for display after \(elapsed, privacy: .public) seconds")
                if measuresPhoneAway {
                    StudioPhoneCameraMetrics.firstPicture(seconds: elapsed, transport: "printer")
                    playbackMetrics = StudioPhoneCameraMetrics.observe(layer, transport: "printer") { [weak self] in
                        self?.dimensions
                    }
                }
            }
            if capturingAwayStill {
                retire(to: .stopped, message: nil, preservingAwayPicture: true)
                return
            }
            if phase != .live { phase = .live }
        }
        guard diagnostics.firstFrameReadyAfterSeconds != nil else { return }
        if state.firstFrameReady { notReadySince = nil } else if notReadySince == nil { notReadySince = now }
        if notReadySince.map({ now - $0 >= Self.notReadyGrace }) == true || lastArrivalAt.map({ now - $0 >= 3 }) == true {
            endPlayback(message: "The camera stopped sending pictures.")
        }
    }

    private func endPlayback(message: String) {
        retire(to: .unavailable, message: message)
    }

    private func retire(to terminal: Phase, message: String?, preservingAwayPicture: Bool = false) {
        stoppedByOwner = true
        capturingAwayStill = false
        awayStillAvailable = preservingAwayPicture
        generation = UUID()
        // The reader sees this before its next batch, without a main-actor hop.
        sink?.close()
        terminalPhase = terminal; terminalMessage = message
        monitor?.cancel(); monitor = nil
        playbackMetrics?.cancel(); playbackMetrics = nil
        task?.cancel()
        recovery = nil; recoverySince = nil; slowConnection = false; notReadySince = nil
        self.message = message
        phase = task == nil ? terminal : .stopping
        if !preservingAwayPicture {
            // Source changes, backgrounding and errors discard the old image.
            layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    private func finish(session: UUID, outcome: String) async {
        guard activeSession == session else { return }
        if generation == session {
            generation = UUID()
            stoppedByOwner = true
            terminalPhase = .unavailable
            terminalMessage = outcome.isEmpty ? "The camera stream ended." : outcome
            phase = .stopping
        }
        monitor?.cancel(); monitor = nil
        sink?.close(); sink = nil
        recovery = nil; recoverySince = nil; slowConnection = false; notReadySince = nil
        // The reader has returned: drop queued samples. A still image can
        // remain displayed with no outstanding transport or viewer lease.
        if awayStillAvailable {
            layer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
        } else {
            await resetRenderer()
        }
        capturingAwayStill = false
        guard activeSession == session else { return }
        task = nil; activeSession = nil
        let elapsed = startedAt.map { max(0, uptime() - $0) } ?? 0
        diagnostics.endedAfterSeconds = elapsed
        startedAt = nil; lastArrivalAt = nil; diagnostics.ended = true
        phase = terminalPhase; message = terminalMessage
        Self.log.info("Direct camera playback ended; state=\(String(describing: self.phase), privacy: .public) elapsedSeconds=\(elapsed, privacy: .public) enqueuedSamples=\(self.diagnostics.enqueuedSamples, privacy: .public) recoveries=\(self.diagnostics.recoveries, privacy: .public)")
    }

    func stop(preservingAwayPreview: Bool = false) {
        let keep = preservingAwayPreview && (awayStillAvailable || (remotePlayback && renderState().firstFrameReady))
        awayLivePaused = false
        retire(to: .stopped, message: nil, preservingAwayPicture: keep)
    }

    /// Used before an access check or changing sources: cancellation must finish
    /// closing the old stream before a different connection is admitted.
    func stopAndWait() async {
        let retiring = task
        stop()
        await retiring?.value
    }
}

/// The first PLAY-response tail and subsequent reads use the same decoder.
/// Complete packets in a response tail must not be discarded before the loop.
struct StudioLANCameraFrameDecoder {
    private var reader = StudioInterleavedReader()
    private var assembler: StudioH264Assembler
    private var maker = StudioH264SampleMaker()
    private let payloadType: Int

    /// One picture ready for the display layer, its capture time (RTP clock)
    /// and whether it starts a GOP (an IDR access unit).
    struct Frame {
        let sample: CMSampleBuffer
        let timestamp: UInt32
        let isKeyframe: Bool
    }

    init(parameterSets: [Data], payloadType: Int) {
        assembler = StudioH264Assembler(parameterSets: parameterSets)
        self.payloadType = payloadType
    }

    mutating func samples(from data: Data) throws -> [CMSampleBuffer] {
        try frames(from: data).map(\.sample)
    }

    mutating func frames(from data: Data) throws -> [Frame] {
        var frames: [Frame] = []
        for item in try reader.append(data) {
            guard case .frame(let channel, let payload) = item, channel == 0,
                  let packet = StudioRTPPacket(payload), packet.payloadType == payloadType else { continue }
            for unit in assembler.consume(packet) {
                guard let sps = assembler.sps, let pps = assembler.pps,
                      let sample = maker.sample(unit, sps: sps, pps: pps) else { continue }
                frames.append(Frame(sample: sample, timestamp: unit.timestamp, isKeyframe: unit.isIDR))
            }
        }
        return frames
    }
}

/// Validate every server-provided request target before SETUP or PLAY can
/// receive an Authorization header. All requests still use the verified socket.
struct StudioLANCameraPlaybackDescription {
    let base: String
    let track: StudioCameraTrack

    init?(response: StudioRTSPResponse, requestedURL: String, host: String) {
        guard response.status == 200, StudioCameraAccessCheck.valid(requestedURL, host: host) else { return nil }
        let bases = response.headers["content-base"] ?? []
        guard bases.count <= 1 else { return nil }
        let base = bases.first ?? requestedURL
        guard StudioCameraAccessCheck.valid(base, host: host), response.body.count <= 65_536,
              let sdp = String(data: response.body, encoding: .utf8) else { return nil }
        // Resolve treats unfamiliar schemes as relative text. Reject absolute
        // references first so a plaintext/foreign URI cannot masquerade as a path.
        for raw in sdp.components(separatedBy: .newlines).prefix(2048) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("a=control:") else { continue }
            let control = String(line.dropFirst(10))
            if URLComponents(string: control)?.scheme != nil || control.hasPrefix("//") {
                guard StudioCameraAccessCheck.valid(control, host: host) else { return nil }
            }
        }
        guard let track = StudioCameraTrack.parse(sdp, base: base),
              StudioCameraAccessCheck.valid(track.control, host: host) else { return nil }
        // Keep the exact accepted Content-Base, including a trailing slash.
        // StudioCameraTrack.resolve already handles relative track joining.
        self.base = base; self.track = track
    }
}

/// One playback session; returns the words to show when it ends.
enum StudioLANCameraStream {
    private static let log = Logger(subsystem: "org.polyform.Studio", category: "camera-playback")

    /// How one RTSP session on one connection ended.
    enum SessionEnd: Equatable {
        /// Stopped (no words) or ended for good with these words.
        case ended(String)
        /// Playing, but too far behind real time (StudioCameraLatencyCap).
        case fellBehind
        /// The connection dropped after PLAY was accepted.
        case lost(String)
        /// Failed before PLAY was accepted; `retryable` is false for a refusal.
        case failedToStart(String, retryable: Bool)
    }

    /// What follows a session's end: stop with these words, or open a new RTSP
    /// session on a new connection over the same route after `delay`.
    enum NextStep: Equatable {
        case finish(String)
        case reopen(after: Duration, event: StudioLANCameraPlayer.StreamEvent?)
    }

    /// No new session follows a dropped connection within this many seconds
    /// of the previous one, so a failing route can't spin.
    static let minimumReopenInterval: TimeInterval = 10

    /// Pure. The first session is never retried (a refusal or failure ends
    /// playback, as before). Falling behind always reopens (the latency cap
    /// limits how often); a dropped connection reopens at most once per
    /// `minimumReopenInterval`; a reopened session that fails before PLAY (the
    /// printer may not have released its single viewer slot yet) gets one more
    /// try unless it was refused.
    static func next(after end: SessionEnd, reopened: Bool, retried: Bool,
                     now: TimeInterval, lastReopen: TimeInterval?) -> NextStep {
        switch end {
        case .ended(let text):
            return .finish(text)
        case .fellBehind:
            return .reopen(after: .milliseconds(300), event: .catchingUp)
        case .lost(let text):
            if let lastReopen, now - lastReopen < minimumReopenInterval { return .finish(text) }
            return .reopen(after: .seconds(1), event: .reconnecting)
        case .failedToStart(let text, let retryable):
            return reopened && retryable && !retried ? .reopen(after: .seconds(1), event: nil) : .finish(text)
        }
    }

    /// Runs off the main actor (a nonisolated async function). The only
    /// main-actor waits left are the rare stream events; pictures and the
    /// player's "still wanted" answer go through `sink` without one.
    static func run(host: String, serial: String, accessCode: String, chain: [Data], url: String, remote: Bool = false,
                    sink: StudioCameraFrameSink,
                    events: @escaping StudioLANCameraPlayer.StreamEvents = { _ in }) async -> String {
        guard StudioCameraAccessCheck.valid(url, host: host) else { return "The printer doesn't report a usable camera address." }
        guard let anchors = try? StudioPrinterTrust.bundledAnchors() else { return "The printer certificate bundle is missing." }
        // Away from home the camera uses the same paired route as the printer
        // session (the direct link when it is up, else the relay), for this
        // printer only; its TLS is still verified end to end.
        var bridge: StudioWebSocketProxy?
        var proxy: ProxyConfiguration?
        if remote {
            guard let route = try? StudioRemoteAccessKeychain.read(), route.usesWebSocket,
                  (try? route.carries(printerHost: host, serial: serial)) != nil,
                  let relay = try? StudioWebSocketProxy(route: route) else {
                return "The camera needs a saved non-local connection for this printer."
            }
            bridge = relay
            do { proxy = try await relay.configuration() } catch { relay.cancel(); return "The remote connection isn't available right now." }
        }
        defer { bridge?.cancel() }
        var cap = StudioCameraLatencyCap()
        var reopened = false, retried = false, reopens = 0, followsCatchUp = false
        var lastReopen: TimeInterval?
        while true {
            let end = await playOnce(host: host, serial: serial, accessCode: accessCode, chain: chain, url: url,
                                     anchors: anchors, proxy: proxy, cap: &cap, afterCatchUp: followsCatchUp,
                                     sink: sink, events: events)
            switch end {
            case .fellBehind: followsCatchUp = true
            case .lost: followsCatchUp = false
            case .ended, .failedToStart: break
            }
            let now = ProcessInfo.processInfo.systemUptime
            switch next(after: end, reopened: reopened, retried: retried, now: now, lastReopen: lastReopen) {
            case .finish(let text):
                return text
            case .reopen(let delay, let event):
                if case .failedToStart = end {
                    retried = true
                } else {
                    reopened = true; retried = false; reopens += 1; lastReopen = now
                    // Counts only: never an address or a printer identity.
                    log.info("Direct camera opened a new stream session; reopens=\(reopens, privacy: .public) behind=\(end == .fellBehind, privacy: .public) slow=\(cap.slowLink, privacy: .public)")
                }
                if let event {
                    await sink.settle()
                    await events(event)
                }
                // Lets the closed connection release the printer's viewer slot.
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, sink.isOpen else { return "" }
            }
        }
    }

    /// What one read means for the session. `displayFailed`: the renderer
    /// failed; the session ends with that reason (StudioLANCameraFailureText.display).
    enum ChunkOutcome: Equatable { case keepReading, stopped, fellBehind, displayFailed }

    /// One read from the camera: decode it, measure how far behind live it
    /// is, and hand its pictures to the display. Synchronous on purpose: it
    /// cannot wait for the main actor, so a busy main thread never holds the
    /// reader (or the pictures) back. A read that falls too far behind is not
    /// shown; the last picture stays up while a new session starts.
    static func handle(_ chunk: Data, decoder: inout StudioLANCameraFrameDecoder, cap: inout StudioCameraLatencyCap,
                       sink: StudioCameraFrameSink, pace: inout StudioCameraPaceMeter, now: TimeInterval) throws -> ChunkOutcome {
        pace.received(chunk.count)
        let frames = try decoder.frames(from: chunk)
        guard !frames.isEmpty else { return sink.isOpen ? .keepReading : .stopped }
        var behind = false
        for frame in frames {
            if cap.observe(timestamp: frame.timestamp, shownAt: now) == .restart { behind = true; break }
        }
        pace.lag(cap.lag)
        if behind { return .fellBehind }
        let submitted = sink.submit(frames.map { .init(sample: $0.sample, timestamp: $0.timestamp, keyframe: $0.isKeyframe) })
        pace.arrived(shown: submitted.shown, skipped: submitted.skipped, sample: frames.last?.sample, at: now)
        if submitted.failed { return .displayFailed }
        return submitted.accepted ? .keepReading : .stopped
    }

    /// One RTSP session on one new connection through `proxy` (nil at home).
    private static func playOnce(host: String, serial: String, accessCode: String, chain: [Data], url: String,
                                 anchors: [SecCertificate], proxy: ProxyConfiguration?, cap: inout StudioCameraLatencyCap,
                                 afterCatchUp: Bool, sink: StudioCameraFrameSink,
                                 events: @escaping StudioLANCameraPlayer.StreamEvents) async -> SessionEnd {
        let session = StudioCameraTLSSession(host: host, serial: serial, intermediates: Array(chain.dropFirst()), anchors: anchors, proxy: proxy)
        var cseq = 0, sessionID: String?
        var auth: StudioRTSPDigestState?
        func send(_ method: String, _ uri: String, _ extra: [String] = []) async throws -> StudioRTSPResponse {
            cseq += 1
            var headers = extra
            if let sessionID { headers.append("Session: \(sessionID)") }
            if let answer = try auth?.answer(method: method, uri: uri) { headers.append("Authorization: \(answer)") }
            var response = try await session.exchange(StudioCameraAccessCheck.request(method: method, uri: uri, cseq: cseq, headers: headers), cseq: cseq)
            if response.status == 401, auth == nil {
                // One answer to the challenge, then the same request once more.
                auth = try StudioRTSPDigestState(challenges: response.headers["www-authenticate"] ?? [], password: accessCode)
                cseq += 1
                var again = extra
                if let sessionID { again.append("Session: \(sessionID)") }
                if let answer = try auth?.answer(method: method, uri: uri) { again.append("Authorization: \(answer)") }
                response = try await session.exchange(StudioCameraAccessCheck.request(method: method, uri: uri, cseq: cseq, headers: again), cseq: cseq)
            }
            return response
        }
        defer { session.close() }
        var playing = false
        do {
            try await session.open()
            let described = try await send("DESCRIBE", url, ["Accept: application/sdp"])
            guard described.status == 200 else {
                return .failedToStart(StudioLANCameraFailureText.response(status: described.status),
                                      retryable: StudioLANCameraFailureText.retryable(status: described.status))
            }
            guard let description = StudioLANCameraPlaybackDescription(response: described, requestedURL: url, host: host) else {
                return .failedToStart("The camera didn't provide a usable secure video address.", retryable: false)
            }
            let base = description.base, track = description.track
            guard track.codec == "H264" else { return .failedToStart(StudioLANCameraFailureText.unsupportedVideo, retryable: false) }
            let setup = try await send("SETUP", track.control, ["Transport: RTP/AVP/TCP;unicast;interleaved=0-1"])
            guard setup.status == 200, let header = setup.headers["session"]?.first else {
                return .failedToStart(StudioLANCameraFailureText.response(status: setup.status),
                                      retryable: StudioLANCameraFailureText.retryable(status: setup.status))
            }
            let parts = header.split(separator: ";")
            sessionID = parts.first.map { String($0).trimmingCharacters(in: .whitespaces) }
            let timeout = parts.dropFirst().compactMap { part -> Int? in
                let pair = part.split(separator: "="); return pair.count == 2 && pair[0].trimmingCharacters(in: .whitespaces) == "timeout" ? Int(pair[1]) : nil
            }.first ?? 60
            let play = try await send("PLAY", base, ["Range: npt=0.000-"])
            guard play.status == 200 else {
                return .failedToStart(StudioLANCameraFailureText.response(status: play.status),
                                      retryable: StudioLANCameraFailureText.retryable(status: play.status))
            }
            playing = true

            // Any stop after PLAY releases the printer's single viewer slot with a
            // short TEARDOWN. It runs detached because the stop usually cancels this
            // task, and a cancelled send is refused before anything is written.
            func teardown() async {
                cseq += 1
                var headers = ["Session: \(sessionID ?? "")"]
                if let answer = try? auth?.answer(method: "TEARDOWN", uri: base) { headers.append("Authorization: \(answer)") }
                let request = StudioCameraAccessCheck.request(method: "TEARDOWN", uri: base, cseq: cseq, headers: headers)
                await Task.detached { try? await session.send(request) }.value
            }
            var decoder = StudioLANCameraFrameDecoder(parameterSets: track.parameterSets, payloadType: track.payloadType)
            var keepAlive = ProcessInfo.processInfo.systemUptime
            cap.newSession(afterCatchUp: afterCatchUp)
            sink.newSession()
            var pace = StudioCameraPaceMeter(now: ProcessInfo.processInfo.systemUptime)
            // PLAY may share its TCP read with the first SPS/PPS/IDR packets.
            // Decode that tail immediately, even if the next read never arrives.
            var tail = session.takeLeftover()
            while !Task.isCancelled {
                let chunk: Data
                if let leftover = tail { chunk = leftover; tail = nil } else { chunk = try await session.receiveChunk(timeout: 3) }
                let now = ProcessInfo.processInfo.systemUptime
                let outcome = try handle(chunk, decoder: &decoder, cap: &cap, sink: sink, pace: &pace, now: now)
                if let slow = cap.slowLinkChange() { await events(.slowConnection(slow)) }
                switch outcome {
                case .keepReading: break
                case .stopped:
                    await teardown(); return .ended("")
                case .displayFailed:
                    // Its own words, even if the player's batched step reporting
                    // the failure has not run before this session's end does.
                    await teardown(); return .ended(StudioLANCameraFailureText.display)
                case .fellBehind:
                    // Closing this connection drops the backlog queued along the
                    // route; the new session starts at a keyframe. A moment for
                    // TEARDOWN to leave before the close resets a connection
                    // with unread data.
                    await teardown()
                    try? await Task.sleep(for: .milliseconds(150))
                    return .fellBehind
                }
                if let line = pace.report(at: now, longestMainWait: sink.takeLongestWait(), slowLink: cap.slowLink) {
                    log.info("\(line, privacy: .public)")
                }
                if now - keepAlive > Double(max(10, timeout / 2)) {
                    keepAlive = now
                    cseq += 1
                    var headers = ["Session: \(sessionID ?? "")"]
                    if let answer = try auth?.answer(method: "OPTIONS", uri: base) { headers.append("Authorization: \(answer)") }
                    try await session.send(StudioCameraAccessCheck.request(method: "OPTIONS", uri: base, cseq: cseq, headers: headers))
                }
            }
            // Stopped by the owner or the page: a short, best-effort TEARDOWN.
            await teardown()
            return .ended("")
        } catch {
            let text = StudioLANCameraFailureText.error(error)
            guard playing else { return .failedToStart(text, retryable: StudioLANCameraFailureText.retryable(error)) }
            return !Task.isCancelled && StudioLANCameraFailureText.connectionDropped(error) ? .lost(text) : .ended(text)
        }
    }
}

/// The camera's Digest challenge, answered per request (RFC 7616: the
/// method and URI change, the nonce count goes up). Built only from the one
/// challenge the camera sent; never downgraded to Basic.
struct StudioRTSPDigestState {
    private let challenges: [String]
    private let password: String
    private var count = 0
    private let cnonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")

    init(challenges: [String], password: String) throws {
        // Fails now (before any answer is sent) for a challenge Studio can't meet.
        _ = try StudioRTSPAuthentication.respond(to: challenges, password: password, uri: "rtsps://check/")
        self.challenges = challenges; self.password = password
    }

    mutating func answer(method: String, uri: String) throws -> String {
        count += 1
        return try StudioRTSPAuthentication.respond(to: challenges, password: password, uri: uri, cnonce: cnonce,
                                                    method: method, nonceCount: count).header
    }
}

/// The video layer inside SwiftUI.
struct StudioSampleLayerView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    var fullScreen = false

    final class Host: UIView {
        private(set) var video: AVSampleBufferDisplayLayer?
        private(set) var fullScreen = false
        private weak var returnHost: Host?
        private var awaitingLayout = false
        // Order requests on UIKit's main actor, not by when SwiftUI eventually
        // measures each replacement. Redraws and delayed layouts keep their order.
        private static var lastAttachment: UInt64 = 0
        private var attachment: UInt64 = 0

        /// The stream has one display layer. Fullscreen temporarily owns it;
        /// inline redraws register where it should return instead of stealing it.
        func attachVideo(_ video: AVSampleBufferDisplayLayer, fullScreen: Bool = false) {
            if self.video !== video {
                detachVideo()
                Self.lastAttachment += 1
                attachment = Self.lastAttachment
            }
            awaitingLayout = false
            self.video = video
            self.fullScreen = fullScreen
            if let owner = video.superlayer?.delegate as? Host, owner !== self {
                let inline = owner.fullScreen ? owner.returnHost : owner
                if fullScreen {
                    returnHost = inline
                } else {
                    if let inline, inline !== self, inline.video === video {
                        // A late callback from a departing tile must not take the
                        // picture or overwrite a newer full-screen return destination.
                        guard attachment > inline.attachment else { return }
                        if inline.window != nil && (window == nil || bounds.isEmpty) {
                            awaitingLayout = true
                            return
                        }
                    }
                    if owner.fullScreen { owner.returnHost = self; return }
                }
            }
            // Same object identity does not imply that this host still owns it.
            if video.superlayer !== layer { layer.addSublayer(video) }
            // The printer's picture is narrower than the tile. In the tile it fills the
            // frame edge to edge, losing a thin strip top and bottom (owner, 13 Nov 2026:
            // "i dont like these black bars to the left and right of the live feed").
            // Full screen shows all of it.
            let gravity: AVLayerVideoGravity = fullScreen ? .resizeAspect : .resizeAspectFill
            // No implicit animation: the picture takes its new framing at once,
            // inside the full-screen transition, instead of zooming by itself.
            CATransaction.begin(); CATransaction.setDisableActions(true)
            if video.videoGravity != gravity { video.videoGravity = gravity }
            video.frame = bounds
            CATransaction.commit()
        }

        func detachVideo() {
            let retiring = video
            let previousHost = returnHost
            video = nil; returnHost = nil; awaitingLayout = false
            // A late cleanup must not detach another host's current picture.
            guard let retiring, retiring.superlayer === layer else { return }
            retiring.removeFromSuperlayer()
            if fullScreen, let previousHost, previousHost.video === retiring {
                previousHost.attachVideo(retiring)
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if awaitingLayout, window != nil { setNeedsLayout() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if awaitingLayout, let video, window != nil, !bounds.isEmpty { attachVideo(video) }
            // A hidden inline host must not resize the fullscreen image either.
            if let video, video.superlayer === layer { video.frame = bounds }
        }
    }

    func makeUIView(context: Context) -> Host {
        let view = Host(); view.backgroundColor = .black
        view.clipsToBounds = true
        view.attachVideo(layer, fullScreen: fullScreen)
        view.isAccessibilityElement = true; view.accessibilityLabel = "Printer camera"
        return view
    }
    func updateUIView(_ view: Host, context: Context) { view.attachVideo(layer, fullScreen: fullScreen) }
    static func dismantleUIView(_ view: Host, coordinator: ()) { view.detachVideo() }
}

/// The Device page's camera card when the camera plays over the printer
/// connection's own route (home network, or the paired relay/direct link away
/// from home). It starts from Play (or Device's saved choice) and stops when it
/// hides or Studio leaves the screen.
struct StudioLANCameraView: View {
    @ObservedObject var player: StudioLANCameraPlayer
    let start: () -> Void
    /// False on the Device page, which keeps the player alive across its pages and stops it itself.
    var stopsOnDisappear = true
    /// The hairline above the section (left out when it is the first in its column).
    var divider = false
    var hero = false
    /// The owner tapped Stop: their choice to keep the camera off. Leaving the
    /// page or the background stop the player without calling this.
    var onOwnerStop: (() -> Void)? = nil
    /// Presentation is owned by Device; it reuses this player's existing stream.
    var onFullScreen: (() -> Void)? = nil
    var light: StudioCameraLightControl? = nil
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.studioPhoneAwayPictureHosted) private var pictureHosted

    private var running: Bool { player.phase == .live || player.phase == .connecting }
    var preservesAwayPreview = false
    private func ownerStop() { onOwnerStop?(); player.stop(preservingAwayPreview: preservesAwayPreview) }

    var body: some View {
        Group {
            if hero { heroVideo } else { standardCamera }
        }
        .onDisappear { if stopsOnDisappear { player.stop() } }
        .onChange(of: scenePhase) { _, phase in
            if StudioCameraScenePolicy.shouldStop(phase) { player.stop() }
        }
    }

    private var heroVideo: some View {
        StudioCameraHero(live: player.phase == .live, connecting: player.phase == .connecting,
                         stopping: player.phase == .stopping, unavailable: player.phase == .unavailable,
                         message: player.message, imageIdentifier: "device.camera.direct.image",
                         play: start, stop: { ownerStop() },
                         onFullScreen: onFullScreen, light: light,
                         // This route exists whenever this card shows (the printer
                         // connection carries it): after a failure the next step is
                         // another try, never a separate setup.
                         retryTitle: "Try again",
                         liveNote: StudioLANCameraRecoveryText.note(player.recovery, slowConnection: player.slowConnection)) {
            if !pictureHosted {
                StudioSampleLayerView(layer: player.layer)
                    .opacity(StudioLANCameraRecoveryText.note(player.recovery) == nil ? 1 : 0)
            }
        }
    }

    private var standardCamera: some View {
        StudioDeviceSection(divider: divider, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: StudioSpace.x8) {
                    Text("Camera").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text("Direct").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    Spacer(minLength: StudioSpace.x8)
                    Button {
                        if running { ownerStop() } else { start() }
                    } label: {
                        Label(running ? "Stop" : "Play", systemImage: running ? "stop.fill" : "play.fill")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textPrimary)
                            .padding(.horizontal, StudioSpace.x12)
                            .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(StudioPressStyle(fill: .clear))
                    .accessibilityLabel(running ? "Stop camera" : "Play camera")
                    .accessibilityIdentifier("device.camera.direct.play")
                }
                .frame(height: StudioSize.sectionHeader)
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(Color.black)
                    StudioSampleLayerView(layer: player.layer)
                        .opacity(player.phase == .live && StudioLANCameraRecoveryText.note(player.recovery) == nil ? 1 : 0)
                    if player.phase != .live {
                        VStack(spacing: StudioSpace.x8) {
                            if player.phase == .connecting { StudioCameraWaitingSymbol(tint: .white) } else { Image(systemName: "video.slash").font(.title2) }
                            Text(player.message ?? (player.phase == .connecting ? "Connecting to the camera…" : "Tap Play to view your printer."))
                                .studioFont(.footnote).multilineTextAlignment(.center)
                        }
                        .foregroundStyle(.white).padding(StudioSpace.x16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        let note = StudioLANCameraRecoveryText.note(player.recovery, slowConnection: player.slowConnection)
                        HStack(spacing: StudioSpace.x8) {
                            Circle().fill(note == nil ? StudioColor.liveDot : StudioColor.warning).frame(width: 8, height: 8)
                            Text(note ?? "Live").studioFont(.caption, weight: .semibold)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x4)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .padding(StudioSpace.x16)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(note ?? "Camera on")
                    }
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                // Large rounded corners (calm spec).
                .clipShape(RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
                .accessibilityIdentifier("device.camera.direct.image")
            }
        }
    }
}

/// A passive presentation of the current direct stream. Opening, closing or
/// returning to this view never starts another connection or changes owner intent.
struct StudioLANCameraFullScreen: View {
    @ObservedObject var player: StudioLANCameraPlayer
    let close: () -> Void
    var light: StudioCameraLightControl? = nil
    @Binding var framing: StudioCameraFraming
    @Environment(\.scenePhase) private var scenePhase

    private var placeholder: String {
        switch player.phase {
        case .stopped: return "Camera is off."
        case .connecting: return player.message ?? "Connecting to the camera…"
        case .stopping: return "Stopping camera…"
        case .unavailable: return player.message ?? "Camera unavailable."
        case .live: return ""
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            StudioCameraViewport(framing: $framing, imageSize: player.dimensions,
                                 identifier: "device.camera.direct.fullScreen.image") {
                StudioSampleLayerView(layer: player.layer, fullScreen: true)
            }
            .opacity(player.phase == .live && StudioLANCameraRecoveryText.note(player.recovery) == nil ? 1 : 0)
            .accessibilityHidden(player.phase != .live || StudioLANCameraRecoveryText.note(player.recovery) != nil)
            if player.phase != .live {
                VStack(spacing: StudioSpace.x12) {
                    if player.phase == .connecting || player.phase == .stopping {
                        StudioCameraWaitingSymbol(tint: .white)
                    } else {
                        Image(systemName: "video.slash").font(.title2).accessibilityHidden(true)
                    }
                    Text(placeholder).studioFont(.body).foregroundStyle(.white)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                .padding(StudioSpace.x20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("device.camera.direct.fullScreen.status")
            } else if let note = StudioLANCameraRecoveryText.note(player.recovery) {
                // Keep the display host attached while the old frame is hidden.
                HStack(spacing: StudioSpace.x8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text(note).studioFont(.footnote, weight: .semibold)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
                .background(Color.black.opacity(0.65), in: Capsule())
                .padding(StudioSpace.x20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("device.camera.direct.fullScreen.status")
            } else if player.slowConnection {
                // Calm and still: the picture plays on, a little behind live.
                HStack(spacing: StudioSpace.x8) {
                    Circle().fill(StudioColor.warning).frame(width: 8, height: 8)
                    Text(StudioLANCameraRecoveryText.slowConnection).studioFont(.footnote, weight: .semibold)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
                .background(Color.black.opacity(0.65), in: Capsule())
                .padding(StudioSpace.x20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(StudioLANCameraRecoveryText.slowConnectionDetail)
                .accessibilityIdentifier("device.camera.direct.fullScreen.status")
            }
            StudioCameraViewerControls(framing: $framing, close: close, light: light,
                                       pictureIsLive: player.phase == .live && StudioLANCameraRecoveryText.note(player.recovery) == nil)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.camera.direct.fullScreen")
        .onChange(of: player.awayLivePaused) { _, paused in
            if paused { close() }
        }
        .onChange(of: scenePhase) { _, phase in
            if StudioCameraScenePolicy.shouldStop(phase) { player.stop() }
        }
    }
}

/// The one status line while the picture is on screen: a new session being
/// opened behind it, or a route too slow for the stream.
enum StudioLANCameraRecoveryText {
    static let slowConnection = "Slow connection"
    static let slowConnectionDetail = "Slow connection. The camera picture may be a few seconds behind."

    static func note(_ recovery: StudioLANCameraPlayer.StreamEvent?) -> String? {
        switch recovery {
        case .catchingUp: return "Catching up…"
        case .reconnecting: return "Reconnecting…"
        case .slowConnection, nil: return nil
        }
    }

    /// A new session in progress says so first; otherwise a slow route.
    static func note(_ recovery: StudioLANCameraPlayer.StreamEvent?, slowConnection: Bool) -> String? {
        note(recovery) ?? (slowConnection ? Self.slowConnection : nil)
    }
}

/// Fixed playback messages only. Never expose response headers, endpoint
/// values, codec names, or an error's description to the owner.
/// This classifies presentation; it cannot start, stop or retry a session.
enum StudioLANCameraFailureText {
    static let invalidResponse = "Polyform Slicer couldn't read the camera's response."
    static let unsupportedVideo = "This camera's video format isn't supported yet."
    /// The display layer's renderer failed.
    static let display = "The camera picture couldn't be displayed."

    /// A 200 reaches this helper only when required SETUP metadata is missing.
    static func response(status: Int) -> String {
        switch status {
        case 401, 403: return "The printer refused camera access."
        case 200: return invalidResponse
        default: return "The camera couldn't start a video stream."
        }
    }

    static func error(_ error: any Error) -> String {
        if let failure = error as? StudioCameraAccessCheck.Failure {
            switch failure {
            case .endpoint: return "The printer doesn't report a usable camera address."
            case .trust: return "The camera's secure connection could not be verified."
            case .connection: return "The camera connection is unavailable."
            case .timeout: return "The camera didn't respond in time."
            // receiveRaw uses this case when the connection ends without data.
            case .response: return "The camera connection ended."
            case .challenge: return "Polyform Slicer couldn't complete camera sign-in."
            }
        }
        if let failure = error as? StudioRTSPError {
            switch failure {
            case .unsupportedChallenge, .malformedChallenge:
                return "Polyform Slicer couldn't complete camera sign-in."
            case .responseTooLarge, .malformedResponse, .wrongSequence, .unexpectedData, .invalidInput:
                return invalidResponse
            }
        }
        if error is NWError { return "The camera connection is unavailable." }
        return "The camera couldn't be opened."
    }

    /// A refusal (or an answer Studio can't use) is final; other statuses may
    /// mean the printer is still releasing its previous viewer.
    static func retryable(status: Int) -> Bool { ![200, 401, 403].contains(status) }

    /// Transport failures only: never a refusal, a trust failure or a bad answer.
    static func retryable(_ error: any Error) -> Bool {
        if let failure = error as? StudioCameraAccessCheck.Failure {
            return failure == .connection || failure == .timeout || failure == .response
        }
        return error is NWError
    }

    /// The connection itself went away (not a stalled read, which the player's
    /// watchdog owns, and not a refusal or a malformed answer).
    static func connectionDropped(_ error: any Error) -> Bool {
        if let failure = error as? StudioCameraAccessCheck.Failure {
            return failure == .connection || failure == .response
        }
        return error is NWError
    }
}
