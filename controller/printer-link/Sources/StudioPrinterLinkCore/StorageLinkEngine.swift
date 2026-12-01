import Foundation

/// Separate operation state machine: authentication + fresh status + one file
/// operation. It has no go token, project request or print submission phase.
final class StorageLinkEngine: PrinterSessionDelegate {
    private final class Operation {
        let command: StorageCommand
        let admittedAt: Double
        var requestedAt: Double?
        var performing = false
        var interrupted: String?
        var cancel: (() -> Void)?
        var accessCode: String?
        init(_ command: StorageCommand, at: Double, code: String) { self.command = command; admittedAt = at; accessCode = code }
    }
    private let configuration: LinkConfiguration
    private let credentials: CredentialProvider
    private let makeChannel: () throws -> PrinterChannel
    private let storage: StorageOperating
    private let clock: () -> Double
    private let post: (@escaping () -> Void) -> Void
    private let emit: (LinkEvent) -> Void
    private var operation: Operation?
    private var session: PrinterSession?
    private var seen = Set<String>()
    private var stopped = false
    var active: Bool { operation != nil }

    init(configuration: LinkConfiguration, credentials: CredentialProvider, makeChannel: @escaping () throws -> PrinterChannel,
         storage: StorageOperating, clock: @escaping () -> Double, post: @escaping (@escaping () -> Void) -> Void,
         emit: @escaping (LinkEvent) -> Void) {
        self.configuration = configuration; self.credentials = credentials; self.makeChannel = makeChannel
        self.storage = storage; self.clock = clock; self.post = post; self.emit = emit
    }
    func handle(_ command: StorageCommand, admissionBlocked: Bool) {
        guard !stopped, !seen.contains(command.operationID) else { return }
        guard seen.count < 4096 else { return reject(command, "storage_process_limit") }
        seen.insert(command.operationID)
        guard !admissionBlocked, operation == nil else { return reject(command, "storage_busy") }
        guard command.printerSHA256 == configuration.keychainAccount else { return reject(command, "storage_printer_changed") }
        switch command.action {
        case .store(let path, _, let count):
            guard configuration.artifactProblem(path: path, byteCount: count) == nil else { return reject(command, "storage_artifact_invalid") }
        case .download(_, let destination):
            let expected = URL(fileURLWithPath: configuration.artifactsRoot).appendingPathComponent("storage-download-" + command.operationID + ".bin").path
            guard destination == expected, !FileManager.default.fileExists(atPath: destination) else { return reject(command, "storage_destination_invalid") }
        default: break
        }
        guard let code = AccessCode.read(credentials, configuration: configuration) else { return reject(command, "credential_unavailable") }
        do {
            let next = try PrinterSession(serial: configuration.serial, accessCode: code, channel: makeChannel(), clock: clock)
            operation = Operation(command, at: clock(), code: code); session = next; next.delegate = self; next.start()
        } catch { reject(command, "storage_trust_unavailable") }
    }
    func rejectMalformed(_ id: String) {
        guard !stopped, seen.insert(id).inserted else { return }
        emit(.storageResult(operationID: id, outcome: "failed", result: nil, error: "storage_invalid_request"))
    }
    private func reject(_ command: StorageCommand, _ code: String) {
        emit(.storageResult(operationID: command.operationID, outcome: "failed", result: nil, error: code))
    }
    private func finish(_ operation: Operation, result: [String: Any]? = nil, error: String? = nil, uncertain: Bool = false) {
        guard self.operation === operation else { return }
        self.operation = nil; operation.cancel?(); operation.cancel = nil; operation.accessCode = nil
        session?.close("storage_finished", notify: false); session = nil
        emit(.storageResult(operationID: operation.command.operationID, outcome: result != nil ? "completed" : uncertain && operation.command.mutates ? "uncertain" : "failed", result: result, error: error))
    }
    // Closing MQTT does not prove that the separate FTPS task has stopped.
    // Keep admission closed until its completion callback (or process exit).
    private func interrupt(_ operation: Operation, code: String) {
        guard operation.performing else { return finish(operation, error: code) }
        guard operation.interrupted == nil else { return }
        operation.interrupted = code
        operation.cancel?(); operation.cancel = nil; operation.accessCode = nil
        session?.close(code, notify: false); session = nil
    }
    func tick() {
        guard !stopped else { return }
        session?.tick()
        if let operation, clock() - operation.admittedAt >= (operation.performing ? 3600 : 15) {
            interrupt(operation, code: "storage_timeout")
        }
    }
    func shutdown() {
        guard !stopped else { return }; stopped = true
        if let operation { interrupt(operation, code: "storage_shutdown") }
        session?.close("storage_shutdown", notify: false); session = nil
    }
    func sessionSubscribed(_ session: PrinterSession) {
        guard session === self.session, let operation else { return }
        operation.requestedAt = clock()
        guard session.requestStatus() else { return finish(operation, error: "storage_status_unavailable") }
    }
    func sessionReported(_ session: PrinterSession) {
        guard session === self.session, let operation, !operation.performing,
              let requested = operation.requestedAt, let received = session.report.lastReportAt, received >= requested,
              session.report.gcodeState != nil else { return }
        guard session.report.isIdle else { return finish(operation, error: "printer_busy") }
        guard let chain = session.verifiedChain, let code = operation.accessCode else { return finish(operation, error: "storage_trust_unavailable") }
        operation.performing = true
        let connection = StorageConnection(host: configuration.printerHost, serial: configuration.serial, accessCode: code,
            artifactsRoot: configuration.artifactsRoot, chain: chain, session: session.id)
        let post = self.post
        let cancel = storage.perform(operation.command, connection: connection, completion: { [weak self, weak operation] result in
            post {
                guard let self, let operation, self.operation === operation, !self.stopped else { return }
                if let code = operation.interrupted { return self.finish(operation, error: code, uncertain: true) }
                switch result {
                case .success(let value): self.finish(operation, result: value)
                case .failure(let error): self.finish(operation, error: error.code, uncertain: error.uncertain)
                }
            }
        })
        if self.operation === operation { operation.cancel = cancel }
        operation.accessCode = nil
    }
    func session(_ session: PrinterSession, replied print: [String: Any], sequence: String, command: String) {}
    func sessionClosed(_ session: PrinterSession, code: String) {
        guard session === self.session, let operation else { return }
        interrupt(operation, code: "storage_session_closed")
    }
}
