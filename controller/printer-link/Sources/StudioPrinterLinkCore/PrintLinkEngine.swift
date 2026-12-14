import Foundation
import Security
import CryptoKit

struct LinkTimings {
    /// Wait for a fresh report after a pushall (preflight and after upload).
    var statusWait = 10.0
    /// A report is fresh for the pre-publish re-check when younger than this.
    var freshness = 5.0
    /// The go token is accepted only this long after `ready`.
    var goWindow = 10.0
    /// project_file reply timeout (StudioLANPrint.swift:186).
    var replyTimeout = 20.0
    /// Start watch (StudioLANPrint.swift:228).
    var watchDuration = 25.0 * 60
    var watchReconnect = 10.0
    var idleClose = 120.0
    var mappingTimeout = 15.0
    var progressInterval = 0.5
    var credentialCheckInterval = 10.0
}

/// The print sender (spec 1C/1D/2). Serial-queue confined: every entry point
/// (commands, session callbacks, upload callbacks via `post`, ticks) runs on
/// one queue. One job at a time.
///
/// Safety by construction:
/// * project_file is published only from `send`, only for the job in
///   `awaitingGo`, only with that job's one-time token, inside the go window,
///   and only after re-checking same session + fresh (<5 s) + idle. Every
///   path through `send` leaves `awaitingGo`, so a job publishes at most once
///   and a second, late or wrong go never publishes.
/// * The token is issued (in `ready`) only after the upload and a fresh idle
///   check; the controller makes it usable only after it durably recorded
///   `sending`.
/// * The reply is classified exactly as the iPad does; a timeout, a dropped
///   session or anything unclear is `unknown`, and nothing is ever resent.
/// * The start watch reports printing or attention only on printer evidence
///   from after the answer (PrintWatch.verdict); the merged report's
///   pre-command values (a previous job's FINISH or name) never count.
final class PrintLinkEngine: PrinterSessionDelegate {
    static let version = "studio-printer-link-1.0.7-h2c-tools"

    private enum Phase {
        case connecting
        case awaitingStatus(requestedAt: Double, deadline: Double, afterUpload: Bool)
        case uploading
        case awaitingGo(token: String, deadline: Double)
        case awaitingReply(sequence: String, deadline: Double, baseline: WatchBaseline)
        case watching(marker: String, deadline: Double, baseline: WatchBaseline, fence: WatchFence)
        case finished
    }

    private final class Job {
        let command: StartCommand
        var phase: Phase = .connecting
        var accessCode: String?
        var session: UUID?
        var printerFile: String?
        var h2cTypes: [String]?
        var emittedBytes = 0
        var emittedAt: Double?
        var cancelUpload: (() -> Void)?
        var preparingReported = false
        /// The printer reported a state other than the one at publish, after
        /// the command (watch; see PrintWatch.stateMoved).
        var stateMoved = false
        var sawBusyAfterAnswer = false
        var reconnectAt: Double?
        var nextStatusRead = Double.infinity
        var a1Start: (taskID: String, reportsAtSend: Int)?
        var reportsAtStatusRequest = 0
        init(_ command: StartCommand) { self.command = command }
        var id: String { command.jobID }
        var isFinished: Bool { if case .finished = phase { return true }; return false }
    }

    private enum QueryPhase { case connecting, awaiting(sequence: String, deadline: Double) }
    private final class Query {
        let requestID: String
        let body: [String: Any]
        var phase: QueryPhase = .connecting
        init(requestID: String, body: [String: Any]) { self.requestID = requestID; self.body = body }
    }

    let configuration: LinkConfiguration
    let timings: LinkTimings
    private let credentials: CredentialProvider
    private let makeChannel: () throws -> PrinterChannel
    private let uploader: ArtifactUploading
    private let storageEngine: StorageLinkEngine
    private let clock: () -> Double
    private let post: (@escaping () -> Void) -> Void
    private let emitEvent: (LinkEvent) -> Void
    private let makeToken: () -> String?
    private let onStop: () -> Void

    private(set) var session: PrinterSession?
    private var job: Job?
    private var query: Query?
    private var seenJobs = Set<String>()
    private var publishedJobs = Set<String>()
    private var lastActivity: Double
    private var lastCredentialCheck: Double?
    private var announcedCredentialAvailable: Bool?
    private(set) var stopped = false

