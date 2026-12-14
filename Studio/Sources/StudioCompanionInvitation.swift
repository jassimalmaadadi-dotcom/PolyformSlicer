import Combine
import SwiftUI

/// The final 1.1.4 notice is shared by every route and printer on this
/// installation. Neither a beta choice nor installing a later build changes it.
@MainActor final class StudioCompanionReminder {
    private static let dismissedKey = "studio.companion.notice.1.1.4.dismissed"
    // Retain unresolved activity recorded by the beta across this upgrade.
    private static let legacyKey = "studio.companion.automaticUpdates.mac31.windows12476"
    private static let activeKey = legacyKey + ".pending.awaitingIdle"
    private static let companionSkew: TimeInterval = 5
    private static var launch: StudioCompanionReminder?
    private let defaults: UserDefaults
    private var lastActivity: [String: Date]
    private var rosterWatch: AnyCancellable?
    private var activityWatches: Set<AnyCancellable> = []
    private(set) var pending: Bool

    init(defaults: UserDefaults) {
        self.defaults = defaults
        pending = !defaults.bool(forKey: Self.dismissedKey)
        if let saved = defaults.dictionary(forKey: Self.activeKey) as? [String: Date] {
            lastActivity = saved
        } else {
            // 124.78 saved only roster slots. Require a new observation
            // after migration rather than trusting an already cached idle.
            let slots = Set(defaults.stringArray(forKey: Self.activeKey) ?? [])
            let cutoff = Date()
            lastActivity = Dictionary(uniqueKeysWithValues: slots.map { ($0, cutoff) })
            if !slots.isEmpty { defaults.set(lastActivity, forKey: Self.activeKey) }
        }
    }

