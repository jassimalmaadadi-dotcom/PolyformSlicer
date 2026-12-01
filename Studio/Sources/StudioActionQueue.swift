import Foundation
import os

/// What a project action does, which decides how it meets other actions.
enum StudioActionKind: Equatable, Sendable {
    /// Opens or replaces the whole project (open, start-up restore).
    case document
    /// Changes the project: one undo step (or undo/redo itself).
    case edit
    /// Imports into the current project: an edit with visible progress.
    case importEdit
    /// Slicing and anything that slices for a package. An edit stops it:
    /// the result would describe the old project (desktop marks it stale).
    case slice
    /// Writes a file from the project without changing it (save a copy).
    case output
    /// Quick read-only core work with no progress (catalog, preset checks,
    /// the printer's session-only material context).
    case read
    /// Optional read-only background work (grouping estimates). Any user
    /// action stops it; its caller simply tries again later.
    case estimate

    /// User actions clear/report their status, including quiet edits.
    var showsProgress: Bool { self == .document || self == .edit || self == .importEdit || self == .slice || self == .output }
    /// Routine edits stay quiet even if the serial action takes a while.
    var showsProgressOverlay: Bool { self == .document || self == .importEdit || self == .slice || self == .output }
    var stopsSlices: Bool { self == .document || self == .edit || self == .importEdit }
    var stopsEstimates: Bool { self != .read && self != .estimate }
}

/// A queued action a later one replaced before it began (a slice an edit
/// made stale, an estimate a user action interrupted).
struct StudioActionStopped: Error, Equatable {}

/// A queued action that can no longer run as asked, with the plain reason.
struct StudioActionConflict: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// The project's serial action queue. Every project action runs here, one at
/// a time and in the order it was asked for; nothing is dropped because
/// something else is running. Conflicts are decided when an action is queued:
/// an edit stops a running or queued slice, and any user action stops
/// background estimates. An action queued before another project was opened
/// is refused with a reason when its turn comes.
///
/// Progress is reported only for work still running after `progressDelay`,
/// so quick actions never flash a spinner or change the status line.
@MainActor final class StudioActionLane {
    struct Ticket: Equatable {
        let id = UUID()
        let kind: StudioActionKind
        let label: String
        /// The project generation this action was asked for (see `projectReplaced`).
        let generation: Int
        fileprivate(set) var stopped = false
    }

    /// The action that owns the lane in the current task, so an action may
    /// call another model method that also uses the lane without deadlock.
    @TaskLocal static var owner: UUID?

    private(set) var running: Ticket?
    private var waiting: [(ticket: Ticket, resume: CheckedContinuation<Void, Never>)] = []
    private(set) var generation = 0
    private var progressTask: Task<Void, Never>?
    /// The label shown while progress is visible; nil when nothing long runs.
    private(set) var visibleLabel: String?

    var progressDelay: Duration
    /// Asked to stop the running slice (the model cancels the core job).
    var stopRunningSlice: () -> Void = {}
    /// Asked to stop running background work (the model cancels the core job).
    var stopRunningEstimate: () -> Void = {}
    /// Progress became visible (a label) or ended (nil).
    var progressChanged: (String?) -> Void = { _ in }
    /// The lane started or stopped work the owner waits on. Quick reads
    /// (paint strokes, cut sections, picks: up to ~40 a second) and background
    /// estimates don't count, so they never re-render the whole workspace.
    var workingChanged: (Bool) -> Void = { _ in }
    private var reportedWorking = false
    private func reportWorking() {
        let now = running.map { $0.kind != .read && $0.kind != .estimate } ?? false
        guard now != reportedWorking else { return }
        reportedWorking = now
        workingChanged(now)
    }

    init(progressDelay: Duration = .milliseconds(400)) {
        self.progressDelay = progressDelay
    }

    /// True while an action runs or waits.
    var isWorking: Bool { running != nil || !waiting.isEmpty }
    /// Kinds waiting their turn, in order (tests and diagnostics).
    var waitingKinds: [StudioActionKind] { waiting.map(\.ticket.kind) }
    /// True when the current task already owns the lane.
    var ownedByCurrentTask: Bool { Self.owner != nil && Self.owner == running?.id }

    /// A new project was opened: actions asked for before it are refused.
    func projectReplaced() { generation += 1 }