    init(configuration: LinkConfiguration, credentials: CredentialProvider,
         makeChannel: @escaping () throws -> PrinterChannel, uploader: ArtifactUploading,
         clock: @escaping () -> Double, post: @escaping (@escaping () -> Void) -> Void,
         emit: @escaping (LinkEvent) -> Void, makeToken: @escaping () -> String? = PrintLinkEngine.randomToken,
         timings: LinkTimings = LinkTimings(), onStop: @escaping () -> Void = {}, storage: StorageOperating? = nil) {
        self.configuration = configuration; self.credentials = credentials; self.makeChannel = makeChannel
        self.uploader = uploader; self.clock = clock; self.post = post; self.emitEvent = emit
        self.makeToken = makeToken; self.timings = timings; self.onStop = onStop
        lastActivity = clock()
        storageEngine = StorageLinkEngine(configuration: configuration, credentials: credentials, makeChannel: makeChannel,
            storage: storage ?? PrinterStorageOperator(uploader: uploader), clock: clock, post: post, emit: emit)
    }

    /// 32 random bytes as lowercase hex; nil if the system RNG fails.
    static func randomToken() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// `started`: whether this helper's own Keychain item is readable now.
    func announce() {
        let available = AccessCode.read(credentials, configuration: configuration) != nil
        lastCredentialCheck = clock()
        announcedCredentialAvailable = available
        emit(.started(version: Self.version, credentialAvailable: available))
    }

    // MARK: commands

    func handle(_ line: Data) {
        guard !stopped else { return }
        switch LinkCommand.parse(line) {
        case .storage(let command):
            let blocked = query != nil || !(job?.isFinished ?? true)
            if !blocked && !storageEngine.active {
                session?.close("storage_admission", notify: false); session = nil
            }
            storageEngine.handle(command, admissionBlocked: blocked)
        case .storageRejected(let operationID): storageEngine.rejectMalformed(operationID)
        case .start(let command): start(command)
        case .startRejected(let jobID, let code):
            guard seenJobs.insert(jobID).inserted else { return }
            emit(.notSent(jobID: jobID, stage: .preflight, code: code))
        case .send(let jobID, let token): send(jobID: jobID, token: token)
        case .nozzleMapping(let requestID, let body): nozzleMapping(requestID: requestID, body: body)
        case .requestRejected(let requestID, let code): emit(.error(code: code, requestID: requestID))
        case .shutdown: shutdown()
        case .invalid: break
        }
    }

    private func start(_ command: StartCommand) {
        // A job ID is handled once per process; a repeat never touches the
        // live job (and never produces an event that could end it).
        guard seenJobs.insert(command.jobID).inserted else { return }
        lastActivity = clock()
        if storageEngine.active { return emit(.notSent(jobID: command.jobID, stage: .preflight, code: "storage_busy")) }
        if let job, !job.isFinished { return emit(.notSent(jobID: command.jobID, stage: .preflight, code: "busy")) }
        if let problem = configuration.artifactProblem(path: command.artifactPath, byteCount: command.artifactByteCount) {
            return emit(.notSent(jobID: command.jobID, stage: .preflight, code: problem.rawValue))
        }
        if let review = command.feedReview {
            let digest = SHA256.hash(data: Data(configuration.serial.utf8)).map { String(format: "%02x", $0) }.joined()
            guard digest == review.printer_serial_sha256 else {
                return emit(.notSent(jobID: command.jobID, stage: .preflight, code: "feed_review_changed"))
            }
        }
        if let review = command.rackReview {
            let digest = SHA256.hash(data: Data(configuration.serial.utf8)).map { String(format: "%02x", $0) }.joined()
            guard digest == review.serialSHA256 else {
                return emit(.notSent(jobID: command.jobID, stage: .preflight, code: "rack_review_changed"))
            }
        }
        guard let code = AccessCode.read(credentials, configuration: configuration) else {
            return emit(.notSent(jobID: command.jobID, stage: .preflight, code: "credential_unavailable"))
        }
        let job = Job(command)
        job.accessCode = code
        self.job = job
        if let session {
            if session.isSubscribed { beginStatusWait(job, afterUpload: false) }
            // else: a session is connecting; sessionSubscribed continues.
        } else if let failure = openSession(accessCode: code) {
            fail(job, .preflight, failure)
        }
    }

