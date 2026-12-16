import Combine
import Foundation
import CoreFoundation
import PrinterFileTransfer
import SwiftUI

/// This boundary receives only a local correlation key, an admission time,
/// and closed enums. No printer response, filename or device identity.
@MainActor protocol StudioPrintUsageRecording: AnyObject {
    var enabled: Bool { get }
    func printOutcome(_ event: StudioUsageSharing.Event, route: StudioUsageSharing.Route, jobKey: String, startedAt: Date)
    func printMilestone(_ metric: StudioUsageSharing.PrintMetric, jobKey: String, startedAt: Date)
    func printOutcome(_ event: StudioUsageSharing.Event, route: StudioUsageSharing.Route, jobKey: String,
                      startedAt: Date, reason: StudioUsageSharing.PrintMetric?)
    func recoverPrintStart(jobKey: String, startedAt: Date)
}
extension StudioUsageSharing: StudioPrintUsageRecording {}

/// Analytics only. Observe the existing stream after a pause, without
/// changing the operational ledger, issuing commands or polling the printer.
@MainActor final class StudioPausedUsage {
    private var token: AnyCancellable?
    private var recentPause: StudioDeviceStore.JobObservation?
    func cancel() {
        token = nil
        recentPause = nil
    }

    // A version or temperature packet clears latestJobObservation between
    // the PAUSE packet and the watcher tick. Retain only the pause, only
    // during this opted-in submission, and invalidate it on any other job.
    func prepare(_ device: StudioDeviceStore, usage: any StudioPrintUsageRecording) {
        cancel()
        token = device.jobObservations.dropFirst().compactMap { $0 }.sink { [weak self, weak usage] value in
            guard usage?.enabled == true else { self?.cancel(); return }
            self?.recentPause = value.report[.state]?.uppercased() == "PAUSE" ? value : nil
        }
    }

    func observe(_ device: StudioDeviceStore, usage: any StudioPrintUsageRecording,
                 id: UUID, created: Date, serialHash: String, session: UUID,
                 file: String, taskID: String? = nil, stored: Bool = false) {
        let candidate = device.latestJobObservation ?? recentPause
        cancel()
        guard usage.enabled, device.activitySessionID == session,
              let pause = candidate, pause.transportSessionID == session,
              (0...10).contains(ProcessInfo.processInfo.systemUptime - pause.receipt.receivedUptime),
              pause.printerSerialSHA256 == serialHash, pause.receipt.receivedAt >= created,
              pause.report[.state]?.uppercased() == "PAUSE", device.statusIsFresh else { return }
        let job = pause.report[.jobID]
        // Unlike unique uploads, stored paths can be reused by other print jobs.
        guard !stored || (job.flatMap(Int64.init) ?? 0) > 0 else { return }
        let matches: (StudioPrinterJobReport) -> Bool = { report in
            if let taskID { return report.localSubtaskID == taskID }
            guard !file.isEmpty, let actual = report[.gcodeFile] else { return false }
            return actual == file || actual.hasSuffix("/" + file)
        }
        guard matches(pause.report) else { return }
        token = device.jobObservations.dropFirst().compactMap { $0 }.sink { [weak self, weak device, weak usage] next in
            // The store clears its previous observation before each packet.
            // Only an actual report can confirm a start or change the binding.
            guard let device, let usage, usage.enabled,
                  device.activitySessionID == session, next.transportSessionID == session,
                  next.printerSerialSHA256 == serialHash,
                  next.receipt.arrived(after: pause.receipt, within: 25 * 60),
                  Date().timeIntervalSince(created) <= 25 * 60,
                  (0...10).contains(ProcessInfo.processInfo.systemUptime - next.receipt.receivedUptime) else {
                self?.cancel(); return
            }
            let report = next.report
            if (report.presentFields.contains(taskID == nil ? .gcodeFile : .subtaskID) && !matches(report)) ||
                (job != nil && report.presentFields.contains(.jobID) && report[.jobID] != job) {
                self?.cancel(); return
            }
            switch report[.state]?.uppercased() {
            case "RUNNING":
                guard matches(report), !stored || report[.jobID] == job else { return }
                self?.cancel()
                usage.recoverPrintStart(jobKey: id.uuidString, startedAt: created)
            case "FINISH", "FAILED", "IDLE", "CANCELLED", "CANCELED": self?.cancel()
            default: break
            }
        }
    }
}

/// A print started over the printer's own local interface, which the owner
/// opens with LAN-only + Developer Mode: the sliced project is uploaded to the
/// printer with the access code (FTPS), then Bambu's `project_file` print
/// command is sent on this app's local session. No cloud, no Mac.
///
/// Safety rules: the job is written to disk before the upload and again before
/// the print command, which is sent at most once and never retried. A job whose
/// outcome is unknown blocks the next one until the owner has checked the printer.
struct StudioLANPrintJob: Codable, Equatable, Identifiable {
    /// sent: accepted, the printer is getting ready (calibrating, heating).
    /// printing: the printer reports RUNNING for this file.
    /// attention: accepted, then the printer paused, failed or raised an error.
    /// Mac route only: uploadingToMac (recorded before the PUT to the Mac),
    /// submitting (recorded before the one POST), unconfirmed (the Mac sent it
    /// but never saw the print start). Every other Mac-route state mirrors the
    /// Mac's own record of the job (uploading = the Mac uploading to the printer).
    enum State: String, Codable {
        case uploading, sending, sent, printing, completed, attention, failed, uncertain
        case uploadingToMac, submitting, unconfirmed
    }
    /// direct: this iPad uploads and sends on its own local session.
    /// viaMac: the paired controller does both; this iPad follows its record.
    enum Route: String, Codable { case direct, viaMac }
    let id: UUID
    let createdAt: Date
    var state: State
    var taskName: String
    var remoteFile: String?
    var uploadedBytes = 0
    var totalBytes = 0
    var reason: String?
    var acknowledged = false
    /// Keep a successful command reply even if confirming the start later
    /// times out or the app closes. Uncertainty must not rewrite acceptance.
    var commandAccepted = false
    var route: Route = .direct
    /// Mac route: the artifact ID of the PUT, chosen and recorded before it.
    var artifactID: UUID?
    /// Mac route: the Mac's own state and stage for this job, as last read.
    /// nil means the Mac has never answered about it (the POST's answer was
    /// lost), so only reading its record, or a void, can settle it.
    var macState: String?
    var macStage: String?
    /// Mac route: the Mac's upload of the file to the printer.
    var macUploadedBytes: Int?
    var macTotalBytes: Int?
    /// Mac route: the Mac had this job, then answered that it has no record.
    /// Then the owner can settle it on this iPad alone, after checking the printer.
    var macRecordMissing = false
    /// Mac route: the controller this job was handed to (from the status the
    /// submission was checked against), recorded before the upload. Reads,
    /// voids and acknowledgements go only to that controller; another one's
    /// answer is never evidence about this job. nil on records written
    /// before the binding existed.
    var macControllerID: UUID?
    /// nil is exclusively the original, unscoped controller route. Older
    /// records must never be read or settled against a secondary ledger.
    var macPrinterScope: String?
    /// Prior helpers combined RUNNING and FINISH into a single “printing”
    /// receipt. Never count that ambiguous historical outcome as RUNNING.
    var macReportsRunningOnly = false
    /// Mac route: the owner checked the printer and dismissed this job on the
    /// iPad because its Mac could no longer settle it. Kept in the history;
    /// nothing was claimed about the print and nothing is sent again.
    var settledOnIPad = false
    /// Preserve the command transport across a lost POST reply. A GET
    /// after reconnect can travel over a different route. No marker on
    /// older jobs, calibration, or a print admitted without sharing.
    var pendingUsageRoute: StudioUsageSharing.Route?

    /// The first conclusive observation consumes the marker. In particular,
    /// never infer RUNNING from upload, acceptance, FINISH, or older helpers
    /// that merged RUNNING and FINISH. A lost POST can still resolve by GET.
    mutating func takeUsageOutcome(sawRunning: Bool = false, matchedFailure: Bool = false,
                                   lookupExpired: Bool = false) -> (StudioUsageSharing.Event, StudioUsageSharing.Route)? {
        guard let carrier = pendingUsageRoute else { return nil }
        let event: StudioUsageSharing.Event
        switch state {
        case .printing:
            event = (route == .direct ? commandAccepted : macReportsRunningOnly) ? .printStarted : .printUnconfirmed
        case .completed:
            event = route == .direct && commandAccepted && sawRunning ? .printStarted : .printUnconfirmed
        case .failed: event = .printFailed
        case .attention:
            if route == .direct && commandAccepted && sawRunning { event = .printStarted }
            else { event = matchedFailure ? .printFailed : .printUnconfirmed }
        case .uncertain where wantsMacLookup && !lookupExpired: return nil
        case .uncertain, .unconfirmed: event = .printUnconfirmed
        case .uploading, .sending, .sent, .uploadingToMac, .submitting:
            guard lookupExpired else { return nil }
            event = .printUnconfirmed
        }
        pendingUsageRoute = nil
        return (event, carrier)
    }

    enum CodingKeys: String, CodingKey {
        case id, createdAt, state, taskName, remoteFile, uploadedBytes, totalBytes, reason, acknowledged, commandAccepted
        case route, artifactID, macState, macStage, macUploadedBytes, macTotalBytes, macRecordMissing
        case macControllerID, macPrinterScope, settledOnIPad, macReportsRunningOnly, pendingUsageRoute
    }

    var finished: Bool {
        if route == .viaMac { return [.sent, .printing, .completed, .attention, .unconfirmed, .failed, .uncertain].contains(state) }
        return [.sent, .printing, .completed, .attention, .failed, .uncertain].contains(state)
    }
    /// In flight, or unknown and not yet checked by the owner. A Mac-route
    /// job also blocks while the Mac watches for the start, and after a
    /// pause/error or an unseen start until the owner has checked (as the Mac does).
    var blocks: Bool {
        if route == .viaMac {
            return [.uploadingToMac, .submitting, .uploading, .sending, .sent].contains(state) ||
                ([.uncertain, .attention, .unconfirmed].contains(state) && !acknowledged)
        }
        // Acceptance is not evidence that the printer started. Keep this
        // durable fence even if the in-memory start watch ends or the app closes.
        return state == .uploading || state == .sending || state == .sent ||
            (state == .uncertain && !acknowledged)
    }

    /// Mac route: the Mac has (or may have) this job and its record should be
    /// read again: it is in flight there, or the POST's answer was lost.
    var wantsMacLookup: Bool {
        guard route == .viaMac, !macRecordMissing, !settledOnIPad else { return false }
        if macState == nil { return state == .uncertain }
        return [.uploading, .sending, .sent].contains(state)
    }
    /// Mac route: the Mac reported an outcome the owner must check, and only
    /// the Mac can clear (POST /acknowledge).
    var needsMacAcknowledgement: Bool {
        route == .viaMac && macState != nil && !macRecordMissing && !acknowledged &&
            [.uncertain, .attention, .unconfirmed].contains(state)
    }

    var headline: String {
        if route == .viaMac { return macHeadline }
        switch state {
        case .uploading: return "Uploading to the printer…"
        case .sending: return "Starting the print…"
        case .sent: return "Sent. The printer is getting ready…"
        case .printing: return "Printing"
        case .completed: return "Print completed"
        case .attention: return "The printer needs attention"
        case .failed: return "The print didn't start"
        case .uncertain: return commandAccepted ? "Print start not confirmed" : "Check the printer"
        case .uploadingToMac, .submitting, .unconfirmed: return macHeadline
        }
    }

