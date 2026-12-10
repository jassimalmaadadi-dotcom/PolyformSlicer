import SwiftUI

/// Presented only when an injected recovery store finds a previous setup.
/// This view has no direct Keychain or printer access.
struct StudioConnectionRecoveryCard: View {
    @ObservedObject var flow: StudioConnectionRecoveryFlow
    var body: some View {
        switch flow.state {
        case let .offer(candidate), let .confirmStartFresh(candidate), let .restoring(candidate):
            VStack(alignment: .leading, spacing: 12) {
                Text("Welcome back").font(.headline).accessibilityIdentifier("recovery.title")
                    .onAppear {
                        #if targetEnvironment(simulator)
                        if StudioDataUIFixture.shared.enabled { StudioDataUIFixture.shared.markCardVisible() }
                        #endif
                    }
                Text(description(candidate))
                if case .restoring = flow.state { ProgressView("Restoring connection…") }
                else {
                    HStack {
                        if candidate != .repairRequired {
                            if case .surviving = candidate { EmptyView() }
                            else { Button("Restore connection") { Task { await flow.restore() } }
                                .accessibilityIdentifier("recovery.restore")
                                .buttonStyle(.borderedProminent) }
                            Button("Start fresh") { flow.askStartFresh() }.accessibilityIdentifier("recovery.startFresh")
                        }
                    }
                }
            }
            .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .confirmationDialog("Remove saved connections?", isPresented: Binding(get: {
                if case .confirmStartFresh = flow.state { return true }; return false
            }, set: { if !$0 { flow.cancelStartFresh() } }), titleVisibility: .visible) {
                Button("Remove saved connections", role: .destructive) { flow.confirmStartFresh() }
                Button("Cancel", role: .cancel) { flow.cancelStartFresh() }
            } message: { Text(confirmationDescription(candidate) + " Your projects and history stay on this iPad.") }
        case .restored:
            Text("Saved connection details were restored. Check your connection status.")
        case .pairMacAgain:
            Text("Your printer details were found. Pair your computer again to restore the non-local connection.")
        case let .failed(message):
            VStack(alignment: .leading, spacing: 12) {
                Text(message)
                Button("Try again") { Task { await flow.retry() } }
            }
        default:
            EmptyView()
        }
    }
    private func confirmationDescription(_ candidate: StudioConnectionRecoveryFlow.Candidate) -> String {
        switch candidate {
        case let .complete(name, suffix):
            return "Remove the saved connection for \(name) ending in \(suffix) and your computer?"
        case let .legacy(name, suffix):
            return "Remove the saved connection for \(name) ending in \(suffix) and any saved connection for your computer?"
        case let .manual(name, suffix, hasMac):
            return "Remove the saved connection for \(name) ending in \(suffix)" + (hasMac ? " and your computer?" : "?")
        case .computerOnly:
            return "Remove the saved connection for your computer?"
        case let .surviving(name, suffix, hasMac):
            let printer = name.flatMap { n in suffix.map { "\(n) ending in \($0)" } }
            if let printer { return "Remove the remaining saved connection for " + printer + (hasMac ? " and your computer?" : "?") }
            return hasMac ? "Remove the remaining saved connection for your computer?" : "Remove the remaining saved connection details?"
        case .repairRequired:
            return "The remaining connection cannot be safely identified."
        }
    }
    private func description(_ candidate: StudioConnectionRecoveryFlow.Candidate) -> String {
        switch candidate {
        case let .complete(name, suffix): return "Polyform Slicer found \(name) ending in \(suffix) and the connection for your computer."
        case let .legacy(name, suffix): return "Polyform Slicer found \(name) ending in \(suffix). You'll need to pair your computer again."
        case let .manual(name, suffix, hasMac):
            return "Polyform Slicer found \(name) ending in \(suffix)." + (hasMac ? " The saved connection for your computer is also available." : "")
        case .computerOnly: return "Polyform Slicer found the saved connection for your computer."
        case let .surviving(name, suffix, hasMac):
            let printer = name.flatMap { n in suffix.map { "Printer \(n) ending in \($0). " } } ?? ""
            return "Polyform Slicer found remaining saved connection details. " + printer + (hasMac ? "Details for your computer are saved. " : "") + "Choose Start fresh to review and remove the details shown."
        case .repairRequired: return "Polyform Slicer could not safely identify the remaining saved connection. Pair your computer again to set up a connection."
        }
    }
}