    static func forLaunch(in _: StudioPrinterFleet) -> StudioCompanionReminder? {
        if let launch { return launch }
        #if targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        if case .fixture(let session) = StudioUISessionAdmission.decide(environment: env) {
            // Keep unrelated UI tests isolated from both the popup and real preferences.
            guard let migration = env["STUDIO_UI_TEST_COMPANION_ROLLOUT"],
                  ["fresh", "upgrade", "saved", "saved77", "fresh78", "acknowledged78", "pauseThenIdle"].contains(migration),
                  let defaults = UserDefaults(suiteName: "StudioCompanionRollout-" + session.uuidString) else { return nil }
            switch migration {
            case "saved77": defaults.set(false, forKey: legacyKey + ".pending")
            case "fresh78": defaults.set("fresh", forKey: legacyKey + ".decision")
            case "acknowledged78": defaults.set("acknowledged", forKey: legacyKey + ".decision")
            default: break
            }
            launch = StudioCompanionReminder(defaults: defaults)
            return launch
        }
        #endif
        launch = StudioCompanionReminder(defaults: .standard)
        return launch
    }

    /// Observe even while setup, consent, or another screen owns presentation.
    /// Remember only local roster slots. Losing a task or its freshness is
    /// never evidence that the printer stopped.
    func watch(_ fleet: StudioPrinterFleet) {
        guard pending, rosterWatch == nil else { return }
        rosterWatch = fleet.$members.sink { [weak self, weak fleet] members in
            guard let self, let fleet else { return }
            self.activityWatches.removeAll()
            for member in members {
                let id = member.id
                member.store.$snapshot.sink { [weak self] snapshot in
                    if let snapshot, StudioDevicePresentation.isActiveJob(snapshot) { self?.hold(id) }
                }.store(in: &self.activityWatches)
                guard let link = fleet.controller(for: member) else { continue }
                link.invitationTaskActivity.sink { [weak self] in self?.hold(id) }
                    .store(in: &self.activityWatches)
                link.$status.sink { [weak self] status in
                    guard let status else { return }
                    if let state = status.printer?.state.lowercased(),
                       ["preparing", "prepare", "printing", "running", "paused", "pause", "slicing"].contains(state) {
                        self?.hold(id, observedAt: status.printer?.observed_at)
                    }
                }.store(in: &self.activityWatches)
            }
        }
    }

    private func hold(_ id: UUID, observedAt: Date? = nil) {
        // Direct state has a local receipt time. Companion observations can
        // lead that clock. Scoped tasks expose only an activity signal, so
        // protect the entire accepted skew window when no timestamp survives.
        let key = id.uuidString
        let now = Date()
        let latest = now.addingTimeInterval(Self.companionSkew)
        let observed = max(now, min(observedAt ?? latest, latest))
        let previous = lastActivity[key].map { companionCutoff(key, since: $0) } ?? .distantPast
        lastActivity[key] = max(now, lastActivity[key] ?? .distantPast)
        lastActivity[key + ".companion"] = max(previous, observed)
        defaults.set(lastActivity, forKey: Self.activeKey)
    }

    private func companionCutoff(_ key: String, since: Date) -> Date {
        // Migrated beta holds have no Companion timestamp.
        lastActivity[key + ".companion"] ?? since.addingTimeInterval(Self.companionSkew)
    }

    func hasUnresolvedActivity(_ member: StudioPrinterFleet.Member, link: StudioControllerStore) -> Bool {
        let key = member.id.uuidString
        guard let since = lastActivity[key] else { return false }
        let printer = member.store
        let localIdle = (printer.displayStateReceivedAt ?? .distantPast) > since &&
            printer.printReviewSnapshot.map(Self.inactiveWithoutAlerts) == true
        let remoteIdle = link.statusIsFresh && link.printerIdentityMatchesMonitoring == true &&
            (link.status?.printer?.observed_at ?? .distantPast) > companionCutoff(key, since: since) &&
            ["idle", "finish", "finished", "completed"].contains(link.status?.printer?.state.lowercased())
        guard localIdle || remoteIdle else { return true }
        lastActivity.removeValue(forKey: key)
        lastActivity.removeValue(forKey: key + ".companion")
        defaults.set(lastActivity, forKey: Self.activeKey)
        return false
    }

    /// The connection must stay put during live video. No route change
    /// is made for this notice. Only the phone's active inline player can
    /// coexist with it, after the shared transfer and operation checks.
    static func inlineCameraCanContinue(printer: StudioDeviceStore, link: StudioControllerStore) -> Bool {
        printer.fastPhoneRecoveryIsActive() && link.camera.phase == .live && link.cameraAvailable &&
            !link.camera.capturingAwayStill && link.attempt == nil && link.taskControlAttempt?.isUnresolved != true &&
            link.lampAcknowledgmentPending == nil && link.printAcknowledgmentPending == nil &&
            link.jobObservationID == nil && StudioStorageStore.shared.printJob?.blocks != true
    }

    /// A lost connection alone need not suppress information. Retained
    /// alarms and activity remain vetoes. Only hasUnresolvedActivity can
    /// release a prior activity hold and it requires fresh idle evidence.
    static func allowsReminder(printer: StudioDeviceStore, link: StudioControllerStore) -> Bool {
        guard !printer.waitingForStop, !printer.checkingStopIdentity, !link.blocksInformationalPrompt,
              link.connectionRecovery != .needsAttention, link.status?.companion_build?.supportsThisApp != false else { return false }
        let report = printer.printReviewSnapshot ?? printer.displaySnapshot
        if let report, !inactiveWithoutAlerts(report) { return false }
        if let state = link.status?.printer?.state.lowercased(),
           !["unknown", "idle", "finish", "finished", "completed"].contains(state) {
            // A Companion failure alone cannot distinguish a cancellation
            // from an alarm. Require this printer's own quiet terminal state.
            guard state == "failed",
                  link.printerIdentityMatchesMonitoring == true,
                  printer.localPrinterStatusForDisplay != nil, report?.state == "FAILED" else { return false }
        }
        switch printer.phase {
        case .disconnected, .stale, .reconnecting: return true
        case .connected: return report != nil
        case .connecting, .authenticating, .awaitingStatus, .suspended, .failed: return false
        }
    }

    // A canceled job can remain FAILED until the next job. A fresh, quiet
    // terminal report is sufficient here, never for acknowledging a job.
    static func inactiveWithoutAlerts(_ report: StudioPrinterSnapshot) -> Bool {
        ["IDLE", "FINISH", "FAILED"].contains(report.state) && !StudioPrinterErrorCode.isActive(report.printError)
            && report.hms.allSatisfy { $0.isHiddenFromAlerts }
    }

    func acknowledge() {
        pending = false
        rosterWatch = nil
        activityWatches.removeAll()
        defaults.removeObject(forKey: Self.activeKey)
        defaults.set(true, forKey: Self.dismissedKey)
    }
}

/// A local snapshot of the verified pairing. A response about installer
/// availability must never carry over to another route, session or printer.
struct StudioCompanionInvitation: Equatable {
    let controllerID: UUID
    let session: UUID
    let generation: UUID
    let member: UUID
    let printerSession: UUID
    let route: StudioActiveRoute
    let build: StudioCompanionBuild
    let platform: StudioCompanionUpgradePlatform

