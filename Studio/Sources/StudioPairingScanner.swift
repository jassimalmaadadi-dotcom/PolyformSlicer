import Combine
import Foundation
@preconcurrency import AVFoundation

/// One owned camera session. Its implementation confines configuration/start/stop to one queue.
/// A fake can verify ordering without opening a camera or requesting permission.
protocol StudioPairingScanCapturing: AnyObject, Sendable {
    var previewSession: AVCaptureSession? { get }
    func start()
    func stop(completion: @escaping @MainActor @Sendable () -> Void)
}

enum StudioPairingCameraPermission: Equatable, Sendable { case allowed, denied }

@MainActor final class StudioPairingScannerModel: ObservableObject {
    typealias Receive = @MainActor @Sendable (String) -> Void
    typealias Failed = @MainActor @Sendable () -> Void
    typealias CaptureFactory = @MainActor (@escaping Receive, @escaping Failed) -> any StudioPairingScanCapturing
    enum Phase: Equatable { case preparing, ready, denied, unavailable }

    @Published private(set) var phase = Phase.preparing
    @Published private(set) var previewSession: AVCaptureSession?
    @Published var notice: String?
    private let authorize: @MainActor () async -> StudioPairingCameraPermission
    private let makeCapture: CaptureFactory
    private let admit: @MainActor (String) -> Result<StudioPairingScanPayload, StudioPairingScanAdmission.Rejection>
    private let accepted: @MainActor @Sendable (StudioPairingScanPayload) -> Void
    private var capture: (any StudioPairingScanCapturing)?
    private var active = true
    private var started = false
    private var token = UUID()
    let fixture: Fixture?

    enum Fixture: String {
        case ready, denied, unavailable
        static var current: Self? {
            #if targetEnvironment(simulator)
            let env = ProcessInfo.processInfo.environment
            guard env["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil else { return nil }
            return env["STUDIO_UI_TEST_PAIRING_SCAN"].flatMap(Self.init(rawValue:))
            #else
            return nil
            #endif
        }
    }

    init(fixture: Fixture? = .current,
         authorize: @escaping @MainActor () async -> StudioPairingCameraPermission = {
             let status = AVCaptureDevice.authorizationStatus(for: .video)
             if status == .authorized { return .allowed }
             guard status == .notDetermined else { return .denied }
             return await AVCaptureDevice.requestAccess(for: .video) ? .allowed : .denied
         },
         makeCapture: @escaping CaptureFactory = { StudioPairingCameraCapture(receive: $0, failed: $1) },
         admit: @escaping @MainActor (String) -> Result<StudioPairingScanPayload, StudioPairingScanAdmission.Rejection>,
         accepted: @escaping @MainActor @Sendable (StudioPairingScanPayload) -> Void) {
        self.fixture = fixture; self.authorize = authorize; self.makeCapture = makeCapture
        self.admit = admit; self.accepted = accepted
    }

    func start() async {
        guard active, !started else { return }
        started = true
        let mine = token
        if let fixture {
            switch fixture {
            case .ready: phase = .ready
            case .denied: cameraDenied()
            case .unavailable: cameraUnavailable()
            }
            return // Simulator fixtures never request access or create a capture session.
        }
        let permission = await authorize()
        guard active, token == mine, !Task.isCancelled else { return }
        guard permission == .allowed else { cameraDenied(); return }
        let capture = makeCapture({ [weak self] raw in
            guard let self, self.active, self.token == mine else { return }
            self.receive(raw)
        }, { [weak self] in
            guard let self, self.active, self.token == mine else { return }
            self.cameraUnavailable()
        })
        self.capture = capture; previewSession = capture.previewSession; phase = .ready
        capture.start()
    }

    func receive(_ raw: String) {
        guard active, phase == .ready else { return }
        switch admit(raw) {
        case .success(let payload):
            finish { [accepted] in accepted(payload) }
        case .failure(.invalid): showNotice("That isn’t a Polyform Slicer pairing code.")
        case .failure(.stale): showNotice("Your computer has a new code. Scan again.")
        case .failure(.notReady): showNotice("That didn’t work. Scan the code again.")
        }
    }