    private var macHeadline: String {
        switch state {
        case .uploadingToMac: return "Uploading to your computer…"
        case .submitting: return "Handing the print to your computer…"
        case .uploading: return "Your computer is uploading to the printer…"
        case .sending: return "Your computer is starting the print…"
        case .sent: return "Sent. The printer is getting ready…"
        case .printing: return macReportsRunningOnly ? "Printing" : "Companion reported a start or completion"
        case .completed: return "Print completed"
        case .attention: return "The printer needs attention"
        case .unconfirmed: return "Check the printer"
        case .failed: return "The print didn't start"
        case .uncertain: return "Check the printer"
        }
    }

    var detail: String? {
        if route == .viaMac {
            if settledOnIPad {
                return "You checked the printer and dismissed this on the iPad. The computer that took it never gave a final answer. Polyform Slicer won't send it again." +
                    (reason.map { " (\($0))" } ?? "")
            }
            switch state {
            case .failed: return "Nothing was printed." + (reason.map { " \($0)" } ?? "")
            case .uncertain where macState == nil:
                return "Your computer may have this print; its answer was lost. Polyform Slicer is checking your computer's record and won't send it again." + (reason.map { " (\($0))" } ?? "")
            case .uncertain:
                return "It may have started; the printer's answer was lost. Check the printer before printing again. Nothing will be resent." + (reason.map { " (\($0))" } ?? "")
            case .unconfirmed:
                return "Your computer sent it, but the printer hasn't shown it starting. Check the printer." + (reason.map { " \($0)" } ?? "")
            case .sent, .attention, .printing, .completed, .uploading, .sending: return reason
            case .uploadingToMac, .submitting: return nil
            }
        }
        switch state {
        case .failed: return "Nothing was printed." + (reason.map { " \($0)" } ?? "")
        case .uncertain:
            if commandAccepted {
                return "The printer accepted the job, but its start was not confirmed. Check the receiving printer before clearing this warning. Polyform Slicer won't resend it."
                    + (reason.map { " (\($0))" } ?? "")
            }
            return "It may have started; the printer's answer was lost. Check the printer before printing again. Polyform Slicer won't resend it." + (reason.map { " (\($0))" } ?? "")
        case .sent, .attention, .printing: return reason
        default: return nil
        }
    }
}

extension StudioLANPrintJob {
    /// Records written before the Mac route existed have no route: they are
    /// direct prints and read exactly as before.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        state = try values.decode(State.self, forKey: .state)
        taskName = try values.decode(String.self, forKey: .taskName)
        remoteFile = try values.decodeIfPresent(String.self, forKey: .remoteFile)
        uploadedBytes = try values.decode(Int.self, forKey: .uploadedBytes)
        totalBytes = try values.decode(Int.self, forKey: .totalBytes)
        reason = try values.decodeIfPresent(String.self, forKey: .reason)
        acknowledged = try values.decode(Bool.self, forKey: .acknowledged)
        route = try values.decodeIfPresent(Route.self, forKey: .route) ?? .direct
        commandAccepted = try values.decodeIfPresent(Bool.self, forKey: .commandAccepted) ?? false
        if route == .direct && [.sent, .printing, .completed, .attention].contains(state) { commandAccepted = true }
        artifactID = try values.decodeIfPresent(UUID.self, forKey: .artifactID)
        macState = try values.decodeIfPresent(String.self, forKey: .macState)
        macStage = try values.decodeIfPresent(String.self, forKey: .macStage)
        macUploadedBytes = try values.decodeIfPresent(Int.self, forKey: .macUploadedBytes)
        macTotalBytes = try values.decodeIfPresent(Int.self, forKey: .macTotalBytes)
        macRecordMissing = try values.decodeIfPresent(Bool.self, forKey: .macRecordMissing) ?? false
        macControllerID = try values.decodeIfPresent(UUID.self, forKey: .macControllerID)
        macPrinterScope = try values.decodeIfPresent(String.self, forKey: .macPrinterScope)
        if let macPrinterScope, !StudioControllerReviewValidation.digest(macPrinterScope) {
            throw DecodingError.dataCorruptedError(forKey: .macPrinterScope, in: values, debugDescription: "Invalid printer identity")
        }
        macReportsRunningOnly = try values.decodeIfPresent(Bool.self, forKey: .macReportsRunningOnly) ?? false
        settledOnIPad = try values.decodeIfPresent(Bool.self, forKey: .settledOnIPad) ?? false
        // An unknown analytics value cannot make print history unreadable.
        pendingUsageRoute = try? values.decode(StudioUsageSharing.Route.self, forKey: .pendingUsageRoute)
    }

    /// The iPad state for the Mac's job state. Anything unknown is uncertain.
    static func mirroredState(_ macState: String) -> State {
        switch macState {
        case "uploading": return .uploading
        case "sending": return .sending
        case "sent": return .sent
        case "printing": return .printing
        case "completed": return .completed
        case "attention": return .attention
        case "unconfirmed": return .unconfirmed
        case "failed": return .failed
        default: return .uncertain
        }
    }

    /// Order of a Mac job's life, so an older answer never undoes a newer one.
    static func macProgress(_ state: State) -> Int {
        switch state {
        case .uploadingToMac, .submitting: return -1
        case .uploading: return 0
        case .sending: return 1
        case .sent: return 2
        case .printing, .completed, .attention, .unconfirmed, .failed, .uncertain: return 3
        }
    }
}

enum StudioLANPrintError: LocalizedError {
    case notConnected, busy, blocked, printerBusy, packageUnavailable, recordUnavailable, historyUnavailable
    case macUnavailable(String), packageTooLarge
    /// A job in another ledger (the controller's command record, its LAN or
    /// bridge print ledger) must be finished or checked first.
    case otherLedger(String)
    var errorDescription: String? {
        switch self {
        case .otherLedger(let reason): return reason
        case .notConnected: return "Connect to your printer in Device first."
        case .busy: return "A print is already being sent."
        case .blocked: return "A previous print needs checking first."
        case .printerBusy: return "The printer is busy. Wait until it's idle."
        case .packageUnavailable: return "The print file couldn't be read. Slice the plate again."
        case .recordUnavailable: return "Polyform Slicer couldn't save the print record, so nothing was sent."
        case .historyUnavailable: return "Polyform Slicer couldn't read the saved print history. Printing is blocked to avoid sending a job twice."
        case .macUnavailable(let reason): return reason.isEmpty ? "Your computer can't print right now." : reason
        case .packageTooLarge:
            return "This package exceeds the connected Mac’s print-file limit. Update the companion or print on the printer’s Wi-Fi."
        }
    }
}

/// Reads the printer's reports after the print command for evidence that
/// this print started. The report is merged from partial updates, so a field
/// can still hold the previous job's value: a FINISH or FAILED left from the
/// last print, or the same task name when a project is printed again, proves
/// nothing. Only what appeared after the command counts: our own uploaded
/// file (a name used once) in gcode_file, together with a gcode_state the
/// printer moved to after the command, or a print_error that wasn't there.
struct StudioLANStartWatch: Equatable, Sendable {
    /// The fields the watch reads from one printer report.
    struct Report: Equatable, Sendable {
        var state: String?
        var gcodeFile: String?
        var jobName: String?
        var printError: Int?
        var hms: [String] = []
    }
    enum Verdict: Equatable, Sendable {
        /// RUNNING was observed. Completion alone never counts as observed running.
        case printing(newHMS: [String])
        case completed
        /// Our file paused, failed or raised a new error after the command.
        case attention(String)
        /// Our file is being prepared (heating, leveling, calibrating). Shown once.
        case preparing
    }

    /// Our uploaded file's name without its extension ("native-<uuid>").
    let marker: String
    let taskName: String
    /// What the printer reported just before the command.
    let baseline: Report
    /// gcode_state has been reported with a value other than the baseline's,
    /// so every state seen from then on was reported after the command.
    private(set) var stateMoved = false
    private(set) var announcedPreparing = false
    /// A busy state (not IDLE/FINISH/FAILED) was reported after the command.
    private(set) var sawBusy = false
    private(set) var matchedFailure = false

    static let stoppedBeforeStart = "The print stopped before it started (canceled or failed)."

    init(marker: String, taskName: String, baseline: Report) {
        self.marker = marker; self.taskName = taskName; self.baseline = baseline
    }

    /// A report from a new connection (even to the same printer), or a stale
    /// report, cannot settle the command sent on the original session.
    mutating func observe(_ report: Report, session: UUID?, expectedSession: UUID, isFresh: Bool) -> Verdict? {
        guard session == expectedSession, isFresh else { return nil }
        return observe(report)
    }

    mutating func observe(_ report: Report) -> Verdict? {
        let state = report.state?.uppercased() ?? ""
        if !state.isEmpty, state != (baseline.state?.uppercased() ?? "") { stateMoved = true }
        // Busy after the command, then idle again: the printer is no longer
        // starting anything (the print was cancelled or failed while it was
        // preparing). This ends the wait; it never claims printing.
        let idle = ["IDLE", "FINISH", "FAILED"].contains(state)
        let backToIdle = sawBusy && idle
        if stateMoved, !state.isEmpty, !idle { sawBusy = true }
        let ours = !marker.isEmpty && (report.gcodeFile ?? "").contains(marker)
        guard ours else {
            if backToIdle { return .attention(Self.stoppedBeforeStart) }
            // A changed task name alone is only a hint that the printer is
            // getting ready; it never settles the job either way.
            if stateMoved, !announcedPreparing, report.gcodeFile == nil, report.jobName == taskName,
               report.jobName != baseline.jobName, state == "PREPARE" || state == "SLICING" {
                announcedPreparing = true
                return .preparing
            }
            return nil
        }
        matchedFailure = stateMoved && state == "FAILED"
        let newError = (report.printError ?? 0) != 0 && report.printError != baseline.printError
        if newError { return .attention("The printer reported an error.") }
        guard stateMoved else { return nil }
        switch state {
        case "PAUSE": return .attention("The printer paused the print.")
        case "FAILED": return .attention("The printer stopped the print.")
        case "FINISH": return .completed
        case "RUNNING": return .printing(newHMS: report.hms.filter { !baseline.hms.contains($0) })
        case "PREPARE", "SLICING":
            guard !announcedPreparing else { return nil }
            announcedPreparing = true
            return .preparing
        case "IDLE" where backToIdle: return .attention(Self.stoppedBeforeStart)
        default: return nil
        }
    }
}

extension StudioLANStartWatch.Report {
    init(_ snapshot: StudioPrinterSnapshot?) {
        let notices = snapshot?.hms.filter { !$0.isHiddenFromAlerts } ?? []
        self.init(state: snapshot?.state?.uppercased(), gcodeFile: snapshot?.gcodeFile, jobName: snapshot?.jobName,
                  printError: snapshot?.printError, hms: notices.map(\.text))
    }
}

/// A1 firmware can report a local start via push_status without replying
/// to project_file. Match the new task on this authenticated subscription.
@MainActor private final class StudioA1StartObservation {
    private(set) var preparing = false
    private(set) var started = false
    private(set) var completed = false
    private(set) var failed = false
    private(set) var attention: String?
    private var observer: AnyCancellable?
    let taskID: String

    init(device: StudioDeviceStore, session: UUID, serial: String, taskID: String) {
        self.taskID = taskID
        let after = ProcessInfo.processInfo.systemUptime
        let serialHash = StudioRemotePrintPolicy.printerSerialSHA256(serial)
        observer = device.jobObservations.dropFirst().compactMap { $0 }.sink { [weak self] value in
            guard value.transportSessionID == session, value.printerSerialSHA256 == serialHash,
                  value.receipt.receivedUptime >= after,
                  value.report.localSubtaskID == taskID else { return }
            switch value.report[.state]?.uppercased() {
            case "PREPARE", "SLICING": self?.preparing = true
            case "RUNNING": self?.started = true
            case "FINISH": self?.completed = true
            case "PAUSE": self?.attention = "The printer paused the print. Check the printer's screen."
            case "FAILED":
                self?.failed = true
                self?.attention = "The print stopped during startup. Check the printer's screen."
            default: break
            }
        }
    }
}

