import SwiftUI
import UIKit
import Network
import UserNotifications

enum StudioPhoneTab: String, Hashable, CaseIterable {
    case printer, files, tools
}

/// Receiving a document never imports it into phone storage or starts the
/// slicer. Inspect only the file extension to explain the iPad workflow.
enum StudioPhoneFileHandoff: String, Identifiable {
    case project, preview
    var id: Self { self }

    init?(url: URL) {
        guard url.isFileURL, let kind = StudioImportFile.kind(of: url) else { return nil }
        if kind == .slicedProject || kind == .gcode { self = .preview }
        else if kind.isModel { self = .project }
        else { return nil }
    }

    var guidance: String {
        switch self {
        case .project: return "On iPad, open Projects, tap Import Project and choose the model in Files. Your original file is unchanged."
        case .preview: return "On iPad, open a project and choose Open G-code from the project menu. Select this file to preview the toolpaths. Your original file is unchanged."
        }
    }
}

/// The picked tab, as a reference: closures handed to the printer screen (is it showing?
/// open Files) read the current tab, not the one from when they were made.
@MainActor final class StudioPhoneTabs: ObservableObject {
    @Published var tab: StudioPhoneTab = .printer
    @Published var requestedFilesTab: StudioStorageStore.Tab?

    /// A disappearing printer screen must not stay active merely because the next
    /// printer is shown in the same tab. Camera stays open; read the tab and selection live.
    func printerWorkspaceActivity(for memberID: UUID, in fleet: StudioPrinterFleet) -> () -> Bool {
        { [self, fleet] in
            tab == .printer && fleet.pickedMember.id == memberID
        }
    }
}

/// The iPhone app uses the same printer stores and commands as the iPad's Device screen.
struct StudioPhoneRoot: View {
    /// The first printer: the Mac companion's link follows it, whichever printer is picked.
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var fleet: StudioPrinterFleet
    @ObservedObject var controller: StudioControllerStore
    let homeController: StudioControllerStore
    @ObservedObject var alerts: StudioPrintAlerts
    let spools: StudioSpoolInventory
    let spoolLedger: StudioSpoolLedger
    let scenePhase: ScenePhase
    @StateObject private var tabs = StudioPhoneTabs()
    @State private var showsUnavailablePrinter = false
    @State private var fileHandoff: StudioPhoneFileHandoff?
    @AppStorage(StudioAppearance.storageKey) private var appearance = StudioAppearance.dark.rawValue

