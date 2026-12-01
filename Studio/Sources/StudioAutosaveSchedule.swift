import Foundation

/// Pure scheduling state. The owner serializes persistence through the action
/// lane and supplies monotonic seconds; this type starts no tasks or I/O.
struct StudioAutosaveSchedule {
    struct Policy: Equatable {
        let idle: TimeInterval
        let maximum: TimeInterval

        init(idle: TimeInterval = 10, maximum: TimeInterval = 120) {
            precondition(idle.isFinite && idle >= 0 && maximum.isFinite && maximum >= 0)
            self.idle = idle; self.maximum = maximum
        }
        static let standard = Policy()
        static let immediate = Policy(idle: 0, maximum: 0)
    }

    struct Owner: Equatable {
        let projectID: UUID
        let generation: Int
    }

    struct Pending: Equatable {
        let owner: Owner
        let revision: UInt64
        let token: UUID
        let deadline: TimeInterval
    }

    let policy: Policy
    private(set) var pending: Pending?
    private var firstUnsaved: TimeInterval?
    private var lastUnsaved: TimeInterval?

    init(policy: Policy = Policy()) { self.policy = policy }

    /// Returns nil without modifying state for invalid or backwards time, or
    /// if calculating a deadline would overflow. Caller should flush safely.
    @discardableResult
    mutating func record(owner: Owner, revision: UInt64, at now: TimeInterval) -> Pending? {
        guard now.isFinite, now >= 0 else { return nil }
        let sameOwner = pending?.owner == owner
        if sameOwner, let lastUnsaved, now < lastUnsaved { return nil }
        let first = sameOwner ? (firstUnsaved ?? now) : now
        let idleDeadline = now + policy.idle, maximumDeadline = first + policy.maximum
        guard idleDeadline.isFinite, maximumDeadline.isFinite else { return nil }
        let value = Pending(owner: owner, revision: revision, token: UUID(), deadline: min(idleDeadline, maximumDeadline))
        firstUnsaved = first; lastUnsaved = now; pending = value
        return value
    }

    /// A finished older save cannot clear edits recorded while it was running.
    @discardableResult
    mutating func complete(_ saved: Pending) -> Bool {
        guard pending == saved else { return false }
        reset(); return true
    }

    mutating func reset() {
        pending = nil; firstUnsaved = nil; lastUnsaved = nil
    }
}