    private func send(jobID: String, token: String) {
        guard let job, job.id == jobID, case .awaitingGo(let expected, let deadline) = job.phase else {
            return // unknown, finished, late or repeated go: never publishes
        }
        lastActivity = clock()
        let now = clock()
        guard now <= deadline else { return fail(job, .command, "go_expired") }
        guard Self.equal(token, expected) else { return fail(job, .command, "go_rejected") }
        // The token is spent: every path below leaves awaitingGo.
        guard let session, session.id == job.session, session.isSubscribed else {
            return fail(job, .command, "session_changed")
        }
        guard let age = session.report.age(at: now), age < timings.freshness else {
            return fail(job, .command, "printer_status_stale")
        }
        guard session.report.isIdle, !session.report.firmwareBlocksPrint else { return fail(job, .command, "printer_busy") }
        if let problem = rackProblem(job, session.report, now: now) { return fail(job, .command, problem) }
        if let problem = a1VersionProblem(job, session.report, now: now) { return fail(job, .command, problem) }
        if let problem = feedProblem(job, session.report, now: now) { return fail(job, .command, problem) }
        guard !publishedJobs.contains(job.id) else { return } // unreachable: one publish per job per process
        guard let file = job.printerFile else { return fail(job, .command, "send_failed") }
        let baseline = WatchBaseline(error: session.report.printError ?? 0, state: session.report.gcodeState?.uppercased(),
                                     jobName: session.report.jobName)
        let sequence = session.nextSequence()
        var fields = StudioProjectFile.fields(job.command.request, file: file)
        if (job.command.a1VersionModel ?? session.report.a1FullModel) != nil, let id = UUID(uuidString: job.id) {
            let prefix = withUnsafeBytes(of: id.uuid) {
                $0.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            }
            let taskID = String(prefix % UInt32(Int32.max) + 1)
            guard PrinterReportState.a1TaskID(session.report.print["subtask_id"]) != taskID else {
                return fail(job, .command, "task_id_in_use")
            }
            job.a1Start = (taskID, session.report.reportCount)
            fields["url"] = "ftp://" + file
            for key in ["project_id", "task_id", "subtask_id"] { fields[key] = taskID }
        }
        job.phase = .awaitingReply(sequence: sequence, deadline: now + timings.replyTimeout, baseline: baseline)
        do {
            try session.publish(fields, sequence: sequence)
            publishedJobs.insert(job.id)
            if job.a1Start != nil { session.requestStatus(); job.nextStatusRead = now + 10 }
        } catch {
            // Thrown only when nothing reached the transport.
            if case .awaitingReply(let pending, _, _) = job.phase, pending == sequence { fail(job, .command, "send_failed") }
        }
    }

    private func nozzleMapping(requestID: String, body: [String: Any]) {
        lastActivity = clock()
        guard !storageEngine.active else { return emit(.error(code: "storage_busy", requestID: requestID)) }
        guard query == nil else { return emit(.error(code: "mapping_busy", requestID: requestID)) }
        if let job {
            switch job.phase {
            case .watching, .finished: break
            default: return emit(.error(code: "print_job_in_progress", requestID: requestID))
            }
        }
        let query = Query(requestID: requestID, body: body)
        self.query = query
        if let session {
            if session.isSubscribed { publishQuery(query) }
        } else if let code = AccessCode.read(credentials, configuration: configuration) {
            if let failure = openSession(accessCode: code) { finishQuery(error: failure) }
        } else {
            finishQuery(error: "credential_unavailable")
        }
    }

    func shutdown() {
        guard !stopped else { return }
        stopped = true
        storageEngine.shutdown()
        job?.cancelUpload?()
        session?.close("shutdown", notify: false)
        session = nil
        onStop()
    }

    // MARK: timer

