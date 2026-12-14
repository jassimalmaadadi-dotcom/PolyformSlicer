import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Give landscape settings more working space while retaining a bounded native
/// sheet that adapts to smaller iPad windows and their safe area.
private struct StudioSettingsPresentationSizing: PresentationSizing {
    let availableSize: CGSize

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        ProposedViewSize(width: min(720, max(1, availableSize.width - 48)),
                         height: min(760, max(1, availableSize.height - 48)))
    }
}

/// The Print and Print connection sheets (UX #7): as tall as the window
/// allows (24 pt above and below), so the sheet's top edge clears the canvas
/// toolbar instead of cutting through it, with the system scrim behind.
private struct StudioPrintPresentationSizing: PresentationSizing {
    let availableSize: CGSize
    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        ProposedViewSize(width: min(1000, max(1, availableSize.width - 48)),
                         height: max(1, availableSize.height - 48))
    }
}

private struct StudioTransformPresentationSizing: PresentationSizing {
    let availableSize: CGSize
    let usesLargeText: Bool
    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        ProposedViewSize(width: min(600, max(1, availableSize.width - 48)),
                         height: min(usesLargeText ? 760 : 640, max(1, availableSize.height - 48)))
    }
}

/// Only replacement owners reconstruct the workspace from an observing parent.
/// The mounted StudioView still observes its model and reads its environments;
/// device/controller children retain their own live subscriptions.
struct StudioWorkspaceRoot: View, Equatable {
    let model: StudioModel
    let device: StudioDeviceStore
    let controller: StudioControllerStore
    var alerts: StudioPrintAlerts? = nil

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.device === rhs.device &&
        lhs.controller === rhs.controller && lhs.alerts === rhs.alerts
    }

    var body: some View {
        StudioView(model: model, device: device, controller: controller, alerts: alerts)
            // Failures and notices show in one thin bar over the bottom edge; no panel moves for them.
            .studioNoticeBar()
    }
}

/// Keeps an observable object alive for a view's lifetime (like @StateObject)
/// without observing it: the views that show its state observe it themselves.
@MainActor final class StudioUnobserved<Value: AnyObject>: ObservableObject {
    let value: Value
    init(_ value: Value) { self.value = value }
}

struct StudioView: View {
    @Environment(\.colorScheme) private var rootColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: StudioModel
    // Printer reports belong to the live tab/status and device children. The
    // workspace and viewport do not use those reports as rendering inputs.
    let device: StudioDeviceStore
    let controller: StudioControllerStore
    /// Print alerts (the Device page's ⋯ menu); nil where alerts don't apply.
    var alerts: StudioPrintAlerts? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The spool inventory and its ledger (app-owned). The ledger reads this window's print job record.
    @Environment(\.studioSpools) private var spools
    @Environment(\.studioSpoolLedger) private var spoolLedger
    @ScaledMetric(relativeTo: .body) private var scaledSidebarWidth: CGFloat = 462
    @AppStorage(StudioWorkspaceSidebar.key(.prepare) + ".expanded") private var prepareSidebarExpanded = false

    private func sidebarWidth(for windowWidth: CGFloat) -> CGFloat {
        let expanded = min(max(scaledSidebarWidth, 462), 550)
        guard dynamicTypeSize <= .large else { return expanded }
        if model.workspace != .preview && prepareSidebarExpanded { return expanded }
        return min(400, max(300, windowWidth * 0.28))
    }
    /// The bottom-left camera controls' width, measured: they grow with the
    /// text size, and the object bar keeps clear of them.
    @State private var cameraControlsSize: CGSize = .zero
    @State private var narrowCanvas = false
    /// The bottom-centre stack's height (object or paint bar, Undo banner),
    /// measured: the Cut card ends above it at every text size.
    @State private var selectionStackHeight: CGFloat = 0
    @State private var scaleBounds: CGRect?
    @State private var selectedPrimeTower: Int?
    @State private var importerOpen = false
    @State private var opensPrinterSetupAfterDismissal = false
    @State private var slicedExportAfterDismissal: (plate: Int, project: UUID)?
    /// The Files picker is open for a G-code file (desktop's preview-only G-code).
    @State private var gcodeImport = false
    /// Files dragged over the canvas (desktop's drop on the 3D view).
    @State private var dropTargeted = false
    @State private var appendImport = false
    /// A 3MF with its own settings, added to a project: asks how (desktop ProjectDropDialog).
    @State private var pendingProjectImport: URL?
    @State private var pendingNavigatorImport: StudioNavigatorImportIntent?
    @State private var confirmOpen = false
    // Legacy workspace journeys enter the workspace explicitly; the separate
    // Home journeys exercise the ordinary launch destination in the simulator.
    @State private var showsProjectHome = StudioHomeLaunchPolicy.startsAtHome
    /// Desktop's View › Show Overhang, kept between launches.
    @AppStorage("canvas.showOverhang") private var showOverhang = false
    /// Desktop's View › Show Labels, kept between launches.
    @AppStorage("canvas.showLabels") private var showLabels = false
    /// Export STL with negative parts present: desktop's mesh boolean question (true = one STL per object).
    @State private var stlExportAsk: Bool?
    @State private var pendingOpenSample = false
    /// Desktop's New Project, waiting on the unsaved-changes question.
    @State private var pendingNewProject = false
    @State private var pendingOpenURL: URL?
    @State private var openAfterReplacement: URL?
    /// "Save a copy first" goes on to the chosen open once the copy is in Files.
    @State private var openAfterExport = false
    @State private var sheet: StudioSheet?
    /// The last tapped print alert this view has answered (StudioPrintAlerts.deviceRequests).
    @State private var handledDeviceRequests = 0
    private var deviceRequests: AnyPublisher<Int, Never> {
        guard let alerts else { return Empty<Int, Never>().eraseToAnyPublisher() }
        return alerts.$deviceRequests.eraseToAnyPublisher()
    }
    private func openDeviceForAlert(_ count: Int) {
        guard count != handledDeviceRequests else { return }
        handledDeviceRequests = count
        model.workspace = .device; showsProjectHome = false
    }
    /// One-shot: the next App Settings sheet opens on its backup page.
    @State private var appSettingsOpensBackup = false
    @Environment(\.studioPrinterFleet) private var printerFleet
    @Environment(\.scenePhase) private var scenePhase
    @State private var reviewingPreset = false
    @State private var printPlateIntent: UUID?
    @State private var claimedPrintPlateIntent: UUID?
    /// A slice started only because Preview was opened (spec 2.4). Leaving
    /// Preview cancels it, so a finished slice never pulls you back there.
    @State private var autoSliceActive = false
    /// The last finished operation ("Exported to Files"), shown on the canvas.
    @State private var showsDisplayDetailInfo = false
    @State private var canvasOutcome: StudioCanvasOutcome?
    @State private var transformTool: StudioTransformTool = .move
    /// "Deleted … · Undo" after a delete that Undo can restore (redesign spec §5.1).
    @State private var undoNotice: StudioUndoNotice?
    /// Measures the part and runs the Move / Rotate / Scale / Lay on face tools (canvas batch).
    @StateObject private var modeController = StudioCanvasModeController()
    @StateObject private var measureSession = StudioMeasureSession()
    /// Not observed here: the card, the capsule and the viewport watch it, so
    /// painting doesn't redraw the whole window.
    @State private var layerHeightSession = StudioLayerHeightSession()
    /// The Cut tool's plane and choices; watched by its card, capsule and the viewport.
    @State private var cutSession = StudioCutSession()
    @State private var brimEarsSession = StudioBrimEarsSession()
    /// Paint mode's session; its bar and the canvas watch it.
    @State private var paintSession = StudioPaintSession()
    @State private var profileSection: StudioProfileSection = .printer
    @State private var profileMaterialIndex = 0
    @State private var profileAddsFilament = false
    @State private var profileStartingPrinter: String?
    @State private var wideLayout = true
    @State private var previewScheme: StudioPreviewScheme = .lineType
    @State private var previewSchemeChoice = StudioPreviewSchemeChoice()
    @State private var plateRailWidth: CGFloat = 66
    /// The Cut / Layer height card on the right edge while it shows (0 otherwise).
    @State private var sideCardWidth: CGFloat = 0
    private var prepareChromeInsets: UIEdgeInsets {
        var insets = StudioViewport.defaultChromeInsets
        let rightChrome = model.canvasMode == .cut || model.canvasMode == .layerHeight ? sideCardWidth : plateRailWidth
        insets.right = max(insets.right, rightChrome + StudioCanvasInsets.edge + StudioSpace.x12)
        return insets
    }
    private struct PreviewSelectionIdentity: Equatable {
        let source: StudioPreviewSchemeChoice.Source
        let previewID: UUID?
    }
    private var previewSelectionIdentity: PreviewSelectionIdentity {
        let source: StudioPreviewSchemeChoice.Source
        if model.gcodeViewer != nil, let id = model.preview?.id { source = .gcode(id) }
        else { source = .project(model.historyProjectID) }
        return PreviewSelectionIdentity(source: source, previewID: model.preview?.id)
    }
    @AppStorage(StudioWorkspaceSidebar.key(.prepare)) private var prepareSidebarVisible = true
    @AppStorage(StudioWorkspaceSidebar.key(.preview) + ".results-panel.v2") private var previewSidebarVisible = false
    @State private var previewOcclusion: UIEdgeInsets = .zero
    @State private var previewBottomSafeArea: CGFloat = 0
    @State private var previewBannerHeight: CGFloat = 0
    private var effectivePreviewOcclusion: UIEdgeInsets {
        var insets = previewOcclusion
        insets.bottom += previewBottomSafeArea
        if model.gcodeViewer != nil { insets.top += previewBannerHeight }
        return insets
    }
    // Owned here, observed only by the views that show them: each change
    // (a page switch, a search letter, an upload tick) redrew the whole window.
    @StateObject private var sidebarPresentationOwner = StudioUnobserved(StudioSettingsPresentation())
    private var sidebarPresentation: StudioSettingsPresentation { sidebarPresentationOwner.value }
    @ObservedObject private var escapeRoute = StudioEscapeRoute.shared
    @StateObject private var lanPrinterOwner = StudioUnobserved(StudioLANPrinter.application())
    private var lanPrinter: StudioLANPrinter { lanPrinterOwner.value }
    @State private var settingsOpen = false
    @State private var settingsSheetMovingInline = false
    // Not observed here: each keystroke redrew the window and the 3D view.
    // The panels and the sidebar's fix bar observe the draft themselves.
    @StateObject private var settingsDraftOwner = StudioUnobserved(StudioSettingsDraft())
    private var settingsDraft: StudioSettingsDraft { settingsDraftOwner.value }
    /// What this window reads from the draft (needs saving; Slice, Print and
    /// export blocked), stored only when it changes. See `syncSettingsDraftState`.
    @State private var settingsDraftState = SettingsDraftState()
    private struct SettingsDraftState: Equatable {
        var hasChanges = false
        var sliceBlockMessage: String?
    }
    @StateObject private var settingsPresentationOwner = StudioUnobserved(StudioSettingsPresentation())
    private var settingsPresentation: StudioSettingsPresentation { settingsPresentationOwner.value }
    @State private var cameraCommand: StudioCameraCommand?
    @State private var navigationMode: StudioNavigationMode = .orbit
    @State private var previewColorMode: StudioPreviewColorMode = .feature
    @State private var showTravel = false
    /// Preview's hidden line types and filaments, one-layer mode and move slider (batch D).
    @StateObject private var previewStateOwner = StudioUnobserved(StudioPreviewStateStore())
    private var previewStateStore: StudioPreviewStateStore { previewStateOwner.value }
    /// Read and written here, observed only by the overlay and the viewport
    /// (see StudioPreviewStateStore).
    private var previewState: StudioPreviewViewState {
        get { previewStateStore.state }
        nonmutating set { previewStateStore.state = newValue }
    }
    @State private var previewMoveCommand: StudioPreviewMoveCommand?
    @State private var warningSelection: StudioPreviewWarningSelection?
    @State private var framedWarning: UUID?
    @StateObject private var previewDetail = StudioPreviewDetail()
    @State private var previousOneLayer = false
    @State private var previewTools: [Int] = []
    @State private var previewRoles: [Int] = []
    /// The plate the Plate Settings sheet edits (0-based).
    @State private var plateSettingsIndex = 0

    private func workspaceScreen(wide: Bool, windowWidth: CGFloat) -> some View {
        // One continuous ground (calm spec, fix 2): the top capsules, the
        // floating sidebar panel and the canvas chrome sit on #141518; no
        // full-width band and no hairlines between them.
        VStack(spacing: 0) {
            if !showsProjectHome {
                topBar(wide: wide)
                    .disabled(settingsOpen || model.isPresentingPackageExport)
            }
            if showsProjectHome {
                StudioHomeView(model: model, library: model.library, device: device, controller: controller, resume: { showsProjectHome = false }, create: createFromHome,
                    openFiles: openFilesFromHome, openProject: openFromHome,
                    openRecent: openRecent, printer: { model.workspace = .device; showsProjectHome = false },
                    settings: { sheet = .appSettings },
                    backUp: { appSettingsOpensBackup = true; sheet = .appSettings })
                    .disabled(!model.initialized)
            } else { workspaceContent(wide: wide, windowWidth: windowWidth) }
        }
        .background(StudioColor.window)
        .onReceive(device.$showsConnection.removeDuplicates().filter { $0 }) { _ in
            // The store also receives setup requests from the printer picker and sidebar.
            Task { @MainActor in
                device.showsConnection = false
                if sheet != .printers { openPrinters() }
            }
        }
    }

    /// Every iPad shortcut enters the same destination. Finish dismissing a
    /// nested inspector or Settings first.
    private func openPrinters() {
        if sheet != nil { opensPrinterSetupAfterDismissal = true; sheet = nil }
        else { sheet = .printers }
    }

    private func appSettings(size: CGSize) -> some View {
        StudioAppSettings(model: model, device: device, controller: controller, parentColorScheme: rootColorScheme, close: { sheet = nil }, startOnBackup: $appSettingsOpensBackup, openPrinters: { openPrinters() })
        .presentationSizing(StudioSettingsPresentationSizing(availableSize: size))
        .presentationBackground(StudioColor.window)
        // Links, switches and row icons in the app's accent, as in the other sheets.
        .tint(StudioPalette.accentForeground)
    }

    /// Keep project-changing work out of other editing sessions and Print
    /// review. Printers is a live view of the project, never an approval gate.
    private var automaticSyncBlocked: Bool {
        scenePhase != .active || showsProjectHome || (sheet != nil && sheet != .printers && sheet != .inspector)
            || settingsOpen || settingsDraftState.hasChanges || settingsDraftState.sliceBlockMessage != nil
            || reviewingPreset || model.canvasMode != .select || model.showExporter || model.isPresentingPackageExport
            || importerOpen || confirmOpen || model.importQuestion != nil || pendingProjectImport != nil
            || model.svgRequest != nil || model.textRequest != nil || model.svgEditRequest != nil
    }

    private func bindPrinter() {
        model.printerSync.setReviewBlocked(automaticSyncBlocked)
        model.bindGroupingDevice(device)
        model.printerSync.bind(model: model, device: device, fleet: printerFleet)
    }

    private var invitationReady: Bool {
        let idlePrepare = model.workspace == .prepare && !automaticSyncBlocked && !dropTargeted &&
            model.simplifyRequest == nil && !pendingNewProject && !pendingOpenSample
        return (showsProjectHome || model.workspace == .device || idlePrepare) && model.initialized && !model.busy &&
            model.error == nil && canPresentProjectChange && pendingOpenURL == nil &&
            pendingProjectImport == nil && pendingNavigatorImport == nil && !model.replacingProject &&
            !opensPrinterSetupAfterDismissal && openAfterReplacement == nil && slicedExportAfterDismissal == nil
    }

