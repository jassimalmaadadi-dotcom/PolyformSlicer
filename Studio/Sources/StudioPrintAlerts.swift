import Combine
import SwiftUI
import UserNotifications

/// What a print did, read from two printer reports in a row
/// (docs/specs/notifications-live-activity.md §4.1).
enum StudioPrintEvent: Equatable, Sendable {
    case finished
    case failed(error: String?)
    case paused(reason: String?)
    case runout
    /// A new printer notice (HMS) at fatal, serious or common level.
    case attention(StudioPrinterHMS)
}

/// Finds the moments worth an alert. Pure: two reports in, events out.
/// Finished and failed fire once per print, and only for a print Studio saw
/// running or paused, so an old result read after reconnecting is never
/// announced. Pauses and notices fire on the change itself, never for a
/// report that repeats the last one.
struct StudioPrintEventDetector: Equatable, Sendable {
    /// Prints seen running, paused or preparing (newest last).
    private(set) var active: [String] = []
    /// Prints whose result was announced (newest last).
    private(set) var announced: [String] = []
    private static let memory = 16

    init(active: [String] = [], announced: [String] = []) {
        self.active = Array(active.suffix(Self.memory)); self.announced = Array(announced.suffix(Self.memory))
    }

    /// The print's identity: its file and name. Nil when the printer reports neither.
    static func fingerprint(_ snapshot: StudioPrinterSnapshot) -> String? {
        let parts = [snapshot.gcodeFile, snapshot.jobName].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "|")
    }

    mutating func consume(_ previous: StudioPrinterSnapshot?, _ current: StudioPrinterSnapshot) -> [StudioPrintEvent] {
        var events: [StudioPrintEvent] = []
        let state = current.state?.uppercased() ?? ""
        if let job = Self.fingerprint(current) {
            let same = previous.flatMap(Self.fingerprint) == job
            let before = same ? previous?.state?.uppercased() ?? "" : ""
            if ["RUNNING", "PAUSE", "PREPARE"].contains(state), !active.contains(job) {
                active.append(job); active = Array(active.suffix(Self.memory))
            }
            if active.contains(job), !announced.contains(job), state == "FINISH" || state == "FAILED" {
                announced.append(job); announced = Array(announced.suffix(Self.memory))
                if state == "FINISH" {
                    events.append(.finished)
                } else {
                    let code = current.printError.flatMap { $0 == 0 ? nil : StudioPrinterSnapshot.errorText($0) }
                    events.append(.failed(error: code))
                }
            }
            if state == "PAUSE" {
                let runout = current.stage == 6, wasRunout = same && previous?.stage == 6
                if runout && !wasRunout { events.append(.runout) }
                else if !runout && before == "RUNNING" { events.append(.paused(reason: current.stage.flatMap(StudioPrinterStage.name))) }
            }
        }
        // Notices new since the last report; the first report after connecting
        // only sets the baseline.
        if let previous {
            let old = Set(previous.hms.map(\.longCode))
            for entry in current.hms where !entry.isHiddenFromAlerts
                && !old.contains(entry.longCode) && (1...3).contains(entry.severity.rawValue) {
                events.append(.attention(entry))
            }
        }
        return events
    }
}

/// An alert's words. No serial, address, access code or certificate data,
/// and the print's name only when the owner allows it.
struct StudioPrintAlertContent: Equatable, Sendable {
    let title: String
    let body: String

    /// Resolve only for the printer which produced the event, including fleet members.
    static func visible(_ event: StudioPrintEvent, snapshot: StudioPrinterSnapshot, job: String?,
                        dictionary: StudioHMSDictionary) -> Self? {
        var notice: String?
        if case .attention(let entry) = event {
            switch dictionary.lookup(hms: entry) {
            case .internalCode: return nil
            case .text(let text): notice = text
            case .unknown, .unavailable: break
            }
        } else if case .failed = event, dictionary.isPrintCancellation(snapshot.printError) {
            return .init(title: "Print cancelled", body: (job.flatMap { $0.isEmpty ? nil : $0 } ?? "Your print") + " was cancelled.")
        }
        return make(event, job: job, printer: snapshot.printerName, notice: notice)
    }

