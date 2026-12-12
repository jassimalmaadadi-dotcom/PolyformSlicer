import SwiftUI

/// Project entry is separate from Prepare, Preview and Device. Opening a tile
/// uses Studio's owned project copy, so no Files handoff or printer is needed.
struct StudioHomeView: View {
    @ObservedObject var model: StudioModel
    /// The project list publishes apart from the model (StudioModel.library).
    @ObservedObject var library: StudioProjectLibraryState
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    let resume: () -> Void
    let create: () -> Void
    let openFiles: () -> Void
    let openProject: (StudioLibraryProject) -> Void
    let openRecent: (StudioRecentProject) -> Void
    let printer: () -> Void
    let settings: () -> Void
    /// Opens App Settings on its backup page (the reminder's own action).
    var backUp: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var search = ""
    @State private var alphabetical = false
    @State private var renaming: StudioLibraryProject?
    @State private var projectName = ""
    @State private var deleting: StudioLibraryProject?
    @State private var lastDeletedID: UUID?
    @State private var projectActionIssue: String?
    private static var backupReminderKey: String {
        let session = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:))
        return "studio.projects.backupReminderDismissed" + (session.map { "." + $0.uuidString } ?? "")
    }
    @AppStorage(StudioHomeView.backupReminderKey) private var backupReminderDismissed = 0.0

    private var projects: [StudioLibraryProject] {
        let values = model.libraryProjects.filter { search.isEmpty || $0.title.localizedStandardContains(search) }
        return alphabetical ? values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } : values
    }
    private var hasCurrentProject: Bool {
        model.hasObjects || model.libraryProjects.contains { $0.id == model.historyProjectID }
    }
    private static let busyReason = "Wait for the project to finish opening."
    /// Why Open and New project can't be used yet (nil when they can).
    private var startReason: String? {
        if !model.initialized { return "Loading print profiles." }
        return model.busy ? Self.busyReason : nil
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: StudioSpace.x24) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: StudioSpace.x24) { heading; Spacer(); actions }
                    VStack(alignment: .leading, spacing: StudioSpace.x16) { heading; actions }
                }
                StudioConnectionRecoveryEntry(device: device, controller: controller)
                if !model.libraryProjects.isEmpty && !model.backupIsCurrent && Date().timeIntervalSince1970 - backupReminderDismissed >= 7 * 24 * 60 * 60 {
                    // The reminder leads to the thing it asks for.
                    HStack(spacing: StudioSpace.x12) {
                        Label("Your projects are stored on this iPad. Save a copy in Files to keep a backup.", systemImage: "externaldrive")
                            .accessibilityIdentifier("home.backupReminder.text")
                        Spacer(minLength: StudioSpace.x8)
                        if let backUp {
                            Button("Back up…", action: backUp).buttonStyle(.studioSecondary)
                                .accessibilityIdentifier("home.backupReminder.backUp")
                        }
                        Button("Not now") { backupReminderDismissed = Date().timeIntervalSince1970 }
                            .buttonStyle(.studioQuiet)
                            .accessibilityIdentifier("home.backupReminder.dismiss")
                    }.padding(.leading, StudioSpace.x16).padding(.trailing, StudioSpace.x8).padding(.vertical, StudioSpace.x8)
                        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.panel))
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("home.backupReminder")
                }
                if hasCurrentProject {
                    Button(action: resume) {
                        HStack(spacing: StudioSpace.x12) {
                            Image(systemName: "cube.transparent").font(.title2)
                                .foregroundStyle(StudioColor.accentText)
                            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                                Text("Continue working").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                                Text(model.title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary).lineLimit(2)
                            }
                            Spacer(minLength: StudioSpace.x12)
                            Image(systemName: "arrow.right").foregroundStyle(StudioColor.textSecondary)
                        }
                        .padding(StudioSpace.x16).frame(maxWidth: .infinity, alignment: .leading)
                        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
                        // The same soft float as the Device board's tiles, not a drawn outline.
                        .studioBoardDepth(radius: StudioRadius.tile)
                    }
                    .buttonStyle(.plain)
                    // One spoken label, not the card's icon names.
                    .accessibilityLabel("Continue working on \(model.title)")
                    .accessibilityIdentifier("home.continue")
                }
                if !model.initialized && !model.libraryProjects.isEmpty {
                    ProgressView("Preparing your workspace…")
                        .accessibilityIdentifier("home.preparing")
                }
                if !model.libraryProjects.isEmpty {
                    HStack(spacing: StudioSpace.x12) {
                        HStack(spacing: StudioSpace.x8) {
                            Image(systemName: "magnifyingglass").foregroundStyle(StudioColor.textSecondary)
                            TextField("Search projects", text: $search)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .accessibilityIdentifier("home.search")
                            if !search.isEmpty {
                                // A 44 pt target whose icon keeps its place at the field's end.
                                Button { search = "" } label: { Image(systemName: "xmark.circle.fill").studioMinimumTarget() }
                                    .foregroundStyle(StudioColor.textMuted).accessibilityLabel("Clear search")
                                    .padding(.trailing, -StudioSpace.x12)
                            }
                        }
                        .padding(.horizontal, StudioSpace.x12).frame(minHeight: StudioSize.minimumTarget)
                        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.control))
                        Menu {
                            Button { alphabetical = false } label: { Label("Last edited", systemImage: alphabetical ? "clock" : "checkmark") }
                            Button { alphabetical = true } label: { Label("Name", systemImage: alphabetical ? "checkmark" : "textformat.abc") }
                        } label: {
                            Label(alphabetical ? "Name" : "Last edited", systemImage: "arrow.up.arrow.down")
                                .studioFont(.rowLabel).fixedSize().padding(.horizontal, StudioSpace.x12)
                                .frame(minHeight: StudioSize.minimumTarget)
                                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.control))
                        }.accessibilityIdentifier("home.sort")
                    }
                    if projects.isEmpty {
                        ContentUnavailableView.search(text: search)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 320 : 244), spacing: StudioSpace.x20)],
                                  alignment: .leading, spacing: StudioSpace.x24) {
                            ForEach(projects) { project in
                                ZStack(alignment: .topTrailing) {
                                    Button { openProject(project) } label: { projectTile(project) }
                                        .buttonStyle(.plain)
                                        .disabled(model.busy)
                                        .contextMenu { projectActions(project) }
                                        .accessibilityLabel("Open \(project.title), \(project.objectCount) objects, edited \(project.modified.formatted(.relative(presentation: .named)))")
                                        .accessibilityIdentifier("home.project." + project.id.uuidString)
                                    Menu { projectActions(project) } label: {
                                        Image(systemName: "ellipsis")
                                            .studioFont(.rowLabel).frame(width: 44, height: 44)
                                            .background(StudioColor.surface, in: Circle())
                                    }
                                    .disabled(!model.canManageLibraryProjects)
                                    .accessibilityLabel("Actions for \(project.title)")
                                    .accessibilityIdentifier("home.projectActions." + project.id.uuidString)
                                    .padding(StudioSpace.x16)
                                }
                            }
                        }
                    }
                } else if model.initialized {
                    VStack(spacing: StudioSpace.x16) {
                        Image(systemName: "square.grid.2x2").font(.system(size: 40, weight: .light))
                            .foregroundStyle(StudioColor.accentText).accessibilityHidden(true)
                        Text("Start with a file").font(.title2.weight(.semibold)).foregroundStyle(StudioColor.textPrimary)
                        Text("Open a model or 3MF project from Files. Sliced files open in Preview. You can slice and save for USB without connecting a printer.")
                            .studioFont(.body).foregroundStyle(StudioColor.textSecondary).multilineTextAlignment(.center)
                            .frame(maxWidth: 430)
                        openFromFiles.buttonStyle(.studioPrimary)
                        Text("Projects save automatically on this iPad.")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, minHeight: 310).padding(StudioSpace.x24)
                    .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.panel))
                    // Keep the Open button's own identifier inside this container.
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("home.empty")
                } else { ProgressView("Loading projects…").frame(maxWidth: .infinity, minHeight: 240) }
                if let id = lastDeletedID, let removed = model.deletedLibraryProjects.first(where: { $0.id == id }) {
                    ViewThatFits(in: .horizontal) {
                        HStack { Text("Deleted \(removed.project.title)").lineLimit(2); Spacer(); undoDelete(removed) }
                        VStack(alignment: .leading, spacing: StudioSpace.x12) { Text("Deleted \(removed.project.title)"); undoDelete(removed) }
                    }
                    .studioFont(.body).padding(StudioSpace.x16)
                    .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.control))
                    // A container, so Undo keeps its own identifier inside the notice.
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("home.deletedNotice")
                }
                if let issue = projectActionIssue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .studioFont(.footnote).foregroundStyle(StudioColor.warning)
                        .accessibilityIdentifier("home.projectActionIssue")
                }
                if !model.deletedLibraryProjects.isEmpty {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: StudioSpace.x12) {
                            Text("Restore a project whenever you need it. Its files and saved versions are kept.")
                                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                            ForEach(model.deletedLibraryProjects) { removed in
                                ViewThatFits(in: .horizontal) {
                                    HStack { deletedProjectName(removed); Spacer(); restoreButton(removed) }
                                    VStack(alignment: .leading, spacing: StudioSpace.x8) { deletedProjectName(removed); restoreButton(removed) }
                                }
                                .padding(StudioSpace.x12)
                                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.control))
                                .accessibilityIdentifier("home.deletedProject." + removed.id.uuidString)
                            }
                        }.padding(.top, StudioSpace.x12)
                    } label: {
                        Text("Recently deleted (\(model.deletedLibraryProjects.count))").studioFont(.sectionTitle)
                    }
                    .padding(StudioSpace.x16)
                    .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.panel))
                    .accessibilityIdentifier("home.recentlyDeleted")
                }
                if let message = model.libraryIssue {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .studioFont(.footnote).foregroundStyle(StudioColor.warning)
                        .accessibilityIdentifier("home.libraryIssue")
                }
                if !model.recent.items.isEmpty {
                    VStack(alignment: .leading, spacing: StudioSpace.x12) {
                        Text("Recently opened in Files").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                        Text("Open the original file, including changes made in other apps.")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 244), spacing: StudioSpace.x12)], spacing: StudioSpace.x12) {
                            ForEach(model.recent.items.prefix(8)) { item in
                                Button { openRecent(item) } label: {
                                    HStack(spacing: StudioSpace.x12) {
                                        Image(systemName: "doc.zipper").foregroundStyle(StudioColor.textSecondary)
                                        Text(item.name).studioFont(.rowLabel).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "arrow.up.forward").foregroundStyle(StudioColor.textMuted)
                                    }.padding(StudioSpace.x16).frame(minHeight: StudioSize.minimumTarget)
                                        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.control))
                                }.buttonStyle(.plain)
                                    .accessibilityLabel("Open \(item.name) from Files")
                                    .accessibilityIdentifier("home.recent." + item.id.uuidString)
                                    .studioDisabledReason(model.busy ? Self.busyReason : nil)
                            }
                        }
                    }
                }
                // Which build this is, for feedback and reports (the same text as App Settings' Version).
                Text(StudioBuildInfo.label)
                    .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    .accessibilityIdentifier("home.build")
            }
            .frame(maxWidth: 1240, alignment: .leading)
            .padding(dynamicTypeSize.isAccessibilitySize ? StudioSpace.x20 : 36)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(StudioColor.window).scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("home.projects")
        .task { await model.refreshBackupStatus() }
        .onChange(of: model.libraryProjects) { _, _ in Task { await model.refreshBackupStatus() } }
        .alert("Delete project?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { project in
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Delete project", role: .destructive) {
                deleting = nil
                Task {
                    if await model.deleteLibraryProject(project) { lastDeletedID = project.id; projectActionIssue = nil }
                    else { projectActionIssue = model.error ?? model.notice ?? "The project could not be deleted. Wait for the current work to finish, then try again." }
                }
            }
        } message: { project in
            Text("“\(project.title)” will move to Recently deleted. You can restore it there. "
                 + (project.id == model.historyProjectID ? "This also closes the open project and ends its current Undo history. " : "")
                 + "The original file in Files and saved versions will stay unchanged.")
        }
        .alert("Rename project", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Project name", text: $projectName).accessibilityIdentifier("home.rename.name")
            Button("Save") {
                guard let project = renaming else { return }
                renaming = nil
                Task { _ = await model.renameLibraryProject(project, to: projectName) }
            }.disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || projectName.count > 120)
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }
    @ViewBuilder private func projectActions(_ project: StudioLibraryProject) -> some View {
        Button("Rename", systemImage: "pencil") { renaming = project; projectName = project.title }
            .disabled(!model.canManageLibraryProjects)
            .accessibilityIdentifier("home.rename." + project.id.uuidString)
        Button("Delete project…", systemImage: "trash", role: .destructive) { deleting = project }
            .disabled(!model.canManageLibraryProjects)
            .accessibilityIdentifier("home.delete." + project.id.uuidString)
    }
    private func deletedProjectName(_ removed: StudioDeletedLibraryProject) -> some View {
        Text(removed.project.title).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
            .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
    }
    private func restoreButton(_ removed: StudioDeletedLibraryProject) -> some View {
        Button("Restore") { restoreDeleted(removed) }
            .buttonStyle(.studioSecondary).disabled(!model.canManageLibraryProjects)
            .accessibilityIdentifier("home.restore." + removed.id.uuidString)
    }
    private func undoDelete(_ removed: StudioDeletedLibraryProject) -> some View {
        Button("Undo") { restoreDeleted(removed) }
            .buttonStyle(.studioSecondary).disabled(!model.canManageLibraryProjects)
            .accessibilityIdentifier("home.delete.undo")
    }
    private func restoreDeleted(_ removed: StudioDeletedLibraryProject) {
        Task {
            if await model.restoreDeletedLibraryProject(removed) { lastDeletedID = nil; projectActionIssue = nil }
            else { projectActionIssue = model.error ?? model.notice ?? "The project could not be restored. Wait for the current work to finish, then try again." }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            Text("Polyform Slicer").font(.caption.weight(.semibold)).foregroundStyle(StudioColor.accentText)
            Text("Projects").font(.largeTitle.weight(.bold)).foregroundStyle(StudioColor.textPrimary)
        }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("home.heading")
        .onAppear {
            #if targetEnvironment(simulator)
            if StudioDataUIFixture.shared.enabled { StudioDataUIFixture.shared.markHomeVisible() }
            #endif
        }
    }
    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: StudioSpace.x12) { actionButtons }
            VStack(alignment: .leading, spacing: StudioSpace.x12) { actionButtons }
        }
    }
    private var openFromFiles: some View {
        Button("Import from Files", systemImage: "folder", action: openFiles)
            .accessibilityIdentifier("home.open")
            .accessibilityHint("Choose a model, project or sliced file.")
            .studioDisabledReason(startReason)
    }
    @ViewBuilder private var actionButtons: some View {
        // The empty library already offers import as its primary action.
        if !model.libraryProjects.isEmpty { openFromFiles.buttonStyle(.studioSecondary) }
        Button("New project", systemImage: "plus", action: create)
            .buttonStyle(StudioCapsuleButtonStyle(kind: model.libraryProjects.isEmpty ? .secondary : .primary))
            .accessibilityIdentifier("home.new").studioDisabledReason(startReason)
        StudioIconButton("Printer", symbol: "printer", identifier: "home.printer", action: printer)
        StudioIconButton("App Settings", symbol: "gearshape", identifier: "home.settings", action: settings)
    }
    private func projectTile(_ project: StudioLibraryProject) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            StudioProjectTileThumbnail(project: project, epoch: model.thumbnailEpoch)
                .padding(StudioSpace.x20).aspectRatio(4 / 3, contentMode: .fit)
                .background(StudioColor.raised)
                .clipShape(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
                .overlay(alignment: .topLeading) {
                    if project.id == model.historyProjectID {
                        Text("Current").studioFont(.footnote).foregroundStyle(StudioColor.accentText)
                            .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
                            .background(StudioColor.surface, in: Capsule()).padding(StudioSpace.x12)
                    }
                }
            Text(project.title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary).lineLimit(2, reservesSpace: true)
            Text(project.modified.formatted(.relative(presentation: .named)))
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).lineLimit(1)
        }
        .padding(StudioSpace.x12).padding(.bottom, StudioSpace.x4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
        .studioBoardDepth(radius: StudioRadius.panel)
        .contentShape(RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
    }
}

