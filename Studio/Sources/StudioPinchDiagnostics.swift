import Foundation
import QuartzCore
import Darwin

/// Diagnostics builds only: how quickly a canvas pinch answers. For each
/// pinch it records the second finger's touch, the recognizer's start (and
/// how long that handler took), the first zoom step and the first canvas
/// frame after it, and the longest gap between canvas draws in the second
/// after the fingers landed. Written as Diagnostics/build-N/pinch-*.json.
@MainActor enum StudioPinchDiagnostics {
    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    private struct Report: Codable {
        let schema_version = 1
        let kind = "studio_pinch"
        let preview: Bool
        let fingers_to_began_ms: Double?
        let began_handler_ms: Double
        let began_to_first_zoom_ms: Double?
        let scale_at_first_zoom: Double?
        let first_zoom_to_frame_ms: Double?
        let draws_first_second: Int
        let longest_draw_gap_ms: Double
        let longest_draw_ms: Double
    }
    private final class Pinch {
        var preview = false
        var fingers: Double?, began = 0.0, handler = 0.0
        var firstZoom: Double?, scale: Double?, firstFrame: Double?
        var lastDraw: Double?, draws = 0, longestGap = 0.0, longestDraw = 0.0
    }
    private static var current: Pinch?
    private static var fingersDown: Double?

    /// The canvas saw a second finger (UIEvent timestamps share CACurrentMediaTime's clock).
    static func fingers(at timestamp: Double) { fingersDown = timestamp }
    static func began(preview: Bool, started: Double) {
        let pinch = Pinch()
        pinch.preview = preview; pinch.fingers = fingersDown; pinch.began = started
        pinch.handler = CACurrentMediaTime() - started
        current = pinch; fingersDown = nil
    }
    static func zoomed(scale: Double) {
        guard let pinch = current, pinch.firstZoom == nil else { return }
        pinch.firstZoom = CACurrentMediaTime(); pinch.scale = scale
    }
    /// After a canvas frame is encoded and presented; `seconds` is its CPU time.
    static func drew(seconds: Double) {
        guard let pinch = current else { return }
        let now = CACurrentMediaTime()
        if pinch.firstZoom != nil, pinch.firstFrame == nil { pinch.firstFrame = now }
        if let last = pinch.lastDraw { pinch.longestGap = max(pinch.longestGap, now - last) }
        pinch.lastDraw = now; pinch.draws += 1; pinch.longestDraw = max(pinch.longestDraw, seconds)
        if now - (pinch.fingers ?? pinch.began) > 1 { finish() }
    }
    static func ended() { if current?.firstFrame != nil { finish() } }
    private static func finish() {
        guard let pinch = current else { return }
        current = nil
        let ms = { (value: Double) in (value * 10_000).rounded() / 10 }
        let report = Report(preview: pinch.preview, fingers_to_began_ms: pinch.fingers.map { ms(pinch.began - $0) },
            began_handler_ms: ms(pinch.handler), began_to_first_zoom_ms: pinch.firstZoom.map { ms($0 - pinch.began) },
            scale_at_first_zoom: pinch.scale, first_zoom_to_frame_ms: pinch.firstZoom.flatMap { zoom in pinch.firstFrame.map { ms($0 - zoom) } },
            draws_first_second: pinch.draws, longest_draw_gap_ms: ms(pinch.longestGap), longest_draw_ms: ms(pinch.longestDraw))
        outputQueue.async {
            let directory = StudioSliceResourceSampler.defaultDiagnosticDirectory
            guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                             attributes: [.posixPermissions: 0o700])) != nil,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path),
                  names.filter({ $0.hasPrefix("pinch-") }).count < 256,
                  let data = try? JSONEncoder().encode(report) else { return }
            let file = directory.appendingPathComponent("pinch-" + UUID().uuidString.lowercased() + ".json")
            let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try? handle.write(contentsOf: data); try? handle.close()
        }
    }
    private static let outputQueue = DispatchQueue(label: "org.polyform.Studio.pinch-output", qos: .utility)
    #else
    static func fingers(at timestamp: Double) {}
    static func began(preview: Bool, started: Double) {}
    static func zoomed(scale: Double) {}
    static func drew(seconds: Double) {}
    static func ended() {}
    #endif
}
