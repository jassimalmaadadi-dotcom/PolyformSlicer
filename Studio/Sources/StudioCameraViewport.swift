import SwiftUI
import UIKit

/// Only the picture transforms. The status and controls are siblings above this viewport.
struct StudioCameraViewport<Picture: View>: View {
    @Binding var framing: StudioCameraFraming
    let imageSize: CGSize?
    let identifier: String
    @ViewBuilder var picture: () -> Picture

    var body: some View {
        GeometryReader { geometry in
            let viewport = geometry.size
            let fitted = StudioCameraFraming.fit(image: imageSize ?? viewport, in: viewport)
            let offset = framing.offset(fitted: fitted, viewport: viewport)
            let center = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
            ZStack {
                picture()
                    .frame(width: fitted.width, height: fitted.height)
                    .scaleEffect(framing.zoom)
                    .offset(offset)
                    .accessibilityHidden(true)
                StudioCameraTouches(adjust: { scale, previous, current in
                    framing.adjust(by: scale, from: previous, to: current, fitted: fitted, viewport: viewport)
                }, doubleTap: { point in
                    if framing.zoom > 1 { framing = StudioCameraFraming() }
                    else { framing.adjust(by: 2, from: point, to: point, fitted: fitted, viewport: viewport) }
                })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Printer camera image")
                .accessibilityValue(Text(Double(framing.zoom), format: .percent.precision(.fractionLength(0))))
                .accessibilityHint("Pinch or double-tap to zoom. Drag to pan.")
                .accessibilityAdjustableAction { direction in
                    framing.adjust(by: direction == .increment ? 2 : 0.5, from: center, to: center,
                                   fitted: fitted, viewport: viewport)
                }
                .accessibilityIdentifier(identifier)
            }
            .frame(width: viewport.width, height: viewport.height)
            .clipped()
        }
    }
}

private struct StudioCameraTouches: UIViewRepresentable {
    let adjust: (CGFloat, CGPoint, CGPoint) -> Void
    let doubleTap: (CGPoint) -> Void

    final class TouchView: UIView {
        var adjust: ((CGFloat, CGPoint, CGPoint) -> Void)?
        var doubleTap: ((CGPoint) -> Void)?
        private var lastPinch: CGPoint?

        override init(frame: CGRect) {
            super.init(frame: frame)
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
            pan.maximumNumberOfTouches = 1
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(pinch)
            addGestureRecognizer(pan)
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { nil }

        @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
            let location = gesture.location(in: self)
            switch gesture.state {
            case .began, .changed:
                guard gesture.numberOfTouches == 2 else { lastPinch = nil; return }
                adjust?(gesture.scale, lastPinch ?? location, location)
                gesture.scale = 1
                lastPinch = location
            default: lastPinch = nil
            }
        }

        @objc private func panned(_ gesture: UIPanGestureRecognizer) {
            guard gesture.state == .began || gesture.state == .changed else { return }
            adjust?(1, .zero, gesture.translation(in: self))
            gesture.setTranslation(.zero, in: self)
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) { doubleTap?(gesture.location(in: self)) }
    }

    func makeUIView(context: Context) -> TouchView { TouchView() }
    func updateUIView(_ view: TouchView, context: Context) {
        view.adjust = adjust
        view.doubleTap = doubleTap
    }
}

struct StudioCameraViewerControls: View {
    @Binding var framing: StudioCameraFraming
    let close: () -> Void
    var light: StudioCameraLightControl?
    let pictureIsLive: Bool

    var body: some View {
        HStack(spacing: StudioSpace.x8) {
            if pictureIsLive {
                if framing.zoom == 1 {
                    Button { framing.inspectCenter() } label: {
                        Text("2×").font(.headline).frame(minWidth: 48, minHeight: StudioSize.minimumTarget)
                            .background(.black.opacity(0.72), in: Capsule())
                    }
                    .accessibilityLabel("Zoom in two times")
                    .accessibilityHint("You can also pinch or double-tap the picture.")
                    .accessibilityIdentifier("device.camera.fullScreen.zoom")
                } else {
                    Text(Double(framing.zoom), format: .percent.precision(.fractionLength(0)))
                        .font(.footnote.monospacedDigit()).padding(.horizontal, 8)
                        .frame(minHeight: StudioSize.minimumTarget)
                        .background(.black.opacity(0.72), in: Capsule())
                        .accessibilityIdentifier("device.camera.fullScreen.scale")
                }
            }
            Button {
                framing = StudioCameraFraming()
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                    .background(.black.opacity(0.65), in: Circle())
            }
            .accessibilityLabel("Reset to fit")
            .accessibilityIdentifier("device.camera.fullScreen.fit")
            .disabled(framing.zoom == 1)
            .opacity(framing.zoom == 1 ? 0.6 : 1)
            if let light { StudioCameraLightButton(light: light) }
            Button(action: close) {
                Text("Done").studioFont(.bodyStrong)
                    .padding(.horizontal, StudioSpace.x16)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .background(.black.opacity(0.65), in: Capsule())
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("device.camera.fullScreen.done")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(StudioSpace.x12)
    }
}