    /// Released Mac 28–30 all report the same opaque version. The digest
    /// identifies the actual Companion, not the ZIP or the mobile build.
    static func legacyPlatform(_ build: StudioCompanionBuild) -> StudioCompanionUpgradePlatform? {
        guard build.supportsThisApp else { return nil }
        switch (build.build_id, build.version) {
        case ("effbd9b8ca6ff1e4012ccd67cb6e8e54dea4384eab6a72f6ca15e86938495204", "v0.1 Beta"),
             ("7c344e7b0044d49e5027b1e543f98aa894c5364b554f6a74069324e930169d95", "v0.1 Beta"),
             ("0c8fdd36d736f95eee790685b4a20766d7ee55762cf044bac67c37bbd3d210dd", "v0.1 Beta"):
            return .mac
        case ("1995a4e5a2cac83788b75bc150adb2b019a82419dd178c3b0140f07e453d6953", "v0.1 Beta (124.73)"),
             ("df4a4c45ea085e2f68e4b4c32153b0066839fa01ceadec53dfeb32b0127c1422", "v0.1 Beta (124.74)"),
             ("17b038927d8010bc1b99410b522df3f2c1d033594e4856f1f20ddf05489335d8", "v0.1 Beta (124.75)"):
            return .windows
        default: return nil
        }
    }

    @MainActor static func current(in fleet: StudioPrinterFleet) -> Self? {
        let member = fleet.pickedMember
        let device = member.store
        guard let route = device.activeRoute, route.isRemote, !device.setupRecoveryRequired,
              let local = device.localPrinterStatusForDisplay, ["IDLE", "FINISH"].contains(local.state),
              let owner = fleet.firstController, let link = fleet.controller(for: member),
              let build = link.invitationBuild(pairedThrough: owner), let platform = legacyPlatform(build),
              let report = link.status, let printer = report.printer,
              printer.identity?.serial_sha256 == local.serialSHA256,
              // Companion may leave this field unknown. Require the fresh
              // subscribed printer's own idle report above even in that case.
              ["unknown", "idle", "finished", "completed"].contains(printer.state) else { return nil }
        return Self(controllerID: report.controller_id, session: report.session_id,
                    generation: owner.recoveryConnectionGeneration, member: member.id,
                    printerSession: device.activitySessionID, route: route, build: build, platform: platform)
    }

    func downloadAvailable() async -> Bool {
        #if targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        if case .fixture = StudioUISessionAdmission.decide(environment: env) {
            return env["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] == "companion-invitation" &&
                env["STUDIO_UI_TEST_COMPANION_DOWNLOAD"] == platform.rawValue
        }
        #endif
        return await StudioCompanionReleaseGate.shared.isAvailable(for: platform)
    }
}

struct StudioCompanionReminderView: View {
    let verifiedUpdate: StudioCompanionUpgradePlatform?
    let close: () -> Void
    @State private var showDownload = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var updateGuidance: String {
        switch verifiedUpdate {
        case .mac: return "A Mac update is available. Update Companion manually one last time."
        case .windows: return "A Windows update is available. Run Companion Setup one last time."
        case nil: return "Using an older Companion? Update it manually once."
        }
    }

    var body: some View {
        Group {
            if showDownload {
                NavigationStack {
                    StudioCompanionDownloadPage()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Got it", action: close).accessibilityIdentifier("companion.download.done")
                            }
                        }
                }
            } else {
                VStack(spacing: 12) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack {
                                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                                    .foregroundStyle(StudioColor.accentText).accessibilityHidden(true)
                                Text("Companion updates")
                                    .accessibilityAddTraits(.isHeader)
                                    .accessibilityIdentifier("companion.reminder.title")
                            }
                            .font(.title2.bold())
                            Text("Companion is optional for Direct LAN on the same Wi-Fi. For access away from home, run it on a Mac or Windows PC at home.")
                                .accessibilityIdentifier("companion.reminder.message")
                            VStack(alignment: .leading, spacing: 6) {
                                Text(updateGuidance)
                                    .accessibilityIdentifier("companion.reminder.update")
                                Text("Mac 31 or later").bold().accessibilityIdentifier("companion.version.mac")
                                Text("Windows 124.76 or later using Setup").bold().accessibilityIdentifier("companion.version.windows")
                            }
                            Text("Already updated? You’re all set. Companion updates while idle if automatic updates are on. Portable Windows copies still need manual updates.")
                                .accessibilityIdentifier("companion.reminder.details")
                            Button { showDownload = true } label: {
                                Text("Mac and Windows downloads")
                                    .lineLimit(nil).multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true).padding(.vertical, 8)
                            }
                            .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, height: 50, fullWidth: true))
                            .accessibilityIdentifier("companion.reminder.downloads")
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 24)
                    }
                    .accessibilityIdentifier("companion.reminder.scroll")
                    Button("Got it", action: close)
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 50, fullWidth: true))
                        .accessibilityIdentifier("companion.reminder.done")
                }
                .frame(maxWidth: 500)
                .padding([.horizontal, .bottom], 24)
            }
        }
        .presentationDetents(showDownload || typeSize.isAccessibilitySize ? [.large] : [.height(580), .large])
        .presentationBackground(Color(uiColor: .systemBackground))
        .interactiveDismissDisabled()
    }
}