    var body: some View {
        let _ = StudioSettingsScrollDiagnostics.recordWorkspaceBody(owner: model)
        // Redraw when the draft's saving or blocking state changes (read here
        // unconditionally: the readers below read the draft itself, live).
        let _ = settingsDraftState
        GeometryReader { geometry in
            let wide = geometry.size.width >= 1000 && !dynamicTypeSize.isAccessibilitySize
            let settingsInSheet = settingsOpen
            workspaceScreen(wide: wide, windowWidth: geometry.size.width)
                .modifier(StudioUsageInvitation(ready: invitationReady, allowsSharing: showsProjectHome,
                    reminderOnly: !showsProjectHome && model.workspace == .prepare, workingState: model.workingState))
            // A project error shows in the thin bar over the bottom edge and stays until it is
            // closed. Nothing on the screen moves for it.
            .studioNotice(projectError?.text, tone: .failure, identifier: "studio.error", dismissIdentifier: "studio.error.dismiss",
                          action: projectError?.action, detail: projectError?.detail, dismiss: { model.error = nil })
            // What a just-imported model needs (a repair, or simplifying), in the same bar with its one button.
            .studioNotice(modelAdvice?.text, tone: .info, identifier: "model.advice", dismissIdentifier: "model.advice.dismiss",
                          action: modelAdvice.map { advice in
                              .init(title: advice.actionTitle, identifier: "model.advice.action") { runAdvice(advice) }
                          }, dismiss: { if let advice = modelAdvice { model.modelAdvice.removeAll { $0.id == advice.id } } })
            #if targetEnvironment(simulator)
            .overlay(alignment: .bottomLeading) {
                StudioSavedConnectionUITestFixture.phase3Diagnostics.allowsHitTesting(false)
            }
            #endif
            // Values and menus read as plain text, as in Apple's own iPad apps;
            // the accent marks selection, primary actions and section symbols.
            .tint(Color.primary)
            .onAppear { wideLayout = wide; bindPrinter(); spoolLedger?.follow(lanPrinter) }
            .onChange(of: ObjectIdentifier(device)) { _, _ in bindPrinter() }
            .onChange(of: automaticSyncBlocked) { _, blocked in model.printerSync.setReviewBlocked(blocked) }
            .onChange(of: geometry.safeAreaInsets.bottom, initial: true) { _, value in previewBottomSafeArea = value }
            .onChange(of: wide) { _, value in wideLayout = value }
            .onChange(of: previewScheme) { _, scheme in previewColorMode = scheme.colorMode }
            // Will-change fires before the edit is stored: read it a turn later.
            .onReceive(settingsDraft.objectWillChange) { _ in Task { @MainActor in syncSettingsDraftState() } }
            .onChange(of: model.workspace) { old, new in workspaceChanged(from: old, to: new) }
            .onChange(of: model.previewWarningOwner) { _, owner in
                if warningSelection?.previewID != owner { warningSelection = nil; framedWarning = nil }
            }
            // A tapped print alert opens Device even from Projects Home or a cold launch.
            .onReceive(deviceRequests) { openDeviceForAlert($0) }
            // VoiceOver hears an error wherever the focus is.
            .onChange(of: model.error) { _, _ in announceProjectError() }
            .onChange(of: model.status) { _, _ in recordCanvasOutcome() }
            .onChange(of: model.activityVisible) { _, _ in recordCanvasOutcome() }
            .onChange(of: settingsInSheet) { _, presented in
                if presented {
                    if !settingsSheetMovingInline { sheet = .settings }
                } else if sheet == .settings {
                    settingsSheetMovingInline = true
                    sheet = nil
                }
            }
            // A hidden Print sheet's upload stays visible; tapping reopens the sheet.
            .overlay(alignment: .topTrailing) {
                StudioPrintSendingChip(lan: lanPrinter) { sheet = .bridgePrint }
                    .padding(.top, Self.topBarHeight + StudioSpace.x8).padding(.trailing, StudioCanvasInsets.edge)
            }
            .sheet(item: $sheet, onDismiss: {
                // Moving back to the left inspector preserves the same draft.
                // Finish that dismissal before honoring another popup request.
                if settingsSheetMovingInline {
                    settingsSheetMovingInline = false
                    if settingsOpen && (!wide || settingsPresentation.scope.prefersPopup) { sheet = .settings }
                } else if sheet == nil && settingsOpen {
                    settingsOpen = false
                }
                finishNavigatorImportAfterDismissal()
                if opensPrinterSetupAfterDismissal {
                    opensPrinterSetupAfterDismissal = false
                    sheet = .printers
                }
                if let export = slicedExportAfterDismissal {
                    slicedExportAfterDismissal = nil
                    Task {
                        guard model.historyProjectID == export.project else { return }
                        await model.prepareSlicedPackageExport(plate: export.plate)
                    }
                }
            }) { item in
                switch item {
                case .navigator:
                    NavigationStack {
                        navigator.navigationTitle("Project")
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sheet = nil }.keyboardShortcut(.cancelAction) } }
                    }
                    .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
                    .tint(StudioColor.textPrimary)
                case .inspector:
                    NavigationStack {
                        sidebar
                            .navigationTitle("Print setup")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sheet = nil }.keyboardShortcut(.cancelAction) } }
                    }
                    .presentationDetents([.large])
                    .presentationBackground(StudioColor.window)
                    .tint(StudioPalette.accentForeground)
                case .profiles:
                    StudioProfileSheet(model: model, startingSection: profileSection, startingMaterialIndex: profileMaterialIndex,
                                       addingFilament: profileAddsFilament, startingPrinter: profileStartingPrinter)
                case .printers:
                    StudioPrintersDestination(model: model, device: device, controller: controller)
                        .onDisappear { printerFleet?.settle() }
                        .presentationSizing(StudioSettingsPresentationSizing(availableSize: geometry.size))
                        .presentationBackground(StudioColor.window)
                case .transform:
                    if let object = model.selectedObject {
                        StudioTransformSheet(model: model, object: object, startingTool: transformTool)
                            .tint(StudioColor.textPrimary)
                            .presentationSizing(StudioTransformPresentationSizing(availableSize: geometry.size,
                                                                                  usesLargeText: dynamicTypeSize.isAccessibilitySize))
                    }
                case .settings:
                    settingsPanel
                        .presentationSizing(StudioSettingsPresentationSizing(availableSize: geometry.size))
                        .presentationBackground(StudioColor.window)
                        .presentationCornerRadius(StudioTheme.surfaceRadius)
                case .history:
                    StudioProjectHistorySheet(model: model, close: { sheet = nil })
                        .presentationSizing(StudioSettingsPresentationSizing(availableSize: geometry.size))
                #if targetEnvironment(simulator)
                case .awayAudit:
                    let surface = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_AWAY_SURFACE"] ?? ""
                    let audit = StudioAwayAuditSurface(name: surface, model: model, device: device, close: { sheet = nil })
                    if ["drying", "drying-blocked"].contains(surface) {
                        // Match Device's fitted presentation when inspecting drying.
                        audit
                    } else {
                        audit.presentationDetents([.large])
                    }
                #endif
                case .appSettings:
                    appSettings(size: geometry.size)
                case .controller:
                    NavigationStack {
                        controllerPanelContent
                            .navigationTitle(printPlateIntent == nil ? "Manual computer pairing" : "Print plate")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done", role: .cancel) { sheet = nil }.keyboardShortcut(.cancelAction) } }
                    }
                    .presentationSizing(StudioPrintPresentationSizing(availableSize: geometry.size))
                    .tint(StudioPalette.accentForeground)
                    .presentationBackground(StudioColor.window)
                case .bridgePrint:
                    StudioPrintSheet(model: model, device: device, lan: lanPrinter, controller: controller,
                                     close: { sheet = nil }, showPrinter: { model.workspace = .device },
                                     openSetup: { opensPrinterSetupAfterDismissal = true },
                                     saveSlicedFile: { index in
                                         slicedExportAfterDismissal = (index, model.historyProjectID)
                                         sheet = nil
                                     })
                        .presentationSizing(StudioPrintPresentationSizing(availableSize: geometry.size))
                        .tint(StudioPalette.accentForeground)
                case .plateSettings:
                    StudioPlateSettingsSheet(model: model, plateIndex: plateSettingsIndex, close: { sheet = nil })
                        .presentationDetents([.large])
                case .calibration:
                    // Desktop's Calibration menu: a test as a new project.
                    StudioCalibrationTestsSheet(model: model)
                        .presentationDetents([.large])
                        .tint(StudioPalette.accentForeground)
                }
            }
            // Import STEP and Colours: asked before an import changes anything, on
            // every page (Open in Studio can arrive while Device shows).
            .sheet(item: Binding(get: { model.importQuestion }, set: { _ in })) { question in
                StudioImportQuestionSheet(model: model, question: question)
            }
            .fileImporter(isPresented: $importerOpen,
                          // Open G-code… also shows a sliced project's print (.gcode.3mf).
                          allowedContentTypes: gcodeImport ? StudioImportFile.slicedProjectTypes
                              : model.volumeFileRequest?.svg == true ? [.svg]
                              : model.volumeFileRequest?.replaceVolumeID != nil ? StudioImportFile.replaceTypes
                              : model.volumeFileRequest != nil ? StudioImportFile.partTypes : StudioImportFile.importTypes,
                          // Several files at once, so an OBJ comes with its MTL (a glTF with its
                          // .bin); opening opens the first model and adds the rest. A part takes one.
                          allowsMultipleSelection: model.volumeFileRequest == nil && !gcodeImport) { result in
                // Open G-code… shows the file in Preview; the project stays.
                if gcodeImport {
                    gcodeImport = false
                    if case .success(let urls) = result, let url = urls.first {
                        if StudioImportFile.kind(of: url) == .gcode || url.pathExtension.lowercased() == "3mf" {
                            Task { await model.openGcode(url) }
                        } else { model.error = "Choose a G-code file or a sliced 3MF." }
                    }
                    else if case .failure(let error) = result { model.reportFileFailure(error, operation: .read) }
                    return
                }
                // Add to object › From File… opened the picker for a part.
                if let request = model.volumeFileRequest {
                    model.volumeFileRequest = nil
                    if case .success(let urls) = result, let url = urls.first, request.svg {
                        model.prepareSVG(url, objectID: request.objectID)
                    } else if case .success(let urls) = result, let url = urls.first, let volumeID = request.replaceVolumeID {
                        Task { await model.replaceVolume(volumeID, of: request.objectID, fromFile: url) }
                    } else if case .success(let urls) = result, let url = urls.first {
                        Task { await model.addVolume(request.kind, fromFile: url, objectID: request.objectID) }
                    } else if case .failure(let error) = result { model.reportFileFailure(error, operation: .read) }
                    return
                }
                switch result {
                case .success(let urls): importChosen(urls, append: appendImport)
                case .failure(let error): model.reportFileFailure(error, operation: .read)
                }
            } onCancellation: {
                gcodeImport = false
                model.volumeFileRequest = nil
                appendImport = false
            }
            .confirmationDialog("\u{201C}\(pendingProjectImport?.lastPathComponent ?? "This file")\u{201D} has its own print settings",
                                isPresented: Binding(get: { pendingProjectImport != nil }, set: { if !$0 { pendingProjectImport = nil } }),
                                titleVisibility: .visible) {
                // Desktop ProjectDropDialog: import geometry, or open it as the project.
                Button("Add its models") {
                    if let url = pendingProjectImport { Task { await model.addModels([url]) } }
                    pendingProjectImport = nil
                }
                Button("Open as project with its settings") {
                    guard let url = pendingProjectImport else { return }
                    pendingProjectImport = nil
                    pendingOpenSample = false; pendingOpenURL = url; appendImport = false
                    if documentNeedsSaving { confirmOpen = true } else { performPendingOpen() }
                }
                Button("Cancel", role: .cancel) { pendingProjectImport = nil }
            } message: {
                Text("Add its models to this project and keep your settings, or open it as the project with its own settings.")
            }
            .sheet(isPresented: $model.showExporter, onDismiss: finishOpenAfterExport) {
                StudioFileCopyExportSheet(item: model.exportItem) { result in
                    model.showExporter = false
                    model.exportCompleted(result)
                }
                .interactiveDismissDisabled()
            }
            .sheet(item: Binding(get: { model.packageExportRequest }, set: { _ in })) { request in
                StudioPackageExportDestination(request: request) { destination in
                    model.packageExportCompleted(requestID: request.id, destination: destination)
                }
                .id(request.id)
                .interactiveDismissDisabled()
                .onAppear { model.packagePickerPresented(requestID: request.id) }
                .onDisappear { model.packagePickerDismissed(requestID: request.id) }
            }
            .alert("Review printer compatibility", isPresented: Binding(
                get: { model.offlineExportReview != nil && !model.busy },
                set: { if !$0 { model.finishOfflineExportReview(export: false) } })) {
                Button("Export file") { model.finishOfflineExportReview(export: true) }
                Button("Cancel", role: .cancel) { model.finishOfflineExportReview(export: false) }
            } message: { Text(StudioModel.offlineToolWarning) }
            .alert("Toolpaths collide", isPresented: Binding(
                get: { (model.packageConflict?.purpose == .export || model.packageConflict?.purpose == .exportAll) && !model.busy },
                set: { if !$0 && (model.packageConflict?.purpose == .export || model.packageConflict?.purpose == .exportAll) { model.packageConflict = nil } })) {
                Button("Export anyway", role: .destructive) {
                    guard let conflict = model.packageConflict else { return }
                    model.packageConflict = nil
                    Task {
                        if conflict.purpose == .exportAll {
                            await model.prepareAllPlatesSlicedPackageExport(confirmedConflict: conflict)
                        } else { await model.prepareSlicedPackageExport(plate: conflict.plate, confirmedConflict: conflict) }
                    }
                }
                Button("Cancel", role: .cancel) { model.packageConflict = nil }
            } message: {
                Text((model.packageConflict?.message ?? "") + "\n\nObjects whose paths cross can collide with the nozzle.")
            }
            // Desktop: "Negative parts detected. Would you like to perform mesh boolean before exporting?"
            .confirmationDialog("Take the negative parts out first?",
                                isPresented: Binding(get: { stlExportAsk != nil }, set: { if !$0 { stlExportAsk = nil } }),
                                titleVisibility: .visible) {
                Button("Take them out") {
                    let separate = stlExportAsk ?? false
                    Task { await model.prepareAllSTLExport(separate: separate, boolean: true) }
                }
                Button("Export as they are") {
                    let separate = stlExportAsk ?? false
                    Task { await model.prepareAllSTLExport(separate: separate, boolean: false) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Some objects have negative parts. Taking them out cuts their shapes into the exported model.")
            }
            .confirmationDialog(pendingNewProject ? "Start a new project?" : "Open another project?", isPresented: $confirmOpen, titleVisibility: .visible) {
                Button("Save a copy first") {
                    openAfterExport = true
                    Task {
                        await model.prepareProjectExport()
                        // The copy couldn't be prepared (the error shows): open nothing.
                        if !model.showExporter { openAfterExport = false; pendingOpenURL = nil; pendingOpenSample = false; pendingNewProject = false }
                    }
                }
                Button(pendingNewProject ? "Discard changes" : "Discard changes and open", role: .destructive) {
                    // Discarding never applies pending edits, so an invalid one can't block it.
                    settingsDraft.discardChanges()
                    model.discardOwnSettingsEdits()
                    performPendingOpen()
                }
                Button("Cancel", role: .cancel) { pendingOpenURL = nil; pendingOpenSample = false; pendingNewProject = false }
            } message: {
                Text("Unsaved changes will be lost.")
            }
            .task(id: [ObjectIdentifier(device), ObjectIdentifier(controller)]) {
                printerFleet?.recoveryPrinter = lanPrinter
                if let testSession = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] {
                    guard UUID(uuidString: testSession) != nil else { return }
                    StudioAutomaticConnectionRouting.installWorkspacePredicates(device: device, controller: controller, fleet: printerFleet, lanPrinter: lanPrinter)
                    return // Fixtures get the strict authority proof, never NWPath monitoring.
                }
                await StudioAutomaticConnectionRouting.monitor(device: device, controller: controller, fleet: printerFleet, lanPrinter: lanPrinter)
            }
            .task {
                model.settingsDraft = settingsDraft
                #if targetEnvironment(simulator)
                let env = ProcessInfo.processInfo.environment
                if env["STUDIO_UI_TEST_USAGE_PROTECTED"] == "1",
                   case .fixture = StudioUISessionAdmission.decide(environment: env) {
                    importerOpen = true
                }
                #endif
                await model.start()
                if model.initialized, let url = pendingOpenURL { receiveOpenURL(url) }
                await model.openPackageUITestFixtureIfRequested()
                #if targetEnvironment(simulator)
                await model.openAwaySurfaceFixtureIfRequested()
                presentShellUITestFixture()
                #endif
            }
            .onOpenURL { receiveOpenURL($0) }
            .onChange(of: model.replacingProject) { _, replacing in
                guard !replacing, let next = openAfterReplacement else { return }
                openAfterReplacement = nil
                receiveOpenURL(next)
            }
            .background {
                // Layer-driven detail loading follows the preview layer without
                // redrawing the workspace (see StudioModel.layerIndex).
                StudioPreviewLayerReader(selection: model.previewLayer) {
                    AnyView(Color.clear
                        // Off, a layer step changes nothing to load: no task restart per step.
                        .task(id: "\(previewDetail.enabled)-\(model.preview?.id.uuidString ?? "none")-\(previewDetail.enabled ? model.layerIndex : -1)-\(previewDetail.part)") {
                            await previewDetail.load(overview: model.preview, layer: model.layerIndex)
                        }
                        .onChange(of: model.layerIndex) { _, _ in if previewDetail.part != 0 { previewDetail.part = 0 } })
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            .onChange(of: previewDetail.enabled) { _, enabled in
                if enabled { previousOneLayer = previewState.oneLayer; previewState.oneLayer = true; if previewDetail.part != 0 { previewDetail.part = 0 } }
                else { previewState.oneLayer = previousOneLayer }
                if previewState.moveFraction != nil { previewState.moveFraction = nil }
            }
            .onChange(of: previewSelectionIdentity, initial: true) { _, identity in
                // Unchanged writes still redraw every observer (the whole window).
                if previewDetail.enabled { previewDetail.enabled = false }; if previewDetail.part != 0 { previewDetail.part = 0 }
                previewTools = model.preview?.extrusionTools ?? []
                previewRoles = model.preview?.extrusionRoles ?? []
                previewScheme = previewSchemeChoice.selection(source: identity.source,
                    usedTools: model.preview?.extrusionTools, current: previewScheme,
                    available: StudioPreviewScheme.available(in: model.preview, printerModel: model.effectiveSettings["printer_model"]))
                previewColorMode = previewScheme.colorMode
            }
        }
        .focusedSceneValue(\.studioDocumentActions, documentKeyboardActions)
        .onReceive(NotificationCenter.default.publisher(for: .studioEscapePressed)) { _ in handleEscape() }
        // Esc from wherever keyboard focus sits (a tab, a button) bubbles up
        // to here and cancels the topmost inline confirmation; the scene
        // command in StudioDocumentCommands covers the no-focus case.
        .onKeyPress(.escape) {
            guard escapeRoute.isActive else { return .ignored }
            escapeRoute.dismissTopmost()
            return .handled
        }
        // Every canvas (and the print sheets' plate pictures) shows the printer's own bed.
        .environment(\.studioBedLook, bedLook)
    }

    /// Desktop's bed for the printer: its bed model, logo and exclude area.
    private var bedLook: StudioBedLook {
        StudioBedLook.forPrinter(model.effectiveSettings["printer_model"], excludeArea: model.effectiveSettings["bed_exclude_area"])
    }

    // Scene commands register before the lazy document menu is first opened.
    // Presenters own keyboard input while open; no first responder is changed.
    private var currentPackageReadinessIssue: String? {
        guard model.hasObjects else { return "Open a model in Prepare before reviewing a plate." }
        guard !model.busy else { return "Busy. Try again in a moment." }
        guard model.canExportSlicedPackage else { return "Check the project settings in Prepare before reviewing this plate." }
        return nil
    }
    /// The plate the Mac controller review prepares and prints: the plate
    /// shown in Preview (the sliced one), else the active plate (0-based).
    private var controllerPlate: Int { model.slicedPlate ?? model.plateLayout.active }
    /// Only a package sliced from that plate (Metadata/plate_<N>.gcode).
    private var controllerPackage: StudioPrintPackage? {
        model.printPackagePlateNumber == controllerPlate + 1 ? model.printPackage : nil
    }
    /// The presentation fixture panel still reviews plate 1 only.
    private var fixturePackage: StudioPrintPackage? { model.printPackagePlateNumber == 1 ? model.printPackage : nil }
    /// The review thumbnail shows that plate's objects on that plate's bed.
    private var controllerMeshes: [SceneMesh] {
        guard model.plateLayout.count > 1, let plate = model.plateLayout.plate(controllerPlate) else { return model.meshes }
        return model.meshes.filter { mesh in plate.members.contains { $0.objectID == mesh.objectID && $0.instanceID == mesh.instanceID } }
    }
    /// That plate's own estimate (never another plate's).
    private var controllerSummary: SliceSummary? {
        model.slicedPlate == controllerPlate ? model.summary : model.plateSummaries[controllerPlate]
    }
    private var controllerPlates: [StudioViewportPlate] {
        guard let plate = model.plateLayout.plate(controllerPlate) else { return [] }
        return [StudioViewportPlate(index: plate.index, origin: SIMD2(Float(plate.origin.x), Float(plate.origin.y)),
                                    size: SIMD2(Float(plate.size.x), Float(plate.size.y)), active: true, locked: plate.locked)]
    }
    private var controllerPanelContent: some View {
        StudioWorkspaceDeviceRegion(device: device) { localStatus in
            observedControllerPanelContent(localPrinterStatus: localStatus)
        }
    }

    @ViewBuilder private func observedControllerPanelContent(localPrinterStatus: StudioDevicePresentation.LocalPrinterStatus?) -> some View {
        #if targetEnvironment(simulator)
        if StudioControllerPresentationFixturePanel.isRequested {
            StudioControllerPresentationFixturePanel(package: fixturePackage,
                currentRevision: { model.profileRevision },
                preparePackage: { await model.prepareControllerPackage(plate: 0) }, packageReadinessIssue: { currentPackageReadinessIssue },
                changeProjectSetup: showProjectSetupFromPrintReview,
                printPlateIntent: printPlateIntent, claimPrintPlateIntent: claimPrintPlateIntent)
        } else {
            VStack(spacing: 0) {
                StudioSavedConnectionUITestFixture.diagnostics
                StudioControllerPanel(store: controller, package: controllerPackage,
                    currentRevision: { model.profileRevision },
                    preparePackage: { [controllerPlate] in await model.prepareControllerPackage(plate: controllerPlate) }, packageReadinessIssue: { currentPackageReadinessIssue }, packageFailure: { [controllerPlate] in model.packagePreparationFailure(for: controllerPlate) }, projectTitle: model.title,
                    meshes: controllerMeshes, sliceSummary: controllerSummary, bedSize: model.plateBedSize, materialColors: projectMaterialColors,
                    localPrinterStatusForDisplay: localPrinterStatus,
                    localPrinterStatus: { device.localPrinterStatusForDisplay },
                    changeProjectSetup: showProjectSetupFromPrintReview,
                    printPlateIntent: printPlateIntent, claimPrintPlateIntent: claimPrintPlateIntent,
                    plateIndex: controllerPlate + 1, plates: controllerPlates)
            }
        }
        #else
        StudioControllerPanel(store: controller, package: controllerPackage,
            currentRevision: { model.profileRevision },
            preparePackage: { [controllerPlate] in await model.prepareControllerPackage(plate: controllerPlate) }, packageReadinessIssue: { currentPackageReadinessIssue }, packageFailure: { [controllerPlate] in model.packagePreparationFailure(for: controllerPlate) }, projectTitle: model.title,
            meshes: controllerMeshes, sliceSummary: controllerSummary, bedSize: model.plateBedSize, materialColors: projectMaterialColors,
            localPrinterStatusForDisplay: localPrinterStatus,
            localPrinterStatus: { device.localPrinterStatusForDisplay },
            changeProjectSetup: showProjectSetupFromPrintReview,
            printPlateIntent: printPlateIntent, claimPrintPlateIntent: claimPrintPlateIntent,
            plateIndex: controllerPlate + 1, plates: controllerPlates)
        #endif
    }
    private func showProjectSetupFromPrintReview() {
        // The panel's existing onDisappear retires the visible confirmation.
        // Preserve claimed intent and Store state; returning to Print plate
        // requires a separate explicit user action.
        sheet = nil
        model.workspace = .prepare
    }
    /// Bambu Studio's "Send print job", sent straight to the printer over the
    /// home network. The sheet explains what's missing when it can't print yet.
    private func openPrintPlate() {
        guard !model.waitingForCurrentPreview else { return }
        // Pending Process edits count before printing (desktop applies them at once).
        guard model.settingsDraft?.hasChanges == true || !model.ownSettingsEdits.isEmpty else { sheet = .bridgePrint; return }
        Task { if await model.applyPendingSettings() { sheet = .bridgePrint } }
    }
    /// Desktop "Customize current plate" (plate icon 5).
    private func openPlateSettings(_ index: Int) {
        guard sheet == nil, !model.busy else { return }
        plateSettingsIndex = index
        sheet = .plateSettings
    }

    /// Consume only an explicit user entry, before the panel does async work.
    /// Retained at the workspace level so sheet reconstruction cannot replay it.
    @MainActor private func claimPrintPlateIntent(_ intent: UUID) -> Bool {
        guard intent == printPlateIntent, claimedPrintPlateIntent != intent else { return false }
        claimedPrintPlateIntent = intent
        return true
    }

    /// Esc from a hardware keyboard (StudioAppDelegate, the canvas): the
    /// topmost confirmation first, then Edit's Esc item (step back, leave the
    /// tool, deselect). Never while a field is being typed in.
    private func handleEscape() {
        let actions = documentKeyboardActions
        if let dismiss = actions.dismissConfirmation { dismiss(); return }
        guard !StudioTextEditingMonitor.shared.isEditing else { return }
        actions.deselect?()
    }

    private var documentKeyboardActions: StudioDocumentActions {
        // Esc dismisses the topmost inline confirmation, even while the rest
        // of the commands are paused.
        let dismiss: (() -> Void)? = escapeRoute.isActive ? { escapeRoute.dismissTopmost() } : nil
        guard sheet == nil && !importerOpen && !model.showExporter && !model.isPresentingPackageExport &&
                !confirmOpen && !settingsOpen && model.importQuestion == nil else {
            return StudioDocumentActions(dismissConfirmation: dismiss)
        }
        // Open works from launch on: the chosen file's open action queues
        // behind start-up or another opening project (StudioActionLane).
        let open: (() -> Void)? = { requestOpen(append: false) }
        guard model.initialized else { return StudioDocumentActions(open: open, dismissConfirmation: dismiss) }
        var actions = StudioDocumentActions(
            open: open,
            save: !model.busy && model.hasObjects ? { openAfterExport = false; Task { await model.prepareProjectExport() } } : nil,
            prepare: { model.workspace = .prepare },
            preview: { model.workspace = .preview },
            device: { model.workspace = .device },
            appSettings: { sheet = .appSettings },
            dismissConfirmation: dismiss)
        addCanvasCommands(to: &actions)
        return actions
    }

    /// Menu-bar commands for the canvas (backlog §11): File, Edit, View and
    /// Object items. Never on Device; Undo/Redo only in Prepare.
    private func addCanvasCommands(to actions: inout StudioDocumentActions) {
        guard model.workspace != .device else { return }
        let idle = !model.busy
        actions.importModel = idle ? { requestOpen(append: model.hasObjects) } : nil
        actions.exportSliced = model.canExportSlicedPackage ? { Task { await model.prepareSlicedPackageExport() } } : nil
        actions.slice = model.canSlice && !model.slicing && !model.waitingForCurrentPreview ? { Task { await model.slice() } } : nil
        actions.sliceAll = model.canSliceAllPlates && !model.slicing && !model.waitingForCurrentPreview ? { Task { await model.sliceAllPlates() } } : nil
        actions.printPlate = model.canExportSlicedPackage && !model.slicing ? { openPrintPlate() } : nil
        actions.camera = model.hasObjects ? { cameraCommand = .init(action: $0) } : nil
        actions.fitTitle = model.workspace == .prepare && model.selectedObject != nil ? "Fit selection" : "Fit all"
        if model.gcodeViewer == nil {
            actions.undo = idle && model.canUndo ? { Task { await model.undo() } } : nil
            actions.redo = idle && model.canRedo ? { Task { await model.redo() } } : nil
            actions.undoTitle = model.undoHistory.undoTitle
            actions.redoTitle = model.undoHistory.redoTitle
        }
        guard model.workspace == .prepare else { return }
        actions.arrange = idle && model.hasObjects ? { Task { await model.arrangeAll(spacing: StudioArrangeOptions.spacing) } } : nil
        actions.orient = idle && model.hasObjects ? { Task { if let selected = model.selectedObject { await model.orient(selected) } else { await model.orientAll() } } } : nil
        actions.orientTitle = model.selectedObject == nil ? "Auto orient all" : "Auto orient"
        actions.activeMode = model.canvasMode
        actions.selectAll = model.hasObjects ? { model.selectAllObjects() } : nil
        // Object › Paint starts a paint session as the toolbar's Paint does.
        actions.toggleMode = idle && !settingsOpen ? { mode in
            if mode == .paint && model.canvasMode != .paint { startPainting(.supports) } else { model.toggleCanvasMode(mode) }
        } : nil
        // Measure works without a selection. Esc removes the second pick, then
        // the first, then leaves the tool (desktop GLGizmoMeasure).
        if model.canvasMode == .measure {
            actions.escapeTitle = measureSession.first == nil ? "Leave Measure" : "Remove Last Pick"
            actions.deselect = { if !measureSession.stepBack() { model.exitCanvasMode() } }
        }
        guard model.selectedObject != nil, idle else { return }
        // Esc leaves the tool first; with none on it deselects.
        if model.canvasMode == .measure {
            // Set above.
        } else if model.canvasMode != .select {
            actions.escapeTitle = "Leave " + model.canvasMode.title
            actions.deselect = { model.exitCanvasMode() }
        } else if model.multiSelectMode {
            actions.escapeTitle = "Leave Select Multiple"
            actions.deselect = { model.multiSelectMode = false }
        } else {
            actions.escapeTitle = model.isMultiSelection ? "Deselect All" : "Deselect"
            actions.deselect = model.slicing ? nil : { model.deselectAll() }
        }
        actions.clone = { duplicateSelectedObject() }
        actions.paint = model.isMultiSelection ? nil : { startPainting($0) }
        actions.deleteObject = { deleteSelectedObject() }
        actions.filamentCount = model.selection.filaments.count
        actions.filament = { slot in
            guard slot <= model.selection.filaments.count else { return }
            // Read the selection when pressed: menu actions compare equal across
            // selections, so a captured object could be a previous one.
            if model.isMultiSelection { Task { await model.setFilamentForSelection(slot) } }
            else if let current = model.selectedObject { Task { await model.setFilament(slot, for: current) } }
        }
    }

    // MARK: - Top bar (spec 2.1)

    /// The top row's height: an 8 pt margin and the 44 pt capsules. The canvas
    /// and the sidebar panel start under it; their own 16 pt inset puts the
    /// toolbar and the panel 16 pt below the capsules (Main.dc.html: y 16 / 76).
    static let topBarHeight: CGFloat = StudioSpace.x8 + StudioCanvasInsets.topCapsuleHeight

    /// Bambu Studio's tab bar as floating capsules on the ground (Main.dc.html):
    /// the project capsule on the left, the Prepare / Preview / Device switcher
    /// centred, then Undo and Redo (Prepare only) and the Slice and Print split
    /// buttons on the right. At large text sizes the actions wrap to a second row.
    private func topBar(wide: Bool) -> some View {
        // Both layouts carry the tabs: the Device dot is worked out once, above them.
        StudioWorkspaceDeviceStatusRegion(device: device, controller: controller) { deviceStatus in
            ViewThatFits(in: .horizontal) {
                StudioTopBarLayout(spacing: StudioSpace.x12, centered: true) {
                    projectNavigation
                    workspaceTabs(deviceStatus)
                    topBarTrailing(wide: wide)
                }
                // Keep the compact switcher close to the window centre on
                // iPad mini without reducing any control’s touch target.
                StudioTopBarLayout(spacing: StudioSpace.x8) {
                    projectNavigation
                    workspaceTabs(deviceStatus)
                    topBarTrailing(wide: wide, compactActions: true)
                }
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    HStack(spacing: StudioSpace.x12) {
                        projectNavigation
                        workspaceTabs(deviceStatus)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        topBarTrailing(wide: wide)
                    }
                }
            }
        }
        .frame(minHeight: StudioCanvasInsets.topCapsuleHeight)
        .padding(.top, StudioSpace.x8)
        .padding(.horizontal, StudioCanvasInsets.edge)
        .background {
            // Esc stops a running slice, as the old Cancel button did.
            if model.slicing {
                Button(model.preparingPackage ? "Cancel export" : "Cancel slicing") { model.cancel() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }

    private var projectNavigation: some View {
        HStack(spacing: StudioSpace.x8) {
            StudioIconButton("Projects", symbol: "square.grid.2x2",
                             reason: settingsOpen ? "Close print settings first."
                                 : (model.isPresentingPackageExport ? "Wait for the export to finish." : nil),
                             identifier: "home.show") {
                if model.busy { model.workspaceWillShowHome(); showsProjectHome = true; return }
                Task {
                    guard await settleSettingsDraft(), await model.saveBeforeLeavingWorkspace() else { return }
                    model.workspaceWillShowHome()
                    showsProjectHome = true
                }
            }
            documentTitleMenu
        }
    }

    private func openFilesFromHome() {
        Task {
            guard await settleSettingsDraft(), await model.saveBeforeLeavingWorkspace() else { return }
            requestOpen(append: false)
        }
    }

    private func createFromHome() {
        Task {
            guard await settleSettingsDraft(), await model.saveBeforeLeavingWorkspace() else { return }
            await model.newProject()
            if model.error == nil { showsProjectHome = false }
        }
    }

    private func openFromHome(_ project: StudioLibraryProject) {
        if project.id == model.historyProjectID { showsProjectHome = false; return }
        Task {
            guard await settleSettingsDraft(), await model.openLibraryProject(project) else { return }
            showsProjectHome = false
        }
    }

    private func topBarTrailing(wide: Bool, compactActions: Bool = false) -> some View {
        HStack(spacing: compactActions ? StudioSpace.x4 : StudioSpace.x8) {
            HStack(spacing: 0) {
                if model.workspace != .device && model.gcodeViewer == nil { undoControls }
                if model.workspace != .device {
                    let visible = wide ? sidebarIsVisible : sheet == .inspector
                    StudioIconButton(visible ? "Hide project panel" : "Show project panel",
                                     symbol: visible ? "sidebar.left" : "sidebar.left.trailinghalf", identifier: "sidebar.toggle") {
                        toggleSidebar(wide: wide)
                    }
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .keyboardShortcut(.tab, modifiers: .shift)
                    .accessibilityValue(visible ? "Shown" : "Hidden")
                }
                StudioIconButton("App Settings", symbol: "gearshape", shortcut: "⌘,",
                                 reason: settingsOpen ? "Close print settings first." : nil, identifier: "app.settings.open") {
                    sheet = .appSettings
                }
                .accessibilityHint(settingsOpen ? "Close print settings first." : "Appearance and printer connections.")
            }
            .padding(.horizontal, StudioSpace.x4)
            .background {
                // This shared capsule is decoration, not one large target.
                // A parent contentShape can expand Settings' AX activation
                // frame across Undo/Redo and route its tap to their overlays.
                Color.clear.studioChrome()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("toolbar.utilities")
            // Stop for a long import stays reachable on the Device page too.
            if model.workspace != .device || model.importStopLabel != nil {
                workspaceActions(compactActions: compactActions)
            }
        }
        .fixedSize()
    }

    /// Like Pages or Keynote, the project's file actions live in one menu; its
    /// first section names the project and says whether it is saved.
    /// The menu is its own equatable view: it updates only when what it shows
    /// changes, never on unrelated progress, printer or settings updates. A
    /// menu button rebuilt mid-tap drops the tap, so the first tap was lost.
    private var documentTitleMenu: some View {
        StudioDocumentTitleMenu(
            state: .init(title: model.title, stateText: documentStateText, needsSaving: documentNeedsSaving, busy: model.busy,
                         hasObjects: model.hasObjects, canExportSliced: model.canExportSlicedPackage,
                         canExportGcode: model.canExportGcode, canExportToolpaths: model.canExportToolpaths,
                         recent: model.recent.items.map { .init(id: $0.id, name: $0.name) },
                         canSaveInPlace: model.canSaveInPlace, hasImportNotes: !model.importNotes.isEmpty),
            actions: .init(open: { requestOpen(append: false) },
                           newProject: {
                               pendingOpenURL = nil; pendingOpenSample = false; pendingNewProject = true
                               if documentNeedsSaving { confirmOpen = true } else { performPendingOpen() }
                           },
                           openRecent: { id in if let item = model.recent.items.first(where: { $0.id == id }) { openRecent(item) } },
                           clearRecent: { model.recent.clear() },
                           importModel: { requestOpen(append: model.hasObjects) },
                           openSample: {
                               pendingOpenURL = nil; pendingOpenSample = true
                               appendImport = false
                               if documentNeedsSaving { confirmOpen = true } else { performPendingOpen() }
                           },
                           saveCopy: { openAfterExport = false; Task { await model.prepareProjectExport() } },
                           // Plain Save: back to the 3MF the project was opened from in Files.
                           save: { Task { _ = await model.saveProject() } },
                           exportSliced: { Task { await model.prepareSlicedPackageExport() } },
                           exportGcode: { Task { await model.prepareGcodeExport() } },
                           exportToolpaths: exportToolpaths,
                           exportSTL: { separate in
                               if model.hasNegativeParts { stlExportAsk = separate } else { Task { await model.prepareAllSTLExport(separate: separate, boolean: false) } }
                           },
                           printPlate: { openPrintPlate() },
                           calibration: { sheet = .calibration },
                           history: { sheet = .history },
                           openGcode: {
                               guard !importerOpen, sheet == nil, !settingsOpen else { return }
                               model.volumeFileRequest = nil
                               appendImport = false
                               gcodeImport = true
                               importerOpen = true
                           },
                           importNotes: {
                               // The notes live on Prepare's canvas.
                               model.showImportNotes()
                               if model.workspace != .prepare { model.workspace = .prepare }
                           }))
            .equatable()
    }

    /// The recovery copy on this iPad protects against a crash; only a copy in
    /// Files keeps the work when another project is opened.
    private var documentNeedsSaving: Bool { model.hasObjects && (model.dirty || model.changedSinceExport || settingsDraft.hasChanges || !model.ownSettingsEdits.isEmpty) }
    /// Stores the draft state this window reads (documentNeedsSaving and the
    /// model's canExportGcode, sliceBlockedByDraft, canSlice) only when it
    /// changes, so a keystroke redraws the window only when one of them flips.
    private func syncSettingsDraftState() {
        let state = SettingsDraftState(hasChanges: settingsDraft.hasChanges, sliceBlockMessage: settingsDraft.sliceBlockMessage)
        if state != settingsDraftState { settingsDraftState = state }
    }
    private var documentStateText: String {
        guard model.hasObjects else { return "Local workspace" }
        if model.dirty { return "Unsaved changes" }
        return model.changedSinceExport ? "Not saved to Files" : "Saved on this iPad"
    }

    /// The centred switcher: the light pill in one floating capsule.
    private func workspaceTabs(_ deviceStatus: StudioStatusDot.State?) -> some View {
        StudioWorkspaceLiveTabs(selection: model.workspace, deviceStatus: deviceStatus, device: device,
                                select: { model.workspace = $0 },
                                reason: settingsOpen ? "Close the settings first" : nil)
    }

    private var undoControls: some View {
        HStack(spacing: StudioSpace.x4) {
            // Named after the step; ⌘Z / ⇧⌘Z are the Edit menu's (StudioApp.swift).
            StudioIconButton(model.undoHistory.undoTitle, symbol: "arrow.uturn.backward", shortcut: "⌘Z",
                             reason: model.busy ? busyReason : (model.canUndo ? nil : "Nothing to undo"),
                             identifier: "document.undo") { Task { await model.undo() } }
            StudioIconButton(model.undoHistory.redoTitle, symbol: "arrow.uturn.forward", shortcut: "⇧⌘Z",
                             reason: model.busy ? busyReason : (model.canRedo ? nil : "Nothing to redo"),
                             identifier: "document.redo") { Task { await model.redo() } }
        }
    }

    // MARK: Slice and Print

    /// The slice of the active plate is current: Print is the next step.
    private var sliceIsCurrent: Bool { model.canExportGcode && model.slicedPlate == model.plateLayout.active }
    /// Only while a project opens (`model.busy`); other work never disables.
    private var busyReason: String { "Wait for the project to finish opening" }

    /// Why Slice plate can't run now, in plain words (nil when it can).
    private var sliceBlockedReason: String? {
        guard !model.canSlice else { return nil }
        if !model.initialized { return "Loading print profiles" }
        if model.busy { return busyReason }
        if !model.hasObjects { return "Add an object first" }
        if let draft = model.sliceBlockedByDraft { return draft }
        if model.plateLayout.count > 1 && model.plateLayout.activePlate.isEmpty { return "This plate is empty" }
        return "Check the project setup first"
    }

    /// Exactly one primary action: Slice until the slice is current, then Print.
    /// When current, "Sliced" opens Preview; when stale it reads "Slice plate".
    private func workspaceActions(compactActions: Bool) -> some View {
        let current = sliceIsCurrent
        let sliceState: (Double) -> StudioSplitButton<AnyView>.State
        if model.slicing {
            let label = model.preparingPackage ? "Exporting" : "Slicing"
            sliceState = { fraction in .progress(fraction: fraction > 0 ? fraction : nil, label: label, cancel: { model.cancel() }) }
        } else if let importing = model.importStopLabel {
            // A long open or import (a fine STEP, a painted model) stops the same way.
            sliceState = { _ in .progress(fraction: nil, label: importing, cancel: { model.cancel() }) }
        } else if !current, let reason = sliceBlockedReason {
            sliceState = { _ in .disabled(reason: reason) }
        } else {
            sliceState = { _ in .ready }
        }
        let printState: StudioSplitButton<AnyView>.State
        if model.waitingForCurrentPreview {
            printState = .disabled(reason: "Wait for the updated preview")
        } else if model.slicing {
            printState = .disabled(reason: "Wait for slicing to finish")
        } else if !model.canExportSlicedPackage {
            printState = .disabled(reason: sliceBlockedReason ?? "Finish saving the file first")
        } else {
            printState = .ready
        }
        let showSlice = !model.waitingForCurrentPreview && (model.workspace != .preview || model.slicing || model.importStopLabel != nil)
        let showExport = current || model.waitingForCurrentPreview || model.gcodeViewer != nil || (model.workspace == .preview && model.canExportAllPlatesSlicedPackage)
        let grouped = showSlice && showExport && current && !model.slicing && model.importStopLabel == nil
        // Prepare after slicing shows Sliced, Export and Print plate together: the first two as their
        // icons, so the cluster is no wider than on Preview and the centred switcher never slides.
        let compact = grouped && model.workspace == .prepare
        // On narrow iPads keep the next step legible. The secondary action
        // retains its full accessible name and 44 pt touch target.
        let compactPrint = compactActions && showSlice && !current
        return HStack(spacing: StudioSpace.x8) {
            HStack(spacing: grouped ? 0 : StudioSpace.x8) {
            // Preview retains progress/cancel while working, then just Export and Print.
            if showSlice {
                let identifier = model.slicing ? "slice" : model.importStopLabel != nil ? "import" : "slice.plate"
                let showsOptions = model.plateLayout.count > 1
                StudioActivityProgressReader(progress: model.activityProgress) { fraction, _ in
                    StudioSplitButton(current ? "Sliced" : (showsOptions ? "Slice plate \(model.activePlate.number)" : "Slice plate"), symbol: current ? "checkmark" : nil,
                                      prominence: current ? .neutral : .primary, state: sliceState(fraction),
                                      identifier: identifier,
                                      drawsBackground: !grouped, showsOptions: showsOptions,
                                      iconOnly: current && (compactActions || compact),
                                      action: sliceOrShowPreview) { AnyView(sliceMenu) }
                }
            }
            if showExport {
                if grouped { StudioBarDivider().accessibilityHidden(true) }
                Menu { previewExportMenu } label: {
                    if compact {
                        Label("Export", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
                    } else {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(StudioCapsuleButtonStyle(kind: grouped ? .quiet : .secondary, height: StudioSize.splitButton))
                .accessibilityIdentifier("export.menu")
                .accessibilityHint("Choose a format for the current slice.")
                .studioDisabledReason(model.waitingForCurrentPreview ? "Wait for the updated preview." : model.slicing ? "Wait for slicing to finish."
                    : (model.showExporter || model.isPresentingPackageExport ? "Finish the current export first." : nil))
            }
            }
            .background {
                if grouped { Capsule(style: .continuous).fill(StudioButtonFill.neutral.normal).frame(height: StudioSize.splitButton) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("toolbar.sliceExport")
            StudioSplitButton("Print plate", symbol: compactPrint ? "printer" : nil,
                              prominence: current ? .primary : .neutral, state: printState,
                              identifier: "print.plate", showsOptions: false, iconOnly: compactPrint, action: openPrintPlate) { AnyView(printMenu) }
        }
    }

    @ViewBuilder private var previewExportMenu: some View {
        Button("Sliced plate (.3mf)", systemImage: "shippingbox") {
            Task { await model.prepareSlicedPackageExport() }
        }.disabled(!model.canExportSlicedPackage).accessibilityIdentifier("export.plate")
        if model.plateLayout.count > 1 {
            Button("All sliced plates (.3mf)", systemImage: "square.stack.3d.up") {
                Task { await model.prepareAllPlatesSlicedPackageExport() }
            }.disabled(!model.canExportAllPlatesSlicedPackage).accessibilityIdentifier("export.allPlatesSliced")
        }
        Button("G-code (.gcode)", systemImage: "doc.plaintext") {
            Task { await model.prepareGcodeExport() }
        }.disabled(!model.canExportGcode).accessibilityIdentifier("export.gcode")
        Button("Toolpaths (.obj)", systemImage: "point.3.connected.trianglepath.dotted", action: exportToolpaths)
            .disabled(!model.canExportToolpaths).accessibilityIdentifier("export.toolpaths")
    }

    private func sliceOrShowPreview() {
        if sliceIsCurrent { model.workspace = .preview } else { slicePlate() }
    }

    private func slicePlate() {
        Task {
            await model.slice()
            notePlateSpoolReview()
        }
    }

    /// After a slice, flag the loaded colors and nozzle assignments to review
    /// for the materials on the current plate.
    private func notePlateSpoolReview() {
        guard model.notice == nil, model.error == nil, !model.slicing, let routing = model.completedRouting,
              let inventory = try? device.printerSyncInventory(.filaments, catalog: model.catalog),
              let colours = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode),
              let found = StudioProjectPrinterPresence.states(selection: model.selection, colours: colours, catalog: model.catalog,
                  inventory: inventory, routing: routing, syncedSlots: model.currentSyncedFilamentSlots(in: inventory, device: device)),
              let states = Optional(StudioProjectPrinterPresence.ignoringMixes(found, mixed: Set(model.mixedFilaments.keys))),
              let notice = StudioProjectPrinterPresence.sliceNotice(states, used: Set(routing.materials.map(\.id)),
                  followable: StudioPrinterSyncAction.followedRoutes(selection: model.selection, colours: colours, catalog: model.catalog,
                                                                     inventory: inventory) != nil) else { return }
        model.notice = notice
        model.noticeStays = true
    }

    @ViewBuilder private var sliceMenu: some View {
        Button(model.plateLayout.count > 1 ? "Slice plate \(model.plateLayout.active + 1)" : "Slice plate", systemImage: "play.fill") {
            slicePlate()
        }
        .disabled(!model.canSlice)
        .accessibilityIdentifier("slice.active")
        if model.plateLayout.count > 1 {
            Button("Slice all plates", systemImage: "square.stack.3d.up.fill") { Task { await model.sliceAllPlates() } }
                .disabled(!model.canSliceAllPlates)
                .accessibilityIdentifier("slice.all")
        }
    }

    @ViewBuilder private var printMenu: some View {
        Button("Print plate…", systemImage: "printer", action: openPrintPlate)
            .disabled(!model.canExportSlicedPackage)
    }

    /// Export toolpaths as OBJ with what Preview shows now.
    private func exportToolpaths() {
        guard let preview = previewDetail.display(overview: model.preview, layer: model.layerIndex), let owner = model.preview?.id else { return }
        let mode = previewColorMode, palette = previewMaterialColors.renderPalette, layer = model.layerIndex
        let lowest = previewState.lowestLayer(at: layer), roles = previewState.hiddenRoles
        let tools = previewState.drawnHiddenTools(previewScheme), fraction = previewState.moveFraction
        Task {
            do {
                let request = try await StudioToolpathExportRequest.resolve(colorMode: mode, materialPalette: palette, preview: preview,
                    layer: layer, lowestLayer: lowest, hiddenRoles: roles, hiddenTools: tools, moveFraction: fraction)
                guard model.preview?.id == owner else { return }
                await model.prepareToolpathExport(request, previewID: owner)
            } catch is CancellationError {} catch {
                if model.preview?.id == owner { model.error = error.localizedDescription }
            }
        }
    }

    // MARK: Workspace changes

    private func workspaceChanged(from old: StudioWorkspace, to new: StudioWorkspace) {
        // The sidebar stays built behind Device: end a field edit there, as
        // removing the field used to.
        if new == .device { Self.dismissSidebarEditorIfNeeded() }
        // Text or an SVG waiting for a tap only goes on in Prepare.
        if new != .prepare { model.cancelPendingPlacement() }
        if new != .preview, previewDetail.enabled { previewDetail.enabled = false }
        // Leaving Preview ends a G-code view; the project's slice comes back.
        if old == .preview && new != .preview { model.closeGcode() }
        if new == .preview && model.gcodeViewer != nil {
            // A G-code file is showing; nothing to slice.
        } else if new == .preview {
            autoSliceIfNeeded()
        } else if old == .preview && autoSliceActive && model.slicing && !model.preparingPackage {
            // An automatic slice runs only while Preview is shown.
            model.cancel()
        }
    }

    /// Opening Preview slices the active plate when it has no current slice
    /// (backlog §3 "Preview is a dead end"). Pending Process edits are applied
    /// first by `slice()`; a draft with errors keeps Slice disabled instead.
    private func autoSliceIfNeeded() {
        guard model.hasObjects, model.canSlice, !model.slicing, !sliceIsCurrent, model.activeSliceProblem == nil else { return }
        autoSliceActive = true
        Task {
            await model.slice()
            autoSliceActive = false
        }
    }

    /// The first piece of advice for a model that is still in the project, on Prepare only.
    private var modelAdvice: StudioModelAdvice? {
        guard model.workspace == .prepare, model.simplifyRequest == nil else { return nil }
        return model.modelAdvice.first { advice in model.objects.contains { $0.id == advice.objectID } }
    }

    private func runAdvice(_ advice: StudioModelAdvice) {
        guard let object = model.objects.first(where: { $0.id == advice.objectID }) else { model.modelAdvice.removeAll { $0.id == advice.id }; return }
        model.modelAdvice.removeAll { $0.id == advice.id }
        switch advice.kind {
        case .repair: Task { await model.repair(object) }
        case .simplify: model.openSimplify(object)
        }
    }

    // MARK: Canvas status lines (replace the old bottom status bar)

    /// Remembers a finished operation's result ("Exported to Files") so the
    /// canvas can show it once; routine idle states show nothing.
    private func recordCanvasOutcome() {
        // A failure already has the error card; never pair it with a result line.
        guard !model.hasStaleLivePreview, !model.activityVisible, model.error == nil else { canvasOutcome = nil; return }
        canvasOutcome = StudioCanvasOutcome(status: model.status)
        // Results land under the toolbar, away from the focus ("Exported to Files").
        if let canvasOutcome { StudioAnnouncer.shared.announce(canvasOutcome.text) }
    }

    /// Under the canvas toolbar: what is running now, then the last result
    /// and the plate notice. Slicing progress itself is on the Slice button.
    @ViewBuilder private var canvasStatusLines: some View {
        VStack(spacing: StudioSpace.x8) {
            // Only work longer than the progress delay shows here (no flicker).
            // Preview's slice card already shows the stage, so it isn't repeated.
            if model.hasStaleLivePreview {
                liveSliceBadge
            } else if model.activityVisible, !(model.workspace == .preview && model.preview == nil && model.slicing) {
                let status = model.status
                StudioActivityProgressReader(progress: model.activityProgress) { _, line in
                    StudioInlineStatus(line ?? status, tone: .working, identifier: "canvas.status", dismiss: nil)
                }
            } else if let pending = model.pendingPlacementName {
                // Add text or SVG › Where I tap: the next tap places it; Cancel drops it.
                HStack(spacing: StudioSpace.x8) {
                    StudioSymbol("hand.tap", size: 16, relativeTo: .subheadline, color: StudioColor.textPrimary)
                    Text("Tap the object where \u{201C}\(pending)\u{201D} goes")
                        .studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("text.pending")
                    Button("Cancel") { model.cancelPendingPlacement() }
                        .studioFont(.rowLabel, weight: .semibold)
                        .foregroundStyle(StudioColor.textPrimary)
                        .frame(minHeight: StudioSize.minimumTarget)
                        .accessibilityIdentifier("text.pending.cancel")
                }
                .padding(.horizontal, StudioSpace.x16)
                .studioChrome()
            } else if let notice = model.notice {
                // Why a queued tap didn't run ("Nothing more to undo") clears
                // itself; an import's note (`noticeStays`) stays until dismissed,
                // with its one button ("Restore to inches") when it has one.
                let stays = model.noticeStays
                let dismiss = { if model.notice == notice { model.notice = nil } }
                StudioCanvasNotice(notice, identifier: "canvas.notice", action: model.noticeAction, dismiss: dismiss)
                    // A tap on a plain note puts it away; one with a button waits for the button or ✕.
                    .onTapGesture { if model.noticeAction == nil { dismiss() } }
                    .task(id: notice) {
                        guard !stays, !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else { return }
                        try? await Task.sleep(for: .seconds(5))
                        if !Task.isCancelled, model.notice == notice, !model.noticeStays { model.notice = nil }
                    }
            } else if let outcome = canvasOutcome {
                StudioInlineStatus(outcome.text, tone: outcome.tone, identifier: "canvas.status",
                                   dismiss: { if canvasOutcome == outcome { canvasOutcome = nil } })
                    .task(id: outcome) {
                        // The component clears success itself; clear notes the same way.
                        guard outcome.tone == .info, !UIAccessibility.isVoiceOverRunning,
                              !UIAccessibility.isSwitchControlRunning else { return }
                        try? await Task.sleep(for: .seconds(4))
                        if !Task.isCancelled, canvasOutcome == outcome { canvasOutcome = nil }
                    }
            }
            if let notice = model.plateNotice {
                plateNotice(notice)
            }
            // What opening the project changed: a calm note on Prepare until
            // put away (Project menu › Project notes brings it back), never a slice warning.
            if model.workspace == .prepare, !model.pendingImportNotes.isEmpty {
                StudioImportNotesCard(notes: model.pendingImportNotes, startsOpen: model.importNotesRequested,
                                      title: { model.settingTitle($0) }, dismiss: { model.dismissImportNotes() })
                    .id(model.historyProjectID)
            }
        }
        .frame(maxWidth: 520)
    }

    @ViewBuilder private var liveSliceBadge: some View {
        if model.activeSliceProblem != nil {
            Button { model.retryLiveSlice() } label: {
                Label("Retry preview", systemImage: "arrow.clockwise")
            }
            .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, height: StudioSize.minimumTarget))
            .disabled(!model.canSlice)
            .accessibilityIdentifier("preview.live.retry")
        } else if model.liveSliceRequest != nil || model.slicing {
            StudioInlineStatus("Updating preview", tone: .working, identifier: "preview.live.updating", dismiss: nil)
                .allowsHitTesting(false)
        } else {
            StudioInlineStatus("Preview out of date", tone: .info, identifier: "preview.live.outdated", dismiss: nil)
                .allowsHitTesting(false)
        }
    }

    private func plateNotice(_ notice: String) -> some View {
        HStack(spacing: StudioSpace.x8) {
            StudioSymbol("info.circle", size: 16, relativeTo: .subheadline, color: StudioColor.textPrimary)
            Text(notice)
                .studioFont(.footnote)
                .foregroundStyle(StudioColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("plate.notice")
            StudioIconButton("Dismiss", symbol: "xmark", identifier: "plate.notice.dismiss") { model.plateNotice = nil }
        }
        .padding(.leading, StudioSpace.x16).padding(.trailing, StudioSpace.x4)
        .studioChrome(radius: StudioRadius.panel)
        .accessibilityElement(children: .contain)
        .task(id: notice) { try? await Task.sleep(for: .seconds(8)); if model.plateNotice == notice { model.plateNotice = nil } }
    }

    // MARK: - Workspace content

    /// Device, or Prepare/Preview: the sidebar (wide layouts) beside the canvas.
    /// The sidebar is a floating rounded panel (radius 26) inset 16 pt from the
    /// leading and bottom edges, 16 pt under the top capsules; the canvas keeps
    /// its own frame to its right on the same ground, with no divider. The
    /// Prepare uses a compact column and offers more room on request.
    ///
    /// The Device page covers the sidebar instead of replacing it: rebuilding
    /// every settings row on the way back to Prepare froze the app for about
    /// a quarter of a second. Hidden, it is disabled (no shortcuts) and out of
    /// the accessibility tree; the canvas is still rebuilt.
    @ViewBuilder private func workspaceContent(wide: Bool, windowWidth: CGFloat) -> some View {
        let onDevice = model.workspace == .device
        if onDevice && !Self.keepsSidebarBehindDevice {
            devicePage.studioErased()
        } else {
            ZStack {
                HStack(spacing: 0) {
                    if wide && sidebarIsVisible {
                        sidebar.studioErased()
                            .frame(width: sidebarWidth(for: windowWidth))
                            .clipShape(RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
                            .studioPanel()
                            .padding(.leading, StudioCanvasInsets.edge)
                            .padding(.vertical, StudioCanvasInsets.edge)
                            .disabled(settingsOpen || onDevice)
                            // While the full settings panel is open its fields are the
                            // only `settings.<key>` controls VoiceOver (and tests) reach.
                            .accessibilityHidden(settingsOpen || onDevice)
                            // Its shadow falls over the canvas edge, so it reads as floating.
                            .zIndex(1)
                    }
                    if onDevice { Color.clear } else { canvas(wide: wide).studioErased() }
                }
                .background(StudioColor.color(.canvas), ignoresSafeAreaEdges: .bottom)
                .opacity(onDevice ? 0 : 1)
                .allowsHitTesting(!onDevice)
                if onDevice { devicePage.studioErased() }
            }
        }
    }

    /// Diagnostics builds: STUDIO_SIDEBAR_DROP_ON_DEVICE=1 replaces the
    /// sidebar with the Device page as before (for A/B timing).
    private static let keepsSidebarBehindDevice: Bool = {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        ProcessInfo.processInfo.environment["STUDIO_SIDEBAR_DROP_ON_DEVICE"] != "1"
        #else
        true
        #endif
    }()

    // MARK: - Canvas (Prepare and Preview)

    /// The 3D canvas with its chrome. Each layer is a named piece so the
    /// canvas (C) and Preview (D) batches can replace one without the others:
    /// `canvasTopChrome` (toolbar + status lines), `plateEdgeChrome`,
    /// `previewOverlay`, `cameraControls`, `selectionBar` (with the plate
    /// strip), `displayDetailNote`. Every piece sits `StudioCanvasInsets.edge`
    /// from the canvas edges, Prepare and Preview alike.
    private func canvas(wide: Bool) -> some View {
        // Bound generic metadata depth as well as the viewport's construction
        // stack. The physical iPad has a 1 MiB main stack; one long modifier
        // chain overflowed it while resolving the SVG sheet's view metadata.
        // Keep these type-erasure boundaries stable across state changes.
        let ground = AnyView(ZStack {
            // The ground and the 3D view run under the home indicator (no
            // lighter band below the canvas); the chrome stays in the safe area.
            StudioColor.window.ignoresSafeArea(.container, edges: .bottom)
            if model.initialized {
                // The viewport follows the preview layer on its own (see StudioModel.layerIndex).
                // The viewport reads model.working (rotation handles), which
                // publishes through workingState only.
                StudioWorkingReader(state: model.workingState) {
                    AnyView(StudioPreviewViewportReader(selection: model.previewLayer, state: previewStateStore) { AnyView(viewport) })
                }
                    .ignoresSafeArea(.container, edges: .bottom)
            }
            if !model.hasObjects && model.gcodeViewer == nil {
                StudioEmptyCanvas(busy: model.busy,
                                  open: { requestOpen(append: false) },
                                  importModel: { requestOpen(append: false) })
                    .disabled(settingsOpen)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 68)
            }
        })
        let chrome = AnyView(ground
        // Observe only the independent viewport, never the adaptive bar. Allow
        // 650 pt for the unnamed selection row and 170 for camera and insets.
        .onGeometryChange(for: Bool.self) { $0.size.width < 820 } action: { narrowCanvas = $0 }
        .overlay(alignment: .top) { canvasTopChrome }
        .overlay(alignment: .trailing) { plateEdgeChrome }
        .overlay { previewOverlay }
        .overlay(alignment: .bottomLeading) { cameraControls }
        .overlay(alignment: .bottom) { selectionBar }
        .overlay(alignment: .top) {
            // The Simplify panel takes the tool capsule's place (it opens with no canvas tool active).
            if model.workspace == .prepare, model.canvasMode == .select, let request = model.simplifyRequest {
                StudioSimplifyCapsule(model: model, request: request)
                    .id(request.objectID)
                    .padding(.top, Self.modeCapsuleTop).padding(.horizontal, StudioCanvasInsets.edge)
                    .disabled(settingsOpen)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            // The active canvas tool's capsule under the toolbar (Move, Rotate, Scale, Lay on face): not modal.
            } else if model.workspace == .prepare && model.canvasMode != .select && model.canvasMode != .paint {
                StudioCanvasModePanel(model: model, controller: modeController, measure: measureSession,
                                      layerHeight: layerHeightSession, cut: cutSession, brimEars: brimEarsSession,
                                      announce: showUndo, scaleBounds: scaleBounds, scaleToolbarTop: Self.modeCapsuleTop)
                    .padding(.top, model.canvasMode == .scale ? 0 : Self.modeCapsuleTop)
                    .padding(.horizontal, model.canvasMode == .scale ? 0 : StudioCanvasInsets.edge)
                    .disabled(settingsOpen)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if model.workspace == .prepare && model.canvasMode == .paint {
                StudioPaintModeCapsule(session: paintSession, model: model) { model.exitCanvasMode() }
                    .padding(.top, Self.modeCapsuleTop).padding(.horizontal, StudioCanvasInsets.edge)
                    .disabled(settingsOpen)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if model.workspace == .prepare && model.multiSelectMode {
                StudioMultiSelectPanel(model: model)
                    .padding(.top, Self.modeCapsuleTop).padding(.horizontal, StudioCanvasInsets.edge)
                    .disabled(settingsOpen)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.canvasMode)
        .animation(.easeOut(duration: 0.2), value: model.multiSelectMode))
        let selection = AnyView(chrome
        .onChange(of: model.selectedObjectID) { _, _ in
            if model.selectedObject != nil { selectedPrimeTower = nil }
            model.canvasModeSelectionChanged()
        }
        .onChange(of: model.selectedInstanceID) { _, _ in
            model.canvasModeSelectionChanged()
            if model.canvasMode == .cut { cameraCommand = .init(action: .toolFrame) }
            if paintSession.active && (paintSession.objectID != model.selectedObjectID || paintSession.instanceID != model.selectedInstanceID) {
                model.exitCanvasMode(commitEditing: false)
            }
        }
        .onChange(of: model.workspace) { _, _ in
            selectedPrimeTower = nil
            model.exitCanvasMode(commitEditing: false)
        }
        .onChange(of: model.canvasMode) { _, mode in
            if mode != .select { selectedPrimeTower = nil }
        }
        // A G-code file view that ends (Close, or a settings change clearing it)
        // with no project objects leaves an empty Preview: go back to Prepare.
        .onChange(of: model.gcodeViewer == nil) { _, closed in
            if closed && model.workspace == .preview && !model.hasObjects { model.workspace = .prepare }
        }
        // Add plate or a tap on a plate: show that plate.
        .onChange(of: model.plateFocusRequest) { _, _ in
            if model.workspace == .prepare && model.plateLayout.count > 1 { cameraCommand = .init(action: .activePlate) }
        }
        .onChange(of: model.objectFocusRequest) { _, _ in
            if model.workspace == .prepare { cameraCommand = .init(action: .toolFrame) }
        })
        let editing = AnyView(selection
        // Measure starts fresh each time and forgets picks once the project changes.
        .onChange(of: model.canvasMode) { old, mode in
            // Paint and Cut are close work: the object fills the view (an iPad
            // choice; desktop leaves the camera where it is). Sent after the
            // mode and selection reach the canvas; it waits there for the meshes.
            if (mode == .paint || mode == .cut) && old != mode && model.workspace == .prepare {
                cameraCommand = .init(action: .toolFrame)
            }
            if mode != .measure { measureSession.clear() }
            if mode != .layerHeight { layerHeightSession.clear() }
            if mode != .cut { cutSession.clear() }
            // Leaving paint mode any way (Done, Esc, another tool) keeps the paint.
            if mode != .paint && paintSession.active { Task {
                if !(await paintSession.finish(commit: true)), paintSession.active {
                    if let objectID = paintSession.objectID, let instanceID = paintSession.instanceID {
                        model.selectObject(objectID, instanceID: instanceID)
                    }
                    model.canvasMode = .paint
                }
            } }
        }
        .onChange(of: settingsOpen) { _, open in if open { model.exitCanvasMode() } }
        .sheet(item: $model.textRequest) { request in StudioTextSheet(model: model, objectID: request.objectID, volumeID: request.volumeID) }
        .sheet(item: $model.svgRequest) { request in StudioSVGSheet(model: model, request: request) }
        .sheet(item: $model.svgEditRequest) { request in
            StudioSVGEditSheet(model: model, objectID: request.objectID, volumeID: request.volumeID ?? "")
        }
        // Add to object › From File…: the shared Files picker, for one file.
        .onChange(of: model.volumeFileRequest) { _, request in
            guard request != nil else { return }
            guard sheet == nil, !settingsOpen, !importerOpen, !confirmOpen, !model.showExporter, !model.isPresentingPackageExport,
                  model.importQuestion == nil else {
                model.volumeFileRequest = nil
                model.error = "Close the open panel first."
                return
            }
            appendImport = false
            importerOpen = true
        })
        return editing
        .overlay(alignment: .bottomTrailing) { displayDetailNote }
        // Desktop's drop on the 3D view: models from Files join the plate.
        .onDrop(of: StudioImportFile.importTypes, isTargeted: $dropTargeted, perform: receiveDrop)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: StudioRadius.panel)
                    .strokeBorder(StudioColor.accentFill, lineWidth: 3)
                    .overlay(alignment: .center) {
                        Label(model.hasObjects ? "Add to the plate" : "Open", systemImage: "square.and.arrow.down")
                            .studioFont(.rowLabel)
                            .padding(.horizontal, StudioSpace.x16).padding(.vertical, StudioSpace.x12)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .padding(StudioSpace.x8)
                    .allowsHitTesting(false)
            }
        }
        // Clipped on the top and sides only, so the ground under the home indicator shows.
        .clipShape(StudioCanvasClip())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("canvas")
    }

    /// Files dropped on the canvas: models join the plate; a 3MF with its own
    /// settings asks first, as Add Models does; an empty plate opens the first
    /// file; a sliced 3MF shows its print. Every file is copied into one
    /// shared folder before its drop session ends, so an OBJ finds the MTL
    /// dropped with it (a glTF its .bin).
    private func receiveDrop(_ providers: [NSItemProvider]) -> Bool {
        guard model.initialized, model.workspace == .prepare, !model.busy, sheet == nil, !settingsOpen, !importerOpen,
              !confirmOpen, !model.showExporter, !model.isPresentingPackageExport, model.importQuestion == nil else { return false }
        let types = StudioImportFile.importTypes, models = StudioImportFile.contentTypes
        let accepted = providers.filter { provider in types.contains { provider.hasItemConformingToTypeIdentifier($0.identifier) } }
        // Pictures or an MTL alone are no model.
        guard accepted.contains(where: { provider in models.contains { provider.hasItemConformingToTypeIdentifier($0.identifier) } })
        else { return false }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Dropped-" + UUID().uuidString, isDirectory: true)
        Task {
            var urls: [URL] = []
            for provider in accepted { if let url = await copyDropped(provider, into: folder) { urls.append(url) } }
            guard urls.contains(where: { !StudioImportFile.isCompanion($0) }) else {
                model.error = "Polyform Slicer couldn't read the dropped file."; return
            }
            importChosen(urls, append: model.hasObjects)
        }
        return true
    }

    private func copyDropped(_ provider: NSItemProvider, into folder: URL) async -> URL? {
        // A model type first, so a file that is also an image or text keeps its model reading.
        guard let type = (StudioImportFile.contentTypes + StudioImportFile.importTypes)
            .first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else { return nil }
        let fallbackExtension = type.preferredFilenameExtension ?? "3mf"
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url else { continuation.resume(returning: nil); return }
                var name = url.lastPathComponent
                if StudioImportFile.kind(of: url) == nil && !StudioImportFile.isCompanion(url) { name += "." + fallbackExtension }
                // Two dropped files with one name: the second gets a folder of its own.
                var target = folder.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: target.path) {
                    target = folder.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(name)
                }
                do {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: target)
                    continuation.resume(returning: target)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Keep viewport assembly in small, concrete stages. Building every input
    /// and callback in one expression exhausted the physical iPad main stack;
    /// simulator stacks are larger and did not expose that failure.
    private var viewport: StudioViewport {
        let model = model
        var result = StudioViewport(
            meshes: model.meshes,
            preview: previewDetail.display(overview: model.preview, layer: model.layerIndex),
            layer: model.layerIndex,
            selectedObjectID: model.selectedObjectID,
            showPreview: model.workspace == .preview,
            bedSize: model.plateBedSize,
            onSelect: { selectedPrimeTower = nil; model.selectObject($0) })
        configureViewportSelection(&result)
        configureViewportAppearance(&result)
        configureViewportTransforms(&result)
        configureViewportPreview(&result)
        configureViewportTools(&result)
        configureViewportCommands(&result)
        return result
    }

    @inline(never)
    private func configureViewportSelection(_ result: inout StudioViewport) {
        let model = model
        result.selectedInstanceID = model.selectedInstanceID
        result.onSelectInstance = { selectedPrimeTower = nil; model.selectObject($0, instanceID: $1) }
        result.selectedObjectIDs = model.selectedObjectIDs
        result.onToggleSelect = { model.toggleSelection($0) }
        result.multiSelectMode = model.multiSelectMode && model.workspace == .prepare
        result.onGroupMove = { await model.moveSelection(by: $0) }
        result.onBoxSelect = { model.addToSelection($0) }
        result.focusedVolumeID = model.workspace == .prepare ? model.focusedVolumeID : nil
        // The Simplify panel's "Show wireframe": the object's triangles over it.
        result.wireframeObjectID = model.workspace == .prepare && model.canvasMode == .select && model.simplifyRequest?.wireframe == true
            ? model.simplifyRequest?.objectID : nil
        result.onVolumeMove = { await model.moveFocusedPart(byWorld: $0) }
        result.onPartPick = { model.pickOnCanvas(objectID: $0, volumeID: $1) }
    }

    @inline(never)
    private func configureViewportAppearance(_ result: inout StudioViewport) {
        let model = model
        result.cameraCommand = cameraCommand
        result.prepareFramingRequest = model.prepareFramingRequest
        result.navigationMode = navigationMode
        result.previewColorMode = previewColorMode
        result.showTravel = showTravel
        result.shownMarkers = previewState.shownMarkers
        result.materialColors = model.workspace == .preview ? previewMaterialColors : projectMaterialColors
        result.objects = model.objects
        result.editable = model.workspace == .prepare && !settingsOpen
        result.busy = model.busy
    }

    @inline(never)
    private func configureViewportTransforms(_ result: inout StudioViewport) {
        if model.workspace == .prepare && model.canvasMode == .scale {
            result.onScaleBounds = { if scaleBounds != $0 { scaleBounds = $0 } }
        }
        let model = model
        result.onTransform = { change in await model.transform(change) }
        // Select's corner handle also rotates; Move/Scale/other tools and
        // an open settings pane never consume the expensive exact targets.
        let needsRotationInput = model.workspace == .prepare && !settingsOpen &&
            (model.canvasMode == .select || model.canvasMode == .rotate)
        result.rotationTargets = needsRotationInput ? model.viewportRotationTargets : []
        result.rotationSource = needsRotationInput ? model.viewportRotationSource : nil
        result.rotationSuspended = model.working
        result.onRotate = { await model.commitViewportRotation($0) }
        result.onDelete = deleteSelectedObject
        result.plates = model.plateLayout.viewportPlates(preview: model.workspace == .preview, slicedPlate: model.slicedPlate)
        for index in result.plates.indices {
            guard let plate = model.plateLayout.plate(result.plates[index].index) else { continue }
            result.plates[index].toolReach = model.toolReachability(for: plate, selectedIDs: model.selectedObjectIDs,
                primeTower: selectedPrimeTower == plate.index, preview: model.workspace == .preview)
        }
        result.preparePrimeTowers = model.preparePrimeTowers
        result.selectedPrimeTower = selectedPrimeTower
        result.onSelectPrimeTower = { plate in
            model.selectObject(""); selectedPrimeTower = plate
            Task { await model.selectPlate(plate) }
        }
        result.onMovePrimeTower = { plate, position in
            guard let tower = model.preparePrimeTowers.first(where: { $0.plate == plate }) else { return false }
            return await model.transformPrimeTower(plate: plate, position: position, rotation: Double(tower.rotationDegrees))
        }
        result.onSelectPlate = { index in Task { await model.selectPlate(index) } }
    }

    @inline(never)
    private func configureViewportPreview(_ result: inout StudioViewport) {
        let model = model
        result.previewResourceRetirement = model.previewResourceRetirement
        result.hiddenRoles = previewState.hiddenRoles
        result.hiddenTools = previewState.drawnHiddenTools(previewScheme)
        result.lowestLayer = previewState.lowestLayer(at: model.layerIndex)
        result.moveFraction = previewState.moveFraction
        let moveOwner = StudioPreviewMoveOwner(source: result.preview?.id, layer: model.layerIndex,
            lowestLayer: result.lowestLayer, fraction: result.moveFraction, visible: result.showPreview)
        let resultPreview = result.preview
        result.onCurrentMove = { move in
            let currentOwner = StudioPreviewMoveOwner(source: previewDetail.display(overview: model.preview, layer: model.layerIndex)?.id,
                layer: model.layerIndex, lowestLayer: previewState.lowestLayer(at: model.layerIndex),
                fraction: previewState.moveFraction, visible: model.workspace == .preview)
            guard currentOwner == moveOwner else { return }
            let data = move.flatMap { index in
                resultPreview?.segments.flatMap { $0.indices.contains(index) ? StudioPreviewCurrentMove(sourceRow: (resultPreview?.sourceRowBase ?? 0) + index, row: $0[index]) : nil }
            }
            // previewState is workspace state: unchanged writes redraw everything.
            if previewState.currentMove != move { previewState.currentMove = move }
            if previewState.currentMoveData != data { previewState.currentMoveData = data }
        }
        result.onCurrentMoveData = { move in
            let currentOwner = StudioPreviewMoveOwner(source: previewDetail.display(overview: model.preview, layer: model.layerIndex)?.id,
                layer: model.layerIndex, lowestLayer: previewState.lowestLayer(at: model.layerIndex),
                fraction: previewState.moveFraction, visible: model.workspace == .preview)
            guard currentOwner == moveOwner else { return }
            if previewState.currentMove != move?.sourceRow { previewState.currentMove = move?.sourceRow }
            if previewState.currentMoveData != move { previewState.currentMoveData = move }
        }
        result.onPreviewRetry = { Task { await model.reloadCompletePreview() } }
        result.onPreviewRenderStarted = { model.previewLayer.renderStarted() }
        result.previewReloading = model.loadingPlatePreview != nil
        result.previewProjectID = model.historyProjectID
        result.previewFramingSource = model.preview
        result.holdsLiveSliceFrame = model.hasStaleLivePreview
        result.liveSlicePreviousPreviewID = model.liveSlicePreviousPreviewID
        result.warningSelection = currentWarningSelection
        result.warningShells = warningShells
        result.onWarningPresented = { id in
            if currentWarningSelection?.id == id { framedWarning = id }
        }
        result.previewOcclusion = effectivePreviewOcclusion
        result.onMoveFractionChange = { previewState.movesPlaying = false; previewState.moveFraction = $0 }
        result.previewMoveCommand = previewMoveCommand
        result.chromeInsets = prepareChromeInsets
    }

    @inline(never)
    private func configureViewportTools(_ result: inout StudioViewport) {
        let model = model
        result.contextMenu = { id in
            StudioCanvasContextMenu.menu(model, objectID: id, actions: .init(
                clone: duplicateSelectedObject, delete: deleteSelectedObject,
                openTool: { model.enterCanvasMode(StudioCanvasMode($0)) },
                importModel: { requestOpen(append: model.hasObjects) },
                cut: cutSelection, paste: pasteClipboard))
        }
        result.mode = model.workspace == .prepare ? model.canvasMode : .select
        result.facePlanes = model.canvasMode == .layOnFace ? modeController.facePlanes(model) : []
        result.showOverhang = showOverhang && model.workspace == .prepare
        result.overhangAngle = Double(model.effectiveSettings["support_threshold_angle"] ?? "") ?? 30
        result.showLabels = showLabels && model.workspace == .prepare
        result.onLayOnFace = { pick in
            Task { if let text = await modeController.layOnFace(pick, model) { showUndo(text) } }
        }
        result.onMeasureRay = { origin, direction in
            Task { await measureSession.tap(origin: origin, direction: direction, model: model) }
        }
        result.measureMarkers = model.canvasMode == .measure ? measureSession.markers : StudioMeasureMarkers()
        result.layerHeight = layerHeightSession
        result.cut = cutSession
    }

    @inline(never)
    private func configureViewportCommands(_ result: inout StudioViewport) {
        let model = model
        result.onLayerStep = { delta in
            guard let count = model.preview?.layerHeights.count, count > 1 else { return }
            model.layerIndex = StudioPreviewPresentation.stepped(model.layerIndex, by: delta, count: count)
        }
        result.onToggleSidebar = !settingsOpen && sheet == nil && !model.isPresentingPackageExport
            ? { toggleSidebar(wide: wideLayout) } : nil
        result.onUndo = model.workspace == .prepare ? { if model.canUndo && !model.busy { Task { await model.undo() } } } : nil
        result.onRedo = model.workspace == .prepare ? { if model.canRedo && !model.busy { Task { await model.redo() } } } : nil
        result.onEscape = model.workspace == .prepare ? { handleEscape() } : nil
        result.onSelectAll = model.workspace == .prepare && model.hasObjects ? { model.selectAllObjects() } : nil
        result.paint = paintSession
        result.colourPaint = model.colourPaint
        result.colourPaintToken = model.colourPaintToken
        result.onBrimTap = model.canvasMode == .brimEars ? { point in
            Task { await model.brimEarTap(point, diameter: brimEarsSession.diameter) }
        } : nil
        result.previewShells = previewShellsInput
        result.onPlaceText = model.pendingPlacementName == nil || model.workspace != .prepare ? nil : { objectID, point, normal in
            let spot = StudioSurfacePoint(position: point, normal: normal)
            Task { await model.placePendingText(objectID: objectID, at: spot) }
        }
    }

    /// Desktop's shells: the sliced plate's objects, moved from their world
    /// place to the preview's plate at the origin.
    private var previewShellsInput: StudioPreviewShells? {
        guard model.workspace == .preview, previewState.showShells, model.gcodeViewer == nil else { return nil }
        let layout = model.plateLayout
        guard let plate = model.slicedPlate.flatMap({ layout.plate($0) }) ?? layout.plate(layout.active) else { return nil }
        return StudioPreviewShells(plate: plate)
    }

    private var toolReachCaption: String? {
        guard model.hasObjects, model.gcodeViewer == nil else { return nil }
        let plate = model.workspace == .preview ? model.slicedPlate.flatMap(model.plateLayout.plate) ?? model.activePlate : model.activePlate
        guard let reach = model.toolReachability(for: plate, selectedIDs: model.selectedObjectIDs,
            primeTower: selectedPrimeTower == plate.index, preview: model.workspace == .preview), reach.showsLimits else { return nil }
        return reach.summary
    }

    /// Top centre: the Prepare toolbar (spec 2.3.1), then
    /// the status lines that replaced the bottom status bar.
    private var canvasTopChrome: some View {
        let liveRequest = model.liveSliceRequest
        return VStack(spacing: StudioSpace.x8) {
            if model.hasObjects && model.workspace == .prepare {
                StudioCanvasToolbar(items: canvasToolItems)
            }
            canvasStatusLines
                .padding(.trailing, model.workspace == .prepare && (model.canvasMode == .cut || model.canvasMode == .layerHeight)
                         ? sideCardWidth + StudioCanvasInsets.gap : 0)
                // Below the active tool's capsule (52 pt and an 8 pt gap).
                .padding(.top, model.workspace == .prepare && (model.canvasMode != .select || model.multiSelectMode)
                         ? StudioCanvasInsets.bottomBarHeight + StudioSpace.x8 : 0)
            if let caption = toolReachCaption {
                Text(caption)
                    .studioFont(.caption)
                    .foregroundStyle(StudioColor.textSecondary)
                    .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x4)
                    .studioChrome(radius: StudioRadius.panel)
                    .accessibilityIdentifier("canvas.nozzleReach")
                    .allowsHitTesting(false)
            }
        }
        .task(id: liveRequest) {
            if let liveRequest { await model.refreshLiveSlice(liveRequest) }
        }
        .padding(.top, StudioCanvasInsets.edge)
        .padding(.horizontal, StudioCanvasInsets.edge)
    }

    /// The canvas toolbar's height: 58 pt tools in a 4 pt capsule.
    private static let toolbarHeight: CGFloat = 66
    /// A tool's capsule (Move, Cut, Paint…) sits 8 pt under the toolbar.
    private static let modeCapsuleTop: CGFloat = StudioCanvasInsets.edge + toolbarHeight + StudioSpace.x8
    /// The Cut card starts under that capsule, so its top never moves between states.
    private static let sideCardTop: CGFloat = modeCapsuleTop + StudioCanvasInsets.bottomBarHeight + StudioSpace.x8

    /// Right edge in Prepare: the active plate's buttons (spec 2.3.2).
    @ViewBuilder private var plateEdgeChrome: some View {
        if model.workspace == .prepare && model.canvasMode == .layerHeight, let object = model.selectedObject {
            // Variable layer height takes the right edge while it is on (desktop's layer editing bar).
            StudioLayerHeightCard(session: layerHeightSession, model: model, object: object)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sideCardWidth = $0 }
                .padding(.trailing, StudioCanvasInsets.edge).padding(.vertical, 150)
                .disabled(settingsOpen)
                .transition(.opacity.combined(with: .move(edge: .trailing)))
        } else if model.workspace == .prepare && model.canvasMode == .cut, let object = model.selectedObject {
            // Cut takes the right edge while it is on: the plane and desktop's "After cut" choices.
            // Pinned under the Cut capsule (its top never moves between states)
            // and ending above the object bar, which grows with the text size.
            StudioCutCard(session: cutSession, model: model, object: object)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sideCardWidth = $0 }
                .padding(.trailing, StudioCanvasInsets.edge).padding(.top, Self.sideCardTop).padding(.bottom, sideCardBottomSpace)
                .frame(maxHeight: .infinity, alignment: .top)
                .disabled(settingsOpen)
                .transition(.opacity.combined(with: .move(edge: .trailing)))
        } else if model.workspace == .prepare && (model.hasObjects || model.plateLayout.count > 1) {
            StudioPlateEdgeBar(model: model, openSettings: openPlateSettings, deleted: showUndo,
                               blockedReason: settingsOpen ? Self.settingsOpenReason : nil)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { plateRailWidth = $0 }
                .padding(.trailing, StudioCanvasInsets.edge)
        }
    }

    private var currentWarningSelection: StudioPreviewWarningSelection? {
        guard let warningSelection, model.previewWarningOwner == warningSelection.previewID else { return nil }
        return warningSelection
    }

    private var warningShells: StudioPreviewShells? {
        guard let selection = currentWarningSelection, !selection.target.members.isEmpty,
              let plate = model.slicedPlate.flatMap(model.plateLayout.plate) else { return nil }
        return StudioPreviewShells(members: selection.target.members, offset: SIMD3(Float(-plate.origin.x), Float(-plate.origin.y), 0))
    }

    private func focusWarning(_ message: String, owner: UUID) {
        guard let preview = model.preview, model.previewWarningOwner == owner, preview.id == owner,
              let target = model.previewWarningTargets[message] else { return }
        let ranges = target.layerRanges(in: preview.layerHeights)
        let jump = ranges.first?.upperBound
        guard jump != nil || !target.members.isEmpty else { return }
        model.previewLayer.endScrub()
        previewState.movesPlaying = false
        previewState.moveFraction = nil
        if let jump {
            previewState.lowerLayer = min(previewState.lowerLayer, jump)
            model.layerIndex = jump
        }
        framedWarning = nil
        warningSelection = .init(previewID: preview.id, message: message, target: target, layerRanges: ranges)
    }

    private static let settingsOpenReason = "Close the settings first"

    /// Everything drawn over the canvas in Preview only. Batch D replaces the
    /// inside of this view (legend, layer and move sliders, warnings, the
    /// unsliced-plate card); the shell only decides when it shows.
    @ViewBuilder private var previewOverlay: some View {
        if model.workspace == .preview && (model.hasObjects || model.gcodeViewer != nil) {
            VStack(spacing: 0) {
                gcodeBanner
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { previewBannerHeight = $0 }
                StudioPreviewOverlay(model: model, layerSelection: model.previewLayer, detail: previewDetail, scheme: $previewScheme, showTravel: $showTravel,
                                 stateStore: previewStateStore, chrome: previewStateStore.chrome, navigationMode: $navigationMode,
                                 tools: previewTools, roles: previewRoles, colors: previewMaterialColors,
                                 materialName: previewMaterialName, featureName: featureName,
                                 camera: { cameraCommand = .init(action: $0) },
                                 editFilamentPrice: openFilamentPrice,
                                 showsResults: !wideLayout || !previewSidebarVisible,
                                 editSettings: model.gcodeViewer == nil ? {
                                     if wideLayout { previewSidebarVisible = true }
                                     else { sheet = .inspector }
                                 } : nil,
                                 occlusionChanged: { if previewOcclusion != $0 { previewOcclusion = $0 } },
                                 stepMoves: { previewMoveCommand = .init(delta: $0) },
                                 warningSelection: currentWarningSelection, framedWarning: framedWarning, focusWarning: focusWarning)
                    .disabled(settingsOpen)
            }
        }
    }

    /// Desktop's preview-only G-code: which file is showing, and the way back.
    @ViewBuilder private var gcodeBanner: some View {
        if let viewer = model.gcodeViewer {
            HStack(spacing: StudioSpace.x12) {
                Image(systemName: "doc.text.magnifyingglass").foregroundStyle(StudioColor.textSecondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(viewer.name).studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                    Text("G-code file · \(viewer.layers) layers"
                         + (viewer.estimatedSeconds > 0 ? " · " + Duration.seconds(viewer.estimatedSeconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)) : ""))
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                }
                Button("Close") { model.closeGcode() }
                    .studioFont(.rowLabel, weight: .semibold)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .accessibilityIdentifier("gcode.close")
            }
            .padding(.leading, StudioSpace.x16).padding(.trailing, StudioSpace.x4)
            .studioChrome()
            .padding(.top, StudioCanvasInsets.edge)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("gcode.banner")
        }
    }

    /// Bottom left in Prepare: Fit and the View menu (kept: Fit is the only on-screen way back to a lost view).
    /// Preview has its own One layer / Fit / View buttons in `previewOverlay`.
    @ViewBuilder private var cameraControls: some View {
        if model.hasObjects && model.workspace == .prepare {
            HStack(spacing: StudioSpace.x2) {
                // Fits the selected part when there is one (desktop Z), else every part.
                StudioIconButton(model.selectedObject == nil ? "Fit all" : "Fit selection", symbol: "viewfinder", shortcut: "⌘0",
                                 reason: settingsOpen ? "Close the settings first" : nil, identifier: "camera.fit") {
                    cameraCommand = .init(action: .fit)
                }
                StudioBarDivider()
                cameraMenu
            }
            // One 52 pt chrome capsule on the bottom bars' baseline.
            .padding(StudioSpace.x4)
            .frame(minHeight: StudioCanvasInsets.bottomBarHeight)
            .studioChrome()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { cameraControlsSize = $0 }
            .padding(.leading, StudioCanvasInsets.edge).padding(.bottom, StudioCanvasInsets.edge)
        }
    }

    /// Bottom centre in Prepare: the Undo banner, the selected-object bar
    /// (spec 2.3.3), then the plate strip on the baseline (Main.dc.html).
    @ViewBuilder private var selectionBar: some View {
        if model.workspace == .prepare && (model.hasObjects || model.plateLayout.count > 1) {
            // Centred right of the camera controls (150 pt at the default text
            // size). On a narrow canvas or with larger text, it sits
            // above them. A fixed rule: measuring the bar to choose made the
            // layout flip back and forth and hang (round T19).
            let above = selectionBarAboveCamera
            selectionStack
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { selectionStackHeight = $0 }
                .padding(.bottom, selectionBarBottomPadding)
                .padding(.leading, above ? StudioCanvasInsets.edge
                         : max(150, StudioCanvasInsets.edge + cameraControlsSize.width + StudioCanvasInsets.gap))
                .padding(.trailing, StudioCanvasInsets.edge)
        }
    }

    private var selectionBarAboveCamera: Bool { narrowCanvas || dynamicTypeSize > .large }
    private var selectionBarBottomPadding: CGFloat {
        selectionBarAboveCamera ? StudioCanvasInsets.edge + cameraControlsSize.height + StudioSpace.x8 : StudioCanvasInsets.edge
    }
    /// Room the Cut card leaves at the bottom: the selection stack, its gap, and a margin.
    private var sideCardBottomSpace: CGFloat {
        max(100, selectionBarBottomPadding + selectionStackHeight + StudioSpace.x12)
    }

    private var selectionStack: some View {
        VStack(spacing: StudioSpace.x8) {
            StudioOffPlateNotice(model: model)
            StudioUndoBanner(model: model, notice: $undoNotice)
            if model.canvasMode == .paint && model.workspace == .prepare {
                StudioPaintBar(session: paintSession, model: model, colors: projectMaterialColors) { model.exitCanvasMode() }
                    .disabled(settingsOpen)
            } else if model.workspace == .prepare, let selectedPrimeTower,
                      let tower = model.preparePrimeTowers.first(where: { $0.plate == selectedPrimeTower }) {
                StudioPrimeTowerBar(model: model, tower: tower) { self.selectedPrimeTower = nil }
                    .disabled(settingsOpen)
            } else if model.isMultiSelection {
                StudioGroupBar(model: model, colors: projectMaterialColors, announce: showUndo)
                    .disabled(settingsOpen)
            } else if let object = model.selectedObject {
                StudioObjectOperationBoundary(inputs: .init(model: model, object: object),
                    parent: .canvas(owner: ObjectIdentifier(settingsDraft), colors: projectMaterialColors,
                                    settingsOpen: settingsOpen,
                                    severalFilaments: model.plateUsesSeveralFilaments(for: object))) {
                        StudioObjectBar(model: model, object: object, colors: projectMaterialColors,
                                        openExact: { transformTool = .move; sheet = .transform },
                                        duplicate: duplicateSelectedObject,
                                        delete: deleteSelectedObject,
                                        cut: cutSelection, paste: pasteClipboard,
                                        openTool: { model.enterCanvasMode(StudioCanvasMode($0)) })
                    }
                    .id(object.id)
                    .disabled(settingsOpen)
            }
            // Bottom centre (Main.dc.html), under the object bar so it never moves.
            StudioPlateStrip(model: model, openSettings: openPlateSettings, deleted: showUndo)
                .disabled(settingsOpen)
        }
    }

    /// Bottom right in Prepare: says when the canvas shows fewer triangles.
    @ViewBuilder private var displayDetailNote: some View {
        if model.displayMeshSampled && model.workspace == .prepare {
            let usesProxies = model.meshes.contains(where: \.isDisplayProxy)
            Button { showsDisplayDetailInfo = true } label: {
                Label(usesProxies ? "Approximate 3D shapes" : "Simplified 3D view", systemImage: "info.circle")
                    .studioFont(.caption)
                    .foregroundStyle(StudioColor.textSecondary)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(StudioPressStyle(fill: .clear))
            .popover(isPresented: $showsDisplayDetailInfo) {
                Text(usesProxies
                     ? "Some parts are drawn as simplified outlines or bounding boxes. Slicing uses the full model."
                     : "This model is drawn with fewer triangles so the 3D view stays smooth. Slicing always uses the full model.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300, alignment: .leading)
                    .padding(StudioSpace.x12)
                    .presentationCompactAdaptation(.popover)
            }
            .padding(StudioCanvasInsets.edge)
            // Above the bottom-centre stack (object bar, plate strip) when one shows.
            .padding(.bottom, selectionStackHeight > 0 ? selectionStackHeight + StudioSpace.x8 : 0)
            .accessibilityIdentifier("canvas.reducedDetail")
        }
    }

    private var cameraMenu: some View {
        Menu {
            Button("Fit model", systemImage: "viewfinder") { cameraCommand = .init(action: .fitAll) }
            Button("Isometric", systemImage: "cube") { cameraCommand = .init(action: .isometric) }
            Button("Top", systemImage: "square") { cameraCommand = .init(action: .top) }
            Button("Front", systemImage: "rectangle") { cameraCommand = .init(action: .front) }
            Button("Underside", systemImage: "cube") { cameraCommand = .init(action: .underside) }
            Divider()
            Button("Zoom in", systemImage: "plus.magnifyingglass") { cameraCommand = .init(action: .zoomIn) }
            Button("Zoom out", systemImage: "minus.magnifyingglass") { cameraCommand = .init(action: .zoomOut) }
            Divider()
            Picker("Drag to", selection: $navigationMode) {
                Text("Orbit view").tag(StudioNavigationMode.orbit)
                Text("Pan view").tag(StudioNavigationMode.pan)
            }
            Divider()
            // Desktop's View › Show Overhang: faces past the support angle in red.
            Toggle("Show overhang", systemImage: "exclamationmark.triangle", isOn: $showOverhang)
                .accessibilityIdentifier("camera.showOverhang")
            // Desktop's View › Show Labels: each object's name above it.
            Toggle("Show labels", systemImage: "tag", isOn: $showLabels)
                .accessibilityIdentifier("camera.showLabels")
        } label: {
            HStack(spacing: StudioSpace.x8) {
                Image(systemName: navigationMode == .pan ? "hand.draw" : "cube")
                Text("View")
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                    .foregroundStyle(StudioColor.textSecondary)
            }
            .studioFont(.rowLabel, weight: .medium)
            .foregroundStyle(StudioColor.textPrimary)
            .padding(.horizontal, StudioSpace.x12).frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Camera and navigation")
        .accessibilityIdentifier("camera.menu")
    }

    /// Bambu Studio's labelled canvas toolbar (redesign spec 2.3.1). Tools
    /// from other specs (Lay on face mode, Cut, Paint) are appended here.
    private var canvasToolItems: [StudioCanvasToolItem] {
        let context = StudioCanvasTools.Context(hasObjects: model.hasObjects, selectedName: model.selectedObject?.name,
                                                busy: model.busy, canAddPlate: model.plateLayout.canAdd,
                                                blockedReason: settingsOpen ? Self.settingsOpenReason : nil,
                                                activeMode: model.canvasMode, selectMultipleOn: model.multiSelectMode)
        let addMenu = Group {
            Button("Import model…", systemImage: "square.and.arrow.down") { requestOpen(append: true) }
            Section("Shapes") {
                ForEach(StudioModel.Shape.allCases) { shape in
                    Button(shape.title, systemImage: shape.symbol) { Task { await model.addShape(shape) } }
                }
            }
        }
        let actions = StudioCanvasTools.Actions(
            addMenu: AnyView(addMenu),
            // Each acts at once with an Undo banner (owner feedback: no menus on a tap).
            addPlate: { withUndo({ "Added \(model.plateLayout.activePlate.displayName)" }) { await model.addPlate() } },
            orient: {
                let name = model.selectedObject.map { $0.name.isEmpty ? "the part" : $0.name }
                withUndo({ name.map { "Oriented " + $0 } ?? "Oriented all parts" }) {
                    if let selected = model.selectedObject { await model.orient(selected) } else { await model.orientAll() }
                }
            },
            arrange: { withUndo({ "Arranged all parts" }) { await model.arrangeAll(spacing: StudioArrangeOptions.spacing) } },
            transform: { tool in model.toggleCanvasMode(StudioCanvasMode(tool)) },
            measure: { model.toggleCanvasMode(.measure) },
            layerHeight: { model.toggleCanvasMode(.layerHeight) },
            cut: { model.toggleCanvasMode(.cut) },
            paint: { startPainting(.supports) },
            selectMultiple: { model.toggleMultiSelectMode() },
            arrangeMenu: AnyView(StudioArrangeMenu(model: model)))
        return StudioCanvasTools.prepare(context, actions: actions)
    }

    private var settingsPanel: some View {
        StudioSettingsPanel(model: model, draft: settingsDraft, presentation: settingsPresentation) { [isOpen = $settingsOpen, currentSheet = $sheet] in
            isOpen.wrappedValue = false
            if currentSheet.wrappedValue == .settings { currentSheet.wrappedValue = nil }
        }
    }

    private var sidebarIsVisible: Bool {
        model.workspace == .preview ? previewSidebarVisible : prepareSidebarVisible
    }

    /// Hiding a sidebar dismisses its active text editor, but must not evict
    /// the canvas responder that received the Shift-Tab shortcut.
    static func dismissSidebarEditorIfNeeded() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }.flatMap(\.windows)
        dismissSidebarEditorIfNeeded(in: windows)
    }

    /// A stale notification from another window must never make the canvas
    /// give up keyboard focus. Only the actual key-window editor is resigned.
    static func dismissSidebarEditorIfNeeded(in windows: [UIWindow]) {
        for window in windows where window.isKeyWindow {
            var pending: [UIView] = [window]
            var inspected = 0
            while let view = pending.popLast(), inspected < 8192 {
                inspected += 1
                if view.isFirstResponder, view is UITextField || view is UITextView {
                    _ = view.resignFirstResponder()
                    return
                }
                pending.append(contentsOf: view.subviews)
            }
        }
    }

    private func toggleSidebar(wide: Bool) {
        if wide {
            Self.dismissSidebarEditorIfNeeded()
            if model.workspace == .preview { previewSidebarVisible.toggle() }
            else { prepareSidebarVisible.toggle() }
        } else {
            // Compact/large-text layouts use the existing full-height inspector.
            sheet = sheet == .inspector ? nil : .inspector
        }
    }

    private func openFilamentPrice(_ slot: Int) {
        guard model.gcodeViewer == nil, model.selection.filaments.indices.contains(slot) else { return }
        openSettings(scope: .filament, materialIndex: slot)
        settingsPresentation.search = model.settingTitle("filament_cost")
    }

    private func openSettings(scope: StudioSettingsScope = .process, materialIndex: Int = 0) {
        if scope == .process {
            // Process settings are always inline in the sidebar's Process section.
            if !wideLayout { sheet = .inspector }
            else if model.workspace == .preview { previewSidebarVisible = true }
            else { prepareSidebarVisible = true }
            return
        }
        settingsPresentation.begin(scope: scope, materialIndex: materialIndex)
        settingsDraft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                            materialCount: model.selection.filaments.count)
        settingsOpen = true
        // A visible setup sheet already means there is insufficient inspector
        // space. Keep one sheet and replace its content with the same session.
        if sheet == .inspector { sheet = .settings }
    }

    private func openProfiles(_ section: StudioProfileSection, materialIndex: Int = 0, addingFilament: Bool = false,
                              printer: String? = nil) {
        profileSection = section
        profileMaterialIndex = materialIndex
        profileAddsFilament = addingFilament
        profileStartingPrinter = printer
        sheet = .profiles
    }

    /// The desktop left panel. Process settings live inline in it, exactly
    /// like Bambu Studio; Printer and Filament settings open as sheets.
    private var sidebar: some View {
        VStack(spacing: 0) {
            if model.workspace == .preview {
                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                    Button {
                        Self.dismissSidebarEditorIfNeeded()
                        previewSidebarVisible = false
                        if sheet == .inspector { sheet = nil }
                    } label: {
                        Label("Back to results", systemImage: "arrow.left")
                            .studioFont(.rowLabel, weight: .semibold)
                            .frame(minHeight: StudioSize.minimumTarget)
                    }
                    .accessibilityIdentifier("preview.results.back")
                    Text("Preview updates as you edit.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, StudioSpace.x16).padding(.bottom, StudioSpace.x8)
                Divider()
            }
        StudioSidebar(model: model, device: device, controller: controller, draft: settingsDraft, presentation: sidebarPresentation,
            actions: StudioSidebarActions(
                openProfiles: { section, index, adding, printer in
                    openProfiles(section, materialIndex: index, addingFilament: adding, printer: printer)
                },
                openPrinters: { openPrinters() },
                openSettings: { scope, index in openSettings(scope: scope, materialIndex: index) },
                openTransform: { tool in model.enterCanvasMode(StudioCanvasMode(tool)) },
                duplicate: { duplicateSelectedObject() },
                importModel: { requestOpen(append: model.hasObjects) },
                // Search settings (settings.open, ⌘F): the full sheet, every
                // scope, with its search field focused (spec 2.2.4).
                openSettingsSearch: {
                    openSettings(scope: .all)
                    settingsPresentation.focusedKey = "search"
                },
                reviewingPreset: { reviewingPreset = $0 },
                resizeSidebar: wideLayout && model.workspace == .prepare && sheet != .inspector && dynamicTypeSize <= .large ? {
                    Self.dismissSidebarEditorIfNeeded()
                    prepareSidebarExpanded.toggle()
                } : nil,
                sidebarExpanded: prepareSidebarExpanded))
        }
    }

    /// Deletes at once (Undo restores it) and shows "Deleted … · Undo"; the
    /// object bar's Delete and the keyboard Delete key both come here.
    /// Paint mode on the selected object (desktop L / N / P).
    private func startPainting(_ kind: StudioPaintKind) {
        guard let object = model.selectedObject else { return }
        if model.canvasMode == .paint && paintSession.kind == kind { model.exitCanvasMode(); return }
        // Entering frames the object (the canvas mode's onChange sends `toolFrame`).
        model.enterCanvasMode(.paint) {
            guard let current = model.selectedObject, current.id == object.id else { return }
            Task { await paintSession.begin(current, kind: kind, model: model) }
        }
    }

    private func deleteSelectedObject() {
        if model.isMultiSelection {
            let count = model.selectedObjectIDs.count
            guard !model.busy else { return }
            withUndo({ "Deleted \(count) objects" }) { await model.deleteSelection() }
            return
        }
        guard let object = model.selectedObject, !model.busy else { return }
        Task { if let text = await StudioCanvasDeletion.deleteObject(model, object) { showUndo(text) } }
    }

    /// Desktop's Cut and Paste, with "… · Undo" on the canvas.
    private func cutSelection() {
        let count = max(model.selectedObjectIDs.count, 1)
        let name = model.selectedObject?.name ?? "Object"
        withUndo({ count > 1 ? "Cut \(count) objects" : "Cut \(name)" }) { await model.cutSelection() }
    }
    private func pasteClipboard() {
        let count = model.clipboardFootprints.count
        withUndo({ count > 1 ? "Pasted \(count) objects" : "Pasted" }) { await model.paste() }
    }

    private func showUndo(_ text: String) {
        undoNotice = StudioUndoNotice(text, model: model)
    }

    /// Runs an edit and, when it changed the project, shows "… · Undo".
    private func withUndo(_ text: @escaping () -> String, _ work: @escaping () async -> Void) {
        Task {
            let before = model.profileRevision
            await work()
            if model.profileRevision != before && model.error == nil { showUndo(text()) }
        }
    }

    /// The copy goes to a free spot on the plate; the camera stays put.
    private func duplicateSelectedObject() {
        if model.isMultiSelection {
            let count = model.selectedObjectIDs.count
            withUndo({ "Cloned \(count) objects" }) { await model.cloneSelection() }
            return
        }
        Task { await model.duplicateSelected() }
    }

    private var projectMaterialColors: StudioMaterialColors {
        StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"])
    }

    private var previewMaterialColors: StudioMaterialColors {
        model.gcodeViewer?.materialColors ?? projectMaterialColors
    }

    private func previewMaterialName(_ index: Int) -> String {
        if let viewer = model.gcodeViewer { return viewer.materialName(at: index) }
        guard model.selection.filaments.indices.contains(index),
              !model.selection.filaments[index].isEmpty else { return "Material \(index + 1)" }
        let name = model.selection.filaments[index]
        return model.catalog.filaments.first { $0.name == name }?.displayName ?? name
    }

    private var navigator: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Project").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                Spacer()
                Text("\(model.objects.count)").studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textTertiary)
            }
            .padding(StudioSpace.x20)
            Rectangle().fill(StudioColor.divider).frame(height: 0.5)
            ScrollView {
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    ForEach(model.plateLayout.plates) { plate in
                    let current = plate.index == model.plateLayout.active
                    Label(plate.displayName + (plate.locked ? " (locked)" : ""), systemImage: "square.3.layers.3d")
                        .studioFont(.sectionHeader)
                        .padding(.horizontal, StudioSpace.x16).padding(.vertical, StudioSpace.x12)
                        .foregroundStyle(current ? StudioColor.textPrimary : StudioColor.textSecondary)
                    ForEach(model.plateLayout.count > 1 ? model.objects.filter { plate.contains(objectID: $0.id) } : model.objects) { object in
                        let selected = model.selectedObjectID == object.id
                        Button {
                            model.selectObject(object.id)
                            if sheet == .navigator { sheet = nil }
                        } label: {
                            HStack(alignment: .top, spacing: StudioSpace.x12) {
                                Image(systemName: "cube").font(.system(size: 20)).padding(.top, 1)
                                    .foregroundStyle(StudioColor.textSecondary)
                                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                                    Text(model.displayName(for: object))
                                        .studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                                    Text(object.dimensions.map { number($0) }.joined(separator: " × ") + " mm")
                                        .studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textTertiary)
                                }
                                Spacer(minLength: 0)
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(StudioColor.textPrimary)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(StudioSpace.x12).frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                            // A selected row that is not an action: neutral, never green.
                            .background(selected ? StudioColor.selectedRow : Color.clear,
                                        in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("project.object.\(object.id)")
                    }
                    }
                    if model.objects.isEmpty {
                        Text("Your objects will appear here.")
                            .studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary).padding(StudioSpace.x16)
                    }
                }
                .padding(StudioSpace.x12)
            }
            Rectangle().fill(StudioColor.divider).frame(height: 0.5)
            Button("Import model", systemImage: "plus", action: requestNavigatorImport)
                .buttonStyle(.studioSecondary)
                .padding(StudioSpace.x16)
                .disabled(model.busy)
                .accessibilityIdentifier("project.import")
        }
        .background(StudioColor.surface)
    }

    #if targetEnvironment(simulator)
    private func presentShellUITestFixture() {
        let environment = ProcessInfo.processInfo.environment
        guard let session = environment["STUDIO_UI_TEST_SESSION"], UUID(uuidString: session) != nil else { return }
        let surfaces = ["camera", "sync", "skip", "drying", "drying-blocked", "remote-pairing", "remote-saved", "remote-recovery"]
        if let surface = environment["STUDIO_UI_TEST_AWAY_SURFACE"], surfaces.contains(surface) { sheet = .awayAudit }
        if let message = environment["STUDIO_UI_TEST_SHELL_ERROR"], !message.isEmpty { model.error = message }
    }
    #endif

    private func announceProjectError() {
        if let text = projectError?.text { StudioAnnouncer.shared.announce(text, important: true) }
    }

    /// The project error for the notice bar: the plain sentence, the engine's own words behind
    /// "Details", and the way out when there is one. Hidden while the print panel is open (it
    /// shows its own errors).
    private var projectError: (text: String, detail: String?, action: StudioNoticeHost.Action?)? {
        guard let message = model.error, sheet != .controller else { return nil }
        let failure = StudioPrintPackageFailurePresentation(message)
        // A slice the nozzle-range check refused: what crossed which line, and the move that clears it.
        guard let reach = model.nozzleReachAdvice else {
            return (failure.message, model.fileFailureDetails ?? failure.technicalDetails, nil)
        }
        let action = reach.button.map { title in
            StudioNoticeHost.Action(title: title, identifier: "studio.error.moveIntoReach") {
                guard !model.busy else { return }
                Task { await model.moveIntoNozzleReach() }
            }
        }
        return (reach.text, failure.message, action)
    }
    /// Device > Calibration > Flow dynamics: the engine builds the calibration
    /// project (it replaces the open project), this iPad slices it, and the
    /// direct-print ledger sends it like any print.
    private var flowDynamicsHost: StudioFlowDynamicsHost {
        StudioFlowDynamicsHost(prepare: { [model, device] plan in
            #if targetEnvironment(simulator)
            // UI tests only: a canned calibration file stands in for the engine step.
            if let fixture = try await StudioFlowDynamicsUITestFixture.prepared(plan) { return fixture }
            #endif
            // The connected printer's preset for the nozzle size being calibrated: the engine builds the test for it.
            guard let printer = StudioFilamentPrinterProfile.resolve(snapshot: device.snapshot, printers: model.catalog.printers,
                                                                     diameter: plan.diameter) else {
                throw StudioFlowDynamicsError.message("Polyform Slicer couldn't match this printer's nozzle to a printer profile.")
            }
            var presets: [String] = []
            for slot in plan.slots {
                guard let preset = await model.flowDynamicsPreset(filamentID: slot.filamentID, settingID: slot.settingID, printer: printer) else {
                    throw StudioFlowDynamicsError.message("Polyform Slicer has no filament profile for \(slot.filamentName) in \(slot.label).")
                }
                presets.append(preset)
            }
            guard let request = StudioFlowDynamicsEngine.request(for: plan, presets: presets, printer: printer) else {
                throw StudioFlowDynamicsError.message("This nozzle can't be calibrated from Polyform Slicer yet.")
            }
            return try await model.prepareFlowDynamicsCalibration(request, plan: plan)
        }, lanPrinter: lanPrinter, projectHasWork: { [model] in model.hasObjects }, blockedElsewhere: { [controller] in
            if let storage = StudioStorageStore.printFromStorageBlocker { return storage }
            return StudioPrintRouteGate.controllerLedgerBlocker(of: controller)
        })
    }

    @ViewBuilder private var devicePage: some View {
        if let spools {
            // The picked printer's loaded spools, for the cells' "≈640 g" where the printer reports nothing.
            // Erased at this seam so the Device screen's type stays shallow (the 124.9 stack rule).
            StudioSpoolAmountsProvider(inventory: spools, printerSHA256: StudioSpoolPlace.printerSHA256(device)) { deviceView.studioErased() }
        } else {
            deviceView.studioErased()
        }
    }
    private var deviceView: some View {
        StudioDeviceView(device: device, controller: controller,
            openPrintConnectionSettings: { printPlateIntent = nil; sheet = .controller },
            backToPrepare: {
                model.workspace = .prepare
            }, filamentChoices: {
                guard let printer = StudioFilamentPrinterProfile.resolve(snapshot: device.snapshot, printers: model.catalog.printers) else { return [] }
                return await model.deviceFilamentChoices(printer: printer, supportsUserPresets: device.snapshot?.supportsUserFilamentPresets == true)
            }, lanPrinter: lanPrinter, flowDynamics: flowDynamicsHost, alerts: alerts, isWorkspaceActive: { model.workspace == .device })
            .printAlertsDeniedNotice(alerts)
            // What the loaded profiles call the filament IDs the printer reports (spool names and makers).
            .environment(\.studioFilamentNames, model.filamentNames)
    }

    /// Files chosen in the picker or dropped. Adding to a project takes
    /// several at once; a 3MF with its own settings asks first when it is the
    /// only file; an SVG alone goes on the selected object (desktop's SVG
    /// tool), else it becomes an object of its own. Opening opens the first
    /// model, then adds the others. A sliced 3MF shows its print (desktop
    /// opens a .gcode.3mf's G-code); the project stays.
    private func importChosen(_ urls: [URL], append: Bool) {
        let skipped = urls.lazy.compactMap(StudioImportFile.problem(with:)).first
        if let skipped, urls.count == 1 { model.error = skipped; return }
        let usable = urls.filter { StudioImportFile.problem(with: $0) == nil }
        let batch = StudioImportFile.group(usable)
        if batch.models.isEmpty {
            if let sliced = batch.slicedProjects.first { Task { if await model.openGcode(sliced).didOpen { showsProjectHome = false } } }
            else if let companion = batch.companions.first {
                model.error = "\u{201C}\(companion.lastPathComponent)\u{201D} belongs to a model. Choose it together with its model file."
            } else if let skipped { model.error = skipped }
            return
        }
        if append, batch.models.count == 1, let first = batch.models.first {
            if StudioImportFile.kind(of: first) == .svg, batch.slicedProjects.isEmpty, let object = model.selectedObject, !model.isMultiSelection {
                model.prepareSVG(first, objectID: object.id); return
            }
            if batch.slicedProjects.isEmpty, StudioImportFile.carriesProjectSettings(first) { pendingProjectImport = first; return }
        }
        Task {
            if !append { guard await settleSettingsDraft() else { return } }
            let outcome = await model.importFiles(usable, append: append)
            if outcome.didOpen { showsProjectHome = false }
            // Said once the others are in: the import's own start clears problems.
            if let skipped, outcome.didOpen, model.error == nil {
                let importAction = model.noticeAction
                model.notice = [model.notice, skipped].compactMap { $0 }.joined(separator: " ")
                model.noticeStays = true
                model.noticeAction = importAction
            }
        }
    }

    private func requestNavigatorImport() {
        let append = model.hasObjects
        guard sheet == .navigator else { requestOpen(append: append); return }
        guard model.initialized, !model.busy, !model.showExporter, !model.isPresentingPackageExport,
              !settingsOpen, !importerOpen, !confirmOpen, pendingNavigatorImport == nil else { return }
        pendingNavigatorImport = StudioNavigatorImportIntent(append: append, revision: model.profileRevision)
        sheet = nil
    }

    private func finishNavigatorImportAfterDismissal() {
        guard let intent = pendingNavigatorImport else { return }
        // Consume once, even if a newer presenter or document change prevents
        // admission. Only the actual sheet dismissal may open the Files picker.
        pendingNavigatorImport = nil
        guard intent.revision == model.profileRevision else {
            model.error = "The project changed. Choose Import model again."
            return
        }
        requestOpen(append: intent.append)
    }

    private func requestOpen(append: Bool) {
        // Adding to a project needs that project to be there; opening a new
        // one doesn't, since its open action queues behind the current work.
        guard !append || (model.initialized && !model.busy) else { return }
        guard !model.showExporter, !model.isPresentingPackageExport,
              sheet == nil, !settingsOpen, !importerOpen, !confirmOpen, model.importQuestion == nil else { return }
        pendingOpenURL = nil
        appendImport = append
        pendingOpenSample = false
        model.volumeFileRequest = nil
        if !append && documentNeedsSaving && !showsProjectHome { confirmOpen = true } else { performPendingOpen() }
    }

    /// A recent project opens like a file from Files; one that is gone says so.
    private func openRecent(_ item: StudioRecentProject) {
        guard let url = model.recent.url(for: item) else {
            model.error = "\u{201C}\(item.name)\u{201D} isn't where it was any more, so it left the Recent list."
            return
        }
        receiveOpenURL(url)
    }

    private var canPresentProjectChange: Bool {
        !model.showExporter && !model.isPresentingPackageExport && sheet == nil &&
        !settingsOpen && !importerOpen && !confirmOpen && model.importQuestion == nil &&
        model.svgRequest == nil && model.textRequest == nil && model.svgEditRequest == nil
    }

    private func receiveOpenURL(_ url: URL) {
        let kind = StudioImportFile.kind(of: url)
        guard url.isFileURL, kind?.isModel == true || kind == .slicedProject else {
            model.error = StudioImportFile.problem(with: url) ?? StudioImportFile.supportedFormats; return
        }
        if !model.initialized { pendingOpenURL = url; return }
        // Files can send the next URL after a new canvas appears but before its
        // document has finished restoring. Recheck ordinary save/panel rules
        // against the settled project when the replacement completes.
        if model.replacingProject { openAfterReplacement = url; return }
        // Panels a page opened (SVG, Text) count too: an import's question
        // can't show over them.
        guard canPresentProjectChange else {
            model.error = "Finish the current task or close the open panel first."; return
        }
        // A sliced project shows its print; the project stays, so nothing to save first.
        if kind == .slicedProject { pendingOpenURL = nil; Task { if await model.openGcode(url).didOpen { showsProjectHome = false } }; return }
        pendingOpenSample = false; pendingOpenURL = url; appendImport = false
        if documentNeedsSaving { confirmOpen = true } else { performPendingOpen() }
    }

    /// After "Save a copy first": open what was chosen once the copy is saved
    /// to Files; a canceled or failed save opens nothing and keeps the project.
    private func finishOpenAfterExport() {
        guard openAfterExport else { return }
        openAfterExport = false
        if !model.changedSinceExport { performPendingOpen() }
        else { pendingOpenURL = nil; pendingOpenSample = false }
    }

    private func performPendingOpen() {
        if pendingNewProject {
            pendingNewProject = false
            Task { guard await settleSettingsDraft() else { return }; await model.newProject(); if model.error == nil { showsProjectHome = false } }
        } else if let url = pendingOpenURL {
            pendingOpenURL = nil
            Task { guard await settleSettingsDraft() else { return }; if await model.open(url: url).didOpen { showsProjectHome = false } }
        } else if pendingOpenSample {
            pendingOpenSample = false
            Task { guard await settleSettingsDraft() else { return }; await model.openSample(); if model.error == nil { showsProjectHome = false } }
        } else {
            importerOpen = true
        }
    }

    /// Keep failed or invalid edits in their project for correction or retry.
    private func settleSettingsDraft() async -> Bool {
        await model.applyPendingSettings()
    }

    private func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...1))) }

    private func featureName(_ role: Int) -> String {
        let names = ["Other", "Inner wall", "Outer wall", "Overhang wall", "Sparse infill", "Internal solid infill",
                     "Vertical shell", "Top surface", "Bottom surface", "Ironing", "Bridge", "Gap infill",
                     "Skirt", "Brim", "Support", "Support interface", "Support transition", "Support ironing",
                     "Prime tower", "Custom", "Flush", "Mixed"]
        return names.indices.contains(role) ? names[role] : "Feature \(role)"
    }
}