    var body: some View {
        TabView(selection: $tabs.tab) {
            // Pending controls, file actions and calibration history belong to one printer.
            Tab("Printer", systemImage: "display", value: StudioPhoneTab.printer) {
                StudioPhonePrinterTab(fleet: fleet, controller: controller, homeController: homeController,
                                      alerts: alerts, spools: spools, tabs: tabs)
                    .id(fleet.pickedMember.id)
            }
            Tab("Files", systemImage: "folder", value: StudioPhoneTab.files) {
                StudioPhoneFilesTab(fleet: fleet, controller: controller, homeController: homeController, tabs: tabs)
                    .id(fleet.pickedMember.id)
            }
            Tab("Tools", systemImage: "slider.horizontal.3", value: StudioPhoneTab.tools) {
                NavigationStack {
                    StudioPhoneSettingsPage(fleet: fleet, device: device, controller: controller,
                                            spools: spools, alerts: alerts, tabs: tabs)
                }
            }
        }
        .tint(StudioColor.accentText)
        .printAlertsDeniedNotice(alerts)
        .modifier(StudioUsageInvitation(
            ready: tabs.tab == .printer && fileHandoff == nil && !showsUnavailablePrinter))
        .environment(\.studioPrinterFleet, fleet)
        .environment(\.studioSpools, spools)
        .environment(\.studioSpoolLedger, spoolLedger)
        .preferredColorScheme(StudioAppearance(rawValue: appearance)?.colorScheme)
        #if targetEnvironment(simulator)
        .overlay(alignment: .bottomLeading) { StudioSavedConnectionUITestFixture.phase3Diagnostics }
        .overlay(alignment: .topLeading) {
            StudioPhoneEngineEvidence()
            if let name = StudioDeviceUIFixture.activeName, ["phone-awaiting-report", StudioDeviceUIFixture.phoneAlertAck].contains(name) {
                StudioPhoneConnectionEvidence(device: fleet.picked,
                    evidence: StudioDeviceUIFixture.phoneTransportEvidence)
            }
        }
        #endif
        .onChange(of: alerts.deviceRequests, initial: true) {
            guard let destination = alerts.consumePhoneDestination() else { return }
            guard let target = destination.memberID(in: fleet) else {
                showsUnavailablePrinter = true
                return
            }
            fleet.pick(target)
            tabs.tab = .printer
        }
        .onOpenURL { url in
            if let document = StudioPhoneFileHandoff(url: url) { fileHandoff = document }
        }
        .alert(item: $fileHandoff) { document in
            Alert(title: Text("Open this file on iPad"), message: Text(document.guidance), dismissButton: .default(Text("OK")))
        }
        .alert("Printer unavailable", isPresented: $showsUnavailablePrinter) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The printer for this notification is no longer available.")
        }
        .modifier(StudioPhoneLifecycle(device: device, fleet: fleet, controller: controller, alerts: alerts,
                                       spoolLedger: spoolLedger, homeController: homeController, scenePhase: scenePhase))
    }
}

/// The printer connections follow the app's life exactly as on the iPad (StudioWorkspaceView),
/// without the project's own steps (there is no project on an iPhone).
private struct StudioPhoneLifecycle: ViewModifier {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var fleet: StudioPrinterFleet
    @ObservedObject var controller: StudioControllerStore
    let alerts: StudioPrintAlerts
    let spoolLedger: StudioSpoolLedger
    let homeController: StudioControllerStore
    let scenePhase: ScenePhase
    @StateObject private var connectionAuthority = StudioPhoneConnectionAuthority()
    @State private var observedFirstForeground = false
    @State private var returnedFromBackground = false

    private func bindConnectionAuthority() {
        fleet.recoveryPrinter = connectionAuthority.lanPrinter
        connectionAuthority.bind(fleet.members.map { member in
            (device: member.store, controller: fleet.controller(for: member) ?? homeController)
        })
    }

