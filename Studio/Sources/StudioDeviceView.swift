import SwiftUI
import UIKit

extension StudioStatusDot {
    init(connection level: StudioPrinterConnectionAction.Level) {
        switch level {
        case .connected: self.init(.online)
        case .connecting, .attention: self.init(.attention)
        case .disconnected: self.init(.disconnected)
        }
    }
}

/// Device Status keeps the camera and filament together, with one Controls
/// card alongside them. Status lines come from printer
/// reports only; commands are never retried automatically.
struct StudioDeviceView: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    /// "Pair this iPad with your Mac again" turns the dot yellow as soon as it is known.
    @ObservedObject private var pairAgain = StudioPairAgain.shared
    let openPrintConnectionSettings: () -> Void
    let backToPrepare: () -> Void
    /// System filament presets for the slot editor (from the slicer catalog).
    var filamentChoices: () async -> [StudioFilamentChoice] = { [] }
    var slotFilamentChoices: ((StudioFilamentSlot) async -> [StudioFilamentChoice])? = nil
    /// What the loaded profiles call the filament IDs the printer reports (for spool names).
    @Environment(\.studioFilamentNames) var filamentNames
    /// The Print sheet's direct-print ledger, so storage printing respects it.
    var lanPrinter: StudioLANPrinter? = nil
    /// Device > Calibration > Flow dynamics: the engine, slice and print ledger it uses.
    var flowDynamics: StudioFlowDynamicsHost? = nil
    /// The camera's full-screen view (lan-camera.md §1); its button shows once this is supplied.
    var openCameraFullScreen: (() -> Void)? = nil
    /// Print alerts: their switches sit in the ⋯ menu.
    var alerts: StudioPrintAlerts? = nil
    var isWorkspaceActive: () -> Bool = { false }
    /// The iPhone's Printer tab: one column of folding sections (StudioPhoneDevice.swift).
    var phone = false
    /// The iPhone's "Print a file on the printer": its Files tab.
    var openFiles: (() -> Void)? = nil
    var openPhoneTimelapse: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13
    @ScaledMetric(relativeTo: .subheadline) private var valueSize: CGFloat = 15
    @State var showsPrinterDetails = false
    /// The app's printers; nil in galleries and previews (one printer, no dropdown).
    @Environment(\.studioPrinterFleet) var fleet
    @State private var showsCameraSetup = false
    private enum CameraSetupContinuation {
        case companion(controller: UUID, session: UUID, printer: String)
        case direct(session: UUID, url: String)
        case check, connection
    }
    @State private var cameraSetupContinuation: CameraSetupContinuation?
    @State private var opensPrintSettingsAfterDetails = false
    @State var connectingSavedPrinter = false
    @State private var confirmingStop = false
    @State private var pendingLocalStop: StudioDeviceStore.StopTarget?
    /// Motion or Fans; temperatures are always shown above the picker.
    @State private var controlsTab: StudioDeviceControlsTab = .motion
    @State private var controlDetailsOpen = false
    @State private var pendingStopTask: StudioControllerTaskObservation?
    @State var deviceTab = "Status"
    /// Phone recovery lives outside folding cards and has real destinations of its own.
    @State var phoneIssuePage: StudioPhoneIssuePage?
    /// Stage layout: Controls is showing instead of Print (both are the Status page).
    @State private var stageControls = false
    /// The stage layout is the one on screen (it gives way to the page layout at large text and narrow widths).
    @State private var stageShowing = false
    /// The board is the layout on screen (wide windows at regular text sizes).
    @State var boardShowing = false
    @State var boardTemperatureViewport: CGSize?
    /// The board's "What to do": the printer's error with Bambu's recovery buttons.
    @State var boardShowsProblem = false
    /// The steps a job was seen going through before it started printing; the printer stops
    /// listing them then, and the board's status block keeps showing them ticked.
    @State var boardSteps: (job: String, names: [String]) = ("", [])
    /// Observed so that switching the layout in App Settings redraws Device.
    @AppStorage(StudioDeviceLayoutPreference.key) private var prefersNewLayout = StudioDeviceLayoutPreference.defaultIsNew
    @State var filamentSheet: FilamentSheet?
    @State var showsPrintOptions = false
    @State var showsCalibration = false
    /// The idle Print tab keeps the fans behind one line until it is opened.
    @State private var showsIdleAir = false
    /// Device ⋯ ▸ Check camera access…: asks, then runs the one check.
    @State private var cameraCheckRequested = false
    @State private var cameraCheckInProgress = false
    /// Only an authenticated/accepted endpoint is retained, never credentials.
    @AppStorage("studio.camera.acceptedEndpoint") private var acceptedCameraEndpointData = Data()
    /// QoS 1 for Bambu's acknowledged commands (docs/specs/mqtt-qos1.md); off until a supervised check.
    @AppStorage(StudioLANConnection.acknowledgedCommandsKey) private var acknowledgedCommands = false
    @StateObject var lanCamera = StudioLANCameraPlayer()
    /// The picture of the print, fetched from the printer once per print.
    @StateObject var printPictures = StudioPrintPictureStore()
    /// The owner's last camera choice: Play turns it on, Stop turns it off.
    /// Leaving Device, the background, a failure or a reconnect leave it alone,
    /// so the camera comes back with the printer connection (StudioCameraAutoPlay).
    @AppStorage("studio.camera.wantsLive") private var cameraWantsLive = false
    /// The camera source this visit already started by itself (one try each).
    @State var cameraAutoPlayedSource: String?
    @State private var awayLiveRequest: AwayLiveRequest?
    /// Pause / Resume / Stop sent on this iPad's own connection.
    @State private var jobOutcome: StudioPrintControlOutcome?
    /// What the notice bar says about the last Pause, Resume or Stop (nil while all is well).
    @State private var jobNotice: String?
    @State private var activityOutcome: (session: UUID, value: StudioPrintControlOutcome)?

    private var activityOutcomeBinding: Binding<StudioPrintControlOutcome?> {
        let session = device.activitySessionID
        return Binding(get: {
            guard device.activitySessionID == session, activityOutcome?.session == session else { return nil }
            return activityOutcome?.value
        }, set: { value in
            guard device.activitySessionID == session else { return }
            activityOutcome = value.map { (session: session, value: $0) }
        })
    }

    private var remoteMotionActivity: StudioPrinterActivity.RemoteMotion? {
        guard !device.statusIsFresh, controller.statusIsFresh,
              controller.printerIdentityMatchesMonitoring != false,
              let binding = controller.captureDeviceControlBinding(),
              let activity = controller.currentMotionActivity,
              case let attempt = activity.attempt, [.home, .jog].contains(attempt.request.kind),
              attempt.configuration == controller.configuration,
              attempt.request.controller_id == binding.controllerID,
              attempt.request.session_id == binding.sessionID,
              attempt.request.printer_id == binding.printerID,
              attempt.motionSerialSHA256 == binding.serialSHA256,
              // Hashed last: only a matching Mac move gets this far, not every tick.
              device.endpoint.map({ StudioControllerConfiguration.sha256(Data($0.serial.utf8)) == binding.serialSHA256 }) ?? true
        else { return nil }
        return .init(kind: attempt.request.kind, parameters: attempt.request.parameters,
                     state: attempt.job?.state, message: activity.message, isSubmitting: activity.isSubmitting)
    }
    @State private var showsModeHelp = false
    /// The connection dropped after being live (e.g. the printer's mode changed).
    @State private var modeDropped = false
    /// HMS long codes the owner has seen on the Assistant page.
    @State private var seenNoticeCodes: Set<String> = []
    @State private var cameraInspection = StudioCameraInspection()
    @State private var showsCameraFullScreen = false
    @State private var showsDirectCameraFullScreen = false

    /// AMS / filament setup sheets (Bambu's AMSMaterialsSetting, AMS Settings, AMS Dryness Control).
    enum FilamentSheet: Identifiable {
        case slot(StudioFilamentSlot), drying(Int), settings
        var id: String {
            switch self {
            case .slot(let slot): return "slot:" + slot.id
            case .drying(let ams): return "drying:\(ams)"
            case .settings: return "settings"
            }
        }
    }

    private var labelFont: Font { .system(size: labelSize) }
    private var valueFont: Font { .system(size: valueSize) }
    private var controllerOnly: Bool { controller.phase == .connected && !device.statusIsFresh }
    var reportContext: StudioDevicePresentation.ReportContext { .init(phase: device.phase) }
    var hotendRackNeedsReview: Bool {
        device.snapshot?.nozzles.contains { $0.location == "rack" && hotendNeedsReview($0) } == true
    }
    /// Whether the report watch can still change the activity outcome
    /// (`observeReport`). It starts at Sending, so an answer never starts it.
    private var watchesActivityReports: Bool {
        guard let outcome = activityOutcomeBinding.wrappedValue else { return false }
        switch outcome.phase {
        case .sending: return true
        case .answered: return outcome.quietResolutionAt == nil
        case .failed: return false
        }
    }
    /// A fixed origin: `.periodic(from: .now, …)` in a body restarts its timer on every evaluation.
    private static let timelineStart = Date()

    private var controlsWorkspace: some View {
        // Once per evaluation, passed down: HMS notice lookups (tabs, alerts) and connection state.
        let noticeCodes = shownNoticeCodes
        let tabs = availableTabs(noticeCodes)
        let connection = self.connection
        return GeometryReader { geometry in
            // The camera owns most of the landscape width. Accessibility text
            // and narrow windows retain the same content in reading order.
            let contentWidth = max(0, geometry.size.width - 2 * StudioSpace.gutter)
            let sideBySide = contentWidth >= 940 && !dynamicTypeSize.isAccessibilitySize
            let monitorWidth = min((contentWidth - StudioSpace.gutter) * 0.70,
                                   contentWidth - StudioSpace.gutter - 360)
            let boardSize = stableBoardSize(geometry.size)
            // A printer that is set up always gets the board, report or not: the tiles keep their
            // places and fill in when the first report arrives (no second layout to swap from).
            if phone {
                phoneLayout(connection: connection, noticeCodes: noticeCodes)
            } else if Self.boardRequested, sideBySide, hasPageTabs, Self.boardFits(boardSize) {
                boardLayout(size: boardSize, tabs: tabs, connection: connection, noticeCodes: noticeCodes)
                    .onAppear { boardShowing = true }
                    .onDisappear {
                        boardShowing = false
                        boardTemperatureViewport = nil
                    }
            } else if Self.stageRequested, sideBySide, hasPageTabs {
                stageLayout(connection: connection, noticeCodes: noticeCodes)
                    .onAppear { stageShowing = true }.onDisappear { stageShowing = false }
            } else {
            VStack(spacing: 0) {
                printerBar(tabs: tabs, connection: connection)
                // One ground colour (calm spec): no band behind the bar, a hairline only under the page tabs.
                if !tabs.isEmpty {
                    Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: StudioSpace.gutter) {
                        page(sideBySide: sideBySide, monitorWidth: monitorWidth,
                             emptyHeight: max(0, geometry.size.height - StudioSize.topBar - 2 * StudioSpace.gutter),
                             noticeCodes: noticeCodes)
                    }
                    .padding(StudioSpace.gutter)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // On the scroll view itself, so the bar's buttons keep their own ids.
                .accessibilityIdentifier("device.workspace")
            }
            }
        }
        .background(StudioColor.window)
        .onChange(of: device.activitySessionID) { _, _ in activityOutcome = nil }
        // Compares reports only while observeReport can still change the outcome.
        .onChange(of: watchesActivityReports ? device.snapshot : nil) { _, snapshot in
            guard device.statusIsFresh, let snapshot, var outcome = activityOutcomeBinding.wrappedValue else { return }
            let previous = outcome
            outcome.observeReport(StudioPrintControlReport(snapshot), now: Date())
            if outcome != previous { activityOutcomeBinding.wrappedValue = outcome }
        }
        #if targetEnvironment(simulator)
        .overlay(alignment: .bottomLeading) {
            if StudioDeviceUIFixture.activeName == "saved-no-report" {
                if phone {
                    StudioSavedNoReportEvidenceView(device: device,
                        evidence: StudioDeviceUIFixture.savedNoReportEvidence)
                        .font(.system(size: 2)).frame(width: 2, height: 2).opacity(0.02)
                } else {
                    StudioSavedNoReportEvidenceView(device: device,
                        evidence: StudioDeviceUIFixture.savedNoReportEvidence)
                }
            }
            if StudioDeviceUIFixture.activeName == StudioDeviceUIFixture.stopAway ||
                StudioDeviceUIFixture.activeName == StudioDeviceUIFixture.stopRecheck {
                StudioStopEvidenceView(device: device, evidence: StudioDeviceUIFixture.stopEvidence)
            }
            if StudioDeviceUIFixture.activeName == "dropdown-stream" {
                Text("Synthetic dropdown reports")
                    .font(.caption2).foregroundStyle(StudioColor.textMuted).padding(4)
                    .accessibilityIdentifier("device.dropdownFixture.evidence")
                    .accessibilityValue(StudioDeviceUIFixture.dropdownTestEvidence)
                    .allowsHitTesting(false)
                    .onAppear { StudioDeviceUIFixture.startDropdownReports() }
            }
        }
        #endif
        // Stop asks first, floating over the lower edge: the question moves nothing.
        .overlay(alignment: .bottom) {
            if confirmingStop {
                StudioDeviceConfirmRow("Stop this print? It stops after the current move and can't be resumed.",
                    cancelTitle: "Keep printing", confirmTitle: "Stop print", destructive: true,
                    cancelID: "device.job.cancelStop", confirmID: "device.job.confirmStop",
                    cancel: dismissStop, confirm: confirmStop)
                    .frame(maxWidth: 560)
                    .background(StudioColor.window, in: RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
                    .padding(.horizontal, StudioSpace.x16).padding(.bottom, 44)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: confirmingStop)
        // Everything this screen has to say goes to the thin bar at the bottom of the window.
        .studioNotice(modeDropped ? StudioDevicePresentation.modeChangedText : nil, tone: .info,
                      identifier: "device.mode.changed") { modeDropped = false }
        .studioNotice(connectionNotice, tone: .info, identifier: "device.connection.message",
                      action: connectionNotice.map(StudioLocalNetworkSettings.isPermissionMessage) == true
                          ? .init(title: "Open Settings", identifier: "device.openSettings") { StudioLocalNetworkSettings.open() } : nil)
        .studioNotice(printConnectionNotice, tone: .info, identifier: "device.printConnection.message")
        .studioNotice(jobNotice, tone: .failure, identifier: "device.job.status") { jobOutcome = nil; jobNotice = nil }
        .studioNotice(controller.taskControlMessage, tone: .info, identifier: "device.job.controlMessage",
                      action: controller.taskControlAttempt?.isUnresolved == true
                          ? .init(title: "Check status", identifier: "device.job.controlCheck") { Task { await controller.checkTaskControl() } } : nil)
        .task(id: jobOutcome?.id) { await watchJobOutcome() }
        // The camera keeps playing while the owner moves between Device pages (Status ·
        // Storage · …) and stops once the Device workspace itself goes away.
        .onDisappear {
            dismissStop()
            controlDetailsOpen = false
            if StudioDeviceCameraLifetime.shouldStopOnDisappear(
                presentingFullScreen: showsDirectCameraFullScreen || showsCameraFullScreen, workspaceActive: isWorkspaceActive()) {
                controller.camera.stop(); lanCamera.stop()
            }
        }
        .sheet(item: $filamentSheet) { sheet in
            switch sheet {
            case .slot(let slot):
                StudioFilamentSlotSheet(device: device, slot: slot, filamentChoices: {
                    if let slotFilamentChoices { return await slotFilamentChoices(slot) }
                    return await filamentChoices()
                })
            case .drying(let amsID):
                StudioAMSDryingSheet(device: device, amsID: amsID, filamentChoices: phone ? {
                    await StudioPhoneDryingPresets.choices(for: device.snapshot)
                } : filamentChoices, openAssistant: { filamentSheet = nil; openFromBanner(.showAssistant) })
            case .settings:
                StudioAMSSettingsSheet(device: device)
            }
        }
    }

    var body: some View {
        controlsWorkspace
        .onChange(of: device.phase) { old, new in connectionChanged(from: old, to: new) }
        // A source change stops the old stream. Only after its cleanup may the
        // new source play: by Play, or by the owner's saved choice (once per source).
        .onChange(of: cameraSource) { _, _ in
            // The viewer can stay up across session loss. Existing playback rules
            // still retire the old lease and govern any subsequent connection.
            let next = framedCamera
            let sameCamera = next == nil || cameraInspection.camera == next
            stopCamerasForSourceChange(closeViewer: !phone || !sameCamera)
            cameraInspection.select(next)
        }
        .onChange(of: cameraCheckRequested) { _, requested in
            if requested { stopCamerasForSourceChange() }
        }
        // The camera follows the printer connection: when the owner left it on,
        // it starts as soon as a connection can carry it (no separate step).
        .onChange(of: cameraAutoPlayTrigger, initial: true) { autoPlayCameraIfWanted() }
        .task(id: awayLiveRequest) { [request = awayLiveRequest] in
            if let request { await startRequestedAwayLive(request) }
        }
        // Back from the Settings app after allowing Local Network: try the saved printer once.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { awayLiveRequest = nil }
            // In the background the camera stops even while another Device page shows.
            // The owner's choice stays; the next foreground visit starts it again.
            if StudioCameraScenePolicy.shouldStop(phase) { controller.camera.stop(); lanCamera.stop(); cameraAutoPlayedSource = nil }
            guard phase == .active, StudioLocalNetworkSettings.consumeReturn(),
                  device.phase == .failed, device.endpoint != nil, device.savedAccessCodeAvailable else { return }
            reconnect()
        }
        .onChange(of: device.snapshot?.state) { dismissStop() }
        .onChange(of: device.currentStopTarget) {
            if let pendingLocalStop, device.currentStopTarget != pendingLocalStop { dismissStop() }
        }
        .onChange(of: deviceTab) { old, new in
            if old != new { controlDetailsOpen = false }
            if old == "Assistant" || new == "Assistant" { seenNoticeCodes.formUnion(shownNoticeCodes) }
        }
        .fullScreenCover(isPresented: $showsCameraFullScreen) {
            StudioCameraFullScreen(camera: controller.camera, available: controller.cameraAvailable,
                                   play: { playMacCamera() }, close: { showsCameraFullScreen = false }, light: cameraLight,
                                   framing: $cameraInspection.framing)
                #if targetEnvironment(simulator)
                // Keep the same synthetic receipt observable while the cover
                // hides Device, so QA can verify a real fixture status refresh.
                .overlay(alignment: .bottomLeading) { StudioSavedConnectionUITestFixture.phase3Diagnostics }
                #endif
                .onDisappear { if !isWorkspaceActive() { controller.camera.stop() } }
        }
        .fullScreenCover(isPresented: $showsDirectCameraFullScreen) {
            StudioLANCameraFullScreen(player: lanCamera, close: { showsDirectCameraFullScreen = false }, light: cameraLight,
                                      framing: $cameraInspection.framing)
                .onDisappear { if !isWorkspaceActive() { lanCamera.stop() } }
        }
        // Every way into connection setup opens the one Connection page.
        .sheet(isPresented: phone ? $device.showsConnection : .constant(false), onDismiss: { fleet?.settle() }) {
            StudioConnectionSheet(device: device, controller: controller)
        }
        .sheet(isPresented: $showsCameraSetup, onDismiss: continueCameraSetup) {
            StudioCameraSetupSheet(device: device, controller: controller, request: requestCameraSetup)
        }
        // The Printer menu's page items (⌥⌘1…), while this page shows.
        .focusedSceneValue(\.studioDevicePages, devicePageActions(availableTabs(shownNoticeCodes)))
        .sheet(isPresented: $showsPrintOptions) { StudioPrintOptionsSheet(device: device) }
        .modifier(StudioCameraAccessCheckPrompt(device: device, requested: $cameraCheckRequested,
            onAccepted: rememberAcceptedCamera,
            prepareCheck: {
                await lanCamera.stopAndWait()
                await controller.camera.stopAndWait()
            }, onCheckingChanged: { cameraCheckInProgress = $0 }))
        .sheet(isPresented: $showsCalibration) {
            StudioCalibrationSheet(device: device, filamentChoices: filamentChoices, flowDynamics: flowDynamics)
        }
        .sheet(isPresented: $showsPrinterDetails, onDismiss: {
            if opensPrintSettingsAfterDetails { opensPrintSettingsAfterDetails = false; openPrintConnectionSettings() }
        }) {
            printerDetailsSheet
        }
    }

    private var printerDetailsSheet: some View {
            NavigationStack {
                Form { Group {
                    if let snapshot = device.snapshot {
                        Section {
                            valueRow("Model", StudioDevicePresentation.modelName(snapshot))
                            valueRow("Firmware", snapshot.firmware ?? "Not reported")
                            if let endpoint = device.endpoint { valueRow("Serial", "•••• " + endpoint.serialSuffix) }
                            modeItem
                        } header: { StudioFormHeader("Printer") }
                        // The print's exact file name, selectable. Nothing to show when the printer names none.
                        if StudioDevicePresentation.isActiveJob(snapshot) || !(snapshot.jobName ?? "").isEmpty {
                            Section {
                                Text(StudioDevicePresentation.jobTitle(snapshot)).textSelection(.enabled)
                                    .foregroundStyle(StudioColor.textValue)
                            } header: { StudioFormHeader(StudioDevicePresentation.isActiveJob(snapshot) ? "Printing now" : "Last print") }
                        }
                    }
                    if phone {
                        Section {
                            NavigationLink {
                                StudioConnectionPage(device: device, controller: controller)
                                    .toolbar {
                                        ToolbarItem(placement: .confirmationAction) {
                                            Button("Done") { showsPrinterDetails = false }
                                                .accessibilityIdentifier("connection.page.done")
                                        }
                                    }
                            } label: {
                                // The same words as the chip on the Device screen, never the session's inner state.
                                connectionSettingsLabel("Connection",
                                                        status: device.endpoint == nil && controller.configuration == nil ? "Not set up" : connection.summary)
                            }
                            .frame(minHeight: StudioSize.minimumTarget)
                            .accessibilityIdentifier("device.details.connection")
                        } header: {
                            StudioFormHeader("Connections")
                        }
                    }
                    #if targetEnvironment(simulator)
                    // Screen tests only: the earlier Mac print panel has no row of its own any more.
                    // It is still covered until it is taken out with the Bambu Connect route.
                    if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil {
                        Section {
                            Button("Mac print panel (test)") { opensPrintSettingsAfterDetails = true; showsPrinterDetails = false }
                                .accessibilityIdentifier("device.details.printConnectionSettings")
                        }
                    }
                    #endif
                    if device.endpoint != nil || device.snapshot != nil {
                        Section {
                            if device.snapshot == nil { modeItem }
                            modeHelpButton
                            if showsModeHelp { modeHelpCard }
                        } header: { StudioFormHeader("Printer mode") }
                    }
                }.studioFormRow() }
                .studioFormSheet()
                .navigationTitle("Printer details")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showsPrinterDetails = false }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("device.details.close")
                    }
                }
            }
            // Tall enough for every section without scrolling.
            .frame(idealHeight: 690)
            .presentationSizing(.form.fitted(horizontal: false, vertical: true))
    }

    // MARK: Printer bar

    private func connectionSettingsLabel(_ title: String, status: String) -> some View {
        HStack(spacing: StudioSpace.x12) {
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                Text(title).studioFont(.body)
                Text(status).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The form's own link draws the chevron.
            Spacer(minLength: StudioSpace.x8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title).accessibilityValue(status)
    }

    private var connection: StudioPrinterConnectionAction.Presentation {
        StudioPrinterConnectionAction.presentation(device: device, controller: controller)
    }

    var printerName: String {
        controllerOnly ? (controller.status?.printer?.name ?? controller.lampPrinterName ?? "Printer via your computer")
                       : (device.endpoint?.displayName ?? "No printer")
    }

    private func printerBar(tabs: [StudioUnderlineTabs<String>.Tab],
                            connection: StudioPrinterConnectionAction.Presentation) -> some View {
        HStack(alignment: .top, spacing: StudioSpace.x12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: StudioSpace.x12) {
                    barIdentity(connection)
                    Spacer(minLength: StudioSpace.x8)
                    pageTabs(tabs)
                }
                .frame(height: StudioSize.topBar)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: StudioSpace.x12) { barIdentity(connection); Spacer(minLength: 0) }
                        .frame(minHeight: StudioSize.topBar)
                    pageTabs(tabs)
                }
            }
            // One anchor survives a width/status-driven layout change.
            // Its live options still update normally in moreMenu.
            moreMenu.frame(height: StudioSize.topBar)
        }
        .padding(.horizontal, StudioSpace.gutter)
        .frame(maxWidth: .infinity)
        // The ground colour (invisible on the ground) keeps the bar's own 56 pt frame
        // for accessibility; without a background it shrinks to its capsules.
        .background(StudioColor.window)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.printerBar")
    }

    private func barIdentity(_ connection: StudioPrinterConnectionAction.Presentation) -> some View {
        HStack(spacing: StudioSpace.x12) {
            Button { showsPrinterDetails = true } label: {
                HStack(spacing: StudioSpace.x8) {
                    Text(printerName).studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                    StudioSymbol("chevron.down", size: 12, color: StudioColor.textMuted)
                }
                .padding(.horizontal, StudioSpace.x16)
                .frame(minHeight: StudioSize.minimumTarget)
                .contentShape(Capsule())
            }
            // The printer picker is a capsule on the ground, not a bordered box in a band.
            .buttonStyle(StudioPressStyle(fill: .raised, capsule: true))
            .accessibilityLabel(printerName)
            .accessibilityHint("Opens printer details")
            .accessibilityIdentifier("device.details.open")
            // Nothing set up yet: the empty state below has the one Connect
            // action (calm spec: the accent only for the main action).
            if !nothingSetUp { connectionStatus(connection) }
            compactActivity
        }
    }

    /// Keep operation feedback available on every Device tab without a fixed
    /// bottom strip. The same report/outcome projection and announcer remain.
    private var compactActivity: some View { activityStrip(quietWhenRestating: false) { $0 } }

    /// What the printer is doing and what the last tap did. `quietWhenRestating`
    /// leaves the line out while it would only repeat the job state (the stage's
    /// Print tab already leads with it); `frame` is the line's own surround, so
    /// that it goes away with the line.
    func activityStrip<Framed: View>(quietWhenRestating: Bool, @ViewBuilder frame: @escaping (AnyView) -> Framed) -> some View {
        TimelineView(.periodic(from: Self.timelineStart, by: 1)) { context in
            let state = StudioPrinterActivity.make(
                // Not connected: the last known state, in the same plain words (never treated as live).
                snapshot: device.activitySnapshotForDisplay ?? device.displaySnapshot,
                isFresh: device.localPrinterStatusForDisplay != nil,
                outcome: activityOutcomeBinding.wrappedValue,
                remoteHeading: currentMacStatus?.heading, remoteMotion: remoteMotionActivity, now: context.date)
            Group {
                if !(quietWhenRestating && state.restatesJobState) {
                    frame(AnyView(Label(state.accessibilitySummary, systemImage: state.symbol)
                        .studioFont(.footnote)
                        .foregroundStyle(state.tone == .error ? StudioColor.dangerText : state.tone == .warning ? StudioColor.warning : StudioColor.textSecondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .frame(minHeight: StudioSize.minimumTarget)
                        .accessibilityElement(children: .ignore)
                        .accessibilityAddTraits(.isStaticText)
                        .accessibilityLabel(state.accessibilitySummary)
                        .accessibilityIdentifier("device.printerActivity")))
                }
            }
            // Outside the line, so a state that brings the line back is still announced.
            .onChange(of: state.title) { _, title in StudioAnnouncer.shared.announce(title, important: state.tone == .error) }
        }
    }

    /// No home-network printer saved, no report and no Mac pairing.
    var nothingSetUp: Bool {
        device.endpoint == nil && device.snapshot == nil && controller.configuration == nil && !device.isBusy
    }

    private func devicePageActions(_ tabs: [StudioUnderlineTabs<String>.Tab]) -> StudioDevicePageActions? {
        guard !tabs.isEmpty else { return nil }
        let pages = tabs.map { StudioDevicePageActions.Page(value: $0.value, title: $0.title) }
        return StudioDevicePageActions(pages: pages, select: { deviceTab = $0 })
    }

    /// Status · Storage · Firmware · Assistant (+ Hotends when reported). Firmware keeps the value "Update".
    @ViewBuilder func pageTabs(_ tabs: [StudioUnderlineTabs<String>.Tab]) -> some View {
        if !tabs.isEmpty {
            StudioUnderlineTabs("Device pages", selection: $deviceTab,
                                tabs: tabs,
                                height: StudioSize.underlineTabDevice)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    /// `!availableTabs(_:).isEmpty` without its HMS lookup: a report always has tabs.
    private var hasPageTabs: Bool { device.displaySnapshot != nil || device.endpoint != nil || controller.phase == .connected }

    private func availableTabs(_ noticeCodes: [String]) -> [StudioUnderlineTabs<String>.Tab] {
        if let snapshot = device.displaySnapshot {
            return Self.tabs(snapshot, assistantBadge: Self.assistantBadge(shown: noticeCodes, seen: seenNoticeCodes))
        }
        // Navigation does not grant file access. The Storage store still
        // requires current helper capability and exact printer identity.
        if device.endpoint != nil || controller.phase == .connected {
            return [.init(value: "Status", title: "Status", identifier: "device.tab.status"),
                    .init(value: "Storage", title: "Storage", identifier: "device.tab.storage")]
        }
        return []
    }

    /// The notices the Assistant page shows (internal codes left out), by long code.
    private var shownNoticeCodes: [String] {
        guard let snapshot = device.snapshot else { return [] }
        return StudioHMSNotice.notices(snapshot.hms, dictionary: StudioHMSDictionary.forPrinter(
            serial: device.endpoint?.serial, model: snapshot.printerModel, product: snapshot.productName)).shown.map(\.longCode)
    }

    /// Notices not seen yet: opening (or leaving) Assistant marks the current ones seen.
    static func assistantBadge(shown: [String], seen: Set<String>) -> Int {
        shown.filter { !seen.contains($0) }.count
    }

    static func tabs(_ snapshot: StudioPrinterSnapshot, assistantBadge: Int) -> [StudioUnderlineTabs<String>.Tab] {
        var tabs: [StudioUnderlineTabs<String>.Tab] = [
            .init(value: "Status", title: "Status", identifier: "device.tab.status"),
            .init(value: "Storage", title: "Storage", identifier: "device.tab.storage"),
            .init(value: "Update", title: "Firmware", identifier: "device.tab.update"),
            .init(value: "Assistant", title: "Assistant", badge: assistantBadge, reservesBadgeSpace: true, identifier: "device.tab.assistant"),
        ]
        if snapshot.nozzlesReported { tabs.insert(.init(value: "Hotends", title: "Hotends", identifier: "device.tab.hotends"), at: 2) }
        return tabs
    }

    var moreMenu: some View {
        return StudioDeviceActionsMenu(
            state: .init(hasSnapshot: device.snapshot != nil,
                         hasSession: StudioPrinterConnectionAction.hasConnection(device: device, controller: controller),
                         canCheckCamera: device.localPrintAccess() != nil),
            alerts: phone ? nil : alerts,
            actions: .init(connectionSettings: { device.showsConnection = true },
                           printOptions: { showsPrintOptions = true }, calibration: { showsCalibration = true },
                           checkCamera: { cameraCheckRequested = true },
                           disconnect: { StudioPrinterConnectionAction.disconnect(device: device, controller: controller) },
                           connect: { reconnect() },
                           printerAlerts: phone ? { phoneIssuePage = .alerts } : nil), phone: phone)
    }

    #if targetEnvironment(simulator)
    /// Isolated screen tests connect their synthetic Mac with a tap: they count every Mac call, so
    /// nothing may start by itself there. The product has no such button; Studio restores the
    /// saved Companion link when foreground monitoring begins.
    private var testConnectsMac: Bool {
        controller.configuration != nil && !controller.transportIsFresh &&
            ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil &&
            !StudioPrinterConnectionAction.restoresMacLinkInThisProcess
    }
    #else
    private var testConnectsMac: Bool { false }
    #endif

    /// The one connection status: a dot and a word, in the same place whatever happens.
    /// Green needs nothing. Red reconnects on a tap. Yellow opens Connection, which says what is
    /// wrong. Nothing else on this screen reports on the connection; problems are said in the
    /// thin bar at the bottom.
    func connectionStatus(_ connection: StudioPrinterConnectionAction.Presentation) -> some View {
        let busy = connectingSavedPrinter || device.isBusy || controller.phase == .connecting
        let connectsMac = connection.connected && testConnectsMac
        return HStack(spacing: StudioSpace.x8) {
            StudioStatusDot(connection: connection.level)
            VStack(alignment: .leading, spacing: 1) {
                Text(connection.summary).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("device.connection.status")
                if let detail = connection.detail {
                    Text(detail.rawValue).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("device.connection.route")
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            if phone && connection.level != .connected {
                Image(systemName: connection.level == .disconnected ? "arrow.clockwise" : "chevron.right")
                    .font(.footnote.weight(.semibold)).foregroundStyle(StudioColor.accentIcon)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: StudioSize.minimumTarget)
        .overlay {
            if connection.level != .connected || connectsMac {
                Button {
                    switch connection.level {
                    case .attention, .connecting: device.showsConnection = true
                    case .disconnected, .connected: reconnect()
                    }
                } label: { Color.clear.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .disabled(busy && connection.level != .attention && !(phone && connection.level == .connecting))
                .accessibilityLabel(connectsMac ? "Connect Mac" : connection.level == .attention || (phone && connection.level == .connecting) ? "Connection details"
                    : busy || connection.level == .connecting ? "Connecting…"
                    : (device.endpoint != nil ? "Reconnect" : "Add printer"))
                .accessibilityIdentifier("device.connection.open")
            }
        }
    }

    func reconnect() {
        guard !connectingSavedPrinter else { return }
        connectingSavedPrinter = true
        Task {
            defer { connectingSavedPrinter = false }
            switch await StudioPrinterConnectionAction.reconnect(device: device, controller: controller) {
            case .needsPrinterSetup: device.showsConnection = true
            case .started, .needsAttention: break
            }
        }
    }

    // MARK: Printer mode

    /// Mode details live in Printer details, away from everyday controls.
    private var modeItem: some View {
        // A row like Model, Firmware and Serial above it: one type size for the whole section.
        HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x12) {
            Text("Mode").studioFont(.body).foregroundStyle(StudioColor.textPrimary)
            Spacer(minLength: 0)
            Text(StudioDevicePresentation.printerMode(phase: device.phase, remote: device.connectionUsesRemoteAccess,
                                                      hasPrinter: device.endpoint != nil))
                .studioFont(.value).foregroundStyle(StudioColor.textValue).multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("device.mode.line")
        }
    }

    private var modeHelpButton: some View {
        Button(showsModeHelp ? "Hide help" : "How to switch modes") { showsModeHelp.toggle() }
            .studioFont(.footnote)
            .foregroundStyle(StudioColor.textSecondary)
            .buttonStyle(.studioQuiet)
            .accessibilityIdentifier("device.mode.help")
    }

    private var modeHelpCard: some View {
        // Inline help, so a quiet raised tile rather than a bordered card.
        StudioCard(radius: StudioRadius.tile, fill: StudioColor.raised, bordered: false,
                   header: { Text("Printer connection modes").studioFont(.sectionTitle) }) {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                ForEach(StudioDevicePresentation.modeHelp(code: device.reportedSetupModel == nil ? nil : device.snapshot?.printerModel), id: \.title) { item in
                    VStack(alignment: .leading, spacing: StudioSpace.x2) {
                        Text(item.title).studioFont(.rowLabel, weight: .semibold)
                        Text(item.text).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
                Text(StudioDevicePresentation.printerModeFootnote + " Polyform Slicer can't change the mode for you.")
                    .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityIdentifier("device.mode.helpCard")
    }

    /// Show the interruption without starting another connection from the view.
    /// The store owns transient recovery and deliberately stops on access,
    /// certificate or permission failures until the owner retries.
    private func connectionChanged(from old: StudioDeviceStore.Phase, to new: StudioDeviceStore.Phase) {
        switch new {
        case .connected:
            modeDropped = false
        case .reconnecting, .stale:
            if old == .connected { modeDropped = true }
        case .failed:
            if modeDropped || old == .connected { modeDropped = true }
        case .disconnected:
            modeDropped = false
        default:
            break
        }
    }

    // MARK: Pages

    /// `chrome`: the connection lines above the page. The stage layout shows them in its panel.
    @ViewBuilder func page(sideBySide: Bool, monitorWidth: CGFloat, emptyHeight: CGFloat, noticeCodes: [String],
                                   chrome: Bool = true) -> some View {
        if chrome {
            statusLine
        }
        pageBody(sideBySide: sideBySide, monitorWidth: monitorWidth, emptyHeight: emptyHeight, noticeCodes: noticeCodes)
    }

    /// The page itself, one case at a time, each with its type ended there
    /// (studioErased). As one builder the ten cases made a single type some
    /// fifty levels deep, close to what the iPad's main-thread stack can
    /// resolve. Each case keeps the page's own spacing between its parts.
    private func pageBody(sideBySide: Bool, monitorWidth: CGFloat, emptyHeight: CGFloat, noticeCodes: [String]) -> AnyView {
        func part<Content: View>(@ViewBuilder _ content: () -> Content) -> AnyView {
            VStack(alignment: .leading, spacing: StudioSpace.gutter, content: content)
                .frame(maxWidth: .infinity, alignment: .leading).studioErased()
        }
        let waiting = Label("Waiting for the printer's first report.", systemImage: "clock")
            .foregroundStyle(StudioColor.textSecondary)
            .accessibilityIdentifier("device.firstReport.waiting")
        if !device.statusIsFresh, let snapshot = device.displaySnapshot, deviceTab != "Status" {
            return part {
                errorBanner
                lastReportedPage(snapshot)
            }
        }
        if let snapshot = device.snapshot, deviceTab == "Update" {
            return part { errorBanner; StudioFirmwarePage(device: device, snapshot: snapshot) }
        }
        if device.snapshot != nil, deviceTab == "Assistant" {
            return part { errorBanner; StudioAssistantPage(device: device) }
        }
        if device.snapshot == nil, device.displaySnapshot == nil, device.endpoint != nil, controller.phase != .connected {
            guard deviceTab == "Status" else { return part { waiting } }
            return part {
                status(nil, sideBySide: sideBySide, monitorWidth: monitorWidth, noticeCodes: [])
                    .disabled(true)
                statusSurface { waiting }
            }
        }
        if hasPageTabs, deviceTab == "Storage" {
            return part {
                errorBanner
                StudioStoragePage(device: device, lanPrinter: lanPrinter, controller: controller,
                                  openConnectionSetup: { device.showsConnection = true })
            }
        }
        if let snapshot = device.snapshot, deviceTab == "Hotends" {
            return part { errorBanner; StudioHotendsPage(device: device, snapshot: snapshot) }
        }
        if let snapshot = device.displaySnapshot {
            return part { status(snapshot, sideBySide: sideBySide, monitorWidth: monitorWidth, noticeCodes: noticeCodes) }
        }
        if controller.phase == .connected {
            return part { status(nil, sideBySide: sideBySide, monitorWidth: monitorWidth, noticeCodes: noticeCodes) }
        }
        // Centred in the space below the bar (the lines above it, if any, push it down a little).
        return part { emptyState.frame(maxWidth: .infinity, minHeight: max(0, emptyHeight - (device.endpoint != nil ? 60 : 0))) }
    }

    /// A page from the last report, shown dimmed while the printer is out of reach.
    @ViewBuilder private func lastReportedPage(_ snapshot: StudioPrinterSnapshot) -> some View {
        if deviceTab == "Update" {
            StudioFirmwarePage(device: device, snapshot: snapshot, displayOnly: true).disabled(true).opacity(0.65)
        } else if deviceTab == "Assistant" {
            StudioAssistantPage(device: device, displayOnlySnapshot: snapshot).disabled(true).opacity(0.65)
        } else if deviceTab == "Storage" {
            StudioStoragePage(device: device, lanPrinter: lanPrinter, controller: controller,
                openConnectionSetup: { device.showsConnection = true }, displayOnly: true).disabled(true).opacity(0.65)
        } else if deviceTab == "Hotends" {
            StudioHotendsPage(device: device, snapshot: snapshot, displayOnly: true).disabled(true).opacity(0.65)
        }
    }

    /// Connection trouble, for the notice bar. The connection button owns retry progress, so
    /// nothing is said while a route is being tried.
    private var connectionNotice: String? {
        let recovering = [.connecting, .authenticating, .awaitingStatus, .reconnecting].contains(device.phase)
        return recovering ? nil : device.message
    }
    private var printConnectionNotice: String? {
        let recovering = [.connecting, .authenticating, .awaitingStatus, .reconnecting].contains(device.phase)
        guard !recovering, controller.phase == .unavailable, controller.connectionRecovery != .reconnecting,
              !device.statusIsFresh, let message = controller.message, message != device.message else { return nil }
        return message
    }

    /// The printer's own error (print_error) with Bambu's recovery actions, full width.
    @ViewBuilder var errorBanner: some View {
        if device.snapshot != nil && device.statusIsFresh {
            // Steps aside for 8007/C006 only where the filament-change card shows them.
            StudioPrinterErrorBanner(device: device, filamentCardShown: deviceTab == "Status" && reportContext.isCurrent,
                                     assistantShown: deviceTab == "Assistant", open: openFromBanner)
        } else if let snapshot = device.displaySnapshot, !device.statusIsFresh,
                  let previous = StudioPrinterErrorPresentation(printError: snapshot.printError,
                    dictionary: StudioHMSDictionary.forPrinter(serial: device.endpoint?.serial, model: snapshot.printerModel, product: snapshot.productName)) {
            // This is a past report only; never expose its action buttons.
            Label(previous.message, systemImage: "exclamationmark.triangle")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("device.lastReport.alert")
        }
    }

    /// The banner's navigation buttons: the camera, Assistant or Hotends.
    func openFromBanner(_ destination: StudioPrinterErrorAction.Effect) {
        if phone {
            switch destination {
            case .showAssistant: phoneIssuePage = .alerts
            case .hotendRack: phoneIssuePage = device.snapshot?.nozzlesReported == true ? .hotends : .alerts
            case .liveView:
                phoneIssuePage = nil
                playCameraForOwner()
            default: break
            }
            return
        }
        switch destination {
        case .showAssistant: deviceTab = "Assistant"
        case .hotendRack: deviceTab = device.snapshot?.nozzlesReported == true ? "Hotends" : "Status"
        case .liveView:
            deviceTab = "Status"
            playCameraForOwner()
        default: break
        }
    }

    @ViewBuilder private func status(_ snapshot: StudioPrinterSnapshot?, sideBySide: Bool, monitorWidth: CGFloat,
                                     noticeCodes: [String]) -> some View {
        // Each card ends its own type (studioErased): together they nested too deep for the iPad's stack.
        errorBanner
        if sideBySide {
            HStack(alignment: .top, spacing: StudioSpace.gutter) {
                cameraHero(snapshot).studioErased()
                    .frame(width: monitorWidth, alignment: .leading)
                controlsCard(snapshot, noticeCodes: noticeCodes, fillsHeight: true).studioErased()
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .fixedSize(horizontal: false, vertical: true)
            if let snapshot { statusSurface(padding: StudioSpace.x8) { filamentPanel(snapshot).studioErased() } }
        } else {
            cameraHero(snapshot).studioErased()
            controlsCard(snapshot, noticeCodes: noticeCodes).studioErased()
            if let snapshot { statusSurface { filamentPanel(snapshot).studioErased() } }
        }
    }

    private func cameraHero(_ snapshot: StudioPrinterSnapshot?) -> some View {
        // Controller publishes its own connection state, not the nested
        // camera store's phases. Observe both players at the surface boundary
        // so the summary changes with the image, without a later status poll.
        StudioDeviceCameraPhase(companion: controller.camera, direct: lanCamera) { showsVideo in
            StudioDeviceCameraHero(showsVideo: showsVideo,
                                   camera: { camera(divider: false) }, summary: {
                if controllerOnly, controller.currentObservedPrint != nil || matchedControlTask != nil {
                    controllerPrintCard(divider: false)
                } else if let status = currentMacStatus {
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        Text(status.heading).studioFont(.sectionTitle)
                            .accessibilityIdentifier("device.job.state")
                        if let detail = status.jobText { Text(detail).studioFont(.footnote) }
                    }
                } else if let snapshot {
                    printCard(snapshot, divider: false)
                } else {
                    Text("Waiting for printer status").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                        .accessibilityIdentifier("device.job.waiting")
                }
            })
        }
    }

    private var currentMacStatus: StudioDevicePresentation.CurrentPrinterStatus? {
        let status = StudioDevicePresentation.currentPrinterStatus(device: device, controller: controller)
        return status?.source == .mac ? status : nil
    }

    private func controlsCard(_ snapshot: StudioPrinterSnapshot?, noticeCodes: [String], fillsHeight: Bool = false) -> some View {
        statusSurface(fillsHeight: fillsHeight) {
            VStack(alignment: .leading, spacing: StudioSpace.x16) {
                StudioDeviceSectionTitle("Printer")
                temperatureSection(snapshot)
                Divider().overlay(StudioColor.divider)
                VStack(spacing: 0) {
                    controlDetailRow(.motion, snapshot: snapshot, systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                    Divider().overlay(StudioColor.divider)
                    controlDetailRow(.fans, snapshot: snapshot, systemImage: "fan")
                }
                // Beside a taller camera column the footer sits at the card's bottom.
                if fillsHeight { Spacer(minLength: 0) }
                if showsJobDetails(snapshot) {
                    Divider().overlay(StudioColor.divider)
                    jobDetails(snapshot)
                }
                Divider().overlay(StudioColor.divider)
                if let snapshot, !confirmedStoppedTask { preparationChecklist(snapshot) }
                if hotendRackNeedsReview { hotendLine }
                if let snapshot {
                    if noticeCodes.isEmpty {
                        if !hotendRackNeedsReview {
                            Label(reportContext.isCurrent ? "No reported alerts" : "Printer alerts are out of date",
                                  systemImage: reportContext.isCurrent ? "checkmark.circle" : "clock")
                                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        }
                    } else {
                        Button { deviceTab = "Assistant" } label: {
                            Label("Printer alerts · \(noticeCodes.count)", systemImage: "exclamationmark.circle")
                        }
                        .buttonStyle(.studioQuiet).accessibilityIdentifier("device.notices.open")
                    }
                    if !confirmedStoppedTask, let activity = StudioDevicePresentation.activity(snapshot) {
                        activityLine(activity, paused: StudioDevicePresentation.activityIsPause(snapshot))
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("controls.card")
    }

    private func controlDetailRow(_ tab: StudioDeviceControlsTab, snapshot: StudioPrinterSnapshot?, systemImage: String) -> some View {
        Button {
            controlsTab = tab
            controlDetailsOpen = true
        } label: {
            HStack(spacing: StudioSpace.x12) {
                Label(tab.title, systemImage: systemImage)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(StudioColor.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("controls.tab." + tab.rawValue)
        .accessibilityAddTraits(controlDetailsOpen && controlsTab == tab ? .isSelected : [])
        .popover(isPresented: Binding(
            get: { controlDetailsOpen && controlsTab == tab },
            set: { if !$0 && controlsTab == tab { controlDetailsOpen = false } }
        )) {
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                Text(tab.title).studioFont(.sectionTitle)
                ScrollView {
                    controlSection(snapshot, divider: false)
                        // Reserve room for the native switch's drawing beyond
                        // its SwiftUI frame, inside the popover scroll viewport.
                        .padding(.horizontal, StudioSpace.x8)
                }
                Button("Done") { controlDetailsOpen = false }
                    .buttonStyle(.studioSecondary)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .accessibilityIdentifier("controls.details.done")
            }
            .padding(StudioSpace.x16)
            .frame(width: 400, height: 600, alignment: .topLeading)
            .presentationCompactAdaptation(.popover)
        }
    }

    /// Only report-bound facts belong here. The open slicer project is not
    /// evidence of the printer's current file, weight, thumbnail or sender.
    private func showsJobDetails(_ snapshot: StudioPrinterSnapshot?) -> Bool {
        guard let snapshot, !controllerOnly else { return true }
        return StudioPrintControlReport(snapshot).speedLevel != nil
    }

    private func jobDetails(_ snapshot: StudioPrinterSnapshot?) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            if let snapshot, !controllerOnly {
                // The camera summary owns the job name and state. Only the
                // distinct reported speed belongs beside the controls.
                if let speed = StudioPrintControlReport(snapshot).speedLevel {
                    HStack(spacing: StudioSpace.x12) {
                        Label("Print speed", systemImage: "speedometer")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        Spacer(minLength: StudioSpace.x8)
                        Text(speed.title).studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                    }
                }
            } else {
                Text("Print job").studioFont(.sectionTitle).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    if let task = matchedControlTask {
                        Text(StudioDevicePresentation.isControllerStagedJob(task.filename) ? "Prepared plate" : task.filename)
                            .studioFont(.bodyStrong).fixedSize(horizontal: false, vertical: true)
                    } else if let status = currentMacStatus {
                        Text(status.jobText ?? status.heading).studioFont(.bodyStrong)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("No print details reported").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("device.job.details")
    }

    /// Presentation only: retain each section's existing accessibility identity.
    private func statusSurface<Content: View>(fillsHeight: Bool = false, padding: CGFloat = StudioSpace.x16, @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous)
                .strokeBorder(StudioColor.panelBorder, lineWidth: 0.5))
    }

    var cameraRoute: StudioCameraRoute {
        Self.cameraRoute(device: device, controller: controller)
    }

    private static func cameraRoute(device: StudioDeviceStore, controller: StudioControllerStore) -> StudioCameraRoute {
        let localReady = device.cameraAccess().map {
            StudioCameraAccessCheck.cameraURL(device.snapshot, host: $0.host) != nil
        } ?? false
        let cameraAtHome = device.cameraAccess()?.remote == false && localReady
        let macReady = controller.cameraAvailable && (!controller.connectionUsesRemoteAccess || !cameraAtHome)
        return .select(companionReady: macReady, localReady: localReady,
                       fixture: StudioDeviceUIFixture.activeName != nil)
    }

    /// Setup is offered only when no connection can carry the camera.
    var cameraReadiness: StudioCameraReadiness {
        .evaluate(route: cameraRoute, printerPhase: device.phase, hasSavedPrinter: device.endpoint != nil)
    }

    /// Home video may continue across Device pages. Away video closes
    /// when its tile is left, except while that picture is open full screen.
    @ViewBuilder func camera(divider: Bool) -> some View {
        if isAwayCamera {
            awayCamera(divider: divider)
        } else {
            standardCamera(divider: divider)
        }
    }

    var isAwayCamera: Bool {
        switch cameraRoute {
        case .direct: return device.cameraAccess()?.remote == true
        case .companion: return controller.connectionUsesRemoteAccess
        case .unavailable: return false
        }
    }

    private func awayCamera(divider: Bool) -> some View {
        StudioAwayCameraTile(companion: controller.camera, direct: lanCamera,
                             usesDirect: cameraRoute == .direct, source: cameraSource,
                             loadInitialStill: Self.cameraAutoPlayAllowed && cameraWantsLive &&
                                !cameraCheckRequested && !cameraCheckInProgress,
                             startingLive: awayLiveRequest != nil,
                             liveVideo: { standardCamera(divider: divider).studioErased() },
                             refresh: refreshAwayStill, watch: watchAwayCamera,
                             close: stopAwayCameraWhenTileCloses)
    }

    private func stopAwayCameraWhenTileCloses() {
        guard !showsCameraFullScreen, !showsDirectCameraFullScreen else { return }
        awayLiveRequest = nil
        controller.camera.stop()
        lanCamera.stop()
    }

    private func refreshAwayStill() {
        guard isAwayCamera, awayLiveRequest == nil, scenePhase == .active, isWorkspaceActive() else { return }
        if cameraRoute == .direct, let access = device.cameraAccess(),
           let url = StudioCameraAccessCheck.cameraURL(device.snapshot, host: access.host) {
            playDirectCamera(expectedSession: access.session, expectedURL: url, still: true)
        } else {
            playMacCamera(still: true)
        }
    }

    private struct AwayLiveRequest: Equatable {
        let id = UUID()
        let source: String
    }

    private func watchAwayCamera() {
        guard awayLiveRequest == nil, isAwayCamera, scenePhase == .active, isWorkspaceActive() else { return }
        let refreshing = cameraRoute == .direct ? lanCamera.capturingAwayStill : controller.camera.capturingAwayStill
        if refreshing, let source = cameraSource {
            awayLiveRequest = AwayLiveRequest(source: source)
        } else {
            playFromAwayWatch()
        }
    }

    private func canStartAwayLive(_ request: AwayLiveRequest) -> Bool {
        !Task.isCancelled && awayLiveRequest == request && cameraSource == request.source &&
            isAwayCamera && scenePhase == .active && isWorkspaceActive() && !cameraCheckRequested && !cameraCheckInProgress
    }

    private func startRequestedAwayLive(_ request: AwayLiveRequest) async {
        defer { if awayLiveRequest == request { awayLiveRequest = nil } }
        guard canStartAwayLive(request) else { return }
        // Both transports admit only one viewer. Release the still before
        // starting live, even when its first frame never arrived.
        if cameraRoute == .direct {
            await lanCamera.stopAndWait()
        } else {
            await controller.camera.stop(preservingAwayPreview: true)?.value
        }
        guard canStartAwayLive(request) else { return }
        playFromAwayWatch()
    }

    private func playFromAwayWatch() {
        let workspaceIsCurrent = isWorkspaceActive
        playCameraForOwner(retryFirstPictureWhile: { [weak device, weak controller] in
            guard let device, let controller, workspaceIsCurrent() else { return false }
            return Self.cameraRoute(device: device, controller: controller) == .companion
        })
    }

    @ViewBuilder private func standardCamera(divider: Bool) -> some View {
        // Synthetic Device fixtures must never start the real LAN camera,
        // even if an old simulator preference selected that route.
        if cameraRoute == .direct, let access = device.cameraAccess(),
           let reportedURL = StudioCameraAccessCheck.cameraURL(device.snapshot, host: access.host) {
            // Home or away: the same route as the printer session.
            StudioLANCameraView(player: lanCamera, start: {
                cameraWantsLive = true
                playDirectCamera(expectedSession: access.session, expectedURL: reportedURL)
            }, stopsOnDisappear: false, divider: divider, hero: true,
               onOwnerStop: { cameraWantsLive = false },
               onFullScreen: { presentCameraViewer(direct: true) }, light: cameraLight,
               preservesAwayPreview: access.remote)
        } else if cameraReadiness == .waitingForPrinter {
            // The printer connection is still coming up and will carry the
            // camera: one status line, not a separate setup step.
            StudioCameraHero(live: false, connecting: false, stopping: false, unavailable: false, message: nil,
                             imageIdentifier: "device.camera.image", play: {}, stop: {},
                             waitingTitle: "Waiting for the printer connection…") { Color.clear }
        } else {
            macCamera(divider: divider)
        }
    }

    private struct CameraAutoPlayTrigger: Equatable {
        let source: String?
        let wantsLive: Bool
        let idle: Bool
        let foreground: Bool
        let checkBusy: Bool
    }

    /// Changes whenever the camera might start by itself.
    private var cameraAutoPlayTrigger: CameraAutoPlayTrigger {
        .init(source: cameraAutoPlaySource, wantsLive: cameraWantsLive,
              idle: lanCamera.phase == .stopped && controller.camera.phase == .stopped,
              foreground: scenePhase == .active, checkBusy: cameraCheckRequested || cameraCheckInProgress)
    }

    /// The connection that can carry the camera right now (nil: none). In
    /// memory only; never logged.
    private var cameraAutoPlaySource: String? { isAwayCamera ? nil : cameraSource }

    private var cameraSource: String? {
        switch cameraRoute {
        case .direct:
            guard let access = device.cameraAccess(),
                  let url = StudioCameraAccessCheck.cameraURL(device.snapshot, host: access.host) else { return nil }
            return "direct|" + access.session.uuidString + "|" + url
        case .companion:
            guard controller.cameraAvailable,
                  let report = controller.status, let printer = report.printer else { return nil }
            let locality = controller.connectionUsesRemoteAccess ? "away" : "home"
            return "mac|" + locality + "|" + report.controller_id.uuidString + "|" + report.session_id.uuidString + "|" + printer.id
        case .unavailable:
            return nil
        }
    }

    /// UI tests count camera starts; only an explicit Play may start one there.
    private static let cameraAutoPlayAllowed = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] == nil

    func autoPlayCameraIfWanted() {
        guard Self.cameraAutoPlayAllowed, isWorkspaceActive() else { return }
        let source = cameraAutoPlaySource
        guard StudioCameraAutoPlay.shouldStart(wantsLive: cameraWantsLive, source: source, alreadyStarted: cameraAutoPlayedSource,
                                               playersIdle: lanCamera.phase == .stopped && controller.camera.phase == .stopped,
                                               foreground: scenePhase == .active,
                                               checkBusy: cameraCheckRequested || cameraCheckInProgress) else { return }
        cameraAutoPlayedSource = source
        switch cameraRoute {
        case .direct:
            guard let access = device.cameraAccess(),
                  let url = StudioCameraAccessCheck.cameraURL(device.snapshot, host: access.host) else { return }
            playDirectCamera(expectedSession: access.session, expectedURL: url)
        case .companion:
            playMacCamera()
        case .unavailable:
            break
        }
    }

    /// An explicit "show the camera" from elsewhere on the page (the error banner).
    private func playCameraForOwner(retryFirstPictureWhile: (() -> Bool)? = nil) {
        switch cameraRoute {
        case .direct:
            guard lanCamera.phase != .live, lanCamera.phase != .connecting, let access = device.cameraAccess(),
                  let url = StudioCameraAccessCheck.cameraURL(device.snapshot, host: access.host) else { return }
            cameraWantsLive = true
            playDirectCamera(expectedSession: access.session, expectedURL: url)
        case .companion:
            let phase = controller.camera.phase
            guard controller.cameraAvailable, phase != .live, phase != .connecting else { return }
            cameraWantsLive = true
            playMacCamera(retryFirstPictureWhile: retryFirstPictureWhile)
        case .unavailable:
            break
        }
    }

    private func requestCameraSetup(_ action: StudioCameraSetupAction) {
        switch action {
        case .connection:
            cameraSetupContinuation = .connection
        case .check:
            cameraSetupContinuation = .check
        case .view:
            if controller.cameraAvailable, let report = controller.status, let printer = report.printer {
                cameraSetupContinuation = .companion(controller: report.controller_id, session: report.session_id, printer: printer.id)
            } else if cameraRoute == .direct, let access = device.cameraAccess(),
                      let url = StudioCameraAccessCheck.cameraURL(device.snapshot, host: access.host) {
                cameraSetupContinuation = .direct(session: access.session, url: url)
            } else { return }
        }
        showsCameraSetup = false
    }

    private func continueCameraSetup() {
        let continuation = cameraSetupContinuation
        cameraSetupContinuation = nil
        guard scenePhase == .active, isWorkspaceActive() else { return }
        switch continuation {
        case .connection:
            device.showsConnection = true
        case .companion(let controllerID, let session, let printer):
            guard let report = controller.status, report.controller_id == controllerID,
                  report.session_id == session, report.printer?.id == printer else { return }
            cameraWantsLive = true
            playMacCamera()
        case .direct(let session, let url):
            guard cameraRoute == .direct else { return }
            cameraWantsLive = true
            playDirectCamera(expectedSession: session, expectedURL: url)
        case .check:
            cameraCheckRequested = true // Presents the existing one-check prompt; no request yet.
        case nil: break
        }
    }

    private func playDirectCamera(expectedSession: UUID, expectedURL: String, still: Bool = false) {
        guard !cameraCheckInProgress, !cameraCheckRequested, controller.camera.phase == .stopped,
              let current = device.cameraAccess(), current.session == expectedSession,
              let currentURL = StudioCameraAccessCheck.cameraURL(device.snapshot, host: current.host),
              currentURL == expectedURL else { return }
        var url = currentURL
        if let accepted = try? JSONDecoder().decode(StudioCameraAcceptedEndpoint.self, from: acceptedCameraEndpointData),
           accepted.matches(host: current.host, serial: current.serial, reportedURL: currentURL) {
            url = accepted.acceptedURL
        }
        lanCamera.start(host: current.host, serial: current.serial, accessCode: current.accessCode, chain: current.chain,
                        url: url, remote: current.remote, still: still, measurePhone: phone)
    }

    private func rememberAcceptedCamera(_ accepted: StudioCameraAcceptedEndpoint) {
        guard let access = device.localPrintAccess(),
              let reported = StudioCameraAccessCheck.cameraURL(device.snapshot, host: access.host),
              accepted.matches(host: access.host, serial: access.serial, reportedURL: reported),
              let data = try? JSONEncoder().encode(accepted) else { return }
        acceptedCameraEndpointData = data
    }

    private func playMacCamera(still: Bool = false, retryFirstPictureWhile: (() -> Bool)? = nil) {
        guard !cameraCheckInProgress, !cameraCheckRequested, lanCamera.phase == .stopped else { return }
        controller.playCamera(still: still, measurePhone: phone, retryFirstPictureWhile: retryFirstPictureWhile)
    }

    private var framedCamera: StudioFramedCamera? {
        switch cameraRoute {
        case .direct: return device.endpoint.map { .direct(serial: $0.serial) }
        case .companion:
            guard let report = controller.status, let printer = report.printer else { return nil }
            return .companion(controller: report.controller_id, printer: printer.id)
        case .unavailable: return nil
        }
    }

    private func presentCameraViewer(direct: Bool) {
        cameraInspection.select(framedCamera)
        if direct { showsDirectCameraFullScreen = true }
        else { showsCameraFullScreen = true }
    }

    private func stopCamerasForSourceChange(closeViewer: Bool = true) {
        awayLiveRequest = nil
        controller.camera.stop()
        lanCamera.stop()
        if closeViewer {
            showsCameraFullScreen = false
            showsDirectCameraFullScreen = false
        }
        // The next source (a reconnect) gets its own try at the owner's choice.
        cameraAutoPlayedSource = nil
    }

    private func macCamera(divider: Bool) -> some View {
        StudioCameraView(camera: controller.camera, available: controller.cameraAvailable,
                         play: { cameraWantsLive = true; playMacCamera() },
                         openTimelapse: phone ? openPhoneTimelapse : (!hasPageTabs ? nil : { deviceTab = "Storage" }),
                         openRecording: phone || !hasPageTabs ? nil : { deviceTab = "Storage" }, light: cameraLight,
                         onFullScreen: openCameraFullScreen ?? (controller.cameraAvailable ? { presentCameraViewer(direct: false) } : nil),
                         onSetup: { showsCameraSetup = true }, onOwnerStop: { cameraWantsLive = false },
                         stopsOnDisappear: false, preservesAwayPreview: controller.connectionUsesRemoteAccess,
                         divider: divider, onSurface: true, hero: true)
    }

    private func filamentPanel(_ snapshot: StudioPrinterSnapshot) -> some View {
        StudioDeviceFilamentPanel(device: device, snapshot: snapshot,
                                  openSheet: { filamentSheet = $0 }, divider: false)
            .disabled(!device.statusIsFresh)
    }

    /// Always in view above the tabs: one row of heater tiles (tap to set a
    /// target with this iPad's connection; reported values otherwise).
    @ViewBuilder private func temperatureSection(_ snapshot: StudioPrinterSnapshot?) -> some View {
        if let snapshot {
            StudioPrintControlPanel(device: device, snapshot: snapshot, readOnly: !device.canSendControlCommands, divider: false,
                                    tab: .temperature, compactTemperatures: true,
                                    activityOutcome: device.canSendControlCommands ? activityOutcomeBinding : nil)
        } else {
            Text("Temperatures haven't been reported yet.").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
        }
    }

    @ViewBuilder private func controlSection(_ snapshot: StudioPrinterSnapshot?, divider: Bool) -> some View {
        if let snapshot, !device.statusIsFresh {
            StudioPrintControlPanel(device: device, snapshot: snapshot, readOnly: true, displayOnly: true,
                                    divider: divider, tab: controlsTab)
        } else if device.canSendControlCommands, let snapshot {
            StudioPrintControlPanel(device: device, snapshot: snapshot, divider: divider, tab: controlsTab, activityOutcome: activityOutcomeBinding)
        } else {
            macControlCard(divider: false)
        }
    }

    // MARK: Print card

    private func printCard(_ snapshot: StudioPrinterSnapshot, divider: Bool) -> some View {
        let active = StudioDevicePresentation.isActiveJob(snapshot) && !confirmedStoppedTask
        let heading = active ? StudioDevicePresentation.jobDisplayTitle(snapshot, isCurrent: reportContext.isCurrent)
            : StudioDevicePresentation.idleHeading(snapshot, isCurrent: reportContext.isCurrent, stopped: confirmedStoppedTask)
        let state = confirmedStoppedTask ? "Stopped" : reportContext.jobState(snapshot)
        // "Last print failed" already says the state; don't repeat "Print failed" under it.
        let headingIsState = !active && (heading == state || (snapshot.state == "FAILED" && reportContext.isCurrent && !confirmedStoppedTask))
        @ViewBuilder func reportContent() -> some View {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x12) {
                Text(heading)
                    .studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(headingIsState ? "device.job.state" : "device.job.title")
                Spacer(minLength: StudioSpace.x8)
                if active, let progress = snapshot.progress {
                    Text(StudioDevicePresentation.number(progress) + "%")
                        .studioFont(.heroValue, monospacedDigits: true)
                        .foregroundStyle(reportContext.isCurrent ? StudioColor.textPrimary : StudioColor.textSecondary)
                        .accessibilityLabel(reportContext.progressTitle)
                        .accessibilityValue(StudioDevicePresentation.number(progress) + " percent")
                        .accessibilityIdentifier("device.job.progress")
                }
            }
            if !headingIsState && (active || !reportContext.isCurrent || snapshot.state != "IDLE" || confirmedStoppedTask) {
                jobLine(snapshot, active: active)
            }
            if !active, let idle = StudioDevicePresentation.idleJobText(snapshot) {
                Text(idle).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("device.job.idle")
            }
            if active, let progress = snapshot.progress {
                GeometryReader { bar in
                    ZStack(alignment: .leading) {
                        Capsule().fill(StudioColor.control)
                        Capsule().fill(reportContext.isCurrent ? StudioColor.accent : StudioColor.textMuted)
                            .frame(width: bar.size.width * min(1, max(0, progress / 100)))
                    }
                }
                .frame(height: 6).accessibilityHidden(true)
            }
            }
        }
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            if active && !dynamicTypeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: StudioSpace.x16) {
                        reportContent().frame(minWidth: 500, maxWidth: .infinity, alignment: .leading)
                        jobControls(snapshot).fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        reportContent()
                        jobControls(snapshot)
                    }
                }
            } else {
                reportContent()
                jobControls(snapshot)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.job.card")
    }

    /// "Printing · Layer 112 / 240 · 1h 02m remaining · done 7:46 PM"
    private func jobLine(_ snapshot: StudioPrinterSnapshot, active: Bool) -> some View {
        let state = Text(confirmedStoppedTask ? "Stopped" : reportContext.jobState(snapshot))
            .studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.textSecondary)
            .accessibilityIdentifier("device.job.state")
        let layer = snapshot.currentLayer.map { "Layer \($0)" + (snapshot.totalLayers.map { " / \($0)" } ?? "") }
        let remaining = active ? reportContext.remainingTime(snapshot) : nil
        let finish = active ? StudioDevicePresentation.finishTime(snapshot, reportedAt: device.lastStatusDate,
                                                                   isCurrent: reportContext.isCurrent) : nil
        @ViewBuilder func parts() -> some View {
            state
            if active, let layer {
                Text(layer).studioFont(.footnote, monospacedDigits: true).foregroundStyle(StudioColor.textValue)
            }
            if let remaining {
                Text(remaining).studioFont(.footnote, monospacedDigits: true).foregroundStyle(StudioColor.textValue)
                    .accessibilityIdentifier("device.job.remaining")
            }
            if let finish {
                Text(finish).studioFont(.footnote, monospacedDigits: true).foregroundStyle(StudioColor.textValue)
                    .accessibilityIdentifier("device.job.finish")
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: StudioSpace.x12) { parts() }
            VStack(alignment: .leading, spacing: StudioSpace.x4) { parts() }
        }
    }

    // MARK: Pause / Stop (one pair, whichever connection is up)

    @ViewBuilder func jobControls(_ snapshot: StudioPrinterSnapshot?, phoneSpeed: AnyView? = nil) -> some View {
        let actionLayout = phone && dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
            : AnyLayout(HStackLayout(spacing: phone ? StudioSpace.x8 : StudioSpace.x12))
        if matchedControlTask == nil, device.canSendControlCommands, reportContext.isCurrent, let snapshot {
            let report = StudioPrintControlReport(snapshot)
            if report.isPrinting {
                let stopReason = StudioPrintControlRules.gate(.stop, report).reason
                let needsIdentity = stopReason == nil && device.currentStopTarget == nil
                actionLayout {
                    if report.jobState == 6 {
                        working("Pausing…", id: "device.job.pausing")
                    } else if report.isPaused {
                        jobButton("Resume", symbol: "play.fill", id: "device.job.resume", destructive: false,
                                  reason: StudioPrintControlIdentityReason.reason(.resume, identityBlock: device.identityChangeBlock, existing: StudioPrintControlRules.gate(.resume, report).reason)) { sendJob(.resume, snapshot) }
                    } else {
                        jobButton("Pause", symbol: "pause.fill", id: "device.job.pause", destructive: false,
                                  reason: StudioPrintControlRules.gate(.pause, report).reason) { sendJob(.pause, snapshot) }
                    }
                    if report.jobState == 11 {
                        working("Stopping…", id: "device.job.stopping")
                    } else if device.waitingForStop {
                        working("Checking Stop…", id: "device.job.checkingStop")
                    } else {
                        jobButton("Stop", symbol: "stop.fill", id: "device.job.stop", destructive: true,
                                  reason: needsIdentity ? "Recheck the print ID or stop at the printer." : stopReason) {
                            if let target = device.currentStopTarget {
                                pendingStopTask = nil; pendingLocalStop = target; confirmingStop = true
                            }
                        }
                    }
                    if let phoneSpeed { phoneSpeed }
                    if !boardShowing && !phone { Spacer(minLength: 0) }
                }
                if needsIdentity && !device.waitingForStop {
                    Button { device.recheckStopIdentity() } label: {
                        Label(device.checkingStopIdentity ? "Checking print ID…" : "Recheck print ID to enable Stop",
                              systemImage: "arrow.clockwise")
                            .studioFont(.footnote, weight: .semibold)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minHeight: 44)
                    }
                    .disabled(device.checkingStopIdentity)
                    .accessibilityHint("Requests status only. You can also stop at the printer.")
                    .accessibilityIdentifier("device.job.recheckStop")
                } else if phone && report.jobState != 11, let stopReason {
                    stopUnavailable(stopReason)
                }
                if report.isPaused && report.resumeBlockedOnPrinter {
                    Text(StudioPrinterSnapshot.resumeOnPrinterText).studioFont(.caption).foregroundStyle(StudioColor.textMuted)
                        .accessibilityIdentifier("device.job.resumeBlocked")
                }
            } else if let phoneSpeed {
                phoneSpeed
            }
        } else if let task = matchedControlTask, ["PREPARE", "RUNNING", "PAUSE"].contains(task.state) {
            actionLayout {
                if task.state == "RUNNING" || task.state == "PAUSE" {
                    let action: StudioControllerTaskAction = task.state == "PAUSE" ? .resume : .pause
                    jobButton(action.title, symbol: action == .resume ? "play.fill" : "pause.fill", id: "device.job." + action.rawValue,
                              destructive: false, reason: controller.canControlTask(action) ? nil :
                                (action == .resume ? controller.modelIdentityChangeBlock : nil) ?? "Waiting for the print connection.") {
                        performTaskControl(action, expected: task)
                    }
                }
                jobButton("Stop", symbol: "stop.fill", id: "device.job.stop", destructive: true,
                          reason: controller.canControlTask(.stop) ? nil : "Waiting for the print connection.") {
                    pendingLocalStop = nil; pendingStopTask = task; confirmingStop = true
                }
                if let phoneSpeed { phoneSpeed }
                if !boardShowing && !phone { Spacer(minLength: 0) }
            }
            if phone && !controller.canControlTask(.stop) {
                stopUnavailable("Waiting for the current print to be confirmed by Companion.")
            }
        } else if controller.taskControlAttempt?.isUnresolved != true && !confirmedStoppedTask,
                  snapshot.map(StudioDevicePresentation.isActiveJob) ?? (controller.currentObservedPrint != nil) {
            Text(printControlsAvailabilityText)
                .studioFont(.caption).foregroundStyle(StudioColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("device.job.controlsUnavailable")
            if let phoneSpeed { phoneSpeed }
        } else if let phoneSpeed {
            phoneSpeed
        }
    }

    private func stopUnavailable(_ reason: String) -> some View {
        Text("Stop unavailable. " + reason)
            .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("device.job.stopReason")
    }

    private func jobButton(_ title: String, symbol: String, id: String, destructive: Bool, reason: String?,
                           action: @escaping () -> Void) -> some View {
        let busy = device.controlCommandInFlight != nil
        let unavailable = reason != nil || busy
        return Group {
            if phone {
                // Pause grey, Resume solid, Stop on a red tint in the iPhone's print actions.
                let resume = id == "device.job.resume"
                Button(action: action) {
                    Label(title, systemImage: symbol).studioPhoneFont(16, relativeTo: .body, weight: .semibold)
                        .foregroundStyle(unavailable ? StudioColor.textDisabled
                                         : destructive ? StudioColor.danger : resume ? StudioColor.surface : StudioColor.textPrimary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? StudioSpace.x8 : 0)
                        .frame(maxWidth: .infinity).frame(minHeight: 46)
                        .background(unavailable ? StudioColor.control
                                    : destructive ? StudioColor.danger.opacity(0.16) : resume ? StudioColor.textPrimary : StudioColor.control,
                                    in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            } else if boardShowing {
                // The board's wide capsules: Pause grey, Resume solid, Stop on a red tint.
                let resume = id == "device.job.resume"
                Button(action: action) {
                    Label(title, systemImage: symbol).font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(unavailable ? StudioColor.textDisabled
                                         : destructive ? StudioColor.dangerText : resume ? StudioColor.surface : StudioColor.textPrimary)
                        .lineLimit(1)
                        .frame(maxWidth: destructive ? nil : .infinity).frame(width: destructive ? 132 : nil, height: 52)
                        .background(unavailable ? StudioColor.control
                                    : destructive ? StudioColor.danger.opacity(0.12) : resume ? StudioColor.textPrimary : StudioColor.control,
                                    in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            } else if stageShowing {
                // One solid button; Stop is a plain red word (owner's pick, 10 Nov 2026).
                Button(action: action) {
                    if destructive {
                        Text(title).font(.system(size: 15, weight: .medium))
                            .foregroundStyle(unavailable ? StudioColor.textDisabled : StudioColor.dangerText)
                            .padding(.horizontal, StudioSpace.x12).frame(minHeight: 44).contentShape(Rectangle())
                    } else {
                        Label(title, systemImage: symbol).font(.system(size: 15, weight: .medium))
                            .foregroundStyle(unavailable ? StudioColor.textDisabled : StudioColor.surface)
                            .padding(.horizontal, StudioSpace.x24).frame(minHeight: 42)
                            .background(unavailable ? StudioColor.control : StudioColor.textPrimary, in: Capsule())
                            .contentShape(Capsule())
                    }
                }
                .buttonStyle(.plain)
            } else {
                Button(action: action) {
                    Label(title, systemImage: symbol)
                        .studioFont(.bodyStrong)
                        .foregroundStyle(unavailable ? StudioColor.textDisabled : (destructive ? StudioColor.onDanger : StudioColor.textPrimary))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, StudioSpace.x12)
                        .padding(.vertical, StudioSpace.x8)
                        .frame(minWidth: 128, minHeight: 44)
                        .contentShape(Capsule())
                }
                // Capsules like the rest of the app; Stop is red only while it can be sent.
                .buttonStyle(StudioPressStyle(fill: destructive && !unavailable ? .danger : .neutral, capsule: true))
            }
        }
        .accessibilityIdentifier(id)
        .studioDisabledReason(reason ?? (busy ? "Waiting for the printer." : nil))
    }

    private func working(_ text: String, id: String) -> some View {
        HStack(spacing: StudioSpace.x8) {
            ProgressView().controlSize(.small)
            Text(text).studioFont(.footnote, weight: .semibold)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, StudioSpace.x12)
        .padding(.vertical, StudioSpace.x8)
        .frame(minWidth: 128, minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    private func sendJob(_ action: StudioPrintControlAction, _ snapshot: StudioPrinterSnapshot) {
        StudioPrintControlSender.send(action, device: device, fallback: snapshot, outcome: $jobOutcome)
    }

    private func dismissStop() {
        confirmingStop = false; pendingStopTask = nil; pendingLocalStop = nil
    }

    private func confirmStop() {
        let task = pendingStopTask, local = pendingLocalStop
        dismissStop()
        if let task {
            performTaskControl(.stop, expected: task, stopConfirmed: true)
        } else if let local, matchedControlTask == nil, let snapshot = device.snapshot,
                  (fleet == nil || fleet?.picked === device), device.currentStopTarget == local {
            StudioPrintControlSender.send(.stop, device: device, fallback: snapshot, outcome: $jobOutcome, expectedStop: local)
        }
    }

    /// Pause, Resume and Stop say nothing when they work: the print's own state shows it
    /// (owner, 12 Nov 2026: no split-second notes about whether a command registered).
    /// Only a command that failed, or a change the printer never reported, reaches the notice bar.
    private func watchJobOutcome() async {
        if jobNotice != nil { jobNotice = nil }
        guard let id = jobOutcome?.id else { return }
        while !Task.isCancelled, let outcome = jobOutcome, outcome.id == id {
            let report = device.snapshot.map(StudioPrintControlReport.init), now = Date()
            if outcome.action == .stop, case .answered = outcome.phase, let target = outcome.stopTarget,
               device.observedStoppedPrint == target {
                jobOutcome = nil
                return
            }
            let line = Self.jobAttentionLine(outcome, report: report, now: now)
            if jobNotice != line?.text { jobNotice = line?.text }
            if line == nil, Self.jobOutcomeSettled(outcome, report: report, now: now) { jobOutcome = nil; return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    static func jobAttentionLine(_ outcome: StudioPrintControlOutcome, report: StudioPrintControlReport?,
                                 now: Date) -> (text: String, tone: StudioInlineStatus.Tone)? {
        switch outcome.phase {
        case .sending: return nil
        case .failed(let text): return (text, .failure)
        case .answered(_, let at):
            if outcome.action == .stop {
                guard now.timeIntervalSince(at) >= StudioPrintControlExpectation.waitLimit else { return nil }
                return ("Stop wasn’t confirmed for this print. Check the printer before trying again.", .failure)
            }
            guard let report else { return nil }
            if case .notReported(let text) = StudioPrintControlExpectation.status(outcome.action, report: report, before: outcome.before,
                    answeredAt: at, reportedAt: outcome.reportedAt, now: now) {
                return ("The printer hasn't reported this change. It reports: " + text + ".", .failure)
            }
            return nil
        }
    }

    /// The printer's report shows the change (or the action has nothing to report): nothing more to watch.
    static func jobOutcomeSettled(_ outcome: StudioPrintControlOutcome, report: StudioPrintControlReport?, now: Date) -> Bool {
        guard outcome.action != .stop, case .answered(_, let at) = outcome.phase, let report else { return false }
        switch StudioPrintControlExpectation.status(outcome.action, report: report, before: outcome.before,
                                                    answeredAt: at, reportedAt: outcome.reportedAt, now: now) {
        case .reported, .reportedEarlier, .unobservable: return true
        case .waiting, .notReported: return false
        }
    }

    private var hotendLine: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: StudioSpace.x12) { hotendReviewLabel; Spacer(minLength: StudioSpace.x8); hotendReviewButton }
            VStack(alignment: .leading, spacing: StudioSpace.x8) { hotendReviewLabel; hotendReviewButton }
        }
    }

    private var hotendReviewLabel: some View {
        Label("Hotend rack needs review", systemImage: "exclamationmark.circle")
            .studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
            .symbolRenderingMode(.monochrome)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("device.hotendRack")
    }

    private var hotendReviewButton: some View {
        Button("Review in Hotends") { deviceTab = "Hotends" }
            .buttonStyle(.studioSecondary)
            .accessibilityIdentifier("device.hotendRack.review")
    }

    private func controllerPrintCard(divider: Bool) -> some View {
        StudioDeviceSection(divider: divider) {
            HStack(alignment: .firstTextBaseline) {
                Text(matchedControlTask.map { StudioDevicePresentation.isControllerStagedJob($0.filename) ? "Prepared plate" : $0.filename } ?? "Prepared plate")
                    .studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary).lineLimit(2)
                Spacer()
                Text(confirmedStoppedTask ? "Stopped" : controller.currentObservedPrint?.phaseTitle ?? matchedControlTask.map {
                    ["PREPARE":"Preparing", "RUNNING":"Printing", "PAUSE":"Paused", "FINISH":"Finished", "FAILED":"Failed"][$0.state] ?? "Status unavailable"
                } ?? "Status unavailable").studioFont(.bodyStrong)
                    .accessibilityIdentifier("device.controllerPrint.state")
            }
            jobControls(nil)
        }
    }

    /// Stop asks right under its own button, not in the other column.

    // MARK: Camera light

    /// The camera's light button: the iPad's own connection first (the same
    /// one-tap send as Controls › Chamber light), else the Mac's lamp switch;
    /// nothing when neither reports the light.
    private var cameraLight: StudioCameraLightControl? {
        if let snapshot = device.snapshot, device.canSendControlCommands,
           let reported = StudioPrintControlReport(snapshot).chamberLightOn {
            // From the tap on, the bulb shows the commanded state (sending, then
            // answered) until a report shows the light itself.
            let shown = StudioCameraLightPresentation.state(reported: reported, outcome: activityOutcomeBinding.wrappedValue)
            let on = shown.isOn, sending = shown.sending
            let action = StudioPrintControlAction.chamberLight(on: !on)
            let reason = device.controlCommandInFlight != nil && !sending ? "Waiting for the printer."
                : StudioPrintControlRules.gate(action, StudioPrintControlReport(snapshot)).reason
            return StudioCameraLightControl(isOn: on, busy: sending, reason: reason, showsRequestedState: true) {
                StudioPrintControlSender.send(action, device: device, fallback: snapshot, outcome: activityOutcomeBinding)
            }
        }
        if macLampEligible {
            let on = controller.lampObservation?.state == "on"
            return StudioCameraLightControl(isOn: on, busy: controller.lampRequestPending,
                                            reason: controller.canSetChamberLight ? nil : "Waiting for the reported light state.") {
                Task { await controller.setChamberLight(on: !on) }
            }
        }
        return nil
    }

    // MARK: Control card on the Mac connection

    private var macLampEligible: Bool {
        controller.phase == .connected
            && (controller.canSetChamberLight || controller.lampObservation != nil || controller.attempt?.request.kind == .setChamberLight)
    }

    /// When the iPad's own connection is down: the Mac's lamp switch and movement,
    /// or one line saying movement needs the home-network connection.
    private func macControlCard(divider: Bool) -> some View {
        TimelineView(.periodic(from: Self.timelineStart, by: 2)) { _ in
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                if controlsTab == .motion {
                    if controller.phase == .connected { motionControls }
                    else {
                        Text("Connect the printer to use movement controls.")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                            .accessibilityIdentifier("device.control.needsConnection")
                        Button("Connect") { reconnect() }.buttonStyle(.studioSecondary)
                            .disabled(connectingSavedPrinter || device.isBusy)
                            .accessibilityIdentifier("device.control.connect")
                    }
                } else if controlsTab == .fans {
                    if macLampEligible {
                        HStack {
                            Text("Chamber light").studioFont(.rowLabel)
                            Spacer(minLength: StudioSpace.x8)
                            StudioSwitch("Chamber light", isOn: Binding(
                                get: { controller.lampObservation?.state == "on" },
                                set: { on in Task { await controller.setChamberLight(on: on) } }),
                                identifier: "device.lamp.toggle",
                                reason: controller.canSetChamberLight ? nil : "Waiting for the reported light state.")
                        }
                        macLampDetails
                    }
                    Text("Fan and speed controls need a current printer connection.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
            }
        }
    }

    @ViewBuilder private var macLampDetails: some View {
        Text("Light state from your computer · " + (controller.lampPrinterName ?? "selected printer"))
            .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
        if let outcome = controller.lampOutcomeText {
            Text(outcome).studioFont(.footnote).accessibilityIdentifier("device.lamp.outcome")
        }
        if controller.attempt?.request.kind == .setChamberLight {
            Button("Check lamp request") { Task { await controller.reconcile(); await controller.refresh() } }
                .buttonStyle(.studioQuiet).disabled(controller.isBusy)
                .accessibilityIdentifier("device.lamp.check")
            if controller.attempt?.job?.state == .uncertain {
                Button("Check light and continue") { Task { await controller.acknowledgeChamberLight() } }
                    .buttonStyle(.studioQuiet)
                    .disabled(!controller.canAcknowledgeChamberLight)
                    .accessibilityIdentifier("device.lamp.acknowledge")
                Text("Checks the light Studio reports now. The earlier request stays unconfirmed.")
                    .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            }
        } else if controller.lampObservation == nil {
            Button("Refresh lamp state") { Task { await controller.refresh() } }
                .buttonStyle(.studioQuiet).disabled(controller.isBusy)
                .accessibilityIdentifier("device.lamp.refresh")
        }
    }

    private var motionControls: some View {
        StudioDeviceMotionPanel(
            printerName: controller.status?.printer?.name ?? device.endpoint?.displayName ?? "Selected printer",
            snapshot: controller.currentMotionSnapshot, readiness: controller.motionControlReadiness,
            outcome: controller.motionControlOutcome, unavailableReason: controller.motionControlUnavailableReason,
            latestSnapshot: { controller.currentMotionSnapshot }, submit: { await controller.sendMotionControl($0) },
            refresh: {
                if let attempt = controller.attempt, [.jog, .home].contains(attempt.request.kind) {
                    await controller.reconcile()
                }
                await controller.refresh()
            })
    }

    // MARK: Status line

    /// Nothing about the connection is written here: the header's dot and word say it, and the
    /// thin bar at the bottom says what went wrong. Only the screen tests' own marker remains.
    @ViewBuilder var statusLine: some View {
        if StudioDeviceUIFixture.activeName != nil { fixtureNotice }
    }

    private var fixtureNotice: some View {
        Label("UI test data · no printer connection", systemImage: "testtube.2")
            .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
            .accessibilityIdentifier("device.fixture.notice")
    }

    /// Apple-style empty state, the same calm shape as Prepare's Start: a quiet 3D-printer
    /// glyph, one title, one line, the primary capsule that connects (Add printer /
    /// Reconnect) and Back to Prepare quiet beside it. Centred in the page.
    private var emptyState: some View {
        VStack(spacing: StudioSpace.x16) {
            StudioPrinterGlyph(size: 48, color: StudioColor.textTertiary).accessibilityHidden(true)
            VStack(spacing: StudioSpace.x8) {
                Text("Connect your printer")
                    .studioFont(.tileValue, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(device.endpoint == nil
                        ? "Join your printer’s network to see its status. You can still prepare, slice and save to USB without a connection."
                        : "Your printer is saved. Reconnect to see its latest readings.")
                    .studioFont(.body).foregroundStyle(StudioColor.textSecondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 460)
                if device.endpoint != nil && device.savedAccessCodeAvailable {
                    Label("Access code saved on this iPad", systemImage: "lock")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                }
            }
            let buttons = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: StudioSpace.x12))
                : AnyLayout(HStackLayout(spacing: StudioSpace.x12))
            buttons {
                Button(Self.emptyStateConnectTitle(hasPrinter: device.endpoint != nil),
                       action: emptyStateConnect)
                    .buttonStyle(.studioPrimary)
                    .disabled(connectingSavedPrinter || device.isBusy)
                    .accessibilityIdentifier("device.empty.connect")
                Button("Back to Prepare", action: backToPrepare)
                    .buttonStyle(.studioSecondary)
            }
        }
        .padding(StudioSpace.x24)
        .frame(maxWidth: 800)
    }

    /// Mac-only connections use Status/Storage, not this empty page.
    static func emptyStateConnectTitle(hasPrinter: Bool) -> String {
        return hasPrinter ? "Reconnect" : "Add printer"
    }

    private func emptyStateConnect() {
        if device.endpoint == nil { device.showsConnection = true } else { reconnect() }
    }

    /// What the printer is doing right now (stg_cur): a spinner while it
    /// works, an orange pause symbol when paused. A plain row, no tinted box.
    private func activityLine(_ text: String, paused: Bool) -> some View {
        HStack(spacing: StudioSpace.x8) {
            Group {
                if paused {
                    Image(systemName: "pause.circle.fill").foregroundStyle(StudioColor.warning)
                } else if reportContext.isCurrent {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "clock").foregroundStyle(StudioColor.textTertiary)
                }
            }.frame(width: 20, height: 20)
            Text(text).studioFont(.body, weight: .semibold)
                .foregroundStyle(StudioColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(reportContext.isCurrent ? "Now" : "Last reported step")
        .accessibilityValue(paused ? "Paused, " + text : text)
        .accessibilityIdentifier("device.job.activity")
    }

    /// Bambu Studio's calibration-flow list of planned steps (stg), shown
    /// until printing starts.
    @ViewBuilder private func preparationChecklist(_ snapshot: StudioPrinterSnapshot) -> some View {
        let steps = StudioDevicePresentation.preparationSteps(snapshot)
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Getting ready").studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.textSecondary)
                    Spacer(minLength: StudioSpace.x8)
                    Text(StudioDevicePresentation.stepProgress(steps)).studioFont(.footnote, monospacedDigits: true)
                        .foregroundStyle(StudioColor.textTertiary)
                }
                .accessibilityElement(children: .combine)
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    stageRow(code: step.code, name: step.name, status: step.status, jobPaused: snapshot.state == "PAUSE")
                }
            }
            .padding(StudioSpace.x12).frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("device.job.steps")
        }
    }

    private func stageRow(code: Int, name: String, status: StudioPrinterStageStatus, jobPaused: Bool) -> some View {
        let pause = status == .current && (jobPaused || StudioPrinterStage.isPause(code))
        let textColor: Color = status == .current ? StudioColor.textPrimary
            : (status == .done ? StudioColor.textSecondary : StudioColor.textTertiary)
        return HStack(spacing: StudioSpace.x8) {
            Group {
                switch status {
                case .done:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.textSecondary)
                case .current:
                    if pause {
                        Image(systemName: "pause.circle.fill").foregroundStyle(StudioColor.warning)
                    } else if reportContext.isCurrent {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "circle.dotted").foregroundStyle(StudioColor.textSecondary)
                    }
                case .upcoming:
                    Image(systemName: "circle").foregroundStyle(StudioColor.textTertiary)
                }
            }
            .font(labelFont).frame(width: 18, height: 18)
            Text(name).font(labelFont.weight(status == .current ? .semibold : .regular))
                .foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(status == .done ? "Done" : (status == .current ? (pause ? "Paused" : "In progress") : "Not started"))
    }

    private var matchedControlTask: StudioControllerTaskObservation? {
        guard let control = controller.currentControlTask else { return nil }
        if device.statusIsFresh {
            guard let local = device.currentTaskIdentity, control.matchesLAN(local), control.state == local.state else { return nil }
        }
        return control
    }
    var confirmedStoppedTask: Bool {
        if device.observedStoppedPrint != nil { return true }
        guard let job = controller.taskControlAttempt?.job, job.state == "succeeded", job.request.action == .stop,
              case .object(let body)? = job.fields["result"], let result = try? StudioControllerTaskObservation(fields: body), result.state == "FAILED" else { return false }
        if device.statusIsFresh {
            guard let local = device.currentTaskIdentity, local.state == "FAILED" else { return false }
            return result.matchesLAN(local)
        }
        return matchedControlTask?.state == "FAILED" && matchedControlTask?.target == result.target
    }
    private func performTaskControl(_ action: StudioControllerTaskAction, expected: StudioControllerTaskObservation, stopConfirmed: Bool = false) {
        let local = device.statusIsFresh ? device.currentTaskIdentity : nil
        guard matchedControlTask?.target == expected.target else {
            controller.noteTaskControlNeedsFreshStatus(); return
        }
        Task {
            await controller.controlTask(action, expected: expected, stopConfirmed: stopConfirmed)
            if let local { device.refreshTaskStatus(after: local) }
        }
    }
    private var printControlsAvailabilityText: String {
        guard controller.phase == .connected else { return "Connect to check print control availability." }
        if controller.statusIsFresh, controller.status?.task_control == nil {
            return "Pause, resume and stop aren't available on this connection."
        }
        return "Waiting for the printer…"
    }

    private func hotendNeedsReview(_ nozzle: StudioPrinterNozzle) -> Bool {
        nozzle.isInfoReliable == false || (nozzle.conditionName.map { $0 != "Normal" } ?? false)
    }

    private func valueRow(_ title: String, _ value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x12) {
                Text(title).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                Spacer(minLength: 0)
                Text(value).studioFont(.value).foregroundStyle(StudioColor.textValue).multilineTextAlignment(.trailing)
            }
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                Text(title).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                Text(value).studioFont(.value).foregroundStyle(StudioColor.textValue)
            }
        }.accessibilityElement(children: .combine)
    }
}

// MARK: - Stage layout

/// The Device screen as a side panel and a stage (owner's pick, 10 Nov 2026):
/// the print comes first on the left; the camera sits over the filament on
/// the right. Wide layouts at regular text sizes only. The page layout stays
/// for everything else, and for every launch that does not ask for the stage
/// while the new screen is being built.
extension StudioDeviceView {
    enum StageTab: String, CaseIterable, Hashable {
        case print, controls, files, printer
        var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    }

    /// The stage is the design the owner chose on 10 and 11 Nov 2026. The
    /// page layout stays for large text and narrow windows, for anyone who
    /// turns the new screen off in App Settings, and for screen tests not yet
    /// moved over (they launch with STUDIO_DEVICE_STAGE=0).
    static var stageRequested: Bool { StudioDeviceLayoutPreference.usesNewLayout() }

    static let stagePanelWidth: CGFloat = 420
    private static let stageRadius: CGFloat = 22

    /// The four tabs are a view of the page the screen already tracks, so the
    /// alert banner, the Assistant badge and the camera keep working unchanged.
    private var stageTab: Binding<StageTab> {
        Binding(get: {
            switch deviceTab {
            case "Status": return stageControls ? .controls : .print
            case "Storage": return .files
            default: return .printer
            }
        }, set: { tab in
            switch tab {
            case .print: stageControls = false; controlsTab = .fans; deviceTab = "Status"
            case .controls: stageControls = true; controlsTab = .motion; deviceTab = "Status"
            case .files: deviceTab = "Storage"
            case .printer:
                if deviceTab == "Status" || deviceTab == "Storage" {
                    deviceTab = !shownNoticeCodes.isEmpty ? "Assistant"
                        : (device.snapshot?.nozzlesReported == true ? "Hotends" : "Update")
                }
            }
        })
    }

    func stageLayout(connection: StudioPrinterConnectionAction.Presentation, noticeCodes: [String]) -> some View {
        HStack(alignment: .top, spacing: StudioSpace.x12) {
            stagePanel(connection: connection, noticeCodes: noticeCodes)
                .frame(width: Self.stagePanelWidth)
            stageArea(noticeCodes: noticeCodes)
        }
        .padding(.horizontal, StudioSpace.x12).padding(.top, StudioSpace.x8).padding(.bottom, StudioSpace.x12)
        .onAppear { controlsTab = stageControls ? .motion : .fans }
        .studioErased()
    }

    // MARK: Panel

    private func stagePanel(connection: StudioPrinterConnectionAction.Presentation, noticeCodes: [String]) -> some View {
        let badge = Self.assistantBadge(shown: noticeCodes, seen: seenNoticeCodes)
        return VStack(spacing: 0) {
            HStack(spacing: StudioSpace.x8) {
                Button { showsPrinterDetails = true } label: {
                    HStack(spacing: StudioSpace.x8) {
                        Text(printerName).font(.system(size: 16, weight: .semibold)).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                        StudioSymbol("chevron.down", size: 11, color: StudioColor.textTertiary)
                    }
                    .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(printerName).accessibilityHint("Opens printer details")
                .accessibilityIdentifier("device.details.open")
                Spacer(minLength: StudioSpace.x8)
                if !nothingSetUp { connectionStatus(connection) }
                moreMenu
            }
            .padding(.leading, StudioSpace.x24).padding(.trailing, StudioSpace.x8)
            .frame(height: StudioSize.topBar)
            StudioUnderlineTabs("Device pages", selection: stageTab,
                                tabs: StageTab.allCases.map { tab in
                                    .init(value: tab, title: tab.title, badge: tab == .printer ? badge : 0,
                                          identifier: "device.stage.tab." + tab.rawValue)
                                }, height: StudioSize.underlineTabDevice, padding: StudioSpace.x12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, StudioSpace.x12)
            Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true)
            // What the printer is doing and what the last tap did, on every tab.
            // The Print tab leads with the job state itself, and the other tabs
            // carry the job line while a print runs, so there the line shows
            // only when it has more to say (a step, a request, a problem).
            activityStrip(quietWhenRestating: device.displaySnapshot.map {
                stageTab.wrappedValue == .print || (StudioDevicePresentation.isActiveJob($0) && !confirmedStoppedTask)
            } ?? false) { line in
                VStack(spacing: 0) {
                    line
                        .padding(.horizontal, StudioSpace.x24).padding(.vertical, StudioSpace.x8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioColor.surfaceHeader)
                    Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true)
                }
            }
            // The panel is as tall as what it shows, and scrolls only when
            // that does not fit: with nothing printing it ends after a few
            // rows instead of leaving half a column empty (owner, 11 Nov 2026).
            let content = stagePanelContent(connection: connection, noticeCodes: noticeCodes)
                .padding(StudioSpace.x24)
                .frame(maxWidth: .infinity, alignment: .leading)
            ViewThatFits(in: .vertical) {
                content.accessibilityElement(children: .contain).accessibilityIdentifier("device.workspace")
                // The same name the page layout gives its scroll view.
                ScrollView { content }.accessibilityIdentifier("device.workspace")
            }
        }
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: Self.stageRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Self.stageRadius, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.07), radius: 16, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.panel")
        .studioErased()
    }

    /// The panel under its tabs. Each tab is built on its own and its type
    /// ends there (studioErased): spelled as one type, the four tabs were
    /// nested 55 levels deep, and resolving that name overflowed the iPad's
    /// main-thread stack the moment Device opened (build 124.9).
    private func stagePanelContent(connection: StudioPrinterConnectionAction.Presentation,
                                   noticeCodes: [String]) -> AnyView {
        VStack(alignment: .leading, spacing: Self.stagePanelSpacing) {
            statusLine
            stageTabContent(connection: connection, noticeCodes: noticeCodes)
        }
        .studioErased()
    }

    private static let stagePanelSpacing: CGFloat = 26

    private func stageTabContent(connection: StudioPrinterConnectionAction.Presentation, noticeCodes: [String]) -> AnyView {
        // The same spacing as the panel's own stack, so a tab's parts sit as before.
        func tab<Content: View>(@ViewBuilder _ content: () -> Content) -> AnyView {
            VStack(alignment: .leading, spacing: Self.stagePanelSpacing, content: content).studioErased()
        }
        switch stageTab.wrappedValue {
        case .print: return tab { stagePrintTab(noticeCodes: noticeCodes) }
        case .controls: return tab { stageControlsTab }
        case .files: return tab { stageFilesTab }
        case .printer: return tab { stagePrinterTab(connection: connection, noticeCodes: noticeCodes) }
        }
    }

    @ViewBuilder private func stagePrintTab(noticeCodes: [String]) -> some View {
            errorBanner
            if let snapshot = device.displaySnapshot {
                stageHero(snapshot)
                stageSection("Temperature") { stageControlPanel(.temperature, snapshot: snapshot) }
                if StudioDevicePresentation.isActiveJob(snapshot) && !confirmedStoppedTask {
                    stageSection("Air and light") { stageControlPanel(.fans, snapshot: snapshot) }
                } else {
                    stageIdleRows(snapshot)
                }
                stageNotes(snapshot, noticeCodes: noticeCodes)
            } else if controller.phase == .connected {
                if controller.currentObservedPrint != nil || matchedControlTask != nil { controllerPrintCard(divider: false) }
                macControlCard(divider: false)
            } else {
                Label("Waiting for the printer's first report.", systemImage: "clock")
                    .foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("device.firstReport.waiting")
            }
    }

    @ViewBuilder private var stageControlsTab: some View {
            errorBanner
            stageJobLine
            if let snapshot = device.displaySnapshot {
                stageSection("Temperature") { stageControlPanel(.temperature, snapshot: snapshot) }
                stageSection("Move") { stageControlPanel(.motion, snapshot: snapshot) }
            } else {
                stageSection("Move") { controlSection(nil, divider: false) }
            }
            stageSection("Calibration") {
                VStack(spacing: 0) {
                    stageRow("Printer calibration", detail: "Bed leveling, vibration and more", identifier: "device.calibration.open") { showsCalibration = true }
                    Divider().overlay(StudioColor.divider)
                    stageRow("Print options", detail: "What the printer checks while it prints", identifier: "device.printOptions.open") { showsPrintOptions = true }
                }
            }
    }

    @ViewBuilder private var stageFilesTab: some View {
            stageJobLine
            Text("Tap a file to see its plates, print it or share it.")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func stagePrinterTab(connection: StudioPrinterConnectionAction.Presentation, noticeCodes: [String]) -> some View {
            stageJobLine
            VStack(spacing: 0) {
                if device.displaySnapshot?.nozzlesReported == true {
                    stagePageRow("Hotends", page: "Hotends")
                    Divider().overlay(StudioColor.divider)
                }
                stagePageRow("Firmware", page: "Update")
                Divider().overlay(StudioColor.divider)
                stagePageRow(noticeCodes.isEmpty ? "Assistant" : "Assistant · \(noticeCodes.count)", page: "Assistant")
                if phone {
                    Divider().overlay(StudioColor.divider)
                    stageRow("Connection", detail: connection.summary, identifier: "device.connection.open") { device.showsConnection = true }
                }
            }
    }

    /// The print stays in view on the other tabs: one line that leads back to it.
    @ViewBuilder private var stageJobLine: some View {
        if let snapshot = device.displaySnapshot, StudioDevicePresentation.isActiveJob(snapshot), !confirmedStoppedTask {
            let current = reportContext.isCurrent
            let details = [snapshot.progress.map { StudioDevicePresentation.number($0) + "%" },
                           reportContext.remainingTime(snapshot)].compactMap { $0 }.joined(separator: " · ")
            Button { stageTab.wrappedValue = .print } label: {
                HStack(spacing: StudioSpace.x12) {
                    Circle().fill(current ? (Self.printingFilamentColor(snapshot) ?? StudioColor.accent) : StudioColor.textMuted)
                        .frame(width: 8, height: 8).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(StudioDevicePresentation.jobDisplayTitle(snapshot, isCurrent: current))
                            .font(.system(size: 15, weight: .medium)).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                        Text([reportContext.jobState(snapshot), details].filter { !$0.isEmpty }.joined(separator: " · "))
                            .studioFont(.footnote, monospacedDigits: true).foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                    }
                    Spacer(minLength: StudioSpace.x8)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(StudioColor.textTertiary).accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Shows the print")
            .accessibilityIdentifier("device.stage.jobLine")
        }
    }

    /// The control panel in the stage's look, with the page layout's own rules
    /// for a stale report and for a printer reached only through the Mac.
    private func stageControlPanel(_ tab: StudioDeviceControlsTab, snapshot: StudioPrinterSnapshot,
                                   part: StudioPrintControlPanel.FansPart = .all) -> AnyView {
        stageControlPanelContent(tab, snapshot: snapshot, part: part).studioErased()
    }

    /// With nothing printing: the light as one row, and the fans, air mode and
    /// filter behind one line. They are the same controls as while printing.
    private func stageIdleRows(_ snapshot: StudioPrinterSnapshot) -> AnyView {
        let report = StudioPrintControlReport(snapshot)
        let hasAir = report.fdmMode && (!report.fans.isEmpty || report.airDuct != nil)
        let running = report.fans.contains { $0.step > 0 }
        return VStack(alignment: .leading, spacing: 0) {
            stageControlPanel(.fans, snapshot: snapshot, part: .light)
            if hasAir, device.canSendControlCommands, device.statusIsFresh {
                Divider().overlay(StudioColor.divider)
                Button { withAnimation(.easeOut(duration: 0.2)) { showsIdleAir.toggle() } } label: {
                    HStack(spacing: StudioSpace.x8) {
                        Text("Air and fans").font(.system(size: 14)).foregroundStyle(StudioColor.textPrimary)
                        Spacer(minLength: StudioSpace.x8)
                        Text(running ? "On" : "Off").font(.system(size: 14)).foregroundStyle(StudioColor.textSecondary)
                        StudioSymbol(showsIdleAir ? "chevron.up" : "chevron.down", size: 12, color: StudioColor.textTertiary)
                    }
                    .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Air and fans").accessibilityValue(running ? "On" : "Off")
                .accessibilityHint(showsIdleAir ? "Hides the fans" : "Shows the fans, air mode and filter")
                .accessibilityIdentifier("device.idle.air")
                if showsIdleAir { stageControlPanel(.fans, snapshot: snapshot, part: .air).padding(.top, StudioSpace.x8) }
            }
        }
        .studioErased()
    }

    @ViewBuilder private func stageControlPanelContent(_ tab: StudioDeviceControlsTab, snapshot: StudioPrinterSnapshot,
                                                       part: StudioPrintControlPanel.FansPart = .all) -> some View {
        if tab == .temperature {
            StudioPrintControlPanel(device: device, snapshot: snapshot, readOnly: !device.canSendControlCommands, divider: false,
                                    tab: .temperature, compactTemperatures: true, stage: true,
                                    activityOutcome: device.canSendControlCommands ? activityOutcomeBinding : nil)
        } else if !device.statusIsFresh {
            StudioPrintControlPanel(device: device, snapshot: snapshot, readOnly: true, displayOnly: true,
                                    divider: false, tab: tab, stage: true, fansPart: part)
        } else if device.canSendControlCommands {
            StudioPrintControlPanel(device: device, snapshot: snapshot, divider: false, tab: tab, stage: true, fansPart: part,
                                    activityOutcome: activityOutcomeBinding)
        } else {
            macControlCard(divider: false)
        }
    }

    private func stageSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Text(title).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func stageRow(_ title: String, detail: String? = nil, selected: Bool = false, identifier: String,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: StudioSpace.x12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 14.5, weight: selected ? .semibold : .medium)).foregroundStyle(StudioColor.textPrimary)
                    if let detail {
                        Text(detail).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: StudioSpace.x8)
                StudioSymbol(selected ? "checkmark" : "chevron.right", size: 12, color: selected ? StudioColor.textPrimary : StudioColor.textTertiary)
            }
            .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private func stagePageRow(_ title: String, page: String) -> some View {
        stageRow(title, selected: deviceTab == page, identifier: "device.stage.page." + page.lowercased()) { deviceTab = page }
    }

    // MARK: The print

    /// The print as the hero: its picture filling up, how far, how long, and
    /// the one line of progress. The buttons and their rules are the page layout's.
    /// The running print, for its picture. Only a fresh report from the printer
    /// itself names it; a status relayed by the Mac does not.
    func printPictureJob(_ snapshot: StudioPrinterSnapshot) -> StudioPrintPictureJob? {
        guard !controllerOnly, let task = device.currentTaskIdentity else { return nil }
        return StudioPrintPictureJob(task: task, jobName: snapshot.jobName, plate: device.skipObjectsContext?.plate)
    }

    /// Changes with the print and with the home-network session, so a print
    /// first seen away from home gets its picture once the printer is in reach.
    func printPictureTaskID(_ job: StudioPrintPictureJob?) -> String {
        guard let job else { return "" }
        return job.key + "|" + (StudioPrintPictureStore.session(for: device)?.uuidString ?? "")
    }

    func loadPrintPicture(_ job: StudioPrintPictureJob?) async {
        guard let job else { return }
        // A failed connection is tried again a minute later, three times in all.
        while !Task.isCancelled {
            // Out of the printer's reach only the saved copy can answer; this
            // task starts again when the home-network session appears.
            guard let reader = StudioPrintPictureStore.reader(for: device) else {
                await printPictures.load(job, reader: nil)
                return
            }
            await printPictures.load(job, reader: reader)
            if printPictures.isSettled(job) { return }
            do { try await Task.sleep(nanoseconds: UInt64((StudioPrintPictureStore.retrySeconds + 1) * 1_000_000_000)) } catch { return }
        }
    }

    private func stageHero(_ snapshot: StudioPrinterSnapshot) -> AnyView {
        stageHeroContent(snapshot).studioErased()
    }

    @ViewBuilder private func stageHeroContent(_ snapshot: StudioPrinterSnapshot) -> some View {
        if let idle = StudioDevicePresentation.idle(snapshot, isCurrent: reportContext.isCurrent, stopped: confirmedStoppedTask) {
            stageIdleHero(idle, snapshot: snapshot)
        } else {
            stagePrintHero(snapshot)
        }
    }

    /// Nothing is printing: what the printer is, and the last print with its picture.
    private func stageIdleHero(_ idle: StudioDevicePresentation.Idle, snapshot: StudioPrinterSnapshot) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x24) {
            VStack(alignment: .leading, spacing: 3) {
                Text(idle.title).font(.system(size: 28, weight: .semibold)).foregroundStyle(StudioColor.textPrimary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("device.job.state")
                if let subtitle = idle.subtitle {
                    Text(subtitle).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("device.job.idle")
                }
            }
            if let last = idle.lastPrint {
                HStack(alignment: .center, spacing: StudioSpace.x16) {
                    let pictureJob = printPictureJob(snapshot)
                    StudioPrintPortrait(image: printPictures.image(for: pictureJob), fraction: 1, tint: StudioColor.textMuted)
                        .frame(width: 104, height: 100)
                        .padding(StudioSpace.x12)
                        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .task(id: printPictureTaskID(pictureJob)) { await loadPrintPicture(pictureJob) }
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Last print").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                        Text(last.name).font(.system(size: 17, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Text(last.result).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        Button("Show files") { stageTab.wrappedValue = .files }
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
                            .buttonStyle(.plain)
                            .frame(minHeight: 34, alignment: .bottomLeading).contentShape(Rectangle())
                            .accessibilityHint("Opens the printer's files")
                            .accessibilityIdentifier("device.idle.files")
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("device.idle.lastPrint")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.job.card")
    }

    @ViewBuilder private func stagePrintHero(_ snapshot: StudioPrinterSnapshot) -> some View {
        let active = StudioDevicePresentation.isActiveJob(snapshot) && !confirmedStoppedTask
        let current = reportContext.isCurrent
        let heading = active ? StudioDevicePresentation.jobDisplayTitle(snapshot, isCurrent: current)
            : StudioDevicePresentation.idleHeading(snapshot, isCurrent: current, stopped: confirmedStoppedTask)
        let state = confirmedStoppedTask ? "Stopped" : reportContext.jobState(snapshot)
        let headingIsState = !active && (heading == state || (snapshot.state == "FAILED" && current && !confirmedStoppedTask))
        let layer = snapshot.currentLayer.map { "layer \($0)" + (snapshot.totalLayers.map { " of \($0)" } ?? "") }
        // The picture and the ribbon take the color of the filament being printed.
        let tint = current ? (Self.printingFilamentColor(snapshot) ?? StudioColor.accent) : StudioColor.textMuted
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(heading).font(.system(size: 19, weight: .semibold)).foregroundStyle(StudioColor.textPrimary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(headingIsState ? "device.job.state" : "device.job.title")
                if !headingIsState {
                    // Two texts: the state keeps the page layout's identifier and exact wording.
                    HStack(spacing: 0) {
                        Text(state).accessibilityIdentifier("device.job.state")
                        if active, let layer { Text(" · " + layer).accessibilityIdentifier("device.job.layer") }
                    }
                    .studioFont(.footnote, monospacedDigits: true).foregroundStyle(StudioColor.textSecondary)
                    .lineLimit(1)
                }
                // "Idle" already says nothing is printing; the line is for the last print's name.
                if !active, let idle = StudioDevicePresentation.idleJobText(snapshot), !(headingIsState && idle == "No active print") {
                    Text(idle).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("device.job.idle")
                }
            }
            if active, let progress = snapshot.progress {
                let height: Double = {
                    if let layer = snapshot.currentLayer, let total = snapshot.totalLayers, total > 0 { return Double(layer) / Double(total) }
                    return progress / 100
                }()
                HStack(alignment: .center, spacing: StudioSpace.x12) {
                    let pictureJob = printPictureJob(snapshot)
                    StudioPrintPortrait(image: printPictures.image(for: pictureJob), fraction: height, tint: tint)
                        .frame(width: 176, height: 170)
                        .task(id: printPictureTaskID(pictureJob)) { await loadPrintPicture(pictureJob) }
                    VStack(alignment: .leading, spacing: StudioSpace.x12) {
                        Text("\(Text(StudioDevicePresentation.number(progress)).font(.system(size: 70, weight: .ultraLight)))\(Text("%").font(.system(size: 30, weight: .light)).foregroundColor(StudioColor.textTertiary))")
                            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                            .foregroundStyle(current ? StudioColor.textPrimary : StudioColor.textSecondary)
                            .accessibilityLabel(reportContext.progressTitle)
                            .accessibilityValue(StudioDevicePresentation.number(progress) + " percent")
                            .accessibilityIdentifier("device.job.progress")
                        VStack(alignment: .leading, spacing: 2) {
                            if let remaining = reportContext.remainingTime(snapshot) {
                                Text(remaining).font(.system(size: 17, weight: .medium)).monospacedDigit()
                                    .foregroundStyle(StudioColor.textPrimary)
                                    .accessibilityIdentifier("device.job.remaining")
                            }
                            if let finish = StudioDevicePresentation.finishTime(snapshot, reportedAt: device.lastStatusDate, isCurrent: current) {
                                Text(finish.prefix(1).uppercased() + finish.dropFirst()).studioFont(.footnote, monospacedDigits: true)
                                    .foregroundStyle(StudioColor.textSecondary)
                                    .accessibilityIdentifier("device.job.finish")
                            }
                        }
                    }
                }
                StudioPrintRibbon(progress: progress / 100, tint: tint)
            }
            ZStack(alignment: .topTrailing) {
                VStack(alignment: .leading, spacing: StudioSpace.x8) { jobControls(snapshot) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Speed is one small menu on the buttons' line (owner, 10 Nov 2026).
                if device.canSendControlCommands, current, StudioPrintControlReport(snapshot).isPrinting {
                    StudioPrintControlPanel(device: device, snapshot: snapshot, divider: false, tab: .fans,
                                            speedMenuOnly: true, activityOutcome: activityOutcomeBinding)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.job.card")
    }

    /// The color of the spool feeding the active nozzle. Nil when it is not
    /// reported, or too pale to read on the panel (the app's green stands in).
    static func printingFilamentColor(_ snapshot: StudioPrinterSnapshot) -> Color? {
        guard let extruder = StudioPrintControlReport(snapshot).currentExtruderID,
              let slot = snapshot.loadedSlot(extruderID: extruder), let tray = snapshot.tray(for: slot),
              let hex = SlotColor.trayColors(tray).first, hex.count >= 6, let rgb = UInt32(hex.prefix(6), radix: 16) else { return nil }
        let red = Double((rgb >> 16) & 255) / 255, green = Double((rgb >> 8) & 255) / 255, blue = Double(rgb & 255) / 255
        guard 0.2126 * red + 0.7152 * green + 0.0722 * blue < 0.8 else { return nil }
        return Color(red: red, green: green, blue: blue)
    }

    private func stageNotes(_ snapshot: StudioPrinterSnapshot, noticeCodes: [String]) -> AnyView {
        stageNotesContent(snapshot, noticeCodes: noticeCodes).studioErased()
    }

    @ViewBuilder private func stageNotesContent(_ snapshot: StudioPrinterSnapshot, noticeCodes: [String]) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            if showsJobDetails(snapshot) { jobDetails(snapshot) }
            if !confirmedStoppedTask { preparationChecklist(snapshot) }
            if hotendRackNeedsReview { hotendLine }
            if !noticeCodes.isEmpty {
                Button { deviceTab = "Assistant" } label: {
                    Label("Printer alerts · \(noticeCodes.count)", systemImage: "exclamationmark.circle")
                }
                .buttonStyle(.studioQuiet).accessibilityIdentifier("device.notices.open")
            }
            if !confirmedStoppedTask, let activity = StudioDevicePresentation.activity(snapshot) {
                activityLine(activity, paused: StudioDevicePresentation.activityIsPause(snapshot))
            }
        }
    }

    // MARK: Stage

    private func stageArea(noticeCodes: [String]) -> AnyView {
        stageAreaContent(noticeCodes: noticeCodes).studioErased()
    }

    @ViewBuilder private func stageAreaContent(noticeCodes: [String]) -> some View {
        if deviceTab == "Status" {
            VStack(spacing: StudioSpace.x12) {
                // The picture keeps its full 16:9 width; the filament takes what is left below it.
                camera(divider: false)
                    .frame(maxWidth: .infinity)
                    .background(StudioColor.surface)
                    .clipShape(RoundedRectangle(cornerRadius: Self.stageRadius, style: .continuous))
                    .layoutPriority(1)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("device.camera.hero")
                if let snapshot = device.displaySnapshot {
                    ScrollView {
                        StudioDeviceFilamentPanel(device: device, snapshot: snapshot,
                                                  openSheet: { filamentSheet = $0 }, divider: false, stage: true)
                            .disabled(!device.statusIsFresh)
                            .padding(.horizontal, StudioSpace.x24).padding(.vertical, StudioSpace.x12)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: Self.stageRadius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Self.stageRadius, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 0.5))
                } else {
                    Spacer(minLength: 0)
                }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: StudioSpace.gutter) {
                    page(sideBySide: true, monitorWidth: 0, emptyHeight: 0, noticeCodes: noticeCodes, chrome: false)
                }
                .padding(StudioSpace.gutter)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: Self.stageRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Self.stageRadius, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 0.5))
            .accessibilityIdentifier("device.stage.page")
        }
    }
}

/// Which Device screen to show: the new one (the print first, camera and
/// filament beside it) or the earlier page layout. A setting until the
/// earlier layout is retired; screen tests pin their choice with
/// STUDIO_DEVICE_STAGE (1 or 0), which wins over the setting.
enum StudioDeviceLayoutPreference {
    static let defaultIsNew = true
    static var key: String {
        let session = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:))
        return "studio.device.newLayout" + (session.map { "." + $0.uuidString } ?? "")
    }
    static func usesNewLayout(environment: [String: String] = ProcessInfo.processInfo.environment,
                              defaults: UserDefaults = .standard, key: String = StudioDeviceLayoutPreference.key) -> Bool {
        switch environment["STUDIO_DEVICE_STAGE"] {
        case "1", "2": return true
        case "0": return false
        default: return defaults.object(forKey: key) as? Bool ?? defaultIsNew
        }
    }

    /// The board of tiles (owner's pick, 13 Nov 2026) is the new screen wherever it fits; the
    /// stage (1) and the page layout (0) stay for smaller windows and for the screen tests
    /// written against them. A test asks for the board with STUDIO_DEVICE_STAGE=2.
    static func usesBoard(environment: [String: String] = ProcessInfo.processInfo.environment,
                          defaults: UserDefaults = .standard, key: String = StudioDeviceLayoutPreference.key) -> Bool {
        switch environment["STUDIO_DEVICE_STAGE"] {
        case "2": return true
        case "0", "1": return false
        default: return defaults.object(forKey: key) as? Bool ?? defaultIsNew
        }
    }
}

/// iPadOS blocked Local Network access: a way straight to Studio's page in Settings.
@MainActor enum StudioLocalNetworkSettings {
    /// Set when the owner leaves for Settings; read once when the app is active again.
    private static var openedSettings = false

    nonisolated static func isPermissionMessage(_ message: String) -> Bool {
        message.contains("Local Network access is denied")
    }

    static func open() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openedSettings = true
        UIApplication.shared.open(url)
    }

    static func consumeReturn() -> Bool {
        defer { openedSettings = false }
        return openedSettings
    }
}

struct StudioLocalNetworkSettingsButton: View {
    let identifier: String

    var body: some View {
        Button { StudioLocalNetworkSettings.open() } label: {
            Label("Open Settings", systemImage: "gear")
                .studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                .padding(.horizontal, StudioSpace.x16)
                .frame(minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: .neutral, radius: StudioRadius.control))
        .help("Open Polyform Slicer's page in Settings to allow Local Network access")
        .accessibilityIdentifier(identifier)
    }
}

/// A calm Device section (calm spec: "turn the cards into calm sections with
/// hairline dividers"): no fill and no border on the one ground colour, a
/// 0.5 pt divider above (left out for the first section of a column), the
/// title row, then the content. Same shape as `StudioCard`, so either fits.
struct StudioDeviceSection<Header: View, Content: View>: View {
    let divider: Bool
    let spacing: CGFloat
    let header: Header
    let content: Content

    init(divider: Bool = true, spacing: CGFloat = StudioSpace.x12,
         @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.divider = divider
        self.spacing = spacing
        self.header = header()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if divider {
                Rectangle().fill(StudioColor.divider).frame(height: 0.5)
                    .padding(.bottom, StudioSpace.x4)
                    .accessibilityHidden(true)
            }
            if Header.self != EmptyView.self {
                if Header.self is StudioAccessibilityHeader.Type {
                    header
                } else {
                    header.accessibilityAddTraits(.isHeader)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

extension StudioDeviceSection where Header == EmptyView {
    init(divider: Bool = true, spacing: CGFloat = StudioSpace.x12, @ViewBuilder content: () -> Content) {
        self.init(divider: divider, spacing: spacing, header: { EmptyView() }, content: content)
    }
}

/// The calm section title on Device: 17 pt semibold, primary.
struct StudioDeviceSectionTitle: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A 3D printer (an enclosed frame, gantry, nozzle and bed), for the Device
/// empty state: the SF Symbols printers are paper printers. Neutral, drawn
/// with the text colour so it follows Increase Contrast.
struct StudioPrinterGlyph: View {
    var size: CGFloat = 44
    var color: Color = StudioColor.textSecondary

    var body: some View {
        Canvas { context, canvas in
            let s = canvas.width / 44
            let line = StrokeStyle(lineWidth: 2.4 * s, lineCap: .round, lineJoin: .round)
            // The enclosure.
            let frame = Path(roundedRect: CGRect(x: 4 * s, y: 4 * s, width: 36 * s, height: 36 * s),
                             cornerRadius: 7 * s, style: .continuous)
            context.stroke(frame, with: .color(color), style: line)
            // The gantry with the toolhead and nozzle.
            var gantry = Path()
            gantry.move(to: CGPoint(x: 10 * s, y: 14 * s)); gantry.addLine(to: CGPoint(x: 34 * s, y: 14 * s))
            context.stroke(gantry, with: .color(color), style: line)
            let head = Path(roundedRect: CGRect(x: 17 * s, y: 11 * s, width: 10 * s, height: 8 * s), cornerRadius: 2 * s)
            context.fill(head, with: .color(color))
            var nozzle = Path()
            nozzle.move(to: CGPoint(x: 19.5 * s, y: 19 * s)); nozzle.addLine(to: CGPoint(x: 24.5 * s, y: 19 * s))
            nozzle.addLine(to: CGPoint(x: 22 * s, y: 23 * s)); nozzle.closeSubpath()
            context.fill(nozzle, with: .color(color))
            // The printed part on the bed.
            let part = Path(roundedRect: CGRect(x: 18 * s, y: 26 * s, width: 8 * s, height: 6 * s), cornerRadius: 1.5 * s)
            context.fill(part, with: .color(color.opacity(0.6)))
            var bed = Path()
            bed.move(to: CGPoint(x: 10 * s, y: 33 * s)); bed.addLine(to: CGPoint(x: 34 * s, y: 33 * s))
            context.stroke(bed, with: .color(color), style: line)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Keep the native menu's identity when only live telemetry changes. The bridge
/// always refreshes its action closures and enabled state, including while open.
private struct StudioDeviceActionsMenu: View {
    struct State {
        let hasSnapshot: Bool
        let hasSession: Bool
        let canCheckCamera: Bool
    }
    struct Actions {
        let connectionSettings: () -> Void
        let printOptions: () -> Void
        let calibration: () -> Void
        let checkCamera: () -> Void
        let disconnect: () -> Void
        let connect: () -> Void
        var printerAlerts: (() -> Void)? = nil
    }
    let state: State
    let alerts: StudioPrintAlerts?
    let actions: Actions
    /// The iPhone's header: three dots in a round button.
    var phone = false

    @ViewBuilder var body: some View {
        if let alerts {
            StudioDeviceActionsWithAlerts(menu: self, alerts: alerts)
        } else {
            content(alerts: nil)
        }
    }

    fileprivate func content(alerts: StudioPrintAlerts?) -> some View {
        typealias Item = StudioNativeMenuButton.Item
        var sections: [[Item]] = []
        var navigation: [Item] = phone ? [Item(id: "device.connection.settings", title: "Connection settings", systemImage: "wifi")] : []
        var handlers: [String: () -> Void] = ["device.connection.settings": actions.connectionSettings]
        if state.hasSnapshot {
            navigation += [Item(id: "device.printOptions.open", title: "Print options", systemImage: "slider.horizontal.3")]
            handlers["device.printOptions.open"] = actions.printOptions
            if !phone {
                navigation.append(Item(id: "device.calibration.open", title: "Calibration", systemImage: "scope"))
                handlers["device.calibration.open"] = actions.calibration
            }
            if let open = actions.printerAlerts {
                navigation.append(Item(id: "phone.printer.alerts", title: "Printer alerts", systemImage: "exclamationmark.circle"))
                handlers["phone.printer.alerts"] = open
            }
        }
        if !navigation.isEmpty { sections.append(navigation) }
        if let alerts {
            var preferences = [Item(id: "device.alerts.enabled", title: "Print alerts", systemImage: "bell", selected: alerts.enabled)]
            handlers["device.alerts.enabled"] = { alerts.setEnabled(!alerts.enabled) }
            if alerts.enabled {
                preferences += [Item(id: "device.alerts.reminder", title: "Remind me at the estimated finish", systemImage: "clock", selected: alerts.finishReminder),
                                Item(id: "device.alerts.names", title: "Name prints in alerts", systemImage: "textformat", selected: alerts.showsPrintNames)]
                handlers["device.alerts.reminder"] = { alerts.finishReminder.toggle() }
                handlers["device.alerts.names"] = { alerts.showsPrintNames.toggle() }
                if !phone || alerts.remoteDeliveryAvailable || alerts.showsRemoteStatus {
                    preferences.append(Item(id: "device.alerts.remote", title: "Alerts when the app is closed", systemImage: "bell.badge", selected: alerts.remoteEnabled))
                    handlers["device.alerts.remote"] = { alerts.setRemoteEnabled(!alerts.remoteEnabled) }
                }
            }
            if alerts.showsRemoteStatus {
                preferences.append(Item(id: "device.alerts.remoteStatus", title: alerts.remoteStatus, systemImage: "info.circle", enabled: false))
            }
            sections.append(preferences)
        }
        var connection: [Item] = []
        if state.canCheckCamera {
            connection.append(Item(id: "device.camera.check", title: "Check camera access…", systemImage: "video.badge.checkmark"))
            handlers["device.camera.check"] = actions.checkCamera
        }
        if !connection.isEmpty { sections.append(connection) }
        if state.hasSession {
            sections.append([Item(id: "device.more.disconnect", title: "Disconnect", systemImage: "xmark.circle")])
            handlers["device.more.disconnect"] = actions.disconnect
        } else {
            sections.append([Item(id: "device.more.connect", title: "Connect", systemImage: "wifi")])
            handlers["device.more.connect"] = actions.connect
        }
        return StudioSymbol(phone ? "ellipsis" : "ellipsis.circle", size: phone ? 17 : 20, color: StudioColor.textPrimary)
            .frame(width: phone ? 36 : nil, height: phone ? 36 : nil)
            .background(phone ? StudioColor.surface : Color.clear, in: Circle())
            .frame(minWidth: StudioSize.iconButton, minHeight: StudioSize.iconButton)
            .accessibilityHidden(true)
            .overlay {
                StudioNativeMenuButton(sections: sections, actions: handlers,
                                       accessibilityLabel: "Printer actions", identifier: "device.more")
            }
    }
}

/// Alert preferences can change independently of printer telemetry. Keep this
/// observation active without rebuilding an unchanged UIKit menu.
private struct StudioDeviceActionsWithAlerts: View {
    let menu: StudioDeviceActionsMenu
    @ObservedObject var alerts: StudioPrintAlerts

    var body: some View { menu.content(alerts: alerts) }
}

#if targetEnvironment(simulator)
@MainActor private struct StudioStopEvidenceView: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var evidence: StudioDeviceUIFixture.StopEvidence
    var body: some View {
        let route = device.connectionUsesRemoteAccess ? "away" : "direct"
        let state = device.observedStoppedPrint != nil ? "stopped" : device.snapshot?.state ?? "waiting"
        Text("Synthetic Stop")
            .font(.caption2).foregroundStyle(StudioColor.textMuted)
            .accessibilityIdentifier("device.stop.evidence")
            .accessibilityValue("\(route);\(state);reads=\(evidence.reads);commands=\(evidence.commands)")
            .allowsHitTesting(false)
    }
}

@MainActor private struct StudioSavedNoReportEvidenceView: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var evidence: StudioSavedNoReportFixtureEvidence
    var body: some View {
        Text("Saved printer fixture")
            .accessibilityIdentifier("device.savedNoReport.evidence")
            .accessibilityValue("snapshot=\(device.snapshot == nil ? 0 : 1);authority=\(device.canSendControlCommands ? 1 : 0);commands=\(evidence.commandCount)")
            .allowsHitTesting(false)
    }
}
#endif