/// The workspace switcher. Its Device dot is a plain value from the region
/// above both top-bar layouts (`StudioWorkspaceDeviceStatusRegion`).
struct StudioWorkspaceLiveTabs: View {
    let selection: StudioWorkspace
    let deviceStatus: StudioStatusDot.State?
    /// Identity for the tab bar's test probe only; not observed here.
    let device: StudioDeviceStore
    let select: (StudioWorkspace) -> Void
    let reason: String?
    @Environment(\.studioPrinterFleet) private var fleet

    var body: some View {
        HStack(spacing: 0) {
            StudioWorkspaceTabBar(
                selection: selection,
                tabs: [.init(workspace: .prepare, symbol: "cube"),
                       .init(workspace: .preview, symbol: "square.3.layers.3d"),
                       .init(workspace: .device, symbol: "printer", status: deviceStatus)],
                select: select, reason: reason, observationOwner: device)
            if let fleet, fleet.members.count > 1, !fleet.printers.isEmpty {
                Button { device.showsConnection = true } label: {
                    StudioSymbol("chevron.down", size: 12, weight: .semibold, color: StudioColor.textSecondary)
                        .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget).contentShape(Rectangle())
                }
                .accessibilityLabel("Printers").accessibilityValue(fleet.picked.endpoint?.displayName ?? "")
                .accessibilityIdentifier("workspace.printers")
            }
        }
        .studioChrome()
    }
}

