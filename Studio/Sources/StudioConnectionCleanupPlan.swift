import Foundation

/// A cleanup plan contains exact account identities and in-memory fingerprints,
/// never credentials. It resumes only unfinished removals after a separate
/// user confirmation. A replaced credential is never removed.
@MainActor protocol StudioConnectionCleanupAccess {
    func fingerprint(for step: StudioConnectionCleanupPlan.Step) throws -> String?
    func remove(_ step: StudioConnectionCleanupPlan.Step) throws
}

@MainActor final class StudioConnectionCleanupPlan {
    enum Step: Equatable, Hashable {
        case printer(String), computer(String), route, record
    }
    struct Item: Equatable {
        let step: Step
        let fingerprint: String
    }
    enum Failure: Error { case changed }
    private(set) var remaining: [Item]
    init(items: [Item]) { remaining = items }

    /// This operation is synchronous on the main actor: app-owned credential
    /// changes cannot interleave between each validation and removal.
    func execute(using access: any StudioConnectionCleanupAccess) throws {
        while let item = remaining.first {
            guard let current = try access.fingerprint(for: item.step) else {
                // Another action already removed this exact item.
                remaining.removeFirst(); continue
            }
            guard current == item.fingerprint else { throw Failure.changed }
            try access.remove(item.step)
            remaining.removeFirst()
        }
    }
}