    func body(content: Content) -> some View {
        content
            .onAppear { bindConnectionAuthority() }
            .onDisappear { connectionAuthority.stop() }
            .onChange(of: fleet.members.flatMap { member in
                [ObjectIdentifier(member.store), ObjectIdentifier(fleet.controller(for: member) ?? homeController)]
            }) { _, _ in
                bindConnectionAuthority()
                alerts.bindOthers(fleet.members.map(\.store)); spoolLedger.bind(fleet.members.map(\.store))
            }
            .onChange(of: device.endpoint?.serial) { _, serial in controller.bindPrinterMonitoring(serial: serial) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                fleet.each { $0.protectedDataDidBecomeAvailable() }
            }
            .task(id: scenePhase == .active) {
                guard scenePhase == .active,
                      ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] == nil else { return }
                await observeRouteChanges()
            }
            .task(id: scenePhase == .active ? controller.connectionObservationID : nil) {
                if scenePhase == .active { await controller.maintainConnection() }
            }
            .onChange(of: scenePhase == .active && controller.canStartPairedMonitoring && !device.setupRecoveryRequired,
                      initial: true) { _, shouldStart in
                if shouldStart && StudioPrinterConnectionAction.restoresMacLinkInThisProcess {
                    controller.startPairedMonitoring()
                }
            }
            .task(id: scenePhase == .active ? controller.jobObservationID : nil) {
                if scenePhase == .active { await controller.observeExistingJob() }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                fleet.setReportingActive(phase == .active)
                // A print monitor: the screen stays awake while Studio is in front.
                UIApplication.shared.isIdleTimerDisabled = phase == .active
                if phase != .active { controller.suspendJobObservation(); controller.suspendConnectionObservation() }
                if phase == .background {
                    returnedFromBackground = true
                    fleet.each { $0.sceneEnteredBackground() }
                    controller.enteredBackground()
                    alerts.leaveScreen { StudioPrintSendActivity.shared.closeWhenIdle { fleet.each { $0.enteredBackground() } } }
                } else if phase == .active {
                    if !observedFirstForeground || returnedFromBackground {
                        fleet.picked.beginPhoneStatusTiming(observedFirstForeground ? .resume : .open)
                        observedFirstForeground = true
                        returnedFromBackground = false
                    }
                    StudioPrintSendActivity.shared.returnedToScreen()
                    alerts.returnToScreen(); fleet.each { $0.enteredForeground() }
                }
            }
    }

    private func observeRouteChanges() async {
        let monitor = NWPathMonitor()
        let events = AsyncStream<StudioPhoneNetworkPath.Interface> { continuation in
            monitor.pathUpdateHandler = { path in
                guard path.status == .satisfied else { continuation.yield(.unavailable); return }
                continuation.yield(path.usesInterfaceType(.wifi) ? .wifi
                    : path.usesInterfaceType(.cellular) ? .cellular : .other)
            }
            continuation.onTermination = { _ in monitor.cancel() }
        }
        monitor.start(queue: DispatchQueue(label: "org.polyform.studio.phone-route"))
        defer { monitor.cancel() }
        var path = StudioPhoneNetworkPath()
        for await interface in events {
            guard !Task.isCancelled else { return }
            guard let change = path.observe(interface) else { continue }
            if let timing = change.timing { fleet.picked.beginPhoneStatusTiming(timing) }
            fleet.each { $0.phoneNetworkChanged(change) }
            controller.networkChanged(pathChanged: change != .updated)
        }
    }
}

struct StudioPhoneNetworkPath {
    enum Interface: Equatable, Sendable { case wifi, cellular, other, unavailable }
    enum Change: Equatable, Sendable {
        case toCellular, toWiFi, restored, switched, updated

        var timing: StudioDeviceStore.PhoneStatusEvent? {
            switch self {
            case .toCellular: return .wifiToCellular
            case .toWiFi: return .cellularToWiFi
            case .restored: return .pathRestored
            case .switched, .updated: return nil
            }
        }
    }

    private var lastReachable: Interface?
    private var interrupted = false

    mutating func observe(_ interface: Interface) -> Change? {
        guard interface != .unavailable else { interrupted = true; return nil }
        defer { lastReachable = interface; interrupted = false }
        if lastReachable == .wifi && interface == .cellular { return .toCellular }
        if lastReachable == .cellular && interface == .wifi { return .toWiFi }
        if interrupted { return .restored }
        guard let lastReachable else { return nil }
        return lastReachable == interface ? .updated : .switched
    }
}

// MARK: - Printer

/// The picked printer's screen: the Device screen in its phone layout (StudioPhoneDevice.swift).
private struct StudioPhonePrinterTab: View {
    @ObservedObject var fleet: StudioPrinterFleet
    let controller: StudioControllerStore
    let homeController: StudioControllerStore
    let alerts: StudioPrintAlerts
    let spools: StudioSpoolInventory
    let tabs: StudioPhoneTabs