/// The only top-bar chrome that consumes live connection reports, keeping
/// telemetry from rebuilding the workspace and viewport. It works out the
/// Device dot once for both layouts and redraws only when the dot would
/// change, not for each report (a connected printer reports several times a second).
struct StudioWorkspaceDeviceStatusRegion<Content: View>: View {
    let device: StudioDeviceStore
    let controller: StudioControllerStore
    let content: (StudioStatusDot.State?) -> Content
    @StateObject private var signal: StudioWorkspaceDeviceStatusSignal

    init(device: StudioDeviceStore, controller: StudioControllerStore,
         @ViewBuilder content: @escaping (StudioStatusDot.State?) -> Content) {
        self.device = device; self.controller = controller; self.content = content
        _signal = StateObject(wrappedValue: StudioWorkspaceDeviceStatusSignal(device: device, controller: controller))
    }

    var body: some View {
        // Read live, as the tabs did: a redraw from above also shows a status
        // that went stale without a report.
        let status = StudioWorkspaceDeviceStatusSignal.current(device: device, controller: controller)
        content(status)
            .onChange(of: status, initial: true) { _, shown in signal.shown = shown }
            .onChange(of: [ObjectIdentifier(device), ObjectIdentifier(controller)]) { _, _ in
                signal.bind(device: device, controller: controller)
            }
    }
}