    func tick() {
        guard !stopped else { return }
        storageEngine.tick()
        guard !storageEngine.active else { return }
        session?.tick()
        let now = clock()
        // Owner enrollment can happen after the service starts. Recheck only
        // while idle, without opening a connection or resuming a past job.
        // Suppress identical announcements so controller/UI state stays calm.
        if job?.isFinished ?? true, query == nil,
           let checked = lastCredentialCheck, now - checked >= timings.credentialCheckInterval {
            let available = AccessCode.read(credentials, configuration: configuration) != nil
            lastCredentialCheck = now
            if available != announcedCredentialAvailable {
                announcedCredentialAvailable = available
                emit(.started(version: Self.version, credentialAvailable: available))
            }
        }
        if let job {
            if now >= job.nextStatusRead, let session, session.id == job.session {
                session.requestStatus()
                job.nextStatusRead = now + 10
            }
            switch job.phase {
            case .awaitingStatus(_, let deadline, let after) where now >= deadline:
                fail(job, after ? .command : .preflight, "printer_status_stale")
            case .awaitingGo(_, let deadline) where now > deadline:
                fail(job, .command, "go_expired")
            case .awaitingReply(let sequence, let deadline, _) where now >= deadline:
                session?.forget(sequence)
                finish(job, .result(jobID: job.id, outcome: .unknown, errCode: nil, reason: "no_reply"))
            case .watching(_, let deadline, _, _) where now >= deadline:
                finish(job, .watch(jobID: job.id, state: .unconfirmed))
            case .watching:
                if session == nil, let at = job.reconnectAt, now >= at { reconnectForWatch(job) }
            default: break
            }
        }
        if let query, case .awaiting(let sequence, let deadline) = query.phase, now >= deadline {
            session?.forget(sequence)
            finishQuery(error: "mapping_timeout")
        }
        if let session, job?.isFinished ?? true, query == nil, now - lastActivity >= timings.idleClose {
            session.close("idle", notify: false)
            self.session = nil
        }
    }

    // MARK: session

    private func openSession(accessCode: String) -> String? {
        do {
            let channel = try makeChannel()
            let session = try PrinterSession(serial: configuration.serial, accessCode: accessCode, channel: channel, clock: clock)
            session.delegate = self
            self.session = session
            session.start()
            return nil
        } catch is StudioMQTTError {
            return "invalid_credential"
        } catch {
            return "trust_unavailable"
        }
    }

    func sessionSubscribed(_ session: PrinterSession) {
        guard !stopped, session === self.session else { return }
        if let job {
            switch job.phase {
            case .connecting: beginStatusWait(job, afterUpload: false)
            case .watching: session.requestStatus()
            default: break
            }
        }
        if let query, case .connecting = query.phase { publishQuery(query) }
    }

    func sessionReported(_ session: PrinterSession) {
        guard !stopped, session === self.session, let job else { return }
        switch job.phase {
        case .awaitingStatus: evaluateStatus(job, session)
        case .awaitingReply(let sequence, _, let baseline):
            if let state = a1StartState(job, session) {
                session.forget(sequence)
                beginWatch(job, session, baseline: baseline, errCode: nil, reason: nil)
                recordA1Start(job, state)
            }
        case .watching: evaluateWatch(job, session)
        default: break
        }
    }

    func session(_ session: PrinterSession, replied print: [String: Any], sequence: String, command: String) {
        guard !stopped, session === self.session else { return }
        if let job, case .awaitingReply(let pending, _, let baseline) = job.phase, pending == sequence,
           command == "project_file" {
            let reply = ReplyClassifier.classify(print)
            let reason = LinkJSON.sanitized(reply.reason)
            switch reply.outcome {
            case .sent:
                beginWatch(job, session, baseline: baseline, errCode: reply.errCode, reason: reason)
                session.requestStatus()
            case .refused:
                finish(job, .result(jobID: job.id, outcome: .refused, errCode: reply.errCode, reason: reason))
            case .unknown:
                finish(job, .result(jobID: job.id, outcome: .unknown, errCode: reply.errCode, reason: reason ?? "unclear_reply"))
            }
            return
        }
        if let query, case .awaiting(let pending, _) = query.phase, pending == sequence, command == "get_auto_nozzle_mapping" {
            self.query = nil
            lastActivity = clock()
            emit(.nozzleMapping(requestID: query.requestID, reply: print))
        }
    }