/// A UI-test session must never read production recovery credentials.
@MainActor private final class StudioDataUIEmptyRecoveryStore: StudioConnectionRecoveryFlowStore {
    private enum Disabled: Error { case unavailable }
    func discover() throws -> StudioConnectionRecoveryFlow.Candidate? { nil }
    func restore(_ candidate: StudioConnectionRecoveryFlow.Candidate) async throws { throw Disabled.unavailable }
    func clearSavedConnections() throws { throw Disabled.unavailable }
}

/// Creates the live adapter but performs read-only discovery on appearance.
/// No connection or removal runs until the owner uses the card.
struct StudioConnectionRecoveryEntry: View {
    @StateObject private var flow: StudioConnectionRecoveryFlow
    @ObservedObject private var device: StudioDeviceStore
    #if targetEnvironment(simulator)
    @ObservedObject private var dataFixture = StudioDataUIFixture.shared
    private let testProviderKind: String
    #endif
    init(device: StudioDeviceStore, controller: StudioControllerStore) {
        self.device = device
        let store: any StudioConnectionRecoveryFlowStore
        #if targetEnvironment(simulator)
        if let fixture = StudioDataUIFixture.shared.productionRecovery {
            fixture.bind(device: device, controller: controller); store = fixture; testProviderKind = "production-fixture"
        }
        else if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil {
            store = StudioDataUIEmptyRecoveryStore(); testProviderKind = "empty"
        } else { store = StudioConnectionRecoveryStore(device: device, controller: controller); testProviderKind = "production" }
        #else
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil {
            store = StudioDataUIEmptyRecoveryStore()
        } else { store = StudioConnectionRecoveryStore(device: device, controller: controller) }
        #endif
        _flow = StateObject(wrappedValue: StudioConnectionRecoveryFlow(store: store))
    }
    var body: some View {
        VStack(alignment: .leading) {
            StudioConnectionRecoveryCard(flow: flow)
            #if targetEnvironment(simulator)
            if dataFixture.enabled {
                Text("Fixture credentials: \(dataFixture.remaining)")
                    .accessibilityIdentifier("recovery.fixture.items").accessibilityValue(String(dataFixture.remaining))
                Text(device.phase == .connected ? "Connected" : "Fixture disconnected")
                    .accessibilityIdentifier("recovery.fixture.connection")
                Text(dataFixture.sentinelPreserved ? "Sentinel preserved" : "Sentinel unavailable")
                    .accessibilityIdentifier("recovery.fixture.sentinel").accessibilityValue(dataFixture.sentinelPreserved ? "preserved" : "unavailable")
                Text("Fixture control commands: \(dataFixture.controlCommands)")
                    .accessibilityIdentifier("recovery.fixture.commands").accessibilityValue(String(dataFixture.controlCommands))
                Text("Fixture requests: \(dataFixture.requests)")
                    .accessibilityIdentifier("recovery.fixture.requests").accessibilityValue(String(dataFixture.requests))
                Text("Fixture provider: \(dataFixture.providerKind)")
                    .accessibilityIdentifier("recovery.fixture.provider").accessibilityValue(dataFixture.providerKind)
                Text("Fixture entry: \(dataFixture.entryAppearCount)")
                    .accessibilityIdentifier("recovery.fixture.entry").accessibilityValue(String(dataFixture.entryAppearCount))
                Text("Fixture task: \(dataFixture.entryTaskCount)")
                    .accessibilityIdentifier("recovery.fixture.task").accessibilityValue(String(dataFixture.entryTaskCount))
                Text("Fixture flow: \(dataFixture.flowDiscoveryCount)")
                    .accessibilityIdentifier("recovery.fixture.flow").accessibilityValue(String(dataFixture.flowDiscoveryCount))
                Text("Fixture discovery: \(dataFixture.discoveryCount)")
                    .accessibilityIdentifier("recovery.fixture.discoveries").accessibilityValue(String(dataFixture.discoveryCount))
                Text("Fixture card latency: \(dataFixture.cardLatency)")
                    .accessibilityIdentifier("recovery.fixture.latency").accessibilityValue(dataFixture.cardLatency)
                if let issue = dataFixture.issue { Text(issue).accessibilityIdentifier("recovery.fixture.error") }
            }
            #endif
        }.onAppear {
            #if targetEnvironment(simulator)
            if dataFixture.enabled { dataFixture.markEntryAppeared(provider: testProviderKind) }
            #endif
        }.task {
            #if targetEnvironment(simulator)
            if dataFixture.enabled { dataFixture.markEntryTask() }
            #endif
            flow.discover()
        }
    }
}
