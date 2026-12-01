#if targetEnvironment(simulator)
import Combine
import CryptoKit
import Foundation
import Security

/// Simulator-only, opt-in fixtures. Names and exact accounts are scoped by a
/// fresh UI-test UUID and cannot match any production Keychain item.
@MainActor final class StudioDataUIFixture: ObservableObject {
    static let shared = StudioDataUIFixture()
    lazy var productionRecovery = StudioDataUIProductionRecovery(environment: ProcessInfo.processInfo.environment)
    @Published private(set) var controlCommands = 0
    @Published private(set) var sentinelPreserved = false
    func setSentinelPreserved(_ value: Bool) { sentinelPreserved = value }
    func countProductionFixtureRequest() { requests += 1 }
    func countProductionFixtureCommand() { controlCommands += 1 }
    func markProductionDiscovery() { discoveryCount += 1 }
    func recordKeychainFailure(_ value: String) { if issue == nil { issue = value } }
    func updateProductionRemaining(_ value: Int) { remaining = value }
    @Published private(set) var remaining = -1
    @Published private(set) var requests = 0
    @Published private(set) var connected = false
    @Published private(set) var issue: String?
    @Published private(set) var backupEvidence = "pending"
    @Published private(set) var discoveryCount = 0
    @Published private(set) var flowDiscoveryCount = 0
    @Published private(set) var entryAppearCount = 0
    @Published private(set) var entryTaskCount = 0
    func markEntryTask() { entryTaskCount += 1 }
    @Published private(set) var providerKind = "unselected"
    func markFlowDiscovery() { flowDiscoveryCount += 1 }
    func markEntryAppeared(provider: String) { entryAppearCount += 1; providerKind = provider }
    @Published private(set) var cardLatency = "pending"
    private var homeUptime: TimeInterval?
    private var cardUptime: TimeInterval?
    func markHomeVisible() { if homeUptime == nil { homeUptime = ProcessInfo.processInfo.systemUptime }; updateLatency() }
    func markCardVisible() { if cardUptime == nil { cardUptime = ProcessInfo.processInfo.systemUptime }; updateLatency() }
    private func updateLatency() {
        if let homeUptime, let cardUptime { cardLatency = String(format: "%.6f", max(0, cardUptime - homeUptime)) }
    }
    private var projectRoot: URL?
    var projectsEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["STUDIO_UI_TEST_DATA_PROJECTS"] == "1" && env["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil
    }
    var enabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["STUDIO_UI_TEST_DATA_RECOVERY"] == "1" && env["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil
    }
    func seedProjects(root: URL) {
        guard projectsEnabled, let raw = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"],
              let session = UUID(uuidString: raw), root.lastPathComponent == session.uuidString,
              root.deletingLastPathComponent().lastPathComponent == "StudioUITests" else { return }
        projectRoot = root
        do {
            let manager = FileManager.default, library = root.appendingPathComponent("Library")
            if manager.fileExists(atPath: library.path) { return }
            let projects = root.appendingPathComponent("Projects", isDirectory: true)
            try manager.createDirectory(at: projects, withIntermediateDirectories: true)
            for number in 1...3 {
                let project = UUID(), archive = UUID()
                let target = projects.appendingPathComponent(archive.uuidString + ".3mf")
                try manager.copyItem(at: StudioModel.sampleFixture, to: target)
                let version = StudioProjectVersion(id: archive, projectID: project, title: "Fixture \(number)", created: Date(), objectCount: 1, checkpoint: false, triangles: [])
                try StudioProjectHistory.write(version, root: root)
                try StudioProjectLibrary.publish(version, root: root)
            }
        } catch { issue = "Fixture projects could not be prepared" }
    }
    func backupDestination() throws -> URL {
        guard projectsEnabled else { throw FixtureError.fixture }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StudioDataUIBackup-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }
    func verifyBackup(destination: URL, elapsed: TimeInterval) {
        do {
            guard projectsEnabled, let source = projectRoot else { throw FixtureError.fixture }
            let folders = try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
            guard folders.count == 1, let folder = folders.first else { throw FixtureError.fixture }
            let index = try JSONDecoder().decode(StudioProjectBackup.Index.self, from: Data(contentsOf: folder.appendingPathComponent("backup-index.json")))
            guard index.projects == 3, index.files.filter({ $0.path.hasPrefix("Named Archives/") }).count == 3 else { throw FixtureError.fixture }
            for entry in index.files {
                let bytes = try Data(contentsOf: folder.appendingPathComponent(entry.path))
                let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                guard hash == entry.sha256 else { throw FixtureError.fixture }
                if !entry.path.hasPrefix("Named Archives/") {
                    guard bytes == (try Data(contentsOf: source.appendingPathComponent(entry.path))) else { throw FixtureError.fixture }
                }
            }
            backupEvidence = "3|" + String(format: "%.3f", elapsed)
        } catch { issue = "Fixture backup verification failed"; backupEvidence = "failed" }
    }
    enum FixtureError: Error { case keychain, fixture }
}
#endif
