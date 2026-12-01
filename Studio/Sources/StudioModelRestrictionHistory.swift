import Foundation
import Security
import Combine

/// The provider has only exact-account read and add operations; it cannot remove
/// facts or access the services that store printer and controller credentials.
protocol StudioModelRestrictionPersistence: Sendable {
    func read(serialHash: String) throws -> Bool
    func recordH3C(serialHash: String) throws
}

struct StudioModelRestrictionKeychain: StudioModelRestrictionPersistence {
    private let service: String
    init(service: String = "com.polyform.studio.model-restriction-history.v1") { self.service = service }
    private var marker: Data { Data("observed-h3c-v1".utf8) }
    private func query(_ serialHash: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: serialHash, kSecAttrSynchronizable as String: false]
    }
    func read(serialHash: String) throws -> Bool {
        var request = query(serialHash)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess, let data = item as? Data, data == marker else {
            throw StudioModelRestrictionError.persistence
        }
        return true
    }
    func recordH3C(serialHash: String) throws {
        var request = query(serialHash)
        request[kSecValueData as String] = marker
        request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(request as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard try read(serialHash: serialHash) else { throw StudioModelRestrictionError.persistence }
        } else if status != errSecSuccess { throw StudioModelRestrictionError.persistence }
    }
}

enum StudioModelRestrictionError: Error { case persistence }

/// One instance is shared by local and Mac routes. A cache miss is not a grant:
/// the stores still require a current, authenticated, supported model report.
@MainActor final class StudioModelRestrictionHistory: ObservableObject {
    static let shared = StudioModelRestrictionHistory()
    private static var fixtureHistories: [UUID: StudioModelRestrictionHistory] = [:]
    static func fixture(session: UUID) -> StudioModelRestrictionHistory {
        if let existing = fixtureHistories[session] { return existing }
        let history = StudioModelRestrictionHistory(persistence: StudioModelRestrictionFixturePersistence())
        fixtureHistories[session] = history
        return history
    }
    enum State: Equatable { case loading, clear, recording, observedH3C, unavailable }
    private static let io = DispatchQueue(label: "com.polyform.studio.model-restriction-history")
    private let persistence: any StudioModelRestrictionPersistence
    private var states: [String: State] = [:]
    @Published private(set) var revision: UInt64 = 0
    init(persistence: any StudioModelRestrictionPersistence = StudioModelRestrictionKeychain()) {
        self.persistence = persistence
    }
    private static func valid(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private func set(_ state: State, for serialHash: String) {
        guard states[serialHash] != state else { return }
        states[serialHash] = state; revision &+= 1
    }
    /// Synchronous cached admission. The first call always fails closed while
    /// the one background read is in flight.
    func state(for serialHash: String) -> State {
        guard Self.valid(serialHash) else { return .unavailable }
        if let state = states[serialHash] { return state }
        // Loading is already the fail-closed return value; notify only on completion.
        states[serialHash] = .loading
        let persistence = self.persistence
        Self.io.async { [weak self] in
            let result = Result { try persistence.read(serialHash: serialHash) }
            Task { @MainActor [weak self] in
                guard let self, self.states[serialHash] == .loading else { return }
                switch result {
                case .success(let found): self.set(found ? .observedH3C : .clear, for: serialHash)
                case .failure: self.set(.unavailable, for: serialHash)
                }
            }
        }
        return .loading
    }
    /// Call only for an authenticated current-session explicit N10/N10-V2 fact.
    /// Unknown, missing, conflicting, or merely generic unqualified evidence
    /// must never be converted into an H3C history entry.
    func observeH3C(serialHash: String) {
        guard Self.valid(serialHash) else { return }
        switch states[serialHash] {
        case .observedH3C, .recording, .unavailable: return
        default: break
        }
        set(.recording, for: serialHash)
        let persistence = self.persistence
        Self.io.async { [weak self] in
            let result = Result { try persistence.recordH3C(serialHash: serialHash) }
            Task { @MainActor [weak self] in
                guard let self, self.states[serialHash] == .recording else { return }
                switch result {
                case .success: self.set(.observedH3C, for: serialHash)
                case .failure: self.set(.unavailable, for: serialHash)
                }
            }
        }
    }
    /// Future qualification is explicit; the historical fact is never erased.
    /// `true` does not bypass the caller's current-session identity checks.
    func allowsCurrentIdentity(serialHash: String, h3cQualified: Bool = false) -> Bool {
        switch state(for: serialHash) {
        case .clear: return true
        case .observedH3C: return h3cQualified
        case .loading, .recording, .unavailable: return false
        }
    }
}

/// Private session-only synthetic UI data. No production Security service.
private final class StudioModelRestrictionFixturePersistence: StudioModelRestrictionPersistence, @unchecked Sendable {
    private let lock = NSLock()
    private var facts: Set<String> = []
    func read(serialHash: String) throws -> Bool { lock.withLock { facts.contains(serialHash) } }
    func recordH3C(serialHash: String) throws { _ = lock.withLock { facts.insert(serialHash) } }
}