    var body: some View {
        let member = fleet.pickedMember
        let device = member.store
        // The picked printer's loaded spools, for "≈640 g" where the printer reports nothing.
        StudioSpoolAmountsProvider(inventory: spools, printerSHA256: StudioSpoolPlace.printerSHA256(device)) {
            StudioDeviceView(device: device, controller: fleet.controller(for: member) ?? homeController,
                             openPrintConnectionSettings: {}, backToPrepare: {},
                             slotFilamentChoices: { await StudioPhoneFilamentPresets.choices(for: device.snapshot, slot: $0) },
                             alerts: alerts,
                             isWorkspaceActive: tabs.printerWorkspaceActivity(for: member.id, in: fleet),
                             phone: true, openFiles: { [tabs] in
                                 tabs.requestedFilesTab = .models
                                 tabs.tab = .files
                             }, openPhoneTimelapse: { [tabs] in
                                 tabs.requestedFilesTab = .timelapse
                                 tabs.tab = .files
                             })
                // Erased at this seam so the screen's type stays shallow (the 124.9 stack rule).
                .studioErased()
        }
        // Failures and notices: one thin bar just above the tab bar.
        .studioNoticeBar()
    }
}

// MARK: - Files

/// The printer's own storage: the iPad's Storage page in its compact layout.
private struct StudioPhoneFilesTab: View {
    @ObservedObject var fleet: StudioPrinterFleet
    let controller: StudioControllerStore
    let homeController: StudioControllerStore
    /// Setting up the connection happens on the Printer tab.
    @ObservedObject var tabs: StudioPhoneTabs

    var body: some View {
        let device = fleet.picked
        NavigationStack {
            ScrollView {
                StudioStoragePage(device: device, controller: fleet.controller(for: fleet.pickedMember) ?? homeController,
                                  openConnectionSetup: { [tabs] in tabs.tab = .printer; device.showsConnection = true },
                                  compact: true, requestedTab: $tabs.requestedFilesTab)
                    .padding(.horizontal, StudioSpace.x16).padding(.bottom, StudioSpace.x24)
                    .studioErased()
            }
            .background(StudioColor.window)
            .navigationTitle("Files")
            .toolbarTitleDisplayMode(.large)
        }
        .studioNoticeBar()
    }
}

// MARK: - Tools and settings

/// Appearance, the printers and their connection, the spools, and the version.
private struct StudioPhoneSettingsPage: View {
    @ObservedObject var fleet: StudioPrinterFleet
    /// The first printer (its Connection page holds the first setup).
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    let spools: StudioSpoolInventory
    let alerts: StudioPrintAlerts
    let tabs: StudioPhoneTabs
    @AppStorage(StudioAppearance.storageKey) private var appearance = StudioAppearance.dark.rawValue
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var body: some View {
        Form {
            Section {
                NavigationLink {
                    let member = fleet.pickedMember
                    StudioCalibrationSheet(device: member.store, showsDone: false, generalOnly: true,
                                           embeddedNavigation: true, openConnectionSetup: {
                        tabs.tab = .printer
                        member.store.showsConnection = true
                    })
                    .id(member.id)
                } label: {
                    Label("Calibrate", systemImage: "scope")
                }
                .accessibilityIdentifier("phone.tools.calibrate")
            } header: { StudioFormHeader("Tools") }
            Section {
                appearancePicker
            } header: { StudioFormHeader("Appearance") }
            Section {
                if fleet.firstController != nil, fleet.homeController != nil, device.endpoint != nil || fleet.printers.count > 0 {
                    StudioPrinterSettingsRows(fleet: fleet)
                } else {
                    NavigationLink {
                        StudioConnectionPage(device: device, controller: controller)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Connection")
                                Text(device.endpoint?.displayName ?? "Add printer")
                                    .font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                            }
                        } icon: { Image(systemName: "printer") }
                    }
                    .accessibilityIdentifier("app.settings.connection")
                }
                StudioCompanionDownloadLink()
            } header: { StudioFormHeader("Printers") }
            Section {
                NavigationLink {
                    StudioPhoneNotificationSettings(alerts: alerts, controller: controller) {
                        fleet.pick(StudioPrinterFleet.firstID)
                        tabs.tab = .printer
                        device.showsConnection = true
                    }
                } label: {
                    Label("Print notifications", systemImage: "bell")
                }
                .accessibilityIdentifier("app.settings.notifications")
            } header: { StudioFormHeader("Notifications") }
            Section {
                // The spool inventory: kept on this phone, never sent to a printer.
                NavigationLink {
                    let picked = fleet.picked
                    StudioSpoolsPage(inventory: spools, device: picked,
                                     filamentChoices: { await StudioPhoneFilamentPresets.choices(for: picked.snapshot) })
                } label: { StudioSpoolsSettingsLabel(inventory: spools) }
                    .accessibilityIdentifier("app.settings.spools")
            } header: { StudioFormHeader("Filament") }
            StudioUsageSharingSection()
            StudioFeedbackSection(printerCode: fleet.picked.statusIsFresh ? fleet.picked.snapshot?.printError : nil)
            Section {
                LabeledContent("Version", value: StudioBuildInfo.label)
                    .accessibilityIdentifier("app.settings.version")
                StudioAboutNoticeButton()
                StudioPrivacyPolicyLink()
            } header: { StudioFormHeader("About") }
        }
        .listRowBackground(StudioColor.surface).listRowSeparatorTint(StudioColor.divider)
        .scrollContentBackground(.hidden)
        .background(StudioColor.window)
        .environment(\.defaultMinListRowHeight, StudioSize.minimumTarget)
        .font(.subheadline).foregroundStyle(StudioColor.textPrimary)
        .navigationTitle("Settings")
        .accessibilityIdentifier("phone.settings")
        .toolbarTitleDisplayMode(.large)
        .studioNoticeBar()
        .studioSupportURLFixture("support.testURL")
    }

    private var appearancePicker: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                Picker("Appearance", selection: $appearance) {
                    ForEach(StudioAppearance.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                .pickerStyle(.menu).labelsHidden().font(.body)
                .frame(minHeight: StudioSize.minimumTarget)
                .accessibilityIdentifier("app.settings.appearance")
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Picker("Appearance", selection: $appearance) {
                    ForEach(StudioAppearance.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("app.settings.appearance")
            }
        }
        .studioErased()
    }
}