@MainActor final class StudioLANPrinter: ObservableObject {
    struct FeedEvidence: Equatable {
        let feeds: [StudioFeedReview.Feed]
        let tools: [StudioFeedReview.Tool]

        func handoffTools(proof: StudioRemotePrintModelProof, lan: StudioControllerLanPrintStatus?) -> [StudioFeedReview.Tool]? {
            guard proof.exactModel == StudioRemotePrintModelProof.h2cProduct else { return tools }
            if proof.verifiedH2CProduct || lan?.h2c_tool_review == 1 {
                guard !tools.isEmpty, tools.allSatisfy({ $0.nozzle_type != nil && $0.actual_id != nil }) else { return nil }
                return tools
            }
            // Legacy helpers have a strict v1 shape and cannot resolve aliases.
            guard lan?.h2c_tool_review == nil,
                  tools.allSatisfy({ $0.actual_id == nil || $0.actual_id == $0.id }) else { return nil }
            return tools.map { .init(id: $0.id, diameter_um: $0.diameter_um) }
        }
    }
    struct Request {
        let package: StudioPrintPackage
        let taskName: String
        let plateIndex: Int
        let amsMapping: [Int]
        let amsMapping2: [[String: Int]]
        let nozzleMapping: [Int]?
        let useAMS: Bool
        /// Bambu's option encoding: 0 off, 1 on, 2 auto.
        let bedLeveling: Int
        let flowCalibration: Int
        let nozzleOffsetCalibration: Int
        let timelapse: Bool
        /// The printer the AMS slots and hotends were read from (the SHA-256
        /// of its serial). The Mac route prints only when the Mac's printer
        /// link drives this same printer; nil means unknown, so it doesn't.
        var printerSerialSHA256: String? = nil
        /// Exact catalog model of the sliced and reviewed plate. Calibration
        /// retains its dedicated local review.
        var printerModel: String? = nil
        var rackPrintReview: StudioRackPrintReview? = nil
        var feedEvidence: FeedEvidence? = nil
        /// Calibration tasks only (flow dynamics wizard): the real plate and
        /// Bambu's bed_leveling boolean. nil keeps an ordinary print's fields.
        var bedType: String? = nil
        var bedLevelingOn: Bool? = nil
        var isCalibrationTask: Bool { bedType != nil || bedLevelingOn != nil }
    }

    static let idleStates: Set<String> = ["IDLE", "FINISH", "FAILED"]

