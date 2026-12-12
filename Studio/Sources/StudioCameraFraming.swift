import CoreGraphics
import Foundation

/// Focus is a fraction of the decoded picture, so a new frame, resolution or orientation
/// can reuse the same point of interest without retaining any camera pixels.
struct StudioCameraFraming: Equatable {
    private(set) var zoom: CGFloat = 1
    private(set) var focus = CGPoint(x: 0.5, y: 0.5)

    /// A single-tap alternative to the existing double-tap gesture.
    mutating func inspectCenter() {
        zoom = 2
        focus = CGPoint(x: 0.5, y: 0.5)
    }

    static func fit(image: CGSize, in viewport: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, viewport.width > 0, viewport.height > 0 else { return .zero }
        let scale = min(viewport.width / image.width, viewport.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }

    func offset(fitted: CGSize, viewport: CGSize) -> CGSize {
        func axis(_ fraction: CGFloat, _ extent: CGFloat, _ visible: CGFloat) -> CGFloat {
            let limit = max(0, (extent * zoom - visible) / 2)
            return min(limit, max(-limit, (0.5 - fraction) * extent * zoom))
        }
        return CGSize(width: axis(focus.x, fitted.width, viewport.width),
                      height: axis(focus.y, fitted.height, viewport.height))
    }

    /// Map the picture under the previous touch centroid to the new one, then clamp
    /// at its edges. Letterboxed axes stay centered until zoom fills that dimension.
    mutating func adjust(by scale: CGFloat, from previous: CGPoint, to current: CGPoint,
                         fitted: CGSize, viewport: CGSize) {
        guard fitted.width > 0, fitted.height > 0, scale.isFinite, scale > 0 else { return }
        let oldOffset = offset(fitted: fitted, viewport: viewport)
        let newZoom = min(4, max(1, zoom * scale))
        let ratio = newZoom / zoom
        func focalPoint(_ from: CGFloat, _ to: CGFloat, _ offset: CGFloat,
                        _ extent: CGFloat, _ visible: CGFloat) -> CGFloat {
            let translated = to - visible / 2 - (from - visible / 2 - offset) * ratio
            let limit = max(0, (extent * newZoom - visible) / 2)
            return 0.5 - min(limit, max(-limit, translated)) / (extent * newZoom)
        }
        focus = CGPoint(x: focalPoint(previous.x, current.x, oldOffset.width, fitted.width, viewport.width),
                        y: focalPoint(previous.y, current.y, oldOffset.height, fitted.height, viewport.height))
        zoom = newZoom
    }
}

/// Stream sessions can change while the selected camera stays the same.
enum StudioFramedCamera: Equatable {
    case direct(serial: String)
    case companion(controller: UUID, printer: String)
}

struct StudioCameraInspection: Equatable {
    private(set) var camera: StudioFramedCamera?
    var framing = StudioCameraFraming()

    mutating func select(_ next: StudioFramedCamera?) {
        guard let next, camera != next else { return }
        camera = next
        framing = StudioCameraFraming()
    }
}