    static func make(_ event: StudioPrintEvent, job: String?, printer: String?, notice: String? = nil) -> StudioPrintAlertContent {
        let print = job.flatMap { $0.isEmpty ? nil : $0 } ?? "Your print"
        let on = printer.flatMap { $0.isEmpty ? nil : " on " + $0 } ?? ""
        switch event {
        case .finished:
            return .init(title: "Print finished", body: "\(print) finished\(on).")
        case .failed(let error):
            return .init(title: "Print failed", body: "\(print) stopped" + (error.map { " with error \($0)" } ?? "") + ". Open Polyform Slicer for details.")
        case .paused(let reason):
            return .init(title: "Print paused", body: "\(print) paused" + (reason.map { ": \($0)" } ?? "") + ".")
        case .runout:
            return .init(title: "Filament ran out", body: "\(print) paused because the filament ran out. Load filament to continue.")
        case .attention(let entry):
            return .init(title: "Printer needs attention", body: (notice ?? "Notice \(entry.text).") + " Open Polyform Slicer for details.")
        }
    }

    /// The estimated-finish reminder: it never claims the print finished.
    static func reminder(job: String?) -> StudioPrintAlertContent {
        let print = job.flatMap { $0.isEmpty ? nil : $0 } ?? "Your print"
        return .init(title: "Print may be done", body: "\(print) was expected to finish around now. Open Polyform Slicer to check.")
    }
}

/// One owner of the iOS background-task lease and its bounded timer.
@MainActor protocol StudioPrinterBackgroundGrace {
    func begin(expired: @escaping @MainActor () -> Void) -> Bool
    func end()
}

@MainActor final class StudioSystemPrinterBackgroundGrace: StudioPrinterBackgroundGrace {
    private var task: UIBackgroundTaskIdentifier = .invalid
    private var timer: Task<Void, Never>?
    func begin(expired: @escaping @MainActor () -> Void) -> Bool {
        task = UIApplication.shared.beginBackgroundTask(withName: "Printer status") {
            MainActor.assumeIsolated { expired() }
        }
        guard task != .invalid else { return false }
        timer = Task {
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled else { return }
            expired()
        }
        return true
    }
    func end() {
        timer?.cancel(); timer = nil
        if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid }
    }
}

enum StudioPhoneNotificationDestination: Equatable, Sendable {
    case printer(String)
    case companion
    case unknown

    @MainActor func memberID(in fleet: StudioPrinterFleet) -> UUID? {
        switch self {
        case .printer(let hash):
            return fleet.printers.first { StudioSpoolPlace.printerSHA256($0.store) == hash }?.id
        case .companion:
            // The existing Companion sends live alerts for the paired primary printer.
            return fleet.printers.first { $0.first }?.id
        case .unknown:
            return fleet.printers.count == 1 ? fleet.printers.first?.id : nil
        }
    }
}

