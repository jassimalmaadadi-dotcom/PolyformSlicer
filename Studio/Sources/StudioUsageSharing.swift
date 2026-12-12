import CryptoKit
import Foundation
import SwiftUI

/// An independent opt-in. Never reads the legacy diagnostics window or a printer
/// log. A report is a cumulative UTC day, so a lost acknowledgement is harmless.
@MainActor final class StudioUsageSharing: ObservableObject {
    enum Event: String, Codable, Sendable {
        case sliceAttempt, sliceSuccess, usbExport, printStarted, printFailed, printUnconfirmed
        case pairAttempt, pairSuccess, pairFailure, reconnectAttempt, reconnectSuccess, reconnectFailure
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
    private struct Window: Codable, Sendable {
        let started: Date
        var installation = UUID()
        var rotated: Int
        var rows: [Snapshot] = []
        var pending: Set<Int> = []
        // Only local opaque fingerprints. Never included in Snapshot.
        var seen: [String] = []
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
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0", build: build)
    }()

    private let directory: URL
    private let endpoint: URL?
    private let platform: StudioUsageWindow.Platform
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
    var available: Bool { endpoint != nil }
    var queuedDays: Int { window?.pending.count ?? 0 }
    private var file: URL { directory.appendingPathComponent("counts.json") }
    private var consent: URL { directory.appendingPathComponent("sharing-enabled-v1") }
    private static func day(_ time: Date) -> Int { Int(floor(time.timeIntervalSince1970 / 86_400)) }

