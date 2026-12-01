import SwiftUI
import Combine

enum StudioBuildInfo {
    static var label: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "StudioReleaseVersion") as? String ?? "Development"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "PolyformSlicer \(version) · Build \(build)"
    }
}

@main @MainActor struct StudioApp: App {
    @UIApplicationDelegateAdaptor(StudioAppDelegate.self) private var appDelegate
    @StateObject private var runtime = StudioApplicationRuntime()
    @Environment(\.scenePhase) private var scenePhase

    // Hosted unit tests create and await their own models. Starting another
    // workspace here leaves profile loading in flight when XCTest calls exit.
    // The UI-test app runs separately and does not load the XCTest runtime.
    // Do not use STUDIO_UI_TEST_SESSION: our runner also gives it to unit tests.
    static let isHostedUnitTest = NSClassFromString("XCTestCase") != nil

    var body: some Scene {
        WindowGroup {
            if let workspace = runtime.workspace {
                if let model = workspace.model {
                    StudioWorkspaceView(model: model, device: workspace.device, fleet: workspace.fleet,
                                        controller: workspace.controller, homeController: workspace.homeController,
                                        alerts: workspace.alerts, spools: workspace.spools, spoolLedger: workspace.spoolLedger,
                                        scenePhase: scenePhase)
                } else {
                    // The iPhone: the printer app, with no project model and so no slicer engine.
                    StudioPhoneRoot(device: workspace.device, fleet: workspace.fleet, controller: workspace.controller,
                                    homeController: workspace.homeController, alerts: workspace.alerts,
                                    spools: workspace.spools, spoolLedger: workspace.spoolLedger, scenePhase: scenePhase)
                }
            } else {
                Color.clear
            }
        }
        .commands { StudioDocumentCommands() }
    }
}

@MainActor private final class StudioApplicationRuntime: ObservableObject {
    // App-owned and lazy: one bound runtime across view rebuilds and windows.
    // Unit tests never construct connection stores, alerts or a root model.
    let workspace: StudioWorkspaceRuntime? = StudioApp.isHostedUnitTest ? nil : StudioWorkspaceRuntime(kind: StudioPhoneLaunch.current)
}

@MainActor private struct StudioWorkspaceRuntime {
    /// The project and its slicer engine: the iPad only. Nil on an iPhone (StudioPhoneLaunch).
    let model: StudioModel?
    /// The first printer: the one the Mac companion serves.
    let device: StudioDeviceStore
    /// Every printer, each with its own connection.
    let fleet: StudioPrinterFleet
    let controller: StudioControllerStore
    /// What a further printer's screens get instead of the Mac companion: no computer.
    let homeController: StudioControllerStore
    let alerts: StudioPrintAlerts
    /// The local spool inventory, and the ledger that follows every printer's reports for it.
    let spools: StudioSpoolInventory
    let spoolLedger: StudioSpoolLedger

