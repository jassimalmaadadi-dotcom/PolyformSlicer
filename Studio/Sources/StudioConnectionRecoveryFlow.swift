import Combine
import Foundation

/// UI decisions are independent of Keychain and network adapters. The caller
/// supplies a store; construction and discovery never initiate a connection.
@MainActor protocol StudioConnectionRecoveryFlowStore {
    func discover() throws -> StudioConnectionRecoveryFlow.Candidate?
    func restore(_ candidate: StudioConnectionRecoveryFlow.Candidate) async throws
    func clearSavedConnections() throws
}

@MainActor final class StudioConnectionRecoveryFlow: ObservableObject {
    enum Candidate: Equatable {
        case complete(printerName: String, serialSuffix: String)
        case legacy(printerName: String, serialSuffix: String)
        case manual(printerName: String, serialSuffix: String, hasMac: Bool)
        case computerOnly
        case surviving(printerName: String?, serialSuffix: String?, hasMac: Bool)
        case repairRequired
    }
    enum State: Equatable {
        case checking, none, offer(Candidate), confirmStartFresh(Candidate)
        case restoring(Candidate), restored, pairMacAgain, startedFresh, failed(String)
    }
    private enum Retry { case discovery, restore(Candidate), startFresh(Candidate) }
    @Published private(set) var state: State = .checking
    private var retryAction: Retry?
    private let store: any StudioConnectionRecoveryFlowStore
    init(store: any StudioConnectionRecoveryFlowStore) { self.store = store }
    func discover() {
        #if targetEnvironment(simulator)
        if StudioDataUIFixture.shared.enabled { StudioDataUIFixture.shared.markFlowDiscovery() }
        #endif
        do { state = try store.discover().map(State.offer) ?? .none; retryAction = nil }
        catch {
            retryAction = .discovery
            state = .failed("Saved connections could not be checked. Unlock the " + StudioDeviceWord.name + " and try again.")
        }
    }
    func askStartFresh() {
        guard case let .offer(candidate) = state, candidate != .repairRequired else { return }
        state = .confirmStartFresh(candidate)
    }
    func cancelStartFresh() {
        guard case let .confirmStartFresh(candidate) = state else { return }
        state = .offer(candidate)
    }
    func confirmStartFresh() {
        guard case let .confirmStartFresh(candidate) = state else { return }
        do { try store.clearSavedConnections(); retryAction = nil; state = .startedFresh }
        catch {
            retryAction = .startFresh(candidate)
            state = .failed("Some saved connections may already have been removed. Unlock the " + StudioDeviceWord.name + " and try again.")
        }
    }
    func restore() async {
        guard case let .offer(candidate) = state else { return }
        if case .surviving = candidate { return }
        guard candidate != .repairRequired else { return }
        state = .restoring(candidate)
        do {
            try await store.restore(candidate)
            retryAction = nil
            switch candidate {
            case .complete, .manual, .computerOnly: state = .restored
            case .legacy: state = .pairMacAgain
            case .surviving, .repairRequired: return
            }
        } catch {
            retryAction = .restore(candidate)
            state = .failed("Connection could not be restored. Some details may already be saved. Check your setup and try again.")
        }
    }
    /// Restore retry is a fresh explicit request; cleanup retry asks for a new
    /// confirmation. Discovery retry never performs either action.
    func retry() async {
        guard case .failed = state, let retryAction else { return }
        switch retryAction {
        case .discovery: discover()
        case let .restore(candidate): state = .offer(candidate); await restore()
        case let .startFresh(candidate): state = .confirmStartFresh(candidate)
        }
    }
}