/// Redraws its region when a report changes the Device dot from the one
/// drawn. Will-change fires before the new value is stored, often several
/// times for one report: read once, on the next main-actor turn (as
/// StudioSidebarInventorySignal does).
@MainActor final class StudioWorkspaceDeviceStatusSignal: ObservableObject {
    /// The dot the region last drew; recorded by the region, never published.
    var shown: StudioStatusDot.State?
    private var watches: [AnyCancellable] = []
    private weak var device: StudioDeviceStore?
    private weak var controller: StudioControllerStore?
    private var scheduled = false

    init(device: StudioDeviceStore, controller: StudioControllerStore) { bind(device: device, controller: controller) }

    /// The region draws with the new stores before this runs (onChange).
    func bind(device: StudioDeviceStore, controller: StudioControllerStore) {
        guard self.device !== device || self.controller !== controller else { return }
        self.device = device; self.controller = controller
        watches = [device.objectWillChange.sink { [weak self] _ in self?.schedule() },
                   controller.objectWillChange.sink { [weak self] _ in self?.schedule() }]
    }

    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            scheduled = false
            refresh()
        }
    }

    private func refresh() {
        guard let device, let controller, Self.current(device: device, controller: controller) != shown else { return }
        objectWillChange.send()
    }

    /// The connection dot follows the latest status and visible alerts.
    static func current(device: StudioDeviceStore, controller: StudioControllerStore) -> StudioStatusDot.State? {
        let fresh = device.statusIsFresh || controller.statusIsFresh
        guard fresh || device.endpoint != nil else { return nil }
        if device.statusIsFresh, let snapshot = device.snapshot,
           snapshot.state == "PAUSE" || snapshot.hms.contains(where: { !$0.isHiddenFromAlerts }) {
            return .attention
        }
        // Not connected, for whatever reason, is the red dot (the same rule as the Device screen).
        return fresh ? .online : .disconnected
    }
}

