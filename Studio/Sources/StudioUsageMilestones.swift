import Foundation
import SwiftUI

/// One consent window. Only the aggregate flags and its random deletion
/// receipt are eligible for the staged ingestion contract.
struct StudioUsageWindow: Codable, Equatable {
    enum Platform: String, Codable { case iPad = "ipad", iPhone = "iphone" }
    enum Milestone { case slice, localConnection, companionConnection, printStarted }
    static let lifetimeDays = 90

    let consentedAt: Date
    private(set) var summary: Summary

    struct Summary: Codable, Equatable {
        let schema: Int
        let receipt: UUID
        let platform: Platform
        let cohortDay: Int
        var slice = false
        var localConnection = false
        var companionConnection = false
        var printStarted = false
        var repeatUse = false
        var active7 = false
        var active30 = false
    }

    init(platform: Platform, at now: Date) {
        consentedAt = now
        summary = .init(schema: 1, receipt: UUID(), platform: platform, cohortDay: Self.day(now))
    }

    private static func day(_ date: Date) -> Int { Int(floor(date.timeIntervalSince1970 / 86_400)) }

    func ageInDays(at now: Date) -> Int { Self.day(now) - summary.cohortDay }

    mutating func recordActivity(at now: Date) {
        guard now >= consentedAt, (0..<Self.lifetimeDays).contains(ageInDays(at: now)) else { return }
        let day = ageInDays(at: now)
        if day > 0 { summary.repeatUse = true }
        if day == 7 { summary.active7 = true }
        if day == 30 { summary.active30 = true }
    }

    mutating func record(_ event: Milestone, at now: Date, startedAt: Date? = nil) {
        guard now >= consentedAt, (0..<Self.lifetimeDays).contains(ageInDays(at: now)),
              startedAt.map({ $0 >= consentedAt && $0 <= now }) ?? true else { return }
        switch event {
        case .slice: if summary.platform == .iPad { summary.slice = true }
        case .localConnection: summary.localConnection = true
        case .companionConnection: summary.companionConnection = true
        case .printStarted: summary.printStarted = true
        }
    }
}

@MainActor final class StudioUsageMilestones: ObservableObject {
    static let shared: StudioUsageMilestones = {
        let files = FileManager.default
        #if targetEnvironment(simulator)
        if case .fixture(let session) = StudioUISessionAdmission.decide(environment: ProcessInfo.processInfo.environment) {
            return .init(directory: files.temporaryDirectory.appendingPathComponent("Usage-\(session.uuidString)"),
                         defaults: UserDefaults(suiteName: "StudioUsage-\(session.uuidString)")!)
        }
        #endif
        let directory = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UsageMilestones", isDirectory: true)
        return .init(directory: directory, defaults: .standard)
    }()

    @Published private(set) var enabled = false
    @Published private(set) var storageIssue: String?
    private var window: StudioUsageWindow?
    private let directory: URL
    private let defaults: UserDefaults
    private let now: () -> Date
    private let platform: @MainActor () -> StudioUsageWindow.Platform
    private let consentKey = "studio.usageMilestones.consent"
    private var file: URL { directory.appendingPathComponent("window.json") }
    var report: StudioUsageWindow.Summary? { enabled ? window?.summary : nil }

    init(directory: URL, defaults: UserDefaults, now: @escaping () -> Date = Date.init,
         platform: @escaping @MainActor () -> StudioUsageWindow.Platform = {
             UIDevice.current.userInterfaceIdiom == .phone ? .iPhone : .iPad
         }) {
        self.directory = directory
        self.defaults = defaults
        self.now = now
        self.platform = platform
        if defaults.bool(forKey: consentKey), let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode(StudioUsageWindow.self, from: data),
           saved.summary.schema == 1 {
            window = saved
            enabled = true
        }
        expireIfNeeded()
    }

    func setEnabled(_ value: Bool) {
        if value {
            guard !enabled else { return }
            let fresh = StudioUsageWindow(platform: platform(), at: now())
            guard persist(fresh) else { return }
            window = fresh
            defaults.set(true, forKey: consentKey)
            enabled = true
        } else {
            enabled = false
            defaults.removeObject(forKey: consentKey)
            window = nil
            do {
                try FileManager.default.removeItem(at: file)
                storageIssue = nil
            } catch {
                storageIssue = FileManager.default.fileExists(atPath: file.path)
                    ? "Measurement is off. Local usage data could not be erased. Try deleting it again." : nil
            }
        }
    }

    func recordActivity() { update { $0.recordActivity(at: $1) } }

    func record(_ event: StudioUsageWindow.Milestone, startedAt: Date? = nil) {
        update { $0.record(event, at: $1, startedAt: startedAt) }
    }

    private func expireIfNeeded() {
        if let window, window.ageInDays(at: now()) >= StudioUsageWindow.lifetimeDays { setEnabled(false) }
    }

    private func update(_ change: (inout StudioUsageWindow, Date) -> Void) {
        expireIfNeeded()
        guard enabled, var updated = window else { return }
        change(&updated, now())
        guard updated != window, persist(updated) else { return }
        window = updated
    }

    private func persist(_ value: StudioUsageWindow) -> Bool {
        do {
            var location = directory
            try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try location.setResourceValues(values)
            try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            storageIssue = nil
            return true
        } catch {
            storageIssue = "Usage data could not be saved."
            return false
        }
    }
}

struct StudioUsageSettingsSection: View {
    @ObservedObject private var usage = StudioUsageMilestones.shared

    var body: some View {
        Section {
            Toggle("Measure app usage", isOn: Binding(get: { usage.enabled }, set: { usage.setEnabled($0) }))
                .accessibilityIdentifier("app.settings.usage-consent")
            if usage.enabled || usage.storageIssue != nil {
                Button("Delete usage data", role: .destructive) { usage.setEnabled(false) }
                    .accessibilityIdentifier("app.settings.usage-delete")
            }
        } header: {
            StudioFormHeader("Usage measurement")
        } footer: {
            Text(usage.storageIssue ?? "Optional. Records the first successful slice, printer connections and confirmed print start, plus return visits. Data stays on this device and expires after 90 days. Turning this off deletes it.")
        }
    }
}
