#if targetEnvironment(simulator)
import SwiftUI

/// Navigation-only audit harness. Exact environment plus isolated UUID required
/// by the caller; no API, endpoint, credential or network is used here.
struct StudioAwayAuditSurface: View {
    let name: String
    @ObservedObject var model: StudioModel
    @ObservedObject var device: StudioDeviceStore
    let close: () -> Void
    @StateObject private var camera = StudioCameraStore()
    @StateObject private var auditController = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: StudioControllerMemoryPersistence())
    @State private var fullScreen = false
    @State private var cameraFraming = StudioCameraFraming()
    var body: some View {
        Group {
            switch name {
            case "camera":
                NavigationStack {
                    VStack(spacing: 16) {
                        Text("Simulated camera · offline UI check").foregroundStyle(StudioColor.textSecondary)
                        StudioCameraView(camera: camera, available: true, play: {}, onFullScreen: { fullScreen = true }, stopsOnDisappear: false)
                    }
                    .padding(20).background(StudioColor.window)
                    .navigationTitle("Camera")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
                }
                .task { try? seedCamera() }
                .fullScreenCover(isPresented: $fullScreen) {
                    StudioCameraFullScreen(camera: camera, available: true, play: {}, close: { fullScreen = false }, framing: $cameraFraming)
                }
            case "sync": StudioPrintersDestination(model: model, device: device, controller: auditController)
            case "skip": StudioSkipObjectsSheet(device: device)
            case "drying", "drying-blocked":
                StudioAMSDryingSheet(device: device, amsID: 0,
                                      filamentChoices: { await model.deviceFilamentChoices() })
            case "remote-pairing", "remote-saved", "remote-recovery":
                NavigationStack {
                    StudioConnectionPage(auditState: name, device: device, controller: auditController)
                        .allowsHitTesting(false)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
                }
                .task {
                    if name == "remote-recovery" { auditController.quarantineIncompleteSetup(unreadable: true) }
                }
            default: Text("Unknown audit surface")
            }
        }
    }
    @MainActor private func seedCamera() throws {
        let size = CGSize(width: 640, height: 360)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.darkGray.setFill(); context.fill(CGRect(origin: .zero, size: size))
            UIColor.systemGreen.setStroke()
            for x in stride(from: 0, through: 640, by: 40) {
                context.cgContext.move(to: CGPoint(x: x, y: 0)); context.cgContext.addLine(to: CGPoint(x: x, y: 360))
            }
            for y in stride(from: 0, through: 360, by: 40) {
                context.cgContext.move(to: CGPoint(x: 0, y: y)); context.cgContext.addLine(to: CGPoint(x: 640, y: y))
            }
            context.cgContext.strokePath()
            ("SIMULATED CAMERA" as NSString).draw(at: CGPoint(x: 135, y: 160), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 30), .foregroundColor: UIColor.white])
        }
        guard let jpeg = image.jpegData(compressionQuality: 0.8) else { return }
        let id = UUID()
        _ = try camera.accept(.init(sessionID: id, printerID: "UI-ONLY", sequence: 1, ageMilliseconds: 0, jpeg: jpeg),
                              session: .init(session_id: id, printer_id: "UI-ONLY", state: "available"))
    }
}
#endif
