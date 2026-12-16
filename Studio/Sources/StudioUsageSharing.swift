import CryptoKit
import Foundation
import SwiftUI

/// The only usage opt-in. Never reads the legacy diagnostics window or a printer
/// log. A report is a cumulative UTC day, so a lost acknowledgement is harmless.
@MainActor final class StudioUsageSharing: ObservableObject {
    enum Platform: String, Sendable { case iPad = "ipad", iPhone = "iphone" }
    enum Event: String, Codable, Sendable {
        case sliceAttempt, sliceSuccess, usbExport, printStarted, printFailed, printUnconfirmed
        case pairAttempt, pairSuccess, pairFailure, reconnectAttempt, reconnectSuccess, reconnectFailure
    }
    enum PrintMetric: String, Codable, Sendable {
        case printAttempt, printUploaded, printAccepted
        case printPreflightFailed, printTransferFailed, printCommandFailed, printPrinterFailed
        case printPaused, printConnectionLost, printTimeout, printRecovered
    }
    enum Route: String, Codable, Sendable { case direct, local, relay, unknown }
    struct Snapshot: Codable, Equatable, Sendable {
        var schema = 1
        let installation: String
        let day: Int
        let platform: String
        let version: String
        var counts: [String: Int] = [:]
        var routes: [String: Int] = [:]
    }
    // One local fingerprint covers all stages of a job. Only an unconfirmed
    // outcome keeps its route, so a later start can amend the original day.
    private struct PrintProgress: Codable, Sendable {
        var day: Int
        var attempted = false
        var uploaded = false
        var accepted = false
        var outcome = false
        var route: Route?
    }
    private struct Window: Codable, Sendable {
        static let fingerprintLimit = 1024
        let started: Date
        var installation = UUID()
        var rotated: Int
        var rows: [Snapshot] = []
        var pending: Set<Int> = []
        // Only local opaque fingerprints. Never included in Snapshot.
        var seen: [String] = []
        var prints: [String: PrintProgress]? // Absent in older counts files.
        var fingerprintCount: Int { seen.count + (prints?.count ?? 0) }

        mutating func expire(before oldest: Int) {
            guard rows.contains(where: { $0.day < oldest }) else { return }
            rows.removeAll { $0.day < oldest }
            pending = pending.filter { $0 >= oldest }
            prints = prints?.filter { $0.value.day >= oldest }
        }
    }
    typealias Send = @Sendable (URL, Data) async throws -> Int