    init(kind: StudioPhoneLaunch.Kind) {
        let slicer = StudioPhoneLaunch.createsSlicer(kind)
        // "this iPhone" / "this iPad" in messages, from here on.
        StudioDeviceWord.settle()
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        let session: UUID?
        switch StudioUISessionAdmission.decide(environment: environment) {
        case .ordinary: session = nil
        case let .fixture(value): session = value
        case .rejected: fatalError("Invalid UI test session configuration")
        }
        #else
        let session = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:))
        #endif
        // Decode the large bundled tables off the main thread now, instead of
        // on first use: the sidebar's settings layout (730 KB), the printer
        // error dictionary (1.3 MB, first Device visit) and the nozzle rules.
        // The iPhone has no slicer: only the printer's error dictionary is warmed there.
        let warmsSlicerTables = StudioPhoneLaunch.warmsSlicerTables(kind)
        Task.detached(priority: .utility) {
            if warmsSlicerTables { _ = StudioDesktopSettingsLayout.bundled }
            _ = StudioHMSDictionary.bundled
            if warmsSlicerTables { _ = StudioNozzleGrouping.Rules.bundled }
        }
        #if targetEnvironment(simulator)
        if session != nil, let value = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_APPEARANCE"],
           StudioAppearance(rawValue: value) != nil {
            UserDefaults.standard.set(value, forKey: StudioAppearance.storageKey)
        }
        #endif
        let isolatedRoot = session.map { session in
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("StudioUITests", isDirectory: true)
                .appendingPathComponent(session.uuidString, isDirectory: true)
        }
        #if targetEnvironment(simulator)
        // Project fixtures belong to the slicer; the iPhone app opens no project.
        if slicer, environment["STUDIO_UI_TEST_RECENT_FILES"] == "1" {
            guard let session, let isolatedRoot else { fatalError("Invalid Recent UI fixture session") }
            do { try StudioRecentUIFixture.seed(root: isolatedRoot, session: session, environment: environment) }
            catch { fatalError("Could not prepare isolated Recent UI fixture") }
        }
        if slicer, environment["STUDIO_UI_TEST_HISTORY_PROJECTS"] == "1" {
            guard let session, let isolatedRoot else { fatalError("Invalid history UI fixture session") }
            do { try StudioHistoryUIFixture.seed(root: isolatedRoot, session: session, environment: environment) }
            catch { fatalError("Could not prepare isolated history UI fixture") }
        }
        if slicer, let isolatedRoot { StudioDataUIFixture.shared.seedProjects(root: isolatedRoot) }
        #endif
        // The project model owns the slicer bridge (and through it the engine): iPad only.
        let model = slicer ? StudioModel(storageRoot: isolatedRoot) : nil
        self.model = model
        if !slicer { StudioPhoneLaunch.log.notice("iPhone: printer app only; the slicer engine is not created") }
        let modelHistory = session.map { StudioModelRestrictionHistory.fixture(session: $0) } ?? .shared
        #if targetEnvironment(simulator)
        let receivedSetup = StudioPhoneReceivedSetupFixture.makeIfRequested(session: session, modelHistory: modelHistory)
        let device = receivedSetup?.device ?? StudioDeviceStore.application(testSession: session, modelHistory: modelHistory)
        #else
        let device = StudioDeviceStore.application(testSession: session, modelHistory: modelHistory)
        #endif
        // Print alerts follow the printer's reports; a tapped alert opens Device.
        let alerts = StudioPrintAlerts()
        alerts.bind(device)
        alerts.openDevice = { [weak model] in model?.workspace = .device }
        self.alerts = alerts
        #if targetEnvironment(simulator)
        let controller = receivedSetup?.controller ?? StudioControllerStore.application(testSession: session, modelHistory: modelHistory)
        #else
        let controller = StudioControllerStore.application(testSession: session, modelHistory: modelHistory)
        #endif
        if session == nil { alerts.bindRemote(controller) }
        controller.bindPrinterMonitoring(serial: device.endpoint?.serial)
        self.device = device
        self.controller = controller
        homeController = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: StudioControllerMemoryPersistence())
        #if targetEnvironment(simulator)
        let roster: any StudioPrinterRosterStore = session == nil ? StudioPrinterRosterFile() : StudioPrinterRosterMemory(StudioDeviceUIFixture.additionalRoster())
        #else
        let roster: any StudioPrinterRosterStore = StudioPrinterRosterFile()
        #endif
        let fleet = StudioPrinterFleet(first: device, roster: roster) { endpoints, id in
            StudioDeviceStore.additional(endpoints: endpoints, id: id, testSession: session, modelHistory: modelHistory)
        }
        fleet.firstController = controller; fleet.homeController = homeController
        alerts.bindOthers(fleet.members.map(\.store))
        self.fleet = fleet
        #if targetEnvironment(simulator)
        if session != nil { StudioSpoolUIFixture.seed(environment: environment) }
        #endif
        let spools = StudioSpoolInventory.application()
        let spoolLedger = StudioSpoolLedger(inventory: spools)
        spoolLedger.names = { [weak model] in model?.filamentNames ?? StudioFilamentNames() }
        spoolLedger.bind(fleet.members.map(\.store))
        self.spools = spools
        self.spoolLedger = spoolLedger
    }
}

