import SwiftUI

/// Display-only activity. Neither command feedback nor this view grants control authority.
enum StudioPrinterActivity {
    enum Tone: Equatable { case neutral, active, warning, error }
    struct FanBadge: Equatable, Identifiable {
        let id: Int
        let text: String
    }
    struct State: Equatable {
        let title: String
        let detail: String?
        let symbol: String
        let tone: Tone
        let busy: Bool
        let fanBadges: [FanBadge]
        /// True when this is only the printer's reported job state (idle,
        /// printing, paused, last print failed): a screen that already shows
        /// that state can leave the line out.
        var restatesJobState = false
        var accessibilitySummary: String {
            ([title] + [detail].compactMap { $0 } + fanBadges.map(\.text)).joined(separator: ". ")
        }
    }
    struct RemoteMotion {
        let kind: StudioControllerCommand
        let parameters: [String: StudioControllerValue]
        let state: StudioControllerJob.State?
        let message: String?
        let isSubmitting: Bool
        init(kind: StudioControllerCommand, parameters: [String: StudioControllerValue],
             state: StudioControllerJob.State?, message: String? = nil, isSubmitting: Bool = false) {
            self.kind = kind; self.parameters = parameters; self.state = state; self.message = message
            self.isSubmitting = isSubmitting
        }
    }

    /// A stage belongs to the current run, not a previous job's merged report.
    struct StagePatch {
        let full: Bool
        let stageReported: Bool
        let stage: Int?
    }
    struct StageTracker {
        private var job: [String?] = []
        private var wasActive = false
        private(set) var stage: Int?
        mutating func observe(_ patch: StagePatch, snapshot: StudioPrinterSnapshot) {
            let active = ["PREPARE", "RUNNING", "PAUSE"].contains(snapshot.state ?? "")
            let currentJob = [snapshot.gcodeFile, snapshot.jobName] +
                ["task_id", "subtask_id", "project_id"].map { snapshot.reportTree[$0]?.scalarText }
            if !active || !wasActive || currentJob != job || patch.full { stage = nil }
            if active, patch.stageReported { stage = patch.stage }
            wasActive = active; job = currentJob
        }
    }

    private static func reportedActivity(_ snapshot: StudioPrinterSnapshot) -> String? {
        guard ["PREPARE", "RUNNING", "PAUSE"].contains(snapshot.state ?? ""), let stage = snapshot.stage,
              let text = StudioPrinterStage.name(stage),
              text.caseInsensitiveCompare(StudioDevicePresentation.jobState(snapshot.state)) != .orderedSame else { return nil }
        if stage == 0, snapshot.state != "RUNNING" { return nil }
        if snapshot.state == "PAUSE", !text.lowercased().hasPrefix("pause") { return nil }
        return text
    }

    /// Routine answered feedback is short-lived; failures and notices are not.
    static let answeredDisplayDuration: TimeInterval = 5

