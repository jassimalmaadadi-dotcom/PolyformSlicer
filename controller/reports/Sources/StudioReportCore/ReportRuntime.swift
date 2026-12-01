import Darwin
import Foundation

public enum ReportRuntime {
    /// One process, one subscriber session. The parent alone schedules reconnects
    /// and must retire every consumer on EOF/termination. No stdout/stderr data.
    public static func run(arguments: [String], credentialProvider: ((String) throws -> Data)? = nil) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let session = UUID()
        var output: PrivatePipe?
        var configuration: ReaderConfiguration?
        do {
            var options: [String: Int32] = [:]
            guard arguments.count == 4 || arguments.count == 6 else { throw ReportFailure.invalid_configuration }
            for offset in stride(from: 0, to: arguments.count, by: 2) {
                let key = arguments[offset]
                guard ["--config-fd", "--report-fd", "--credential-fd"].contains(key), options[key] == nil,
                      let value = Int32(arguments[offset + 1]), value > 2 else { throw ReportFailure.invalid_configuration }
                options[key] = value
            }
            guard let reportFD = options["--report-fd"], let configFD = options["--config-fd"],
                  Set(options.values).count == options.count else { throw ReportFailure.invalid_configuration }
            let destination = try PrivatePipe(fd: reportFD, output: true)
            output = destination
            let input = try PrivatePipe(fd: configFD, output: false)
            let config = try ReaderConfiguration.decode(input.readToEnd(maximum: 4096))
            configuration = config
            guard config.enabled else { throw ReportFailure.disabled }
            var credential: Data
            switch config.credentialSource {
            case "pipe":
                guard let fd = options["--credential-fd"] else { throw ReportFailure.invalid_configuration }
                let pipe = try PrivatePipe(fd: fd, output: false)
                credential = try pipe.readToEnd(maximum: 128)
            default:
                guard options["--credential-fd"] == nil else { throw ReportFailure.invalid_configuration }
                if let credentialProvider {
                    do { credential = try credentialProvider(config.serialHash) }
                    catch { throw ReportFailure.credential_unavailable }
                } else { credential = try ReaderCredentials.read(account: config.serialHash) }
            }
            defer { credential.resetBytes(in: 0..<credential.count) }
            let code = try ReaderCredentials.validated(credential)
            // Verify immutable bundled anchors before constructing any network
            // connection. Access code never enters arguments, config or reports.
            do { _ = try StudioPrinterTrust.bundledAnchors() }
            catch { throw ReportFailure.trust_unavailable }
            let queue = DispatchQueue(label: "org.polyform.Studio.controller-reports")
            let channel = try LocalTLSChannel(configuration: config, queue: queue)
            let done = DispatchSemaphore(value: 0)
            let reader = try LocalReader(configuration: config, accessCode: code, channel: channel,
                sessionID: session, emit: { header, payload in
                    do { try destination.write(IPCFrame.encode(header, payload: payload)) }
                    catch { throw ReportFailure.output_unavailable }
                }, finished: { done.signal() })
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { reader.tick() }
            signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
            let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
            let interruption = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
            termination.setEventHandler { reader.cancel() }
            interruption.setEventHandler { reader.cancel() }
            termination.resume(); interruption.resume(); timer.resume()
            queue.async { reader.start() }
            done.wait()
            timer.cancel(); termination.cancel(); interruption.cancel()
            return 0
        } catch {
            let failure = (error as? ReportFailure) ?? .invalid_configuration
            let header = ReportEnvelope(kind: "error", session: session,
                serialHash: configuration?.serialHash ?? String(repeating: "0", count: 64),
                sequence: 0, receipt: .now, error: failure)
            if let frame = try? IPCFrame.encode(header, payload: Data()) { try? output?.write(frame) }
            return 65
        }
    }
}