    func sessionClosed(_ session: PrinterSession, code: String) {
        guard !stopped, session === self.session else { return }
        self.session = nil
        if let job {
            switch job.phase {
            case .connecting: fail(job, .preflight, code)
            case .awaitingStatus(_, _, let after):
                if after { fail(job, .command, "session_changed") } else { fail(job, .preflight, code) }
            case .uploading: break // finishes, then fails the same-session check
            case .awaitingGo: fail(job, .command, "session_changed")
            case .awaitingReply:
                finish(job, .result(jobID: job.id, outcome: .unknown, errCode: nil, reason: "connection_lost"))
            case .watching:
                if job.a1Start != nil {
                    finish(job, .watch(jobID: job.id, state: .unconfirmed))
                } else {
                    job.reconnectAt = clock() + timings.watchReconnect
                }
            case .finished: break
            }
        }
        if let query {
            if case .connecting = query.phase { finishQuery(error: code) } else { finishQuery(error: "connection_lost") }
        }
    }

    // MARK: job steps

    private func beginStatusWait(_ job: Job, afterUpload: Bool) {
        guard let session else {
            return fail(job, afterUpload ? .command : .preflight, afterUpload ? "session_changed" : "printer_unreachable")
        }
        let now = clock()
        job.reportsAtStatusRequest = session.report.reportCount
        job.phase = .awaitingStatus(requestedAt: now, deadline: now + timings.statusWait, afterUpload: afterUpload)
        let requested = job.command.feedReview?.isH2CProductReview == true
            ? session.requestH2CVersion()
            : (job.command.a1VersionModel == nil || session.requestA1Version()) && session.requestStatus()
        guard requested else {
            return fail(job, afterUpload ? .command : .preflight, afterUpload ? "session_changed" : "printer_unreachable")
        }
    }

    private func evaluateStatus(_ job: Job, _ session: PrinterSession) {
        guard case .awaitingStatus(let requestedAt, _, let after) = job.phase,
              let at = session.report.lastReportAt, at >= requestedAt, session.report.gcodeState != nil else { return }
        if session.report.firmwareBlocksPrint { return fail(job, after ? .command : .preflight, "printer_busy") }
        if job.command.rackReview != nil, session.report.lastRackFullCount <= job.reportsAtStatusRequest { return }
        if let problem = rackProblem(job, session.report, now: clock()) {
            return fail(job, after ? .command : .preflight, problem)
        }
        if job.command.a1VersionModel != nil {
            guard session.report.a1VersionChecked,
                  let full = session.report.a1FullStatus, full.count > job.reportsAtStatusRequest else { return }
            if let problem = a1VersionProblem(job, session.report, now: clock()) {
                return fail(job, after ? .command : .preflight, problem)
            }
        }
        if let review = job.command.feedReview {
            guard let full = session.report.feedFull, full.count > job.reportsAtStatusRequest else { return }
            if review.isH2CProductReview {
                guard let proof = session.report.h2cVersion, full.count > proof.count else { return }
            }
            if let problem = feedProblem(job, session.report, now: clock()) {
                return fail(job, after ? .command : .preflight, problem)
            }
        }
        if after {
            guard session.id == job.session else { return fail(job, .command, "session_changed") }
            guard session.report.isIdle else { return fail(job, .command, "printer_busy") }
            guard let file = job.printerFile, let token = makeToken() else { return fail(job, .command, "token_unavailable") }
            let now = clock()
            job.phase = .awaitingGo(token: token, deadline: now + timings.goWindow)
            let age = Int(((session.report.age(at: now) ?? 0) * 1000).rounded())
            emit(.ready(jobID: job.id, token: token, printerFile: file, reportAgeMS: age))
            return
        }
        guard session.report.isIdle else { return fail(job, .preflight, "printer_busy") }
        if let problem = session.report.mappingProblem(job.command.request.amsMapping2) {
            return fail(job, .preflight, problem)
        }
        guard let chain = session.verifiedChain, !chain.isEmpty else {
            return fail(job, .preflight, "certificate_chain_unavailable")
        }
        guard let code = job.accessCode else { return fail(job, .preflight, "credential_unavailable") }
        job.session = session.id
        job.phase = .uploading
        let request = UploadRequest(jobID: job.id, artifact: URL(fileURLWithPath: job.command.artifactPath),
            sha256: job.command.artifactSHA256, byteCount: job.command.artifactByteCount,
            host: configuration.printerHost, serial: configuration.serial, chain: chain, session: session.id,
            accessCode: code)
        let post = self.post
        let cancel = uploader.upload(request, progress: { [weak self] bytes in
            post { self?.uploadProgress(job, bytes: bytes) }
        }, completion: { [weak self] result in
            post { self?.uploadFinished(job, result: result) }
        })
        if case .uploading = job.phase { job.cancelUpload = cancel }
    }

