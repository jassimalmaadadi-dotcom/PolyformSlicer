import SwiftUI
import UIKit
import Darwin

/// Frame intervals are measured against the display link's current target interval,
/// so both 60 Hz and 120 Hz displays (including refresh-rate changes) are supported.
struct StudioSettingsFrameAccumulator {
    private(set) var intervals = 0
    private(set) var invalidIntervals = 0
    private(set) var missedFrames = 0
    private(set) var maximumInterval = 0.0
    /// When the longest interval ended, as a timestamp.
    private(set) var maximumIntervalEnd = 0.0
    private var previous: Double?
    private(set) var finished = false

    mutating func observe(timestamp: Double, expectedInterval: Double) {
        guard !finished else { return }
        guard timestamp.isFinite, expectedInterval.isFinite, expectedInterval > 0 else {
            invalidIntervals += 1; previous = nil; return
        }
        guard let previous else { self.previous = timestamp; return }
        let interval = timestamp - previous
        guard interval.isFinite, interval > 0 else {
            invalidIntervals += 1; self.previous = nil; return
        }
        self.previous = timestamp
        intervals += 1
        if interval > maximumInterval { maximumInterval = interval; maximumIntervalEnd = timestamp }
        // Avoid integer overflow and unbounded work even on a broken timestamp.
        let slots = min(10_000.0, max(1.0, (interval / expectedInterval).rounded()))
        missedFrames += Int(slots) - 1
    }
    mutating func finish() { finished = true; previous = nil }
    mutating func resume() { finished = false; previous = nil }
}

@MainActor enum StudioSettingsScrollDiagnostics {
    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    /// Mounted regression tests count only the draft they own, so other
    /// panels in the test application's window cannot contaminate the result.
    static var panelBodyObserverForTesting: ((ObjectIdentifier) -> Void)?
    static var workspaceBodyObserverForTesting: ((ObjectIdentifier) -> Void)?
    static var presentationObserverForTesting: ((ObjectIdentifier, String, String) -> Void)?
    #endif

    static func recordWorkspaceBody(owner: AnyObject) {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        active?.workspace += 1
        #endif
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        workspaceBodyObserverForTesting?(ObjectIdentifier(owner))
        #endif
    }

    static func recordViewportUpdate(seconds: Double) {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        guard seconds.isFinite, seconds >= 0, let capture = active else { return }
        capture.viewportUpdates += 1
        capture.viewportUpdateSeconds += min(seconds, 60)
        capture.viewportUpdateMaximum = max(capture.viewportUpdateMaximum, min(seconds, 60))
        #endif
    }

    static func recordViewportDraw(seconds: Double) {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        guard seconds.isFinite, seconds >= 0, let capture = active else { return }
        capture.viewportDraws += 1
        capture.viewportDrawSeconds += min(seconds, 60)
        capture.viewportDrawMaximum = max(capture.viewportDrawMaximum, min(seconds, 60))
        #endif
    }