/// Phone notification preferences use the same store as the iPad menu.
private struct StudioPhoneNotificationSettings: View {
    @ObservedObject var alerts: StudioPrintAlerts
    @ObservedObject var controller: StudioControllerStore
    let openConnection: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var permission: UNAuthorizationStatus?

    private struct PermissionCheck: Equatable {
        let active: Bool
        let enabled: Bool
        let denied: Bool
    }

    private var permissionText: String {
        switch permission {
        case .authorized, .ephemeral: return "Allowed"
        case .provisional: return "Quiet delivery"
        case .denied: return "Off"
        case .notDetermined: return "Not requested"
        case nil: return "Checking…"
        @unknown default: return "Unavailable"
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Print notifications", isOn: Binding(get: { alerts.enabled }, set: { alerts.setEnabled($0) }))
                    .accessibilityIdentifier("device.alerts.enabled")
                if alerts.enabled {
                    LabeledContent("iPhone permission", value: permissionText)
                        .accessibilityIdentifier("device.alerts.permission")
                    if permission == .denied || permission == .provisional {
                        Button("Open iPhone Settings") {
                            if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                        }
                        .accessibilityIdentifier("device.alerts.permission.settings")
                    }
                }
            } header: { StudioFormHeader("Print notifications") }
            if alerts.enabled || alerts.showsRemoteStatus {
                Section {
                    if alerts.enabled {
                        Toggle("Estimated finish reminder", isOn: $alerts.finishReminder)
                            .accessibilityIdentifier("device.alerts.reminder")
                        Toggle("Include print names", isOn: Binding(get: { alerts.showsPrintNames },
                                                                   set: { alerts.showsPrintNames = $0 }))
                            .accessibilityIdentifier("device.alerts.names")
                        Toggle("Live alerts when the app is closed", isOn: Binding(get: { alerts.remoteEnabled },
                                                                             set: { alerts.setRemoteEnabled($0) }))
                            .disabled(!alerts.remoteDeliveryAvailable && !alerts.remoteEnabled)
                            .accessibilityIdentifier("device.alerts.remote")
                    }
                    if alerts.showsRemoteStatus || !alerts.remoteDeliveryAvailable {
                        Text(deliveryStatus).foregroundStyle(StudioColor.textSecondary)
                            .accessibilityIdentifier("device.alerts.remoteStatus")
                        if !alerts.remoteDeliveryAvailable {
                            Button(controller.configuration == nil ? "Set up a computer" : "Connection", action: openConnection)
                                .accessibilityIdentifier("device.alerts.remote.connection")
                        }
                    }
                } header: { StudioFormHeader("Delivery") }
            }
        }
        .listRowBackground(StudioColor.surface).listRowSeparatorTint(StudioColor.divider)
        .scrollContentBackground(.hidden)
        .background(StudioColor.window)
        .tint(StudioColor.accentText)
        .navigationTitle("Notifications")
        .task(id: PermissionCheck(active: scenePhase == .active, enabled: alerts.enabled,
                                  denied: alerts.notificationsDenied)) {
            guard scenePhase == .active else { return }
            let status = await alerts.notificationAuthorizationStatus()
            guard !Task.isCancelled else { return }
            permission = status
        }
        .studioErased()
    }

    private var deliveryStatus: String {
        guard !alerts.remoteDeliveryAvailable else { return alerts.remoteStatus }
        guard controller.configuration != nil else { return "Set up a computer for live alerts." }
        return controller.phase == .connected ? "Live alerts are unavailable on this computer." : "Computer unavailable."
    }
}