    /// Runs `body` when its turn comes. Throws `StudioActionStopped` when the
    /// action was stopped before it began (a slice an edit replaced), and
    /// `StudioActionConflict` when it can no longer apply.
    func run<T>(_ kind: StudioActionKind, label: String, checkGeneration: Bool = true,
                _ body: () async throws -> T) async throws -> T {
        // Re-entrant: the action already holding the lane calls through.
        if ownedByCurrentTask { return try await body() }
        var ticket = Ticket(kind: kind, label: label, generation: generation)
        admit(ticket)
        if running != nil || !waiting.isEmpty {
            let queued = ticket
            await withCheckedContinuation { continuation in waiting.append((queued, continuation)) }
        }
        // Our turn: `running` was handed to us (or the lane was idle).
        if let current = running, current.id == ticket.id { ticket = current } else { begin(ticket) }
        defer { finish(ticket) }
        if ticket.stopped { throw StudioActionStopped() }
        if checkGeneration && [.edit, .importEdit, .slice, .output].contains(kind) && ticket.generation != generation {
            throw StudioActionConflict(message: "Another project was opened before \"\(Self.shortLabel(label))\" could run, so it was skipped.")
        }
        let id = ticket.id
        return try await Self.$owner.withValue(id) { try await body() }
    }

    /// Stops what a newly asked action replaces.
    private func admit(_ ticket: Ticket) {
        if ticket.kind.stopsSlices {
            for index in waiting.indices where waiting[index].ticket.kind == .slice { waiting[index].ticket.stopped = true }
            if running?.kind == .slice, running?.stopped == false { running?.stopped = true; stopRunningSlice() }
        }
        if ticket.kind.stopsEstimates {
            for index in waiting.indices where waiting[index].ticket.kind == .estimate { waiting[index].ticket.stopped = true }
            if running?.kind == .estimate, running?.stopped == false { running?.stopped = true; stopRunningEstimate() }
        }
    }

    /// Stops running and waiting background estimates (their sheet closed).
    func stopEstimates() {
        for index in waiting.indices where waiting[index].ticket.kind == .estimate { waiting[index].ticket.stopped = true }
        if running?.kind == .estimate, running?.stopped == false { running?.stopped = true; stopRunningEstimate() }
    }

    /// True when the running action was stopped by a later one.
    var runningWasStopped: Bool { running?.stopped == true }

    /// Every action's start and end, for diagnosing taps that seem to do
    /// nothing (`log stream --predicate 'category == "actions"'`).
    private static let log = Logger(subsystem: "org.polyform.Studio", category: "actions")

    private func begin(_ ticket: Ticket) {
        running = ticket
        Self.log.debug("begin \(String(describing: ticket.kind), privacy: .public) \(ticket.label, privacy: .public) waiting=\(self.waiting.count, privacy: .public)")
        reportWorking()
        guard ticket.kind.showsProgressOverlay else { return }
        if visibleLabel != nil {
            // A long action hands straight over to the next: no flicker.
            visibleLabel = ticket.label; progressChanged(ticket.label); return
        }
        progressTask?.cancel()
        let id = ticket.id, delay = progressDelay
        progressTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.running?.id == id else { return }
            self.visibleLabel = ticket.label
            self.progressChanged(ticket.label)
        }
    }

    private func finish(_ ticket: Ticket) {
        guard running?.id == ticket.id else { return }
        Self.log.debug("end \(String(describing: ticket.kind), privacy: .public) \(ticket.label, privacy: .public)")
        progressTask?.cancel(); progressTask = nil
        if waiting.isEmpty {
            running = nil
            if visibleLabel != nil { visibleLabel = nil; progressChanged(nil) }
            reportWorking()
            return
        }
        let next = waiting.removeFirst()
        // A quiet action never keeps an old progress line on screen.
        if !next.ticket.kind.showsProgressOverlay, visibleLabel != nil { visibleLabel = nil; progressChanged(nil) }
        begin(next.ticket)
        next.resume.resume()
    }

    /// "Arranging the plate…" → "Arranging the plate".
    nonisolated static func shortLabel(_ label: String) -> String {
        label.hasSuffix("…") ? String(label.dropLast()) : label
    }
}

/// A profile change described as an edit of whatever is current when its
/// turn comes, so two quick taps never undo each other. The colours are the
/// project's filament colours (nil when they can't be read).
struct StudioSelectionEdit {
    let apply: @MainActor (_ selection: inout ProfileSelection, _ colors: inout [String]?) -> Void
}

/// The running action's progress: the fraction done and the latest native
/// line ("Generating G-code: layer 120"). Native work reports up to about ten
/// times a second; kept apart from StudioModel's publication so each report
/// redraws only the views that show it, not the whole workspace.
@MainActor final class StudioActivityProgress: ObservableObject {
    @Published private(set) var fraction = 0.0
    @Published private(set) var line: String?

    func set(fraction value: Double) { if fraction != value { fraction = value } }
    func set(line value: String?) { if line != value { line = value } }
}