/// Pass the current display observation as a value so SwiftUI sees a changed
/// panel input when local reports arrive. A closure alone can compare unchanged.
struct StudioWorkspaceDeviceRegion<Content: View>: View {
    @ObservedObject var device: StudioDeviceStore
    let content: (StudioDevicePresentation.LocalPrinterStatus?) -> Content

    init(device: StudioDeviceStore, @ViewBuilder content: @escaping (StudioDevicePresentation.LocalPrinterStatus?) -> Content) {
        self.device = device
        self.content = content
    }

    var body: some View { content(device.localPrinterStatusForDisplay) }
}

/// The project title menu. Equal state means the same menu: the actions only
/// call into the workspace, whose state they read when tapped.
private struct StudioDocumentTitleMenu: View, Equatable {
    struct State: Equatable {
        let title: String
        let stateText: String
        let needsSaving: Bool
        let busy: Bool
        let hasObjects: Bool
        let canExportSliced: Bool
        let canExportGcode: Bool
        var canExportToolpaths = false
        /// Recent projects, newest first (id and name).
        var recent: [StudioRecentItem] = []
        /// Plain Save can write back to the 3MF the project came from (`StudioModel.canSaveInPlace`).
        var canSaveInPlace = false
        /// Opening the project left notes (`StudioModel.importNotes`): Project notes shows them again.
        var hasImportNotes = false
    }
    struct StudioRecentItem: Equatable, Identifiable { let id: UUID; let name: String }
    struct Actions {
        let open: () -> Void
        var newProject: () -> Void = {}
        var openRecent: (UUID) -> Void = { _ in }
        var clearRecent: () -> Void = {}
        let importModel: () -> Void
        let openSample: () -> Void
        let saveCopy: () -> Void
        var save: () -> Void = {}
        let exportSliced: () -> Void
        let exportGcode: () -> Void
        var exportToolpaths: () -> Void = {}
        var exportSTL: (Bool) -> Void = { _ in }
        let printPlate: () -> Void
        var calibration: () -> Void = {}
        var history: () -> Void = {}
        var openGcode: () -> Void = {}
        var importNotes: () -> Void = {}
    }
    let state: State
    let actions: Actions
    @State private var showsVersion = false