    private func feedProblem(_ job: Job, _ report: PrinterReportState, now: Double) -> String? {
        if let review = job.command.feedReview {
            if review.isH2CProductReview {
                guard let proof = report.h2cVersion, !report.h2cConflict, !report.rackSeen,
                      now >= proof.receipt, now - proof.receipt < timings.freshness,
                      let full = report.feedFull, full.count > proof.count, full.receipt >= proof.receipt
                      else { return "printer_identity_unavailable" }
            }
            guard let full = report.feedFull, full.count > job.reportsAtStatusRequest,
                  now >= full.receipt, now - full.receipt < timings.freshness,
                  review.agrees(with: full.fields, versionModel: job.command.a1VersionModel) else {
                return "feed_review_changed"
            }
            if review.isH2C {
                guard let observed = review.h2cToolTypes(in: full.fields),
                      job.h2cTypes == nil || job.h2cTypes == observed else { return "feed_review_changed" }
                job.h2cTypes = observed
            }
        }
        // Preserve presence checks for legacy clients at the final handoff too.
        return report.mappingProblem(job.command.request.amsMapping2)
    }

    private func rackProblem(_ job: Job, _ report: PrinterReportState, now: Double) -> String? {
        guard let review = job.command.rackReview else { return report.rackSeen ? "rack_review_required" : nil }
        guard let full = report.rackFull, full.count > job.reportsAtStatusRequest,
              now >= full.receipt, now - full.receipt < timings.freshness,
              report.rackIdle, review.matches(full.fields) else { return "rack_review_changed" }
        return nil
    }

    private func a1VersionProblem(_ job: Job, _ report: PrinterReportState, now: Double) -> String? {
        guard let model = job.command.a1VersionModel else { return nil }
        guard report.a1VersionChecked, !report.a1IdentityConflict, report.a1VersionModel == model,
              let full = report.a1FullStatus, full.count > job.reportsAtStatusRequest,
              now >= full.receipt, now - full.receipt < timings.freshness, full.idle,
              full.code == nil || full.code == model else { return "printer_identity_unavailable" }
        return nil
    }

    private func uploadProgress(_ job: Job, bytes: Int) {
        guard !stopped, job === self.job, case .uploading = job.phase, bytes > job.emittedBytes else { return }
        let now = clock()
        let total = job.command.artifactByteCount
        guard bytes >= total || job.emittedAt.map({ now - $0 >= timings.progressInterval }) ?? true else { return }
        job.emittedBytes = min(bytes, total); job.emittedAt = now
        emit(.uploadProgress(jobID: job.id, confirmedBytes: job.emittedBytes))
    }

    private func uploadFinished(_ job: Job, result: Result<String, UploadFailure>) {
        guard !stopped, job === self.job, case .uploading = job.phase else { return }
        job.accessCode = nil
        job.cancelUpload = nil
        switch result {
        case .failure(let failure):
            fail(job, failure.stage, failure.code)
        case .success(let file):
            job.printerFile = file
            if job.emittedBytes < job.command.artifactByteCount {
                job.emittedBytes = job.command.artifactByteCount; job.emittedAt = clock()
                emit(.uploadProgress(jobID: job.id, confirmedBytes: job.emittedBytes))
            }
            guard let session, session.id == job.session, session.isSubscribed else {
                return fail(job, .command, "session_changed")
            }
            beginStatusWait(job, afterUpload: true)
        }
    }

