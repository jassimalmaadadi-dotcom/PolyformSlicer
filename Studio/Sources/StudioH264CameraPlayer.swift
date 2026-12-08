import AVFoundation
import CoreMedia
import Foundation

/// An admitted viewer can be closed while its media reader is still unwinding.
@MainActor private final class StudioH264ViewerLease {
    let api: any StudioControllerAPI
    private var closing = false
    private var viewerID: UUID?
    private var release: Task<Bool, Never>?

    init(api: any StudioControllerAPI) { self.api = api }

    func admitted(_ id: UUID) {
        viewerID = id
        if closing { _ = close() }
    }

    @discardableResult func close() -> Task<Bool, Never>? {
        closing = true
        guard let id = viewerID else { return release }
        viewerID = nil
        let api = self.api
        release = Task {
            do { try await api.stopH264Camera(sessionID: id); return true }
            catch { return false }
        }
        return release
    }
}

/// One native remote stream and one hardware display layer. The owner reuses
/// this exact layer in fullscreen; timestamps keep the camera's real cadence.
@MainActor final class StudioH264CameraPlayer {
    enum Phase { case connecting, live, stopping, stopped, unavailable }
    enum End: Sendable { case finished, retryFirstPicture }
    private enum DeadlineFailure { case unavailable, staleFrame, noFirstPicture }
    let layer: AVSampleBufferDisplayLayer
    private let clock: () -> Double
    private let enqueue: (CMSampleBuffer) -> Void
    private let ready: () -> Bool
    private let failed: () -> Bool
    private let accepting: () -> Bool
    private let firstPictureSeconds: Double
    private var task: Task<End, Never>?
    private var watchdog: Task<Void, Never>?
    private var playbackMetrics: Task<Void, Never>?
    private var deadlineFailure: DeadlineFailure?
    private var retired: Task<Void, Never>?
    private var generation = UUID()
    private var clockBound: StudioH264ClockBound?
    private var configurationReceivedAt: Double?
    var pictureSize: CGSize? { format.map { CGSize(width: $0.width, height: $0.height) } }
    private var format: StudioH264Configuration?
    private var description: CMVideoFormatDescription?
    private var lastRTP: UInt32?
    private var ticks: Int64 = 0
    private var timebase: CMTimebase?
    private var lastAdvance: Double?
    private var firstFrame = false
    private var update: ((Phase, String?) -> Void)?

    init(clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         enqueue: ((CMSampleBuffer) -> Void)? = nil, ready: (() -> Bool)? = nil, failed: (() -> Bool)? = nil,
         accepting: (() -> Bool)? = nil, firstPictureSeconds: Double = 15) {
        let video = AVSampleBufferDisplayLayer(); video.videoGravity = .resizeAspect
        layer = video; self.clock = clock
        self.enqueue = enqueue ?? { video.sampleBufferRenderer.enqueue($0) }
        self.ready = ready ?? { video.isReadyForDisplay && video.sampleBufferRenderer.status == .rendering }
        self.failed = failed ?? { video.sampleBufferRenderer.status == .failed }
        self.accepting = accepting ?? { video.sampleBufferRenderer.isReadyForMoreMediaData }
        self.firstPictureSeconds = firstPictureSeconds
    }