/// Reads the bundled vendor presets on demand with no slicer or project.
/// The shared drying sheet applies the same unit, material and command guards.
@MainActor enum StudioPhoneDryingPresets {
    private static var cache: [String: [StudioFilamentChoice]] = [:]

    static func choices(for snapshot: StudioPrinterSnapshot?) async -> [StudioFilamentChoice] {
        guard let snapshot else { return [] }
        let model: String?
        if let code = snapshot.printerModel, !code.isEmpty {
            model = StudioFilamentPrinterProfile.bundledModelName(code)
        } else {
            model = snapshot.productName
        }
        guard let model, !model.isEmpty else { return [] }
        let printer = model + " 0.4 nozzle"
        if let cached = cache[printer] { return cached }
        let profiles = Bundle.main.bundleURL.appendingPathComponent("CoreResources/profiles", isDirectory: true)
        let choices = await Task.detached(priority: .utility) { read(printer: printer, from: profiles) }.value
        if !choices.isEmpty { cache[printer] = choices }
        return choices
    }

    nonisolated static func read(printer: String, from profiles: URL) -> [StudioFilamentChoice] {
        StudioPhoneFilamentPresets.read(printer: printer, from: profiles).filter { choice in
            choice.dryingDefaults(typeCode: 1) != nil || choice.dryingDefaults(typeCode: 4) != nil
        }
    }
}

/// The phone uses the same vendor profiles and reported model/nozzle resolver
/// as the Device editor, without bringing up a slicer or a project.
@MainActor enum StudioPhoneFilamentPresets {
    private struct Printer: Sendable {
        let name: String
        let model: String
        let diameters: [Double]
        let extruders: [Int]

        var preset: StudioPreset {
            StudioPreset(name: name, alias: "", compatible: true, system: true, printerModel: model,
                         nozzleDiameters: diameters, physicalExtruderMap: extruders)
        }
    }

    private static let bundledProfiles = Bundle.main.bundleURL.appendingPathComponent("CoreResources/profiles", isDirectory: true)
    private static var printers: [Printer]?
    private static var cache: [String: [StudioFilamentChoice]] = [:]

