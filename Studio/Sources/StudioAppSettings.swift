import SwiftUI
import UniformTypeIdentifiers

enum StudioAppearance: String, CaseIterable, Identifiable {
    case system = "System", light = "Light", dark = "Dark"
    var id: String { rawValue }
    var colorScheme: ColorScheme? {
        switch self { case .system: return nil; case .light: return .light; case .dark: return .dark }
    }
    static var storageKey: String {
        let session = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:))
        return "studio.appearance" + (session.map { "." + $0.uuidString } ?? "")
    }
}

struct StudioAboutNoticeButton: View {
    @State private var showsAbout = false

    var body: some View {
        Button("License and credits") { showsAbout = true }
            .accessibilityIdentifier("app.settings.license")
            .studioAboutNotice(isPresented: $showsAbout)
    }
}

struct StudioPrivacyPolicyLink: View {
    @State private var showsPolicy = false

    var body: some View {
        Button("Privacy policy") { showsPolicy = true }
            .frame(minHeight: 44)
            .accessibilityIdentifier("app.settings.privacy-policy")
            .sheet(isPresented: $showsPolicy) { StudioPrivacyPolicy() }
    }
}

/// Both entry points show the policy bundled with this version, even offline.
private struct StudioPrivacyPolicy: View {
    @Environment(\.dismiss) private var dismiss

    private static let lines: [String] = {
        guard let url = Bundle.main.url(forResource: "PRIVACY", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }()

    @ViewBuilder private func paragraph(_ line: String) -> some View {
        if line.hasPrefix("#") {
            Text(String(line.drop(while: { $0 == "#" || $0 == " " })))
                .font(line.hasPrefix("### ") ? .headline : line.hasPrefix("## ") ? .title2.bold() : .title.bold())
                .accessibilityAddTraits(.isHeader)
        } else {
            let text = line.hasPrefix("- ") ? "• " + String(line.dropFirst(2)) : line
            Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnly))) ?? AttributedString(text))
                .font(.body)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if Self.lines.isEmpty {
                        Text("The privacy policy is unavailable. Contact info@polyform.qa for a copy.")
                    }
                    ForEach(Array(Self.lines.enumerated()), id: \.offset) { _, line in
                        paragraph(line).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(20).frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("privacy.policy.scroll")
            .navigationTitle("Privacy policy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("privacy.policy.done")
                }
            }
        }
        .tint(StudioColor.accentText)
        .presentationDetents([.large])
    }
}

private struct StudioAboutNotice: ViewModifier {
    @Binding var isPresented: Bool
    @Environment(\.openURL) private var openURL

    @State private var showsSource = false
    private let bundledSource = Bundle.main.url(forResource: "Polyform-Slicer-iOS-1.1.4-124.79-source.tar", withExtension: "gz")