@MainActor private struct StudioWorkspaceView: View {
    @ObservedObject var model: StudioModel
    /// The first printer. The Mac companion's link follows it, whichever printer is picked.
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var fleet: StudioPrinterFleet
    @ObservedObject var controller: StudioControllerStore
    let homeController: StudioControllerStore
    @ObservedObject var alerts: StudioPrintAlerts
    let spools: StudioSpoolInventory
    let spoolLedger: StudioSpoolLedger
    let scenePhase: ScenePhase
    @AppStorage(StudioAppearance.storageKey) private var appearance = StudioAppearance.dark.rawValue

    var body: some View {
        // Design gallery for UI tests and audits: launch with `-StudioDesignGallery YES`.
        if StudioDesignGallery.isRequested { StudioDesignGallery() } else {
        // The picked printer is what every screen shows and acts on. A further
        // printer has no computer: its screens behave as a printer on this Wi-Fi.
        StudioWorkspaceRoot(model: model, device: fleet.picked,
                            controller: fleet.pickedMember.first ? controller : homeController, alerts: alerts)
            .equatable()
            .environment(\.studioPrinterFleet, fleet)
            .environment(\.studioSpools, spools)
            .environment(\.studioSpoolLedger, spoolLedger)
            .onChange(of: fleet.members.map(\.id)) { _, _ in
                alerts.bindOthers(fleet.members.map(\.store)); spoolLedger.bind(fleet.members.map(\.store))
            }
            // The on-screen keyboard floats over the workspace instead of shrinking it,
            // so the canvas chrome and Preview framing don't jump while typing.
            .ignoresSafeArea(.keyboard, edges: .bottom)
            // Keep the familiar default; the owner can follow iPad appearance or choose either mode.
            .preferredColorScheme(StudioAppearance(rawValue: appearance)?.colorScheme)
            .onChange(of: device.endpoint?.serial) { _, serial in controller.bindPrinterMonitoring(serial: serial) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                fleet.each { $0.protectedDataDidBecomeAvailable() }
            }
            .task(id: scenePhase) {
                if scenePhase == .active {
                    fleet.each { $0.enteredForeground() }
                    // Presets copied in through Files while Studio was away.
                    await model.reloadUserPresetsIfChanged()
                }
            }
            .task(id: scenePhase == .active ? controller.connectionObservationID : nil) {
                if scenePhase == .active { await controller.maintainConnection() }
            }
            // The Mac's link is restored in the background once the printer is connected.
            .task(id: StudioMacLinkRestoreKey(active: scenePhase == .active, printerConnected: device.phase == .connected,
                                              paired: controller.configuration != nil,
                                              hasIntent: controller.connectionObservationID != nil, phase: controller.phase,
                                              recovery: controller.connectionRecovery,
                                              blocked: controller.setupRecoveryRequired || device.setupRecoveryRequired)) {
                guard scenePhase == .active, StudioPrinterConnectionAction.restoresMacLinkInThisProcess,
                      StudioPrinterConnectionAction.restoresMacLink(printerConnected: device.phase == .connected,
                          macPaired: controller.configuration != nil, macHasIntent: controller.connectionObservationID != nil,
                          macPhase: controller.phase, macRecovery: controller.connectionRecovery,
                          blocked: controller.setupRecoveryRequired || device.setupRecoveryRequired) else { return }
                controller.bindPrinterMonitoring(serial: device.endpoint?.serial)
                guard controller.printerIdentityMatchesMonitoring != false else { return }
                await controller.reconnectSavedConnection()
            }
            .task(id: scenePhase == .active ? controller.jobObservationID : nil) {
                if scenePhase == .active { await controller.observeExistingJob() }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                // Keep the screen awake while Studio is in front, like a
                // print monitor: a locked iPad can't be driven or watched.
                UIApplication.shared.isIdleTimerDisabled = phase == .active
                if phase != .active { controller.suspendJobObservation(); controller.suspendConnectionObservation() }
                // With print alerts on, the printer connection closes after a short grace.
                // A print being sent keeps it until the send is through (UX #20).
                if phase == .background {
                    fleet.each { $0.sceneEnteredBackground() }
                    model.enteredBackground(); controller.enteredBackground()
                    alerts.leaveScreen { StudioPrintSendActivity.shared.closeWhenIdle { fleet.each { $0.enteredBackground() } } }
                } else if phase == .active {
                    StudioPrintSendActivity.shared.returnedToScreen()
                    alerts.returnToScreen(); fleet.each { $0.enteredForeground() }
                }
            }
        }
    }
}

