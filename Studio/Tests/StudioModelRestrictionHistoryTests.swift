import XCTest
import Combine
import Security
@testable import Studio

private final class FakeRestrictionPersistence: StudioModelRestrictionPersistence, @unchecked Sendable {
    private let lock = NSLock()
    private var values: Set<String> = []
    private var reads = 0, writes = 0
    var readFails = false, writeFails = false
    var readGate: DispatchSemaphore?
    // A separate fake credential service demonstrates this API has no path to it.
    let credentialSentinel = "synthetic-unrelated-value"
    func read(serialHash: String) throws -> Bool {
        readGate?.wait()
        return try lock.withLock {
            reads += 1
            if readFails { throw StudioModelRestrictionError.persistence }
            return values.contains(serialHash)
        }
    }
    func recordH3C(serialHash: String) throws {
        try lock.withLock {
            writes += 1
            if writeFails { throw StudioModelRestrictionError.persistence }
            values.insert(serialHash)
        }
    }
    var counts: (Int, Int) { lock.withLock { (reads, writes) } }
}

@MainActor final class StudioModelRestrictionHistoryTests: XCTestCase {
    private let a = String(repeating: "a", count: 64)
    private let b = String(repeating: "b", count: 64)
    private func waitFor(_ expected: StudioModelRestrictionHistory.State, serial: String,
                         history: StudioModelRestrictionHistory) async {
        if history.state(for: serial) == expected { return }
        let changed = expectation(description: "history reaches \(expected)")
        let subscription = history.$revision.dropFirst().sink { _ in
            if history.state(for: serial) == expected { changed.fulfill() }
        }
        await fulfillment(of: [changed], timeout: 2)
        withExtendedLifetime(subscription) {}
    }
    func testColdHistoryLookupPublishesOnlyWhenReadCompletes() async {
        let provider = FakeRestrictionPersistence(), gate = DispatchSemaphore(value: 0)
        provider.readGate = gate
        let history = StudioModelRestrictionHistory(persistence: provider)
        var publications = 0
        let subscription = history.$revision.dropFirst().sink { _ in publications += 1 }
        XCTAssertEqual(history.state(for: a), .loading)
        XCTAssertFalse(history.allowsCurrentIdentity(serialHash: a))
        XCTAssertEqual(publications, 0, "Cold lookup must not publish during view evaluation")
        gate.signal()
        await waitFor(.clear, serial: a, history: history)
        XCTAssertEqual(publications, 1, "Completed read publishes the new admission state")
        history.observeH3C(serialHash: a)
        XCTAssertEqual(history.state(for: a), .recording)
        XCTAssertFalse(history.allowsCurrentIdentity(serialHash: a))
        XCTAssertEqual(publications, 2, "Recording an observed restriction publishes immediately")
        await waitFor(.observedH3C, serial: a, history: history)
        XCTAssertEqual(publications, 3)
        XCTAssertFalse(history.allowsCurrentIdentity(serialHash: a))
        withExtendedLifetime(subscription) {}

        let failedProvider = FakeRestrictionPersistence(), failedGate = DispatchSemaphore(value: 0)
        failedProvider.readFails = true; failedProvider.readGate = failedGate
        let failed = StudioModelRestrictionHistory(persistence: failedProvider)
        var failedPublications = 0
        let failedSubscription = failed.$revision.dropFirst().sink { _ in failedPublications += 1 }
        XCTAssertEqual(failed.state(for: b), .loading)
        XCTAssertFalse(failed.allowsCurrentIdentity(serialHash: b))
        XCTAssertEqual(failedPublications, 0)
        failedGate.signal()
        await waitFor(.unavailable, serial: b, history: failed)
        XCTAssertEqual(failedPublications, 1)
        XCTAssertFalse(failed.allowsCurrentIdentity(serialHash: b))
        withExtendedLifetime(failedSubscription) {}
    }
    func testSharedLocalAndMacObserveSameRestrictiveFactAndRecreate() async {
        let provider = FakeRestrictionPersistence(), shared = StudioModelRestrictionHistory(persistence: provider)
        XCTAssertFalse(shared.allowsCurrentIdentity(serialHash: a))
        await waitFor(.clear, serial: a, history: shared)
        // Two consumers refer to the same history, not separate route caches.
        let local = shared, mac = shared
        XCTAssertTrue(local.allowsCurrentIdentity(serialHash: a))
        local.observeH3C(serialHash: a)
        XCTAssertFalse(mac.allowsCurrentIdentity(serialHash: a))
        await waitFor(.observedH3C, serial: a, history: shared)
        XCTAssertFalse(mac.allowsCurrentIdentity(serialHash: a))
        XCTAssertTrue(shared.allowsCurrentIdentity(serialHash: a, h3cQualified: true))
        XCTAssertEqual(shared.state(for: a), .observedH3C, "Qualification does not delete history")
        let restarted = StudioModelRestrictionHistory(persistence: provider)
        XCTAssertFalse(restarted.allowsCurrentIdentity(serialHash: a))
        await waitFor(.observedH3C, serial: a, history: restarted)
        XCTAssertFalse(restarted.allowsCurrentIdentity(serialHash: a))
        XCTAssertFalse(restarted.allowsCurrentIdentity(serialHash: b))
        await waitFor(.clear, serial: b, history: restarted)
        XCTAssertTrue(restarted.allowsCurrentIdentity(serialHash: b))
        XCTAssertEqual(provider.credentialSentinel, "synthetic-unrelated-value")
    }
    func testUnknownIdentityNeverCreatesPersistentFactAndReadIsCached() async {
        let provider = FakeRestrictionPersistence(), history = StudioModelRestrictionHistory(persistence: provider)
        XCTAssertFalse(history.allowsCurrentIdentity(serialHash: a))
        await waitFor(.clear, serial: a, history: history)
        for _ in 0..<100 { XCTAssertTrue(history.allowsCurrentIdentity(serialHash: a)) }
        XCTAssertEqual(provider.counts.0, 1)
        XCTAssertEqual(provider.counts.1, 0, "Only an explicit observed H3C fact can be recorded")
    }
    func testInFlightMissingReadCannotOverwriteObservedRestriction() async {
        let provider = FakeRestrictionPersistence(), gate = DispatchSemaphore(value: 0)
        provider.readGate = gate
        let history = StudioModelRestrictionHistory(persistence: provider)
        XCTAssertEqual(history.state(for: a), .loading)
        history.observeH3C(serialHash: a)
        XCTAssertEqual(history.state(for: a), .recording)
        gate.signal()
        await waitFor(.observedH3C, serial: a, history: history)
        XCTAssertFalse(history.allowsCurrentIdentity(serialHash: a))
        XCTAssertEqual(provider.counts.1, 1)
    }
    func testErrorsBlockAndCachedChecksDoNotRepeatIPC() async {
        let failedRead = FakeRestrictionPersistence(); failedRead.readFails = true
        let first = StudioModelRestrictionHistory(persistence: failedRead)
        XCTAssertFalse(first.allowsCurrentIdentity(serialHash: a))
        await waitFor(.unavailable, serial: a, history: first)
        for _ in 0..<100 { XCTAssertFalse(first.allowsCurrentIdentity(serialHash: a)) }
        XCTAssertEqual(failedRead.counts.0, 1)
        let failedWrite = FakeRestrictionPersistence(); failedWrite.writeFails = true
        let second = StudioModelRestrictionHistory(persistence: failedWrite)
        second.observeH3C(serialHash: a)
        XCTAssertFalse(second.allowsCurrentIdentity(serialHash: a))
        await waitFor(.unavailable, serial: a, history: second)
        for _ in 0..<100 { XCTAssertFalse(second.allowsCurrentIdentity(serialHash: a, h3cQualified: true)) }
        XCTAssertEqual(failedWrite.counts.1, 1)
        XCTAssertFalse(second.allowsCurrentIdentity(serialHash: "invalid"))
    }
}

// Real Security API, with fresh test-only services and synthetic values. This
// test is intended for a properly signed isolated test host; it never touches
// the app's credential services and intentionally does not delete any items.
final class StudioModelRestrictionKeychainTests: XCTestCase {
    func testExactScopedFactDoesNotChangeOtherServiceSentinel() throws {
        let unique = UUID().uuidString
        let fact = StudioModelRestrictionKeychain(service: "StudioHistoryFixture." + unique)
        let sentinelService = "StudioCredentialSentinelFixture." + unique
        let account = "synthetic-sentinel"
        let value = Data("synthetic".utf8)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: sentinelService, kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false]
        var add = query; add[kSecValueData as String] = value
        XCTAssertEqual(SecItemAdd(add as CFDictionary, nil), errSecSuccess)
        let hash = String(repeating: "c", count: 64)
        XCTAssertFalse(try fact.read(serialHash: hash))
        try fact.recordH3C(serialHash: hash)
        try fact.recordH3C(serialHash: hash) // exact duplicate is idempotent
        XCTAssertTrue(try fact.read(serialHash: hash))
        var read = query; read[kSecReturnData as String] = true; read[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(read as CFDictionary, &result), errSecSuccess)
        XCTAssertEqual(result as? Data, value)
    }
}