    static func recordPanelBody(owner: AnyObject) {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        active?.panel += 1
        #endif
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        panelBodyObserverForTesting?(ObjectIdentifier(owner))
        #endif
    }

    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    fileprivate struct Report: Codable, Sendable {
        let schema_version = 1
        let kind = "studio_settings_scroll"
        let finish_reason: String
        let duration_seconds: Double
        let frame_intervals: Int
        let invalid_intervals: Int
        let missed_frames: Int
        let maximum_frame_interval_seconds: Double
        /// Seconds from the gesture's start to the end of its longest frame interval.
        let maximum_frame_interval_at_seconds: Double?
        /// "touch", or "auto-<points per second>" for STUDIO_SIDEBAR_AUTOSCROLL.
        let source: String?
        let panel_body_count: Int
        let workspace_body_count: Int
        let viewport_update_count: Int
        let viewport_update_seconds: Double
        let viewport_update_maximum_seconds: Double
        let viewport_draw_count: Int
        let viewport_draw_seconds: Double
        let viewport_draw_maximum_seconds: Double
        let numeric_make_count: Int
        let numeric_make_seconds: Double
        let numeric_update_count: Int
        let numeric_update_seconds: Double
        /// The whole process's CPU time during the gesture (all threads), its
        /// footprint at the end and the device's thermal state, so background
        /// work or pressure behind a dropped frame shows beside it.
        let process_cpu_seconds: Double?
        let phys_footprint_end_bytes: UInt64?
        let thermal_state: String?
    }
    fileprivate final class Capture {
        let started = CACurrentMediaTime()
        var source = "touch"
        let counters = StudioSliceResourceSampler.readCounters()
        var frames = StudioSettingsFrameAccumulator()
        var panel = 0, make = 0, update = 0
        var workspace = 0, viewportUpdates = 0, viewportDraws = 0
        var viewportUpdateSeconds = 0.0, viewportUpdateMaximum = 0.0
        var viewportDrawSeconds = 0.0, viewportDrawMaximum = 0.0
        var makeSeconds = 0.0, updateSeconds = 0.0
    }
    fileprivate static var active: Capture?
    static func recordNumericMake(seconds: Double) {
        guard seconds.isFinite, seconds >= 0, let capture = active else { return }
        capture.make += 1; capture.makeSeconds += min(seconds, 60)
    }
    static func recordNumericUpdate(seconds: Double) {
        guard seconds.isFinite, seconds >= 0, let capture = active else { return }
        capture.update += 1; capture.updateSeconds += min(seconds, 60)
    }
    private static let outputQueue = DispatchQueue(label: "org.polyform.Studio.scroll-resource-output", qos: .utility)
    fileprivate static func write(_ report: Report) {
        outputQueue.async {
            do {
                let directory = StudioSliceResourceSampler.defaultDiagnosticDirectory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                var info = stat()
                guard directory.resolvingSymlinksInPath().standardizedFileURL == directory.standardizedFileURL,
                      lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                      info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { return }
                let prefix = "scroll-resource-"
                guard try FileManager.default.contentsOfDirectory(atPath: directory.path)
                    .filter({ $0.hasPrefix(prefix) && $0.hasSuffix(".json") }).count < 512 else { return }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(report)
                guard data.count <= 8192 else { return }
                let file = directory.appendingPathComponent(prefix + UUID().uuidString.lowercased() + ".json")
                let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { return }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                try handle.write(contentsOf: data); try handle.synchronize()
            } catch { return }
        }
    }
    #else
    static func recordNumericMake(seconds: Double) {}
    static func recordNumericUpdate(seconds: Double) {}
    #endif
}