/// Equal when the same commands are available: the closures only call into
/// the workspace. Without this every workspace redraw looked like a new
/// value and rebuilt the menu bar commands, which can drop a tap on an
/// opening menu.
struct StudioDocumentActions: Equatable {
    var open: (() -> Void)?
    var save: (() -> Void)?
    var prepare: (() -> Void)?
    var preview: (() -> Void)?
    var device: (() -> Void)?
    /// ⌘, opens App Settings.
    var appSettings: (() -> Void)?
    /// Esc: dismisses the topmost inline confirmation (`StudioEscapeRoute`).
    var dismissConfirmation: (() -> Void)?
    // File
    var importModel: (() -> Void)?
    var exportSliced: (() -> Void)?
    var slice: (() -> Void)?
    var sliceAll: (() -> Void)?
    /// Opens the Print review sheet; it never prints by itself.
    var printPlate: (() -> Void)?
    // Edit: Prepare only, never on Device (they would change the hidden project).
    var undo: (() -> Void)?
    var redo: (() -> Void)?
    var undoTitle = "Undo"
    var redoTitle = "Redo"
    /// Esc with no confirmation showing: deselects the part.
    var deselect: (() -> Void)?
    /// Select All (⌘A): every object on the canvas.
    var selectAll: (() -> Void)?
    /// Paint mode with this kind on the selected object (L, N, P).
    var paint: ((StudioPaintKind) -> Void)?
    // Object
    var clone: (() -> Void)?
    var deleteObject: (() -> Void)?
    var orient: (() -> Void)?
    var orientTitle = "Auto orient"
    var arrange: (() -> Void)?
    /// Sets the selected part's filament (1-based); `filamentCount` slots exist.
    var filament: ((Int) -> Void)?
    var filamentCount = 0
    // View
    var camera: ((StudioCameraAction) -> Void)?
    var fitTitle = "Fit all"
    /// Esc's menu title: "Deselect", or "Leave Move" while a tool is on.
    var escapeTitle = "Deselect"
    /// Turns a canvas tool on or off (M, R, S, F); `activeMode` is the one on.
    var toggleMode: ((StudioCanvasMode) -> Void)?
    var activeMode: StudioCanvasMode = .select

    static func == (a: Self, b: Self) -> Bool {
        func same(_ x: Any?, _ y: Any?) -> Bool { (x == nil) == (y == nil) }
        return same(a.open, b.open) && same(a.save, b.save) && same(a.prepare, b.prepare) && same(a.preview, b.preview)
            && same(a.device, b.device) && same(a.appSettings, b.appSettings) && same(a.dismissConfirmation, b.dismissConfirmation)
            && same(a.importModel, b.importModel) && same(a.exportSliced, b.exportSliced) && same(a.slice, b.slice)
            && same(a.sliceAll, b.sliceAll) && same(a.printPlate, b.printPlate) && same(a.undo, b.undo) && same(a.redo, b.redo)
            && a.undoTitle == b.undoTitle && a.redoTitle == b.redoTitle && same(a.deselect, b.deselect) && same(a.selectAll, b.selectAll) && same(a.paint, b.paint)
            && same(a.clone, b.clone) && same(a.deleteObject, b.deleteObject) && same(a.orient, b.orient)
            && a.orientTitle == b.orientTitle && same(a.arrange, b.arrange) && same(a.filament, b.filament)
            && a.filamentCount == b.filamentCount && same(a.camera, b.camera) && a.fitTitle == b.fitTitle
            && a.escapeTitle == b.escapeTitle && same(a.toggleMode, b.toggleMode) && a.activeMode == b.activeMode
    }
}