    static func choices(for snapshot: StudioPrinterSnapshot?, slot: StudioFilamentSlot? = nil) async -> [StudioFilamentChoice] {
        guard let snapshot else { return [] }
        let diameter: Double?
        if let slot, let extruder = snapshot.extruderID(for: slot), extruder != 0 {
            guard let mountedDiameter = snapshot.mountedNozzle(extruderID: extruder)?.diameter else { return [] }
            diameter = mountedDiameter
        } else {
            diameter = nil
        }
        let profiles = bundledProfiles
        if printers == nil {
            printers = await Task.detached(priority: .utility) { readPrinters(from: profiles) }.value
        }
        guard !Task.isCancelled, let printers,
              let name = StudioFilamentPrinterProfile.resolve(snapshot: snapshot, printers: printers.map(\.preset), diameter: diameter),
              let printer = printers.first(where: { $0.name == name }) else { return [] }
        if let cached = cache[name] { return cached }
        let result = await Task.detached(priority: .utility) {
            read(printer: name, from: profiles, physicalExtruderMap: printer.extruders)
        }.value
        if !result.isEmpty { cache[name] = result }
        return result
    }

    private nonisolated static func readPrinters(from profiles: URL) -> [Printer] {
        guard var catalog = Catalog(list: "machine_list", profiles: profiles) else { return [] }
        return catalog.names.compactMap { name in
            guard catalog.profile(name)?["instantiation"] as? String == "true",
                  let fields = catalog.inheritedFields(name), let model = fields["printer_model"] as? String,
                  let sizes = fields["nozzle_diameter"] as? [String] else { return nil }
            let diameters = sizes.compactMap(Double.init)
            guard diameters.count == sizes.count, !diameters.isEmpty else { return nil }
            let reportedExtruders = fields["physical_extruder_map"] as? [String] ?? []
            let extruders = reportedExtruders.compactMap(Int.init)
            guard extruders.count == reportedExtruders.count else { return nil }
            return Printer(name: name, model: model, diameters: diameters, extruders: extruders)
        }
    }

    nonisolated static func read(printer: String, from profiles: URL, physicalExtruderMap: [Int] = []) -> [StudioFilamentChoice] {
        guard var catalog = Catalog(list: "filament_list", profiles: profiles) else { return [] }
        let deviceKeys = [
            "nozzle_temperature_range_low", "nozzle_temperature_range_high",
            "default_filament_colour", "tray_type", "filament_printable", "filament_extruder_compatibility",
            "filament_dev_ams_drying_temperature",
            "filament_dev_ams_drying_time", "filament_dev_ams_drying_heat_distortion_temperature",
            "filament_dev_drying_softening_temperature", "filament_dev_ams_drying_ams_limitations",
        ]
        let presets: [StudioPreset] = catalog.names.compactMap { name in
            guard let leaf = catalog.profile(name),
                  leaf["instantiation"] as? String == "true",
                  (leaf["compatible_printers"] as? [String])?.contains(printer) == true,
                  let fields = catalog.inheritedFields(name),
                  let id = fields["filament_id"] as? String,
                  let setting = leaf["setting_id"] as? String,
                  let type = (fields["filament_type"] as? [String])?.first else { return nil }
            let material = (fields["filament_vendor"] as? [String])?.first ?? ""
            let device = deviceKeys.reduce(into: [String: String]()) { values, key in
                if let items = fields[key] as? [String] {
                    let separator = key == "default_filament_colour" || key.hasSuffix("_limitations") ? ";" : ","
                    values[key] = items.joined(separator: separator)
                } else if let value = fields[key] as? String {
                    values[key] = value
                }
            }
            return StudioPreset(name: name, alias: name.components(separatedBy: " @").first ?? name,
                                compatible: true, system: true, filamentVendor: material,
                                filamentType: type, filamentID: id, settingID: setting, device: device)
        }
        return StudioFilamentChoice.choices(from: presets, physicalExtruderMap: physicalExtruderMap)
    }

    private struct Catalog {
        let names: [String]
        let paths: [String: String]
        let vendor: URL
        var decoded: [String: [String: Any]] = [:]

