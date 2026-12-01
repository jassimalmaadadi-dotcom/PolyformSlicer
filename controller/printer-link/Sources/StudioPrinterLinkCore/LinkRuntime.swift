import CameraTrustPolicy
import CryptoKit
import Darwin
import Foundation
import StudioReportCore

/// Writes whole NDJSON lines to stdout. Serialized; a failed write means the
/// controller is gone, which stops the helper.
final class LineWriter {
    private let fd: Int32
    private let lock = NSLock()
    init(fd: Int32) { self.fd = fd }

    @discardableResult
    func write(_ line: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let count = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if count > 0 { sent += count }
                else if count < 0 && errno == EINTR { continue }
                else { return false }
            }
            return true
        }
    }
}

/// Splits a byte stream into bounded lines. An over-long line is dropped
/// whole (never executed in part).
struct LineSplitter {
    let maximum: Int
    private var buffer = Data()
    private var discarding = false
    init(maximum: Int) { self.maximum = maximum }

    mutating func append(_ bytes: Data) -> [Data] {
        var lines: [Data] = []
        for byte in bytes {
            if byte == 0x0a {
                if !discarding && !buffer.isEmpty { lines.append(buffer) }
                buffer.removeAll(keepingCapacity: true); discarding = false
            } else if !discarding {
                if buffer.count >= maximum { buffer.removeAll(); discarding = true }
                else { buffer.append(byte) }
            }
        }
        return lines
    }
}

public enum LinkRuntime {
    /// The printer trust anchors for file transfer (the package's resource bundle keeps this name).
    static let cameraTrustBundle = "PrinterFileTransfer_CameraTrustPolicy"

    /// `studio-printer-link --config-fd N`. Config (no secrets) arrives on an
    /// inherited anonymous pipe; commands on stdin; events on stdout; nothing
    /// on stderr. The access code is read from this helper's own Keychain item.
    public static func run(arguments: [String]) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let output = LineWriter(fd: STDOUT_FILENO)
        func refuse(_ code: String) -> Int32 {
            output.write(LinkEvent.error(code: code, requestID: nil).line())
            return 65
        }
        if let service = CompanionService.request(arguments) {
            return CompanionService.run(role: service.role, manifest: service.manifest)
        }
        if let manifest = CompanionUpdateEntry.request(arguments) {
            return CompanionUpdateEntry.run(manifest: manifest)
        }
        if arguments == ["--check-installation"] {
            // Zero-input local qualification: no config pipe, Keychain read,
            // command engine, timer, transport or service is constructed.
            let report = LinkInstallation.report()
            guard var bytes = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return 65 }
            bytes.append(0x0a); output.write(bytes)
            return report["ready_for_enrollment"] as? Bool == true ? 0 : 65
        }
        if arguments.count == 4, arguments[0] == "--report-config-fd", arguments[2] == "--report-fd" {
            guard LinkInstallation.signedIdentityIsValid() else { return 65 }
            // Same signed credential owner, same exact item. The report core
            // gets bytes in-process; Python, argv and logs never receive them.
            return ReportRuntime.run(arguments: ["--config-fd", arguments[1], "--report-fd", arguments[3]],
                credentialProvider: { try ReportCredentialBridge.read(account: $0) })
        }
        guard arguments.count == 2, arguments[0] == "--config-fd", let fd = Int32(arguments[1]), fd > STDERR_FILENO else {
            return refuse("invalid_configuration")
        }
        let configuration: LinkConfiguration
        do {
            let pipe = try ConfigurationPipe(fd: fd)
            configuration = try LinkConfiguration.decode(pipe.readToEnd(maximum: LinkConfiguration.maximumBytes))
        } catch {
            return refuse("invalid_configuration")
        }
        // Immutable trust material is verified before any network use: the
        // MQTT anchors (app resource) and the FTPS anchors (package bundle).
        guard (try? StudioPrinterTrust.bundledAnchors()) != nil, uploadTrustBundlePresent() else {
            return refuse("trust_unavailable")
        }

        let queue = DispatchQueue(label: "org.polyform.Studio.printer-link")
        let done = DispatchSemaphore(value: 0)
        var engine: PrintLinkEngine!
        engine = PrintLinkEngine(configuration: configuration, credentials: KeychainCredentialProvider(),
            makeChannel: { try TLSPrinterChannel(host: configuration.printerHost, serial: configuration.serial, queue: queue) },
            uploader: PrinterFileUploader(),
            clock: { ProcessInfo.processInfo.systemUptime },
            post: { work in queue.async(execute: work) },
            emit: { event in
                if !output.write(event.line()) { queue.async { engine.shutdown() } }
            },
            onStop: { done.signal() })
        queue.sync { engine.announce() }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { engine.tick() }
        timer.resume()
        signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
        let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        let interruption = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
        termination.setEventHandler { engine.shutdown() }
        interruption.setEventHandler { engine.shutdown() }
        termination.resume(); interruption.resume()

        let reader = Thread {
            var splitter = LineSplitter(maximum: LinkCommand.maximumLineBytes)
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                for line in splitter.append(Data(buffer.prefix(count))) {
                    queue.async { engine.handle(line) }
                }
            }
            queue.async { engine.shutdown() } // stdin closed: the controller is gone
        }
        reader.start()
        done.wait()
        timer.cancel(); termination.cancel(); interruption.cancel()
        return 0
    }

    /// Use the same actual loader and pinned anchor parser as FTPS and camera
    /// validation. A separate file-presence check cannot prove Bundle.module lookup.
    static func uploadTrustBundlePresent() -> Bool {
        ((try? PrinterTrustResources.validateBundledAnchors()) ?? 0) > 0
    }
}