/// Attach as a background of the outer sidebar content. This observer does not
/// change the scroll view delegate, gesture configuration, or hit testing.
struct StudioSettingsScrollProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.attach() }
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.detach() }

    final class Probe: UIView {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        private weak var scroll: UIScrollView?
        private var displayLink: CADisplayLink?
        private var idleSince: Double?
        override init(frame: CGRect) { super.init(frame: frame); isUserInteractionEnabled = false }
        required init?(coder: NSCoder) { super.init(coder: coder); isUserInteractionEnabled = false }
        override func didMoveToWindow() { super.didMoveToWindow(); attach() }
        override func layoutSubviews() { super.layoutSubviews(); attach() }
        func attach() {
            guard window != nil else { detach(); return }
            var ancestor = superview
            var found: UIScrollView?
            while let view = ancestor {
                if let candidate = view as? UIScrollView { found = candidate; break }
                ancestor = view.superview
            }
            guard found !== scroll else { return }
            detach()
            scroll = found
            found?.panGestureRecognizer.addTarget(self, action: #selector(pan(_:)))
            if Self.autoScroll, found != nil { scheduleAutoScroll() }
        }
        // STUDIO_SIDEBAR_AUTOSCROLL=1: 12 s after the sidebar settles, scroll it
        // without touches (no test runner on the main thread): down and up at
        // 150 then 600 points a second, each leg captured like a gesture.
        static let autoScroll = ProcessInfo.processInfo.environment["STUDIO_SIDEBAR_AUTOSCROLL"] == "1"
        private var autoTimer: Timer?, autoLink: CADisplayLink?
        private var autoLegs: [(speed: Double, down: Bool)] = [], autoStart = 0.0, autoFrom = 0.0, autoLength = 0.0
        private func scheduleAutoScroll() {
            autoTimer?.invalidate()
            autoTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.autoLegs = [150, 150, 150, 150, 600, 600, 600, 600].enumerated().map { (Double($0.element), $0.offset % 2 == 0) }
                    self.nextAutoLeg()
                }
            }
        }
        private func nextAutoLeg() {
            guard let scroll, !autoLegs.isEmpty else { autoLink?.invalidate(); autoLink = nil; return }
            let leg = autoLegs.removeFirst()
            let room = max(0, scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
            autoFrom = scroll.contentOffset.y
            autoLength = leg.down ? min(1500, room - autoFrom) : -min(1500, autoFrom + scroll.adjustedContentInset.top)
            guard abs(autoLength) > 50 else { nextAutoLeg(); return }
            autoStart = CACurrentMediaTime()
            let capture = StudioSettingsScrollDiagnostics.Capture(); capture.source = "auto-\(Int(leg.speed))"
            StudioSettingsScrollDiagnostics.active = capture
            let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
            displayLink = link; link.add(to: .main, forMode: .common)
            let driver = CADisplayLink(target: self, selector: #selector(autoStep(_:)))
            autoLink?.invalidate(); autoLink = driver; driver.add(to: .main, forMode: .common)
            autoSpeed = leg.speed
        }
        private var autoSpeed = 150.0
        @objc private func autoStep(_ link: CADisplayLink) {
            guard let scroll, autoLink === link else { return }
            let travelled = min(abs(autoLength), (CACurrentMediaTime() - autoStart) * autoSpeed)
            scroll.contentOffset.y = autoFrom + (autoLength < 0 ? -travelled : travelled)
            if travelled >= abs(autoLength) {
                link.invalidate(); autoLink = nil
                finish(reason: "auto")
                Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.nextAutoLeg() } }
            }
        }
        func detach() {
            scroll?.panGestureRecognizer.removeTarget(self, action: #selector(pan(_:)))
            finish(reason: "dismantled")
            scroll = nil
        }
        @objc private func pan(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began {
                if StudioSettingsScrollDiagnostics.active == nil {
                    StudioSettingsScrollDiagnostics.active = .init()
                    let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
                    displayLink = link; link.add(to: .main, forMode: .common)
                }
                idleSince = nil
            } else if gesture.state == .cancelled || gesture.state == .failed {
                finish(reason: "cancelled")
            }
        }
        @objc private func frame(_ link: CADisplayLink) {
            guard let capture = StudioSettingsScrollDiagnostics.active, displayLink === link else { return }
            let now = CACurrentMediaTime()
            capture.frames.observe(timestamp: link.timestamp, expectedInterval: link.targetTimestamp - link.timestamp)
            if now - capture.started >= 60 { finish(reason: "limit"); return }
            if autoLink != nil || scroll?.isDragging == true || scroll?.isDecelerating == true || scroll?.panGestureRecognizer.state == .changed {
                idleSince = nil
            } else if let idleSince {
                if now - idleSince >= 0.25 { finish(reason: "idle") }
            } else { idleSince = now }
        }
        private func finish(reason: String) {
            guard displayLink != nil, let capture = StudioSettingsScrollDiagnostics.active else { return }
            displayLink?.invalidate(); displayLink = nil; idleSince = nil
            StudioSettingsScrollDiagnostics.active = nil
            capture.frames.finish()
            let duration = CACurrentMediaTime() - capture.started
            guard duration.isFinite, duration >= 0 else { return }
            let end = StudioSliceResourceSampler.readCounters()
            let cpu = capture.counters.flatMap { start in end.map {
                ($0.userCPUSeconds + $0.systemCPUSeconds) - (start.userCPUSeconds + start.systemCPUSeconds) } }
            StudioSettingsScrollDiagnostics.write(.init(finish_reason: reason, duration_seconds: duration,
                frame_intervals: capture.frames.intervals, invalid_intervals: capture.frames.invalidIntervals,
                missed_frames: capture.frames.missedFrames, maximum_frame_interval_seconds: capture.frames.maximumInterval,
                maximum_frame_interval_at_seconds: capture.frames.maximumIntervalEnd > 0 ? capture.frames.maximumIntervalEnd - capture.started : nil,
                source: capture.source,
                panel_body_count: capture.panel, workspace_body_count: capture.workspace,
                viewport_update_count: capture.viewportUpdates, viewport_update_seconds: capture.viewportUpdateSeconds,
                viewport_update_maximum_seconds: capture.viewportUpdateMaximum,
                viewport_draw_count: capture.viewportDraws, viewport_draw_seconds: capture.viewportDrawSeconds,
                viewport_draw_maximum_seconds: capture.viewportDrawMaximum,
                numeric_make_count: capture.make, numeric_make_seconds: capture.makeSeconds,
                numeric_update_count: capture.update, numeric_update_seconds: capture.updateSeconds,
                process_cpu_seconds: cpu.map { max(0, $0) }, phys_footprint_end_bytes: end?.physicalFootprint,
                thermal_state: StudioSliceResourceSampler.readDeviceContext()?.thermal_state))
        }
        #else
        func attach() {}
        func detach() {}
        #endif
    }
}