private struct StudioDocumentActionsKey: FocusedValueKey {
    typealias Value = StudioDocumentActions
}

/// The Device page's tabs for the Printer menu (⌥⌘1…).
struct StudioDevicePageActions: Equatable {
    struct Page: Equatable { let value: String; let title: String }
    var pages: [Page]
    var select: (String) -> Void

    static func == (a: Self, b: Self) -> Bool { a.pages == b.pages }
}

private struct StudioDevicePageActionsKey: FocusedValueKey {
    typealias Value = StudioDevicePageActions
}

extension FocusedValues {
    var studioDocumentActions: StudioDocumentActions? {
        get { self[StudioDocumentActionsKey.self] }
        set { self[StudioDocumentActionsKey.self] = newValue }
    }
    var studioDevicePages: StudioDevicePageActions? {
        get { self[StudioDevicePageActionsKey.self] }
        set { self[StudioDevicePageActionsKey.self] = newValue }
    }
}

/// Whether a text field or text view is being typed in, app-wide. Menu
/// shortcuts that act on the project pause meanwhile, so a key typed into a
/// field (Delete, a digit, ⌘Z) never edits the model behind it.
@MainActor final class StudioTextEditingMonitor: @MainActor ObservableObject {
    static let shared = StudioTextEditingMonitor()
    let objectWillChange = ObservableObjectPublisher()
    // Shortcut admission reads the current native state, even before the
    // deferred menu refresh. UIKit can end editing while SwiftUI dismantles a
    // field; publishing synchronously there invalidates a view mid-update.
    var isEditing: Bool { !editors.isEmpty }
    /// The fields typing now (one at a time in practice; a set never drifts).
    private var editors = Set<ObjectIdentifier>()
    private var menuRefreshPending = false
    private var lastPresentedEditing = false
    private var observers: [NSObjectProtocol] = []

    init(center: NotificationCenter = .default) {
        let names: [(Notification.Name, Bool)] = [
            (UITextField.textDidBeginEditingNotification, true), (UITextView.textDidBeginEditingNotification, true),
            (UITextField.textDidEndEditingNotification, false), (UITextView.textDidEndEditingNotification, false)]
        for (name, begins) in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let editor = note.object.map { ObjectIdentifier($0 as AnyObject) }
                MainActor.assumeIsolated { self?.changed(editor, begins: begins) }
            })
        }
    }

    func changed(_ editor: ObjectIdentifier?, begins: Bool) {
        guard let editor else { return }
        let wasEditing = isEditing
        if begins { editors.insert(editor) } else { editors.remove(editor) }
        guard wasEditing != isEditing, !menuRefreshPending else { return }
        menuRefreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.menuRefreshPending = false
            guard self.lastPresentedEditing != self.isEditing else { return }
            self.lastPresentedEditing = self.isEditing
            self.objectWillChange.send()
        }
    }

    /// An enabled menu can outlive the view pass that created it. Recheck at
    /// invocation so the deferred presentation never opens a shortcut gap.
    func projectAction(_ action: (() -> Void)?) -> (() -> Void)? {
        guard !isEditing, let action else { return nil }
        return { [weak self] in
            guard let self, !self.isEditing else { return }
            action()
        }
    }

    func projectAction<Input>(_ action: ((Input) -> Void)?) -> ((Input) -> Void)? {
        guard !isEditing, let action else { return nil }
        return { [weak self] input in
            guard let self, !self.isEditing else { return }
            action(input)
        }
    }
}

