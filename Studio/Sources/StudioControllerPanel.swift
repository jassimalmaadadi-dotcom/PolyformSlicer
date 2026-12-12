import SwiftUI
import UniformTypeIdentifiers

/// Compact native controller panel; every action uses the advertised capability
/// and current target. A completed worker action is never presented as a print.
struct StudioControllerPanel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var store: StudioControllerStore
    let package: StudioPrintPackage?
    let currentRevision: @MainActor () -> UInt64
    let preparePackage: @MainActor () async -> StudioPrintPackage?
    var packageReadinessIssue: @MainActor () -> String? = { "Open a model in Prepare before reviewing a plate." }
    var packageFailure: @MainActor () -> String? = { nil }
    var projectTitle: String = "Current project"
    var meshes: [SceneMesh] = []
    var sliceSummary: SliceSummary?
    var bedSize: SIMD2<Float> = SIMD2(350, 320)
    var materialColors = StudioMaterialColors(serialized: nil)
    // The value makes a LAN report a changed view input. The callback retains
    // read-time expiry on the panel's timeline and never supplies command authority.
    var localPrinterStatusForDisplay: StudioDevicePresentation.LocalPrinterStatus? = nil
    var localPrinterStatus: @MainActor () -> StudioDevicePresentation.LocalPrinterStatus? = { nil }
    var changeProjectSetup: (@MainActor () -> Void)? = nil
    // Only an explicit Print plate action supplies an intent. The owner claims
    // it once, outside this sheet, so rebuilding the view cannot repeat work.
    var printPlateIntent: UUID? = nil
    var claimPrintPlateIntent: @MainActor (UUID) -> Bool = { _ in false }
    /// The 1-based plate this review prepares and prints (Metadata/plate_N.gcode).
    var plateIndex: Int = 1
    /// That plate's bed in world space, so the thumbnail shows only its objects.
    var plates: [StudioViewportPlate] = []
    private enum ConnectionField: Hashable { case address, fingerprint, token }
    @FocusState private var focusedConnectionField: ConnectionField?
    @State private var address = ""
    @State private var fingerprint = ""
    @State private var certificate: Data?
    @State private var certificateName = "No certificate selected"
    @State private var token = ""
    @State private var remember = true
    @State private var showsImporter = false
    @State private var importsPairing = false
    @State private var configurationError: String?
    @State private var pendingIntent: StudioControllerIntent?
    @State private var confirmsAction = false
    @State private var frozenReview: FrozenPrintReview?
    @State private var frozenReviewState: FrozenReviewState = .absent
    @State private var isPanelVisible = false
    @State private var reviewActionGeneration = UUID()
    @State private var isPreparingPackage = false
    @State private var preparationProgress = "idle"
    @State private var thumbnailCamera = StudioCameraCommand(action: .fit)
    @State private var packagePreparationError: String?
    @State private var printFlowStage: PrintFlowStage = .idle
    @State private var manualReviewIntent: UUID?
    @State private var claimedManualReviewIntent: UUID?
    @State private var replacesCompletedPreparation = false
    @State private var axis = "x"
    @State private var distance = 1
    @State private var amsID = ""
    @State private var temperature = 45
    @State private var minutes = 120
    // The qualified package exporter currently emits one plate at index zero.
    // The controller uses one-based numbering. Do not offer nonexistent plates.
    @State private var panelSize = CGSize(width: 680, height: 756)
    @State private var printOutcomeScrollRequest = 0
    @State private var showsSavedConnectionSettings = false

    @State private var confirmPreviousPrintStopped = false
    private struct FrozenPrintReview {
        let id = UUID()
        let saved: StudioControllerSavedPrintReview
        let package: StudioPrintPackage
        let preparation: StudioControllerJob
        let clientInstanceID: UUID
        let observedPrinterSerial: String?
        let title: String
        let summary: StudioControllerStore.PrintConfirmationSummary
        let meshes: [SceneMesh]
        let sliceSummary: SliceSummary?
        let bedSize: SIMD2<Float>
        let plates: [StudioViewportPlate]
        let materialColors: StudioMaterialColors
        let capturedAt: Date
        var confirmation: StudioControllerStore.PrintConfirmation?
    }
    private enum FrozenReviewState: Equatable {
        case absent, ready, retired(String), consumed
        var name: String {
            switch self {
            case .absent: return "absent"
            case .ready: return "ready"
            case .retired: return "retired"
            case .consumed: return "consumed"
            }
        }
    }
    private enum PrintFlowStage: Equatable {
        case idle, checkingConnection, preparing, waitingForPreparation(UUID), reviewing, ready, stopped(String)
        var isWorking: Bool {
            switch self {
            case .checkingConnection, .preparing, .waitingForPreparation, .reviewing: return true
            default: return false
            }
        }
        var title: String {
            switch self {
            case .checkingConnection: return "Checking printer connection…"
            case .preparing: return "Getting plate ready…"
            case .waitingForPreparation: return "Checking this plate…"
            case .reviewing: return "Checking filament and print options…"
            case .ready: return "Review your print choices"
            case .stopped(let message): return message
            case .idle: return ""
            }
        }
    }
    private var activeReviewIntent: UUID? { manualReviewIntent ?? printPlateIntent }
    private var isSettingUpUnpairedMac: Bool {
        printPlateIntent == nil && !store.hasPairedConnection && store.attempt == nil && store.printReview == nil
    }
    var body: some View {
        ScrollViewReader { proxy in
            TimelineView(.periodic(from: .now, by: 2)) { _ in
                Form { Group {
                    if showsAccessiblePrintOutcome {
                        Section { printAction }
                            .id("controller.printOutcomeSection")
                    }
                    if store.phase != .connected {
                        if !store.hasPairedConnection { connectionSetup }
                        else {
                            Section("Printer connection") {
                                Label(store.connectionRecovery == .reconnecting || store.phase == .connecting
                                      ? "Reconnecting automatically…" : "Print connection unavailable",
                                      systemImage: "wifi")
                                if let message = store.message { Text(message).font(.footnote) }
                                Button("Connection settings") { showsSavedConnectionSettings.toggle() }
                                    .accessibilityIdentifier("controller.savedConnectionSettings")
                            }
                            if showsSavedConnectionSettings { connectionSetup }
                        }
                    }
                    if !isSettingUpUnpairedMac { controllerStatus }
                    savedReviewContent
                    if !isSettingUpUnpairedMac && ((frozenReview == nil && !hasCurrentReview) || packagePreparationError != nil || reviewNeedsAttention) { printPreparation }
                    if store.attempt != nil {
                        Section(store.attempt?.request.kind == .print ? "Print progress" : "Checking the plate") {
                            Text(store.attempt?.request.kind == .print
                                 ? "This request is being tracked. Do not resend it."
                                 : "Polyform Slicer is checking the existing request. The plate will not be sent again.").font(.footnote)
                            if store.attempt?.request.kind == .preparePrint, store.attempt?.job?.state == .uncertain {
                                Button("Inspect existing preparation") { Task { await store.inspectPreparation() } }
                                    .disabled(!store.canInspectPreparation).accessibilityIdentifier("controller.inspectPreparation")
                                Text("Inspection checks the existing attempt without opening the package again.").font(.footnote)
                            }
                            if store.canAcknowledgePrint {
                                Button("Previous print has stopped…") { confirmPreviousPrintStopped = true }
                                    .accessibilityIdentifier("controller.acknowledgePrint")
                                    .confirmationDialog("Confirm the previous print has stopped", isPresented: $confirmPreviousPrintStopped, titleVisibility: .visible) {
                                        Button("I checked — the print has stopped") { Task { await store.acknowledgeStoppedPrint() } }
                                        Button("Cancel", role: .cancel) { }
                                    } message: {
                                        Text("Confirm on the printer or Handy that the previous job is no longer running. Its send outcome stays recorded as unknown. Nothing will be resent; a new print needs a new review.")
                                    }
                            }
                        }
                    }
                    if store.phase == .connected {
                        Section {
                            DisclosureGroup { connectionSettings } label: {
                                Text("Connection settings").accessibilityIdentifier("controller.connectionSettings")
                            }
                        }
                    }
                    if printPlateIntent == nil && !isSettingUpUnpairedMac {
                        Section {
                            DisclosureGroup { printerControls } label: {
                                Text("Printer controls").accessibilityIdentifier("controller.printerControls")
                            }
                        }
                    }
                    Section {
                        DisclosureGroup { technicalDetails } label: {
                            Text("Technical details").accessibilityIdentifier("controller.technicalDetails")
                        }
                    }
                }.studioFormRow() }
                .listSectionSpacing(12)
                // The calm Form look: raised rows on the surface ground.
                .studioFormSheet()
                // Retirement only. This never captures a confirmation, refreshes
                // metadata or changes the Store's private authority/lifetimes.
                .onChange(of: currentFrozenRetirementReason) { _, reason in
                    if let reason { retireFrozenReview(reason) }
                }
            }
            .onChange(of: printOutcomeScrollRequest) { _, _ in
                Task { @MainActor in
                    await Task.yield()
                    guard isPanelVisible, showsAccessiblePrintOutcome else { return }
                    if reduceMotion { proxy.scrollTo("controller.printOutcomeSection", anchor: .top) }
                    else { withAnimation { proxy.scrollTo("controller.printOutcomeSection", anchor: .top) } }
                }
            }
            .onChange(of: store.printState) { _, state in
                // Reveal a newly blocked attempt once. Ordinary status polling
                // and later telemetry must not move the reader's position.
                guard dynamicTypeSize.isAccessibilitySize,
                      state == .notSent || state == .authorizationUnavailable else { return }
                printOutcomeScrollRequest += 1
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !isSettingUpUnpairedMac { workflowActions }
        }
        .navigationTitle(printPlateIntent == nil ? "Manual computer pairing" : "Print plate")
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if focusedConnectionField != nil {
                    Spacer()
                    Button { focusedConnectionField = nil } label: {
                        Text("Done")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                        .accessibilityLabel("Finish editing connection settings")
                        .accessibilityIdentifier("controller.connectionEditing.done")
                }
            }
        }
        .tint(StudioColor.textPrimary)
        .onAppear {
            isPanelVisible = true
            if let c = store.configuration { address = c.baseURL.absoluteString; fingerprint = c.certificateSHA256; certificate = c.certificateDER; certificateName = "Saved Companion certificate" }
        }
        .task(id: scenePhase == .active ? activeReviewIntent : nil) {
            guard scenePhase == .active, let intent = activeReviewIntent else { return }
            if manualReviewIntent == intent {
                guard claimedManualReviewIntent != intent else { return }
                claimedManualReviewIntent = intent
            } else {
                guard claimPrintPlateIntent(intent) else { return }
            }
            await continueToPrintReview(replacingCompletedPreparation: manualReviewIntent == intent && replacesCompletedPreparation)
        }
        .onChange(of: printPlateIntent) { _, _ in manualReviewIntent = nil }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                reviewActionGeneration = UUID()
                retireFrozenReview("Review paused. Refresh review before printing.")
                if printFlowStage.isWorking { printFlowStage = .stopped("Review paused. Check the existing plate status before continuing.") }
            }
        }
        .onDisappear {
            isPanelVisible = false; reviewActionGeneration = UUID()
            retireFrozenReview("Review closed. Review the choices again before printing.")
            if printFlowStage.isWorking { printFlowStage = .stopped("Review closed. Check the existing plate status before continuing.") }
        }
        .fileImporter(isPresented: $showsImporter, allowedContentTypes: [.data]) { result in
            let startedAt = Date()
            do {
                let url = try result.get(); let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let facts = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard facts.isRegularFile == true, let size = facts.fileSize, size > 0,
                      size <= (importsPairing ? 131_072 : 65_536) else { throw StudioControllerError.invalidConfiguration }
                let data = try Data(contentsOf: url)
                if importsPairing {
                    let pairing = try StudioControllerPairing.decode(data)
                    address = pairing.configuration.baseURL.absoluteString
                    fingerprint = pairing.configuration.certificateSHA256
                    certificate = pairing.configuration.certificateDER
                    certificateName = "Imported Mac certificate"
                    token = pairing.token
                    // The file verified (fingerprint and certificate included): connect right away.
                    configurationError = nil
                    connect(startedAt: startedAt)
                    return
                } else {
                    certificate = data; certificateName = url.lastPathComponent
                }
                configurationError = nil
            } catch {
                if importsPairing, case .success = result { StudioPairingUsage(startedAt: startedAt).finish(false) }
                configurationError = importsPairing ? "The pairing file could not be verified. Import the file made by Polyform Slicer Companion on your computer." : StudioControllerError.invalidCertificate.localizedDescription
            }
        }
        .confirmationDialog("Send this action to the selected printer?", isPresented: $confirmsAction, titleVisibility: .visible) {
            Button("Send action") { if let pendingIntent { Task { await store.send(pendingIntent) } } }
        } message: { Text("Confirm the printer is clear and ready. The command will be sent once; an uncertain outcome will not be retried.") }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { panelSize = $0 }
    }
    private var connectionSetup: some View {
        Section("Your computer") { connectionSettings }
    }
    @ViewBuilder private var connectionSettings: some View {
                    Text("Printing and printer controls need your computer to be ready and allowed to send them. Connecting alone does not enable them.")
                        .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    Button { importsPairing = true; showsImporter = true } label: {
                        Label("Import pairing file from your computer", systemImage: "square.and.arrow.down")
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                        .buttonStyle(.borderless).accessibilityIdentifier("controller.importPairing")
                    Text("Polyform Slicer connects as soon as the file checks out. Keep the file private; it contains your computer's token.")
                        .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    Text("Or enter the details manually").font(.footnote.weight(.semibold)).foregroundStyle(StudioColor.textSecondary)
                    VStack(alignment: .leading, spacing: StudioSpace.x4) {
                        Text("Mac address").font(.caption).foregroundStyle(StudioColor.textSecondary)
                        TextField("https://controller.local:8443", text: $address)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .focused($focusedConnectionField, equals: .address)
                        .submitLabel(.done).onSubmit { focusedConnectionField = nil }
                        .accessibilityIdentifier("controller.address")
                        .accessibilityLabel("Mac address")
                    }
                    VStack(alignment: .leading, spacing: StudioSpace.x4) {
                        Text("Certificate SHA-256 fingerprint").font(.caption).foregroundStyle(StudioColor.textSecondary)
                        TextField("Certificate SHA-256 fingerprint", text: $fingerprint)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focusedConnectionField, equals: .fingerprint)
                        .submitLabel(.done).onSubmit { focusedConnectionField = nil }
                        .accessibilityIdentifier("controller.fingerprint")
                    }
                    Button(certificateName) { importsPairing = false; showsImporter = true }.accessibilityIdentifier("controller.certificate")
                    VStack(alignment: .leading, spacing: StudioSpace.x4) {
                        Text("Mac token").font(.caption).foregroundStyle(StudioColor.textSecondary)
                        SecureField(store.savedTokenAvailable ? "Saved token available" : "Mac token", text: $token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focusedConnectionField, equals: .token)
                        .submitLabel(.done).onSubmit { focusedConnectionField = nil }
                        .accessibilityIdentifier("controller.token")
                    }
                    Toggle("Remember token in Keychain", isOn: $remember).tint(StudioColor.accent)
                    if let instanceID = store.clientInstanceID {
                        LabeledContent("App pairing ID", value: instanceID.uuidString.lowercased())
                            .textSelection(.enabled).accessibilityIdentifier("controller.clientInstanceID")
                        Text("Made by this app and saved on this iPad. Add this ID to Polyform Slicer Companion on your computer before printing through it.")
                            .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    } else { Text("App pairing ID could not be saved. Supervised printing is unavailable.").font(.footnote) }
                    VStack(alignment: .leading, spacing: 8) {
                        if let feedback = configurationError ??
                            (store.phase != .connected && store.phase != .connecting ? connectionMessage : nil) {
                            Text(feedback).font(.footnote).foregroundStyle(StudioColor.dangerText)
                                .accessibilityIdentifier("controller.connectionFeedback")
                        }
                        HStack {
                            Button { connect() } label: {
                                HStack(spacing: 8) {
                                    if store.phase == .connecting { ProgressView() }
                                    Text(store.phase == .connecting ? "Connecting…" :
                                            store.phase == .connected ? "Reconnect Mac" : "Connect Mac")
                                }
                                .frame(minHeight: 44).contentShape(Rectangle())
                            }
                            .disabled(store.isBusy || workflowIsBusy).accessibilityIdentifier("controller.connect")
                            .buttonStyle(.studioPrimary)
                            if store.phase != .disconnected {
                                Button("Disconnect Mac") { store.disconnect() }.accessibilityIdentifier("controller.disconnect")
                                    .frame(minHeight: 44).contentShape(Rectangle()).buttonStyle(.studioSecondary)
                            }
                        }
                    }
                
    }
    private var controllerStatus: some View {
        Section {
            let layout = compactPrintLayout ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
            layout {
                plateThumbnail
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(presentedProjectTitle).font(.headline).lineLimit(2)
                            .accessibilityIdentifier("controller.projectTitle")
                            .accessibilityLabel("Project").accessibilityValue(presentedProjectTitle)
                        HStack(spacing: 16) {
                            Label("Plate \(plateIndex)", systemImage: "square.stack")
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("controller.review.plate")
                            if let summary = presentedSliceSummary, summary.estimatedSeconds.isFinite, summary.estimatedSeconds > 0 {
                                Label(printDuration(summary.estimatedSeconds), systemImage: "clock")
                                    .accessibilityLabel("Estimated time").accessibilityValue(printDuration(summary.estimatedSeconds))
                            }
                        }.font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                        printerSummary
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    printerRefreshButton
                }
            }.padding(.vertical, 2)
            if let message = displayedMessage, printFlowStage == .idle, store.printState == nil {
                Text(message).font(.footnote).accessibilityIdentifier("controller.message")
            }
            if let configurationError, store.phase == .connected { Text(configurationError).foregroundStyle(StudioColor.dangerText) }
        }
    }
    private var presentedProjectTitle: String { frozenReview?.title ?? projectTitle }
    private var presentedSliceSummary: SliceSummary? {
        if let frozenReview { return frozenReview.sliceSummary }
        return sliceSummary
    }
    private var plateThumbnail: some View {
        let presentedMeshes = frozenReview?.meshes ?? meshes
        return Group {
            if !presentedMeshes.isEmpty {
                StudioViewport(meshes: presentedMeshes, preview: nil, layer: 0, selectedObjectID: nil,
                    showPreview: false, bedSize: frozenReview?.bedSize ?? bedSize, onSelect: { _ in }, cameraCommand: thumbnailCamera,
                    materialColors: frozenReview?.materialColors ?? materialColors, plates: frozenReview?.plates ?? plates)
                    .allowsHitTesting(false).accessibilityHidden(true)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up").font(.title2)
                    Text("No preview").font(.caption)
                }.foregroundStyle(StudioColor.textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(StudioColor.control)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Plate preview unavailable")
            }
        }
        .frame(width: compactPrintLayout ? nil : 88, height: 88)
        .clipShape(RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
        .accessibilityIdentifier("controller.plateThumbnail")
    }
    private func printDuration(_ seconds: Double) -> String {
        let minutes = Int(min(Double(Int.max / 60), max(0, seconds)) / 60)
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }
    private var compactPrintLayout: Bool { panelSize.width < 620 || dynamicTypeSize.isAccessibilitySize }
    private var currentLocalPrinterDisplay: StudioDevicePresentation.LocalPrinterStatus? {
        let current = localPrinterStatus()
        // A read can expire before the next store publication. Prefer the
        // passed display value only while the fresh callback still agrees.
        return current == localPrinterStatusForDisplay ? localPrinterStatusForDisplay : current
    }
    private var localReportedPrinterState: String? {
        StudioDevicePresentation.localPrinterState(currentLocalPrinterDisplay,
            controller: store.status, controllerIsFresh: store.statusIsFresh)
    }
    private var localActiveJobWarning: String? {
        StudioDevicePresentation.localActiveJobWarning(currentLocalPrinterDisplay,
            controller: store.status, controllerIsFresh: store.statusIsFresh)
    }
    private var reportedPrinterState: String {
        if let local = localReportedPrinterState { return local }
        if let observed = store.currentObservedPrint { return observed.phaseTitle }
        guard store.status?.printer != nil else { return "Not reported" }
        guard store.statusIsFresh else { return "Updating status…" }
        let state = store.status?.printer?.state ?? "unknown"
        return state == "unknown" ? "Not reported" : state
    }
    private var printerStateSource: String {
        if localReportedPrinterState != nil { return "From local printer connection" }
        if store.currentObservedPrint != nil { return "Reported through the print connection" }
        if store.status?.printer == nil { return "Printer status is not verified yet." }
        return store.statusIsFresh ? "Reported through the print connection" : "Updating printer status…"
    }
    private var printerRefreshButton: some View {
        Button { Task { await store.refresh() } } label: {
            Image(systemName: "arrow.clockwise").frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.borderless)
            .accessibilityLabel("Refresh printer checks").accessibilityIdentifier("controller.refresh")
            .disabled(store.isBusy || store.phase != .connected)
            .overlay { if store.isBusy { ProgressView().allowsHitTesting(false).accessibilityLabel("Checking printer") } }
    }
    private var printerSummary: some View {
        let displayedState = reportedPrinterState
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        let _ = StudioSettingsScrollDiagnostics.presentationObserverForTesting?(ObjectIdentifier(store), "controller.reportedPrinterState", displayedState)
        #endif
        return VStack(alignment: .leading, spacing: 3) {
            Label(store.status?.printer.map { $0.name.isEmpty ? $0.id : $0.name } ?? (store.isBusy ? "Checking printer selection…" : "Printer not reported"),
                  systemImage: "printer")
                .font(.subheadline.weight(.semibold)).lineLimit(2)
            Text("Current printer: " + displayedState)
                .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                .accessibilityElement(children: .ignore).accessibilityLabel("Current printer")
                .accessibilityValue(displayedState)
                .accessibilityIdentifier("controller.reportedPrinterState")
            if let warning = localActiveJobWarning {
                Text(warning).font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("controller.activeJobWarning")
            }
        }
    }
    @ViewBuilder private var printerControls: some View {
                    Text(store.blockingReason).font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    action("Request printer status", intent: .refreshStatus)
                    action("Home all axes", intent: .home)
                    StudioSegmented("Axis", selection: $axis, options: ["x", "y", "z"].map { ($0, $0.uppercased()) },
                                    identifierPrefix: "controller.axis")
                    StudioSegmented("Distance", selection: $distance, options: [-10, -1, 1, 10].map { ($0, "\($0) mm") },
                                    identifierPrefix: "controller.distance")
                    action("Move selected axis", intent: .jog(axis: axis, distance: distance))
                    TextField("AMS identifier from your computer", text: $amsID).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Stepper("Drying temperature: \(temperature) °C", value: $temperature, in: 40...70, step: 5)
                    Stepper("Drying duration: \(minutes) minutes", value: $minutes, in: 30...1440, step: 30)
                    action("Start AMS drying", intent: .dryStart(amsID: amsID, temperature: temperature, minutes: minutes))
                    action("Stop AMS drying", intent: .dryStop(amsID: amsID))
                
    }
    private var preparationCanBeReused: Bool {
        package.map { store.hasCompletedPreparation(package: $0, plateIndex: plateIndex, currentRevision: currentRevision()) } ?? false
    }
    // A negative presentation fence only. A historical job cannot restore the
    // Store's native revision/session binding, even when its bytes match.
    private func previousPreparationMatchesPacket(_ package: StudioPrintPackage) -> Bool {
        guard let completed = store.lastJob, completed.kind == .preparePrint,
              completed.state == .succeeded else { return false }
        return completed.parameters?["artifact_sha256"] == .string(package.archiveSHA256)
            && completed.parameters?["plate_index"] == .integer(Int64(plateIndex))
    }
    private var replacesPreviousPreparation: Bool {
        preparationCanBeReused || package.map(previousPreparationMatchesPacket) == true
    }
    private var repeatedPreparationExplanation: String {
        "The previous plate check cannot be reused. Tap Check plate again to continue."
    }
    private var hasCurrentReview: Bool {
        guard let saved = store.printReview else { return false }
        return reviewMatchesSelection(saved)
    }
    private var currentFrozenRetirementReason: String? {
        guard frozenReviewState == .ready, let frozenReview else { return nil }
        return frozenRetirementReason(frozenReview)
    }
    @MainActor private func frozenRetirementReason(_ frozen: FrozenPrintReview) -> String? {
        guard isPanelVisible, scenePhase == .active else { return "Review paused. Refresh review before printing." }
        guard frozen.confirmation != nil else { return "Review this plate again before printing." }
        guard package == frozen.package, currentRevision() == frozen.package.revision else {
            return "The plate changed. Review the current slice before printing."
        }
        guard store.attempt == nil, store.taskControlAttempt?.isUnresolved != true else {
            return "Check the outstanding printer request before reviewing another print."
        }
        guard store.phase == .connected, store.configuration == frozen.saved.configuration else {
            return "The print connection changed. Refresh review before printing."
        }
        guard store.clientInstanceID == frozen.clientInstanceID,
              let report = store.status, report.controller_id == frozen.saved.intent.controller_id,
              report.session_id == frozen.saved.intent.session_id,
              report.printer == nil || report.printer?.id == frozen.saved.intent.printer_id,
              store.printerIdentityMatchesMonitoring != false else {
            return "The selected printer or connection changed. Review the choices again."
        }
        if let original = frozen.observedPrinterSerial, let current = store.observedPrinterSerialSHA256, original != current {
            return "The selected printer changed. Review the choices again."
        }
        guard store.printReview == frozen.saved, store.lastJob == frozen.preparation,
              store.hasCompletedPreparation(package: frozen.package, plateIndex: plateIndex, currentRevision: currentRevision()) else {
            return "The plate check or saved choices changed. Refresh review before printing."
        }
        let now = Date()
        guard now >= frozen.capturedAt else { return "The clock changed. Refresh review before printing." }
        guard let review = frozen.saved.review, now < review.expiresAt else {
            return "Review expired. Refresh review before printing."
        }
        // Busy alone says nothing about the frozen choices. The Store's final
        // submission owns any wait behind an existing read-only status check.
        if !store.isBusy, !store.canPrintPreparedPackage(frozen.package, plateIndex: plateIndex, currentRevision: currentRevision()) {
            return store.printUnavailableExplanation(package: frozen.package, plateIndex: plateIndex, currentRevision: currentRevision())
                ?? "Review is no longer current. Refresh review before printing."
        }
        return nil
    }
    @MainActor private func retireFrozenReview(_ reason: String) {
        guard frozenReviewState == .ready, frozenReview != nil else { return }
        frozenReview?.confirmation = nil
        frozenReviewState = .retired(reason)
    }
    /// Called only by completion of an explicit review action. Never called by
    /// polling, context changes, view appearance or the final Print button.
    @MainActor @discardableResult private func captureFrozenReview(package exactPackage: StudioPrintPackage) -> Bool {
        guard isPanelVisible, scenePhase == .active, !Task.isCancelled,
              store.canPrintPreparedPackage(exactPackage, plateIndex: plateIndex, currentRevision: currentRevision()),
              let saved = store.printReview, saved.review != nil,
              let preparation = store.lastJob, preparation.kind == .preparePrint, preparation.state == .succeeded,
              let clientID = store.clientInstanceID,
              let confirmation = store.capturePrintConfirmation(package: exactPackage, plateIndex: plateIndex, currentRevision: currentRevision()) else { return false }
        frozenReview = .init(saved: saved, package: exactPackage, preparation: preparation,
            clientInstanceID: clientID, observedPrinterSerial: store.observedPrinterSerialSHA256,
            title: projectTitle, summary: confirmation.summary, meshes: meshes, sliceSummary: sliceSummary,
            bedSize: bedSize, plates: plates, materialColors: materialColors, capturedAt: Date(), confirmation: confirmation)
        frozenReviewState = .ready
        return true
    }
    @MainActor private func submitFrozenPrint() {
        guard frozenReviewState == .ready, var frozen = frozenReview, let confirmation = frozen.confirmation else { return }
        if let reason = frozenRetirementReason(frozen) { retireFrozenReview(reason); return }
        // Consume synchronously before scheduling work. A second tap cannot
        // recapture or submit this confirmation, even before Store.isBusy flips.
        frozen.confirmation = nil; frozenReview = frozen; frozenReviewState = .consumed
        Task { await store.submitPrint(package: frozen.package, plateIndex: plateIndex,
                                      confirmation: confirmation, currentRevision: currentRevision) }
    }
    @MainActor private func requestPrintReview() {
        guard !workflowIsBusy, let exactPackage = package,
              store.canReviewPreparedPrint(package: exactPackage, plateIndex: plateIndex, currentRevision: currentRevision()) else { return }
        retireFrozenReview("Previous choices are shown until a new review is ready.")
        let operation = UUID(); reviewActionGeneration = operation
        printFlowStage = .reviewing
        Task {
            guard reviewActionGeneration == operation, isPanelVisible, scenePhase == .active, !Task.isCancelled else { return }
            if !store.canPrintPreparedPackage(exactPackage, plateIndex: plateIndex, currentRevision: currentRevision()) {
                await store.reviewPreparedPrint(package: exactPackage, plateIndex: plateIndex, currentRevision: currentRevision)
            }
            guard reviewActionGeneration == operation, isPanelVisible, scenePhase == .active, !Task.isCancelled else { return }
            printFlowStage = captureFrozenReview(package: exactPackage) ? .ready
                : .stopped(reviewFailureExplanation(package: exactPackage))
        }
    }
    private func reviewFailureExplanation(package: StudioPrintPackage) -> String {
        if store.isBusy { return "Printer status is updating. Review the choices again when it finishes." }
        return store.printUnavailableExplanation(package: package, plateIndex: plateIndex, currentRevision: currentRevision())
            ?? displayedMessage ?? "Review needs attention. Check the choices before printing."
    }
    private var workflowIsBusy: Bool { isPreparingPackage || printFlowStage.isWorking }
    private var printPreparation: some View {
        Section("Plate review") {
            if let package, package.revision == currentRevision() {
                Label(preparationCanBeReused ? "Plate ready to review" : "Slice ready", systemImage: "checkmark.circle")
                    .font(.subheadline).foregroundStyle(StudioColor.textSecondary).accessibilityIdentifier("controller.verifiedPackage")
                    .accessibilityValue(packageTestMetadata(package))
            }
            VStack(alignment: .leading, spacing: 6) {
                if printFlowStage.isWorking {
                    Text("Your plate and printer choices are being checked. Printing starts only after you confirm.")
                        .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                } else if !preparationCanBeReused, let issue = packageReadinessIssue() {
                    Text(issue).font(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("controller.packageReadiness")
                } else if preparationCanBeReused || store.printReview != nil {
                    Text(preparationCanBeReused ? "Check the plate, filament and nozzle before printing."
                         : "The previous review is saved in history. Check the current plate before printing.")
                        .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                } else {
                    Text("Check this plate with your printer, then review the filament and print options.")
                        .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
                if isPreparingPackage && !printFlowStage.isWorking { ProgressView("Getting plate ready…").accessibilityIdentifier("controller.preparingPackage") }
                if let packagePreparationError {
                    let failure = StudioPrintPackageFailurePresentation(packagePreparationError)
                    Label(failure.message, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(StudioColor.dangerText).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("controller.packagePreparationError")
                    if let details = failure.technicalDetails {
                        DisclosureGroup("Technical details") {
                            Text(details).font(.caption).textSelection(.enabled)
                                .accessibilityIdentifier("controller.packagePreparationDetails")
                        }.font(.footnote)
                    }
                }
                if let state = store.printReviewState, state != .saved, state != .requesting {
                    reviewStateNotice(state, hasSavedReview: store.printReview?.review != nil)
                        .accessibilityElement(children: .contain).accessibilityIdentifier("controller.reviewOutcome")
                }
            }
        }
    }
    private var preparationButton: some View {
        Button { prepareForPrinter() } label: {
            Text(replacesPreviousPreparation ? "Check plate again" : "Review plate")
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
            .disabled(workflowIsBusy || !store.canBeginPreparation || packageReadinessIssue() != nil)
            .accessibilityIdentifier("controller.prepareForPrinter")
            .accessibilityValue(explicitControllerTestSession == nil ? "" : preparationProgress)
            .buttonStyle(StudioPrintActionStyle(prominent: true))
    }
    private var showsAccessiblePrintOutcome: Bool {
        dynamicTypeSize.isAccessibilitySize && !printFlowStage.isWorking
            && frozenReviewState != .ready && store.printState != nil
    }
    private var workflowActions: some View {
        let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 12))
        return VStack(alignment: .leading, spacing: 10) {
            if printFlowStage.isWorking {
                ProgressView(printFlowStage.title).font(.subheadline)
                    .accessibilityIdentifier("controller.printFlowProgress")
            } else if frozenReviewState == .ready {
                Text("Check that the plate is clear and the reviewed filament and nozzle are ready, then tap Print.")
                    .font(.footnote).foregroundStyle(StudioColor.textSecondary)
            } else if let state = store.printState {
                if dynamicTypeSize.isAccessibilitySize {
                    Button { printOutcomeScrollRequest += 1 } label: {
                        HStack(spacing: 8) {
                            Text(printStateTitle(state)).font(.subheadline.weight(.semibold))
                            Spacer(minLength: 8)
                            Image(systemName: "arrow.up").font(.subheadline)
                        }
                        .foregroundStyle(printStateColor(state))
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel("Show print outcome")
                        .accessibilityValue(printStateTitle(state))
                        .accessibilityHint("Scrolls to the full print outcome and its details.")
                        .accessibilityIdentifier("controller.printOutcomeSummary")
                } else { printAction }
            } else if store.printReviewState == .requesting {
                ProgressView("Checking filament and print options…").font(.subheadline)
                    .accessibilityIdentifier("controller.printFlowProgress")
            } else if case .stopped(let detail) = printFlowStage {
                Label(detail, systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("controller.printFlowStopped")
            } else if frozenReviewState == .consumed {
                ProgressView("Checking this print…").font(.subheadline)
                    .accessibilityIdentifier("controller.printFlowProgress")
            }
            if case .retired(let reason) = frozenReviewState {
                Label(reason, systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("controller.reviewRetired")
            }
            if store.attempt != nil {
                layout {
                    if !compactPrintLayout { Spacer(minLength: 0) }
                    Button { Task { await store.reconcile() } } label: {
                        Text("Check status").frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .disabled(store.isBusy || store.phase != .connected)
                    .accessibilityIdentifier("controller.reconcile")
                    .buttonStyle(StudioPrintActionStyle(prominent: true))
                }
            } else {
                layout {
                    if !printFlowStage.isWorking, frozenReviewState != .ready {
                        if preparationCanBeReused {
                            reviewChoicesButton
                        } else {
                            preparationButton.frame(maxWidth: compactPrintLayout ? .infinity : 240)
                        }
                    }
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    // Keep a consumed/retired Print button in its original
                    // trailing position. A second tap must not hit Refresh.
                    if frozenReview != nil { finalPrintButton }
                }
                if frozenReview == nil, store.printState == nil, hasCurrentReview, let package,
                   let reason = store.printUnavailableExplanation(package: package, plateIndex: plateIndex, currentRevision: currentRevision()) {
                    Text(reason).font(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("controller.printUnavailableReason")
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("controller.workflowActions")
        .accessibilityValue(exposesFrozenReviewTestMetadata ? frozenReviewState.name : "")
    }
    private var reviewChoicesButton: some View {
        Button(action: requestPrintReview) {
            Text(frozenReview == nil ? "Review print choices" : "Refresh review")
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .disabled(workflowIsBusy || package.map { !store.canReviewPreparedPrint(package: $0, plateIndex: plateIndex, currentRevision: currentRevision()) } != false)
        .accessibilityIdentifier("controller.reviewPreparedPrint")
        .buttonStyle(StudioPrintActionStyle(prominent: frozenReview == nil))
    }
    private var finalPrintButton: some View {
        Button(action: submitFrozenPrint) {
            Text("Print").frame(minWidth: 100, minHeight: 44).contentShape(Rectangle())
        }
        .disabled(workflowIsBusy || frozenReviewState != .ready || currentFrozenRetirementReason != nil)
        .accessibilityIdentifier("controller.confirmation.print")
        .buttonStyle(StudioPrintActionStyle(prominent: true))
    }
    private var printAction: some View {
        VStack(alignment: .leading, spacing: 6) {
            printOperationNotice
            if store.printState == .notSent || store.printState == .authorizationUnavailable {
                DisclosureGroup {
                    if dynamicTypeSize.isAccessibilitySize {
                        printOperationDetails(reasonID: "controller.printFailureReason",
                                              supplementalReasonID: "controller.printUnavailableReason")
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                printOperationDetails(reasonID: "controller.printFailureReason",
                                                      supplementalReasonID: "controller.printUnavailableReason")
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: min(180, max(96, panelSize.height * 0.25)))
                        .accessibilityIdentifier("controller.printFailureDetailScroll")
                    }
                } label: {
                    Text("Why Print is unavailable")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                        .accessibilityIdentifier("controller.printFailureDetails")
                }
                .font(.footnote)
            } else if store.printState == nil, let reason = supplementalPrintUnavailableReason {
                Text(reason).font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("controller.printUnavailableReason")
            }
        }
    }
    private var supplementalPrintUnavailableReason: String? {
        guard let package,
              store.printState == nil || store.printState == .notSent || store.printState == .authorizationUnavailable,
              let reason = store.printUnavailableExplanation(package: package, plateIndex: plateIndex, currentRevision: currentRevision()),
              reason != store.printExplanation else { return nil }
        return reason
    }
    @ViewBuilder private var printOperationNotice: some View {
        if let state = store.printState {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if state == .checking || state == .submitting || state == .dispatching { ProgressView().controlSize(.small) }
                    Text(printStateTitle(state)).font(.subheadline.weight(.semibold))
                        .foregroundStyle(printStateColor(state))
                }
                Text(printStateExplanation(state)).font(.footnote)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("controller.printOutcome")
        }
    }
    private func printStateTitle(_ state: StudioControllerStore.PrintOperationState) -> String {
        switch state {
        case .checking: return "Checking this print…"
        case .authorizationUnavailable: return "Print is unavailable"
        case .notSent: return "Print was not sent"
        case .submitting: return "Sending print request…"
        case .queued: return "Print request queued"
        case .dispatching: return "Print request in progress"
        case .uncertain: return "Print outcome is unknown"
        case .preparing: return "Printer is preparing"
        case .taskStarted: return "Print started"
        case .paused: return "Print paused"
        case .taskFinished: return "Print finished — reported"
        case .taskFailed: return "Print failed or canceled"
        }
    }
    private func printStateExplanation(_ state: StudioControllerStore.PrintOperationState) -> String {
        switch state {
        case .checking: return "Checking the reviewed choices before sending the print request."
        case .authorizationUnavailable: return "No print request was submitted. The final check did not allow this print to be sent."
        case .notSent: return "This attempt did not start a print. The reason is available below."
        case .submitting: return "Waiting for a reply. This request will not be sent again."
        case .queued: return "Tracking this request. Printing is not yet confirmed."
        case .dispatching: return "Final checks and sending are in progress. Printing is not yet confirmed."
        case .uncertain: return "It is not known whether this print started. Check the status of this same job and the printer; do not resend."
        case .preparing: return "This print is preparing. Printing is not yet confirmed."
        case .taskStarted: return "This print is reported printing. Completion is not yet confirmed."
        case .paused: return "This print is reported paused. It will not resume automatically."
        case .taskFinished: return "This print is reported finished. Check the physical print."
        case .taskFailed: return "This print is reported failed or canceled. Nothing will be resent."
        }
    }
    @ViewBuilder private func printOperationDetails(reasonID: String, supplementalReasonID: String) -> some View {
        if let state = store.printState {
            Text(state.title).font(.footnote.weight(.semibold))
            Text(store.printExplanation ?? state.explanation).font(.footnote).textSelection(.enabled)
                .accessibilityIdentifier(reasonID)
            if let reason = supplementalPrintUnavailableReason {
                Text(reason).font(.footnote).foregroundStyle(StudioColor.textSecondary).textSelection(.enabled)
                    .accessibilityIdentifier(supplementalReasonID)
            }
        }
    }
    private func printStateColor(_ state: StudioControllerStore.PrintOperationState) -> Color {
        switch state {
        case .notSent: return StudioColor.dangerText
        case .authorizationUnavailable, .uncertain: return StudioColor.warning
        default: return .secondary
        }
    }
    @ViewBuilder private var technicalDetails: some View {
        LabeledContent("Connection", value: connectionTitle)
        Text(printerStateSource).font(.footnote).foregroundStyle(StudioColor.textSecondary)
            .accessibilityIdentifier("controller.printerStateSource")
        Text("Current printer status describes the printer's reported activity. The outcome of a new Print request is shown beside the actions.")
            .font(.footnote).foregroundStyle(StudioColor.textSecondary)
        if store.printState != nil {
            VStack(alignment: .leading, spacing: 6) {
                Text("Print details").font(.subheadline.weight(.semibold))
                printOperationDetails(reasonID: "controller.printTechnicalReason",
                                      supplementalReasonID: "controller.printTechnicalUnavailableReason")
            }
        }
        if let state = store.printReviewState {
            VStack(alignment: .leading, spacing: 6) {
                Text(state.title).font(.footnote.weight(.semibold))
                Text(state.explanation).font(.footnote).textSelection(.enabled)
                    .accessibilityIdentifier("controller.reviewTechnicalReason")
            }
        }
        if let package {
            LabeledContent("Package", value: package.url.lastPathComponent)
            Text("SHA-256 " + package.archiveSHA256).font(.caption).textSelection(.enabled)
        }
        if let latency = store.latencyMilliseconds { LabeledContent("Last check by your computer", value: "\(latency) ms") }
        if let printer = store.status?.printer {
            LabeledContent("Cloud connection", value: printer.cloud_connected.map { $0 ? "Connected" : "Disconnected" } ?? "Unknown")
        }
        if let job = store.lastJob {
            Text(preparationOutcomeTitle(job)).font(.footnote)
                .accessibilityIdentifier("controller.jobState")
                .accessibilityValue(jobTestMetadata(job))
            Text("Job \(job.id.uuidString)").font(.caption).textSelection(.enabled)
            if let evidence = evidence(job) {
                Text("Evidence: \(evidence)").font(.footnote)
                    .accessibilityIdentifier("controller.jobEvidence")
                    .accessibilityValue(job.evidence ?? "")
            }
        }
        if let review = store.printReview?.review, !review.blockers.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Saved review check codes").font(.subheadline.weight(.semibold))
                ForEach(review.blockers, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
            }
        }
        if preparationCanBeReused {
            Text("Check this plate again").font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("controller.preparationOptions")
            Text("This replaces the existing plate check. Returning to the app does not require it.")
                .font(.footnote).foregroundStyle(StudioColor.textSecondary)
            preparationButton
        }
    }
    private var connectionTitle: String {
        switch store.phase {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting securely…"
        case .connected: return "Print connection active"
        case .unavailable: return store.connectionRecovery == .reconnecting ? "Reconnecting automatically…" : "Connection needs attention"
        }
    }
    @ViewBuilder private var savedReviewContent: some View {
        if let frozenReview {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    if let printer = frozenReview.summary.rows.first(where: { $0.label == "Printer" }) {
                        LabeledContent("Printer", value: printer.value).font(.subheadline)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("controller.confirmation.row.Printer")
                    }
                    savedReviewDetails(frozenReview.saved, frozen: true)
                    Text("These print choices are read-only. Presets and nozzle choices are edited in Prepare.")
                        .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("controller.reviewEditingScope")
                    if canChangeProjectSetup {
                        Button {
                            guard canChangeProjectSetup else { return }
                            changeProjectSetup?()
                        } label: {
                            Label("Change project setup", systemImage: "slider.horizontal.3")
                                .foregroundStyle(StudioColor.textPrimary)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("controller.changeProjectSetup")
                    }
                    DisclosureGroup("File details") {
                        ForEach(frozenReview.summary.rows.filter { $0.label == "Package" }) { row in
                            Text(row.value).font(.footnote).textSelection(.enabled)
                                .accessibilityIdentifier("controller.confirmation.row." + row.id)
                        }
                    }.font(.footnote).frame(minHeight: 44)
                }
            } header: {
                Text("Review print choices")
                    .accessibilityIdentifier("controller.printConfirmationSummary")
                    .accessibilityValue(frozenReviewTestMetadata(frozenReview))
            }
        } else if let saved = store.printReview {
            if hasCurrentReview { savedPrintReview(saved) }
            else if saved.review != nil || store.printReviewState == nil {
                Section {
                    DisclosureGroup {
                        Text("Saved choices from an earlier check. These do not enable printing the current plate.")
                            .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                        savedReviewDetails(saved)
                    } label: {
                        Text("Previous print review").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle()).accessibilityElement(children: .combine)
                            .accessibilityIdentifier("controller.reviewHistory")
                    }
                }
            }
        }
    }
    private var canChangeProjectSetup: Bool {
        guard changeProjectSetup != nil, frozenReview != nil,
              isPanelVisible, scenePhase == .active, !workflowIsBusy,
              store.attempt == nil, store.taskControlAttempt?.isUnresolved != true,
              store.printAcknowledgmentPending == nil, store.printState == nil else { return false }
        // Final Print consumes synchronously, before Store publishes its next
        // state. Never offer this shortcut across that pending-outcome gap.
        switch frozenReviewState {
        case .ready, .retired: return true
        case .absent, .consumed: return false
        }
    }
    private func savedPrintReview(_ saved: StudioControllerSavedPrintReview) -> some View {
        Section { savedReviewDetails(saved) } header: {
            Text("Review print choices").accessibilityIdentifier("controller.savedPrintReview")
        }
    }
    @ViewBuilder private func savedReviewDetails(_ saved: StudioControllerSavedPrintReview, frozen: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let review = saved.review {
                LabeledContent("Printer model", value: reviewValue(review.target["model"]))
                    .font(.subheadline)
                if !frozen && !reviewMatchesSelection(saved) {
                    Text("Saved review for \(reviewTargetName(saved)). Check the current printer before printing.")
                        .font(.footnote).foregroundStyle(StudioColor.warning)
                }
                if review.mapping.isEmpty {
                    LabeledContent("Material and nozzle mapping", value: "Not reported")
                } else {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Filament & nozzle").font(.headline)
                        let model = review.target["model"]
                        let hasDualNozzles = model == .string("H2C") || model == .string("Bambu Lab H2C")
                            || (review.mapping.contains { $0["nozzle_side"] == .string("left") }
                                && review.mapping.contains { $0["nozzle_side"] == .string("right") })
                        let layout = compactPrintLayout ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                            : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                        if hasDualNozzles {
                            layout {
                                nozzleGroup("Left Nozzle", side: "left", mapping: review.mapping, useAMS: review.options["use_ams"])
                                nozzleGroup("Right Nozzle", side: "right", mapping: review.mapping, useAMS: review.options["use_ams"])
                            }
                            let unassigned = review.mapping.filter { $0["nozzle_side"] != .string("left") && $0["nozzle_side"] != .string("right") }
                            if !unassigned.isEmpty { nozzleGroup("Nozzle side not reported", side: nil, mapping: unassigned, useAMS: review.options["use_ams"]) }
                        } else {
                            nozzleGroup("Material and nozzle", side: nil, mapping: review.mapping, useAMS: review.options["use_ams"])
                        }
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Print options").font(.headline)
                    let surfaceLayout = compactPrintLayout ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                        : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 24))
                    surfaceLayout {
                        LabeledContent("Plate surface", value: reviewValue(review.options["plate_surface"]))
                            .frame(maxWidth: .infinity)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("controller.review.plateSurface")
                        LabeledContent("Use AMS", value: reviewValue(review.options["use_ams"]))
                            .frame(maxWidth: .infinity)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("controller.review.useAMS")
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .leading), count: compactPrintLayout ? 1 : 2), spacing: 6) {
                        printOption("Timelapse", key: "timelapse", value: review.options["timelapse"])
                        printOption("Auto Bed Leveling", key: "bed_leveling", value: review.options["bed_leveling"])
                        printOption("Flow Dynamics Calibration", key: "flow_calibration", value: review.options["flow_calibration"])
                        printOption("Nozzle Offset Calibration", key: "nozzle_offset_calibration", value: review.options["nozzle_offset_calibration"])
                    }
                }
                .font(.subheadline)
                if !review.blockers.isEmpty {
                    DisclosureGroup("Printer checks") {
                        ForEach(review.blockers, id: \.self) { blocker in
                            Label {
                                Text(reviewBlocker(blocker))
                            } icon: {
                                Image(systemName: "exclamationmark.circle")
                                    .foregroundStyle(StudioColor.warning)
                            }.font(.footnote).fixedSize(horizontal: false, vertical: true)
                        }
                    }.frame(minHeight: 44)
                }
                if !frozen && store.printReviewState == .receivedNotSaved {
                    Text("Review received but not saved. Printing is blocked until the review can be saved.")
                        .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
            } else if store.printReviewState == nil {
                reviewStateNotice(.historicalIntentWithoutResult, hasSavedReview: false)
            }
        }
    }
    private func nozzleGroup(_ title: String, side: String?, mapping: [[String: StudioControllerValue]], useAMS: StudioControllerValue?) -> some View {
        let entries = mapping.filter { entry in side.map { entry["nozzle_side"] == .string($0) } ?? true }
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            if entries.isEmpty {
                Text("No assignment reported").font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            } else {
                ForEach(Array(entries.enumerated()), id: \.offset) { index, mapping in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: "circle.circle").foregroundStyle(StudioColor.textSecondary)
                            Text(reviewValue(mapping["material_type"])).font(.headline)
                                .accessibilityLabel("Material, " + reviewValue(mapping["material_type"]))
                            Spacer()
                            Text("Filament \(reviewValue(mapping["project_filament_group"]))").font(.caption).foregroundStyle(StudioColor.textSecondary)
                        }
                        if useAMS == .bool(false) {
                            Text("AMS not used").foregroundStyle(StudioColor.textSecondary)
                        } else {
                            LabeledContent("AMS slot", value: reviewValue(mapping["ams_id"]) + " / " + reviewValue(mapping["slot_id"]))
                        }
                        HStack {
                            Image(systemName: "printer")
                            Text(reviewValue(mapping["nozzle_type"]))
                            Spacer()
                            Text(nozzleDiameter(mapping["nozzle_diameter_um"]))
                        }.foregroundStyle(StudioColor.textSecondary)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Nozzle, \(reviewValue(mapping["nozzle_side"])) · \(reviewValue(mapping["nozzle_type"])) · \(nozzleDiameter(mapping["nozzle_diameter_um"]))")
                    }
                    .font(.subheadline)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("controller.review.mapping.\(side ?? "any").\(index)")
                    if entries.count > 1 { Divider() }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
    private func printOption(_ title: String, key: String, value: StudioControllerValue?) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.subheadline)
            Spacer(minLength: 8)
            Text(reviewValue(value)).font(.subheadline.weight(.medium))
                .multilineTextAlignment(.trailing)
        }.frame(minHeight: 26)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(title + ", " + reviewValue(value))
            .accessibilityIdentifier("controller.review.option." + key)
    }
    private var reviewNeedsAttention: Bool {
        switch store.printReviewState {
        case .requestNotSubmitted, .receivedNotSaved, .explicitlyRejected, .responseUnavailable: return true
        default: return false
        }
    }
    private func reviewStateTitle(_ state: StudioControllerStore.PrintReviewState, hasSavedReview: Bool) -> String {
        switch state {
        case .requesting: return hasSavedReview ? "Checking saved print choices…" : "Checking print choices…"
        case .explicitlyRejected: return "Review was not accepted"
        case .responseUnavailable: return "Review unavailable"
        case .requestNotSubmitted: return "Review did not start"
        case .saved, .historicalIntentWithoutResult, .receivedNotSaved: return state.title
        }
    }
    private func reviewStateExplanation(_ state: StudioControllerStore.PrintReviewState, hasSavedReview: Bool) -> String {
        switch state {
        case .requesting: return "Checking filament and print options. This check does not start a print."
        case .saved: return "Check the saved choices. This review does not start a print."
        case .explicitlyRejected:
            return "No new review is available." + (hasSavedReview ? " Your saved choices are unchanged." : "")
        case .responseUnavailable:
            return "No usable review arrived. Nothing will be retried automatically."
                + (hasSavedReview ? " Your saved choices are unchanged." : "")
        case .requestNotSubmitted: return "No new review request was sent."
        case .receivedNotSaved: return "The review arrived but could not be saved. Printing remains blocked."
        case .historicalIntentWithoutResult: return state.explanation
        }
    }
    private func reviewStateColor(_ state: StudioControllerStore.PrintReviewState) -> Color {
        switch state {
        case .requestNotSubmitted, .receivedNotSaved, .explicitlyRejected: return StudioColor.dangerText
        case .responseUnavailable: return StudioColor.warning
        default: return .secondary
        }
    }
    private func reviewStateNotice(_ state: StudioControllerStore.PrintReviewState, hasSavedReview: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if state == .requesting { ProgressView().controlSize(.small) }
                Text(reviewStateTitle(state, hasSavedReview: hasSavedReview))
                    .font(.subheadline.weight(.semibold)).foregroundStyle(reviewStateColor(state))
            }
            Text(reviewStateExplanation(state, hasSavedReview: hasSavedReview)).font(.footnote)
        }
    }
    private func reviewMatchesSelection(_ saved: StudioControllerSavedPrintReview) -> Bool {
        // Current presentation follows the exact retained preparation receipt,
        // not just identical file bytes. The Store remains the sole authority
        // for preparation continuity and every review/Print eligibility gate.
        guard let package,
              store.hasCompletedPreparation(package: package, plateIndex: plateIndex, currentRevision: currentRevision()),
              let completed = store.lastJob, completed.kind == .preparePrint, completed.state == .succeeded,
              let artifactID = completed.artifact_id,
              case .integer(let byteCount)? = completed.parameters?["artifact_byte_count"], byteCount > 0,
              completed.parameters?["artifact_sha256"] == .string(package.archiveSHA256),
              completed.parameters?["plate_index"] == .integer(Int64(plateIndex)),
              package.revision <= UInt64(Int64.max),
              let report = store.status, let review = saved.review, review.matches(saved.intent) else { return false }
        return saved.configuration == store.configuration
            && saved.intent.controller_id == report.controller_id
            && saved.intent.session_id == report.session_id
            && saved.intent.printer_id == completed.printer_id
            && (report.printer == nil || report.printer?.id == completed.printer_id)
            && saved.intent.artifact_id == artifactID
            && saved.intent.parameters["artifact_sha256"] == .string(package.archiveSHA256)
            && saved.intent.parameters["artifact_byte_count"] == .integer(byteCount)
            && saved.intent.parameters["plate_index"] == .integer(Int64(plateIndex))
            && saved.intent.parameters["project_revision"] == .integer(Int64(package.revision))
    }
    private func reviewTargetName(_ saved: StudioControllerSavedPrintReview) -> String {
        guard let printer = store.status?.printer, printer.id == saved.intent.printer_id, !printer.name.isEmpty,
              UUID(uuidString: printer.name) == nil else { return "Prepared printer" }
        return printer.name
    }
    private func reviewValue(_ value: StudioControllerValue?) -> String {
        switch value {
        case .string(let text):
            guard !text.isEmpty, text != "unknown", UUID(uuidString: text) == nil else { return "Not reported" }
            switch text {
            case "on": return "On"
            case "off": return "Off"
            case "auto": return "Automatic"
            case "right": return "Right"
            case "left": return "Left"
            default: return text
            }
        case .integer(let number): return String(number)
        case .bool(let enabled): return enabled ? "On" : "Off"
        default: return "Not reported"
        }
    }
    private func nozzleDiameter(_ value: StudioControllerValue?) -> String {
        guard case .integer(let micrometers) = value else { return "Not reported" }
        return String(format: "%g mm", Double(micrometers) / 1000)
    }
    private func reviewBlocker(_ code: String) -> String {
        switch code {
        case "prepared_artifact_unqualified": return "Prepared package verification is pending."
        case "print_review_context_unavailable": return "Your computer has not confirmed the current plate and printer settings."
        case "component_observations_only": return "Settings were read from Connect; printer readiness is still pending."
        case "material_mapping_unqualified": return "Loaded material and nozzle choices are not yet confirmed."
        case "paired_client_unqualified": return "This iPad is not approved on your computer."
        case "physical_hardware_acceptance_pending": return "A supervised printer check is pending."
        case "review_observation_unqualified": return "A saved review alone does not enable printing."
        default: return "One more check by your computer is pending: " + code + "."
        }
    }
    private func action(_ title: String, intent: StudioControllerIntent) -> some View {
        Button(title) { pendingIntent = intent; confirmsAction = true }
            .disabled(workflowIsBusy || !store.canSend(intent.kind) || (try? intent.parameters()) == nil)
            .accessibilityIdentifier("controller.action." + intent.kind.rawValue)
    }
    private func connect(startedAt: Date = Date()) {
        guard !workflowIsBusy else { configurationError = StudioSetupError.busy.localizedDescription; return }
        do {
            guard let certificate else { throw StudioControllerError.invalidConfiguration }
            let c = try StudioControllerConfiguration(address: address, certificate: certificate, fingerprint: fingerprint)
            configurationError = nil
            let secret = token
            let rememberToken = remember
            let restoring = c == store.configuration && secret.isEmpty && store.savedTokenAvailable
            let pairing = restoring ? nil : StudioPairingUsage(startedAt: startedAt)
            let reconnect = StudioReconnectUsage(printer: false, companion: restoring, startedAt: startedAt)
            Task {
                let connected = await store.connectEditedConfiguration(c, token: secret, remember: rememberToken)
                if !Task.isCancelled {
                    pairing?.finish(connected)
                    reconnect?.finish(.companion, fresh: connected && store.statusIsFresh)
                }
                // Refused or failed attempts retain the staged token, even if
                // an older connection to this same Mac is still healthy.
                if connected, token == secret { token = "" }
                else { configurationError = store.message }
            }
        } catch {
            StudioPairingUsage(startedAt: startedAt).finish(false)
            configurationError = StudioControllerError.invalidConfiguration.localizedDescription
        }
    }
    /// One explicitly claimed Print plate intent may prepare one package and
    /// request one review. Local waiting observes the existing store only;
    /// it cannot reconnect, reconcile, repeat a POST, or submit a print.
    @MainActor private func continueToPrintReview(replacingCompletedPreparation: Bool = false) async {
        guard !Task.isCancelled else { return }
        guard !workflowIsBusy else { return }
        retireFrozenReview("Checking this plate again. Review the updated choices before printing.")
        printFlowStage = .checkingConnection
        packagePreparationError = nil
        defer {
            isPreparingPackage = false
            if Task.isCancelled && printFlowStage.isWorking {
                printFlowStage = .stopped("The plate check was paused. Check its existing status before continuing.")
            }
        }
        guard store.attempt == nil, store.taskControlAttempt?.isUnresolved != true else {
            printFlowStage = .stopped("Check the existing printer request before starting a new plate review.")
            return
        }
        guard store.hasPairedConnection, let configuration = store.configuration else {
            printFlowStage = .stopped("Connect your printer to review this plate.")
            return
        }
        let revision = currentRevision()
        let session = store.status?.session_id
        let printer = store.status?.printer?.id
        // A temporarily absent printer report is unknown. A known different
        // printer/session, changed configuration or project retires the intent.
        let contextStillMatches: @MainActor () -> Bool = {
            currentRevision() == revision && store.configuration == configuration
                && (session == nil || store.status?.session_id == session)
                && (printer == nil || store.status?.printer == nil || store.status?.printer?.id == printer)
        }
        // Give an already-running connection observation a bounded chance to
        // finish. This wait does not start or retry any connection operation.
        for _ in 0..<60 {
            guard !Task.isCancelled, contextStillMatches(), store.attempt == nil,
                  store.taskControlAttempt?.isUnresolved != true else { break }
            if store.phase == .connected && !store.isBusy { break }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        guard !Task.isCancelled else { return }
        guard contextStillMatches(), store.phase == .connected, !store.isBusy,
              store.attempt == nil, store.taskControlAttempt?.isUnresolved != true else {
            printFlowStage = .stopped("The printer connection is not ready. Check its status, then open Print plate again.")
            return
        }
        var exactPackage = package
        if !replacingCompletedPreparation, let exactPackage,
           store.canPrintPreparedPackage(exactPackage, plateIndex: plateIndex, currentRevision: revision) {
            printFlowStage = captureFrozenReview(package: exactPackage) ? .ready
                : .stopped(reviewFailureExplanation(package: exactPackage))
            return
        }
        let preparationID: UUID
        if !replacingCompletedPreparation, let exactPackage,
           store.hasCompletedPreparation(package: exactPackage, plateIndex: plateIndex, currentRevision: revision),
           let completed = store.lastJob, completed.kind == .preparePrint {
            preparationID = completed.id
        } else {
            if !replacingCompletedPreparation, let exactPackage, previousPreparationMatchesPacket(exactPackage) {
                printFlowStage = .stopped(repeatedPreparationExplanation)
                return
            }
            guard store.canBeginPreparation else {
                printFlowStage = .stopped("The printer is not ready for this plate check. Nothing new was sent.")
                return
            }
            if let issue = packageReadinessIssue() {
                printFlowStage = .stopped(issue); return
            }
            printFlowStage = .preparing
            preparationProgress = "refreshing"
            isPreparingPackage = true
            var refusedRepeatedPacket = false
            let outcome = await store.prepareForPrinter(plateIndex: plateIndex, currentRevision: currentRevision) {
                guard !Task.isCancelled, contextStillMatches() else { return nil }
                preparationProgress = "building-package"
                let result = await preparePackage()
                exactPackage = result
                if !replacingCompletedPreparation, let result, previousPreparationMatchesPacket(result) {
                    refusedRepeatedPacket = true
                    preparationProgress = "not-admitted"
                    return nil
                }
                preparationProgress = result == nil ? "package-unavailable" : "submitting"
                return result
            }
            isPreparingPackage = false
            guard !Task.isCancelled else { return }
            switch outcome {
            case .recorded(let id):
                preparationID = id
                preparationProgress = "recorded"
            case .packageUnavailable:
                if refusedRepeatedPacket {
                    printFlowStage = .stopped(repeatedPreparationExplanation)
                    return
                }
                preparationProgress = "package-unavailable"
                reportPackagePreparationFailure()
                printFlowStage = .stopped("This plate could not be checked. Review the message above.")
                return
            case .notRecorded(let detail):
                preparationProgress = "not-recorded"
                packagePreparationError = detail
                printFlowStage = .stopped("The plate check did not finish. Review its status before continuing.")
                return
            }
        }
        guard let exactPackage, exactPackage.revision == revision else {
            printFlowStage = .stopped("The slice changed. Slice the plate again before printing.")
            return
        }
        printFlowStage = .waitingForPreparation(preparationID)
        // The normal job observer owns GET/inspection recovery. Follow only
        // this returned UUID; recorded/accepted is never treated as success.
        for _ in 0..<450 {
            guard !Task.isCancelled, contextStillMatches() else { break }
            if let pending = store.attempt, pending.request.id != preparationID { break }
            if let job = store.lastJob, job.id == preparationID, job.state == .failed { break }
            if store.lastJob?.id == preparationID,
               store.hasCompletedPreparation(package: exactPackage, plateIndex: plateIndex, currentRevision: revision),
               store.canReviewPreparedPrint(package: exactPackage, plateIndex: plateIndex, currentRevision: revision) { break }
            if store.attempt == nil && store.lastJob?.id != preparationID { break }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        guard !Task.isCancelled else { return }
        guard contextStillMatches(), store.lastJob?.id == preparationID,
              store.canReviewPreparedPrint(package: exactPackage, plateIndex: plateIndex, currentRevision: revision) else {
            printFlowStage = .stopped("The plate is not ready to review. Check the existing request; it has not been sent again.")
            return
        }
        // Reopening the same prepared packet must not silently retry a lost
        // review. A different upload receipt remains a new plate check, even
        // when its file bytes happen to be identical to older history.
        if let saved = store.printReview, saved.review == nil,
           saved.configuration == configuration,
           saved.intent.controller_id == store.status?.controller_id,
           saved.intent.session_id == store.status?.session_id,
           saved.intent.printer_id == store.lastJob?.printer_id,
           saved.intent.artifact_id == store.lastJob?.artifact_id,
           saved.intent.parameters["artifact_sha256"] == .string(exactPackage.archiveSHA256),
           saved.intent.parameters["plate_index"] == .integer(Int64(plateIndex)),
           revision <= UInt64(Int64.max), saved.intent.parameters["project_revision"] == .integer(Int64(revision)),
           store.printReviewState == .responseUnavailable || store.printReviewState == .historicalIntentWithoutResult {
            printFlowStage = .stopped("The previous review did not return a result. Choose Review print choices to request a new check.")
            return
        }
        printFlowStage = .reviewing
        // Exactly one metadata request for this intent. A lost or rejected
        // reply ends the flow; it never falls back to another preparation.
        await store.reviewPreparedPrint(package: exactPackage, plateIndex: plateIndex, currentRevision: currentRevision)
        guard !Task.isCancelled else { return }
        if contextStillMatches(), store.lastJob?.id == preparationID,
           store.canPrintPreparedPackage(exactPackage, plateIndex: plateIndex, currentRevision: revision) {
            printFlowStage = captureFrozenReview(package: exactPackage) ? .ready
                : .stopped(reviewFailureExplanation(package: exactPackage))
        } else {
            printFlowStage = .stopped(reviewFailureExplanation(package: exactPackage))
        }
    }
    private func prepareForPrinter() {
        if let issue = packageReadinessIssue() {
            preparationProgress = "not-admitted"; packagePreparationError = issue; return
        }
        guard !workflowIsBusy, store.canBeginPreparation else {
            preparationProgress = "not-admitted"
            packagePreparationError = "The connection is busy or unavailable. No preparation was submitted."
            return
        }
        retireFrozenReview("Checking this plate again. Review the updated choices before printing.")
        replacesCompletedPreparation = replacesPreviousPreparation
        manualReviewIntent = UUID()
    }
    private func reportPackagePreparationFailure() {
        packagePreparationError = packageFailure()
            ?? "A print package could not be prepared. Check the model and slice settings. No package was sent."
    }
    private func preparationOutcomeTitle(_ job: StudioControllerJob) -> String {
        if job.kind == .preparePrint, job.state == .succeeded, job.evidence == "package_opened" {
            return "Package opened for review"
        }
        return job.outcomeTitle
    }
    private var connectionMessage: String? {
        guard store.phase == .unavailable else { return nil }
        if displayedMessage == StudioControllerError.unavailable.localizedDescription {
            return "Can't reach your computer. Check it's awake and Polyform Slicer Companion is running on it, then try again."
        }
        return displayedMessage
    }
    private var displayedMessage: String? {
        guard let message = store.message else { return nil }
        if let job = store.lastJob, message == job.outcomeTitle { return preparationOutcomeTitle(job) }
        return message
    }
    /// Diagnostics exist only for an explicitly provisioned isolated simulator
    /// session. Credentials and configuration never enter these values.
    private var explicitControllerTestSession: UUID? {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        guard environment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] == "1"
            || environment["STUDIO_CONTROLLER_PACKAGE_TEST_METADATA"] == "1" else { return nil }
        return environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:))
        #else
        return nil
        #endif
    }
    private var exposesFrozenReviewTestMetadata: Bool {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil
            && (StudioControllerPresentationFixturePanel.isRequested || StudioSavedConnectionUITestFixture.uses(store) || explicitControllerTestSession != nil)
        #else
        return false
        #endif
    }
    /// Stable evidence for an isolated synthetic session; snapshot state lives
    /// on the footer, so retirement/consumption never changes this value.
    private func frozenReviewTestMetadata(_ frozen: FrozenPrintReview) -> String {
        guard exposesFrozenReviewTestMetadata, frozen.package.revision <= UInt64(Int64.max) else { return "" }
        let rows: [StudioControllerValue] = frozen.summary.rows.map {
            .object(["label": .string($0.label), "value": .string($0.value)])
        }
        guard let summaryData = try? StudioControllerCoding.encoder().encode(rows) else { return "" }
        return encodeTestMetadata([
            "snapshot_id": .string(frozen.id.uuidString.lowercased()),
            "project_title": .string(frozen.title),
            "project_revision": .integer(Int64(frozen.package.revision)),
            "preparation_id": .string(frozen.preparation.id.uuidString.lowercased()),
            "artifact_id": frozen.preparation.artifact_id.map { .string($0.uuidString.lowercased()) } ?? .null,
            "summary_sha256": .string(StudioControllerConfiguration.sha256(summaryData)),
            "summary": .array(rows)])
    }
    private func packageTestMetadata(_ package: StudioPrintPackage) -> String {
        guard let session = explicitControllerTestSession, package.revision == currentRevision(),
              package.revision <= UInt64(Int64.max) else { return "" }
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioUITests", isDirectory: true)
            .appendingPathComponent(session.uuidString, isDirectory: true).appendingPathComponent("Slices", isDirectory: true)
        guard package.url.path.hasPrefix(root.path + "/"),
              let properties = try? package.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              properties.isRegularFile == true, properties.isSymbolicLink != true,
              let bytes = properties.fileSize, (1...1_073_741_824).contains(bytes) else { return "" }
        return encodeTestMetadata(["schema_version": .integer(1), "path": .string(package.url.path),
            "archive_sha256": .string(package.archiveSHA256), "gcode_sha256": .string(package.gcodeSHA256),
            "source_sha": .string(package.sourceCommit), "byte_count": .integer(Int64(bytes)),
            "project_revision": .integer(Int64(package.revision)), "current_project_revision": .integer(Int64(currentRevision())),
            "native_receipt_structurally_verified": .bool(true), "physical_print_qualified": .bool(false)])
    }
    private func jobTestMetadata(_ job: StudioControllerJob) -> String {
        guard explicitControllerTestSession != nil, job.kind == .preparePrint else { return "" }
        var proof: [String: StudioControllerValue] = ["schema_version": .integer(1), "job_id": .string(job.id.uuidString.lowercased()),
            "kind": .string(job.kind.rawValue), "state": .string(job.state.rawValue), "printer_id": .string(job.printer_id),
            "artifact_id": job.artifact_id.map { .string($0.uuidString.lowercased()) } ?? .null,
            "artifact_sha256": job.parameters?["artifact_sha256"] ?? .null,
            "artifact_byte_count": job.parameters?["artifact_byte_count"] ?? .null,
            "plate_index": job.parameters?["plate_index"] ?? .null,
            "evidence": job.evidence.map(StudioControllerValue.string) ?? .null,
            "server_project_revision": .null, "bound_result": .null]
        if case .object(let result)? = job.result, case .object(let details)? = result["details"] {
            let keys = ["artifact_id", "artifact_sha256", "artifact_byte_count", "requested_plate_index", "stage_request_id", "printer_id", "send_performed", "review_presented"]
            proof["bound_result"] = .object(Dictionary(uniqueKeysWithValues: keys.map { ($0, details[$0] ?? .null) }))
        }
        return encodeTestMetadata(proof)
    }
    private func encodeTestMetadata(_ value: [String: StudioControllerValue]) -> String {
        guard let data = try? StudioControllerCoding.encoder().encode(value), data.count <= 8_192 else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
    private func evidence(_ job: StudioControllerJob) -> String? {
        guard case .object(let result)? = job.result, case .string(let evidence)? = result["evidence"] else { return nil }
        switch evidence {
        case "status_observed": return "Status observed"
        case "package_opened": return "Package opened for review — selected plate and mapping not verified"
        case "print_review_observed": return "Print review observed — material mapping and printer acceptance not verified"
        case "ui_action_confirmed": return "Worker UI action confirmed"
        case "printer_acceptance_confirmed": return "Printer acceptance confirmed"
        case "printer_execution_observed": return "Printer execution observed"
        case "server_dispatch_not_started": return "Your computer stopped the queue before sending"
        case "print_dispatch_observed":
            if job.kind == .print, job.state == .failed,
               case .object(let details)? = result["details"], details["send_attempted"] == .bool(false),
               case .object(let outcome)? = details["outcome"], outcome["kind"] == .string("not_sent") {
                return "Reviewed print was not sent"
            }
            return "Send outcome unknown — check printer"
        default: return "Unrecognized evidence"
        }
    }
}

/// The panel's action buttons as the app's capsules: prominent = the primary capsule
/// (dark text on green), else the neutral one. Disabled shows the control fill.
private struct StudioPrintActionStyle: ButtonStyle {
    let prominent: Bool
    func makeBody(configuration: Configuration) -> some View {
        StudioCapsuleButtonStyle(kind: prominent ? .primary : .secondary).makeBody(configuration: configuration)
    }
}