    @Published private(set) var jobs: [StudioLANPrintJob] = []
    @Published private(set) var recordIssue: String?
    let fileTransfers: StudioFileTransferStore
    private var liveUploadBytes: [UUID: Int] = [:]
    private var liveUploadPublished: [UUID: ContinuousClock.Instant] = [:]
    private(set) var isSending = false
    /// The running uploads, so "Cancel upload" can stop one before the print command.
    private var uploadTasks: [UUID: Task<String, Error>] = [:]
    typealias TestUpload = @Sendable (ImmutablePrintPackage, PrinterSelectionLease, String) async throws -> String
    private let testUpload: TestUpload?
    private let printerReplyTimeout: TimeInterval
    /// Uploads the owner cancelled: their print command is never sent.
    @Published private(set) var cancelledUploads: Set<UUID> = []
    static let cancelledText = "Upload canceled. The print wasn't sent."
    /// Uploads stopped because iPadOS ended Studio's background time (UX #20).
    private var expiredUploads: Set<UUID> = []
    static let backgroundExpiredText = "Polyform Slicer was away from the screen too long, so the upload stopped. The print wasn't sent. Send it again from Print."
    /// Background time for each print being sent, so switching apps doesn't stop it.
    private var sendBackgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]
    private let backgroundActivity: StudioBackgroundActivity
    /// Keeps the printer connection while a print is being sent (StudioApp).
    private let sendActivity: StudioPrintSendActivity

    /// Whether this job can still be cancelled: only while it uploads, before
    /// the print command is recorded as in flight (.sending).
    func canCancelUpload(_ id: UUID) -> Bool {
        jobs.first { $0.id == id }?.state == .uploading && !cancelledUploads.contains(id)
    }

    /// Stops an upload. The print command is never sent after this, even if
    /// the file finished uploading meanwhile.
    @discardableResult
    func cancelUpload(_ id: UUID) -> Bool {
        guard canCancelUpload(id) else { return false }
        cancelledUploads.insert(id)
        uploadTasks[id]?.cancel()
        return true
    }

    /// The direct job still uploading or being sent (for the "Sending to printer" chip).
    var startingJob: StudioLANPrintJob? {
        jobs.last { $0.route != .viaMac && ($0.state == .uploading || $0.state == .sending) }
    }
    /// The job whose start is being watched. While set, no other print starts
    /// (the printer can still report IDLE while it reads the file).
    @Published private(set) var watchingJob: UUID?
    private var watchTask: Task<Void, Never>?
    private let recordURL: URL?
    private let usage: any StudioPrintUsageRecording
    private let pausedUsage = StudioPausedUsage()
    private weak var companionUsageDevice: StudioDeviceStore?
    private var companionUsageBinding: (id: UUID, serial: String, session: UUID)?

    private func milestone(_ id: UUID, _ metric: StudioUsageSharing.PrintMetric) {
        guard usage.enabled, let job = jobs.first(where: { $0.id == id }), job.pendingUsageRoute != nil else { return }
        usage.printMilestone(metric, jobKey: id.uuidString, startedAt: job.createdAt)
    }
    /// Mac route: jobs whose answer was lost and that the Mac says it has no
    /// record of (read this session). Only these can be voided.
    @Published private(set) var missingOnMac: Set<UUID> = []
    /// Mac route: jobs with a read, void or acknowledgement in flight.
    @Published private(set) var macBusy: Set<UUID> = []
    /// Mac route: the job whose record is being read again in the background.
    /// When this isn't the job on screen, the owner can check again.
    @Published private(set) var macFollowingJob: UUID?
    private var macFollowTask: Task<Void, Never>?
    private var macFollowToken: UUID?
    private let macPollDelay: @Sendable (TimeInterval) async -> Void

    var latest: StudioLANPrintJob? { jobs.last }
    var blockingJob: StudioLANPrintJob? { jobs.last(where: \.blocks) }

    /// UI tests use the same isolated document root as the model. Never load
    /// or rewrite the normal app's durable print history during an offline tour.
    static func application(environment: [String: String] = ProcessInfo.processInfo.environment) -> StudioLANPrinter {
        guard let session = environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) else {
            return StudioLANPrinter()
        }
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioUITests", isDirectory: true)
            .appendingPathComponent(session.uuidString, isDirectory: true)
        #if targetEnvironment(simulator)
        // UI tests only (simulator): the flow dynamics fixture's upload lands
        // on the test printer's in-memory USB stick. Synthetic bytes, no network.
        let calibrationUpload: TestUpload = { _, _, _ in
            let name = "studio-calibration-\(UUID().uuidString.prefix(8).lowercased()).gcode.3mf"
            StudioStorageMemoryBrowser.shared.replace(try PrinterStoragePath(relativePath: name),
                                                      data: Data("synthetic calibration upload".utf8), modified: Date())
            return name
        }
        let upload: TestUpload?
        if environment["STUDIO_UI_TEST_CALIBRATION_FIXTURE"] == "1" {
            upload = calibrationUpload
        } else if let fixture = StudioDeviceUIFixture.selectedName(testSession: session, environment: environment),
                  StudioDeviceUIFixture.syntheticProjectStarts.contains(fixture) {
            upload = { _, _, _ in "synthetic-project.gcode.3mf" }
        } else {
            upload = nil
        }
        let printer = StudioLANPrinter(storageRoot: root, testUpload: upload)
        #else
        let printer = StudioLANPrinter(storageRoot: root)
        #endif
        #if targetEnvironment(simulator)
        if environment["STUDIO_UI_TEST_PRINT_HISTORY_FIXTURE"] == "retained", printer.jobs.isEmpty,
           printer.recordIssue == nil {
            printer.jobs = [StudioLANPrintJob(id: UUID(), createdAt: Date(), state: .uncertain,
                                            taskName: "Earlier Benchy", remoteFile: "fixture-earlier-benchy.gcode.3mf")]
            do { try printer.persist() }
            catch { printer.recordIssue = StudioLANPrintError.historyUnavailable.errorDescription }
        }
        #endif
        return printer
    }

    init(storageRoot: URL? = nil,
         macPollDelay: @escaping @Sendable (TimeInterval) async -> Void = { seconds in _ = try? await Task.sleep(for: .seconds(seconds)) },
         backgroundActivity: StudioBackgroundActivity = .application, sendActivity: StudioPrintSendActivity? = nil,
         testUpload: TestUpload? = nil, printerReplyTimeout: TimeInterval = 20,
         usage: any StudioPrintUsageRecording = StudioUsageSharing.shared) {
        self.usage = usage
        self.testUpload = testUpload
        self.printerReplyTimeout = printerReplyTimeout
        self.macPollDelay = macPollDelay
        self.backgroundActivity = backgroundActivity
        self.sendActivity = sendActivity ?? .shared
        let base = storageRoot ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        fileTransfers = StudioFileTransferStore(storageRoot: base, background: backgroundActivity, activity: self.sendActivity)
        recordURL = base?.appendingPathComponent("StudioLANPrint", isDirectory: true).appendingPathComponent("jobs.json")
        guard let recordURL else { recordIssue = StudioLANPrintError.historyUnavailable.errorDescription; return }
        let data: Data
        do { data = try Data(contentsOf: recordURL) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return }
        catch { recordIssue = StudioLANPrintError.historyUnavailable.errorDescription; return }
        guard var loaded = try? JSONDecoder().decode([StudioLANPrintJob].self, from: data) else {
            recordIssue = StudioLANPrintError.historyUnavailable.errorDescription
            return // Keep the unreadable bytes; never replace them with an empty ledger.
        }
        // An app that closed mid-job: an upload alone printed nothing; a print
        // command may have been sent, so that one is unknown, never resent.
        for index in loaded.indices {
            let previousState = loaded[index].state
            if loaded[index].route == .viaMac {
                Self.recoverMacJobAfterRelaunch(&loaded[index])
            } else {
                switch loaded[index].state {
                case .uploading:
                    loaded[index].state = .failed
                    loaded[index].reason = "Polyform Slicer closed during the upload."
                case .sending, .sent:
                    loaded[index].state = .uncertain
                    loaded[index].acknowledged = false
                    loaded[index].reason = "Polyform Slicer closed before the print's start was confirmed. Check the printer's screen."
                default: break
                }
            }
            // Only a genuine recovery transition can generate an outcome.
            // Pending Companion jobs wait for the bound controller's GET.
            guard loaded[index].pendingUsageRoute != nil else { continue }
            if !usage.enabled || (previousState == loaded[index].state && !loaded[index].wantsMacLookup) {
                loaded[index].pendingUsageRoute = nil
            } else if let (event, route) = loaded[index].takeUsageOutcome() {
                usage.printOutcome(event, route: route, jobKey: loaded[index].id.uuidString, startedAt: loaded[index].createdAt)
            }
        }
        jobs = loaded
        try? persist()
    }

    /// The owner checked the printer. A direct job whose outcome is unknown
    /// is settled here. A Mac-route job is acknowledged on its Mac instead
    /// (acknowledgeViaMac), unless that Mac can no longer settle it
    /// (macSettlesHereReason): then the owner dismisses it here. That keeps
    /// the record, claims nothing about the print and never resends it.
    func acknowledge(_ id: UUID, link: (any StudioRemotePrintLink)? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == id }), !macBusy.contains(id) else { return }
        if jobs[index].route == .direct {
            guard jobs[index].state == .uncertain else { return }
            jobs[index].acknowledged = true
        } else {
            guard macSettlesHereReason(jobs[index], link: link) != nil else { return }
            // A job that may still be in flight somewhere is unknown, never done.
            if [.uploading, .sending, .sent].contains(jobs[index].state) { jobs[index].state = .uncertain }
            jobs[index].acknowledged = true
            jobs[index].settledOnIPad = true
            recordOutcome(index)
            missingOnMac.remove(id)
        }
        try? persist()
    }

    /// Uploads and starts one print. Preflight problems throw before anything
    /// is recorded or sent; after that, the outcome is in the job record.
    /// `blockedElsewhere` reads the other ledgers (the paired controller's
    /// command record, LAN print and bridge print ledgers) and is checked
    /// again right before the print command.
    func start(_ request: Request, device: StudioDeviceStore, blockedElsewhere: () -> String? = { nil },
               flushReviewBeforeUpload: () -> String? = { nil },
               created: (UUID) -> Void = { _ in }) async throws {
        guard recordIssue == nil else { throw StudioLANPrintError.historyUnavailable }
        guard !isSending, watchingJob == nil, fileTransfers.blockingRecord == nil else { throw StudioLANPrintError.busy }
        guard blockingJob == nil else { throw StudioLANPrintError.blocked }
        // project_file names Metadata/plate_<plateIndex>.gcode: Bambu's plates 1...36.
        guard (1...36).contains(request.plateIndex) else { throw StudioLANPrintError.packageUnavailable }
        if let other = blockedElsewhere() { throw StudioLANPrintError.otherLedger(other) }
        guard let access = device.localPrintAccess() else { throw StudioLANPrintError.notConnected }
        guard request.rackPrintReview == nil || !request.isCalibrationTask else { throw StudioLANCommandError.unsupportedTopology }
        if !request.isCalibrationTask {
            if let expectedSerial = request.printerSerialSHA256,
               expectedSerial != StudioRemotePrintPolicy.printerSerialSHA256(access.serial) {
                throw StudioLANCommandError.identityMonitoring
            }
            try Self.requireDirectProjectPrinter(request, device: device)
        }
        guard let state = device.snapshot?.state?.uppercased(), Self.idleStates.contains(state) else {
            throw StudioLANPrintError.printerBusy
        }
        // This requirement belongs to the reviewed printer. Losing identity
        // evidence during upload must never turn it into a weaker fallback.
        let needsDirectReview = device.directPrintReadSession == access.session
        let file = request.package.url
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
              size.intValue > 0 else { throw StudioLANPrintError.packageUnavailable }

        isSending = true
        defer { isSending = false }
        let id = UUID()
        jobs.append(StudioLANPrintJob(id: id, createdAt: Date(), state: .uploading, taskName: request.taskName,
                                      totalBytes: size.intValue,
                                      pendingUsageRoute: !request.isCalibrationTask && usage.enabled ? .unknown : nil))
        do { try persist() } catch { jobs.removeLast(); throw StudioLANPrintError.recordUnavailable }
        pausedUsage.cancel()
        companionUsageBinding = nil
        milestone(id, .printAttempt)
        created(id)
        // Switching apps mid-send keeps the connection and borrows background
        // time until the print command has its answer (UX #20).
        holdSendTime(id)
        defer { releaseSendTime(id) }

        // 1. Upload with the access code, bound to the printer this session verified.
        let uploadedFilename: String
        do {
            let sha = request.package.archiveSHA256, bytes = size.intValue
            let package = try await Task.detached(priority: .userInitiated) {
                try ImmutablePrintPackage(file: file, expectedSHA256: sha, expectedByteCount: bytes)
            }.value
            // Hashing a large package can outlast the printer report used at
            // admission. Refuse before creating any upload or print command.
            if let issue = flushReviewBeforeUpload() {
                update(id) { $0.state = .failed; $0.reason = issue + " The file wasn’t uploaded." }
                return
            }
            let lease = try PrinterSelectionLease(serial: access.serial, ipv4: access.host, generation: access.session)
            let accessCode = access.accessCode
            let uploadOverride = testUpload
            let onProgress: @Sendable (Int) -> Void = { [weak self] confirmedBytes in
                guard let self else { return }
                Task { @MainActor [weak self] in self?.uploadProgressed(id, confirmedBytes: confirmedBytes) }
            }
            let upload = Task {
                if let uploadOverride { return try await uploadOverride(package, lease, accessCode) }
                let client = try PrinterFileTransferClient(sourceCertificateChainDER: access.chain)
                let receipt = try await client.upload(package, to: lease, accessCode: accessCode) { progress in
                    onProgress(progress.confirmedBytes)
                }
                return receipt.ownedFile.filename
            }
            uploadTasks[id] = upload
            defer { uploadTasks[id] = nil }
            // Cancelled before the upload even started.
            if cancelledUploads.contains(id) { upload.cancel() }
            uploadedFilename = try await upload.value
        } catch {
            let all = max(jobs.first { $0.id == id }?.uploadedBytes ?? 0, liveUploadBytes[id] ?? 0) >= size.intValue
            finishUploadProgress(id)
            let cancelled = cancelledUploads.contains(id), expired = expiredUploads.contains(id)
            update(id, usageReason: .printTransferFailed) {
                $0.state = .failed
                $0.reason = cancelled ? Self.cancelledText : expired ? Self.backgroundExpiredText : Self.uploadReason(error, allBytesConfirmed: all)
            }
            return
        }
        finishUploadProgress(id)
        milestone(id, .printUploaded)
        update(id) { $0.remoteFile = uploadedFilename; $0.uploadedBytes = $0.totalBytes }

        // 2. The print command, recorded as in flight first, sent once, and
        // only while the same session still shows the printer idle and current.
        guard device.existingLocalPrintSession() == access.session else {
            update(id) { $0.state = .failed; $0.reason = "The printer connection changed before the print command, so it wasn't sent." }
            return
        }
        guard (device.statusIsFresh || device.canFinishBackgroundPrint(id, session: access.session)),
              let current = device.snapshot?.state?.uppercased(), Self.idleStates.contains(current) else {
            update(id) { $0.state = .failed; $0.reason = "The printer status is unavailable or no longer idle, so the print command wasn't sent." }
            return
        }
        if let evidence = request.feedEvidence {
            // Require a complete new report on the retained session after
            // upload. A temperature delta cannot renew the reviewed sources.
            let boundary = device.printReviewBoundary()
            func freshReview() -> Bool {
                device.existingLocalPrintSession() == access.session &&
                    device.printFullReceipt?.arrived(after: boundary) == true
            }
            let reviewSeconds: TimeInterval = 10
            let deadline = ContinuousClock.now + .seconds(reviewSeconds)
            func requestReview() -> StudioStatusRequestLimiter.Decision? {
                device.withExistingBackgroundPrintReview(id, session: access.session) {
                    device.requestDirectPrintStatus(.afterUpload, session: access.session)
                }
            }
            let admission = requestReview()
            var retryReadAt: ContinuousClock.Instant?
            if case .deferred(_, let delay) = admission {
                // A second, explicitly started upload can finish during the
                // cooldown. Admit at most one read, never another upload/send.
                retryReadAt = .now + .seconds(delay)
            } else if admission == nil {
                device.refreshInventoryForSync()
            }
            while !Task.isCancelled, !cancelledUploads.contains(id), !expiredUploads.contains(id),
                  device.existingLocalPrintSession() == access.session,
                  !freshReview(), ContinuousClock.now < deadline {
                if let due = retryReadAt, ContinuousClock.now >= due {
                    retryReadAt = nil
                    _ = requestReview()
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard !Task.isCancelled, !cancelledUploads.contains(id), !expiredUploads.contains(id),
                  freshReview(), device.printFullReceipt?.arrived(after: boundary, within: reviewSeconds) == true else {
                update(id) { $0.state = .failed; $0.reason = "File uploaded. No fresh nozzle and filament report arrived. No print command was sent." }
                return
            }
            if needsDirectReview || admission != nil, !device.withExistingBackgroundPrintReview(id, session: access.session, {
                device.directPrintReadSession == access.session &&
                    device.hasFullDirectPrintReview(useAMS: request.useAMS, feeds: evidence.feeds)
            }) {
                update(id) { $0.state = .failed; $0.reason = "File uploaded. The nozzle or filament changed, or the printer didn’t verify both together. Refresh and review the plate. No print command was sent." }
                return
            }
        }
        if let review = request.rackPrintReview {
            func needsFreshRackReport() -> Bool {
                device.withExistingBackgroundPrintReview(id, session: access.session) {
                    (try? device.rackPrintFeeds(for: review.printer)) == nil
                }
            }
            if needsFreshRackReport() {
                device.refreshInventoryForSync()
                let deadline = ContinuousClock.now + .seconds(8)
                while !Task.isCancelled, !cancelledUploads.contains(id), !expiredUploads.contains(id),
                      device.existingLocalPrintSession() == access.session, needsFreshRackReport(),
                      ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
        guard device.existingLocalPrintSession() == access.session,
              let state = device.snapshot?.state?.uppercased(), Self.idleStates.contains(state) else {
            update(id) { $0.state = .failed; $0.reason = "The printer changed or stopped being idle. The print command wasn't sent." }
            return
        }
        if let other = device.withExistingBackgroundPrintReview(id, session: access.session, { blockedElsewhere() }) {
            update(id) { $0.state = .failed; $0.reason = other + " The print command wasn't sent." }
            return
        }
        if !request.isCalibrationTask {
            do {
                try device.withExistingBackgroundPrintReview(id, session: access.session) {
                    try Self.requireDirectProjectPrinter(request, device: device)
                }
            } catch {
                update(id) { $0.state = .failed; $0.reason = error.localizedDescription + " The print command wasn't sent." }
                return
            }
        }
        // What the printer reported just before the command: anything it
        // still shows afterwards is the previous job's, not evidence for this one.
        let baseline = StudioLANStartWatch.Report(device.snapshot)
        // The owner cancelled: the file may be on the printer, but nothing prints.
        // Checked with no suspension point before .sending, so a cancel can't race the command.
        if cancelledUploads.contains(id) {
            update(id) { $0.state = .failed; $0.reason = Self.cancelledText }
            return
        }
        // Background time ran out during the upload: nothing more is sent.
        if expiredUploads.contains(id) {
            update(id) { $0.state = .failed; $0.reason = Self.backgroundExpiredText }
            return
        }
        let a1TaskID = Self.a1LocalTaskID(request: request, jobID: id)
        if let a1TaskID, StudioPrinterJobReport.localID(device.snapshot?.reportTree["subtask_id"]) == a1TaskID {
            update(id) { $0.state = .failed; $0.reason = "The printer is already using this task ID. No print command was sent." }
            return
        }
        guard update(id, persistOrFail: true, {
            $0.state = .sending
            if $0.pendingUsageRoute != nil { $0.pendingUsageRoute = .direct }
        }) else {
            update(id) { $0.state = .failed; $0.reason = StudioLANPrintError.recordUnavailable.errorDescription }
            return
        }
        if usage.enabled && !request.isCalibrationTask { pausedUsage.prepare(device, usage: usage) }
        let evidence = a1TaskID.map {
            StudioA1StartObservation(device: device, session: access.session, serial: access.serial, taskID: $0)
        }
        let reply: [String: Any]
        do {
            reply = try await device.sendPrinterCommand(Self.projectFile(request, file: uploadedFilename, a1TaskID: a1TaskID),
                                                        timeout: printerReplyTimeout, expectedSession: access.session,
                                                        authorizedBackgroundPrint: id,
                                                        rackPrintReview: request.rackPrintReview,
                                                        a1ProjectModel: a1TaskID == nil ? nil : request.printerModel)
        } catch StudioLANCommandError.unsupportedTopology {
            update(id, usageReason: .printPreflightFailed) { $0.state = .failed; $0.reason = "The printer or its hotends changed. The print command wasn't sent." }
            return
        } catch StudioLANCommandError.identityMonitoring {
            update(id, usageReason: .printPreflightFailed) { $0.state = .failed; $0.reason = "The printer connection changed. Review the printer and try again." }
            return
        } catch StudioLANCommandError.sendFailed {
            update(id) { $0.state = .failed; $0.reason = "The print command couldn't be sent." }
            return
        } catch StudioLANCommandError.timeout where evidence != nil {
            // Some A1 firmware acknowledges the job in status, not a command
            // reply. Keep the ledger closed to further sends while checking.
            update(id) { $0.reason = "Waiting for the printer to report this job." }
            device.refreshInventoryForSync()
            followLocalStart(id, file: uploadedFilename, taskName: request.taskName, baseline: baseline,
                             session: access.session, device: device, a1Evidence: evidence, requiresTaskID: true)
            return
        } catch {
            update(id) { $0.state = .uncertain; $0.reason = (error as? LocalizedError)?.errorDescription }
            return
        }
        // Accepted only on an explicit success with no error code. A refusal
        // is a failure; anything else is unknown and is never resent.
        let result = (reply["result"] as? String)?.lowercased()
        let errorCode: Int?
        switch reply["err_code"] {
        case nil: errorCode = 0
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
            errorCode = Int(number.stringValue)
        case let text as String: errorCode = Int(text)
        default: errorCode = nil
        }
        let reason = reply["reason"] as? String
        let refusalCode: String? = errorCode.flatMap { $0 == 0 ? nil : "code \($0)" }
        if refusalCode != nil || result == "fail" || result == "failed" {
            let detail = [reason, refusalCode].compactMap { $0 }.joined(separator: ", ")
            update(id) { $0.state = .failed; $0.reason = "The printer refused the print" + (detail.isEmpty ? "." : ": \(detail).") }
            return
        }
        guard result == "success", errorCode == 0 else {
            update(id) { $0.state = .uncertain; $0.reason = "The printer's answer wasn't a clear yes" + (reason.map { ": \($0)" } ?? "") }
            return
        }
        update(id) { $0.state = .sent; $0.commandAccepted = true; $0.reason = nil }

        // 3. Watch the printer's own report for the start (read-only), in the
        // background so the sheet is free; no other print starts meanwhile.
        followLocalStart(id, file: uploadedFilename, taskName: request.taskName, baseline: baseline,
                         session: access.session, device: device, a1Evidence: evidence, requiresTaskID: evidence != nil)
    }

    private func followLocalStart(_ id: UUID, file: String, taskName: String, baseline: StudioLANStartWatch.Report,
                                  session: UUID, device: StudioDeviceStore, a1Evidence: StudioA1StartObservation?,
                                  requiresTaskID: Bool = false) {
        let watch = StudioLANStartWatch(marker: String(file.prefix { $0 != "." }), taskName: taskName, baseline: baseline)
        watchingJob = id
        watchTask = Task { [weak self] in
            await self?.watchStart(id, watch: watch, session: session, device: device,
                                   a1Evidence: a1Evidence, requiresTaskID: requiresTaskID)
            // A watch the owner stopped may finish after a newer one began.
            guard let self, self.watchingJob == id else { return }
            self.watchingJob = nil
            self.watchTask = nil
        }
    }

    /// Follows the printer's report until it is RUNNING our file (printing),
    /// or pauses, fails or raises an error (attention). Calibration and heating
    /// can take many minutes; reports from another session are ignored, and
    /// only what the printer reported after the command counts
    /// (StudioLANStartWatch).
    private func watchStart(_ id: UUID, watch initial: StudioLANStartWatch, session: UUID, device: StudioDeviceStore,
                            a1Evidence: StudioA1StartObservation?, requiresTaskID: Bool) async {
        var watch = initial
        var sessionLostAt: ContinuousClock.Instant?
        let checkingUntil = ContinuousClock.now + .seconds(30)
        func followPause() {
            guard let job = jobs.last, job.id == id, job.commandAccepted,
                  let file = job.remoteFile, let serial = device.endpoint?.serial else { return }
            pausedUsage.observe(device, usage: usage, id: id, created: job.createdAt,
                                serialHash: StudioRemotePrintPolicy.printerSerialSHA256(serial),
                                session: session, file: file, taskID: a1Evidence?.taskID)
        }
        for tick in 0..<(25 * 60) {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            // Reports from another session never settle this watch, so a changed
            // connection ends it now instead of blocking printing for 25 minutes.
            // A short gap (reconnecting) is allowed; a different session is not.
            let current = device.existingLocalPrintSession()
            if current == session { sessionLostAt = nil }
            else if current != nil || sessionLostAt.map({ ContinuousClock.now - $0 > .seconds(30) }) == true {
                update(id, usageReason: .printConnectionLost) {
                    $0.state = .uncertain
                    $0.acknowledged = false
                    $0.reason = "The connection to the printer changed while it was getting ready, so Polyform Slicer can't confirm the start. Check the printer's screen before printing again."
                }
                return
            } else if sessionLostAt == nil { sessionLostAt = .now }
            let fresh = device.statusIsFresh || device.canObserveBackgroundPrint(session: session)
            if let a1Evidence, current == session, fresh {
                if let attention = a1Evidence.attention {
                    update(id, sawRunning: a1Evidence.started, matchedFailure: a1Evidence.failed,
                           usageReason: a1Evidence.started ? nil : (a1Evidence.failed ? .printPrinterFailed : .printPaused)) {
                        $0.state = .attention; $0.commandAccepted = true; $0.reason = attention
                    }
                    if !a1Evidence.failed && !a1Evidence.started { followPause() }
                    return
                }
                if a1Evidence.completed && !a1Evidence.started {
                    update(id) { $0.state = .completed; $0.commandAccepted = true; $0.reason = nil }
                    return
                }
                if a1Evidence.started {
                    update(id, sawRunning: true) { $0.state = a1Evidence.completed ? .completed : .printing; $0.commandAccepted = true; $0.reason = nil }
                    return
                }
                if a1Evidence.preparing, jobs.first(where: { $0.id == id })?.state == .sending {
                    update(id) { $0.state = .sent; $0.commandAccepted = true; $0.reason = "The printer is preparing the print." }
                }
            }
            if requiresTaskID {
                if fresh, current == session, tick % 10 == 9 { device.refreshInventoryForSync() }
                // Only the uniquely identified A1 job can settle a missing reply.
                // A generic state change or a stale filename is insufficient.
                if jobs.first(where: { $0.id == id })?.state == .sending, ContinuousClock.now >= checkingUntil { break }
                continue
            }
            guard let snapshot = device.snapshot, snapshot.state != nil else { continue }
            switch watch.observe(StudioLANStartWatch.Report(snapshot), session: current,
                                 expectedSession: session, isFresh: fresh) {
            case .attention(let what)?:
                let detail = Self.readableErrors(snapshot, serial: device.endpoint?.serial)
                let paused = snapshot.state?.uppercased() == "PAUSE"
                update(id, matchedFailure: watch.matchedFailure, usageReason: paused ? .printPaused : nil) { $0.state = .attention; $0.reason = what + (detail.map { " " + $0 } ?? "") +
                    " Check the printer's screen." }
                if paused { followPause() }
                return
            case .completed?:
                update(id) { $0.state = .completed; $0.reason = nil }
                return
            case .printing(let newHMS)?:
                let notices = Self.readableNotices(snapshot, codes: newHMS, serial: device.endpoint?.serial)
                update(id) { $0.state = .printing; $0.reason = notices }
                return
            case .preparing?:
                update(id) { $0.reason = "The printer is preparing (heating, leveling, calibrating)." }
            case nil:
                break
            }
        }
        // Timing out never proves the printer stopped. Keep the persisted
        // fence until the owner has checked it; do not permit an automatic retry.
        update(id, usageReason: .printTimeout) {
            $0.state = .uncertain
            $0.acknowledged = false
            $0.reason = $0.commandAccepted
                ? "The printer accepted the job but its start was not confirmed. Check its screen before printing again."
                : "The printer didn’t confirm this job. Check its screen before printing again."
        }
    }

    /// The printer's error and notices as sentences from the bundled dictionary,
    /// with the codes after them for reference ("Technical details").
    static func readableErrors(_ snapshot: StudioPrinterSnapshot, serial: String?) -> String? {
        let dictionary = StudioHMSDictionary.forPrinter(serial: serial, model: snapshot.printerModel)
        var sentences: [String] = [], codes: [String] = []
        if let code = snapshot.printError, code != 0 {
            if let text = dictionary.text(forPrintError: code) { sentences.append(sentence(text)) }
            codes.append("Error " + StudioPrinterSnapshot.errorText(code))
        }
        for entry in snapshot.hms.lazy.filter({ !$0.isHiddenFromAlerts }).prefix(3) {
            if let text = dictionary.text(forHMS: entry) { sentences.append(sentence(text)) }
            codes.append("HMS " + entry.text)
        }
        guard !codes.isEmpty else { return nil }
        return (sentences.isEmpty ? "" : sentences.joined(separator: " ") + " ") + "Technical details: " + codes.joined(separator: ", ") + "."
    }

    static func readableNotices(_ snapshot: StudioPrinterSnapshot, codes: [String], serial: String?) -> String? {
        guard !codes.isEmpty else { return nil }
        let dictionary = StudioHMSDictionary.forPrinter(serial: serial, model: snapshot.printerModel)
        let sentences = snapshot.hms.filter { codes.contains($0.text) }.compactMap { dictionary.text(forHMS: $0) }.map(sentence)
        return "Printer notice: " + (sentences.isEmpty ? "" : sentences.joined(separator: " ") + " ")
            + "Technical details: HMS " + codes.joined(separator: ", ") + "."
    }

    private static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasSuffix(".") || trimmed.hasSuffix("!") || trimmed.hasSuffix("?") ? trimmed : trimmed + "."
    }

    private static func requireDirectProjectPrinter(_ request: Request, device: StudioDeviceStore) throws {
        if let review = request.rackPrintReview {
            guard request.printerModel == review.printer.model,
                  request.printerSerialSHA256 == review.binding.deviceKey,
                  request.package.archiveSHA256 == review.archiveSHA256,
                  review.matches(projectFile(request, file: "")),
                  device.matchesRackPrintReview(review) else {
                throw StudioLANPrintError.otherLedger("Refresh the printer and review the hotends and filament assignments.")
            }
        } else {
            try requireProjectPrinter(request, reported: device.projectPrinterModel)
        }
    }

    private static func requireProjectPrinter(_ request: Request, reported: String?) throws {
        guard let reported, let prepared = request.printerModel, !prepared.isEmpty else {
            throw StudioLANCommandError.identityMonitoring
        }
        if let mismatch = StudioPrintSheet.modelMismatch(prepared: prepared, reported: reported) {
            throw StudioLANPrintError.otherLedger(mismatch)
        }
    }

    private static func a1LocalTaskID(request: Request, jobID: UUID) -> String? {
        guard !request.isCalibrationTask,
              let model = request.printerModel, StudioPrinterSyncObservedInventory.a1FamilyModels.contains(model) else { return nil }
        // Keep the fresh local ID inside the firmware's positive signed-32-bit range.
        let identifier = withUnsafeBytes(of: jobID.uuid) {
            $0.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        return String(identifier % UInt32(Int32.max) + 1)
    }

    /// Bambu's local `project_file` command. The verified A1-family variant
    /// references the root upload by bare name and reports the local task ID.
    static func projectFile(_ request: Request, file: String, a1TaskID: String? = nil) -> [String: Any] {
        var fields = StudioProjectFile.fields(StudioProjectFileRequest(taskName: request.taskName, plateIndex: request.plateIndex,
            amsMapping: request.amsMapping, amsMapping2: request.amsMapping2, nozzleMapping: request.nozzleMapping,
            useAMS: request.useAMS, bedLeveling: request.bedLeveling, flowCalibration: request.flowCalibration,
            nozzleOffsetCalibration: request.nozzleOffsetCalibration, timelapse: request.timelapse,
            bedType: request.bedType, bedLevelingOn: request.bedLevelingOn), file: file)
        if let a1TaskID {
            fields["url"] = "ftp://" + file
            for key in ["project_id", "task_id", "subtask_id"] { fields[key] = a1TaskID }
        }
        return fields
    }

    private static func uploadReason(_ error: Error, allBytesConfirmed: Bool) -> String {
        guard let failure = error as? TransferFailure else {
            return (error as? LocalizedError)?.errorDescription ?? "The upload failed."
        }
        let partial = (failure.remoteWriteState == .uncertain ? " A partial file may be left on the printer." : "") +
            (failure.replyCode.map { " (printer reply \($0))" } ?? "")
        switch failure.code {
        case .certificateRejected: return "The printer's identity couldn't be verified for the upload." + partial
        case .timeout where allBytesConfirmed:
            return "The upload finished but the printer didn't confirm it, so the print wasn't sent." + partial
        case .connectionFailed, .timeout: return "The printer didn't accept the upload connection. Is Developer Mode on?" + partial
        case .remoteRejected where failure.remoteWriteState == .uncertain:
            return "The printer couldn't save the file. Check for writable printer storage with enough space." + partial
        case .remoteRejected, .protocolRejected:
            switch failure.replyCode {
            case 530: return "The printer refused upload sign-in. Check the LAN access code." + partial
            case 452, 552: return "The printer reported insufficient storage space." + partial
            case 500, 501, 502, 522: return "The printer rejected a transfer command. Check firmware and protected file transfer compatibility." + partial
            default: return "The printer didn't confirm the file transfer. Check printer storage and LAN transfer settings." + partial
            }
        case .sessionNotResumed: return "The printer's upload channel wasn't accepted." + partial
        case .packageChanged, .integrityMismatch: return "The print file changed during the upload. Slice the plate again." + partial
        case .cancelled, .staleSelection: return "The upload was stopped." + partial
        default: return "The upload failed (\(failure.code.rawValue))." + partial
        }
    }

    /// Live upload bytes: every confirmation is kept here, but the published
    /// job (which redraws its views) changes at most 4 times a second and the
    /// job record on disk is written only when the job's state changes.
    private func uploadProgressed(_ id: UUID, confirmedBytes: Int) {
        let confirmed = max(liveUploadBytes[id] ?? 0, confirmedBytes)
        liveUploadBytes[id] = confirmed
        guard let job = jobs.first(where: { $0.id == id }), confirmed > job.uploadedBytes else { return }
        let now = ContinuousClock.now
        if let last = liveUploadPublished[id], now - last < .milliseconds(250), confirmed < job.totalBytes { return }
        liveUploadPublished[id] = now
        update(id, persisting: false) { $0.uploadedBytes = max($0.uploadedBytes, confirmed) }
    }
    private func finishUploadProgress(_ id: UUID) {
        if let confirmed = liveUploadBytes[id], let job = jobs.first(where: { $0.id == id }), confirmed > job.uploadedBytes {
            update(id, persisting: false) { $0.uploadedBytes = confirmed }
        }
        liveUploadBytes[id] = nil; liveUploadPublished[id] = nil
    }

    @discardableResult
    private func update(_ id: UUID, persistOrFail: Bool = false, persisting: Bool = true,
                        sawRunning: Bool = false, matchedFailure: Bool = false,
                        usageReason: StudioUsageSharing.PrintMetric? = nil,
                        _ change: (inout StudioLANPrintJob) -> Void) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return false }
        let previous = jobs[index]
        change(&jobs[index])
        guard persisting else { return true }
        if !persistOrFail {
            if previous.route == .direct, !previous.commandAccepted, jobs[index].commandAccepted {
                milestone(id, .printAccepted)
            }
            let reason: StudioUsageSharing.PrintMetric?
            if let usageReason { reason = usageReason }
            else if matchedFailure { reason = .printPrinterFailed }
            else if jobs[index].state == .failed, previous.state == .uploadingToMac {
                reason = .printPreflightFailed
            }
            else if jobs[index].state == .failed, previous.route == .direct {
                reason = previous.state == .sending ? .printCommandFailed : .printPreflightFailed
            } else { reason = nil }
            recordOutcome(index, sawRunning: sawRunning, matchedFailure: matchedFailure, reason: reason)
        }
        do { try persist(); return true } catch {
            if persistOrFail { jobs[index] = previous; return false }
            return true
        }
    }

    private func recordOutcome(_ index: Int, sawRunning: Bool = false, matchedFailure: Bool = false,
                               lookupExpired: Bool = false, reason: StudioUsageSharing.PrintMetric? = nil) {
        guard jobs[index].pendingUsageRoute != nil else { return }
        let id = jobs[index].id
        guard usage.enabled, !cancelledUploads.contains(id) else { jobs[index].pendingUsageRoute = nil; return }
        guard let (event, route) = jobs[index].takeUsageOutcome(sawRunning: sawRunning, matchedFailure: matchedFailure,
                                                              lookupExpired: lookupExpired) else { return }
        if jobs[index].state != .attention || event != .printUnconfirmed { pausedUsage.cancel() }
        usage.printOutcome(event, route: route, jobKey: id.uuidString, startedAt: jobs[index].createdAt,
                           reason: lookupExpired ? .printTimeout : reason)
    }

    /// What happens when iPadOS ends the background time while a print is
    /// being sent. Never a retry or a replay, never a claimed success.
    enum SendTimeExpiry: Equatable {
        /// Uploading: stop the upload; the print command is never sent.
        case stopUpload
        /// The print command is out: only the printer's answer settles it
        /// (no answer leaves it unknown). Nothing is stopped or resent.
        case awaitAnswer
        /// Nothing in flight.
        case nothing
    }
    static func sendTimeExpiry(_ state: StudioLANPrintJob.State?) -> SendTimeExpiry {
        switch state {
        case .uploading?: return .stopUpload
        case .sending?: return .awaitAnswer
        default: return .nothing
        }
    }

    private func holdSendTime(_ id: UUID) {
        sendActivity.began(id)
        guard sendBackgroundTasks[id] == nil else { return }
        let task = backgroundActivity.begin("Sending print") { [weak self] in self?.sendTimeExpired(id) }
        if task != .invalid { sendBackgroundTasks[id] = task }
    }
    /// iPadOS needs its time back now: the task ends at once (or Studio is
    /// closed). An upload stops and says why; a print command already out
    /// stays as it is and the connection is kept, so its answer (or the lack
    /// of one) decides the job when Studio is back.
    private func sendTimeExpired(_ id: UUID) {
        if Self.sendTimeExpiry(jobs.first { $0.id == id }?.state) == .stopUpload {
            expiredUploads.insert(id)
            uploadTasks[id]?.cancel()
        }
        if let task = sendBackgroundTasks.removeValue(forKey: id) { backgroundActivity.end(task) }
    }
    private func releaseSendTime(_ id: UUID) {
        if let task = sendBackgroundTasks.removeValue(forKey: id) { backgroundActivity.end(task) }
        expiredUploads.remove(id)
        sendActivity.ended(id)
    }

    private func persist() throws {
        guard recordIssue == nil else { throw StudioLANPrintError.historyUnavailable }
        guard let recordURL else { throw StudioLANPrintError.recordUnavailable }
        try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let kept = Array(jobs.suffix(20))
        try JSONEncoder().encode(kept).write(to: recordURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// UX #20: a print being sent survives Studio leaving the screen. Leaving
/// the screen normally closes the printer connection (StudioApp); while an
/// upload or print command is in flight that close waits until the send is
/// through, and the printer keeps background time from iPadOS for it
/// (StudioLANPrinter). Coming back cancels the waiting close.
@MainActor final class StudioPrintSendActivity {
    static let shared = StudioPrintSendActivity()
    enum CloseDecision: Equatable { case closeNow, closeAfterSend }
    /// Close the connection now, or once the sends in flight are through.
    nonisolated static func closeDecision(sendsInFlight: Int) -> CloseDecision {
        sendsInFlight > 0 ? .closeAfterSend : .closeNow
    }

    private(set) var sending: Set<UUID> = []
    private var pendingClose: (@MainActor () -> Void)?
    var isSending: Bool { !sending.isEmpty }
    var hasPendingClose: Bool { pendingClose != nil }

    init() {}

    func began(_ id: UUID) { sending.insert(id) }
    func ended(_ id: UUID) {
        sending.remove(id)
        guard sending.isEmpty, let close = pendingClose else { return }
        pendingClose = nil
        close()
    }
    /// Studio left the screen: closes now, or after the last send.
    func closeWhenIdle(_ close: @escaping @MainActor () -> Void) {
        switch Self.closeDecision(sendsInFlight: sending.count) {
        case .closeNow: pendingClose = nil; close()
        case .closeAfterSend: pendingClose = close
        }
    }
    /// Back on screen: the connection stays; nothing waits to close it.
    func returnedToScreen() { pendingClose = nil }
}

// MARK: - Printing through the Mac (Mac route)

extension StudioLANPrinter {
    /// Relaunch rules for a Mac-route job: an upload to the Mac alone sent
    /// nothing; a POST may have reached the Mac, so that one is unknown and is
    /// settled only by reading the Mac's record. Jobs the Mac already holds
    /// keep their state and are read again (resumeMacFollowing).
    private static func recoverMacJobAfterRelaunch(_ job: inout StudioLANPrintJob) {
        switch job.state {
        case .uploadingToMac:
            job.state = .failed
            job.reason = "Polyform Slicer closed during the upload to your computer. Nothing was sent to the printer."
        case .submitting:
            job.state = .uncertain
            job.reason = "Polyform Slicer closed while handing the print to your computer"
        default: break
        }
    }

    /// Uploads the package to the paired Mac and hands it one print request.
    /// Preflight problems throw before anything is recorded; after that the
    /// outcome is in the job record. The record is written before the PUT and
    /// again before the POST; the POST is sent once and never retried. The
    /// job is bound to the controller it was handed to, and is only ever
    /// read, voided or acknowledged on that controller.
    func startViaMac(_ request: Request, link: any StudioRemotePrintLink, usageDevice: StudioDeviceStore? = nil,
                     h2cProductBinding: () -> StudioH2CObservationBinding? = { nil },
                     reviewProblem: () -> String? = { nil }, created: (UUID) -> Void = { _ in }) async throws {
        // The Mac's printer link carries no calibration-task fields: a
        // calibration print goes only on this iPad's own home-network session.
        guard !request.isCalibrationTask else {
            throw StudioLANPrintError.otherLedger("Calibration prints start on the local network only.")
        }
        guard recordIssue == nil else { throw StudioLANPrintError.historyUnavailable }
        guard !isSending, watchingJob == nil, fileTransfers.blockingRecord == nil else { throw StudioLANPrintError.busy }
        guard blockingJob == nil else { throw StudioLANPrintError.blocked }
        if let problem = reviewProblem() { throw StudioLANPrintError.otherLedger(problem) }
        guard (1...36).contains(request.plateIndex) else { throw StudioLANPrintError.packageUnavailable }
        let readiness = link.remotePrintReadinessForPrinter(request.printerSerialSHA256)
        guard case .ready(let controllerID, let initialSession) = readiness else {
            throw StudioLANPrintError.macUnavailable(readiness.reason ?? "")
        }
        func currentModelProof() -> StudioRemotePrintModelProof? {
            if let rack = request.rackPrintReview { return link.remoteRackPrintModelProof(for: rack.printer) }
            return link.remoteProjectPrintModelProof
        }
        let printerScope = link.printerScopeDigest
        guard let modelProof = currentModelProof(),
              printerScope == nil || printerScope == modelProof.printerSerialSHA256,
              modelProof.printerSerialSHA256 == request.printerSerialSHA256 else {
            throw StudioLANPrintError.otherLedger("Waiting for a verified supported printer model.")
        }
        if let rack = request.rackPrintReview {
            guard rack.printer.model == request.printerModel, rack.binding.deviceKey == modelProof.printerSerialSHA256,
                  rack.archiveSHA256 == request.package.archiveSHA256, rack.matches(Self.projectFile(request, file: "")) else {
                throw StudioLANPrintError.otherLedger("Refresh the printer and review the hotends and filament assignments.")
            }
        } else {
            try Self.requireProjectPrinter(request, reported: modelProof.exactModel)
        }
        // A previous unresolved submission takes priority over a host feature
        // update. Resolve that job on its bound controller before changing it.
        guard link.remotePrintStatus?.lan_print?.blocks != true else { throw StudioLANPrintError.blocked }
        var feedReview: StudioFeedReview?
        var productBinding: StudioH2CObservationBinding?
        let toolCapability = link.remotePrintStatus?.lan_print?.h2c_tool_review
        if request.rackPrintReview == nil {
            guard link.remotePrintStatus?.lan_print?.feed_review == 1 else {
                throw StudioLANPrintError.otherLedger("Update Companion to verify the filament and nozzle before printing.")
            }
            guard let schema = modelProof.feedReviewVersion(link.remotePrintStatus?.lan_print),
                  let evidence = request.feedEvidence, let tools = evidence.handoffTools(proof: modelProof, lan: link.remotePrintStatus?.lan_print) else {
                throw StudioLANPrintError.otherLedger("Refresh the printer and review the filament and nozzle before printing.")
            }
            if schema == 2 {
                guard let binding = h2cProductBinding(), binding.deviceKey == modelProof.printerSerialSHA256 else {
                    throw StudioLANPrintError.otherLedger("Refresh the H2C to verify its hotends and AMS before printing.")
                }
                productBinding = binding
            }
            let review = StudioFeedReview(schema_version: schema, printer_serial_sha256: modelProof.printerSerialSHA256,
                printer_type: modelProof.printerModel, subscription_id: modelProof.printerSubscription.uuidString.lowercased(),
                artifact_sha256: request.package.archiveSHA256, plate_index: request.plateIndex,
                feeds: evidence.feeds, tools: tools, nozzle_mapping: request.nozzleMapping ?? [],
                product_name: schema == 2 ? modelProof.printerProduct : nil)
            guard review.matches(sha: request.package.archiveSHA256, plate: request.plateIndex, useAMS: request.useAMS,
                                 trays: request.amsMapping, slots: request.amsMapping2, mapping: request.nozzleMapping) else {
                throw StudioLANPrintError.otherLedger("The reviewed feeders no longer match this plate.")
            }
            feedReview = review
        }
        func proofStillMatches() -> Bool {
            guard link.printerScopeDigest == printerScope, currentModelProof() == modelProof,
                  link.remotePrintStatus?.lan_print?.h2c_tool_review == toolCapability else { return false }
            if let feedReview, modelProof.feedReviewVersion(link.remotePrintStatus?.lan_print) != feedReview.schema_version { return false }
            return productBinding == nil || h2cProductBinding() == productBinding
        }
        guard controllerID == modelProof.controllerID, initialSession == modelProof.controllerSession else {
            throw StudioLANPrintError.macUnavailable(readiness.reason ?? "")
        }
        let file = request.package.url
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
              size.intValue > 0 else { throw StudioLANPrintError.packageUnavailable }
        guard size.intValue <= (link.remotePrintStatus?.lan_print?.maximumPackageBytes ?? StudioRemotePrintPolicy.packageByteLimit) else { throw StudioLANPrintError.packageTooLarge }

        isSending = true
        defer { isSending = false }
        let id = UUID(), artifactID = UUID()
        jobs.append(StudioLANPrintJob(id: id, createdAt: Date(), state: .uploadingToMac, taskName: request.taskName,
                                      totalBytes: size.intValue, route: .viaMac, artifactID: artifactID,
                                      macControllerID: controllerID, macPrinterScope: printerScope, macReportsRunningOnly: link.remotePrintStatus?.lan_print?.feed_review == 1,
                                      pendingUsageRoute: usage.enabled ? .unknown : nil))
        do { try persist() } catch { jobs.removeLast(); throw StudioLANPrintError.recordUnavailable }
        pausedUsage.cancel()
        companionUsageBinding = nil
        milestone(id, .printAttempt)
        created(id)

        if usage.enabled, let usageDevice, let serial = request.printerSerialSHA256 {
            pausedUsage.prepare(usageDevice, usage: usage)
            companionUsageDevice = usageDevice
            companionUsageBinding = (id, serial, usageDevice.activitySessionID)
        }
        // 1. The package to the Mac on the existing artifact route. Nothing
        // reaches the printer in this step.
        guard let uploadAPI = link.remotePrintAPI else {
            update(id) { $0.state = .failed; $0.reason = "The connection to your computer dropped before the upload. Nothing was sent to the printer." }
            return
        }
        let artifact: StudioControllerArtifact
        do {
            let package = request.package
            let exports = FileManager.default.temporaryDirectory.appendingPathComponent("StudioRemotePrintUploads", isDirectory: true)
            let copy = try await Task.detached(priority: .userInitiated) {
                try package.prepareExport(in: exports, filename: "print.gcode.3mf")
            }.value
            defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
            guard proofStillMatches(), reviewProblem() == nil else {
                throw StudioLANPrintError.otherLedger("The printer connection changed. Review the print again.")
            }
            artifact = try await uploadAPI.uploadForStorage(file: copy, id: artifactID, sha256: package.archiveSHA256,
                                                  byteCount: Int64(size.intValue)) { [weak self] bytes in
                Task { @MainActor [weak self] in self?.uploadProgressed(id, confirmedBytes: Int(bytes)) }
            }
        } catch {
            update(id, usageReason: .printTransferFailed) { $0.state = .failed; $0.reason = StudioRemotePrintText.uploadFailure(error) }
            return
        }
        milestone(id, .printUploaded)
        update(id) { $0.uploadedBytes = $0.totalBytes }

        // The owner may have chosen physical hotends. Do not submit that
        // choice if the inventory or reviewed setup changed during upload.
        if let problem = reviewProblem() {
            update(id, usageReason: .printPreflightFailed) { $0.state = .failed; $0.reason = problem + " Nothing was sent to the printer." }
            return
        }

        // 2. Hand over only to the same controller, still ready, still driving
        // the printer the filaments were matched against, with nothing else
        // in flight there.
        let current = link.remotePrintReadinessForPrinter(request.printerSerialSHA256)
        guard case .ready(let currentController, let sessionID) = current,
              currentController == controllerID, sessionID == modelProof.controllerSession,
              proofStillMatches(), let api = link.remotePrintAPI else {
            update(id) {
                $0.state = .failed
                $0.reason = "Your computer stopped being ready after the upload, so the print wasn't handed over. Nothing was sent to the printer." +
                    (current.reason.map { " " + $0 } ?? "")
            }
            return
        }
        guard link.remotePrintStatus?.lan_print?.blocks != true else {
            update(id) { $0.state = .failed; $0.reason = "Your computer started handling another print during the upload, so this one wasn't handed over. Nothing was sent to the printer." }
            return
        }
        let submission = StudioLanPrintSubmission(jobID: id, controllerID: controllerID, sessionID: sessionID,
            artifactID: artifact.artifact_id, artifactSHA256: artifact.sha256, artifactByteCount: artifact.byte_count,
            plateIndex: request.plateIndex, taskName: request.taskName, bedLeveling: request.bedLeveling,
            flowCalibration: request.flowCalibration, nozzleOffsetCalibration: request.nozzleOffsetCalibration,
            timelapse: request.timelapse, useAMS: request.useAMS, amsMapping: request.amsMapping,
            amsMapping2: request.amsMapping2, nozzleMapping: request.nozzleMapping, rackReview: request.rackPrintReview,
            feedReview: feedReview)
        guard (try? submission.body()) != nil else {
            update(id) { $0.state = .failed; $0.reason = "The print request couldn't be built, so nothing was sent." }
            return
        }

        // 3. Recorded as in flight first, then one POST. From here a missing
        // answer is unknown: it is settled by reading the Mac's record (GET)
        // or a void the owner confirms, never by sending the POST again.
        let commandRoute = api.printSubmissionRoute
        guard update(id, persistOrFail: true, {
            $0.state = .submitting
            if $0.pendingUsageRoute != nil { $0.pendingUsageRoute = commandRoute }
        }) else {
            update(id) { $0.state = .failed; $0.reason = StudioLANPrintError.recordUnavailable.errorDescription }
            return
        }
        do {
            let receipt = try await api.submitLanPrint(submission)
            guard receipt.job.job_id == id else { throw StudioControllerError.invalidResponse }
            // A pre-existing row is not evidence of a new start.
            adopt(id, receipt.job, duplicate: !receipt.created)
        } catch StudioLanPrintFailure.notSent {
            update(id) { $0.state = .failed; $0.reason = "The print request couldn't be built, so nothing was sent." }
        } catch StudioLanPrintFailure.refused(_, let code) where code != "job_id_conflict" {
            update(id, usageReason: .printCommandFailed) { $0.state = .failed; $0.reason = StudioRemotePrintText.refusal(code) }
        } catch {
            let hint: String? = (error as? StudioLanPrintFailure)?.code == "job_id_conflict"
                ? "your computer already has a print with this ID" : nil
            update(id) {
                $0.state = .uncertain; $0.reason = hint
                if hint != nil { $0.pendingUsageRoute = nil }
            }
        }
        if jobs.first(where: { $0.id == id })?.wantsMacLookup == true { followMac(id, link: link) }
    }

    /// Reads the Mac's record again for a job that needs it (after a relaunch
    /// or with the sheet reopened). Read-only.
    func resumeMacFollowing(link: any StudioRemotePrintLink) {
        guard macFollowTask == nil,
              let job = jobs.last(where: { $0.wantsMacLookup && !missingOnMac.contains($0.id) }) else { return }
        followMac(job.id, link: link)
    }

    /// Why a Mac-route job that still blocks can only be settled on this
    /// iPad (after the owner checked the printer), or nil while the Mac that
    /// took it can still be asked. Never based on another controller's
    /// answer about the job: only on the same Mac saying it has no record,
    /// on a record that never named its Mac, or on a different controller
    /// being the one paired now.
    func macSettlesHereReason(_ job: StudioLANPrintJob, link: (any StudioRemotePrintLink)?) -> String? {
        guard job.route == .viaMac, job.blocks, job.state != .uploadingToMac, job.state != .submitting else { return nil }
        if job.macRecordMissing { return "Your computer no longer has a record of this print." }
        guard let bound = job.macControllerID else {
            return "Polyform Slicer didn't record which Mac took this print, so it won't ask another one about it."
        }
        if let link, link.remotePrintStatusIsFresh, let paired = link.remotePrintStatus?.controller_id, paired != bound {
            return "This print went through a different Mac than the one paired now, so Polyform Slicer can't ask about it. Check the printer."
        }
        return nil
    }

    /// One read of the Mac's record, on the owner's request. Never resends.
    /// Returns a message for the owner when the Mac couldn't be read.
    func checkWithMac(_ id: UUID, link: any StudioRemotePrintLink) async -> String? {
        guard let job = jobs.first(where: { $0.id == id }), job.route == .viaMac, !job.settledOnIPad,
              !macBusy.contains(id) else { return nil }
        guard let api = macAPI(for: job, link: link) else { return macUnreachable(job, link: link, "Nothing was sent again.") }
        macBusy.insert(id)
        defer { macBusy.remove(id) }
        let message = await lookUp(id, api: api)
        if let current = jobs.first(where: { $0.id == id }), current.wantsMacLookup, !missingOnMac.contains(id) {
            followMac(id, link: link)
        }
        return message
    }

    /// The owner checked the printer and the Mac has no record of a job
    /// whose POST answer was lost: ask the Mac to void that ID. Only an
    /// explicit "voided" from the Mac that took it marks it not sent; a job
    /// means the POST arrived.
    func markNotSentViaMac(_ id: UUID, link: any StudioRemotePrintLink) async -> String? {
        guard let job = jobs.first(where: { $0.id == id }), job.route == .viaMac, job.macState == nil,
              job.state == .uncertain, missingOnMac.contains(id), !macBusy.contains(id) else { return nil }
        guard let api = macAPI(for: job, link: link) else {
            return macUnreachable(job, link: link, "The print stays marked for checking.")
        }
        macBusy.insert(id)
        defer { macBusy.remove(id) }
        do {
            switch try await api.voidLanPrint(id: id) {
            case .voided:
                missingOnMac.remove(id)
                update(id) { $0.state = .failed; $0.reason = "Your computer confirmed it never took this print, and it will refuse it if it arrives late." }
                return nil
            case .job(let remote):
                adopt(id, remote)
                if jobs.first(where: { $0.id == id })?.wantsMacLookup == true { followMac(id, link: link) }
                return "Your computer did receive this print after all, so it wasn't marked as not sent."
            }
        } catch {
            return "Your computer didn't confirm it, so the print stays marked for checking." +
                ((error as? LocalizedError)?.errorDescription.map { " " + $0 } ?? "")
        }
    }

    /// The owner checked the printer after the Mac reported an unknown,
    /// paused/failed or unseen start. Only the Mac that took it can clear it,
    /// unless that Mac no longer has its record (then it is settled here).
    func acknowledgeViaMac(_ id: UUID, link: any StudioRemotePrintLink) async -> String? {
        guard let job = jobs.first(where: { $0.id == id }), job.needsMacAcknowledgement, !macBusy.contains(id) else { return nil }
        guard let api = macAPI(for: job, link: link) else {
            return macUnreachable(job, link: link, "The print stays marked for checking.")
        }
        macBusy.insert(id)
        defer { macBusy.remove(id) }
        do {
            let remote = try await api.acknowledgeLanPrint(id: id)
            adopt(id, remote)
            return remote.acknowledged ? nil : "Your computer hasn't recorded the check yet. Try again."
        } catch StudioLanPrintFailure.refused(404, _) {
            // Not trusted alone: read the same Mac's record (read-only). Its
            // own "no record" lets the owner settle the job on this iPad.
            if let message = await lookUp(id, api: api) { return message }
            if jobs.first(where: { $0.id == id })?.macRecordMissing == true {
                return "Your computer no longer has a record of this print. Check the printer's screen, then dismiss it here."
            }
            return "Your computer didn't record the check. Try again."
        } catch let failure as StudioLanPrintFailure {
            return failure.errorDescription
        } catch {
            return "Couldn't reach your computer. The print stays marked for checking."
        }
    }

    // MARK: Following the Mac's record (read-only)

    /// The client for a Mac-route job, only while a current status shows the
    /// controller that took it. Another controller's answer (a 404, a void,
    /// an acknowledgement) says nothing about this job, so it is never asked.
    private func macAPI(for job: StudioLANPrintJob, link: any StudioRemotePrintLink) -> (any StudioControllerAPI)? {
        guard let bound = job.macControllerID else { return nil }
        return link.recoveryAPI(controllerID: bound, printerScope: job.macPrinterScope)
    }

    private func macUnreachable(_ job: StudioLANPrintJob, link: any StudioRemotePrintLink, _ tail: String) -> String {
        if let reason = macSettlesHereReason(job, link: link) {
            return reason + " Check the printer's screen, then dismiss it here."
        }
        return "Couldn't reach the computer that took this print. " + tail
    }

    private func followMac(_ id: UUID, link: any StudioRemotePrintLink) {
        macFollowTask?.cancel()
        let token = UUID()
        macFollowToken = token
        macFollowingJob = id
        macFollowTask = Task { [weak self] in
            await self?.pollMac(id, link: link)
            guard let self, self.macFollowToken == token else { return }
            self.macFollowToken = nil
            self.macFollowTask = nil
            self.macFollowingJob = nil
        }
    }

    /// Reads the Mac's record every 2 s while it uploads or sends, every 5 s
    /// while the printer gets ready, until the job settles. Reading goes on
    /// for a while past the Mac's own longest job life (macFollowWindow),
    /// counted again from each answer, so a few failed reads near the end
    /// don't leave the job unread. Past that the owner can check again.
    private func pollMac(_ id: UUID, link: any StudioRemotePrintLink) async {
        var deadline = Date().addingTimeInterval(StudioRemotePrintPolicy.macFollowWindow)
        defer {
            // Ending a poll to switch sheets or reconnect is not a timeout.
            if !Task.isCancelled, Date() >= deadline, let index = jobs.firstIndex(where: { $0.id == id }),
               jobs[index].wantsMacLookup, jobs[index].pendingUsageRoute != nil {
                recordOutcome(index, lookupExpired: true)
                try? persist()
            }
        }
        for _ in 0..<4_000 {
            guard !Task.isCancelled, Date() < deadline, let job = jobs.first(where: { $0.id == id }),
                  job.wantsMacLookup, !missingOnMac.contains(id) else { return }
            await macPollDelay(job.state == .sent ? 5 : 2)
            guard !Task.isCancelled, let current = jobs.first(where: { $0.id == id }),
                  let api = macAPI(for: current, link: link) else { continue }
            if await lookUp(id, api: api) == nil {
                deadline = Date().addingTimeInterval(StudioRemotePrintPolicy.macFollowWindow)
            }
        }
    }

    /// One GET of the Mac's record. Callers pass only the client of the
    /// controller the job is bound to (macAPI).
    @discardableResult
    private func lookUp(_ id: UUID, api: any StudioControllerAPI) async -> String? {
        do {
            let remote = try await api.lanPrint(id: id)
            guard remote.job_id == id else { throw StudioControllerError.invalidResponse }
            adopt(id, remote)
            return nil
        } catch StudioControllerError.notFound {
            macHasNoRecord(id)
            return nil
        } catch {
            return "Couldn't reach your computer to check this print. Nothing was sent again."
        }
    }

    /// The Mac that took this job answered that it has no row for it.
    private func macHasNoRecord(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), job.route == .viaMac, job.macControllerID != nil else { return }
        if job.macState == nil {
            // Its POST answer was lost and the Mac has nothing: the owner may
            // check the printer and void the ID (markNotSentViaMac).
            if job.state == .uncertain { missingOnMac.insert(id) }
        } else if !job.macRecordMissing, job.blocks {
            // The Mac held this job and lost it (in flight, or reported as
            // unknown, paused/failed or unseen and not yet checked): only the
            // owner can settle it now, on this iPad, after checking the
            // printer. Nothing is claimed and the Mac's last word is kept.
            update(id) { held in
                if [.uploading, .sending, .sent].contains(held.state) { held.state = .uncertain }
                held.macRecordMissing = true
                held.reason = "Your computer no longer has a record of this print" + (held.reason.map { ". " + $0 } ?? "")
            }
        }
    }

    // Keep the helper's free-form diagnostics local. Ambiguous failures
    // stay uncategorized rather than guessing from a localized description.
    static func companionReason(_ remote: StudioLanPrintJob) -> StudioUsageSharing.PrintMetric? {
        guard let code = remote.error else { return nil }
        switch remote.state {
        case "failed":
            if code.hasPrefix("upload_") { return .printTransferFailed }
            switch code {
            case "artifact_missing", "artifact_invalid", "artifact_unreadable", "artifact_changed":
                return .printTransferFailed
            case "printer_refused", "send_failed", "not_sent": return .printCommandFailed
            case "printer_busy", "printer_status_stale", "rack_review_changed", "rack_review_unavailable",
                 "rack_review_required", "mapped_slot_empty", "no_mapped_filament", "printer_identity_unavailable",
                 "feed_review_changed", "feed_review_required", "invalid_mapping", "mapped_ams_missing",
                 "session_changed", "task_id_in_use": return .printPreflightFailed
            default: return nil
            }
        case "unconfirmed", "uncertain", "attention":
            switch code {
            case "result_timeout", "watch_timeout": return .printTimeout
            case "printer_unreachable", "connection_closed", "connection_lost", "keepalive_timeout",
                 "controller_restarted", "helper_stopped": return .printConnectionLost
            default: return nil
            }
        default: return nil
        }
    }

    /// Takes the Mac's record of the job as this job's state. An older answer
    /// never moves a job backwards, and a job the owner settled here stays so.
    private func adopt(_ id: UUID, _ remote: StudioLanPrintJob, duplicate: Bool = false) {
        guard remote.job_id == id, let job = jobs.first(where: { $0.id == id }), job.route == .viaMac,
              !job.settledOnIPad else { return }
        let next = StudioLANPrintJob.mirroredState(remote.state)
        if job.macState != nil, !job.macRecordMissing,
           StudioLANPrintJob.macProgress(next) < StudioLANPrintJob.macProgress(job.state) { return }
        missingOnMac.remove(id)
        // Only an authoritative receipt for this exact job can repair a
        // timeout after reconnect. A legacy "printing" can mean FINISH.
        let running = next == .printing && job.macReportsRunningOnly
        if !duplicate, usage.enabled {
            // Companion enters its watch phase only after command acceptance.
            if [.sent, .printing, .attention, .completed, .unconfirmed].contains(next),
               ![.sent, .printing, .attention, .completed, .unconfirmed].contains(job.state) {
                milestone(id, .printAccepted)
            }
            if running, job.pendingUsageRoute == nil, job.state != .printing {
                usage.recoverPrintStart(jobKey: id.uuidString, startedAt: job.createdAt)
            }
        }
        update(id, usageReason: Self.companionReason(remote)) {
            $0.state = next
            if duplicate { $0.pendingUsageRoute = nil }
            $0.macState = remote.state
            $0.macStage = remote.stage
            $0.acknowledged = remote.acknowledged
            $0.macRecordMissing = false
            if let file = remote.printer_file { $0.remoteFile = file }
            $0.macUploadedBytes = remote.upload_bytes
            $0.macTotalBytes = remote.total_bytes
            $0.reason = StudioRemotePrintText.jobReason(remote.error)
        }
        if next == .attention, !duplicate, job.pendingUsageRoute != nil, job.macReportsRunningOnly,
           let binding = companionUsageBinding, binding.id == id, let device = companionUsageDevice,
           let file = remote.printer_file ?? job.remoteFile, file.hasPrefix("native-"),
           file.hasSuffix(".gcode.3mf"), UUID(uuidString: String(file.dropFirst(7).dropLast(10))) != nil {
            pausedUsage.observe(device, usage: usage, id: id, created: job.createdAt,
                                serialHash: binding.serial, session: binding.session, file: file)
        }
    }
}