private struct StudioDocumentCommands: Commands {
    @FocusedValue(\.studioDocumentActions) private var actions
    @FocusedValue(\.studioDevicePages) private var devicePages
    @ObservedObject private var typing = StudioTextEditingMonitor.shared

    /// Project shortcuts never fire while a text field is being typed in.
    private func ready(_ action: (() -> Void)?) -> (() -> Void)? { typing.projectAction(action) }
    private func ready<Input>(_ action: ((Input) -> Void)?) -> ((Input) -> Void)? { typing.projectAction(action) }

    var body: some Commands {
        // Beside Save: the system's New/Open group goes with the document types.
        CommandGroup(before: .saveItem) {
            Button("Open project…") { actions?.open?() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(actions?.open == nil)
            Button("Import model…") { ready(actions?.importModel)?() }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(ready(actions?.importModel) == nil)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { actions?.appSettings?() }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(actions?.appSettings == nil)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save project copy…") { actions?.save?() }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(actions?.save == nil)
            Button("Export plate sliced file…") { ready(actions?.exportSliced)?() }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(ready(actions?.exportSliced) == nil)
        }
        CommandGroup(replacing: .printItem) {
            Button("Slice plate") { ready(actions?.slice)?() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(ready(actions?.slice) == nil)
            Button("Slice all plates") { ready(actions?.sliceAll)?() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(ready(actions?.sliceAll) == nil)
            Button("Print plate…") { ready(actions?.printPlate)?() }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(ready(actions?.printPlate) == nil)
        }
        // The project's own history ("Undo Delete Cube"), Prepare only.
        CommandGroup(replacing: .undoRedo) {
            Button(actions?.undoTitle ?? "Undo") { ready(actions?.undo)?() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(ready(actions?.undo) == nil)
            Button(actions?.redoTitle ?? "Redo") { ready(actions?.redo)?() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(ready(actions?.redo) == nil)
            // Esc: cancels the topmost inline confirmation (Stop, Home…) from
            // wherever keyboard focus is; with none showing it deselects the part.
            let dismiss = actions?.dismissConfirmation
            Button(dismiss != nil ? "Cancel" : (actions?.escapeTitle ?? "Deselect")) { (dismiss ?? ready(actions?.deselect))?() }
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(dismiss == nil && ready(actions?.deselect) == nil)
        }
        CommandGroup(after: .toolbar) {
            Button("Prepare") { actions?.prepare?() }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(actions?.prepare == nil)
            Button("Preview") { actions?.preview?() }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(actions?.preview == nil)
            Button("Device") { actions?.device?() }
                .keyboardShortcut("3", modifiers: .command)
                .disabled(actions?.device == nil)
            Divider()
            let camera = ready(actions?.camera)
            Button(actions?.fitTitle ?? "Fit all") { camera?(.fit) }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(camera == nil)
            Button("Zoom in") { camera?(.zoomIn) }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(camera == nil)
            Button("Zoom out") { camera?(.zoomOut) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(camera == nil)
            Button("Isometric view") { camera?(.isometric) }.disabled(camera == nil)
            Button("Top view") { camera?(.top) }.disabled(camera == nil)
            Button("Front view") { camera?(.front) }.disabled(camera == nil)
        }
        CommandMenu("Object") {
            let toggleMode = ready(actions?.toggleMode)
            ForEach(StudioCanvasMode.tools, id: \.self) { mode in
                Toggle(mode.title, isOn: Binding(get: { actions?.activeMode == mode }, set: { _ in toggleMode?(mode) }))
                    .keyboardShortcut(mode.shortcut.map { KeyboardShortcut(KeyEquivalent($0), modifiers: []) })
                    .disabled(toggleMode == nil)
            }
            Divider()
            // No ⌘A here: the system's Edit › Select All owns it, and the
            // canvas answers it (StudioViewportHost.selectAll). A second ⌘A in
            // the menu bar broke the menu's other shortcuts (⌘D).
            Button("Select All Objects") { ready(actions?.selectAll)?() }
                .disabled(ready(actions?.selectAll) == nil)
            // Desktop's painting keys.
            let paint = ready(actions?.paint)
            Button("Paint Supports") { paint?(.supports) }.keyboardShortcut("l", modifiers: []).disabled(paint == nil)
            Button("Paint Color") { paint?(.colour) }.keyboardShortcut("n", modifiers: []).disabled(paint == nil)
            Button("Paint Seam") { paint?(.seam) }.keyboardShortcut("p", modifiers: []).disabled(paint == nil)
            Button("Paint Fuzzy Skin") { paint?(.fuzzy) }.disabled(paint == nil)
            Button("Clone") { ready(actions?.clone)?() }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(ready(actions?.clone) == nil)
            // ⌘⌫ works wherever focus is; a plain ⌫ also works while the canvas has the keyboard.
            Button("Delete") { ready(actions?.deleteObject)?() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(ready(actions?.deleteObject) == nil)
            Divider()
            Button(actions?.orientTitle ?? "Auto orient") { ready(actions?.orient)?() }
                .disabled(ready(actions?.orient) == nil)
            Button("Arrange all plates") { ready(actions?.arrange)?() }
                .disabled(ready(actions?.arrange) == nil)
            Divider()
            let filament = ready(actions?.filament)
            Menu("Filament") {
                ForEach(1...9, id: \.self) { slot in
                    Button("Filament \(slot)") { filament?(slot) }
                        .keyboardShortcut(KeyEquivalent(Character(String(slot))), modifiers: [])
                        .disabled(filament == nil || slot > (actions?.filamentCount ?? 0))
                }
            }
        }
        CommandMenu("Printer") {
            let pages = devicePages?.pages ?? []
            ForEach(Array(pages.prefix(9).enumerated()), id: \.element.value) { index, page in
                Button(page.title) { ready(devicePages?.select)?(page.value) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .option])
                    .disabled(typing.isEditing)
            }
            if pages.isEmpty {
                Button("Open the Device page first") {}.disabled(true)
            }
        }
    }
}

/// Esc from a hardware keyboard, besides the Edit menu's Esc command and the
/// canvas's Esc key command: a raw press no key command took is caught here,
/// at the end of the responder chain, and on the canvas (StudioViewportHost).
/// Either posts this; StudioView.handleEscape acts once. (XCTest's synthetic
/// Esc reaches no layer of the app on the iPadOS 27 simulator, 2026-10-21, so
/// Esc is checked on the iPad with a keyboard.)
extension Notification.Name {
    static let studioEscapePressed = Notification.Name("StudioEscapePressed")
}

final class StudioAppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        NotificationCenter.default.post(name: .studioPushToken, object: deviceToken.map { String(format: "%02x", $0) }.joined())
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NotificationCenter.default.post(name: .studioPushRegistrationFailed, object: nil)
    }
    /// The document types (Open in Studio from Files and Safari) add the
    /// system's File ▸ Open…, which would take Studio's own Open project….
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        builder.remove(menu: .open)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.key?.keyCode == .keyboardEscape && $0.key?.modifierFlags.isDisjoint(with: [.command, .control, .alternate]) == true }) {
            NotificationCenter.default.post(name: .studioEscapePressed, object: nil)
            return
        }
        super.pressesBegan(presses, with: event)
    }
}

extension Notification.Name {
    static let studioPushToken = Notification.Name("StudioPushToken")
    static let studioPushRegistrationFailed = Notification.Name("StudioPushRegistrationFailed")
}

/// Everything the background restore of the Mac's link depends on: it is looked at again
/// whenever one of these changes.
struct StudioMacLinkRestoreKey: Equatable {
    let active: Bool, printerConnected: Bool, paired: Bool, hasIntent: Bool
    let phase: StudioControllerStore.Phase
    let recovery: StudioControllerStore.ConnectionRecovery
    let blocked: Bool
}
