import Foundation

/// Try the handed-off access code with the printer itself before anything is
/// written (§3.4, review F2): one MQTT session over the pinned TLS channel
/// (StudioPrinterTrust, serial as the name). Subscribed within 15 s means the
/// printer accepted; a refused login means `refused`; anything else
/// `unreachable`. The session then closes. It publishes nothing.
enum CompanionPrinterCheck {
    enum Result: Equatable, Sendable {
        case accepted, refused, reportAccessDenied, identityRejected, unreachable

        var recovery: String? {
            switch self {
            case .accepted: return nil
            case .refused: return "The printer refused its LAN access code. Check the code on the printer and reconnect it in Polyform Slicer."
            case .reportAccessDenied: return "The printer accepted its LAN code but denied status access. Check the printer’s LAN permissions."
            case .identityRejected: return "The printer’s certificate or serial number could not be verified. Check the serial on the printer, its firmware and this Mac’s date."
            case .unreachable: return "This Mac could not connect to the printer. Check its address, Wi-Fi and Local Network permission."
            }
        }
    }
    typealias ChannelFactory = (_ host: String, _ serial: String, _ queue: DispatchQueue) throws -> PrinterChannel

    static let seconds: TimeInterval = 15

    static func run(host: String, serial: String, accessCode: Data, timeout: TimeInterval = seconds,
                    channel: @escaping ChannelFactory = { try TLSPrinterChannel(host: $0, serial: $1, queue: $2) }) async -> Result {
        guard LinkConfiguration.privateIPv4(host), StudioPrinterTrust.validSerial(serial),
              let code = try? AccessCode.validated(accessCode) else { return .refused }
        let queue = DispatchQueue(label: "org.polyform.Studio.printer-check")
        return await withCheckedContinuation { continuation in
            queue.async {
                let probe = Probe(queue: queue, continuation: continuation)
                do {
                    let session = try PrinterSession(serial: serial, accessCode: code, channel: try channel(host, serial, queue),
                                                     clock: { ProcessInfo.processInfo.systemUptime })
                    probe.begin(session, timeout: timeout)
                } catch { probe.finish(.unreachable) }
            }
        }
    }

    /// Queue-confined; resumes its continuation exactly once.
    private final class Probe: PrinterSessionDelegate {
        private let queue: DispatchQueue
        private var continuation: CheckedContinuation<Result, Never>?
        private var session: PrinterSession?
        private var ticker: DispatchSourceTimer?
        init(queue: DispatchQueue, continuation: CheckedContinuation<Result, Never>) { self.queue = queue; self.continuation = continuation }

        func begin(_ session: PrinterSession, timeout: TimeInterval) {
            self.session = session; session.delegate = self
            let ticker = DispatchSource.makeTimerSource(queue: queue)
            ticker.schedule(deadline: .now() + 0.5, repeating: 0.5)
            ticker.setEventHandler { [weak self] in self?.session?.tick() }
            self.ticker = ticker; ticker.resume()
            // Holds the probe until it ends (the session's delegate is weak).
            queue.asyncAfter(deadline: .now() + timeout) { self.finish(.unreachable) }
            session.start()
        }
        func finish(_ result: Result) {
            guard let continuation else { return }
            self.continuation = nil
            ticker?.cancel(); ticker = nil
            let session = self.session; self.session = nil
            session?.delegate = nil; session?.close("check_finished", notify: false)
            continuation.resume(returning: result)
        }
        func sessionSubscribed(_ session: PrinterSession) { finish(.accepted) }
        func sessionReported(_ session: PrinterSession) {}
        func session(_ session: PrinterSession, replied print: [String: Any], sequence: String, command: String) {}
        func sessionClosed(_ session: PrinterSession, code: String) {
            switch code {
            case "authentication_rejected": finish(.refused)
            case "subscription_rejected": finish(.reportAccessDenied)
            case "printer_identity_rejected": finish(.identityRejected)
            default: finish(.unreachable)
            }
        }
    }
}