    nonisolated static func == (a: Self, b: Self) -> Bool { a.state == b.state }

    /// The project name's widest run in the capsule; longer names truncate.
    private static let nameWidth: CGFloat = 240

    /// Spoken after "Project menu": the project and whether it is saved.
    static func spokenValue(_ state: State) -> String { state.title + ", " + state.stateText }

    /// The name as shown: no file extension, hyphens or underscores (fix 20).
    private var displayTitle: String { StudioPrintSheet.displayName(state.title) }

    var body: some View {
        Menu {
            // The title and saved state are already on the title button and
            // its spoken value. Keep this menu focused on File actions.
            Section {
                // Desktop's File › New Project: an empty plate, same printer and filaments.
                Button("New project", systemImage: "doc.badge.plus", action: actions.newProject)
                    .accessibilityIdentifier("document.new")
                Button("Open project…", systemImage: "folder", action: actions.open)
                    .accessibilityIdentifier("document.open")
                if !state.recent.isEmpty {
                    Menu("Open recent", systemImage: "clock") {
                        ForEach(state.recent) { item in Button(item.name) { actions.openRecent(item.id) } }
                        Divider()
                        Button("Clear recent", systemImage: "xmark", role: .destructive, action: actions.clearRecent)
                    }
                    .accessibilityIdentifier("document.recent")
                }
                Button("Import model…", systemImage: "plus", action: actions.importModel)
                // Desktop's preview-only G-code: look at a .gcode file's moves.
                Button("Open G-code…", systemImage: "doc.text.magnifyingglass", action: actions.openGcode)
                    .accessibilityIdentifier("document.gcode")
                Button("Open sample project", systemImage: "cube", action: actions.openSample)
                    .accessibilityIdentifier("document.sample")
                // Desktop's Calibration menu: temperature, flow rate, pressure advance, retraction, VFA.
                Button("Calibration…", systemImage: "tuningfork", action: actions.calibration)
                    .accessibilityIdentifier("document.calibration")
            }
            Section {
                // Save writes back to the opened 3MF; without one, Save project copy is the way to Files.
                if state.canSaveInPlace {
                    Button("Save", systemImage: "square.and.arrow.down", action: actions.save)
                        .disabled(!state.needsSaving)
                        .accessibilityIdentifier("document.save")
                }
                Button("Save project copy…", systemImage: state.canSaveInPlace ? "plus.square.on.square" : "square.and.arrow.down",
                       action: actions.saveCopy)
                    .disabled(!state.hasObjects)
                Button("Project history…", systemImage: "clock.arrow.circlepath", action: actions.history)
                    .accessibilityIdentifier("document.history")
                // What opening the project changed or left out (its import notes), shown again.
                if state.hasImportNotes {
                    Button("Project notes", systemImage: "note.text", action: actions.importNotes)
                        .accessibilityIdentifier("document.notes")
                }
                Menu("Export", systemImage: "square.and.arrow.up") {
                    // Desktop's File › Export, in its order.
                    Button("Export all objects as one STL…", systemImage: "cube") { actions.exportSTL(false) }
                        .disabled(!state.hasObjects)
                        .accessibilityIdentifier("document.export-stl")
                    Button("Export all objects as STLs…", systemImage: "square.stack.3d.up") { actions.exportSTL(true) }
                        .disabled(!state.hasObjects)
                        .accessibilityIdentifier("document.export-stls")
                    Button("Export plate sliced file…", systemImage: "shippingbox", action: actions.exportSliced)
                        .disabled(!state.canExportSliced)
                        .accessibilityIdentifier("document.export-sliced-3mf")
                    Button("Export G-code…", systemImage: "doc.plaintext", action: actions.exportGcode)
                        .disabled(!state.canExportGcode)
                        .accessibilityIdentifier("document.export-gcode")
                    // Desktop's Export toolpaths as OBJ: what Preview shows, as a 3D model.
                    Button("Export toolpaths as OBJ…", systemImage: "point.3.connected.trianglepath.dotted", action: actions.exportToolpaths)
                        .disabled(!state.canExportToolpaths)
                        .accessibilityIdentifier("document.export-toolpaths")
                }
                .accessibilityIdentifier("document.export-menu")
            }
            Section {
                Button("Print plate…", systemImage: "printer", action: actions.printPlate)
                    .disabled(!state.canExportSliced)
                    .accessibilityIdentifier("document.print-plate")
            }
            Section {
                Button("About Polyform Slicer", systemImage: "info.circle") { showsVersion = true }
                    .accessibilityIdentifier("app.version")
            }
        } label: {
            // The project capsule (UX #19): the name with a chevron, and an
            // "Edited" chip while the work isn't in Files.
            HStack(spacing: StudioSpace.x8) {
                Text(displayTitle)
                    .studioFont(.body, weight: .semibold)
                    .foregroundStyle(state.busy ? StudioColor.textDisabled : StudioColor.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: Self.nameWidth, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                StudioSymbol("chevron.down", size: 12, relativeTo: .caption, weight: .semibold,
                             color: state.busy ? StudioColor.textDisabled : StudioColor.textSecondary)
                if state.needsSaving { StudioEditedChip() }
            }
            .padding(.horizontal, StudioSpace.x16)
            .frame(minHeight: StudioCanvasInsets.topCapsuleHeight)
            .studioChrome()
            .contentShape(Capsule())
        }
        .menuIndicator(.hidden)
        .hoverEffect(.highlight)
        .help("Project menu")
        .accessibilityLabel("Project menu")
        .accessibilityValue(Self.spokenValue(state))
        .accessibilityIdentifier("document.actions")
        .studioDisabledReason(state.busy ? "Wait for the project to finish opening." : nil)
        .studioAboutNotice(isPresented: $showsVersion)
    }
}

/// A finished operation's result line on the canvas. Routine idle states
/// ("Ready", or a problem the error band already shows) give none.
struct StudioCanvasOutcome: Equatable {
    let text: String
    let tone: StudioInlineStatus.Tone

