import Foundation

@MainActor protocol StudioPreviewResourceParticipant: AnyObject {
    func beginPreviewResourceSuspension()
    func finishPreviewResourceSuspension() async throws
    func resumePreviewResources()
}

/// Display-only ownership: immutable output files and all authoring/history stay intact.
@MainActor final class StudioPreviewResourceRetirement {
    private weak var participant: (any StudioPreviewResourceParticipant)?
    private var generation: UInt64 = 0
    private var leases = Set<UUID>()
    private struct Drain {
        let id: UUID
        let owner: any StudioPreviewResourceParticipant
        let task: Task<Void, Error>
    }
    private struct FailedOwner {
        let id = UUID()
        let owner: any StudioPreviewResourceParticipant
    }
    private var displaced: [ObjectIdentifier: Drain] = [:]
    private var failedOwners: [ObjectIdentifier: FailedOwner] = [:]
    private var producers: [UUID: Task<Void, Never>] = [:]
    var isSuspended: Bool { !leases.isEmpty }
    #if targetEnvironment(simulator)
    var beforeDisplacedDrainForTesting: (() -> Void)?
    var afterDisplacedDrainForTesting: (() async -> Void)?
    var pendingDisplacedDrainsForTesting: Int { displaced.count }
    #endif

    private func retire(_ old: any StudioPreviewResourceParticipant) {
        let key = ObjectIdentifier(old)
        guard displaced[key] == nil else { return }
        let priorFailure = failedOwners[key]?.id
        old.beginPreviewResourceSuspension()
        let id = UUID()
        let task = Task { @MainActor in try await old.finishPreviewResourceSuspension() }
        displaced[key] = Drain(id: id, owner: old, task: task); generation &+= 1
        Task { @MainActor [weak self] in
            let result = await task.result
            guard let self, let current = displaced[key], current.id == id else { return }
            // Failed fences remain owned and fail closed until the next explicit acquire retries.
            if case .success = result {
                displaced[key] = nil
                // Clear only the failure this drain retried; an older successful
                // callback must not erase a newer failure for the same owner.
                if let priorFailure, failedOwners[key]?.id == priorFailure { failedOwners[key] = nil }
                resumeIfReady()
            }
        }
    }
    private func resumeIfReady() {
        guard !isSuspended, displaced.isEmpty, failedOwners.isEmpty, producers.isEmpty else { return }
        participant?.resumePreviewResources()
    }
    func register(_ next: any StudioPreviewResourceParticipant) {
        guard participant !== next else { return }
        if let old = participant { retire(old) }
        participant = next; generation &+= 1
        if isSuspended || !displaced.isEmpty || !failedOwners.isEmpty || !producers.isEmpty { next.beginPreviewResourceSuspension() }
    }
    func unregister(_ old: any StudioPreviewResourceParticipant) {
        retire(old)
        if participant === old { participant = nil; generation &+= 1 }
    }
    /// Leaving Preview or replacing its source starts the same fenced drain as
    /// slicing. A subsequent acquire joins it instead of racing another release.
    func releaseInactiveResources() {
        if let current = participant { retire(current) }
    }
    func retainCancelled(_ task: Task<StudioSliceOutput, Error>) {
        task.cancel(); let id = UUID(); generation &+= 1
        producers[id] = Task { @MainActor [weak self] in
            _ = await task.result
            self?.producers[id] = nil
            self?.resumeIfReady()
        }
    }
    func retainCancelled(_ task: Task<SlicePreview, Error>) {
        task.cancel(); let id = UUID(); generation &+= 1
        producers[id] = Task { @MainActor [weak self] in
            if case .success(let preview) = await task.result { await preview.stream?.discardPreloadedResident() }
            self?.producers[id] = nil
            self?.resumeIfReady()
        }
    }
    func acquire() async throws -> UUID {
        let token = UUID(); leases.insert(token)
        let retries = failedOwners; failedOwners = [:]
        for failure in retries.values { retire(failure.owner) }
        do {
            repeat {
                let observed = generation
                participant?.beginPreviewResourceSuspension()
                // Canceled workers can own CPU rows or a not-yet-installed GPU preload.
                let pending = Array(producers.values)
                for task in pending { await task.value }
                let retiring = displaced
                for (key, drain) in retiring {
                    do {
                        #if targetEnvironment(simulator)
                        beforeDisplacedDrainForTesting?()
                        #endif
                        try await drain.task.value
                        #if targetEnvironment(simulator)
                        await afterDisplacedDrainForTesting?()
                        #endif
                        if displaced[key]?.id == drain.id { displaced[key] = nil }
                    } catch {
                        if displaced[key]?.id == drain.id { displaced[key] = nil }
                        failedOwners[key] = FailedOwner(owner: drain.owner); throw error
                    }
                }
                if let current = participant {
                    do { try await current.finishPreviewResourceSuspension() }
                    catch {
                        failedOwners[ObjectIdentifier(current)] = FailedOwner(owner: current)
                        throw error
                    }
                }
                try Task.checkCancellation()
                if generation == observed && producers.isEmpty && displaced.isEmpty { return token }
            } while true
        } catch { release(token); throw error }
    }
    func release(_ token: UUID) {
        guard leases.remove(token) != nil, leases.isEmpty else { return }
        resumeIfReady()
    }
}