/// Workspace-only legacy tests opt out explicitly through their isolated
/// session. Production always starts in Projects, including after recovery.
enum StudioHomeLaunchPolicy {
    static var startsAtHome: Bool {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        if environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil {
            return environment["STUDIO_UI_TEST_HOME"] == "1"
        }
        #endif
        return true
    }
}


private struct StudioProjectTileThumbnail: View {
    let project: StudioLibraryProject
    let epoch: Int
    private struct LoadedAsset {
        let project: UUID, state: UUID
        let image: UIImage?
    }
    @State private var loaded: LoadedAsset?
    private var currentImage: UIImage? {
        guard loaded?.project == project.id, loaded?.state == project.stateID else { return nil }
        return loaded?.image
    }
    var body: some View {
        Group {
            if let image = currentImage { Image(uiImage: image).resizable().scaledToFit().accessibilityHidden(true) }
            else {
                // Legacy metadata is only a sparse triangle sample, not a
                // complete model. Use a calm placeholder until a real cached
                // thumbnail is available, rather than suggesting a broken mesh.
                Image(systemName: "cube.transparent")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(StudioColor.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(StudioColor.raised)
                    .accessibilityHidden(true)
            }
        }
        .task(id: "\(project.id)-\(project.stateID)-\(epoch)") {
            // Keep the same state's image visible during an epoch refresh.
            // A different state is hidden immediately by currentImage's key.
            let value = await StudioProjectThumbnailAssets.shared.image(project: project.id, state: project.stateID)
            guard !Task.isCancelled else { return }
            loaded = LoadedAsset(project: project.id, state: project.stateID, image: value)
        }
    }
}