    static func make(snapshot: StudioPrinterSnapshot?, isFresh: Bool, outcome: StudioPrintControlOutcome?,
                     remoteHeading: String? = nil, remoteMotion: RemoteMotion? = nil, now: Date) -> State {
        let current = isFresh ? snapshot : nil
        let report = current.map(StudioPrintControlReport.init)
        // The legacy decoder defaults missing fan values to zero. Only positive
        // speeds are shown, never an inferred "off" from an absent field.
        let fans = report?.fans.filter { $0.step > 0 }.map {
            FanBadge(id: $0.id, text: "\($0.name) fan \($0.step * 10)% reported")
        } ?? []
        func state(_ title: String, _ detail: String? = nil, _ symbol: String = "circle", _ tone: Tone = .neutral,
                   _ busy: Bool = false) -> State {
            State(title: title, detail: detail, symbol: symbol, tone: tone, busy: busy, fanBadges: fans)
        }
        if let outcome {
            switch outcome.phase {
            case .failed(let message): return state("Request needs attention", message, "exclamationmark.triangle.fill", .error)
            case .sending: return state(sendingTitle(outcome.action, report: report), nil, "arrow.up.circle.fill", .active, true)
            case .answered(let notice, let at):
                if let notice, !notice.isEmpty { return state("Printer answered", notice, "exclamationmark.circle.fill", .warning) }
                if let report, case .notReported(let text)? = outcome.reportStatus(report, now: now) {
                    return state("Change not reported", text, "exclamationmark.triangle.fill", .warning)
                }
                if let current, let activity = reportedActivity(current) {
                    let paused = StudioDevicePresentation.activityIsPause(current)
                    return state(activity, nil, paused ? "pause.circle.fill" : "printer.fill", paused ? .warning : .active)
                }
                if case .home = outcome.action {
                    switch report.flatMap({ outcome.reportStatus($0, now: now) }) {
                    case .unobservable, .waiting, .none:
                        if outcome.reportedAt != nil && !outcome.hasAmbiguousReport { break }
                        return state("Home request answered", "Completion not verified", "info.circle", .neutral)
                    default: break
                    }
                }
                if now.timeIntervalSince(at) < answeredDisplayDuration {
                    if case .home = outcome.action, let report,
                       case .reported(let text)? = outcome.reportStatus(report, now: now) {
                        return state(text, nil, "checkmark.circle.fill", .active)
                    }
                    return state(answeredTitle(outcome.action), nil, "checkmark.circle.fill", .active)
                }
            }
        }
        if let remoteMotion, [.home, .jog].contains(remoteMotion.kind) {
            switch remoteMotion.state {
            case .failed: return state("Request failed", remoteMotion.message, "exclamationmark.triangle.fill", .error)
            case .uncertain: return state("Movement outcome unknown", remoteMotion.message ?? "Check the printer before trying again.", "exclamationmark.triangle.fill", .warning)
            case .delivered:
                if let current, let activity = reportedActivity(current) {
                    let paused = StudioDevicePresentation.activityIsPause(current)
                    return state(activity, nil, paused ? "pause.circle.fill" : "printer.fill", paused ? .warning : .active)
                }
                return state(remoteMotion.kind == .home ? "Home request delivered" : "Move request delivered", "Physical movement has not been verified.", "checkmark.circle.fill", .active)
            case .none:
                guard remoteMotion.isSubmitting else {
                    return state("Movement outcome unknown", "Check the printer before trying again.", "exclamationmark.triangle.fill", .warning)
                }
                return state(remoteSendingTitle(remoteMotion, report: report), remoteMotion.message, "arrow.up.circle.fill", .active, true)
            case .accepted, .awaitingExecution, .running:
                return state(remoteMotion.kind == .home ? "Home request in progress" : "Move request in progress", remoteMotion.message, "arrow.up.circle.fill", .active, true)
            case .succeeded:
                return state("Movement request answered", "Physical movement has not been verified.", "checkmark.circle.fill", .active)
            }
        }
        if let current, let activity = reportedActivity(current) {
            let paused = StudioDevicePresentation.activityIsPause(current)
            return state(activity, nil, paused ? "pause.circle.fill" : "printer.fill", paused ? .warning : .active)
        }
        if let current {
            var plain: State
            if current.state == "FAILED" {
                // Bambu keeps FAILED until the next job, so this can be days old:
                // the printer is idle. A current print error has its own banner.
                plain = state("Idle · last print failed", nil, "printer.fill")
            } else if current.state == "PAUSE" {
                plain = state("Paused", nil, "pause.circle.fill", .warning)
            } else {
                plain = state(StudioDevicePresentation.jobState(current.state), nil, "printer.fill")
            }
            plain.restatesJobState = true
            return plain
        }
        if let remoteHeading, !remoteHeading.isEmpty { return state(remoteHeading, nil, "printer.fill") }
        // Not connected: the last known state in its plain words. The header's dot says it is not
        // live; this line adds no commentary (owner, 12 Nov 2026).
        if let snapshot {
            var plain = state(snapshot.state == "FAILED" ? "Idle · last print failed" : snapshot.state == "PAUSE" ? "Paused"
                              : StudioDevicePresentation.jobState(snapshot.state), nil, "printer")
            plain.restatesJobState = true
            return plain
        }
        return state("No status yet", nil, "printer")
    }

    private static func sendingTitle(_ action: StudioPrintControlAction, report: StudioPrintControlReport?) -> String {
        switch action {
        case .home: return "Sending home request"
        case .jog(.z, _) where report?.limits.isCoreXY == true: return "Sending bed move request"
        case .jog: return "Sending move request"
        case .fan: return "Sending fan request"
        case .nozzleTemperature, .bedTemperature, .chamberTemperature: return "Sending temperature request"
        default: return "Sending printer request"
        }
    }
    private static func answeredTitle(_ action: StudioPrintControlAction) -> String {
        switch action {
        case .home: return "Home request answered"
        case .jog: return "Move request delivered"
        case .fan: return "Fan request answered"
        case .nozzleTemperature, .bedTemperature, .chamberTemperature: return "Temperature request answered"
        default: return "Printer request answered"
        }
    }
    private static func remoteSendingTitle(_ motion: RemoteMotion, report: StudioPrintControlReport?) -> String {
        if motion.kind == .home { return "Sending home request" }
        if case .string(let axis)? = motion.parameters["axis"], axis.lowercased() == "z", report?.limits.isCoreXY == true {
            return "Sending bed move request"
        }
        return "Sending move request"
    }
}

