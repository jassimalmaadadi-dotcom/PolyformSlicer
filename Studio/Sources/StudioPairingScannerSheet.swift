import SwiftUI
import UIKit
@preconcurrency import AVFoundation

/// The compact v3 entry replaces only the six-digit entry region. v2 keeps its existing keypad.
struct StudioPairingScanActions: View {
    let scan: () -> Void
    let manual: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Text("Scan the code shown in Polyform Slicer Companion.")
                .studioFont(.body).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
            Button(action: scan) {
                Label("Scan the code", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
            }
            .buttonStyle(.studioPrimary).accessibilityIdentifier("pairing.scan.open")
            Button("Type a code instead", action: manual)
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                .foregroundStyle(StudioColor.accentText).accessibilityIdentifier("pairing.scan.manual")
        }
    }
}

struct StudioPairingScannerSheet: View {
    @StateObject private var model: StudioPairingScannerModel
    @ScaledMetric(relativeTo: .footnote) private var noticeReserve: CGFloat = 64
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var bottomReserve: CGFloat {
        // Fixed for the text size, whether or not a notice is showing: the page never jumps.
        noticeReserve + (StudioPhoneLaunch.isPhone && dynamicTypeSize.isAccessibilitySize
            ? StudioSize.minimumTarget + StudioSpace.x16 : 0)
    }
    private let selectedSession: String
    private let onCancel: @MainActor @Sendable () -> Void
    private let onManual: @MainActor @Sendable () -> Void

    init(selectedSession: String,
         admit: @escaping @MainActor (String) -> Result<StudioPairingScanPayload, StudioPairingScanAdmission.Rejection>,
         accepted: @escaping @MainActor @Sendable (StudioPairingScanPayload) -> Void,
         cancel: @escaping @MainActor @Sendable () -> Void, manual: @escaping @MainActor @Sendable () -> Void) {
        self.selectedSession = selectedSession; onCancel = cancel; onManual = manual
        _model = StateObject(wrappedValue: StudioPairingScannerModel(admit: admit, accepted: accepted))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: StudioSpace.x16) {
                    Text("Point your camera at Polyform Slicer Companion on your computer.")
                        .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    StudioPairingScanPreview(session: model.previewSession)
                        .aspectRatio(4.0 / 3.0, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: StudioRadius.tile))
                        .accessibilityIdentifier("pairing.scan.preview")
                    Button("Type a code instead") { model.dismiss(onManual) }
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                        .foregroundStyle(StudioColor.accentText).accessibilityIdentifier("pairing.scan.manual")
                    fixtureActions
                }
                .padding(StudioSpace.x20).padding(.bottom, bottomReserve).frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("pairing.scan.scroll")
            .background(StudioColor.window)
            .navigationTitle("Scan the code").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.dismiss(onCancel) }.accessibilityIdentifier("pairing.scan.cancel")
                }
            }
            .studioNotice(model.notice, tone: .failure, identifier: "pairing.scan.message",
                          action: model.phase == .denied ? .init(title: "Open Settings", identifier: "pairing.scan.settings") {
                              if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                          } : nil) { model.notice = nil }
        }
        .studioNoticeBar(presented: true)
        .task { await model.start() }
        .onDisappear { model.cancel() }
        .studioErased()
    }

    @ViewBuilder private var fixtureActions: some View {
        #if targetEnvironment(simulator)
        if model.fixture == .ready {
            // Isolated UI fixtures expose actions, never a code/QR payload or the real camera.
            Button("Scan preview") {
                if let payload = StudioPairingScanPayload(sessionID: selectedSession, code: String(repeating: "0", count: 6)) {
                    model.receive(payload.encoded)
                }
            }.accessibilityIdentifier("pairing.scan.fixture.accept")
            Button("Invalid preview") { model.receive("not-a-pairing-record") }
                .accessibilityIdentifier("pairing.scan.fixture.invalid")
            Button("Expired preview") {
                let other = selectedSession == String(repeating: "f", count: 32) ? String(repeating: "e", count: 32) : String(repeating: "f", count: 32)
                if let payload = StudioPairingScanPayload(sessionID: other, code: String(repeating: "0", count: 6)) {
                    model.receive(payload.encoded)
                }
            }.accessibilityIdentifier("pairing.scan.fixture.stale")
        }
        #endif
    }
}

private struct StudioPairingScanPreview: View {
    let session: AVCaptureSession?
    var body: some View {
        ZStack {
            Color.black
            if let session { StudioPairingCameraPreview(session: session) }
            else { Image(systemName: "qrcode.viewfinder").font(.system(size: 54)).foregroundStyle(.white.opacity(0.65)) }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Camera preview")
    }
}

private struct StudioPairingCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var cameraLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
    func makeUIView(context: Context) -> Preview {
        let view = Preview(); view.cameraLayer.videoGravity = .resizeAspectFill; view.cameraLayer.session = session
        return view
    }
    func updateUIView(_ view: Preview, context: Context) { view.cameraLayer.session = session }
    static func dismantleUIView(_ view: Preview, coordinator: ()) { view.cameraLayer.session = nil }
}