        init?(list: String, profiles: URL) {
            guard let entries = Self.object(at: profiles.appendingPathComponent("BBL.json"))?[list] as? [[String: String]] else { return nil }
            names = entries.compactMap { $0["name"] }
            paths = entries.reduce(into: [:]) { paths, entry in
                if let name = entry["name"], let path = entry["sub_path"] { paths[name] = path }
            }
            vendor = profiles.appendingPathComponent("BBL", isDirectory: true)
        }

        private static func object(at url: URL) -> [String: Any]? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }

        mutating func profile(_ name: String) -> [String: Any]? {
            if let fields = decoded[name] { return fields }
            guard let path = paths[name], let fields = Self.object(at: vendor.appendingPathComponent(path)) else { return nil }
            decoded[name] = fields
            return fields
        }

        mutating func inheritedFields(_ name: String, visiting: Set<String> = []) -> [String: Any]? {
            guard !visiting.contains(name), let fields = profile(name) else { return nil }
            guard let parent = fields["inherits"] as? String, !parent.isEmpty else { return fields }
            return inheritedFields(parent, visiting: visiting.union([name]))?.merging(fields) { _, leaf in leaf }
        }
    }
}

#if targetEnvironment(simulator)
/// Offline UI tests observe connection and command attempts at the synthetic transport.
private struct StudioPhoneConnectionEvidence: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var evidence: StudioSavedNoReportFixtureEvidence
    var body: some View {
        Text("Connection fixture").font(.system(size: 2)).foregroundStyle(StudioColor.textMuted).opacity(0.02)
            .frame(width: 2, height: 2).allowsHitTesting(false)
            .accessibilityIdentifier("phone.connection.evidence")
            .accessibilityValue("phase=\(device.phase.rawValue);connections=\(evidence.connectionCount);commands=\(evidence.commandCount)")
    }
}

/// Screen tests only: how many slicer bridges this process made (the iPhone app makes none).
private struct StudioPhoneEngineEvidence: View {
    var body: some View {
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil {
            Text("Slicer bridges").font(.system(size: 2)).foregroundStyle(StudioColor.textMuted).opacity(0.02)
                .frame(width: 2, height: 2).allowsHitTesting(false)
                .accessibilityIdentifier("phone.engine")
                .accessibilityValue("bridges=\(StudioEngineCensus.bridges)")
        }
    }
}
#endif

/// Phone composition has no StudioModel/StudioView, but must install the same operation fences.
/// All members are covered: Settings can open an unpicked printer or add a new one.
@MainActor final class StudioPhoneConnectionAuthority: ObservableObject {
    fileprivate let lanPrinter: StudioLANPrinter
    private let storage: StudioStorageStore
    private var generation = UUID()
    private var active = false

    init(lanPrinter: StudioLANPrinter = .application(), storage: StudioStorageStore = .shared) {
        self.lanPrinter = lanPrinter; self.storage = storage
    }

    func bind(_ connections: [(device: StudioDeviceStore, controller: StudioControllerStore)]) {
        stop()
        let token = generation
        for connection in connections {
            StudioAutomaticConnectionRouting.installIdlePredicate(device: connection.device,
                controller: connection.controller, lanPrinter: lanPrinter, storage: storage)
            connection.device.fastPhoneRecoveryIsActive = { [weak self] in self?.active == true && self?.generation == token }
            let deviceProof = connection.device.automaticRouteChangeAllowed
            let controllerProof = connection.controller.automaticRouteChangeAllowed
            let pairingProof = connection.controller.canPairWithPendingPrintReview
            connection.controller.canPairWithPendingPrintReview = { [weak self] device in
                self?.active == true && self?.generation == token && pairingProof(device)
            }
            connection.device.automaticRouteChangeAllowed = { [weak self] in
                self?.active == true && self?.generation == token && deviceProof()
            }
            connection.controller.automaticRouteChangeAllowed = { [weak self] in
                self?.active == true && self?.generation == token && controllerProof()
            }
        }
        active = true
    }

    func stop() { active = false; generation = UUID() }
}