    static let shared: StudioUsageSharing = {
        let files = FileManager.default
        var directory = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UsageSharingV1", isDirectory: true)
        var endpoint: URL?
        var build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        #if targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        if case .fixture(let token) = StudioUISessionAdmission.decide(environment: env) {
            directory = files.temporaryDirectory.appendingPathComponent("ShareTest-" + token.uuidString)
            if let fixtureBuild = env["STUDIO_USAGE_FIXTURE_BUILD"] { build = fixtureBuild }
            if let port = env["STUDIO_USAGE_TEST_PORT"].flatMap(UInt16.init), port > 1023 {
                endpoint = URL(string: "http://127.0.0.1:\(port)/api/slicer/usage")
            }
        }
        #else
        if Bundle.main.object(forInfoDictionaryKey: "StudioUsageSharingMode") as? String == "production" {
            endpoint = URL(string: "https://polyform.qa/api/slicer/usage")
        }
        #endif
        return StudioUsageSharing(directory: directory, endpoint: endpoint,
            platform: UIDevice.current.userInterfaceIdiom == .phone ? .iPhone : .iPad,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0",
            build: build, preferences: .application)
    }()

    private let directory: URL
    private let endpoint: URL?
    private let platform: Platform
    private let preferences: StudioUsagePreferences?
    private let version: String
    // Build number is local only. Never use it to expire or reset accepted consent.
    private let release: String
    private let clock: () -> Date
    private let send: Send
    private let io = DispatchQueue(label: "studio.usage.writer", qos: .utility)
    private var window: Window?
    private var generation = UUID()
    private var delivery: Task<Void, Never>?
    private var persistence: Task<Void, Never>?
    private var delay = 0
    @Published private(set) var enabled = false
    @Published private(set) var answered = false
    private var decision: URL { directory.appendingPathComponent("invitation-answered-v1") }
    @Published private(set) var issue: String?
    @Published private(set) var hasSent = false
    @Published private(set) var legacyRemovalPending = false
    @Published private(set) var removalPending = false
    var available: Bool { endpoint != nil }
    var queuedDays: Int { window?.pending.count ?? 0 }
    private var file: URL { directory.appendingPathComponent("counts.json") }
    private var consent: URL { directory.appendingPathComponent("sharing-enabled-v1") }
    private static func day(_ time: Date) -> Int { Int(floor(time.timeIntervalSince1970 / 86_400)) }

    init(directory: URL, endpoint: URL?, platform: Platform, version: String, build: String = "0",
         preferences: StudioUsagePreferences? = nil, now: @escaping () -> Date = Date.init,
         send: @escaping Send = { try await UsageTransport.send(to: $0, body: $1) }) {
        self.directory = directory
        self.endpoint = endpoint
        self.platform = platform
        self.version = version
        self.release = version + "/" + build
        self.clock = now
        self.send = send
        self.preferences = preferences
        eraseLegacyUsage()
        if preferences?.revocationPending == true {
            removalPending = true
            setEnabled(false)
            return
        }
        guard available else { return }
        let choice = try? String(contentsOf: decision, encoding: .utf8)
        answered = choice == "chosen" || choice == "later:" + release
        if choice == "chosen", let marker = try? Data(contentsOf: consent), marker == Data([1]),
           let data = try? Data(contentsOf: file), data.count <= 160_000,
           var saved = try? JSONDecoder().decode(Window.self, from: data),
           saved.started <= now(), saved.rows.count <= 7, saved.fingerprintCount <= Window.fingerprintLimit,
           saved.rows.allSatisfy({ $0.platform == platform.rawValue }) {
            saved.expire(before: Self.day(now()) - 6)
            window = saved
            enabled = true
        }
    }

    func eraseLegacyUsage() {
        do {
            try preferences?.eraseLegacyUsage()
            legacyRemovalPending = false
        } catch {
            legacyRemovalPending = true
        }
    }

    private func rememberChoice(later: Bool = false) throws {
        // An answer is a local preference, with no event, timestamp or identifier.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var folder = directory
        var settings = URLResourceValues()
        settings.isExcludedFromBackup = true
        try folder.setResourceValues(settings)
        // Explicit Settings opt-out is durable. Only Not Now is per release.
        let preference = later ? "later:" + release : "chosen"
        try Data(preference.utf8).write(to: decision, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        answered = true
    }

    func decline() {
        // Canceling a later Settings confirmation must not undo a durable Off.
        guard !enabled, !answered else { return }
        do { try rememberChoice(later: true) }
        catch {
            answered = true
            issue = "Sharing is off. Your preference could not be saved."
        }
    }

    /// Serialize removal with the writer so a delayed save cannot restore
    /// revoked data. Only a new, explicit choice creates the consent marker.
    func setEnabled(_ value: Bool) {
        guard !value || available, value != enabled || (!value && removalPending) else { return }
        generation = UUID()
        delivery?.cancel()
        delivery = nil
        persistence?.cancel()
        persistence = nil
        window = nil
        enabled = false
        hasSent = false
        issue = nil
        delay = 0
        if !value {
            preferences?.revocationPending = true
            answered = true
        }
        do {
            try io.sync {
                try StudioUsagePreferences.eraseFile(consent)
                try StudioUsagePreferences.eraseFile(file)
            }
            try rememberChoice()
            removalPending = false
            preferences?.revocationPending = false
            guard value else { return }
            let start = clock()
            let fresh = Window(started: start, rotated: Self.day(start))
            try JSONEncoder().encode(fresh).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try Data([1]).write(to: consent, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            window = fresh
            enabled = true
            foreground()
        } catch {
            // Failure before saving a decision is still an answer this session.
            // Leave sharing off and let the user retry in Settings.
            answered = true
            removalPending = true
            preferences?.revocationPending = true
            issue = "Sharing is off. Check device storage and try again."
        }
    }

    func foreground() {
        guard enabled else { return }
        update(nil, route: nil, startedAt: clock(), key: nil)
    }

    func record(_ event: Event, startedAt: Date, key: String? = nil) {
        guard enabled else { return }
        switch event {
        case .printStarted, .printFailed, .printUnconfirmed: return // Must use the correlated outcome path.
        case .sliceAttempt, .sliceSuccess, .usbExport: guard platform == .iPad else { return }
        default: break
        }
        update(event, route: nil, startedAt: startedAt, key: key.map { event.rawValue + ":" + $0 })
    }

    func printMilestone(_ metric: PrintMetric, jobKey: String, startedAt: Date) {
        guard enabled, !jobKey.isEmpty,
              metric == .printAttempt || metric == .printUploaded || metric == .printAccepted else { return }
        update(nil, route: nil, startedAt: startedAt, key: "job:" + jobKey, metric: metric)
    }

    func printOutcome(_ event: Event, route: Route, jobKey: String, startedAt: Date) {
        printOutcome(event, route: route, jobKey: jobKey, startedAt: startedAt, reason: nil)
    }

    func printOutcome(_ event: Event, route: Route, jobKey: String, startedAt: Date, reason: PrintMetric?) {
        guard enabled, !jobKey.isEmpty,
              event == .printStarted || event == .printFailed || event == .printUnconfirmed else { return }
        let metric: PrintMetric?
        switch (event, reason) {
        case (.printFailed, .printPreflightFailed), (.printFailed, .printTransferFailed),
             (.printFailed, .printCommandFailed), (.printFailed, .printPrinterFailed),
             (.printUnconfirmed, .printPaused), (.printUnconfirmed, .printConnectionLost),
             (.printUnconfirmed, .printTimeout):
            metric = reason
        default: metric = nil
        }
        update(event, route: route, startedAt: startedAt, key: "job:" + jobKey, metric: metric)
    }

    func recoverPrintStart(jobKey: String, startedAt: Date) {
        guard enabled, !jobKey.isEmpty else { return }
        update(.printStarted, route: nil, startedAt: startedAt, key: "job:" + jobKey, metric: .printRecovered)
    }

    private func update(_ event: Event?, route: Route?, startedAt: Date, key: String?, metric: PrintMetric? = nil) {
        let now = clock()
        guard var w = window, startedAt >= w.started, startedAt <= now else { return }
        let day = Self.day(now)
        if day < w.rotated { return }
        w.expire(before: day - 6)
        var target = day
        var startRoute = route
        if let key {
            let digest = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
            // Older versions used the same job digest for the first outcome.
            guard !w.seen.contains(digest) else { return }
            let existing = w.prints?[digest]
            // Never evict a print while its report is eligible for correction,
            // or count a new keyed event without room to remember it.
            if existing == nil && w.fingerprintCount == Window.fingerprintLimit {
                guard !w.seen.isEmpty else {
                    issue = "The local usage limit was reached. Some activity couldn’t be counted."
                    return
                }
                w.seen.removeFirst()
            }
            if route != nil || metric != nil {
                guard existing != nil || Self.day(startedAt) >= day - 6 else { return }
                var job = existing ?? PrintProgress(day: day)
                switch metric {
                case .printAttempt:
                    guard !job.attempted else { return }
                    job.attempted = true
                case .printUploaded:
                    guard !job.uploaded else { return }
                    job.uploaded = true
                case .printAccepted:
                    guard !job.accepted else { return }
                    job.accepted = true
                case .printRecovered:
                    guard job.outcome, let original = job.route, job.day <= day,
                          let row = w.rows.first(where: { $0.day == job.day }),
                          row.counts[PrintMetric.printRecovered.rawValue, default: 0] <
                            row.counts[Event.printUnconfirmed.rawValue, default: 0] else { return }
                    target = job.day
                    startRoute = original
                    job.route = nil
                default:
                    guard !job.outcome else { return }
                    job.outcome = true
                    job.day = day
                    if event == .printUnconfirmed { job.route = route }
                }
                if w.prints == nil { w.prints = [:] }
                w.prints?[digest] = job
            } else {
                w.seen.append(digest)
            }
        }
        if day - w.rotated >= 30 {
            w.installation = UUID()
            w.rotated = day
        }
        if !w.rows.contains(where: { $0.day == target }) {
            w.rows.append(Snapshot(installation: w.installation.uuidString.lowercased(), day: target,
                                   platform: platform.rawValue, version: version))
            w.pending.insert(target)
        }
        if (event != nil || metric != nil), let i = w.rows.firstIndex(where: { $0.day == target }) {
            for name in [event?.rawValue, metric?.rawValue].compactMap({ $0 }) {
                guard w.rows[i].counts[name, default: 0] < 500 else {
                    issue = "The daily usage limit was reached. Some activity couldn’t be counted."
                    return
                }
                w.rows[i].counts[name, default: 0] += 1
            }
            if metric != nil { w.rows[i].schema = 2 }
            if event == .printStarted {
                w.rows[i].routes[(startRoute ?? .unknown).rawValue, default: 0] += 1
            }
            w.pending.insert(target)
        }
        window = w
        persistLater()
        schedule()
    }

    private func persistLater() {
        guard persistence == nil else { return }
        persistence = Task { [weak self, generation] in
            guard let self, generation == self.generation, let state = self.window else { return }
            self.persistence = nil
            self.io.async { [weak self, file = self.file] in
                do {
                    try JSONEncoder().encode(state).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch {
                    Task { @MainActor in
                        guard let self, generation == self.generation else { return }
                        self.setEnabled(false)
                        self.issue = "Sharing stopped because usage counts could not be saved."
                    }
                }
            }
        }
    }

    private func schedule() {
        guard enabled, delivery == nil, queuedDays > 0 else { return }
        let seconds = delay == 0 ? 2 : delay
        delivery = Task(priority: .utility) { [weak self, generation] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.generation == generation else { return }
            await self.flush()
            guard self.generation == generation else { return }
            self.delivery = nil
            self.schedule()
        }
    }

    /// A single in-flight report. If events arrived during delivery, the newer
    /// version remains queued. Revocation invalidates even a delayed response.
    func flush() async {
        guard let endpoint, let state = window, let day = state.pending.min(),
              let report = state.rows.first(where: { $0.day == day }) else { return }
        let epoch = generation
        let current = Self.day(clock())
        if day < current - 6 {
            window?.expire(before: current - 6)
            persistLater()
            return
        }
        guard day <= current, !Task.isCancelled else { delay = 60; return }
        do {
            let status = try await send(endpoint, JSONEncoder().encode(report))
            guard generation == epoch, enabled else { return }
            guard status == 204 else { throw URLError(.badServerResponse) }
            if window?.rows.contains(report) == true { window?.pending.remove(day) }
            delay = 0
            hasSent = true
            issue = nil
            persistLater()
        } catch {
            guard generation == epoch, enabled else { return }
            delay = min(3600, max(60, delay * 2))
            issue = "Waiting to send. Counts retry automatically for up to seven days."
        }
    }
}

private final class UsageTransport: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func send(to endpoint: URL, body: Data) async throws -> Int {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: UsageTransport(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("PolyformSlicer", forHTTPHeaderField: "User-Agent")
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        request.httpBody = body
        try Task.checkCancellation()
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }
}

struct StudioUsageSharingSection: View {
    @ObservedObject private var sharing = StudioUsageSharing.shared
    @State private var confirm = false

    var body: some View {
        if sharing.available || sharing.legacyRemovalPending || sharing.removalPending {
            Section {
                if sharing.available {
                    Toggle("Share Analytics", isOn: Binding(
                        get: { sharing.enabled },
                        set: { if $0 { confirm = true } else { sharing.setEnabled(false) } }
                    ))
                    .accessibilityIdentifier("app.settings.usage-sharing")
                    .sheet(isPresented: $confirm) {
                        StudioUsageChoice(sharing: sharing) { confirm = false }
                    }
                }
                if let message = sharing.issue {
                    Text(message).accessibilityIdentifier("app.settings.sharing-issue")
                } else if sharing.enabled {
                    Text(sharing.hasSent ? "Daily counts sent" : "Sharing is on")
                        .accessibilityIdentifier("app.settings.sharing-state")
                }
                if sharing.removalPending {
                    Button("Retry deleting unsent counts") { sharing.setEnabled(false) }
                        .accessibilityIdentifier("app.settings.sharing-retry-delete")
                }
                if sharing.legacyRemovalPending {
                    Text("The old on-device usage record couldn’t be deleted. It won’t be shared.")
                    Button("Retry deleting old record") { sharing.eraseLegacyUsage() }
                        .accessibilityIdentifier("app.settings.legacy-retry-delete")
                }
            } header: {
                StudioFormHeader("Help improve Polyform Slicer")
            } footer: {
                if sharing.available {
                    Text("Share daily counts of app use, slicing, print attempts, uploads, accepted requests, confirmed starts and types of errors. Models, print files and job IDs stay private. Turning this off deletes unsent counts.")
                        .accessibilityIdentifier("app.settings.sharing-explanation")
                }
            }
        }
    }
}

/// One sheet owns the next safe pause. Sharing keeps its original landing
/// screens and priority. Only the informational reminder can use Prepare.
/// The actual view controller check also covers system pickers, popovers and
/// setup sheets owned by descendants. Do not compete with protected work.
struct StudioUsageInvitation: ViewModifier {
    let ready: Bool
    var allowsSharing = true
    var reminderOnly = false
    @ObservedObject var workingState = StudioWorkingState()
    @Environment(\.scenePhase) private var phase
    @Environment(\.studioPrinterFleet) private var fleet
    @ObservedObject private var sharing = StudioUsageSharing.shared
    @State private var presented: Prompt?
    @State private var verifiedUpdate: StudioCompanionInvitation?
    #if targetEnvironment(simulator)
    @State private var installerResult: String?
    #endif

    enum Prompt: Identifiable {
        case sharing, reminder(StudioCompanionReminder)
        var mode: Mode {
            switch self {
            case .sharing: return .sharing
            case .reminder: return .companion
            }
        }
        func canRemain(in active: Mode?) -> Bool {
            if case .reminder = self, active == .prepare { return true }
            return mode == active
        }
        var id: String {
            switch self {
            case .sharing: return "sharing"
            case .reminder: return "companion-reminder"
            }
        }
    }

    enum Mode { case sharing, companion, prepare }
    private var mode: Mode? {
        guard ready, !workingState.working, phase == .active else { return nil }
        if allowsSharing && sharing.available && !sharing.answered && !sharing.enabled { return .sharing }
        return reminderOnly ? .prepare : .companion
    }

    private func idle(forReminder reminder: StudioCompanionReminder? = nil) -> Bool {
        guard let fleet, let ledger = fleet.recoveryPrinter, ledger.blockingJob == nil,
              !StudioPrintSendActivity.shared.isSending else { return false }
        return fleet.members.allSatisfy { member in
            let printer = member.store
            guard !printer.showsConnection, printer.canYieldAutomaticRoute,
                  printer.connectionResetWork() == nil, let link = fleet.controller(for: member),
                  !link.bridgePrintBlocks, link.status?.lan_print?.blocks != true else { return false }
            if reminder != nil {
                // Consent goes first. Neither informational sheet needs a
                // route change, and resolved history must not strand both.
                // The reset fence omits uncertain storage jobs, so check here.
                guard StudioStorageStore.shared.printJob?.blocks != true,
                      StudioCompanionReminder.allowsReminder(printer: printer, link: link) else { return false }
            } else {
                // Preserve the full route fence for the installer and
                // ordinary consent without a pending Companion reminder.
                guard !printer.isBusy, !link.blocksUsageInvitation else { return false }
                // Only a consent sheet already on screen may stay through
                // routine reads. The FYI itself does not close the route fence.
                guard presented?.mode == .sharing || printer.automaticRouteChangeAllowed() else { return false }
                switch link.printState {
                case .checking, .submitting, .queued, .dispatching, .uncertain, .taskStarted, .preparing, .paused: return false
                default: break
                }
            }
            if reminder != nil || mode == .companion || mode == .prepare {
                let inlineVideo = reminder != nil && StudioCompanionReminder.inlineCameraCanContinue(printer: printer, link: link)
                guard !printer.setupRecoveryRequired, !link.setupRecoveryRequired,
                      !link.printReviewHasFreshDeclaredContext,
                      inlineVideo || link.camera.phase == .stopped || link.camera.phase == .unavailable else { return false }
            }
            if case .string(let phase)? = link.currentObservedPrint?.observation["phase"],
               ["preparing", "printing", "paused"].contains(phase) { return false }
            if let task = link.currentControlTask, ["PREPARE", "RUNNING", "PAUSE"].contains(task.state) { return false }
            if let report = printer.printReviewSnapshot ?? printer.displaySnapshot,
               StudioDevicePresentation.isActiveJob(report) { return false }
            return reminder?.hasUnresolvedActivity(member, link: link) != true
        }
    }

    private var unobstructed: Bool {
        let active = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        guard active.count == 1, let window = active.first?.keyWindow, window.windowLevel == .normal,
              let root = window.rootViewController, root.presentedViewController == nil,
              root.transitionCoordinator == nil else { return false }
        return true
    }

    private func observeReminder(_ reminder: StudioCompanionReminder) async {
        guard reminder.pending else { return }
        // Let initial reconnects, file handoff, setup and consent dismissal settle.
        while !Task.isCancelled && Prompt.reminder(reminder).canRemain(in: mode) && reminder.pending {
            if presented != nil {
                if !idle(forReminder: reminder) { presented = nil }
                if let verifiedUpdate, installerCandidate != verifiedUpdate { self.verifiedUpdate = nil }
            } else if idle(forReminder: reminder) && unobstructed {
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
                guard !Task.isCancelled, Prompt.reminder(reminder).canRemain(in: mode), reminder.pending, presented == nil,
                      idle(forReminder: reminder), unobstructed else { continue }
                verifiedUpdate = nil
                #if targetEnvironment(simulator)
                installerResult = nil
                #endif
                presented = .reminder(reminder)
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
    }

    /// Only the optional, host-specific claim requires a signed offer. The
    /// reminder and official download page work even without a connection.
    private var installerCandidate: StudioCompanionInvitation? {
        guard case .reminder = presented, mode == .companion, let fleet, idle() else { return nil }
        return StudioCompanionInvitation.current(in: fleet)
    }

    private func checkInstaller() async {
        let candidate = installerCandidate
        let available = await candidate?.downloadAvailable() == true
        guard !Task.isCancelled, candidate == installerCandidate else { return }
        if available { verifiedUpdate = candidate }
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] == "companion-invitation" {
            installerResult = candidate == nil ? "ineligible" : (available ? "verified" : "unavailable")
        }
        #endif
    }

    func body(content: Content) -> some View {
        content
            .task(id: mode) {
                guard !Task.isCancelled else { return }
                if presented?.canRemain(in: mode) == false { presented = nil }
                let reminder = fleet.flatMap { StudioCompanionReminder.forLaunch(in: $0) }
                guard let mode else { return }
                if mode == .companion || mode == .prepare {
                    if let reminder { await observeReminder(reminder) }
                    return
                }
                // Check on the first active turn. Timers only retry a blocked
                // presentation or withdraw a sheet when protected work begins.
                let activity = reminder?.pending == true ? reminder : nil
                while !Task.isCancelled && self.mode == .sharing {
                    if presented != nil {
                        if !idle(forReminder: activity) { presented = nil }
                    } else if idle(forReminder: activity) && unobstructed {
                        presented = .sharing
                    }
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                }
            }
            .sheet(item: $presented) { item in
                switch item {
                case .sharing:
                    StudioUsageChoice(sharing: sharing) { presented = nil }
                case .reminder(let reminder):
                    StudioCompanionReminderView(verifiedUpdate: verifiedUpdate?.platform) {
                        reminder.acknowledge()
                        presented = nil
                    }
                    .task { await checkInstaller() }
                    #if targetEnvironment(simulator)
                    .overlay(alignment: .topLeading) {
                        if let installerResult {
                            Text("Installer check").font(.system(size: 2)).opacity(0.02).allowsHitTesting(false)
                                .accessibilityIdentifier("companion.reminder.check")
                                .accessibilityValue(installerResult)
                        }
                    }
                    #endif
                }
            }
    }
}

private struct StudioUsageChoice: View {
    @ObservedObject var sharing: StudioUsageSharing
    let close: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private func choice(_ label: String, id: String, accept: Bool) -> some View {
        Button {
            if accept { sharing.setEnabled(true) } else { sharing.decline() }
            close()
        } label: {
            // Size both choices to the taller label at the current width.
            // Only the requested action participates in accessibility.
            ZStack {
                Text(accept ? "Not Now" : "Share Analytics").hidden().accessibilityHidden(true)
                Text(label)
            }
                .font(.headline).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 48)
                .padding(.vertical, 4)
                .foregroundStyle(.primary)
                .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 16))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier(id)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "chart.bar.fill").font(.title).foregroundStyle(StudioColor.accentText)
                    .accessibilityHidden(true)
                Text("Help me improve Polyform Slicer").font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("usage.invitation.title")
                Text("I built Polyform Slicer, and sharing basic usage stats helps me see what’s working and what needs fixing. That includes slice activity, confirmed print starts, and whether a print was started locally or remotely. Your models and print files aren’t shared. It’s optional, and you can change your choice in Settings.")
                    .font(.body).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("usage.invitation.message")
                Text("Daily counts also cover app use, exports, pairing, print attempts, uploads, accepted requests, late confirmations and types of errors. Job IDs stay private. Polyform receives your device type, app version and a random code that changes every 30 days.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("usage.invitation.details")
                StudioPrivacyPolicyLink()
                VStack(spacing: 12) {
                    choice("Share Analytics", id: "usage.invitation.accept", accept: true)
                    choice("Not Now", id: "usage.invitation.decline", accept: false)
                }
            }
            .frame(maxWidth: 500, alignment: .leading)
            .padding(24).frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("usage.invitation.scroll")
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(650), .large])
        .presentationBackground(Color(uiColor: .systemBackground))
        .interactiveDismissDisabled()
    }
}