    func body(content: Content) -> some View {
        content.alert("About Polyform Slicer", isPresented: $isPresented) {
            if bundledSource != nil {
                Button("Save or share source code") { showsSource = true }
            } else {
                Button("Download source code") {
                    if let source = URL(string: "https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/v1.1.4-beta.12479/Polyform-Slicer-iOS-1.1.4-124.79-source.tar.gz") {
                        openURL(source)
                    }
                }
            }
            Button("View license") {
                if let license = URL(string: "https://www.gnu.org/licenses/agpl-3.0.html") {
                    openURL(license)
                }
            }
            Button("Done", role: .cancel) {}
        } message: {
            Text("""
            \(StudioBuildInfo.label)

            © 2026 Polyform Slicer contributors.
            Includes Bambu Studio, based on PrusaSlicer and Slic3r.
            You may share and modify this software under GNU AGPL v3. No warranty.
            """)
        }
        .sheet(isPresented: $showsSource) {
            if let bundledSource {
                NavigationStack {
                    VStack(spacing: 16) {
                        Text(StudioBuildInfo.label)
                        ShareLink(item: bundledSource) {
                            Label("Save or share source code", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .navigationTitle("Source code")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showsSource = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }
}

extension View {
    func studioAboutNotice(isPresented: Binding<Bool>) -> some View {
        modifier(StudioAboutNotice(isPresented: isPresented))
    }
}

/// App preferences are separate from the model's print/process settings.
/// Opening this page never connects, requests permissions or sends commands.
struct StudioAppSettings: View {
    @ObservedObject var model: StudioModel
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    let parentColorScheme: ColorScheme
    let close: () -> Void
    /// Set by the caller to open straight on the backup page; cleared once used.
    var startOnBackup: Binding<Bool> = .constant(false)
    let openPrinters: () -> Void
    @State private var showsBackup = false
    @AppStorage(StudioAppearance.storageKey) private var appearance = StudioAppearance.dark.rawValue
    @AppStorage(StudioDeviceLayoutPreference.key) private var newDeviceScreen = StudioDeviceLayoutPreference.defaultIsNew
    @State private var chooseBackupFolder = false
    @State private var backupInProgress = false
    @State private var showBackupResult = false
    @State private var backupTask: Task<Void, Never>?
    @State private var pendingBackupIndex: Data?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.studioPrinterFleet) private var fleet
    @Environment(\.studioSpools) private var spools
    #if targetEnvironment(simulator)
    @ObservedObject private var dataFixture = StudioDataUIFixture.shared
    #endif

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if typeSize.isAccessibilitySize {
                        ForEach(StudioAppearance.allCases) { option in
                            Button { appearance = option.rawValue } label: {
                                HStack {
                                    Text(option.rawValue)
                                    Spacer()
                                    if appearance == option.rawValue { Image(systemName: "checkmark") }
                                }.foregroundStyle(StudioColor.textPrimary)
                            }
                        }
                    } else {
                        Picker("Appearance", selection: $appearance) {
                            ForEach(StudioAppearance.allCases) { Text($0.rawValue).tag($0.rawValue) }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("app.settings.appearance")
                    }
                } header: { StudioFormHeader("Appearance") }
                Section {
                    Button(action: openPrinters) {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Printers").foregroundStyle(StudioColor.textPrimary)
                                    Text(device.endpoint?.displayName ?? "Add printer")
                                        .font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                                }
                            } icon: { Image(systemName: "printer") }
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                .foregroundStyle(StudioColor.textTertiary).accessibilityHidden(true)
                        }
                    }
                    .accessibilityHint("Choose a printer, manage its connection or see automatic project settings.")
                    .accessibilityIdentifier("app.settings.connection")
                    StudioCompanionDownloadLink()
                } header: { StudioFormHeader("Printers") }
                Section {
                    Toggle("New Device screen", isOn: $newDeviceScreen)
                        .accessibilityIdentifier("app.settings.deviceLayout")
                } header: { StudioFormHeader("Device") } footer: {
                    Text("Everything about the printer on one board: camera, print, temperature, air, movement, filament and hotends. Turn this off to use the earlier Device screen.")
                        .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
                if let spools {
                    Section {
                        // The spool inventory: local to this iPad, never sent to a printer.
                        NavigationLink {
                            StudioSpoolsPage(inventory: spools, device: device, filamentChoices: filamentChoices)
                        } label: { StudioSpoolsSettingsLabel(inventory: spools) }
                            .accessibilityIdentifier("app.settings.spools")
                    } header: { StudioFormHeader("Filament") }
                }
                Section {
                    NavigationLink { backupPage
                    } label: { Label("Projects & storage", systemImage: "externaldrive") }
                        .accessibilityIdentifier("backup.settings.link")
                } header: { StudioFormHeader("Projects") }
                StudioUsageSharingSection()
                StudioFeedbackSection(printerCode: device.statusIsFresh ? device.snapshot?.printError : nil)
                Section {
                    LabeledContent("Version", value: StudioBuildInfo.label)
                    StudioAboutNoticeButton()
                    StudioPrivacyPolicyLink()
                } header: { StudioFormHeader("About") }
            }
            .accessibilityIdentifier("app.settings.form")
            .studioFormRow().studioFormSheet()
            .studioSupportURLFixture("support.testURL")
            .navigationDestination(isPresented: $showsBackup) { backupPage }
            .onAppear { if startOnBackup.wrappedValue { startOnBackup.wrappedValue = false; showsBackup = true } }
            .navigationTitle("App Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    // Done only closes: neutral, like every other sheet's (green is for a main action).
                    Button("Done", action: close).keyboardShortcut(.cancelAction)
                        .tint(StudioColor.textPrimary)
                        .accessibilityIdentifier("app.settings.done")
                }
            }
        }
        // An already presented sheet can retain its old override when nil is
        // assigned. Follow the root's current system appearance explicitly.
        .preferredColorScheme(StudioAppearance(rawValue: appearance)?.colorScheme ?? parentColorScheme)
        .fileImporter(isPresented: $chooseBackupFolder, allowedContentTypes: [.folder]) { result in
            guard case let .success(folder) = result else { return }
            startBackup(folder: folder)
        }
        .alert("Backup created", isPresented: $showBackupResult) {
            Button("This copy is outside this iPad") {
                if let index = pendingBackupIndex { Task { await model.confirmBackupOutsideIPad(index: index) } }
                pendingBackupIndex = nil
            }
            Button("Not sure", role: .cancel) { pendingBackupIndex = nil }
        } message: {
            Text("Keep the complete backup folder. Confirm only if this copy is stored outside this iPad, such as in cloud storage or on an external drive.")
        }
    }
    /// The filaments the printer can take, for a spool's Filament row (empty before it reports).
    private var filamentChoices: () async -> [StudioFilamentChoice] {
        {
            guard let printer = StudioFilamentPrinterProfile.resolve(snapshot: device.snapshot, printers: model.catalog.printers) else { return [] }
            return await model.deviceFilamentChoices(printer: printer, supportsUserPresets: device.snapshot?.supportsUserFilamentPresets == true)
        }
    }

    /// Projects & storage: the backup state, Back up and Restore.
    private var backupPage: some View {
        Form {
            Section {
                Text(StudioAppSettings.backupStatus(current: model.backupIsCurrent, projects: model.libraryProjects.count))
                    .accessibilityIdentifier("backup.status")
                if let bytes = model.historyBytes {
                    LabeledContent("Saved versions", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .accessibilityIdentifier("backup.history")
                    if bytes >= 2_000_000_000 { Text("Saved versions take more than 2 GB. Polyform Slicer keeps every version until you remove it.").font(.footnote).foregroundStyle(StudioColor.warning) }
                }
                Text("A backup holds every project with its saved versions. Keep the whole backup folder: Polyform Slicer needs all of it to restore.")
                    .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                Button("Back up all projects…") { chooseBackupDestination() }
                    .accessibilityIdentifier("backup.action").disabled(backupInProgress)
                NavigationLink("Restore backup…") { StudioBackupRestoreView(model: model) }
                    .accessibilityIdentifier("backup.restore.link").disabled(backupInProgress)
                #if targetEnvironment(simulator)
                if dataFixture.projectsEnabled {
                    Text("Fixture backup: \(dataFixture.backupEvidence)")
                        .accessibilityIdentifier("backup.fixture.evidence").accessibilityValue(dataFixture.backupEvidence)
                    if let issue = dataFixture.issue { Text(issue).accessibilityIdentifier("backup.fixture.error") }
                }
                #endif
                if backupInProgress {
                    ProgressView("Backing up projects…")
                    Button("Cancel backup") { backupTask?.cancel() }
                }
            }
        }.studioFormRow().studioFormSheet().navigationTitle("Projects & storage")
            .navigationBarTitleDisplayMode(.inline)
            .task { await model.refreshBackupStatus() }
            .onChange(of: model.libraryProjects) { _, _ in Task { await model.refreshBackupStatus() } }
    }

    /// One sentence on whether the projects are safe outside this iPad.
    static func backupStatus(current: Bool, projects: Int) -> String {
        if current { return "Nothing has changed since your last backup outside this iPad." }
        let subject = projects == 1 ? "1 project is" : "\(projects) projects are"
        return subject + " not backed up outside this iPad. Deleting Polyform Slicer deletes its projects."
    }
    private func chooseBackupDestination() {
        #if targetEnvironment(simulator)
        if dataFixture.projectsEnabled {
            if let destination = try? dataFixture.backupDestination() { startBackup(folder: destination) }
            return
        }
        #endif
        chooseBackupFolder = true
    }
    private func startBackup(folder: URL) {
        backupInProgress = true
        let started = Date()
        backupTask = Task {
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() }; backupInProgress = false; backupTask = nil }
            let index = await model.backupAllProjects(to: folder)
            if let index {
                #if targetEnvironment(simulator)
                if dataFixture.projectsEnabled { dataFixture.verifyBackup(destination: folder, elapsed: Date().timeIntervalSince(started)) }
                #endif
                pendingBackupIndex = index; showBackupResult = true
            }
        }
    }
}