    init(directory: URL, endpoint: URL?, platform: StudioUsageWindow.Platform, version: String, build: String = "0",
         now: @escaping () -> Date = Date.init,
         send: @escaping Send = { try await UsageTransport.send(to: $0, body: $1) }) {
        self.directory = directory
        self.endpoint = endpoint
        self.platform = platform
        self.version = version
        self.release = version + "/" + build
        self.clock = now
        self.send = send
        if available, let saved = try? String(contentsOf: decision, encoding: .utf8) {
            answered = saved == "chosen" || saved == "later:" + release
        }
        if available, let marker = try? Data(contentsOf: consent), marker == Data([1]),
           let data = try? Data(contentsOf: file), data.count <= 160_000,
           let saved = try? JSONDecoder().decode(Window.self, from: data),
           saved.started <= now(), saved.rows.count <= 7, saved.seen.count <= 1024,
           saved.rows.allSatisfy({ $0.platform == platform.rawValue }) {
            window = saved
            enabled = true
            answered = true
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
        guard !enabled else { return }
        do { try rememberChoice(later: true) }
        catch {
            answered = true
            issue = "Sharing is off. Your preference could not be saved."
        }
    }

    /// File I/O is synchronous only on explicit changes in Settings. The marker
    /// is separate so a stale queue cannot reactivate sharing after revocation.
    func setEnabled(_ value: Bool) {
        guard value != enabled || (!value && issue != nil) else { return }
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
        let files = FileManager.default
        do {
            try io.sync {
                if files.fileExists(atPath: consent.path) { try files.removeItem(at: consent) }
                if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
            }
            guard available else { return }
            try rememberChoice()
            guard value else { return }
            let start = clock()
            let fresh = Window(started: start, rotated: Self.day(start))
            try JSONEncoder().encode(fresh).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try Data([1]).write(to: consent, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            window = fresh
            enabled = true
            foreground()
        } catch {
            try? files.removeItem(at: directory)
            issue = "Sharing stopped. Check device storage and try again."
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

    func printOutcome(_ event: Event, route: Route, jobKey: String, startedAt: Date) {
        guard enabled, !jobKey.isEmpty,
              event == .printStarted || event == .printFailed || event == .printUnconfirmed else { return }
        update(event, route: route, startedAt: startedAt, key: "job:" + jobKey)
    }

    private func update(_ event: Event?, route: Route?, startedAt: Date, key: String?) {
        let now = clock()
        guard var w = window, startedAt >= w.started, startedAt <= now else { return }
        let day = Self.day(now)
        if day < w.rotated { return }
        if let key {
            let digest = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
            guard !w.seen.contains(digest) else { return }
            if w.seen.count == 1024 { w.seen.removeFirst() }
            w.seen.append(digest)
        }
        if day - w.rotated >= 30 {
            w.installation = UUID()
            w.rotated = day
        }
        w.rows.removeAll { $0.day < day - 6 }
        w.pending = w.pending.filter { $0 >= day - 6 }
        if !w.rows.contains(where: { $0.day == day }) {
            w.rows.append(Snapshot(installation: w.installation.uuidString.lowercased(), day: day,
                                   platform: platform.rawValue, version: version))
            w.pending.insert(day)
        }
        if let event, let i = w.rows.firstIndex(where: { $0.day == day }) {
            guard w.rows[i].counts[event.rawValue, default: 0] < 500 else { return }
            w.rows[i].counts[event.rawValue, default: 0] += 1
            if event == .printStarted {
                w.rows[i].routes[(route ?? .unknown).rawValue, default: 0] += 1
            }
            w.pending.insert(day)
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
            window?.pending.remove(day)
            window?.rows.removeAll { $0.day == day }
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
        if sharing.available {
            Section {
                Toggle("Share usage with Polyform", isOn: Binding(
                    get: { sharing.enabled },
                    set: { if $0 { confirm = true } else { sharing.setEnabled(false) } }
                ))
                .accessibilityIdentifier("app.settings.usage-sharing")
                .sheet(isPresented: $confirm) {
                    StudioUsageChoice(sharing: sharing) { confirm = false }
                }
                if let message = sharing.issue {
                    Text(message).accessibilityIdentifier("app.settings.sharing-issue")
                } else if sharing.enabled {
                    Text(sharing.hasSent ? "Daily counts sent" : "Sharing is on")
                        .accessibilityIdentifier("app.settings.sharing-state")
                }
            } header: {
                StudioFormHeader("Help improve Polyform Slicer")
            } footer: {
                Text("Optional. Only new activity is shared. The service provider can see your network address. Switch off to stop sending and erase queued counts. Reports cover 30 UTC days. Cleanup can take longer and providers may retain backups.")
            }
        }
    }
}

/// Only the Projects landing page and the phone's idle Printer tab may invite.
/// The actual view controller check also covers system pickers, popovers and
/// setup sheets owned by descendants. Do not compete with protected work.
struct StudioUsageInvitation: ViewModifier {
    let ready: Bool
    let controller: StudioControllerStore
    let additionalCheck: @MainActor () -> Bool
    @Environment(\.scenePhase) private var phase
    @Environment(\.studioPrinterFleet) private var fleet
    @ObservedObject private var sharing = StudioUsageSharing.shared
    @State private var presented = false

    private var eligible: Bool {
        ready && phase == .active && sharing.available && !sharing.answered && !sharing.enabled
    }

    private var idle: Bool {
        guard let fleet, additionalCheck(), !StudioPrintSendActivity.shared.isSending,
              !controller.isBusy, controller.bridgePrintBlockingJob == nil else { return false }
        switch controller.printState {
        case .checking, .submitting, .queued, .dispatching, .uncertain, .taskStarted, .preparing, .paused: return false
        default: break
        }
        return fleet.members.allSatisfy { member in
            let printer = member.store
            guard !printer.showsConnection, !printer.isBusy else { return false }
            if let report = printer.displaySnapshot {
                return !StudioDevicePresentation.isActiveJob(report)
            }
            return true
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

    func body(content: Content) -> some View {
        content
            .task(id: eligible) {
                guard eligible else { presented = false; return }
                // Require several quiet seconds after launch or leaving setup.
                var settled = 0
                while !Task.isCancelled && eligible {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard !Task.isCancelled else { return }
                    if presented {
                        if !idle { presented = false; settled = 0 }
                    } else {
                        settled = idle && unobstructed ? settled + 1 : 0
                        if settled >= 5 { presented = true }
                    }
                }
            }
            .sheet(isPresented: $presented) {
                StudioUsageChoice(sharing: sharing) { presented = false }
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
                Text("Daily counts also cover app use, file saves, connection attempts and errors. Polyform receives your device type, app version and a random installation code that changes every 30 days. Reports cover 30 UTC days. Backups can last longer. The service provider sees your network address.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
