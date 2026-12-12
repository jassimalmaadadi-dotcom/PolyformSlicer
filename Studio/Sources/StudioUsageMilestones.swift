import Foundation
import SwiftUI

/// Local consent only. A simulator sharing trial must create a separate window.
struct StudioUsageWindow: Codable, Equatable {
    enum Platform: String, Codable { case iPad = "ipad", iPhone = "iphone" }
    enum Milestone { case sliceAttempt, slice, localConnection, computerConnection, companionConnection, printAttempt, printStarted }
    static let lifetimeDays = 90

    let consentedAt: Date
    private(set) var summary: Summary

    struct Summary: Codable, Equatable {
        var schema: Int
        let receipt: UUID
        let platform: Platform
        let cohortDay: Int
        // Absent on old, local-only consent. These stay absent until a new opt-in.
        var sliceAttempt: Bool?
        var computerConnection: Bool?
        var printAttempt: Bool?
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
        summary = .init(schema: 2, receipt: UUID(), platform: platform, cohortDay: Self.day(now),
                        sliceAttempt: false, computerConnection: false, printAttempt: false)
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
        case .sliceAttempt:
            if summary.schema == 2, summary.platform == .iPad { summary.sliceAttempt = true }
        case .slice:
            if summary.platform == .iPad {
                summary.slice = true
                if summary.schema == 2 { summary.sliceAttempt = true }
            }
        case .computerConnection:
            if summary.schema == 2 { summary.computerConnection = true }
        case .printAttempt:
            if summary.schema == 2 { summary.printAttempt = true }
        case .localConnection: summary.localConnection = true
        case .companionConnection: summary.companionConnection = true
        case .printStarted:
            summary.printStarted = true
            if summary.schema == 2 { summary.printAttempt = true }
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
    @Published private var window: StudioUsageWindow?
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
           [1, 2].contains(saved.summary.schema) {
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

    private func milestone(_ label: String, _ reached: Bool) -> some View {
        LabeledContent(label, value: reached ? "Yes" : "Not recorded")
    }

    var body: some View {
        Section {
            Toggle("Measure usage on this device", isOn: Binding(get: { usage.enabled }, set: { usage.setEnabled($0) }))
                .accessibilityIdentifier("app.settings.usage-consent")
            if let report = usage.report {
                DisclosureGroup("On this device") {
                    if report.platform == .iPad {
                        if let attempt = report.sliceAttempt { milestone("Slice requested", attempt) }
                        milestone("Slice completed", report.slice)
                    }
                    milestone("Local printer connected", report.localConnection)
                    if let connected = report.computerConnection {
                        milestone("Computer connected", connected)
                        milestone("Away printer connected", report.companionConnection)
                    } else {
                        milestone("Companion connected", report.companionConnection)
                    }
                    if let attempt = report.printAttempt { milestone("Print submitted", attempt) }
                    milestone("Print running confirmed", report.printStarted)
                    milestone("Returned on another day", report.repeatUse)
                    milestone("Returned on day 7", report.active7)
                    milestone("Returned on day 30", report.active30)
                }.accessibilityIdentifier("app.settings.usage-report")
            }
            if usage.enabled || usage.storageIssue != nil {
                Button("Delete on-device record", role: .destructive) { usage.setEnabled(false) }
                    .accessibilityIdentifier("app.settings.usage-delete")
            }
        } header: {
            StudioFormHeader("On-device measurement")
        } footer: {
            Text(usage.storageIssue ?? "Optional. Records whether you try and complete a slice on iPad, connect, submit a print, confirm it running or return another day. No files, printer details or uploads. This record stays on this device for 90 days. Turning this off deletes it.")
        }
    }
}

#if targetEnvironment(simulator)
/// Offline contract exercise only. No HTTP client, persisted queue or production entry point.
/// A trial can only start empty. There is no initializer accepting the device-local report.
struct StudioUsageSharingTrial {
    private var window: StudioUsageWindow?
    private var deletion: UUID?

    mutating func optIn(platform: StudioUsageWindow.Platform, now: Date) {
        guard window == nil, deletion == nil else { return }
        window = StudioUsageWindow(platform: platform, at: now)
    }

    mutating func record(_ event: StudioUsageWindow.Milestone, startedAt: Date, now: Date) {
        window?.record(event, at: now, startedAt: startedAt)
    }

    mutating func foreground(now: Date) { window?.recordActivity(at: now) }

    func payload(now: Date) throws -> Data? {
        guard let window, now >= window.consentedAt,
              (0..<StudioUsageWindow.lifetimeDays).contains(window.ageInDays(at: now)) else { return nil }
        var report = window.summary
        report.schema = 3 // Distinct from both on-device schemas.
        return try JSONEncoder().encode(report)
    }

    mutating func optOut() {
        if let window { deletion = window.summary.receipt }
        window = nil
    }

    var deleteRequest: [String: String]? { deletion.map { ["receipt": $0.uuidString] } }

    mutating func deleted(receipt: UUID) {
        if deletion == receipt { deletion = nil }
    }
}
#endif