/// "Spools   6": the count follows the inventory without redrawing the rest of App Settings.
struct StudioSpoolsSettingsLabel: View {
    @ObservedObject var inventory: StudioSpoolInventory

    var body: some View {
        LabeledContent {
            Text(String(inventory.spools.filter { !$0.usedUp }.count)).monospacedDigit()
        } label: {
            Label("Spools", systemImage: "circle.circle")
        }
    }
}

/// App Settings › Printers: each printer opens its Connection page; "Add printer"
/// takes another printer's three details (owner, 13 Nov 2026: "have the add
/// printer be in the settings").
struct StudioPrinterSettingsRows: View {
    @ObservedObject var fleet: StudioPrinterFleet
    var close: (() -> Void)? = nil
    var excluding: StudioDeviceStore? = nil
    @State private var adding: UUID?

    var body: some View {
        ForEach(fleet.members.filter { $0.store !== excluding && ($0.first || $0.store.endpoint != nil) }) { member in
            if let controller = fleet.controller(for: member) {
                NavigationLink {
                    StudioConnectionPage(device: member.store, controller: controller).toolbar { done }
                } label: {
                    row(member.store.endpoint?.displayName ?? "Add printer",
                        detail: member.store.endpoint == nil ? "Connection"
                            : StudioPrinterFleet.status(phase: member.store.phase, snapshot: member.store.snapshot), symbol: "printer")
                }
                .accessibilityIdentifier(member.first && excluding == nil ? "app.settings.connection" : "app.settings.printer")
            }
        }
        if fleet.members.first?.store.endpoint != nil, fleet.canAdd, let home = fleet.homeController {
            Button {
                if let member = fleet.add() { adding = member.id }
            } label: { row("Add printer", detail: "Another printer on this network", symbol: "plus") }
            .foregroundStyle(StudioColor.textPrimary)
            .accessibilityIdentifier("app.settings.printers.add")
            .navigationDestination(isPresented: Binding(get: { adding != nil }, set: { if !$0 { adding = nil; fleet.settle() } })) {
                if let member = fleet.members.first(where: { $0.id == adding }) {
                    StudioConnectionPage(device: member.store, controller: home).toolbar { done }
                }
            }
        }
    }

    private var done: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            StudioPrinterConnectionDone(settle: fleet.settle, close: close)
        }
    }

    private func row(_ title: String, detail: String, symbol: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(detail).font(.subheadline).foregroundStyle(StudioColor.textSecondary)
            }
        } icon: { Image(systemName: symbol) }
    }
}

private struct StudioPrinterConnectionDone: View {
    let settle: () -> Void
    let close: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button("Done") {
            settle()
            if let close { close() } else { dismiss() }
        }
        .accessibilityIdentifier("connection.page.done")
    }
}