    func finish(_ completion: @escaping @MainActor @Sendable () -> Void) {
        guard active else { return }
        dismiss(completion)
    }

    /// Cancel/manual entry can invalidate a success whose stop completion is still queued.
    func dismiss(_ completion: @escaping @MainActor @Sendable () -> Void) {
        active = false; token = UUID(); previewSession = nil
        let mine = token
        let stopped: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.token == mine else { return }
            self.capture = nil
            completion()
        }
        if let capture { capture.stop(completion: stopped) } else { stopped() }
    }

    func cancel() {
        active = false; token = UUID(); previewSession = nil
        capture?.stop {}; capture = nil
    }

    private func showNotice(_ text: String) { if notice != text { notice = text } }

    private func cameraDenied() {
        phase = .denied; notice = "Camera access is off."
    }
    private func cameraUnavailable() {
        guard phase != .unavailable else { return }
        phase = .unavailable; notice = "Camera isn’t available. Type a code instead."
        if let capture { capture.stop {}; previewSession = nil }
    }
}

/// Cancellation is visible immediately, even while capture work is waiting on its serial queue.
/// The lock protects only this flag; AVFoundation operations never run under the lock.
final class StudioPairingCameraStopRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false

    var isRequested: Bool {
        lock.lock(); defer { lock.unlock() }
        return requested
    }

    func request() {
        lock.lock(); defer { lock.unlock() }
        requested = true
    }
}

/// AVFoundation owns the preview, but all session mutations and the completion fence use this queue.
/// Queued frames may arrive after stop; the MainActor model's token rejects them.
private final class StudioPairingCameraCapture: NSObject, StudioPairingScanCapturing,
    AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "org.polyform.studio.pairing-scan")
    private let receive: StudioPairingScannerModel.Receive
    private let failed: StudioPairingScannerModel.Failed
    private let stopRequest = StudioPairingCameraStopRequest()
    private var output: AVCaptureMetadataOutput?
    private var runtimeFailure: NSObjectProtocol? // queue-confined
    var previewSession: AVCaptureSession? { session }

    init(receive: @escaping StudioPairingScannerModel.Receive, failed: @escaping StudioPairingScannerModel.Failed) {
        self.receive = receive; self.failed = failed; super.init()
    }

    func start() {
        queue.async { [self] in
            guard !stopRequest.isRequested else { return }
            do {
                guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                      let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                    throw CaptureUnavailable()
                }
                let input = try AVCaptureDeviceInput(device: device), output = AVCaptureMetadataOutput()
                guard !stopRequest.isRequested else { return }
                session.beginConfiguration()
                defer { session.commitConfiguration() }
                guard session.canAddInput(input) else { throw CaptureUnavailable() }
                session.addInput(input)
                guard session.canAddOutput(output) else { throw CaptureUnavailable() }
                session.addOutput(output); self.output = output
                output.setMetadataObjectsDelegate(self, queue: .main)
                guard output.availableMetadataObjectTypes.contains(.qr) else { throw CaptureUnavailable() }
                output.metadataObjectTypes = [.qr]
            } catch {
                Task { @MainActor [failed] in failed() }
                return
            }
            runtimeFailure = NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor [failed = self.failed] in failed() }
            }
            guard !stopRequest.isRequested else { return }
            session.startRunning()
        }
    }

    func stop(completion: @escaping @MainActor @Sendable () -> Void) {
        stopRequest.request()
        queue.async { [self] in
            if let runtimeFailure { NotificationCenter.default.removeObserver(runtimeFailure); self.runtimeFailure = nil }
            output?.setMetadataObjectsDelegate(nil, queue: nil)
            if session.isRunning { session.stopRunning() }
            session.beginConfiguration()
            session.inputs.forEach(session.removeInput)
            session.outputs.forEach(session.removeOutput)
            session.commitConfiguration(); output = nil
            Task { @MainActor in completion() }
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard let barcode = metadataObjects.compactMap({ $0 as? AVMetadataMachineReadableCodeObject })
            .first(where: { $0.type == .qr }), let raw = barcode.stringValue else { return }
        Task { @MainActor [receive] in receive(raw) }
    }
    private struct CaptureUnavailable: Error {}
}