    private func evaluateWatch(_ job: Job, _ session: PrinterSession) {
        guard case .watching(let marker, _, let baseline, let fence) = job.phase else { return }
        if job.a1Start != nil {
            if let state = a1StartState(job, session) { recordA1Start(job, state) }
            return
        }
        let after = fence.after(in: session.id)
        if PrintWatch.stateMoved(session.report, after: after, baseline: baseline) { job.stateMoved = true }
        if job.stateMoved, session.report.received("gcode_state", after: after),
           let state = session.report.gcodeState?.uppercased(), !state.isEmpty,
           !["IDLE", "FINISH", "FAILED"].contains(state) {
            job.sawBusyAfterAnswer = true
        }
        switch PrintWatch.verdict(session.report, after: after, marker: marker, taskName: job.command.request.taskName,
                                  baseline: baseline, stateMoved: job.stateMoved, preparingReported: job.preparingReported,
                                  sawBusy: job.sawBusyAfterAnswer) {
        case .attention: finish(job, .watch(jobID: job.id, state: .attention))
        case .completed: finish(job, .watch(jobID: job.id, state: .completed))
        case .printing: finish(job, .watch(jobID: job.id, state: .printing))
        case .preparing:
            job.preparingReported = true
            emit(.watch(jobID: job.id, state: .preparing))
        case .none: break
        }
    }

    private func beginWatch(_ job: Job, _ session: PrinterSession, baseline: WatchBaseline,
                            errCode: Int?, reason: String?) {
        job.phase = .watching(marker: PrintWatch.marker(forPrinterFile: job.printerFile ?? ""),
                              deadline: clock() + timings.watchDuration, baseline: baseline,
                              fence: WatchFence(session: session.id, reportsAtAnswer: session.report.reportCount))
        emit(.result(jobID: job.id, outcome: .sent, errCode: errCode, reason: reason))
    }

    private func a1StartState(_ job: Job, _ session: PrinterSession) -> WatchState? {
        guard let start = job.a1Start, session.id == job.session,
              session.report.reportCount > start.reportsAtSend,
              let report = session.report.a1StartReport, report.taskID == start.taskID else { return nil }
        return report.state
    }

    private func recordA1Start(_ job: Job, _ state: WatchState) {
        if state != .preparing {
            finish(job, .watch(jobID: job.id, state: state))
        } else if !job.preparingReported {
            job.preparingReported = true
            emit(.watch(jobID: job.id, state: .preparing))
        }
    }

    /// Read-only: a watch may reopen a session to keep following the start.
    private func reconnectForWatch(_ job: Job) {
        job.reconnectAt = clock() + timings.watchReconnect
        guard let code = AccessCode.read(credentials, configuration: configuration) else { return }
        _ = openSession(accessCode: code)
    }

    private func publishQuery(_ query: Query) {
        guard let session, session.isSubscribed else { return finishQuery(error: "printer_unreachable") }
        var fields = query.body
        fields["command"] = "get_auto_nozzle_mapping"
        let sequence = session.nextSequence()
        query.phase = .awaiting(sequence: sequence, deadline: clock() + timings.mappingTimeout)
        do { try session.publish(fields, sequence: sequence) }
        catch {
            if self.query === query { finishQuery(error: "mapping_send_failed") }
        }
    }

    private func finishQuery(error code: String) {
        guard let query else { return }
        self.query = nil
        lastActivity = clock()
        emit(.error(code: code, requestID: query.requestID))
    }

    private func fail(_ job: Job, _ stage: LinkStage, _ code: String) {
        // Invariant: a job whose command reached the transport is never
        // reported as not sent; only a result (here: unknown) can end it.
        if publishedJobs.contains(job.id) {
            return finish(job, .result(jobID: job.id, outcome: .unknown, errCode: nil, reason: code))
        }
        finish(job, .notSent(jobID: job.id, stage: stage, code: code))
    }

    private func finish(_ job: Job, _ event: LinkEvent) {
        guard !job.isFinished else { return }
        job.phase = .finished
        job.accessCode = nil
        job.cancelUpload = nil
        lastActivity = clock()
        emit(event)
    }

    private func emit(_ event: LinkEvent) { emitEvent(event) }

    /// Constant-time comparison of equal-length ASCII tokens.
    static func equal(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var difference: UInt8 = 0
        for index in x.indices { difference |= x[index] ^ y[index] }
        return difference == 0
    }
}