    @discardableResult func start(api: any StudioControllerAPI, controller: UUID, session: UUID, printer: String,
               measurePhoneAway: Bool = false, watchStartedAt: Double? = nil, canRetryFirstPicture: Bool = false,
               update: @escaping (Phase, String?) -> Void) -> Task<End, Never>? {
        guard task == nil, retired == nil else { return nil }
        let epoch = UUID(); generation = epoch; self.update = update
        format = nil; description = nil; lastRTP = nil; ticks = 0
        clockBound = nil; configurationReceivedAt = nil; lastAdvance = nil; firstFrame = false; deadlineFailure = nil
        let started = clock()
        let pictureStarted = watchStartedAt ?? started
        update(.connecting, nil)
        let lease = StudioH264ViewerLease(api: api)
        task = Task { [weak self] in
            var retryFirstPicture = false
            var terminalMessage = "The camera stream ended. Tap Play to view again."
            do {
                try await withTaskCancellationHandler {
                    guard let self else { throw CancellationError() }
                    await self.flush()
                    try Task.checkCancellation()
                    guard (0..<self.firstPictureSeconds).contains(self.clock() - pictureStarted) else { throw StudioCameraError.unavailable }
                    let opened = try await api.startH264Camera(controllerID: controller, sessionID: session, printerID: printer)
                    lease.admitted(opened.session_id)
                    guard !Task.isCancelled, self.generation == epoch, opened.printer_id == printer,
                          ["awaiting_frame", "available"].contains(opened.state) else { throw StudioCameraError.changedSource }
                    try await self.heartbeat(api: api, viewer: opened, epoch: epoch)
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask { @MainActor @Sendable [weak self, lease, opened] in
                            try await lease.api.streamH264Camera(sessionID: opened.session_id, printerID: printer) { [weak self] record in
                                guard let self, !Task.isCancelled, self.generation == epoch else { throw CancellationError() }
                                try self.receive(record)
                            }
                        }
                        group.addTask { @MainActor @Sendable [weak self, lease, opened] in
                            while !Task.isCancelled {
                                try await Task.sleep(for: .seconds(2))
                                guard let self, self.generation == epoch else { throw CancellationError() }
                                try await self.heartbeat(api: lease.api, viewer: opened, epoch: epoch)
                            }
                        }
                        defer { group.cancelAll() }
                        do { _ = try await group.next() }
                        catch {
                            if self.deadlineFailure == .noFirstPicture, Self.isCancellation(error) {
                                // A terminal heartbeat or parser error may have finished
                                // alongside the reader cancellation. It takes precedence.
                                group.cancelAll()
                                while let result = await group.nextResult() {
                                    if case .failure(let terminal) = result, !Self.isCancellation(terminal) { throw terminal }
                                }
                            }
                            throw error
                        }
                    }
                } onCancel: {
                    Task { @MainActor in lease.close() }
                }
            } catch {
                // A timeout only qualifies if it was our no-picture watchdog
                // that cancelled the reader, never a rejection from the stream.
                retryFirstPicture = Self.isCancellation(error) && self?.deadlineFailure == .noFirstPicture &&
                    self?.lastAdvance == nil
                if !Task.isCancelled || self?.deadlineFailure != nil {
                    terminalMessage = (self?.deadlineFailure == .staleFrame || (error as? StudioCameraError) == .staleFrame)
                        ? "The camera stopped updating. Check the connection and tap Play."
                        : "Camera unavailable. Check the connection and tap Play."
                }
            }
            if let self, self.generation == epoch {
                self.watchdog?.cancel(); self.watchdog = nil
                self.playbackMetrics?.cancel(); self.playbackMetrics = nil
                if !retryFirstPicture { self.update?(.stopping, terminalMessage) }
            }
            // Release is deliberately independent of reader cancellation. The
            // next explicit Play cannot pass the retired lease's cleanup.
            if let cleanup = lease.close() {
                if !(await cleanup.value) { retryFirstPicture = false }
            } else { retryFirstPicture = false }
            await self?.flush()
            guard let self, self.generation == epoch else { return .finished }
            self.task = nil
            if retryFirstPicture { return .retryFirstPicture }
            self.update?(.unavailable, terminalMessage)
            return .finished
        }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, self.generation == epoch else { return }
                let now = self.clock(), elapsed = now - started
                let pictureElapsed = now - pictureStarted
                let expired = !elapsed.isFinite || elapsed < 0 || elapsed > 600 ||
                    (!self.firstFrame && pictureElapsed >= self.firstPictureSeconds) || self.failed()
                let stale = self.lastAdvance.map { !now.isFinite || now < $0 || now - $0 >= 3 } ?? false
                if expired || stale {
                    self.deadlineFailure = stale ? .staleFrame : .unavailable
                    self.task?.cancel(); return
                }
                // The existing first-picture budget is shared by both attempts.
                // Give an authenticated stream a third of that budget after its
                // format arrives, and leave at least a third for the retry.
                let window = self.firstPictureSeconds / 3
                if canRetryFirstPicture, !self.firstFrame, self.lastAdvance == nil,
                   let configured = self.configurationReceivedAt, now - configured >= window,
                   pictureElapsed <= self.firstPictureSeconds - window {
                    self.deadlineFailure = .noFirstPicture
                    self.task?.cancel(); return
                }
                if self.lastAdvance != nil, self.ready(), !self.firstFrame {
                    self.firstFrame = true; self.update?(.live, nil)
                    if measurePhoneAway {
                        StudioPhoneCameraMetrics.firstPicture(seconds: pictureElapsed, transport: "companion")
                        self.playbackMetrics = StudioPhoneCameraMetrics.observe(self.layer, transport: "companion") { [weak self] in
                            self?.format.map { CGSize(width: $0.width, height: $0.height) }
                        }
                    }
                }
            }
        }
        return task
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    @discardableResult func stop() -> Task<Void, Never>? {
        generation = UUID(); update = nil
        watchdog?.cancel(); watchdog = nil
        playbackMetrics?.cancel(); playbackMetrics = nil
        task?.cancel()
        let old = task, retiring = retired; task = nil
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        lastAdvance = nil; clockBound = nil; firstFrame = false
        guard old != nil || retiring != nil else { return nil }
        let epoch = generation
        let cleanup = Task { [weak self] in
            _ = await old?.value
            await retiring?.value
            await self?.flush()
            guard let self, self.generation == epoch else { return }
            self.retired = nil
        }
        retired = cleanup
        return cleanup
    }

    private func flush() async {
        // An empty renderer has no queued media or timebase to flush. In the
        // simulator AVFoundation may never deliver its completion until the
        // layer is displayed; waiting here would prevent the first lease.
        guard timebase != nil else { layer.controlTimebase = nil; return }
        await withCheckedContinuation { continuation in
            layer.sampleBufferRenderer.flush(removingDisplayedImage: true) { continuation.resume() }
        }
        layer.controlTimebase = nil; timebase = nil
    }

    private func heartbeat(api: any StudioControllerAPI, viewer: StudioCameraSession, epoch: UUID) async throws {
        let nonce = UUID(), sent = clock()
        let value = try await api.heartbeatH264Camera(sessionID: viewer.session_id, nonce: nonce)
        let received = clock()
        guard !Task.isCancelled, generation == epoch, value.sessionID == viewer.session_id,
              value.printerID == viewer.printer_id, value.nonce == nonce else { throw StudioCameraError.changedSource }
        clockBound = try .init(sent: sent, received: received, server: value.serverMonotonic)
    }

    private func receive(_ record: StudioH264CameraRecord) throws {
        switch record {
        case .configuration(let value):
            guard let description = StudioH264SampleMaker.makeFormat(sps: value.sps, pps: value.pps) else { throw StudioCameraError.invalidFrame }
            if configurationReceivedAt == nil { configurationReceivedAt = clock() }
            if format?.id != value.id {
                layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
                layer.controlTimebase = nil; timebase = nil; lastRTP = nil; ticks = 0
            }
            format = value; self.description = description
        case .picture(let value):
            guard let format, value.formatID == format.id, let description, let clockBound else { throw StudioCameraError.invalidFrame }
            let now = clock()
            let age = try clockBound.worstAge(serverReceipt: value.receivedMonotonic, now: now)
            guard age + 0.1 <= 2.5, !failed() else { throw StudioCameraError.staleFrame }
            if let lastRTP {
                let delta = value.timestamp &- lastRTP
                guard delta > 0, delta < 0x8000_0000,
                      ticks <= Int64.max - Int64(delta) else { throw StudioCameraError.invalidFrame }
                ticks += Int64(delta)
            } else {
                guard value.isIDR else { throw StudioCameraError.invalidFrame }
                ticks = 0
                var base: CMTimebase?
                guard CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &base) == noErr,
                      let base else { throw StudioCameraError.unavailable }
                CMTimebaseSetTime(base, time: CMTime(seconds: -0.1, preferredTimescale: 90_000))
                CMTimebaseSetRate(base, rate: 1)
                timebase = base; layer.controlTimebase = base
            }
            guard accepting() else { throw StudioCameraError.staleFrame }
            let sample = try Self.sample(value, format: description, ticks: ticks)
            enqueue(sample)
            lastRTP = value.timestamp
            lastAdvance = now - age
        case .closed: throw StudioCameraError.unavailable
        case .failed: throw StudioCameraError.unavailable
        }
    }

    static func sample(_ value: StudioH264Picture, format: CMVideoFormatDescription, ticks: Int64) throws -> CMSampleBuffer {
        var avcc = Data()
        for nal in value.nals {
            var count = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &count) { avcc.append(contentsOf: $0) }; avcc.append(nal)
        }
        guard !avcc.isEmpty, avcc.count <= StudioH264CameraDecoder.maximumPayload else { throw StudioCameraError.invalidFrame }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0,
            blockBufferOut: &block) == noErr, let block else { throw StudioCameraError.invalidFrame }
        let copied = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copied == noErr else { throw StudioCameraError.invalidFrame }
        var size = avcc.count, sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: ticks, timescale: 90_000), decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { throw StudioCameraError.invalidFrame }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let first = attachments.first {
            first[kCMSampleAttachmentKey_NotSync] = !value.isIDR
        }
        return sample
    }
}