/// Print alerts while Studio is open (banners, also over Prepare and Preview),
/// and an optional reminder at the estimated finish once Studio leaves the
/// screen. Studio has no server, so nothing else can reach a suspended app.
/// Read-only: no printer command is ever sent from here.
@MainActor final class StudioPrintAlerts: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    private enum Key {
        static let enabled = "printAlerts.enabled", reminder = "printAlerts.finishReminder", names = "printAlerts.printNames"
        static let active = "printAlerts.active", announced = "printAlerts.announced"
        static let notificationPrinter = "studio_notification_printer"
    }
    static let reminderID = "studio.print.finishReminder"

    @Published private(set) var enabled: Bool
    @Published var finishReminder: Bool { didSet { defaults.set(finishReminder, forKey: Key.reminder) } }
    /// The owner turned alerts on but iPadOS has notifications off for Studio.
    @Published var notificationsDenied = false
    /// Counts tapped alerts. The root view watches it to lift Projects Home off
    /// the workspaces: setting the workspace alone left Home on top.
    @Published private(set) var deviceRequests = 0
    /// A notification was tapped: open the Device page.
    var openDevice: () -> Void = {}
    private var phoneDestination: StudioPhoneNotificationDestination?

    func consumePhoneDestination() -> StudioPhoneNotificationDestination? {
        defer { phoneDestination = nil }
        return phoneDestination
    }

    private let defaults: UserDefaults
    private let center: UNUserNotificationCenter?
    private var detector: StudioPrintEventDetector
    private var previous: StudioPrinterSnapshot?
    private var watch: AnyCancellable?
    private weak var device: StudioDeviceStore?
    private let backgroundGrace: any StudioPrinterBackgroundGrace
    private var graceClose: (@MainActor () -> Void)?
    private var graceGeneration: UUID?
    @Published private(set) var remoteEnabled = false
    @Published private(set) var remoteStatus = "Remote alerts need Companion setup."
    private weak var remoteController: StudioControllerStore?
    private var remoteWatch: AnyCancellable?
    private var tokenWatch: AnyCancellable?
    private var tokenFailureWatch: AnyCancellable?
    private var pushToken: String?
    private var registrationKey: String?
    private var registering = false
    private var registrationRequested = false
    private var pendingDisable = false
    var showsRemoteStatus: Bool { remoteEnabled || pendingDisable }
    var remoteDeliveryAvailable: Bool { remoteController?.supportsPrintNotifications == true }
    private var registrationFailureUptime: TimeInterval?

    init(defaults: UserDefaults = .standard, center: UNUserNotificationCenter? = .current(),
         backgroundGrace: (any StudioPrinterBackgroundGrace)? = nil) {
        self.backgroundGrace = backgroundGrace ?? StudioSystemPrinterBackgroundGrace()
        self.defaults = defaults
        self.center = center
        enabled = defaults.bool(forKey: Key.enabled)
        remoteEnabled = defaults.bool(forKey: "printAlerts.remoteEnabled")
        pendingDisable = defaults.bool(forKey: "printAlerts.remoteDisablePending")
        finishReminder = defaults.bool(forKey: Key.reminder)
        detector = StudioPrintEventDetector(active: defaults.stringArray(forKey: Key.active) ?? [],
                                            announced: defaults.stringArray(forKey: Key.announced) ?? [])
        super.init()
        center?.delegate = self
    }

    /// Prints are named in alerts unless the owner turns it off.
    var showsPrintNames: Bool {
        get { defaults.object(forKey: Key.names) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.names); objectWillChange.send() }
    }

    func bind(_ device: StudioDeviceStore) {
        self.device = device
        watch = device.$snapshot.sink { [weak self] snapshot in
            MainActor.assumeIsolated { self?.receive(snapshot) }
        }
    }

    /// Further printers get the same alerts. Each keeps its own memory of the
    /// prints it saw, for this run of the app (the first printer's is saved).
    private struct OtherPrinter {
        var detector = StudioPrintEventDetector()
        var previous: StudioPrinterSnapshot?
        var watch: AnyCancellable?
    }
    private var others: [ObjectIdentifier: OtherPrinter] = [:]
    func bindOthers(_ stores: [StudioDeviceStore]) {
        let wanted = Set(stores.map(ObjectIdentifier.init))
        for key in others.keys where !wanted.contains(key) { others[key] = nil }
        for store in stores where others[ObjectIdentifier(store)] == nil && store !== device {
            let key = ObjectIdentifier(store)
            var entry = OtherPrinter()
            entry.watch = store.$snapshot.sink { [weak self, weak store] snapshot in
                MainActor.assumeIsolated { self?.receiveOther(snapshot, key: key, store: store) }
            }
            others[key] = entry
        }
    }
    private func receiveOther(_ snapshot: StudioPrinterSnapshot?, key: ObjectIdentifier, store: StudioDeviceStore?) {
        guard var entry = others[key] else { return }
        defer { others[key] = entry }
        guard let snapshot else { entry.previous = nil; return }
        let events = entry.detector.consume(entry.previous, snapshot)
        entry.previous = snapshot
        guard enabled else { return }
        for event in events { post(event, snapshot: snapshot, printer: store) }
    }

    /// Called only outside isolated UI-test sessions. The Mac must advertise
    /// its configured push service; opening the app never grants notification permission.
    func bindRemote(_ controller: StudioControllerStore) {
        remoteController = controller
        remoteWatch = controller.$status.sink { [weak self] _ in
            Task { @MainActor in self?.syncRemoteRegistration() }
        }
        tokenWatch = NotificationCenter.default.publisher(for: .studioPushToken).sink { [weak self] event in
            guard let token = event.object as? String else { return }
            Task { @MainActor in self?.pushToken = token; self?.registrationRequested = false; self?.syncRemoteRegistration() }
        }
        tokenFailureWatch = NotificationCenter.default.publisher(for: .studioPushRegistrationFailed).sink { [weak self] _ in
            Task { @MainActor in
                self?.registrationRequested = false
                self?.registrationFailureUptime = ProcessInfo.processInfo.systemUptime
                self?.remoteStatus = "This build needs Apple push-notification setup."
            }
        }
        syncRemoteRegistration()
    }

    func setRemoteEnabled(_ value: Bool) {
        remoteEnabled = value
        pendingDisable = !value
        defaults.set(value, forKey: "printAlerts.remoteEnabled")
        defaults.set(pendingDisable, forKey: "printAlerts.remoteDisablePending")
        registrationKey = nil
        registrationFailureUptime = nil
        syncRemoteRegistration()
    }

    private func syncRemoteRegistration() {
        guard remoteEnabled || pendingDisable else { return }
        guard let controller = remoteController, controller.supportsPrintNotifications, let status = controller.status else {
            remoteStatus = pendingDisable ? "Connect to your computer to finish turning remote alerts off." : "Remote alerts need Companion setup."
            return
        }
        guard !remoteEnabled || enabled else { remoteStatus = "Turn on Print alerts first."; return }
        if let failure = registrationFailureUptime, ProcessInfo.processInfo.systemUptime - failure < 30 { return }
        guard let token = pushToken else {
            guard !registrationRequested else { return }
            registrationRequested = true
            UIApplication.shared.registerForRemoteNotifications()
            remoteStatus = "Registering this " + StudioDeviceWord.name + " for remote alerts…"
            return
        }
        let desired = remoteEnabled && enabled
        let key = "\(status.controller_id)|\(status.session_id)|\(token)|\(desired)"
        guard !registering, registrationKey != key else { return }
        registering = true
        Task {
            defer {
                registering = false
                if desired != (remoteEnabled && enabled) { syncRemoteRegistration() }
            }
            do {
                let reply = try await controller.registerPrintNotifications(token: token, enabled: desired)
                guard desired == (remoteEnabled && enabled) else { registrationKey = nil; return }
                registrationKey = key
                registrationFailureUptime = nil
                if !desired { pendingDisable = false; defaults.set(false, forKey: "printAlerts.remoteDisablePending") }
                remoteStatus = desired && reply.configured ? "This \(StudioDeviceWord.name) is registered with your computer." : (desired ? "Remote alerts need Companion setup." : "Remote alerts are off.")
            } catch {
                registrationFailureUptime = ProcessInfo.processInfo.systemUptime
                remoteStatus = pendingDisable ? "Remote alerts are not off yet. Reconnect to your computer." : "Couldn't set up remote alerts. Check the computer connection."
            }
        }
    }

    /// Turning alerts on asks iPadOS for permission (only then, never at launch).
    func notificationAuthorizationStatus() async -> UNAuthorizationStatus? {
        guard let center else { return nil }
        return await center.notificationSettings().authorizationStatus
    }

    func setEnabled(_ on: Bool) {
        guard on else {
            enabled = false; defaults.set(false, forKey: Key.enabled); cancelReminder()
            if remoteEnabled { setRemoteEnabled(false) }
            return
        }
        guard let center else { enabled = true; defaults.set(true, forKey: Key.enabled); return }
        Task {
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            enabled = granted
            notificationsDenied = !granted
            defaults.set(granted, forKey: Key.enabled)
            syncRemoteRegistration()
        }
    }

    func receive(_ snapshot: StudioPrinterSnapshot?) {
        guard let snapshot else { previous = nil; return }
        let events = detector.consume(previous, snapshot)
        previous = snapshot
        // Telemetry changes often leave the remembered job identities unchanged.
        // Avoid publishing defaults writes to unrelated preference observers.
        // Compare stored values so first-use initialization and bounded-memory
        // normalization are still persisted, including after a relaunch.
        if defaults.stringArray(forKey: Key.active) != detector.active {
            defaults.set(detector.active, forKey: Key.active)
        }
        if defaults.stringArray(forKey: Key.announced) != detector.announced {
            defaults.set(detector.announced, forKey: Key.announced)
        }
        guard enabled else { return }
        for event in events {
            if case .finished = event { cancelReminder() } else if case .failed = event { cancelReminder() }
            post(event, snapshot: snapshot, printer: device)
        }
    }

    private func post(_ event: StudioPrintEvent, snapshot: StudioPrinterSnapshot, printer: StudioDeviceStore?) {
        guard let words = StudioPrintAlertContent.visible(event, snapshot: snapshot,
            job: showsPrintNames ? snapshot.jobName.map(StudioFlowDynamicsMode.displayJobName) : nil,
            dictionary: printer?.alertDictionary(forCurrentReport: snapshot) ?? .unavailable) else { return }
        let content = UNMutableNotificationContent()
        content.title = words.title
        content.body = words.body
        content.sound = .default
        content.threadIdentifier = "studio.print"
        if let hash = StudioSpoolPlace.printerSHA256(printer) {
            content.userInfo[Key.notificationPrinter] = hash
        }
        center?.add(UNNotificationRequest(identifier: "studio.print." + UUID().uuidString, content: content, trigger: nil))
    }

    /// Studio is leaving the screen: one reminder at the estimated finish of
    /// a running print. Cancelled once Studio sees the real outcome.
    func enteredBackground() {
        cancelReminder()
        guard enabled, finishReminder, let snapshot = device?.snapshot, snapshot.state?.uppercased() == "RUNNING",
              let minutes = snapshot.remainingMinutes, minutes >= 1, minutes < 24 * 60 else { return }
        let words = StudioPrintAlertContent.reminder(job: showsPrintNames ? snapshot.jobName.map(StudioFlowDynamicsMode.displayJobName) : nil)
        let content = UNMutableNotificationContent()
        content.title = words.title
        content.body = words.body
        content.sound = .default
        content.threadIdentifier = "studio.print"
        if let hash = StudioSpoolPlace.printerSHA256(device) {
            content.userInfo[Key.notificationPrinter] = hash
        }
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: minutes * 60 + 60, repeats: false)
        center?.add(UNNotificationRequest(identifier: Self.reminderID, content: content, trigger: trigger))
    }

    func enteredForeground() { cancelReminder() }

    /// Studio is leaving the screen. While alerts are on and a print is
    /// active, the printer connection stays up for a short grace (a
    /// background task, at most 25 s) so an event in that window still
    /// alerts; then it closes as before. Read-only: no command is sent.
    func leaveScreen(closeConnection: @escaping @MainActor () -> Void) {
        enteredBackground()
        // Duplicate scene notifications must not expire an existing grace.
        guard graceClose == nil else { return }
        let printAlertsActive = enabled && ["RUNNING", "PAUSE", "PREPARE"].contains(device?.snapshot?.state?.uppercased() ?? "")
        guard device?.phase == .connected || printAlertsActive else { closeConnection(); return }
        let generation = UUID()
        graceGeneration = generation
        graceClose = closeConnection
        guard backgroundGrace.begin(expired: { [weak self] in self?.finishGrace(generation) }) else { finishGrace(generation); return }
    }

    func returnToScreen() {
        enteredForeground()
        graceClose = nil
        graceGeneration = nil
        backgroundGrace.end()
    }

    private func finishGrace(_ generation: UUID) {
        guard graceGeneration == generation else { return }
        graceGeneration = nil
        if let close = graceClose { graceClose = nil; close() }
        backgroundGrace.end()
    }

    private func cancelReminder() { center?.removePendingNotificationRequests(withIdentifiers: [Self.reminderID]) }

    // Banners show while Studio is in front too; a tap opens Device.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        if notification.request.content.userInfo["studio_event_id"] != nil {
            return await MainActor.run { device?.phase == .connected ? [.list] : [.banner, .sound, .list] }
        }
        return [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let request = response.notification.request
        let pushID = request.content.userInfo["studio_event_id"] as? String
        let isCompanionPush = pushID.flatMap(UUID.init(uuidString:)) != nil
        guard request.identifier.hasPrefix("studio.print") || isCompanionPush else { return }
        let printer = request.content.userInfo[Key.notificationPrinter] as? String
        let destination = printer.map(StudioPhoneNotificationDestination.printer) ?? (isCompanionPush ? .companion : .unknown)
        await MainActor.run {
            phoneDestination = destination
            openDevice()
            deviceRequests += 1
        }
    }
}

/// "Notifications are off" when the owner turned alerts on but iPadOS said no.
struct StudioPrintAlertsDeniedNotice: ViewModifier {
    @ObservedObject var alerts: StudioPrintAlerts
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content.alert("Notifications are off for Polyform Slicer", isPresented: $alerts.notificationsDenied) {
            Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Turn on notifications for Polyform Slicer in Settings to get print alerts.")
        }
    }
}

extension View {
    @ViewBuilder func printAlertsDeniedNotice(_ alerts: StudioPrintAlerts?) -> some View {
        if let alerts { modifier(StudioPrintAlertsDeniedNotice(alerts: alerts)) } else { self }
    }
}