    init?(status: String) {
        let quiet: Set<String> = ["", "Ready", "Open a project or import a model", "Needs attention", "Loading print profiles…"]
        guard !quiet.contains(status) else { return nil }
        text = status
        // Only real results get the success tick; "Preset not saved",
        // "Preview unavailable" or "It already fits" are information.
        let informational = ["cancel", "not saved", "unavailable", "already", "couldn't", "failed", "nothing"]
        tone = informational.contains { status.localizedCaseInsensitiveContains($0) } ? .info : .success
    }
}

private struct StudioNavigatorImportIntent {
    let append: Bool
    let revision: UInt64
}

private enum StudioSheet: String, Identifiable {
    #if targetEnvironment(simulator)
    case awayAudit
    #endif
    case navigator, inspector, profiles, printers, transform, settings, appSettings, history, controller, bridgePrint, plateSettings, calibration
    var id: String { rawValue }
}

/// The empty canvas: one line of help and the two ways in (spec 2.3.4).
/// Design-system tokens only; the buttons stack at accessibility sizes.
private struct StudioEmptyCanvas: View {
    let busy: Bool
    let open: () -> Void
    let importModel: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let buttons = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: StudioSpace.x12))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x12))
        VStack(spacing: StudioSpace.x16) {
            VStack(spacing: StudioSpace.x8) {
                Text("Start with a model")
                    .studioFont(.tileValue, weight: .semibold)
                    .foregroundStyle(StudioColor.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text("Import a model for this plate or open a 3MF project with its settings.")
                    .studioFont(.body)
                    .foregroundStyle(StudioColor.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            buttons {
                // The one primary (green capsule) and a neutral capsule beside it.
                Button(action: importModel) { Label("Import model", systemImage: "plus") }
                    .buttonStyle(.studioPrimary)
                    .accessibilityHint("Adds geometry to this project.")
                Button(action: open) { Label("Open project", systemImage: "folder") }
                    .buttonStyle(.studioSecondary)
                    .accessibilityHint("Opens a project with its plates and print settings.")
            }
            .disabled(busy)
        }
        .padding(StudioSpace.x24)
        .frame(maxWidth: 800)
    }
}

/// The app-level Esc route for inline confirmations (`StudioConfirmRow`,
/// `StudioDeviceConfirmRow`). A row registers its Cancel while it is on
/// screen; Esc (a scene command, so it works wherever keyboard focus is)
/// cancels the most recently shown one.
@MainActor final class StudioEscapeRoute: ObservableObject {
    static let shared = StudioEscapeRoute()
    private struct Entry { let id: UUID; let cancel: () -> Void }
    @Published private var entries: [Entry] = []

    var isActive: Bool { !entries.isEmpty }

    func register(_ id: UUID, cancel: @escaping () -> Void) {
        entries.removeAll { $0.id == id }
        entries.append(Entry(id: id, cancel: cancel))
    }

    func unregister(_ id: UUID) { entries.removeAll { $0.id == id } }

    func dismissTopmost() {
        guard let last = entries.popLast() else { return }
        last.cancel()
    }
}

private struct StudioEscapeDismissModifier: ViewModifier {
    let cancel: () -> Void
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { StudioEscapeRoute.shared.register(id, cancel: cancel) }
            .onDisappear { StudioEscapeRoute.shared.unregister(id) }
    }
}

extension View {
    /// Esc runs `cancel` while this view is on screen (topmost wins).
    func studioEscapeDismisses(_ cancel: @escaping () -> Void) -> some View {
        modifier(StudioEscapeDismissModifier(cancel: cancel))
    }
}

/// Legacy text guess for which canvas notices clear themselves (a short line
/// without a quoted file name). The canvas now follows `StudioModel.noticeStays`
/// (UX #15); this stays for callers and tests that still ask. It extends the
/// shared notice view (`StudioCanvasToolbar.swift`), so the name has one owner.
extension StudioCanvasNotice {
    static let autoClearLength = 80

    static func autoClears(_ text: String) -> Bool {
        text.count <= autoClearLength && !text.contains("\u{201C}")
    }
}

/// The canvas's clip: its own frame, open at the bottom so the ground and the
/// 3D view reach the screen's edge under the home indicator.
struct StudioCanvasClip: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + 200))
    }
}

/// The top row's three floating groups (Main.dc.html): the first subview on
/// the leading edge, the last on the trailing edge, and the middle one (the
/// workspace switcher) centred on the row, or as close to centre as the
/// other two allow. Its ideal width is the three side by side, so a
/// `ViewThatFits` falls back to two rows when they don't fit.
struct StudioTopBarLayout: Layout {
    var spacing: CGFloat
    var centered = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let height = sizes.map(\.height).max() ?? 0
        let natural = sizes.map(\.width).reduce(0, +) + spacing * CGFloat(max(subviews.count - 1, 0))
        let ideal = centered && sizes.count == 3
            ? sizes[1].width + 2 * (max(sizes[0].width, sizes[2].width) + spacing)
            : natural
        guard let width = proposal.width, width.isFinite else { return CGSize(width: ideal, height: height) }
        return CGSize(width: max(width, ideal), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else {
            var x = bounds.minX
            for subview in subviews {
                let size = subview.sizeThatFits(.unspecified)
                subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            return
        }
        let leading = subviews[0].sizeThatFits(.unspecified)
        let centre = subviews[1].sizeThatFits(.unspecified)
        let trailing = subviews[2].sizeThatFits(.unspecified)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(leading))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(trailing))
        let lowest = bounds.minX + leading.width + spacing
        let highest = bounds.maxX - trailing.width - spacing - centre.width
        let x = min(max(bounds.midX - centre.width / 2, lowest), max(lowest, highest))
        subviews[1].place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(centre))
    }
}
