import Combine
import Foundation
import CoreFoundation
import Darwin
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import simd

// Bridge responses contain immutable JSON values, delivered once on main.
// No mutable Foundation objects or worker references cross this boundary.
private struct StudioResponse: @unchecked Sendable { let value: [String: Any] }
private struct StudioPreparedSlice {
    let preview: SlicePreview
    let previewURL: URL
    let reducedOverviewForUITest: Bool
    let summary: SliceSummary
    let routing: StudioCompletedRouting
    let gcode: URL
    let revision: UInt64
    let warnings: [String]
    let package: StudioPrintPackage?
    /// 0-based plate this result was sliced from (printer plate number + 1).
    let plate: Int
    /// The desktop's "Conflicts of gcode paths" text when the slice found
    /// crossing paths. A package made with them is used only after the owner
    /// confirms (StudioPackageConflict), the same as a fresh package slice.
    var sliceIdentity: StudioPlateSliceIdentity? = nil
    var projectID: UUID? = nil
    var conflict: String? = nil
    var warningTargets: [String: StudioPreviewWarningTarget] = [:]
}

/// A completed plate keeps its immutable files and verified package metadata,
/// never its potentially millions of source/GPU-preparation rows. Only the
/// currently shown result owns a materialized StudioPreparedSlice.
private struct StudioCachedPlateSlice {
    let previewURL: URL
    let previewID: UUID
    let chunkArtifact: StudioPreviewChunkArtifact?
    let layerHeights: [Double]
    let detailArchive: URL?
    let reducedOverviewForUITest: Bool
    let summary: SliceSummary
    let routing: StudioCompletedRouting
    let gcode: URL
    var revision: UInt64
    let warnings: [String]
    let package: StudioPrintPackage?
    let plate: Int
    let sliceIdentity: StudioPlateSliceIdentity?
    let projectID: UUID?
    var artifactRevision: UInt64 { sliceIdentity?.artifactRevision ?? revision }
    let conflict: String?
    let warningTargets: [String: StudioPreviewWarningTarget]

    init(_ result: StudioPreparedSlice) {
        previewURL = result.previewURL; previewID = result.preview.id
        chunkArtifact = result.preview.stream?.artifact
        layerHeights = result.preview.layerHeights; detailArchive = result.preview.detailArchive
        reducedOverviewForUITest = result.reducedOverviewForUITest
        summary = result.summary; routing = result.routing; gcode = result.gcode
        revision = result.revision; warnings = result.warnings; package = result.package
        plate = result.plate; conflict = result.conflict; warningTargets = result.warningTargets
        sliceIdentity = result.sliceIdentity; projectID = result.projectID
    }
    func prepared(_ preview: SlicePreview) -> StudioPreparedSlice {
        StudioPreparedSlice(preview: preview, previewURL: previewURL, reducedOverviewForUITest: reducedOverviewForUITest,
            summary: summary, routing: routing, gcode: gcode, revision: revision, warnings: warnings,
            package: package, plate: plate, sliceIdentity: sliceIdentity, projectID: projectID,
            conflict: conflict, warningTargets: warningTargets)
    }
    func validated(at revision: UInt64) -> Self {
        var copy = self; copy.revision = revision; return copy
    }
}

/// Recovery addresses only this workspace's UUID-named verified project.
/// Legacy sandbox paths supply identity, never a location outside this root.
private enum StudioRecoveryProject {
    /// The checkpoint may have been pruned from Projects after its Library
    /// copy was retained. An existing entry must never be a link or other type.
    static func validateCheckpointPath(_ archive: UUID, root: URL) throws {
        let invalid = StudioProblem.message("The recovery copy's location is unavailable.")
        func existsAs(_ url: URL, type: mode_t) throws -> Bool {
            var info = stat()
            if lstat(url.path, &info) == 0 {
                guard info.st_mode & mode_t(S_IFMT) == type else { throw invalid }
                return true
            }
            guard errno == ENOENT else { throw invalid }
            return false
        }
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        if try existsAs(projects, type: mode_t(S_IFDIR)) {
            _ = try existsAs(projects.appendingPathComponent(archive.uuidString + ".3mf"), type: mode_t(S_IFREG))
        }
    }

    static func resolve(_ storedPath: String, root: URL) throws -> (url: URL, relativePath: String) {
        let invalid = StudioProblem.message("The recovery record is incomplete.")
        guard !storedPath.contains("\\"),
              !storedPath.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw invalid }
        let absolute = storedPath.hasPrefix("/")
        var components = storedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if absolute { components.removeFirst() }
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              let filename = components.last, filename.hasSuffix(".3mf"),
              let id = UUID(uuidString: String(filename.dropLast(4))),
              id.uuidString.lowercased() == filename.dropLast(4).lowercased() else { throw invalid }
        let relativePath = "Projects/" + filename
        let target = root.appendingPathComponent(relativePath)
        if absolute {
            guard storedPath == target.path || isLegacyContainerPath(components) else { throw invalid }
        } else {
            guard components == ["Projects", filename] else { throw invalid }
        }
        // A linked Projects directory or target must not redirect recovery.
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        guard let directory = try? FileManager.default.attributesOfItem(atPath: projects.path),
              directory[.type] as? FileAttributeType == .typeDirectory,
              let file = try? FileManager.default.attributesOfItem(atPath: target.path),
              file[.type] as? FileAttributeType == .typeRegular else { throw invalid }
        return (target, relativePath)
    }

    private static func isLegacyContainerPath(_ components: [String]) -> Bool {
        var parts = components
        if parts.first == "private" { parts.removeFirst() }
        if parts.count == 10,
           Array(parts.prefix(5)) == ["var", "mobile", "Containers", "Data", "Application"],
           UUID(uuidString: parts[5]) != nil,
           Array(parts[6..<9]) == ["Documents", "Studio", "Projects"] { return true }
        #if targetEnvironment(simulator)
        if let index = parts.firstIndex(of: "CoreSimulator"), index > 0 {
            let tail = Array(parts[index...])
            return tail.count == 12 && tail[1] == "Devices" && UUID(uuidString: tail[2]) != nil
                && Array(tail[3..<7]) == ["data", "Containers", "Data", "Application"]
                && UUID(uuidString: tail[7]) != nil && Array(tail[8..<11]) == ["Documents", "Studio", "Projects"]
        }
        #endif
        return false
    }
}

/// The project library Home shows (see `StudioModel.library`).
@MainActor final class StudioProjectLibraryState: ObservableObject {
    @Published var projects: [StudioLibraryProject] = []
    @Published var deletedProjects: [StudioDeletedLibraryProject] = []
    @Published var issue: String?
    @Published var thumbnailEpoch = 0
}

@MainActor final class StudioModel: ObservableObject {
    // Owned by this model, so panel reconstruction reuses subscriptions. The
    // signals retain no model; panel actions still use their current owner.
    private(set) lazy var globalSettingsPanelChanges = StudioSettingsModelObservation(global: self)
    private(set) lazy var scopedSettingsPanelChanges = StudioSettingsModelObservation(scoped: self)
    @Published var workspace: StudioWorkspace = .prepare {
        didSet {
            if workspace != oldValue {
                workspaceNavigationRevision &+= 1
                canvasFieldCommits.cancelTransition()
                if oldValue == .preview {
                    resliceLayerHeight = nil
                    if liveSliceRevision != nil { clearShownSlice() }
                }
            }
        }
    }
    private var workspaceNavigationRevision: UInt64 = 0

    /// Home is outside the workspace enum but still represents explicit navigation.
    func workspaceWillShowHome() {
        cancelPreviewLoad()
        if liveSliceRevision != nil { clearShownSlice() }
    }
    @Published var title = "Untitled project"
    /// The recovery copy on this iPad is behind the latest change. Published
    /// only when it actually changes: saves and edits set it repeatedly, and
    /// each publication redraws the workspace.
    var dirty = false { willSet { if newValue != dirty { objectWillChange.send() } } }
    /// The project changed since it was opened or last saved to Files. The
    /// automatic recovery copy does not clear this: it protects against a
    /// crash, not against opening another project over this work.
    private(set) var changedSinceExport = false { willSet { if newValue != changedSinceExport { objectWillChange.send() } } }
    /// True only while a project is being opened or restored: the project on
    /// screen is about to be replaced, so editing it can't work. Nothing else
    /// disables controls; other actions queue (see `StudioActionLane`).
    var busy: Bool { replacingProject }
    @Published private(set) var replacingProject = false
    /// An action runs or waits its turn. Never used to disable controls. Not
    /// part of the model's publication: every edit flips it twice, which
    /// redrew the whole workspace; the few readers use `workingChanges`.
    private(set) var working = false {
        didSet { if working != oldValue { workingChanges.send(working); workingState.working = working } }
    }
    let workingChanges = PassthroughSubject<Bool, Never>()
    /// `working` for views that show it (the viewport suspends rotation
    /// handles), observed by them alone.
    let workingState = StudioWorkingState()
    /// Work has been running longer than the progress delay: show `status`
    /// with a spinner. Quick actions never set it, so nothing flickers.
    @Published private(set) var activityVisible = false
    @Published var initialized = false
    /// The running action's fraction and live line, published on their own
    /// so a native progress tick redraws only the views that show them.
    let activityProgress = StudioActivityProgress()
    var progress: Double {
        get { activityProgress.fraction }
        set { activityProgress.set(fraction: newValue) }
    }
    private var statusRevision: UInt64 = 0
    private var errorRevision: UInt64 = 0
    private var autosaveFailure: (errorRevision: UInt64, statusRevision: UInt64)?
    @Published var status = "Loading print profiles…" { didSet { statusRevision &+= 1 } }
    @Published var error: String? {
        didSet {
            errorRevision &+= 1
            fileFailureDetails = nil
            // The reach numbers belong to one refusal; any other message (or none) retires them.
            if let reach = nozzleReach, reach.message != error { nozzleReach = nil }
        }
    }
    private(set) var fileFailureDetails: String?

    /// The last slice was refused by the nozzle-range check: what crossed which line, by how much.
    @Published private(set) var nozzleReach: StudioNozzleReachFailure?
    /// A short, non-blocking note: why a queued action didn't run ("Nothing
    /// more to undo"). Shown once on the canvas; it clears itself.
    /// Any other notice, or none, drops `noticeStays` and `noticeAction`.
    @Published var notice: String? {
        didSet { if notice == nil || notice != oldValue { noticeStays = false; noticeAction = nil } }
    }
    /// The notice is an import note (what an open or add changed): it stays
    /// until dismissed instead of clearing itself (UX #15).
    @Published var noticeStays = false
    /// The notice's one button, such as "Restore to inches" after an import
    /// that converted units. Cleared with the notice.
    @Published var noticeAction: StudioNoticeAction? = nil
    /// The 3MF file in Files this project was opened from, which plain Save
    /// writes back to (see `canSaveInPlace`).
    @Published private(set) var projectFile: StudioProjectFileLink?
    /// Home's project list, published on its own: autosave updates it about
    /// ten seconds after each edit, and through the model each update redrew
    /// the whole open workspace (a hitch mid-scroll).
    let library = StudioProjectLibraryState()
    private(set) var libraryProjects: [StudioLibraryProject] {
        get { library.projects }
        set { library.projects = newValue }
    }
    var deletedLibraryProjects: [StudioDeletedLibraryProject] { library.deletedProjects }
    /// Home mutations never compete with a document operation or uncommitted editor.
    var canManageLibraryProjects: Bool {
        initialized && !busy && !slicing && !needsDocumentRefresh &&
            !hasPendingOwnSettings && settingsDraft?.hasChanges != true
    }
    private(set) var thumbnailEpoch: Int {
        get { library.thumbnailEpoch }
        set { library.thumbnailEpoch = newValue }
    }
    private var thumbnailTask: Task<Void, Never>?
    private func scheduleCurrentProjectThumbnail() {
        guard !dirty, !recoveryPending, let project = libraryProjects.first(where: { $0.id == historyProjectID }),
              !project.isEmpty, !meshes.isEmpty else { return }
        thumbnailTask?.cancel()
        let projectID = project.id, stateID = project.stateID, storage = root, sourceMeshes = meshes
        thumbnailTask = Task.detached(priority: .utility) { [weak self] in
            guard let png = StudioProjectThumbnailRaster.png(sourceMeshes), !Task.isCancelled,
                  StudioProjectThumbnailAssets.publish(png, project: projectID, state: stateID, root: storage) else { return }
            await MainActor.run { [weak self] in
                guard let self, self.libraryProjects.contains(where: { $0.id == projectID && $0.stateID == stateID }) else { return }
                self.thumbnailEpoch &+= 1
            }
        }
    }
    private(set) var libraryIssue: String? {
        get { library.issue }
        set { library.issue = newValue }
    }
    /// Folders whose files Save never writes back to: Studio's own storage
    /// and temporary copies (Open in Studio's Inbox). Unit tests narrow it.
    var unsavableFolders: [URL]
    /// Save can write the project back to the 3MF it was opened from in
    /// Files. False for a G-code view, the sample, an imported model, a new
    /// or empty project: those offer Save copy instead.
    var canSaveInPlace: Bool { projectFile != nil && hasObjects && gcodeViewer == nil && initialized }
    @Published var objects: [StudioObject] = []
    /// Layer markers (pause, filament change, G-code) per plate, 0-based.
    @Published private(set) var layerMarkers: [Int: [StudioLayerMarker]] = [:]
    @Published var meshes: [SceneMesh] = [] { didSet { rotationInputCache = nil } }
    func usesDisplayProxy(objectID: String, instanceID: String? = nil) -> Bool {
        meshes.contains { $0.objectID == objectID && (instanceID == nil || $0.instanceID == instanceID) && $0.volumeType == 0 && $0.isDisplayProxy }
    }
    @Published private(set) var prepareFramingRequest: StudioPrepareFramingRequest?
    /// Colour paint in the project, drawn on the canvas outside paint mode.
    /// The engine sends it only when it differs from `colourPaintToken`.
    @Published private(set) var colourPaint: [StudioColourPaint] = []
    /// Add to object › From File… asks the window for the Files picker.
    @Published var volumeFileRequest: StudioVolumeFileRequest?
    /// Add to object › Text… asks the window for the text sheet.
    @Published var textRequest: StudioTextRequest?
    /// The Simplify panel (desktop's Simplify model dialog) for one object.
    @Published var simplifyRequest: StudioSimplifyRequest?
    /// What a just-imported model needs: a repair, or simplifying (desktop's
    /// object-list warning and its "more than 1M triangles" suggestion).
    @Published var modelAdvice: [StudioModelAdvice] = []
    /// A chosen SVG waiting for its size and place.
    @Published var svgRequest: StudioSVGRequest?
    /// Import STEP or Colours, waiting for an answer (StudioImportSheets.swift).
    @Published private(set) var importQuestion: StudioImportQuestion?
    /// Unit tests answer the import questions here; nil asks on screen.
    var importAnswerer: (@MainActor (StudioImportQuestion) async -> StudioImportAnswer)?
    private var importContinuation: (id: UUID, continuation: CheckedContinuation<StudioImportAnswer, Never>)?
    /// The question whose sheet is on screen (a sheet that can't present
    /// never says so, and its import is canceled instead of waiting).
    private var importQuestionShown: UUID?
    /// An open, an add or a colour read the core can stop: the Stop control
    /// shows this label ("Opening"), as it does while slicing.
    @Published private(set) var importStopLabel: String?
    /// Stop was tapped: the rest of the chosen files aren't imported either.
    private var importStopped = false
    private(set) var colourPaintToken = ""
    /// The primary selection: the object bar, the plate switch and the
    /// one-object tools act on it. Setting it keeps `selectedObjectIDs` in step.
    @Published var selectedObjectID: String? {
        didSet {
            if selectedObjectID != oldValue {
                selectedInstanceID = selectedObject?.instances.first?.id
                canvasFieldCommits.cancelTransition()
                // A different owner cannot accept the previous field's draft,
                // including an end-edit callback before SwiftUI re-renders.
                StudioNumericField.cancelCompactEditing()
            }
            if focusedVolumeID != nil, selectedObjectID != oldValue { focusedVolumeID = nil }
            if focusedRangeID != nil, selectedObjectID != oldValue { focusedRangeID = nil }
            guard let id = selectedObjectID else { if !selectedObjectIDs.isEmpty { selectedObjectIDs = [] }; return }
            if !selectedObjectIDs.contains(id) { selectedObjectIDs = [id] }
            else if selectedObjectIDs.last != id { selectedObjectIDs.removeAll { $0 == id }; selectedObjectIDs.append(id) }
        }
    }
    /// Instance identity belongs to the single selection. Object/part settings
    /// remain shared by copies, but placement, deletion and tool frames do not.
    @Published private(set) var selectedInstanceID: String? {
        didSet {
            guard selectedInstanceID != oldValue else { return }
            canvasFieldCommits.cancelTransition()
            StudioNumericField.cancelCompactEditing()
            focusedVolumeID = nil; focusedRangeID = nil
        }
    }
    /// Multi-select (spec lay-on-face-and-multiselect §2.1): every selected
    /// object in the order picked; the last is the primary.
    @Published private(set) var selectedObjectIDs: [String] = [] {
        didSet {
            if selectedObjectIDs != oldValue {
                canvasFieldCommits.cancelTransition()
                StudioNumericField.cancelCompactEditing()
            }
        }
    }
    /// Touch "Select multiple": canvas taps add or remove objects.
    @Published var multiSelectMode = false
    /// The part of the selected object being edited (its row in Objects); nil
    /// edits the whole object.
    @Published var focusedVolumeID: String? { didSet { if focusedVolumeID != nil { focusedRangeID = nil } } }
    /// The height range of the selected object being edited (its row in Objects).
    @Published var focusedRangeID: String? { didSet { if focusedRangeID != nil { focusedVolumeID = nil } } }
    @Published var canUndo = false
    @Published var canRedo = false
    /// The names of the core's undo steps ("Delete Cube") for the Edit menu,
    /// the Undo button and "Undid …" (canvas batch; StudioCanvasToolbar.swift).
    @Published private(set) var undoHistory = StudioUndoHistory()
    /// The canvas tool that is on (Move, Rotate, Scale, Lay on face); see
    /// StudioCanvasMode in StudioCanvasToolbar.swift for the rules.
    @Published var canvasMode: StudioCanvasMode = .select {
        didSet { if canvasMode != oldValue { canvasFieldCommits.cancelTransition() } }
    }
    /// Only canvas field edits hold a requested tool change; engine work keeps
    /// using the existing serial action lane.
    let canvasFieldCommits = StudioCanvasFieldCommitBoundary()
    @Published var preview: SlicePreview?
    /// The preview's current layer, published on its own: dragging the layer
    /// slider changes it many times a second, and through the model each step
    /// redrew the whole workspace instead of just the preview.
    let previewLayer = StudioPreviewLayerSelection()
    var layerIndex: Int {
        get { previewLayer.index }
        set { previewLayer.set(newValue) }
    }
    @Published var summary: SliceSummary?
    /// Desktop's preview-only G-code: a file shown in Preview instead of the
    /// project's slice, which comes back when it closes.
    @Published private(set) var gcodeViewer: StudioGcodeViewer?
    /// The opened G-code's private copy, kept while it is shown (its G-code window reads it).
    private var gcodeViewerStaging: URL?
    /// The G-code file behind the preview shown now: an opened file, else the slice's.
    var previewGcodeFile: URL? {
        // A sliced 3MF's plate G-code is taken out into the preview folder.
        gcodeViewer != nil ? gcodeViewerStaging.flatMap { folder in
            [folder, folder.appendingPathComponent("preview")].lazy.compactMap { place in
                try? FileManager.default.contentsOfDirectory(at: place, includingPropertiesForKeys: nil).first { $0.pathExtension.lowercased() == "gcode" }
            }.first
        } : shownPreparedSlice?.gcode
    }
    private var projectPreviewBeforeGcode: (preview: SlicePreview?, summary: SliceSummary?, layer: Int)?
    @Published private(set) var completedRouting: StudioCompletedRouting?
    @Published private(set) var routingState = StudioRoutingState()
    /// The shown slice's own warnings (Preview's warning card). What opening
    /// the project changed is never here: that is `importNotes`.
    @Published var warnings: [String] = []
    var previewWarningTargets: [String: StudioPreviewWarningTarget] {
        guard gcodeViewer == nil, let shown = shownPreparedSlice, shown.preview.id == preview?.id,
              shown.plate == plateLayout.active else { return [:] }
        return shown.warningTargets
    }
    var previewWarningOwner: UUID? {
        guard workspace == .preview, !needsDocumentRefresh, !waitingForCurrentPreview,
              sliceRevision == revision, !previewWarningTargets.isEmpty else { return nil }
        return preview?.id
    }
    /// What opening this project changed or left out (the core's document
    /// notes, all written while it read the file): calm notes shown once on
    /// Prepare's canvas (`pendingImportNotes`) and from the project menu.
    @Published private(set) var importNotes: [StudioImportNote] = [] {
        didSet { importNotesSignature = StudioImportNoteMemory.signature(importNotes) }
    }
    /// The project menu brought this project's notes back: they open with details shown.
    var importNotesRequested: Bool { !importNotes.isEmpty && importNotesRequestedFor == historyProjectID }
    @Published private var importNotesRequestedFor: UUID?
    /// The notes still to show for this project: empty once they were put away
    /// (remembered per project, across relaunches, until its notes change).
    var pendingImportNotes: [StudioImportNote] {
        guard !importNotes.isEmpty else { return [] }
        let fingerprint = StudioImportNoteMemory.fingerprint(project: historyProjectID, signature: importNotesSignature)
        guard !dismissedImportNotes.contains(fingerprint) else { return [] }
        // The saved slice is expected to be regenerated. Keep that information
        // in Project notes, and open the card automatically for changes to the project.
        return importNotesRequested ? importNotes : importNotes.filter { !$0.isSavedSliceNote && !$0.containsOnlyPrinterDetails }
    }
    /// Puts this project's notes away; the project menu brings them back.
    func dismissImportNotes() {
        importNotesRequestedFor = nil
        guard !importNotes.isEmpty else { return }
        let fingerprint = StudioImportNoteMemory.fingerprint(project: historyProjectID, signature: importNotesSignature)
        dismissedImportNotes = StudioImportNoteMemory.remembering(fingerprint, in: dismissedImportNotes)
        UserDefaults.standard.set(dismissedImportNotes, forKey: StudioImportNoteMemory.defaultsKey)
    }
    /// Project menu › Project notes: shows them again, details open.
    func showImportNotes() {
        guard !importNotes.isEmpty else { return }
        let fingerprint = StudioImportNoteMemory.fingerprint(project: historyProjectID, signature: importNotesSignature)
        if dismissedImportNotes.contains(fingerprint) {
            dismissedImportNotes.removeAll { $0 == fingerprint }
            UserDefaults.standard.set(dismissedImportNotes, forKey: StudioImportNoteMemory.defaultsKey)
        }
        importNotesRequestedFor = historyProjectID
    }
    @Published var effectiveSettings: [String: String] = [:] {
        didSet {
            if oldValue["filament_colour"] != effectiveSettings["filament_colour"] { syncedFilamentOrigin = nil }
        }
    }
    @Published private(set) var settingDefinitions: [StudioSettingDefinition] = []
    /// The profile selection on screen (see `refreshShownSelection`).
    @Published private(set) var selection = ProfileSelection() {
        didSet {
            if oldValue.printer != selection.printer || oldValue.filaments != selection.filaments { syncedFilamentOrigin = nil }
            if oldValue.process != selection.process, !oldValue.process.isEmpty { previousProcess = oldValue.process }
            for (index, name) in oldValue.filaments.enumerated()
            where !name.isEmpty && selection.filaments.indices.contains(index) && selection.filaments[index] != name {
                previousFilaments[index] = name
            }
        }
    }
    /// The process preset used before the current one, and each filament
    /// slot's (Compare Presets' default right side).
    private(set) var previousProcess: String?
    private(set) var previousFilaments: [Int: String] = [:]
    /// Applied values that differ from the current presets (orange labels and
    /// reset arrows). Refreshed with the settings; empty when it can't be read.
    @Published private(set) var presetDifference = StudioPresetDifference()
    /// Bambu Studio's dependent-setting rules for the project's current settings.
    @Published private(set) var settingRules = StudioSettingRules.none
    /// Keys an object can have its own value for (the core's `model_scopes.object`).
    @Published private(set) var objectSettingKeys: [String] = []
    /// What a solid part and a modifier may override (spec §4.9).
    @Published private(set) var partSettingKeys: [String] = []
    @Published private(set) var modifierSettingKeys: [String] = []
    @Published var catalog = ProfileCatalogState() {
        // The printer names a slot's filament by ID; the loaded profiles say what that ID is called and who makes it.
        didSet { let names = StudioFilamentNames(presets: catalog.filaments); if names != filamentNames { filamentNames = names } }
    }
    /// Filament names and makers by the ID a printer reports for a slot (from the loaded profiles).
    @Published private(set) var filamentNames = StudioFilamentNames()
    private struct ProjectCatalogKey: Equatable {
        let printer: String
        let process: String
        let inheritedMachineContext: [String?]

        init(_ selection: ProfileSelection, config: [String: String]) {
            printer = selection.printer
            process = selection.process
            inheritedMachineContext = ["inherits_group", "filament_type", "printer_model", "printer_variant", "nozzle_diameter"]
                .map { config[$0] }
        }
    }
    private var projectCatalogKey: ProjectCatalogKey?
    @Published var exportItem: StudioExport?
    @Published var showExporter = false
    @Published private(set) var printPackage: StudioPrintPackage?
    @Published private(set) var packageExportRequest: StudioPackageExportRequest?
    private var packageExportStartedAt: Date?
    private var gcodeExportStartedAt: Date?
    @Published private(set) var preparingPackage = false
    @Published private(set) var packagePickerPresentedID: UUID?
    @Published private(set) var needsDocumentRefresh = false
    private var openCommitUnresolved = false
    private static let unresolvedOpenMessage = "The active project could not be confirmed. Close and reopen Polyform Slicer before editing or saving."
    /// A settings read failed after the core had already changed. The next edit
    /// reads them again before it builds on what is on screen.
    private var settingsRefreshPending = false
    let previewResourceRetirement = StudioPreviewResourceRetirement()
    @Published private(set) var slicing = false
    @Published private(set) var displayMeshSampled = false
    @Published private(set) var profileMappingIssue: String?
    /// Bambu's plate list from the engine: grid origins, membership, settings.
    @Published private(set) var plateLayout = StudioPlateLayout()
    /// Native snapshot ownership, separate from an optimistic plate tap.
    private var appliedPlateIndex = 0
    @Published private(set) var preparePrimeTowers: [StudioPreparePrimeTower] = []
    /// The plate the current preview, estimate, G-code and package describe.
    @Published private(set) var slicedPlate: Int?
    /// A verified edit retired all output authority, but its plate still has
    /// the last completed toolpaths available for inspection.
    @Published private var liveSliceRevision: UInt64?
    private var liveSliceOperation: UUID?
    private(set) var liveSlicePreviousPreviewID: UUID?
    var hasStaleLivePreview: Bool {
        liveSliceRevision != nil && workspace == .preview && gcodeViewer == nil &&
            slicedPlate == plateLayout.active && preview != nil
    }
    private var previewHasPendingEdits: Bool {
        settingsDraft?.hasChanges == true || hasPendingOwnSettings || !pendingSelectionEdits.isEmpty
    }
    var waitingForCurrentPreview: Bool {
        hasStaleLivePreview || (workspace == .preview && gcodeViewer == nil &&
            slicedPlate == plateLayout.active && preview != nil && previewHasPendingEdits)
    }
    var liveSliceRequest: UInt64? {
        guard hasStaleLivePreview, canSlice, activeSliceProblem == nil, !previewHasPendingEdits else { return nil }
        return liveSliceRevision
    }
    /// The height Preview showed when an edit made there (a pause marker, say)
    /// put its slice out of date: the same plate's next slice opens at the
    /// layer nearest it instead of the top. Cleared on leaving Preview.
    private var resliceLayerHeight: (plate: Int, project: UUID, z: Double)?
    /// The last Slice plate that failed or was stopped (`activeSliceProblem`).
    @Published private(set) var sliceProblem: StudioSliceProblem?
    /// Estimates of every plate sliced at the current revision (Slice all).
    @Published private(set) var plateSummaries: [Int: SliceSummary] = [:]
    private var plateCache: [Int: StudioCachedPlateSlice] = [:]
    func plateHasSliceWarnings(_ index: Int) -> Bool {
        guard let cached = plateCache[index], cached.revision == revision else { return false }
        return !cached.warnings.isEmpty
    }
    private var shownPreparedSlice: StudioPreparedSlice?
    private var previewLoadToken = UUID()
    private var previewLoaderTask: Task<StudioSliceOutput, Error>?
    private var previewPreparationTask: Task<SlicePreview, Error>?
    private var slicePreparationTask: Task<SlicePreview, Error>?
    @Published private(set) var loadingPlatePreview: Int?
    private struct PreviewLoadOwner {
        let token: UUID
        let project: UUID
        let generation: Int
        let revision: UInt64
        let activePlate: Int
        let workspace: StudioWorkspace
        let navigationRevision: UInt64
    }
    private var revision: UInt64 = 0
    /// The engine's document revision: any edit changes it (Measure drops its picks then).
    var documentRevision: UInt64 { revision }
    /// The core's identity of the display geometry `meshes` shows.
    private var geometryToken: String?
    private var translatedMeshBases: [String: StudioSceneTranslationBase] = [:]
    private var poseMeshBases: [String: StudioScenePoseBase] = [:]
    private var savedFilesMetadataTask: Task<Void, Never>?
    private var sliceRevision: UInt64?
    private(set) var gcodeURL: URL?
    private var sliceOperation: UUID?
    private var sliceStartedAt: Date?
    private var usageSliceOperation: UUID?
    private let recordUsage: StudioUsageSharing.ActivityRecorder
    /// Slice all reports one overall progress across its plates.
    private var sliceProgressRange: (offset: Double, span: Double, prefix: String)?
    private let root: URL
    @Published private(set) var backupIsCurrent = false
    @Published private(set) var historyBytes: Int64?
    private var backupStatusRequest = UUID()
    private static var backupStatusKey: String {
        let session = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:))
        return "studio.projects.confirmedBackupIndex" + (session.map { "." + $0.uuidString } ?? "")
    }
    /// Recent projects (desktop's Home page list): the empty canvas and the project menu.
    let recent: StudioRecentProjects
    private var recentWatch: AnyCancellable?
    private let bridge: StudioBridge
    private let sliceOutputLoader: @Sendable (URL, UInt64) async throws -> StudioSliceOutput
    private let responseInterceptor: (@MainActor ([String: Any], [String: Any]) -> [String: Any])?
    private let startupAfterLibrary: (@MainActor () async -> Void)?
    private let groupingPreflightAfterApply: (@MainActor () async -> Void)?
    private var startAttempted = false
    /// Every project action, in order, one at a time.
    let lane: StudioActionLane
    /// The running action's latest progress text, shown once progress is visible.
    private var pendingStatus: String?
    /// The running slice was stopped by an edit: say nothing about it.
    private var sliceStoppedForEdit = false
    /// Profile edits waiting their turn, shown at once (optimistic chips and
    /// colours). Re-applied over each refreshed configuration until they run.
    private var pendingSelectionEdits: [(id: UUID, edit: StudioSelectionEdit)] = []
    private var syncedFilamentOrigin: StudioSyncedFilamentOrigin?
    private var appliedSelection = ProfileSelection()
    private var appliedColors: String?
    private var recoveryPending = false
    private var autosaveSchedule: StudioAutosaveSchedule
    private var autosaveTimer: Task<Void, Never>?
    private var pendingRecoveryRequiresFull = false
    private var autosaveBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// `StudioImportNoteMemory.signature` of `importNotes`, kept with them.
    private var importNotesSignature = ""
    /// Projects whose import notes were put away (`StudioImportNoteMemory`).
    @Published private var dismissedImportNotes =
        UserDefaults.standard.stringArray(forKey: StudioImportNoteMemory.defaultsKey) ?? []
    /// The revision a pending project copy for Files describes.
    private var projectExportRevision: UInt64?
    /// The last recovery record written, so a Files save can update it.
    private var recoveryRecord: [String: String]?
    private struct TranslationCheckpoint: Sendable {
        let projectID: UUID
        let archiveID: UUID
        let checksum: String
        let scene: StudioTranslationRecovery.Checkpoint
    }
    private var translationCheckpoint: TranslationCheckpoint? {
        didSet { if translationCheckpoint == nil { poseRecoverySettings = [:] } }
    }
    private var poseRecoverySettings: [String: String] = [:]
    /// Native dirty is relative to its full 3MF; this revision is also safe
    /// in the smaller, atomically published translation journal.
    private var durableTranslationRevision: UInt64?
    @Published private(set) var historyProjectID = UUID() {
        didSet {
            if oldValue != historyProjectID {
                importedStockPrinter = nil
                syncedFilamentOrigin = nil; automaticPrinterOrigin = nil
                invalidateSliceArtifacts()
            }
        }
    }
    /// The Process tab's pending edits. Desktop applies an edit straight away,
    /// so Slice, Print and export apply a clean draft first; a draft with
    /// errors blocks them (StudioSettingsDraft.sliceBlockMessage).
    weak var settingsDraft: StudioSettingsDraft?
    /// Typed object/part/range values outlive sidebar selection and presentation.
    struct OwnSettingsEdit {
        let token = UUID()
        let generation: Int
        let target: StudioOwnSettingsTarget
        let key: String
        let raw: String
        let value: String
        let definition: StudioSettingDefinition
    }
    @Published private(set) var ownSettingsEdits: [String: OwnSettingsEdit] = [:]
    private var ownSettingsCommit: Task<Bool, Never>?
    private var scopedSettingsSessions: [String: StudioScopedSettingsSession] = [:]
    var hasPendingOwnSettings: Bool {
        !ownSettingsEdits.isEmpty || scopedSettingsSessions.values.contains { $0.draft.hasChanges }
    }

    func liveScopedTarget(_ session: StudioScopedSettingsSession) -> StudioOwnSettingsTarget? {
        guard session.generation == lane.generation, session.projectID == historyProjectID,
              let object = objects.first(where: { $0.id == session.target.object.id }) else { return nil }
        let volume = session.target.volume.flatMap { target in object.volumes.first { $0.id == target.id } }
        let range = session.target.range.flatMap { target in object.layerRanges.first { $0.id == target.id } }
        guard (session.target.volume == nil || volume != nil), (session.target.range == nil || range != nil) else { return nil }
        // Every object of a several-object edit must still be there.
        let others = session.target.others.compactMap { other in objects.first { $0.id == other.id } }
        guard others.count == session.target.others.count else { return nil }
        return .init(object: object, volume: volume, range: range, others: others)
    }

    func scopedSettingsValues(_ session: StudioScopedSettingsSession) throws -> StudioScopedSettingsValues.Resolution {
        guard let target = liveScopedTarget(session) else { throw StudioProblem.message("That object or part is no longer available.") }
        let own = target.range?.ownSettings ?? target.volume?.ownSettings ?? target.object.ownSettings
        return try StudioScopedSettingsValues.resolve(global: effectiveSettings,
            object: target.volume != nil || target.range != nil ? target.object.ownSettings : [:],
            own: own, definitions: settingDefinitions)
    }

    func scopedSettingsSession(for target: StudioOwnSettingsTarget) -> StudioScopedSettingsSession {
        let key = historyProjectID.uuidString + "/\(lane.generation)/" + target.id
        if let session = scopedSettingsSessions[key] { refreshScopedSession(session); return session }
        let session = StudioScopedSettingsSession(target: target, generation: lane.generation, projectID: historyProjectID)
        refreshScopedSession(session)
        // Forward only what the model reads from this draft (hasPendingOwnSettings,
        // ownSettingsBlockMessage), not each keystroke: every forward redrew every
        // view observing the model. The form observes its draft itself.
        let draft = session.draft
        session.observation = draft.objectWillChange.receive(on: DispatchQueue.main)
            .compactMap { [weak draft] _ in draft.map { StudioModel.scopedDraftState($0) } }
            .prepend(StudioModel.scopedDraftState(draft))
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
        scopedSettingsSessions[key] = session
        return session
    }

    /// A target draft as the model reads it: pending edits and, while pending,
    /// what blocks applying them. Will-change fires before an edit is stored,
    /// so the forward above reads it on the next main-queue turn.
    private struct ScopedDraftState: Equatable {
        let pending: Bool
        let issue: String?
        let firstError: String?
    }
    private static func scopedDraftState(_ draft: StudioSettingsDraft) -> ScopedDraftState {
        guard draft.hasChanges else { return ScopedDraftState(pending: false, issue: nil, firstError: nil) }
        return ScopedDraftState(pending: true, issue: draft.contextIssue,
                                firstError: draft.firstErrorKey.map { draft.definition(for: $0)?.title ?? $0 })
    }

    private func refreshScopedSession(_ session: StudioScopedSettingsSession) {
        guard let target = liveScopedTarget(session) else { return }
        let values: StudioScopedSettingsValues.Resolution
        do { values = try scopedSettingsValues(session) }
        catch {
            let message = "This object's imported settings contain an invalid nozzle value. Reopen the project or reset that setting before editing."
            if session.issue != message { session.issue = message }
            return
        }
        if session.issue != nil { session.issue = nil }
        if target.range != nil { session.allowedKeys = Set(partSettingKeys).union(["layer_height"]) }
        else if let volume = target.volume {
            session.allowedKeys = Set(volume.kind == .modifier ? modifierSettingKeys : volume.kind == .part ? partSettingKeys : [])
        } else { session.allowedKeys = Set(objectSettingKeys) }
        let definitions = settingDefinitions.filter { session.allowedKeys.contains($0.key) }
        if session.draft.baseline != values.effective || session.draft.definitions != definitions
            || session.draft.materialCount != selection.filaments.count || session.draft.contextIssue != nil {
            session.draft.begin(values: values.effective, definitions: definitions, materialCount: selection.filaments.count)
        }
    }

    func scopedSettingIsOverridden(_ key: String, index: Int?, session: StudioScopedSettingsSession) -> Bool {
        guard let target = liveScopedTarget(session) else { return false }
        // Several objects: marked (and resettable) when any of them has its own value.
        if !target.others.isEmpty { return ([target.object] + target.others).contains { $0.ownSettings[key] != nil } }
        guard let value = (target.range?.ownSettings ?? target.volume?.ownSettings ?? target.object.ownSettings)[key] else { return false }
        // TabPrintLayer keeps this mandatory key even at the parent's value,
        // and marks it modified only when its numeric value differs.
        if target.range != nil, key == "layer_height",
           let inherited = target.object.ownSettings[key] ?? effectiveSettings[key],
           let own = Double(value), let parent = Double(inherited), own.isFinite, parent.isFinite {
            return own != parent
        }
        guard let index, settingDefinitions.first(where: { $0.key == key })?.nullable == true else { return true }
        let values = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        return values.indices.contains(index) && values[index] != "nil"
    }

    @discardableResult
    func updateScopedSettings(_ session: StudioScopedSettingsSession) async -> Bool {
        guard session.issue == nil, let submission = session.draft.prepareSubmission() else { return !session.draft.hasChanges && session.issue == nil }
        var committed = false
        await perform("Updating object settings…", resourceScope: .settings) {
            guard let target = liveScopedTarget(session) else { throw StudioProblem.message("That object or part is no longer available.") }
            let resolved = try scopedSettingsValues(session)
            guard session.draft.canApply(submission, values: resolved.effective, materialCount: selection.filaments.count),
                  Set(submission.changedValues.keys).isSubset(of: session.allowedKeys) else {
                throw StudioProblem.message("This object's settings changed while editing. Review or discard its pending changes.")
            }
            let own = target.range?.ownSettings ?? target.volume?.ownSettings ?? target.object.ownSettings
            let values = try StudioScopedSettingsValues.serialize(resolved: resolved.effective, inherited: resolved.inherited,
                own: own, changedValues: submission.changedValues, indexedEdits: submission.indexedEdits, definitions: settingDefinitions)
            var wire: [String: Any] = ["object_id": target.object.id]
            if let volume = target.volume { wire["volume_id"] = volume.id }
            if let range = target.range { wire["range"] = [range.from, range.to] }
            // Several objects: the edited settings get the shown object's new values on each, one undo step.
            guard target.others.count < Self.ownSettingsTargetLimit else {
                throw StudioProblem.message("Select up to \(Self.ownSettingsTargetLimit) objects to change their settings together.")
            }
            let targets = [wire] + target.others.map { ["object_id": $0.id] as [String: Any] }
            let result = try await command(["command": "model_settings", "targets": targets, "set": values, "mesh": false], didSucceed: {
                committed = true
                session.draft.acknowledge(submission, values: resolved.effective.merging(submission.changedValues) { _, new in new })
            })
            if let adjusted = result["adjusted"] as? String { notice = adjusted }
            if Self.jsonBoolean(result["changed"]) != false { try await saveRecovery() }
        }
        return committed
    }

    func resetScopedSettings(_ session: StudioScopedSettingsSession, items: [(key: String, index: Int?)]) async {
        guard !session.draft.hasChanges, let target = liveScopedTarget(session) else { return }
        let own = target.range?.ownSettings ?? target.volume?.ownSettings ?? target.object.ownSettings
        var set: [String: String] = [:], erase: Set<String> = []
        for (key, group) in Dictionary(grouping: items, by: \.key) {
            // Several objects: the setting follows Global again on each of them.
            if !target.others.isEmpty { erase.insert(key); continue }
            guard let stored = own[key] else { continue }
            if group.allSatisfy({ $0.index != nil }), settingDefinitions.first(where: { $0.key == key })?.nullable == true {
                var values = stored.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                for item in group {
                    if let index = item.index, values.indices.contains(index) { values[index] = "nil" }
                }
                if values.allSatisfy({ $0 == "nil" }) { erase.insert(key) }
                else { set[key] = values.joined(separator: ",") }
            } else { erase.insert(key) }
        }
        let others = target.others.map(\.ownSettings)
        _ = await setObjectSettings(target.object, volume: target.volume, range: target.range, others: target.others, set: set,
                                    remove: erase.sorted(), expectedGeneration: session.generation, validate: {
            guard !session.draft.hasChanges, let current = self.liveScopedTarget(session) else { return false }
            return (current.range?.ownSettings ?? current.volume?.ownSettings ?? current.object.ownSettings) == own
                && current.others.map(\.ownSettings) == others
        })
    }

    func ownSettingsRaw(_ key: String, target: StudioOwnSettingsTarget) -> String? {
        let edit = ownSettingsEdits[target.id + "/" + key]
        return edit?.generation == lane.generation ? edit?.raw : nil
    }

    func setOwnSettingsDraft(_ raw: String, key: String, target: StudioOwnSettingsTarget,
                             definition: StudioSettingDefinition, percent: Bool, generation: Int) {
        // A focus callback from a removed field must never bind to the next project.
        guard generation == lane.generation, ownSettingsTargetExists(target) else { return }
        ownSettingsEdits[target.id + "/" + key] = OwnSettingsEdit(generation: generation,
            target: target, key: key, raw: raw, value: raw + (percent ? "%" : ""), definition: definition)
    }

    func ownSettingsKeys(_ target: StudioOwnSettingsTarget) -> Set<String> {
        let stored = target.range?.ownSettings ?? target.volume?.ownSettings ?? target.object.ownSettings
        let pending = ownSettingsEdits.values.filter {
            $0.generation == lane.generation && $0.target.id == target.id
        }.map(\.key)
        return Set(stored.keys).union(pending)
    }

    /// The engine takes 64 targets in one object-settings edit.
    static let ownSettingsTargetLimit = 64

    private func ownSettingsTargetExists(_ target: StudioOwnSettingsTarget) -> Bool {
        guard let object = objects.first(where: { $0.id == target.object.id }) else { return false }
        guard target.others.allSatisfy({ other in objects.contains { $0.id == other.id } }) else { return false }
        if let volume = target.volume, !object.volumes.contains(where: { $0.id == volume.id }) { return false }
        if let range = target.range, !object.layerRanges.contains(where: { $0.id == range.id }) { return false }
        return true
    }

    /// Only a successful document snapshot can retire a deleted target's edits.
    /// This covers deletion, undo/redo, cut/split and changed range identities.
    /// Edits left from a replaced project can never apply (replacement first
    /// flushes them), so they go too rather than blocking Slice unseen.
    private func discardRemovedOwnSettingsTargets() {
        let removed = ownSettingsEdits.filter {
            $0.value.generation != lane.generation || !ownSettingsTargetExists($0.value.target)
        }
        for (key, edit) in removed where ownSettingsEdits[key]?.token == edit.token {
            ownSettingsEdits[key] = nil
        }
        scopedSettingsSessions = scopedSettingsSessions.filter { liveScopedTarget($0.value) != nil }
        for session in scopedSettingsSessions.values { refreshScopedSession(session) }
    }

    var ownSettingsBlockMessage: String? {
        for session in scopedSettingsSessions.values.sorted(by: { $0.identity < $1.identity }) where session.draft.hasChanges {
            if liveScopedTarget(session) == nil { return "An object setting belongs to a previous project. Discard it before continuing." }
            if let issue = session.draft.contextIssue { return issue }
            if let key = session.draft.firstErrorKey {
                let title = session.draft.definition(for: key)?.title ?? key
                return "Fix \u{201C}\(title)\u{201D} on \(session.target.object.name) before continuing."
            }
        }
        if ownSettingsEdits.values.contains(where: { $0.generation != lane.generation }) {
            return "An object setting belongs to the previous project and could not be applied."
        }
        // Name the first invalid one: it may be on an object that isn't selected.
        let invalid = ownSettingsEdits.values.filter {
            StudioSettingsDraft.validationMessage(for: $0.value, definition: $0.definition) != nil
        }.min { ($0.target.id, $0.key) < ($1.target.id, $1.key) }
        guard let invalid else { return nil }
        let target = invalid.target
        let owner = target.range.map { "height range " + $0.title }
            ?? target.volume.map { $0.name.isEmpty ? "Untitled part" : $0.name }
            ?? (target.object.name.isEmpty ? "Untitled object" : target.object.name)
        let label = invalid.definition.label.isEmpty ? invalid.key : invalid.definition.label
        return "Fix \u{201C}\(label)\u{201D} on \(owner) before continuing."
    }

    /// "Discard changes": unapplied object/part/range values are dropped, not applied.
    func discardOwnSettingsEdits() {
        ownSettingsCommit?.cancel()
        ownSettingsEdits = [:]
        for session in scopedSettingsSessions.values { session.draft.discardChanges() }
    }

    @discardableResult
    func applyPendingOwnSettings() async -> Bool {
        // Selection flushing and Save/Slice may arrive together: await the same commit.
        if let commit = ownSettingsCommit { return await commit.value }
        guard hasPendingOwnSettings else { return true }
        if let blocked = ownSettingsBlockMessage {
            // Old-project values can't be fixed here: report them once and drop them.
            ownSettingsEdits = ownSettingsEdits.filter { $0.value.generation == lane.generation }
            error = blocked; status = "Needs attention"; return false
        }
        let snapshot = ownSettingsEdits
        let generation = lane.generation
        let commit = Task { @MainActor [self] in
            for session in scopedSettingsSessions.values.sorted(by: { $0.identity < $1.identity }) where session.draft.hasChanges {
                guard !Task.isCancelled, lane.generation == generation,
                      await updateScopedSettings(session) else { return false }
            }
            let batches = Dictionary(grouping: snapshot.values, by: { $0.target.id })
            for id in batches.keys.sorted() {
                guard !Task.isCancelled, lane.generation == generation, let edits = batches[id],
                      let target = edits.first?.target else { return false }
                let values = Dictionary(uniqueKeysWithValues: edits.map { ($0.key, $0.value) })
                guard await setObjectSettings(target.object, volume: target.volume, range: target.range, others: target.others,
                                              set: values, expectedGeneration: generation,
                                              draftTokens: Dictionary(uniqueKeysWithValues: edits.map { ($0.key, $0.token) })) else { return false }
                // Never clear a failed write or a newer edit, even when its text is identical.
                for edit in edits {
                    let key = target.id + "/" + edit.key
                    if ownSettingsEdits[key]?.token == edit.token { ownSettingsEdits[key] = nil }
                }
            }
            guard !hasPendingOwnSettings else {
                error = "Object settings changed while saving. Apply the remaining edits before continuing."
                status = "Needs attention"
                return false
            }
            return lane.generation == generation
        }
        ownSettingsCommit = commit
        let applied = await commit.value
        ownSettingsCommit = nil
        return applied
    }
    private let backgroundActivity: StudioBackgroundActivity
    /// Keeps a running slice going while Studio is in the background.
    private var sliceBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Present while a slice runs; left behind only if Studio was closed mid-slice.
    private var interruptedSliceMarker: URL { root.appendingPathComponent("slice-in-progress") }

    var selectedObject: StudioObject? { objects.first { $0.id == selectedObjectID } }
    var selectedInstance: StudioInstance? { selectedObject.flatMap { editingInstance(for: $0) } }
    /// Never retarget a stale explicit selection to another copy. Unselected
    /// object-row commands keep their existing first-copy default.
    func editingInstance(for object: StudioObject) -> StudioInstance? {
        guard object.id == selectedObjectID else { return object.instances.first }
        return object.instances.first { $0.id == selectedInstanceID }
    }
    /// Desktop's clipboard (Copy, Cut, Paste): each copied object's footprint.
    /// The objects live in the engine and outlive the project, so they can
    /// move between projects.
    @Published private(set) var clipboardFootprints: [[Double]] = []
    var canPaste: Bool { initialized && !clipboardFootprints.isEmpty }
    /// Every selected object, in the order picked (primary last).
    var selectedObjects: [StudioObject] { selectedObjectIDs.compactMap { id in objects.first { $0.id == id } } }
    var isMultiSelection: Bool { selectedObjectIDs.count > 1 }
    var hasObjects: Bool { !objects.isEmpty }
    var profileRevision: UInt64 { revision }
    /// The project can be sliced at all (any plate).
    private var canSliceProject: Bool {
        initialized && hasObjects && !busy && !needsDocumentRefresh && profileMappingIssue == nil && sliceBlockedByDraft == nil
    }
    /// Pending Process edits with errors block slicing (desktop counts an edit
    /// straight away, so a slice must never use the old values silently).
    var sliceBlockedByDraft: String? { ownSettingsBlockMessage ?? settingsDraft?.sliceBlockMessage }
    /// "Slice plate" (and Print plate) act on the active plate, which must hold objects.
    var canSlice: Bool { canSliceProject && gcodeViewer == nil && (plateLayout.count == 1 || !plateLayout.activePlate.isEmpty) }
    var activePlate: StudioPlate { plateLayout.activePlate }
    /// The 1-based number of the plate the current package was sliced from.
    var printPackagePlateNumber: Int? { printPackage == nil ? nil : slicedPlate.map { $0 + 1 } }
    /// Desktop always enables "Slice all" (MainFrame eSliceAll), whatever plate is current.
    var canSliceAllPlates: Bool { canSliceProject && plateLayout.nonEmptyPlates.count > 1 }
    /// A package for `plate` stopped at the desktop's path-conflict warning and
    /// waits for the owner to confirm (or not).
    @Published var packageConflict: StudioPackageConflict?
    /// One plate's bed (all plates share the printer's bed size).
    var plateBedSize: SIMD2<Float> {
        let size = plateLayout.activePlate.size
        return size.x > 0 && size.y > 0 ? SIMD2(Float(size.x), Float(size.y)) : bedSize
    }
    /// G-code describes the applied settings; pending Process edits make it stale.
    var canLoadCompletedPlatePreview: Bool {
        !needsDocumentRefresh && plateCache[plateLayout.active]?.revision == revision
    }
    /// The active plate's last slice failed or was stopped, and nothing changed since.
    var activeSliceProblem: StudioSliceProblem? {
        guard let sliceProblem, sliceProblem.plate == plateLayout.active, sliceProblem.revision == revision,
              sliceProblem.project == historyProjectID else { return nil }
        return sliceProblem
    }
    /// The package was verified against this plate's receipt at this revision.
    /// Consumers use its own routing without changing the active workspace.
    func verifiedPackageRouting(_ package: StudioPrintPackage, plate: Int) -> StudioCompletedRouting? {
        guard !needsDocumentRefresh, profileMappingIssue == nil, !previewHasPendingEdits,
              package.revision == revision, let cached = plateCache[plate],
              cached.revision == revision, cached.package == package else { return nil }
        return cached.routing
    }
    /// Rechecked before upload and before print submission, including printers
    /// without hotend mapping. Read-only cached Preview remains available while
    /// editing; sending an artifact must agree with every visible settings draft.
    func printPreparationProblem(_ package: StudioPrintPackage, plate: Int) -> String? {
        if previewHasPendingEdits {
            return "Print settings changed. Apply or discard the pending edits before sending."
        }
        if let profileMappingIssue { return profileMappingIssue }
        guard verifiedPackageRouting(package, plate: plate) != nil else {
            return "The project or plate changed. Prepare the print file again."
        }
        return nil
    }
    var canExportGcode: Bool { !needsDocumentRefresh && profileMappingIssue == nil && gcodeViewer == nil && gcodeURL != nil && sliceRevision == revision && settingsDraft?.hasChanges != true && !hasPendingOwnSettings }
    var isPresentingPackageExport: Bool { packageExportRequest != nil || packagePickerPresentedID != nil || offlineExportReview != nil }
    var canExportSlicedPackage: Bool { canSlice && !waitingForCurrentPreview && !showExporter && !isPresentingPackageExport }
    var canExportAllPlatesSlicedPackage: Bool {
        canSliceProject && gcodeViewer == nil && !waitingForCurrentPreview && !plateLayout.nonEmptyPlates.isEmpty && !showExporter && !isPresentingPackageExport
    }
    var hasCurrentPrintPackage: Bool {
        guard let printPackage, let slicedPlate, sliceRevision == revision else { return false }
        return verifiedPackageRouting(printPackage, plate: slicedPlate) != nil
    }
    var bedSize: SIMD2<Float> {
        let points = (effectiveSettings["printable_area"] ?? "").split(separator: ",").compactMap { item -> SIMD2<Float>? in
            let xy = item.split(separator: "x").compactMap { Float($0) }
            return xy.count == 2 ? SIMD2(xy[0], xy[1]) : nil
        }
        guard let maxX = points.map(\.x).max(), let minX = points.map(\.x).min(),
              let maxY = points.map(\.y).max(), let minY = points.map(\.y).min(), maxX > minX, maxY > minY else { return SIMD2(256, 256) }
        return SIMD2(maxX - minX, maxY - minY)
    }

    init(autosavePolicy: StudioAutosaveSchedule.Policy = .standard, storageRoot: URL? = nil,
         recordUsage: @escaping StudioUsageSharing.ActivityRecorder = StudioUsageSharing.recordActivityEvent,
         sliceOutputLoader: @escaping @Sendable (URL, UInt64) async throws -> StudioSliceOutput = { url, revision in
             let worker = Task.detached(priority: .userInitiated) { try StudioSliceOutput.load(url: url, expectedRevision: revision) }
             return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
         }, responseInterceptor: (@MainActor ([String: Any], [String: Any]) -> [String: Any])? = nil,
         backgroundActivity: StudioBackgroundActivity = .application,
         progressDelay: Duration = .milliseconds(400),
         startupAfterLibrary: (@MainActor () async -> Void)? = nil,
         groupingPreflightAfterApply: (@MainActor () async -> Void)? = nil) {
        self.recordUsage = recordUsage
        self.autosaveSchedule = StudioAutosaveSchedule(policy: autosavePolicy)
        self.sliceOutputLoader = sliceOutputLoader
        self.responseInterceptor = responseInterceptor
        self.startupAfterLibrary = startupAfterLibrary
        self.groupingPreflightAfterApply = groupingPreflightAfterApply
        self.backgroundActivity = backgroundActivity
        root = storageRoot ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Studio", isDirectory: true)
        // The owner's own files in Studio's folder stay savable; its working folders don't.
        let base = root
        unsavableFolders = ["Projects", "Library", "Imports", "Exports", "PackageExports", "Slices", "RestoreStaging", "RestoreTransactions", "Engine", "TestFixtures", ".Removed"]
            .map { base.appendingPathComponent($0, isDirectory: true) }
            + [FileManager.default.temporaryDirectory,
               FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Inbox", isDirectory: true)]
        recent = StudioRecentProjects(root: root)
        // The only slicer bridge (the engine is made on its first command). The iPhone app
        // never makes a model, so its count stays at zero (StudioPhoneLaunch).
        StudioEngineCensus.bridgeCreated()
        bridge = StudioBridge(resources: Bundle.main.bundleURL.appendingPathComponent("CoreResources").path,
                              workspace: root.appendingPathComponent("Engine").path)
        lane = StudioActionLane(progressDelay: progressDelay)
        lane.stopRunningSlice = { [weak self] in
            guard let self else { return }
            // Desktop marks the slice stale; Preview slices again on demand.
            self.sliceStoppedForEdit = true
            self.sliceOperation = nil
            self.slicePreparationTask?.cancel()
            self.bridge.cancel()
        }
        lane.stopRunningEstimate = { [weak self] in self?.bridge.cancel() }
        // The project menu shows the recent list; its changes refresh the model's views.
        recentWatch = recent.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        lane.progressChanged = { [weak self] label in
            guard let self else { return }
            if let label {
                self.activityVisible = true
                let text = self.pendingStatus ?? label
                if self.status != text { self.status = text }
            } else {
                self.activityProgress.set(line: nil)
                if self.activityVisible { self.activityVisible = false }
            }
        }
        lane.workingChanged = { [weak self] working in self?.working = working }
    }

    private func command(_ request: [String: Any], automaticGrouping: Bool = false,
                         didSucceed: (() -> Void)? = nil) async throws -> [String: Any] {
        try requireResolvedOpenCommit()
        if let kind = request["command"] as? String, ["slice", "slice_package", "slice_all_package"].contains(kind),
           let sliceStartedAt, let sliceOperation {
            // Cache revalidation and selecting a preview never count as a fresh attempt.
            // Slice All issues one command per uncached plate. It is one operation,
            // successful only after every requested result passes verification.
            if usageSliceOperation != sliceOperation {
                usageSliceOperation = sliceOperation
                recordUsage(.sliceAttempt, sliceStartedAt)
            }
        }
        // Commands that may return meshes send them only when the display
        // geometry differs from what the canvas already shows.
        // Colour paint likewise comes only when it differs from what is drawn.
        let value: [String: Any] = {
            var value = request
            // Keep the prior document live until this app has decoded the
            // replacement scene and can present its identity with its meshes.
            if value["command"] as? String == "open" { value["defer_commit"] = true }
            if value["known_colour_paint"] == nil { value["known_colour_paint"] = colourPaintToken }
            guard request["mesh"] as? Bool ?? true, request["known_geometry"] == nil, let geometryToken else { return value }
            value["known_geometry"] = geometryToken; return value
        }()
        let response: StudioResponse = try await withCheckedThrowingContinuation { continuation in
            let accepted = bridge.submit(value, progress: { [weak self] percent, message in
                guard let self else { return }
                if self.slicing && self.sliceOperation == nil { return }
                // Routine edits, reads and estimates stay quiet, including native callbacks.
                guard self.lane.running?.kind.showsProgressOverlay == true else { return }
                let fraction = min(1, max(0, Double(percent) / 100))
                let text: String
                if let range = self.sliceProgressRange {
                    self.progress = range.offset + range.span * fraction; text = range.prefix + message
                } else { self.progress = fraction; text = message }
                self.showProgress(text)
            }, completion: { result in continuation.resume(returning: StudioResponse(value: result)) })
            if !accepted { continuation.resume(throwing: StudioProblem.message("Busy. Try again in a moment.")) }
        }
        // The default path uses the immutable native response unchanged. Tests
        // can interrupt presentation refresh after a real accepted core edit.
        let result = responseInterceptor?(value, response.value) ?? response.value
        if Self.jsonBoolean(result["canceled"]) == true { throw CancellationError() }
        if Self.jsonBoolean(request["offer_geometry_recovery"]) == true,
           Self.jsonBoolean(result["success"]) == false,
           Self.jsonBoolean(result["geometry_recovery_available"]) == true {
            throw StudioImportSettingsError()
        }
        if Self.jsonBoolean(result["conflict_confirmation_required"]) == true {
            let report = result["report"] as? [String: Any]
            let plates = (report?["conflicts"] as? [[String: Any]] ?? []).compactMap { entry -> String? in
                guard let plate = entry["plate"] as? Int, let message = entry["message"] as? String else { return nil }
                return StudioEngineMessage.onPlate(plate, StudioEngineMessage.toolpathConflict(message))
            }
            let message = (report?["conflict"] as? [String: Any])?["message"] as? String ?? result["error"] as? String
            throw StudioPackageConflictRequired(message: plates.isEmpty
                ? StudioEngineMessage.toolpathConflict(message ?? "Some toolpaths cross.")
                : plates.joined(separator: "\n\n"))
        }
        guard Self.jsonBoolean(result["success"]) == true else {
            // "Configuration validation failed" names the settings it means.
            if let invalid = Self.invalidSettingsMessage(result, title: { self.settingTitle($0) }) { throw StudioProblem.message(invalid) }
            let message = StudioEngineMessage.plain(result["error"] as? String ?? "The operation could not be completed.")
            // A slice the nozzle-range check refused comes with the box that crossed the line.
            if let name = request["command"] as? String, ["slice", "slice_package"].contains(name),
               let plate = (request["plate"] as? NSNumber)?.intValue ?? (result["plate"] as? NSNumber)?.intValue {
                nozzleReach = StudioNozzleReachFailure(plate: plate, message: message, reply: result)
            }
            throw StudioProblem.message(message)
        }
        var replacementMeshes: [SceneMesh]?
        if value["defer_commit"] as? Bool == true {
            let token: UInt64
            let nextRevision: UInt64
            do {
                guard Self.jsonBoolean(result["document_refresh_required"]) != true,
                      let stagedToken = Self.exactRevision(result["open_token"]),
                      let candidate = result["document"] as? [String: Any],
                      let candidateRevision = Self.exactRevision(candidate["revision"]), candidateRevision == revision + 1,
                      let candidateObjects = candidate["objects"] as? [[String: Any]], candidate["plate_view"] is [String: Any],
                      Self.jsonBoolean(candidate["mesh_included"]) == true,
                      let values = candidate["meshes"] as? [[String: Any]], candidateObjects.isEmpty || !values.isEmpty else {
                    throw StudioProblem.message("The project could not be shown. Choose it again or open another file.")
                }
                token = stagedToken
                nextRevision = candidateRevision
                let immutable = StudioResponse(value: ["meshes": values])
                replacementMeshes = try await Task.detached(priority: .userInitiated) {
                    try Self.decodeMeshes(immutable.value["meshes"] as? [[String: Any]] ?? [], shown: [:], version: nextRevision)
                }.value
                try Task.checkCancellation()
                if importStopLabel != nil && importStopped { throw CancellationError() }
            } catch {
                _ = try? await command(["command": "open_discard", "mesh": false])
                throw error
            }
            // A lost completion can mean the replacement is already live.
            // Discard any uncommitted candidate and check the live revision
            // in the same native action, while this lane still owns the open.
            do {
                _ = try await command(["command": "open_commit", "open_token": token, "mesh": false])
            } catch {
                let state = try? await command(["command": "open_discard", "mesh": false])
                let live = Self.exactRevision(state?["revision"])
                if live == revision { throw error }
                guard live == nextRevision else {
                    openCommitUnresolved = true
                    needsDocumentRefresh = true
                    invalidateSliceArtifacts()
                    throw StudioProblem.message(Self.unresolvedOpenMessage)
                }
            }
        }
        // Invalidate accepted edits before a fallible snapshot refresh. A missing
        // revision after a committed mutation cannot leave an old package usable.
        let mutations: Set<String> = ["profiles", "routing", "open", "append", "transform", "duplicate", "settings", "undo", "redo",
                                      "delete", "add_primitive", "arrange", "orient", "mirror", "object_filament", "printable",
                                      "rename", "adaptive_layers", "layer_height_stroke", "layer_height_smooth", "cut", "add_volume", "delete_volume",
                                      "volume_type", "volume_transform", "volume_filament", "rename_volume", "paint_end", "split", "assemble", "merge_parts", "simplify", "simplify_discard", "repair_mesh", "reorder_object", "subdivide", "replace_volume", "calibrate", "layer_range", "mesh_boolean", "mesh_boolean_objects", "mesh_boolean_parts", "measure_assemble", "add_text", "edit_text", "add_svg", "edit_svg", "brim_ears", "plate_add", "plate_delete",
                                      "plate_rename", "plate_move", "plate_lock", "plate_settings", "prime_tower_transform", "move_to_plate", "model_settings", "object_settings", "batch", "lay_on_face",
                                      "custom_gcode_set", "custom_gcode_delete", "custom_gcode_clear", "paste_objects", "invalidate_cut", "convert_units",
                                      "new_project", "restore_empty_project", "restore_translated_project"]
        // Any newly introduced native edit also retires the translation
        // checkpoint, even before it is added to the named mutation list.
        if !Self.retainsRecoveryCheckpoint(value),
           let document = result["document"] as? [String: Any],
           let incoming = Self.exactRevision(document["revision"]), incoming != revision {
            translationCheckpoint = nil; durableTranslationRevision = nil
        }
        var sliceInvalidated = false
        if let name = value["command"] as? String, mutations.contains(name), Self.jsonBoolean(result["changed"]) != false {
            importedStockPrinter = nil
            if !Self.retainsRecoveryCheckpoint(value) { translationCheckpoint = nil; durableTranslationRevision = nil }
            // A fresh open is the new baseline (open(url:) clears the flag).
            // Printer defaults on a new, empty plate are still defaults. A
            // hardware-only report may precede the first complete AMS report.
            // Never clear an existing unsaved flag or exempt a manual edit.
            let startupDefaults = !initialized && name == "profiles" && !hasObjects && !changedSinceExport
            let seeding = startupDefaults || (StudioAutomaticPrinterSync.applying &&
                (name == "profiles" || name == "routing") && isUntouchedPrinterProject)
            if seeding {
                seededPrinterProject = historyProjectID
            } else if name != "open" && name != "new_project" && name != "restore_empty_project" && name != "restore_translated_project" {
                seededPrinterProject = nil
                changedSinceExport = true
            }
            var history = undoHistory
            if name == "simplify_discard" {
                // The step went without a Redo, and its name with it.
                history.droppedNewest()
            } else if name == "simplify", (result["simplified"] as? [String: Any])?["replaced"] as? Bool == true {
                // The Simplify panel replaced its own previous step: one step, one name.
            } else { history.record(value, objects: objects, plates: plateLayout) }
            if history != undoHistory { undoHistory = history }
            let snapshot = result["document"] as? [String: Any]
            let nextRevision = Self.exactRevision(snapshot?["revision"])
            if nextRevision != revision {
                invalidateSliceArtifacts(keeping: snapshot.map(StudioPlateSliceIdentity.dependencies) ?? [:], for: nextRevision,
                    retainLivePreview: canRetainLivePreview(after: name, snapshot: snapshot))
                sliceInvalidated = true
            }
            if nextRevision == nil { needsDocumentRefresh = true; recoveryPending = true; dirty = hasObjects }
        }
        // Settings must never be reapplied as a recovery retry.
        didSucceed?()
        if initialized, let name = value["command"] as? String, ["profiles", "routing"].contains(name),
           Self.jsonBoolean(result["changed"]) != false, !StudioAutomaticPrinterSync.applying {
            printerSync.projectChoicesDidChange()
        }
        if let document = result["document"] as? [String: Any] {
            let includesMesh = Self.jsonBoolean(document["mesh_included"]) ?? (value["mesh"] as? Bool ?? true)
            var preparedMeshes = replacementMeshes
            if preparedMeshes == nil, includesMesh, document["meshes"] is [[String: Any]], let version = Self.exactRevision(document["revision"]) {
                let immutable = StudioResponse(value: document)
                let shown = Dictionary(meshes.map { ($0.id, $0.vertices) }, uniquingKeysWith: { first, _ in first })
                do {
                    preparedMeshes = try await Task.detached(priority: .userInitiated) {
                        try Self.decodeMeshes(immutable.value["meshes"] as? [[String: Any]] ?? [], shown: shown, version: version)
                    }.value
                } catch {
                    invalidateSliceArtifacts(); needsDocumentRefresh = true; geometryToken = nil
                    throw error
                }
            }
            if !automaticGrouping, Self.exactRevision(document["revision"]) != revision {
                printerReviewEditID = UUID()
            }
            do { try apply(document, includesMesh: includesMesh, preparedMeshes: preparedMeshes, sliceInvalidated: sliceInvalidated) }
            catch { invalidateSliceArtifacts(); needsDocumentRefresh = true; throw error }
        }
        if result["document_refresh_required"] as? Bool == true {
            if value["refresh_retry"] as? Bool == true {
                throw StudioProblem.message("Done, but the view didn't update. Reopen the project.")
            }
            do {
                let refreshed = try await command(["command": "snapshot", "mesh": true, "refresh_retry": true])
                guard refreshed["document"] != nil else { throw StudioProblem.message("The view could not refresh.") }
            } catch {
                throw StudioProblem.message("Changed, but the view didn't update. Save a copy before closing. " + error.localizedDescription)
            }
        }
        return result
    }

    private func requireResolvedOpenCommit() throws {
        guard !openCommitUnresolved else { throw StudioProblem.message(Self.unresolvedOpenMessage) }
    }

    /// Runs one project action through the serial lane (`StudioActionLane`).
    /// It waits its turn instead of being dropped; status and spinner appear
    /// only if it runs longer than the progress delay.
    private func perform(_ label: String, kind: StudioActionKind = .edit, flushPending: Bool = true,
                         resourceScope: StudioSliceResourceSampler.Scope? = nil, completionStatus: (() -> String?)? = nil,
                         _ work: () async throws -> Void) async {
        if kind != .read && kind != .estimate {
            backupStatusRequest = UUID(); backupIsCurrent = false
        }
        if lane.ownedByCurrentTask {
            // Called from inside another action: part of that action.
            do { try await work() } catch is CancellationError {} catch { report(error) }
            return
        }
        // A new request clears the previous problem; reads stay quiet.
        if kind.showsProgress, error != nil { error = nil }
        // @Published fires on equal values too, and every model publication
        // redraws the whole window: write only real changes.
        var wasPreparingPackage = false
        do {
            try await lane.run(kind, label: label) {
                pendingStatus = label
                activityProgress.set(line: nil)
                defer {
                    pendingStatus = nil
                    if kind == .slice {
                        wasPreparingPackage = preparingPackage
                        if slicing { slicing = false }
                        if preparingPackage { preparingPackage = false }
                        releaseBackgroundTime()
                    }
                }
                #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                let measurement = resourceScope.flatMap { StudioSliceResourceSampler.shared.begin(scope: $0) }
                var measurementSucceeded = false
                defer {
                    StudioSliceResourceSampler.shared.finish(measurement,
                        outcome: Task.isCancelled ? .cancelled : (measurementSucceeded ? .succeeded : .failed))
                }
                #endif
                if kind == .slice { sliceStoppedForEdit = false }
                // A prior native edit may have committed before its display
                // refresh failed. Reconcile before resolving another edit or
                // saving metadata from the old view.
                if needsDocumentRefresh && kind != .read && kind != .estimate {
                    _ = try await command(["command": "snapshot", "mesh": true])
                    guard !needsDocumentRefresh else { throw StudioProblem.message("The project could not refresh. Reopen it before continuing.") }
                }
                // The same for settings: a committed edit whose settings read
                // failed leaves the old values on screen. Read them again first.
                if settingsRefreshPending && kind != .read && kind != .estimate {
                    try await reloadSettings()
                }
                if flushPending && (kind == .document || kind == .slice || kind == .output) {
                    try await flushAutosaveInLane()
                }
                if kind == .slice {
                    let reviewedRevision = revision, reviewedGeneration = lane.generation
                    try checkGroupingLaneActive()
                    try await reconcileGroupingInLane(mode: selection.filamentMapMode)
                    try checkGroupingLaneActive()
                    guard lane.generation == reviewedGeneration else { throw StudioActionStopped() }
                    // A confirmation made before a machine-context revision
                    // change cannot authorize a newly sliced package.
                    guard revision == reviewedRevision else {
                        throw StudioActionConflict(message: "The printer's loaded filaments changed. Slice again to review the current setup.")
                    }
                }
                try await work()
                #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                measurementSucceeded = true
                #endif
                guard kind.showsProgress else { return }
                if let profileMappingIssue { error = profileMappingIssue; setStatus("Needs attention") }
                else { setStatus(completionStatus?() ?? restingStatus) }
            }
        }
        // A later edit replaced this action before it began: nothing to say.
        catch is StudioActionStopped {}
        // Print and export already present this exact warning as a confirmation.
        catch is StudioPackageConflictRequired { setStatus(restingStatus) }
        catch is CancellationError {
            // An edit replaced the running slice: the edit's own result says enough.
            if kind == .slice && !sliceStoppedForEdit && !Task.isCancelled {
                setStatus(wasPreparingPackage ? "Sliced 3MF export canceled" : "Slicing canceled")
            }
        }
        catch {
            report(error)
            // A committed edit whose journal or refresh failed still needs a
            // recovery retry. Never replay the native edit itself.
            if (kind == .edit || kind == .importEdit) && recoveryPending && autosaveSchedule.pending == nil && autosaveSchedule.policy != .immediate {
                scheduleRecovery()
            }
        }
    }

    /// A new document cannot inherit a previous project's transient tools,
    /// selection mode or document-bound notice/action.
    private func committedProjectReplacement() {
        autosaveTimer?.cancel(); autosaveTimer = nil; autosaveSchedule.reset(); pendingRecoveryRequiresFull = false; autosaveFailure = nil
        lane.projectReplaced()
        automaticPrinterOrigin = nil
        printerSync.projectDidLoad()
        selectedObjectID = nil; focusedVolumeID = nil; focusedRangeID = nil
        multiSelectMode = false; canvasMode = .select; notice = nil
    }

    private var restingStatus: String { hasObjects ? "Ready" : "Open a project or import a model" }
    private func setStatus(_ text: String) { if status != text { status = text } }
    /// Progress text from the running action; shown only once progress is visible.
    /// Native ticks update only `activityProgress`; `status` keeps the line
    /// shown when the work became visible, so ticks don't redraw everything.
    private func showProgress(_ text: String) {
        pendingStatus = text
        activityProgress.set(line: text)
    }
    private func report(_ problem: Error) {
        if let conflict = problem as? StudioActionConflict {
            // Said once: the same reason for several skipped taps shows once.
            if notice != conflict.message { notice = conflict.message }
            return
        }
        error = problem.localizedDescription; setStatus("Needs attention")
    }
    func reportFileFailure(_ failure: Error, operation: StudioFilesFailure.Operation, filename: String? = nil) {
        guard !StudioFilesFailure.isCancellation(failure) else { return }
        error = StudioFilesFailure.message(failure, operation: operation, filename: filename)
        fileFailureDetails = failure.localizedDescription
        setStatus("Needs attention")
    }

    private func reportAutosaveFailure(_ problem: Error) {
        let previous = errorRevision
        report(problem)
        // Conflicts are notices, not owned errors.
        if errorRevision != previous { autosaveFailure = (errorRevision, statusRevision) }
    }

    private func clearAutosaveFailure() {
        guard let failure = autosaveFailure else { return }
        autosaveFailure = nil
        guard errorRevision == failure.errorRevision else { return }
        error = nil
        if statusRevision == failure.statusRevision && status == "Needs attention" { setStatus(restingStatus) }
    }

    /// The object as it is now, or the reason a queued action can't use it.
    private func current(_ object: StudioObject) throws -> StudioObject {
        guard let found = objects.first(where: { $0.id == object.id }) else {
            throw StudioActionConflict(message: (object.name.isEmpty ? "That object" : "\u{201C}\(object.name)\u{201D}") + " was removed before this could run.")
        }
        return found
    }

    func start() async {
        guard !startAttempted else { return }; startAttempted = true
        await perform("Loading print profiles…", kind: .document) {
            replacingProject = true
            defer { replacingProject = false }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let storage = root
            await Task.detached(priority: .userInitiated) { Self.sweepStorage(root: storage) }.value
            // Publish the existing owned tiles while profiles and recovery are
            // still loading. Migration and reconciliation remain at the end.
            await reloadProjectLibrary()
            await startupAfterLibrary?()
            // The owner's own presets first, so a project or selection that
            // uses one resolves. A folder problem never blocks start-up.
            do { try await loadUserPresets() } catch { presetProblems = [StudioPresetProblem(file: "Presets", type: "", reason: error.localizedDescription)] }
            let setup = try await command(["command": "profiles", "selection": selection.commandValue, "mesh": false])
            _ = setup
            try await loadSettingDefinitions()
            // Warm the desktop settings layout (a large JSON file) off the main actor.
            Task.detached(priority: .utility) { _ = StudioDesktopSettingsLayout.bundled?.version }
            try await reloadSettings()
            // The recovered project opens first, so it shows sooner; the preset
            // catalog then loads once, for the printer it actually uses. A
            // failed restore still leaves Studio initialized, then reports.
            var restoreFailure: Error?
            let pointer = root.appendingPathComponent("last-project.json")
            if FileManager.default.fileExists(atPath: pointer.path) { do {
                var restored = false
                do {
                    let data = try Data(contentsOf: pointer)
                    guard var saved = try JSONSerialization.jsonObject(with: data) as? [String: String],
                          let path = saved["path"] else {
                        throw StudioProblem.message("The recovery record is incomplete.")
                    }
                    // A crash after Delete committed but before the empty
                    // workspace pointer was saved must not reopen deleted work.
                    let deletedRecovery: Bool
                    if let id = saved["projectID"].flatMap(UUID.init(uuidString:)) {
                        deletedRecovery = try StudioProjectLibrary.isDeleted(id, root: root)
                    } else { deletedRecovery = false }
                    if !deletedRecovery {
                        if saved["poses"] != nil {
                            try await restoreTranslatedLibraryRecord(saved)
                            restored = true
                            try await reconcileRecoveredLibrary(saved)
                        } else if saved["empty"] == "1" {
                            try await restoreEmptyLibraryRecord(saved)
                            restored = true
                            try await reconcileRecoveredLibrary(saved)
                        } else {
                        let project = try StudioRecoveryProject.resolve(path, root: root)
                        _ = try await command(["command": "open", "path": project.url.path], didSucceed: { [self] in
                            title = saved["title"] ?? "Recovered project"
                            historyProjectID = saved["projectID"].flatMap(UUID.init(uuidString:)) ?? historyProjectID
                            // The Files project it came from, so plain Save still writes there.
                            projectFile = saved["file"].flatMap { Data(base64Encoded: $0) }.map(StudioProjectFileLink.init(bookmark:))
                        })
                        // Older records don't say; assume the work isn't in Files yet.
                        changedSinceExport = hasObjects && saved["changed"] != "0"
                        recoveryRecord = saved
                        selectFirstMemberOnActivePlate()
                        try await reloadSettings()
                        restored = true
                        if path != project.relativePath {
                            // Migrate only the exact successfully reopened version.
                            // A failed parse/open leaves the original pointer intact.
                            saved["path"] = project.relativePath
                            do {
                                try JSONSerialization.data(withJSONObject: saved).write(to: pointer, options: .atomic)
                            } catch {
                                recoveryPending = true; dirty = true
                                throw error
                            }
                        }
                            try await reconcileRecoveredLibrary(saved)
                        }
                    }

                } catch {
                    if restored {
                        throw StudioProblem.message("Your project is back, but its recovery record couldn't be updated. Save a copy before closing. " + error.localizedDescription)
                    }
                    // Keep the copy that failed to open: automatic pruning would
                    // otherwise delete it after ten edits to other work.
                    if let data = try? Data(contentsOf: pointer),
                       let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
                       let path = saved["path"],
                       let id = UUID(uuidString: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent) {
                        let storage = root
                        try? await Task.detached(priority: .utility) { try StudioProjectHistory.preserve(id, root: storage) }.value
                    }
                    throw StudioProblem.message("The last project couldn't be restored. Open Project history in the project menu to recover an earlier copy. Your saved files have been kept. " + error.localizedDescription)
                }
            } catch { restoreFailure = error } }
            try await refreshProjectCatalog(selection)
            await reloadProjectLibrary(migrate: true)
            initialized = true
            scheduleCurrentProjectThumbnail()
            // The Device sheets' filament list, fetched now so those sheets
            // never wait for (or block) the core while a slice runs.
            _ = await deviceFilamentChoices(attempts: 1)
            if let restoreFailure { throw restoreFailure }
        }
        if !initialized { startAttempted = false }
        reportInterruptedSlice()
    }

    /// A slice that was still running when iPadOS closed Studio leaves its
    /// marker behind. Say so once; the project itself is restored above.
    private func reportInterruptedSlice() {
        guard FileManager.default.fileExists(atPath: interruptedSliceMarker.path) else { return }
        try? FileManager.default.removeItem(at: interruptedSliceMarker)
        error = "Slicing stopped when Polyform Slicer closed. Slice again."
    }

    func choices(printer: String, process: String = "") async -> ProfileCatalogState? {
        // Bundled presets don't change while Studio runs: a pair seen before
        // answers at once, with no busy state.
        if let cached = catalogCache[Self.catalogCacheKey(printer, process)] { return cached }
        let applied = appliedSelection
        if printer == applied.printer && process == applied.process &&
            projectCatalogKey == ProjectCatalogKey(applied, config: effectiveSettings) { return catalog }
        var choice: ProfileCatalogState?
        await perform("Checking compatible profiles…", kind: .read) {
            if printer == appliedSelection.printer {
                choice = try await catalogForProject(printer: printer, process: process, config: effectiveSettings)
            } else {
                choice = try await catalogState(printer: printer, process: process)
            }
        }
        return choice
    }
    private static func catalogCacheKey(_ printer: String, _ process: String) -> String { printer + "\u{1f}" + process }
    /// The core's catalog for a printer and process, cached for the session.
    private func catalogState(printer: String, process: String) async throws -> ProfileCatalogState {
        let key = Self.catalogCacheKey(printer, process)
        if let cached = catalogCache[key] { return cached }
        let result = try await command(["command": "catalog", "printer": printer, "process": process])
        let state = ProfileCatalogState(result["catalog"] as? [String: Any] ?? [:])
        if catalogCache.count >= 8 { catalogCache.removeAll() }
        catalogCache[key] = state
        return state
    }
    /// The project's configuration remains active. The bundled parent
    /// supplies catalog choices only, so no selected profile is replaced.
    private func refreshProjectCatalog(_ selection: ProfileSelection, force: Bool = false) async throws {
        let config = effectiveSettings
        let key = ProjectCatalogKey(selection, config: config)
        guard force || projectCatalogKey != key else { return }
        catalog = try await catalogForProject(printer: selection.printer, process: selection.process, config: config)
        projectCatalogKey = key
    }

    private var offlinePrinterPreset: String?
    var usesOfflinePrinter: Bool { offlinePrinterPreset == appliedSelection.printer }

    private func catalogForProject(printer: String, process: String, config: [String: String]) async throws -> ProfileCatalogState {
        do {
            return try await catalogForMachine(printer: printer, process: process)
        } catch let problem as StudioProblem where !printer.isEmpty &&
            problem.errorDescription == StudioEngineMessage.plain("ProfileCatalog: missing bundled preset: " + printer) {
            let available = try await catalogState(printer: "", process: "")
            if printer == offlinePrinterPreset {
                // An imported offline machine uses the actual project settings.
                // Keep supported printer choices available for an explicit change.
                let filaments = ProfileSelection.parseSerializedStrings(config["filament_settings_id"] ?? "")
                let types = ProfileSelection.parseSerializedStrings(config["filament_type"] ?? "")
                var seen: Set<String> = []
                var rows = ProfileCatalogState([
                    "printers": [["name": printer, "printer_model": config["printer_model"] ?? "",
                                  "printer_variant": config["printer_variant"] ?? "", "nozzle_diameters": [0.4],
                                  "origin": "project"]],
                    "processes": [["name": process, "origin": "project"]],
                    "filaments": zip(filaments, types).compactMap { name, type in
                        guard seen.insert(name).inserted else { return nil }
                        return ["name": name, "filament_type": type, "origin": "project"]
                    }
                ])
                rows.printers += available.printers
                rows.problems = available.problems
                return rows
            }
            guard let parent = StudioProfileChoice.declaredPrinterParent(in: config, printers: available.printers) else {
                throw problem
            }
            return try await catalogForMachine(printer: parent, process: process)
        }
    }

    private func catalogForMachine(printer: String, process: String) async throws -> ProfileCatalogState {
        do { return try await catalogState(printer: printer, process: process) }
        catch let problem as StudioProblem where !process.isEmpty &&
            problem.errorDescription == StudioEngineMessage.plain("ProfileCatalog: missing bundled preset: " + process) {
            return try await catalogState(printer: printer, process: "")
        }
    }

    private var catalogCache: [String: ProfileCatalogState] = [:]
    /// The printer's own filament presets for the Device page's slot editor.
    /// Bambu filters system presets by the printer model's 0.4 mm variant,
    /// independent of the project's printer. Quiet: no progress overlay.
    func deviceFilamentChoices(printer: String = "Bambu Lab H2C 0.4 nozzle", attempts: Int = 5,
                               supportsUserPresets: Bool = false) async -> [StudioFilamentChoice] {
        let cacheKey = printer + (supportsUserPresets ? "|user" : "|system")
        if let cached = deviceFilamentCache[cacheKey] { return cached }
        // Normally prefetched at launch. The core may be busy (slicing); try
        // a few times before giving up.
        for attempt in 0..<attempts {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            guard let catalog = try? await lane.run(.read, label: "Loading filament presets…", { try await catalogState(printer: printer, process: "") })
            else { continue }
            let map = catalog.printers.first { $0.name == printer }?.physicalExtruderMap ?? []
            let choices = StudioFilamentChoice.choices(from: catalog.filaments, physicalExtruderMap: map,
                                                       supportsUserPresets: supportsUserPresets)
            if !choices.isEmpty { deviceFilamentCache[cacheKey] = choices; return choices }
        }
        return []
    }
    private var deviceFilamentCache: [String: [StudioFilamentChoice]] = [:]

    // MARK: User presets (docs/specs/presets.md, batch 1)

    /// Create a named filament from a compatible, bundled starting point.
    /// This is a library operation: it never switches or edits the project.
    /// Inheriting retains the base's nozzle settings and AMS material identity.
    func createFilamentPreset(name: String, base: String, printer: String, process: String) async -> String? {
        guard let choices = await choices(printer: printer, process: process) else { return nil }
        let check = StudioPresetNameRules.check(name, existing: choices.filaments)
        guard check.ok, !check.replace else {
            error = check.replace ? "A preset with this name already exists. Choose another name." : check.message
            return nil
        }
        guard choices.filaments.contains(where: { $0.name == base && $0.compatible && $0.origin == .system }) else {
            error = "Choose a starting preset compatible with this printer."
            return nil
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("new-filament-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(name + ".json")
            let values: [String: Any] = ["version": "2.5.0.5", "name": name, "from": "User",
                "inherits": base, "filament_settings_id": [name], "compatible_printers": [printer]]
            try JSONSerialization.data(withJSONObject: values, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
            guard let result = await importPresets(from: [file]), result.imported.contains(name),
                  let updated = await self.choices(printer: printer, process: process),
                  updated.filaments.contains(where: { $0.name == name && $0.origin == .user && $0.compatible }) else {
                if error == nil { error = "The filament preset could not be created. Check its starting preset and try again." }
                return nil
            }
            status = "Created \"\(name)\""
            return name
        } catch {
            self.error = "Couldn't save the filament preset. " + error.localizedDescription
            return nil
        }
    }

    /// Files that didn't load from the presets folder, with the reason.
    @Published private(set) var presetProblems: [StudioPresetProblem] = []
    /// Files › On My iPad › Studio › Presets, in Bambu Studio's own layout
    /// (process/, filament/, machine/; root presets in base/). Copy presets
    /// from the Mac's Bambu Studio user folder here. Studio only reads them.
    var presetsFolder: URL { root.appendingPathComponent("Presets", isDirectory: true) }
    private var presetsFingerprint = ""

    private func loadUserPresets() async throws {
        let folder = presetsFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let result = try await command(["command": "presets_load", "directory": folder.path])
        let load = result["presets_load"] as? [String: Any] ?? [:]
        presetProblems = StudioPresetProblem.list(load["problems"])
        presetsFingerprint = await Task.detached(priority: .utility) { Self.presetsFingerprint(folder) }.value
        catalogCache.removeAll(); deviceFilamentCache.removeAll()
    }

    /// Save Preset / Save Preset As: writes the project's values of the
    /// process or one filament as the owner's preset (engine `preset_save`),
    /// then switches the project to it, keeping every other applied edit, as
    /// one undo step. Saving over the current preset only clears its marks.
    func savePreset(_ request: StudioPresetSaveRequest, name: String, replace: Bool) async -> Bool {
        // Reject protected targets before applying unrelated pending project
        // edits. The engine independently enforces factory ownership on write.
        let existing = request.scope == .process ? catalog.processes : catalog.filaments
        let validation = StudioPresetNameRules.check(name, existing: existing)
        guard validation.ok else {
            error = validation.message
            status = "Preset not saved"
            return false
        }
        guard await applyPendingSettings() else { return false }
        var saved = false
        await perform("Saving preset…", kind: .read) {
            var command: [String: Any] = ["command": "preset_save", "scope": request.scope.rawValue, "name": name, "replace": replace]
            if let filament = request.filament { command["filament"] = filament }
            _ = try await self.command(command)
            catalogCache.removeAll(); deviceFilamentCache.removeAll()
            let folder = presetsFolder
            presetsFingerprint = await Task.detached(priority: .utility) { Self.presetsFingerprint(folder) }.value
            try await refreshProjectCatalog(appliedSelection, force: true)
            saved = true
        }
        guard saved else { return false }
        var proposed = appliedSelection
        switch request.scope {
        case .process: proposed.process = name
        case .filament:
            guard let index = request.filament, proposed.filaments.indices.contains(index) else { return true }
            proposed.filaments[index] = name
        }
        if proposed == appliedSelection {
            await refreshPresetDifference()
            status = "Saved \"\(name)\""
            return true
        }
        let edits = await presetEdits(for: proposed)
        let switched = await selectProfiles(proposed, keeping: edits.keep)
        if switched { status = "Saved \"\(name)\"" }
        return switched
    }

    /// Import Presets…: copies the picked files (Files, iCloud Drive, AirDrop)
    /// into a private folder, lets the engine place them in the presets
    /// folder in Bambu Studio's layout, and reloads the catalog. Nothing in
    /// the project changes. `replace` overwrites the owner's own presets of
    /// the same names.
    func importPresets(from urls: [URL], replace: Bool = false) async -> StudioPresetImportResult? {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("preset-import-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        var paths: [String] = []
        do {
            for (index, url) in urls.enumerated() {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let folder = staging.appendingPathComponent(String(index), isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let copy = folder.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.copyItem(at: url, to: copy)
                paths.append(copy.path)
            }
        } catch {
            self.error = "Couldn't read the chosen files. " + error.localizedDescription
            return nil
        }
        var result: StudioPresetImportResult?
        await perform("Importing presets…", kind: .read) {
            let response = try await command(["command": "presets_import", "paths": paths, "replace": replace])
            let value = response["presets_import"] as? [String: Any] ?? [:]
            presetProblems = StudioPresetProblem.list(value["problems"])
            catalogCache.removeAll(); deviceFilamentCache.removeAll()
            let folder = presetsFolder
            presetsFingerprint = await Task.detached(priority: .utility) { Self.presetsFingerprint(folder) }.value
            try await refreshProjectCatalog(appliedSelection, force: true)
            result = StudioPresetImportResult(
                imported: (value["imported"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String },
                skipped: StudioPresetProblem.list(value["skipped"]))
        }
        if let result { status = result.title }
        return result
    }

    /// Rename… / Delete… for the owner's own presets ("process", "filament"
    /// or "printer"). File changes only, never undo steps; the engine refuses
    /// a preset the open project uses.
    func renamePreset(_ name: String, to newName: String, type: String) async -> Bool {
        await changeUserPresets(["command": "preset_rename", "type": type, "from": name, "to": newName], label: "Renaming preset…",
                                done: "Renamed to \"\(newName)\"")
    }

    func deletePreset(_ name: String, type: String) async -> Bool {
        await changeUserPresets(["command": "preset_delete", "type": type, "name": name], label: "Deleting preset…",
                                done: "Deleted \"\(name)\"")
    }

    private func changeUserPresets(_ request: [String: Any], label: String, done: String) async -> Bool {
        var changed = false
        await perform(label, kind: .read) {
            let response = try await command(request)
            let key = request["command"] as? String ?? ""
            presetProblems = StudioPresetProblem.list((response[key] as? [String: Any])?["problems"])
            catalogCache.removeAll(); deviceFilamentCache.removeAll()
            let folder = presetsFolder
            presetsFingerprint = await Task.detached(priority: .utility) { Self.presetsFingerprint(folder) }.value
            try await refreshProjectCatalog(appliedSelection, force: true)
            changed = true
        }
        if changed { status = done }
        return changed
    }

    /// Measure tool: the feature under a world ray (engine `measure_pick`).
    /// Read-only and quiet; nil when the ray misses every model part.
    func measurePick(origin: SIMD3<Double>, direction: SIMD3<Double>, mode: String) async -> StudioMeasurePick? {
        // Plain arrays in the closure: over-aligned SIMD3<Double> captures trap
        // Swift's task allocator (see StudioVector3).
        let request: [String: Any] = ["command": "measure_pick", "origin": [origin.x, origin.y, origin.z],
                                      "direction": [direction.x, direction.y, direction.z], "mode": mode]
        guard let result = try? await lane.run(.read, label: "Measuring…", { [request] in
            try await command(request)
        }), let value = result["measure_pick"] as? [String: Any], value["hit"] as? Bool == true,
              let id = (value["id"] as? NSNumber)?.intValue,
              let feature = StudioMeasureFeature(json: value["feature"] as? [String: Any] ?? [:]) else { return nil }
        return StudioMeasurePick(id: id, feature: feature)
    }

    /// Measure tool: desktop's distances and angle between two picks; nil when
    /// the project changed since they were picked.
    func measureBetween(_ first: Int, _ second: Int, firstCenter: Bool, secondCenter: Bool) async -> StudioMeasureResult? {
        guard let result = try? await lane.run(.read, label: "Measuring…", {
            try await command(["command": "measure_between", "first": first, "second": second,
                               "first_center": firstCenter, "second_center": secondCenter])
        }), let value = result["measure_between"] as? [String: Any] else { return nil }
        return StudioMeasureResult(json: value)
    }

    // MARK: - Variable layer height (StudioLayerHeight.swift)

    /// The object's layer heights now (engine `layer_height_profile`). Quiet read.
    func layerHeightProfile(_ objectID: String) async -> StudioLayerHeightProfile? {
        guard let result = try? await lane.run(.read, label: "Reading layer heights…", {
            try await command(["command": "layer_height_profile", "object_id": objectID])
        }) else { return nil }
        return StudioLayerHeightProfile(json: result["layer_height"] as? [String: Any] ?? [:])
    }

    /// A stroke in progress applied to the stored heights; nothing is stored.
    func layerHeightPreview(_ objectID: String, samples: [StudioLayerHeightSample], band: Double) async -> StudioLayerHeightProfile? {
        guard let result = try? await lane.run(.read, label: "Editing layer heights…", {
            try await command(["command": "layer_height_preview", "object_id": objectID, "samples": samples.map(\.json),
                               "band_mm": band])
        }) else { return nil }
        return StudioLayerHeightProfile(json: result["layer_height"] as? [String: Any] ?? [:])
    }

    /// A finished stroke, stored as one undo step ("Edit Layer Height").
    func layerHeightStroke(_ object: StudioObject, samples: [StudioLayerHeightSample], band: Double) async -> StudioLayerHeightProfile? {
        var profile: StudioLayerHeightProfile?
        await perform("Editing layer heights…") {
            _ = try current(object)
            let result = try await command(["command": "layer_height_stroke", "object_id": object.id, "samples": samples.map(\.json),
                                            "band_mm": band, "mesh": false])
            profile = StudioLayerHeightProfile(json: result["layer_height"] as? [String: Any] ?? [:])
            try await saveRecovery()
        }
        return profile
    }

    /// Cut: the cut face for a plane (engine `cut_section`). Read-only and quiet.
    func cutSection(key: StudioCutSessionKey) async -> StudioCutSection? {
        guard let result = try? await lane.run(.read, label: "Reading the cut face…", {
            try await command(["command": "cut_section", "object_id": key.objectID, "instance_id": key.instanceID,
                               "center": [key.center.x, key.center.y, key.center.z],
                               "rotation": [key.rotation.x, key.rotation.y, key.rotation.z]])
        }), let value = result["cut_section"] as? [String: Any] else { return nil }
        return StudioCutSection(json: value, key: key)
    }

    /// Desktop's part selection: the pieces a plane cuts the object into, and
    /// which side each is on (engine `cut_pieces`). Read-only; throws the
    /// engine's reason (a plane that misses the object).
    func cutPieces(key: StudioCutSessionKey) async throws -> StudioCutPieces {
        let result = try await lane.run(.read, label: "Finding the pieces…", {
            try await command(["command": "cut_pieces", "object_id": key.objectID, "instance_id": key.instanceID,
                               "center": [key.center.x, key.center.y, key.center.z],
                               "rotation": [key.rotation.x, key.rotation.y, key.rotation.z]])
        })
        guard let value = result["cut_pieces"] as? [String: Any], let pieces = StudioCutPieces(json: value, key: key) else {
            throw StudioActionConflict(message: "The pieces couldn't be read.")
        }
        return pieces
    }

    /// Desktop's Cut by plane (StudioCut.swift): the object becomes its kept
    /// parts as one undo step, and the first is selected. Nil when it failed.
    func cut(_ object: StudioObject, instanceID: String, plane: StudioCutPlane, options: StudioCutOptions) async -> [String]? {
        guard await applyPendingOwnSettings() else { return nil }
        var ids: [String]?
        await perform("Cutting…") {
            guard !hasPendingOwnSettings else {
                throw StudioActionConflict(message: "Object settings changed. Apply the remaining edits before continuing.")
            }
            _ = try current(object)
            var request: [String: Any] = ["command": "cut", "object_id": object.id, "instance_id": instanceID,
                                            "center": [plane.center.x, plane.center.y, plane.center.z],
                                            "rotation": [plane.rotation.x, plane.rotation.y, plane.rotation.z],
                                            "keep_upper": options.keepUpper, "keep_lower": options.keepLower,
                                            "upper": options.upper.rawValue, "lower": options.lower.rawValue,
                                            "cut_to_parts": options.cutToParts,
                                            "dovetail": options.groove != nil,
                                            "groove": options.groove.map { groove -> [String: Any] in
                                                ["depth_mm": groove.depth, "width_mm": groove.width,
                                                 "flap_angle_deg": groove.flapAngle, "groove_angle_deg": groove.grooveAngle,
                                                 "depth_tolerance": groove.depthTolerance, "width_tolerance": groove.widthTolerance]
                                            } ?? [String: Any](),
                                            "connectors": options.connectors.map { connector -> [String: Any] in
                                                let joint = connector.joint
                                                return ["position": [connector.position.x, connector.position.y, connector.position.z],
                                                        "type": joint.type.rawValue, "style": joint.style.rawValue, "shape": joint.shape.rawValue,
                                                        "size_mm": joint.size, "depth_mm": joint.depth,
                                                        "size_tolerance": joint.sizeTolerance, "depth_tolerance": joint.depthTolerance,
                                                        "snap_gap": joint.snapGap, "snap_bulge": joint.snapBulge]
                                            }]
            if let pieces = options.pieces { request["pieces"] = pieces }
            let result = try await command(request)
            let objects = (result["cut"] as? [String: Any])?["objects"] as? [[String: Any]] ?? []
            ids = objects.compactMap { $0["object_id"] as? String }
            if let first = ids?.first { selectObject(first) }
            try await saveRecovery()
        }
        return ids
    }

    /// Desktop's Smooth for the whole object, one undo step.
    func smoothLayerHeight(_ object: StudioObject, radius: Int, keepMin: Bool) async -> StudioLayerHeightProfile? {
        var profile: StudioLayerHeightProfile?
        await perform("Smoothing layer heights…") {
            _ = try current(object)
            let result = try await command(["command": "layer_height_smooth", "object_id": object.id, "radius": radius,
                                            "keep_min": keepMin, "mesh": false])
            profile = StudioLayerHeightProfile(json: result["layer_height"] as? [String: Any] ?? [:])
            try await saveRecovery()
        }
        return profile
    }

    /// Compare Presets…: read-only, quiet (no progress overlay).
    func comparePresets(type: String, left: String, right: String) async -> StudioPresetComparison? {
        guard let result = try? await lane.run(.read, label: "Comparing presets…", {
            try await command(["command": "preset_compare", "type": type, "left": left, "right": right])
        }), let value = result["preset_compare"] as? [String: Any] else { return nil }
        return StudioPresetComparison(value, definitions: settingDefinitions)
    }

    /// Files may have changed the folder while Studio was in the background:
    /// reload then, and only then.
    func reloadUserPresetsIfChanged() async {
        guard initialized else { return }
        let folder = presetsFolder
        let current = await Task.detached(priority: .utility) { Self.presetsFingerprint(folder) }.value
        guard current != presetsFingerprint else { return }
        await perform("Loading your presets…", kind: .read) {
            try await loadUserPresets()
            try await refreshProjectCatalog(appliedSelection, force: true)
        }
    }

    /// Names, sizes and dates of the JSON and .info files under the folder.
    nonisolated static func presetsFingerprint(_ folder: URL) -> String {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return "" }
        var rows: [String] = []
        for case let url as URL in walker where ["json", "info"].contains(url.pathExtension.lowercased()) {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            rows.append(url.path + "|" + String(values.fileSize ?? 0) + "|" + String(values.contentModificationDate?.timeIntervalSince1970 ?? 0))
        }
        return rows.sorted().joined(separator: "\n")
    }

    /// Read-only, quiet: the applied edits switching to `proposed` would
    /// replace (desktop UnsavedChangesDialog). Empty when nothing would be
    /// lost, or when Studio can't compare (the switch then reports itself).
    func presetEdits(for proposed: ProfileSelection) async -> StudioPresetEdits {
        guard initialized, proposed.process != selection.process || proposed.filaments != selection.filaments else { return StudioPresetEdits() }
        // The first step of an edit: like an edit, it stops a running slice
        // instead of waiting for it (it never changes the project).
        guard let result = try? await lane.run(.edit, label: "Checking your changes…", checkGeneration: false, {
                  try await command(["command": "preset_edits", "selection": appliedSelection.commandValue, "proposed": proposed.commandValue])
              }),
              let value = result["preset_edits"] as? [String: Any] else { return StudioPresetEdits() }
        return StudioPresetEdits(value, definitions: settingDefinitions)
    }

    /// Native per-plate usage includes painted regions and global feature
    /// assignments. Keep its one-based filament convention and fail closed
    /// on a missing plate, unknown row, or a different document revision.
    func printerSyncPartFilaments() async -> Set<Int>? {
        let expected = revision
        guard initialized, !needsDocumentRefresh else { return nil }
        return try? await lane.run(.read, label: "Checking project materials…") { () -> Set<Int> in
            guard revision == expected else { throw StudioPrinterSyncError.changed }
            let response = try await command(["command": "custom_gcode", "mesh": false])
            guard let report = response["custom_gcode"] as? [String: Any],
                  let plates = report["plates"] as? [[String: Any]], !plates.isEmpty,
                  plates.count == plateLayout.plates.count, revision == expected else { throw StudioPrinterSyncError.changed }
            var used = Set<Int>()
            for (index, plate) in plates.enumerated() {
                guard Self.exactRevision(plate["plate"]) == UInt64(index),
                      let ids = plate["plate_filaments"] as? [Any] else { throw StudioPrinterSyncError.changed }
                for id in ids {
                    guard let value = Self.exactRevision(id), value > 0,
                          value <= UInt64(appliedSelection.filaments.count) else { throw StudioPrinterSyncError.changed }
                    used.insert(Int(value))
                }
            }
            return used
        }
    }

    /// A stock machine embedded by an older Bambu Studio may differ from
    /// today's bundled machine in dozens of printer options. Only the file's
    /// own, unedited preset group can establish their provenance. Never infer
    /// it from individual setting names or apply them to another printer.
    private struct ImportedPrinterSource: Decodable, Sendable {
        let printer_settings_id: String
        let printer_model: String
        let printer_variant: String
        let print_settings_id: String
        let filament_settings_id: [String]
        let different_settings_to_system: [String]
        let inherits_group: [String]?

        /// The composed config flattens nested lists with semicolons. Read
        /// the typed array instead, once from the same private staged copy.
        nonisolated static func read(_ url: URL, entries: [String]) -> Self? {
            let name = "Metadata/project_settings.config"
            guard entries.filter({ $0.caseInsensitiveCompare(name) == .orderedSame }) == [name],
                  !entries.contains(where: { $0.lowercased().hasPrefix("metadata/machine_settings") }),
                  let data = try? StudioImportFile.zipEntry(name, in: url), data.count <= 2 * 1024 * 1024,
                  let source = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
            let count = source.filament_settings_id.count
            let groups = source.different_settings_to_system
            guard (1...32).contains(count), groups.count == count + 2, groups.last == "",
                  groups.allSatisfy({ $0.utf8.count <= 65_536 }) else { return nil }
            if let parents = source.inherits_group, !parents.isEmpty {
                guard parents.count == groups.count, parents.last == "" else { return nil }
            }
            return source
        }
    }

    private struct ImportedStockPrinter {
        let project: UUID
        let generation: Int
        let difference: StudioPresetDifference.Scope
        let authored: [Set<String>]
    }
    private var importedStockPrinter: ImportedStockPrinter?

    private func captureImportedPrinter(_ source: ImportedPrinterSource) {
        importedStockPrinter = nil
        let candidates = catalog.printers.filter { $0.name == appliedSelection.printer }
        guard candidates.count == 1, let printer = candidates.first,
              printer.system == true, printer.origin == .system, !usesOfflinePrinter,
              !printer.printerModel.isEmpty, source.printer_model == printer.printerModel,
              source.printer_variant == printer.printerVariant, source.printer_settings_id == printer.name,
              source.print_settings_id == appliedSelection.process,
              source.filament_settings_id == appliedSelection.filaments,
              presetDifference.revision == revision, presetDifference.printer.preset == printer.name else { return }
        let authored = source.different_settings_to_system.map { Set($0.split(separator: ";").map(String.init)) }
        importedStockPrinter = .init(project: historyProjectID, generation: lane.generation,
                                     difference: presetDifference.printer, authored: authored)
    }

    /// An automatic switch has no confirmation dialog to recover from an
    /// incomplete comparison. Unlike a user edit this read must never stop a slice.
    func checkedPrinterPresetEdits(for proposed: ProfileSelection) async throws -> StudioPresetEdits {
        guard initialized else { throw StudioPrinterSyncError.changed }
        guard proposed.process != selection.process || proposed.filaments != selection.filaments ||
              proposed.printer != selection.printer else { return StudioPresetEdits() }
        let imported = importedStockPrinter.flatMap { original in
            original.project == historyProjectID && original.generation == lane.generation ? original : nil
        }
        let result = try await lane.run(.read, label: "Checking print settings…") {
            if proposed.printer != appliedSelection.printer {
                // preset_edits only compares process and filament overrides.
                // Device-specific overrides cannot be transplanted safely.
                let report = try await command(["command": "preset_diff", "selection": appliedSelection.commandValue])
                guard let difference = report["preset_diff"] as? [String: Any],
                      Self.exactRevision(difference["revision"]) == revision,
                      let scope = difference["printer"] as? [String: Any],
                      scope["preset"] as? String == appliedSelection.printer,
                      let rows = scope["keys"] as? [[String: Any]],
                      rows.allSatisfy({ ($0["key"] as? String)?.isEmpty == false &&
                          $0["value"] is String && $0["preset_value"] is String }) else {
                    throw StudioProblem.message("Your printer settings couldn’t be checked. The project hasn’t changed.")
                }
                if !rows.isEmpty {
                    let target = catalog.printers.filter { $0.name == proposed.printer }
                    guard let original = imported,
                          original.difference == StudioPresetDifference(difference).printer,
                          original.difference.entries.count == rows.count,
                          target.count == 1, target.first?.origin == .system, target.first?.system == true else {
                        throw StudioProblem.message("Your custom printer settings were kept. Changing printers or nozzles would replace them.")
                    }
                }
            }
            return try await command(["command": "preset_edits", "selection": appliedSelection.commandValue,
                                      "proposed": proposed.commandValue])
        }
        guard let value = result["preset_edits"] as? [String: Any],
              let rows = value["edits"] as? [[String: Any]], value["keep"] is [String: String],
              rows.allSatisfy({ ($0["key"] as? String)?.isEmpty == false &&
                  $0["yours"] is String && $0["preset"] is String }) else {
            throw StudioProblem.message("Your custom settings couldn’t be checked. The project hasn't changed.")
        }
        let edits = StudioPresetEdits(value, definitions: settingDefinitions)
        if let imported {
            // Only authored process/filament changes may override the new
            // stock preset. The native profiles edit installs its machine,
            // including its own G-code, in the same undoable transaction.
            let printerKeys = Set(imported.difference.keys)
            guard printerKeys.isDisjoint(with: edits.keep.keys) else {
                throw StudioProblem.message("The printer’s custom commands could not be separated from the print settings.")
            }
            return try edits.checkedImport(authored: imported.authored, source: appliedSelection.filaments,
                                           target: proposed.filaments, values: effectiveSettings, definitions: settingDefinitions)
        }
        return edits
    }

    func applyX2DUSBAMS(_ setup: StudioNozzleGrouping.X2DUSBAMS, routing: ProfileSelection,
                        expectedRevision: UInt64, plate: Int) async -> Bool {
        var applied = false
        await perform("Applying USB AMS setup…") {
            guard revision == expectedRevision, plateLayout.active == plate else {
                throw StudioProblem.message("The plate changed. Open AMS for USB again.")
            }
            guard routingState.editable, !routingState.globalRequiresRepair else {
                throw StudioProblem.message(routingState.issue ?? "Select a plate with a valid print setup first.")
            }
            _ = try await command(["command": "routing", "selection": routing.commandValue,
                                   "expected_revision": revision, "x2d_usb_ams": setup.commandValue,
                                   "mesh": false])
            try await reloadSettings()
            try await saveRecovery()
            applied = true
        }
        return applied
    }

    /// `keeping` carries applied edits onto the new presets (the "Keep
    /// changes" answer); nil uses the new presets' own values.
    /// `rebase` describes the change as an edit (one chip, one colour): it is
    /// shown at once, and if actions queued ahead of this one change the
    /// project first, the same edit is applied to their result instead of
    /// reapplying a stale `proposed`. `removingFilament` (0-based) removes
    /// that project filament; objects and painted regions that used it move
    /// to filament 1 and later filaments shift down (desktop
    /// Sidebar::delete_filament).
    func selectProfiles(_ proposed: ProfileSelection, expectedRevision: UInt64? = nil,
                        materialColors: [String]? = nil, keeping: [String: String]? = nil,
                        removingFilament: Int? = nil, mergingInto: Int? = nil, rebase: StudioSelectionEdit? = nil,
                        validateContext: (() throws -> Void)? = nil, editedFilamentColorIndex: Int? = nil,
                        syncedFilamentColorIndices: [Int]? = nil, replaceOnModel: (from: Int, to: Int)? = nil) async -> Bool {
        var applied = false
        let pendingID = UUID()
        if let rebase { pendingSelectionEdits.append((pendingID, rebase)); refreshShownSelection() }
        defer {
            if rebase != nil { pendingSelectionEdits.removeAll { $0.id == pendingID }; refreshShownSelection() }
        }
        let queuedAt = revision
        await perform("Applying print setup…") {
            var proposed = proposed, materialColors = materialColors
            if let expectedRevision, expectedRevision != revision {
                guard let rebase, expectedRevision == queuedAt else {
                    throw StudioProblem.message("The project changed while this was open. Close it and open it again.")
                }
                // Only actions queued ahead of this one changed the project.
                var next = appliedSelection
                var colors = appliedColors.flatMap(StudioSettingStringVectorCodec.decode)
                rebase.apply(&next, &colors)
                proposed = next
                if materialColors != nil { materialColors = colors }
            }
            let current = appliedSelection
            let removed = current.filaments.count - proposed.filaments.count
            if removed > 0 && hasObjects {
                var expected = current.filaments
                if let index = removingFilament, expected.indices.contains(index) { expected.remove(at: index) }
                guard removingFilament != nil, removed == 1, expected == proposed.filaments else {
                    throw StudioProblem.message("Remove one filament at a time.")
                }
            }
            guard !proposed.filaments.isEmpty else { throw StudioProblem.message("A project needs at least one filament.") }
            try validateContext?()
            if let materialColors {
                guard materialColors.count == proposed.filaments.count,
                      materialColors.allSatisfy({ StudioPrinterSync.normalizedColor($0) != nil }) else {
                    throw StudioProblem.message("Synced colors must cover every project filament.")
                }
            }
            if proposed == current && materialColors == nil && profileMappingIssue == nil && !routingState.globalRequiresRepair { applied = true; return }
            let routingChanged = !proposed.hasSameRouting(as: current)
            if proposed.hasSameProfileInputs(as: current) && materialColors == nil && routingChanged && !routingState.globalRequiresRepair {
                guard routingState.editable else { throw StudioProblem.message(routingState.issue ?? "Choose a single plate to edit filament grouping.") }
                _ = try await command(["command": "routing", "selection": proposed.commandValue, "expected_revision": revision,
                                       "edit_global_nozzle_groups": proposed.filamentMapMode == .customNozzles &&
                                           proposed.filamentNozzleMap != current.filamentNozzleMap])
            } else {
                var values = proposed.commandValue
                var overrides: [String: String] = keeping ?? [:]
                if let materialColors { overrides["filament_colour"] = StudioSettingStringVectorCodec.encode(materialColors) }
                if !overrides.isEmpty {
                    overrides["curr_bed_type"] = proposed.bedType
                    values["overrides"] = overrides
                }
                var request: [String: Any] = ["command": "profiles", "selection": values,
                                              "apply_filament_colors": materialColors != nil,
                                              "preserve_routing_scope": true,
                                              "repair_invalid_routing": routingState.globalRequiresRepair,
                                              "expected_revision": revision,
                                              "apply_active_routing": routingState.globalRequiresRepair || routingChanged || proposed.filaments.count != current.filaments.count]
                if let editedFilamentColorIndex { request["edit_single_filament_color"] = editedFilamentColorIndex + 1 }
                // Color Matching: the new filament takes this one's place on the model (0-based in, 1-based out).
                if let replaceOnModel { request["replace_on_model"] = ["from": replaceOnModel.from + 1, "to": replaceOnModel.to + 1] }
                if let syncedFilamentColorIndices { request["sync_filament_color_indices"] = syncedFilamentColorIndices.map { $0 + 1 } }
                // 1-based: the core moves its objects and paint to filament 1.
                if removed == 1, let index = removingFilament {
                    request["removed_filament"] = index + 1
                    // Desktop's Merge with: its objects and paint go to this filament (numbered before the removal).
                    if let target = mergingInto, target != index, current.filaments.indices.contains(target) { request["replace_filament"] = target + 1 }
                }
                _ = try await command(request)
            }
            appliedSelection = proposed; try await reloadSettings()
            try await resetUnsupportedPlateTypes()
            try await saveRecovery(); applied = true
        }
        return applied
    }

    // MARK: - Mixed filaments (StudioMixedFilament.swift)

    /// The project's mixed filaments, by 0-based filament slot.
    var mixedFilaments: [Int: StudioMixedFilament] {
        StudioMixedFilaments.parse(effectiveSettings, count: selection.filaments.count)
    }

    /// The color the engine shows for a mix of these colors (desktop's own blend). A quiet read.
    func blendedColor(_ colors: [String], shares: [Int]) async -> String? {
        let hex = colors.compactMap { StudioPrinterSync.normalizedColor($0).map { String($0.prefix(7)) } }
        guard hex.count == colors.count, hex.count == shares.count, (2...StudioMixedFilament.maximumComponents).contains(hex.count),
              shares.allSatisfy({ (1...100).contains($0) }) else { return nil }
        guard let result = try? await lane.run(.read, label: "Mixing colors…", {
            try await command(["command": "blend_colors", "colors": hex, "weights": shares])
        }) else { return nil }
        return (result["color"] as? String).flatMap { StudioPrinterSync.normalizedColor($0).map { String($0.prefix(7)) } }
    }

    /// Desktop's Color Matching: the mix of the project's other filaments closest to `target`
    /// (one material family, and one nozzle size when several are in use). nil when none comes close.
    struct ColorMatch: Equatable { let components: [Int]; let shares: [Int]; let color: String }
    func colorMatch(target: Int) async -> ColorMatch? {
        guard let colors = effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode),
              let types = effectiveSettings["filament_type"].flatMap(StudioSettingStringVectorCodec.decode),
              colors.indices.contains(target - 1), types.count == colors.count,
              let wanted = StudioPrinterSync.normalizedColor(colors[target - 1]).map({ String($0.prefix(7)) }) else { return nil }
        let mixed = Set(mixedFilaments.keys)
        let sizes = selection.severalSizes ? selection.alignedNozzleSizes : []
        // The target and filaments of its very color would only "match" themselves.
        let candidates: [[String: Any]] = colors.indices.compactMap { index in
            guard index != target - 1, !mixed.contains(index),
                  let hex = StudioPrinterSync.normalizedColor(colors[index]).map({ String($0.prefix(7)) }), hex != wanted else { return nil }
            var entry: [String: Any] = ["index": index + 1, "color": hex, "type": types[index]]
            if sizes.indices.contains(index) { entry["nozzle_size"] = sizes[index] }
            return entry
        }
        guard candidates.count >= 2, let result = try? await lane.run(.read, label: "Matching the color…", {
            try await command(["command": "color_match", "target": wanted, "filaments": candidates])
        }), let match = result["color_match"] as? [String: Any], match["found"] as? Bool == true,
              let components = match["components"] as? [Int], let shares = match["shares"] as? [Int],
              components.count == shares.count, components.count >= 2, let color = match["color"] as? String else { return nil }
        return ColorMatch(components: components, shares: shares, color: color)
    }

    /// Adds a mixed filament after the project's filaments (`slot` nil), or changes the
    /// mix in a slot. `color` is its blended color (`blendedColor`). One undo step.
    /// `replacing` (1-based, Color Matching): what printed with that filament prints with the new mix.
    func saveMixedFilament(_ mix: StudioMixedFilament, color: String, at slot: Int?, replacing: Int? = nil) async -> Bool {
        let mixes = mixedFilaments
        var proposed = selection
        let count = proposed.filaments.count
        guard var colors = effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode), colors.count == count,
              let types = effectiveSettings["filament_type"].flatMap(StudioSettingStringVectorCodec.decode), types.count == count else {
            error = "The project's filaments could not be read. Try again."; return false
        }
        var others = mixes; if let slot { others[slot] = nil }
        if let issue = StudioMixedFilaments.issue(mix, types: types, mixedSlots: Set(mixes.keys)) { error = issue; return false }
        // Several nozzle sizes: a mix prints from one hotend size (desktop refuses mixing sizes).
        let componentSizes = Set(mix.components.compactMap { proposed.alignedNozzleSizes.indices.contains($0 - 1) ? proposed.alignedNozzleSizes[$0 - 1] : nil })
        if proposed.severalSizes, componentSizes.count > 1 {
            error = "A mixed filament's filaments must print with the same nozzle size."; return false
        }
        _ = others
        if let slot {
            // An existing mix changes as settings: the filament list itself stays as it is
            // (the profile request leaves these settings alone when no filament is added).
            guard mixes[slot] != nil else { error = "That mixed filament is no longer in the project."; return false }
            let previous = mixes[slot]
            colors[slot] = color
            // Only this slot changes: the other mixes keep their own text (custom curves included).
            var values = StudioMixedFilaments.writing(mix, at: slot, count: count, into: effectiveSettings, previous: previous)
            values["filament_colour"] = StudioSettingStringVectorCodec.encode(colors)
            // A gradient needs sublayers (desktop asks; here the sheet says so).
            if mix.gradient { values["enable_mixed_color_sublayer"] = "1" }
            return await updateSettings(values).didCommit
        }
        guard count < 32 else { error = "A project holds up to 32 filaments."; return false }
        // The new slot takes the first component's preset and nozzle, as desktop's does.
        let first = mix.components[0] - 1
        proposed.filaments.append(proposed.filaments[first])
        if proposed.filamentMap.count == count { proposed.filamentMap.append(proposed.filamentMap[first]) }
        if proposed.filamentVolumeMap.count == count { proposed.filamentVolumeMap.append(proposed.filamentVolumeMap[first]) }
        if proposed.severalSizes { proposed.filamentNozzleSizes = proposed.alignedNozzleSizes.dropLast() + [proposed.alignedNozzleSizes[first]] }
        colors.append(color)
        guard await selectProfiles(proposed, materialColors: colors,
                                   keeping: StudioMixedFilaments.writing(mix, at: count, count: proposed.filaments.count,
                                                                         into: effectiveSettings, previous: nil),
                                   replaceOnModel: replacing.map { (from: $0 - 1, to: count) }) else { return false }
        if mix.gradient, effectiveSettings["enable_mixed_color_sublayer"] != "1" {
            _ = await updateSettings(["enable_mixed_color_sublayer": "1"])
        }
        return true
    }

    // MARK: - Several nozzle sizes on one plate (2.9.1, H3C)

    /// The printer's several-sizes support, when the project's printer has a hotend rack.
    var severalSizesSupport: StudioSeveralSizes? {
        catalog.printers.first { $0.name == selection.printer }?.severalSizes
    }

    /// Desktop's "Multi-diameter mode": every hotend keeps its size, every filament keeps the size it
    /// prints with now, and the printer preset moves to the model's anchor size (0.4). One undo step.
    func useSeveralSizes() async -> Bool {
        guard let printer = catalog.printers.first(where: { $0.name == selection.printer }), let support = printer.severalSizes else {
            error = "This printer prints one nozzle size at a time."; return false
        }
        var proposed = selection
        guard !proposed.severalSizes else { return true }
        let size = ProfileSelection.sizeText(printer.printerVariant)
        if size != support.anchor {
            guard let anchor = catalog.printers.first(where: {
                $0.system == true && $0.printerModel == printer.printerModel && ProfileSelection.sizeText($0.printerVariant) == support.anchor
            }), let choices = await choices(printer: anchor.name, process: proposed.process) else {
                error = "This printer's \(support.anchor) mm preset is missing."; return false
            }
            proposed.process = StudioProfileChoice.process(for: anchor.name, current: proposed.process, previous: catalog, choices: choices)
            guard !proposed.process.isEmpty else { error = "No process fits this printer's \(support.anchor) mm preset."; return false }
            proposed.printer = anchor.name
        }
        proposed.severalSizes = true
        proposed.nozzleConfiguration = proposed.nozzleConfiguration.map { $0.filter { $0.count > 0 }.map { var run = $0; run.diameter = size; return run } }
        proposed.filamentNozzleSizes = proposed.filaments.map { _ in size }
        return await selectProfiles(proposed)
    }

    /// Several sizes: what each other nozzle size uses for layer height and the line widths, by key
    /// and size (desktop lists these under those rows). Empty outside several-sizes mode.
    @Published private(set) var nozzleMirrors: [String: [String: Double]] = [:]
    nonisolated static let nozzleMirrorKeys = ["layer_height", "initial_layer_print_height", "line_width", "initial_layer_line_width",
        "initial_layer_infill_line_width", "outer_wall_line_width", "inner_wall_line_width", "top_surface_line_width",
        "sparse_infill_line_width", "internal_solid_infill_line_width", "support_line_width"]
    func refreshNozzleMirrors() async {
        guard selection.severalSizes, let support = severalSizesSupport else {
            if !nozzleMirrors.isEmpty { nozzleMirrors = [:] }; return
        }
        let sizes = support.sizes.filter { $0 != support.anchor }
        guard let result = try? await lane.run(.read, label: "Reading nozzle sizes…", {
            try await command(["command": "nozzle_mirrors", "keys": Self.nozzleMirrorKeys, "sizes": sizes])
        }), let values = result["nozzle_mirrors"] as? [String: [String: Double]] else { return }
        if values != nozzleMirrors { nozzleMirrors = values }
    }

    /// Back to one nozzle size on the same printer preset: the hotends keep their flows and every
    /// filament moves to this preset's own preset of the same filament.
    func useOneSize() async -> Bool {
        guard selection.severalSizes else { return true }
        var proposed = StudioProfileChoice.oneSize(selection)
        proposed.filaments = StudioProfileChoice.materials(selection.filaments, previous: catalog, choices: catalog)
        return await selectProfiles(proposed)
    }

    /// One hotend of the rack (0-based, in slot order) set to a size and flow. A size a filament
    /// still prints with cannot disappear: that filament is named instead.
    func setHotend(extruder: Int, slot: Int, size: String, flow: Int) async -> Bool {
        var proposed = selection
        guard proposed.severalSizes, proposed.nozzleConfiguration.indices.contains(extruder) else { return false }
        var slots = proposed.nozzleConfiguration[extruder].filter { $0.count > 0 }.flatMap { run in
            Array(repeating: StudioNozzleCount(volumeType: run.volumeType, count: 1, diameter: run.diameter), count: run.count)
        }
        guard slots.indices.contains(slot) else { return false }
        slots[slot] = StudioNozzleCount(volumeType: flow, count: 1, diameter: size)
        var runs: [StudioNozzleCount] = []
        for hotend in slots {
            if let last = runs.last, last.kind == hotend.kind { runs[runs.count - 1].count += 1 } else { runs.append(hotend) }
        }
        proposed.nozzleConfiguration[extruder] = runs
        if let issue = Self.sizeIssue(proposed) { error = issue; return false }
        proposed.nozzleVolumeTypes[extruder] = Set(runs.map(\.volumeType)).count > 1 ? 2 : runs[0].volumeType
        return await selectProfiles(proposed)
    }

    /// Filament `index` (0-based) prints with a hotend of this size and flow. The engine moves it to
    /// that size's preset of the same filament.
    func setFilamentNozzle(_ index: Int, size: String, flow: Int) async -> Bool {
        var proposed = selection
        guard proposed.severalSizes, proposed.filaments.indices.contains(index) else { return false }
        if let mix = mixedFilaments.first(where: { $0.value.components.contains(index + 1) }),
           mix.value.components.contains(where: { $0 != index + 1 && proposed.alignedNozzleSizes[$0 - 1] != size }) {
            error = "Mixed filament \(mix.key + 1) uses this filament. A mix prints from one nozzle size."; return false
        }
        proposed.filamentNozzleSizes = proposed.alignedNozzleSizes
        proposed.filamentNozzleSizes[index] = size
        // A mix made from this filament follows it.
        for (slot, mix) in mixedFilaments where mix.components.contains(index + 1) && proposed.filamentNozzleSizes.indices.contains(slot) {
            proposed.filamentNozzleSizes[slot] = size
        }
        if proposed.filamentVolumeMap.indices.contains(index) { proposed.filamentVolumeMap[index] = flow }
        if let issue = Self.sizeIssue(proposed) { error = issue; return false }
        return await selectProfiles(proposed)
    }

    /// A filament whose nozzle size no hotend has any more.
    nonisolated static func sizeIssue(_ selection: ProfileSelection) -> String? {
        guard selection.severalSizes else { return nil }
        let hotends = Set(selection.hotendSizes)
        if let index = selection.alignedNozzleSizes.firstIndex(where: { !hotends.contains($0) }) {
            return "Filament \(index + 1) prints with a \(selection.alignedNozzleSizes[index]) mm nozzle. Give it another size first."
        }
        return nil
    }

    /// PartPlateList::check_all_plate_local_bed_type (PartPlate.cpp:5431-5456):
    /// after a printer change, plate types the printer can't use fall back to
    /// "Same as Global Plate Type".
    private func resetUnsupportedPlateTypes() async throws {
        let printerModel = catalog.printers.first { $0.name == appliedSelection.printer }?.printerModel ?? ""
        guard let excluded = StudioSidebar.unsupportedPlates[printerModel], !excluded.isEmpty else { return }
        for plate in plateLayout.plates {
            guard let bed = plate.settings.bedType, excluded.contains(bed) else { continue }
            _ = try await command(["command": "plate_settings", "plate": plate.index,
                                   "settings": ["curr_bed_type": NSNull()], "mesh": false])
        }
    }

    func synchronizePrinter(_ proposal: StudioPrinterSyncProposal, inventory: StudioPrinterSyncInventory,
                            device: StudioDeviceStore, expectedRevision: UInt64,
                            syncedSlotSelections: [String: String]? = nil) async -> Bool {
        let project = historyProjectID
        let applied = await selectProfiles(proposal.selection, expectedRevision: expectedRevision, materialColors: proposal.colors,
            validateContext: {
                guard try device.printerSyncInventory(inventory.kind, catalog: self.catalog) == inventory else { throw StudioPrinterSyncError.changed }
            }, syncedFilamentColorIndices: inventory.kind == .filaments ? Array(inventory.slots.indices) : nil)
        if applied, let selected = syncedSlotSelections, let colors = proposal.colors {
            recordSyncedFilamentOrigin(project: project, selection: proposal.selection, colors: colors,
                                       inventory: inventory, selected: selected, device: device)
        }
        return applied
    }
    /// Records only the exact result of an explicit successful filament Sync.
    func recordSyncedFilamentOrigin(project: UUID, selection expected: ProfileSelection, colors: [String],
                                    inventory: StudioPrinterSyncInventory, selected: [String: String], device: StudioDeviceStore) {
        syncedFilamentOrigin = nil
        guard project == historyProjectID, selection == expected,
              effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) == colors,
              (try? device.printerSyncInventory(.filaments, catalog: catalog)) == inventory,
              let observation = device.printerSyncObservation() else { return }
        syncedFilamentOrigin = StudioSyncedFilamentOrigin(project: project, revision: revision, selection: expected,
            colors: colors, inventory: inventory, observation: observation, selected: selected)
    }
    func recordChosenFilamentSlots(project: UUID, selection expected: ProfileSelection, colors: [String],
                                   inventory: StudioPrinterSyncInventory, slots: [Int: StudioPrinterSyncSlot], chosenIndex: Int,
                                   device: StudioDeviceStore) {
        guard project == historyProjectID, selection == expected,
              effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) == colors,
              let current = try? device.printerSyncInventory(.filaments, catalog: catalog),
              inventory.binding == current.binding, inventory.model == current.model,
              StudioProjectSpoolMatcher.printerMatches(selection: expected, catalog: catalog, inventory: current),
              let chosen = slots[chosenIndex], current.slots.contains(chosen),
              let observation = device.printerSyncObservation() else { return }
        let retained = slots.filter { current.slots.contains($0.value) }
        guard let origin = StudioSyncedFilamentOrigin(project: project, revision: revision, selection: expected,
            colors: colors, inventory: current, observation: observation, slotsByIndex: retained) else { return }
        objectWillChange.send()
        syncedFilamentOrigin = origin
    }

    func recordAutomaticPrinterSlots(project: UUID, selection expected: ProfileSelection, colors: [String],
                                     inventory: StudioPrinterSyncInventory?, slots: [Int: StudioPrinterSyncSlot],
                                     device: StudioDeviceStore) {
        guard project == historyProjectID, selection == expected else { return }
        syncedFilamentOrigin = nil
        guard let inventory, let first = slots.keys.min() else { return }
        recordChosenFilamentSlots(project: project, selection: expected, colors: colors,
                                  inventory: inventory, slots: slots, chosenIndex: first, device: device)
    }

    /// Only current reports for the same printer and project can supply a preferred physical spool.
    func currentSyncedFilamentSlots(in inventory: StudioPrinterSyncInventory, device: StudioDeviceStore) -> [Int: StudioPrinterSyncSlot] {
        liveSyncedFilamentSlots(matching: inventory, device: device)
    }

    private func liveSyncedFilamentSlots(matching inventory: StudioPrinterSyncInventory? = nil,
                                         device: StudioDeviceStore) -> [Int: StudioPrinterSyncSlot] {
        guard var origin = syncedFilamentOrigin else { return [:] }
        guard let current = try? device.printerSyncInventory(.filaments, catalog: catalog),
              let colors = effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode),
              StudioProjectSpoolMatcher.printerMatches(selection: selection, catalog: catalog, inventory: current),
              let observation = device.printerSyncObservation() else {
            syncedFilamentOrigin = nil
            return [:]
        }
        origin.retireChangedSlots(project: historyProjectID, selection: selection, colors: colors, current: current, observation: observation)
        syncedFilamentOrigin = origin.slotsByIndex.isEmpty ? nil : origin
        // The callers that provide inventory may still be displaying an older snapshot.
        guard inventory == nil || current == inventory else { return [:] }
        return origin.slotsByIndex
    }

    func currentSyncedFilamentSlot(_ index: Int, device: StudioDeviceStore) -> StudioPrinterSyncSlot? {
        liveSyncedFilamentSlots(device: device)[index]
    }
    /// A display label only; saved project names and exported geometry keep their original names.
    func displayName(for object: StudioObject) -> String {
        let name = object.name.isEmpty ? "Untitled object" : object.name
        let siblings = objects.filter { $0.name == object.name }
        guard siblings.count > 1, let index = siblings.firstIndex(where: { $0.id == object.id }) else { return name }
        return name + " · " + String(index + 1)
    }

    /// The inspector should start on the same plate as the canvas and Slice.
    /// An object may have a different instance on another plate.
    private func selectFirstMemberOnActivePlate() {
        guard let member = activePlate.members.first else { deselectAll(); return }
        selectObject(member.objectID, instanceID: member.instanceID)
    }

    func selectObject(_ id: String, instanceID: String? = nil) {
        // An explicit pick must resolve both identities, including a second
        // instance of the already-selected object.
        guard let object = objects.first(where: { $0.id == id }) else { deselectAll(); return }
        let instance = instanceID.flatMap { target in object.instances.first { $0.id == target } }
            ?? (instanceID == nil ? editingInstance(for: object) ?? object.instances.first : nil)
        guard let instance else { deselectAll(); return }
        // A plain tap or row pick selects only this object.
        if selectedObjectIDs.count > 1 { selectedObjectIDs = [] }
        selectedObjectID = id
        selectedInstanceID = instance.id
        // Desktop: selecting an object makes its plate the current plate.
        if let plate = plateLayout.plate(containing: id, instanceID: instance.id),
           plate.index != plateLayout.active {
            // Its own action, queued after whatever runs now (never part of it).
            Task { await StudioActionLane.$owner.withValue(nil) { await self.selectPlate(plate.index) } }
        }
    }

    // MARK: - Multi-select (spec lay-on-face-and-multiselect §2)

    /// Cmd- or Shift-click, a tap in Select multiple, or a row's circle: adds
    /// the object to the selection, or removes it.
    func toggleSelection(_ id: String) {
        guard objects.contains(where: { $0.id == id }) else { return }
        if selectedObjectIDs.contains(id) {
            selectedObjectIDs.removeAll { $0 == id }
            selectedObjectID = selectedObjectIDs.last
        } else {
            selectedObjectIDs.append(id)
            selectedObjectID = id
        }
    }

    /// Rectangle selection: these objects join the selection (already
    /// selected ones stay); the last one becomes the primary.
    func addToSelection(_ ids: [String]) {
        for id in ids where objects.contains(where: { $0.id == id }) && !selectedObjectIDs.contains(id) { toggleSelection(id) }
    }

    /// Select All (⌘A): every object, the current primary kept last.
    func selectAllObjects() {
        guard let fallback = objects.last?.id else { return }
        let primary = selectedObjectID.flatMap { id in objects.contains { $0.id == id } ? id : nil } ?? fallback
        selectedObjectIDs = objects.map(\.id).filter { $0 != primary } + [primary]
        selectedObjectID = primary
    }

    /// The toolbar's Select toggle: taps add and remove objects while on.
    func toggleMultiSelectMode() {
        multiSelectMode.toggle()
        if multiSelectMode { exitCanvasMode(commitEditing: false) }
    }

    func deselectAll() {
        selectedObjectID = nil
        multiSelectMode = false
    }

    /// "3 Objects" for undo names and titles.
    var selectionTitle: String { "\(selectedObjectIDs.count) Objects" }

    /// One undo step for an edit of every selected object (core "batch").
    /// `select` picks what is selected afterwards from the batch results.
    private func groupEdit(_ label: String, progress: String, ops: [[String: Any]],
                           select: (([[String: Any]]) -> [String])? = nil) async {
        guard !ops.isEmpty else { return }
        await perform(progress, resourceScope: progress.hasPrefix("Scaling") ? .scale : nil) {
            for object in selectedObjects { _ = try current(object) }
            let request: [String: Any] = ["command": "batch", "ops": ops, "label": label, "mesh": true]
            let posesOnly = Self.isPoseCommand(request)
            let response = posesOnly ? try await poseCommand(request) : try await command(request)
            if let select {
                let results = (response["batch"] as? [String: Any])?["results"] as? [[String: Any]] ?? []
                let ids = select(results).filter { id in objects.contains { $0.id == id } }
                if !ids.isEmpty { selectedObjectIDs = ids; selectedObjectID = ids.last }
            }
            if posesOnly { try await saveTranslationRecovery() } else { try await saveRecovery() }
        }
    }

    private func instanceOps(_ make: (StudioObject, StudioInstance) -> [String: Any]) -> [[String: Any]] {
        selectedObjects.flatMap { object in object.instances.map { make(object, $0) } }
    }

    /// Desktop's Copy: the selected objects (or the one selected) to the clipboard.
    func copySelection() async {
        let chosen = selectedObjects.isEmpty ? (selectedObject.map { [$0] } ?? []) : selectedObjects
        guard !chosen.isEmpty else { return }
        await perform(chosen.count > 1 ? "Copying \(chosen.count) objects…" : "Copying \(chosen[0].name)…", kind: .output) {
            for object in chosen { _ = try current(object) }
            let reply = try await command(["command": "copy_objects", "object_ids": chosen.map(\.id)])
            clipboardFootprints = ((reply["copied"] as? [String: Any])?["footprints"] as? [[Double]]) ?? []
        }
    }
    /// Desktop's Cut: Copy, then Delete as one undo step.
    var canCut: Bool { !selectedObjectIDs.isEmpty || selectedObject != nil }
    func cutSelection() async {
        guard canCut else { return }
        let chosen = selectedObjects.isEmpty ? (selectedObject.map { [$0] } ?? []) : selectedObjects
        await copySelection()
        guard error == nil, !clipboardFootprints.isEmpty else { return }
        let ops: [[String: Any]] = chosen.flatMap { object in
            object.instances.map { ["command": "delete", "object_id": object.id, "instance_id": $0.id] }
        }
        let label = chosen.count == 1 ? "Cut " + (chosen[0].name.isEmpty ? "Object" : chosen[0].name) : "Cut \(chosen.count) Objects"
        await perform(chosen.count > 1 ? "Cutting \(chosen.count) objects…" : "Cutting \(chosen[0].name)…") {
            for object in chosen { _ = try current(object) }
            _ = try await command(["command": "batch", "ops": ops, "label": label, "mesh": true])
            try await saveRecovery()
        }
    }
    /// Desktop's Paste: the clipboard's objects at free spots on the current plate.
    func paste() async {
        guard canPaste else { return }
        await perform(clipboardFootprints.count > 1 ? "Pasting \(clipboardFootprints.count) objects…" : "Pasting…") {
            let plate = plateLayout.activePlate
            let bed = StudioClonePlacement.Rect(minimum: plate.origin, maximum: plate.origin + plate.size)
            let obstacles: [StudioClonePlacement.Rect] = objects.flatMap { object in
                object.instances.compactMap { instance in
                    guard let low = instance.boundsMin, let high = instance.boundsMax, low.count >= 2, high.count >= 2 else { return nil }
                    return StudioClonePlacement.Rect(minimum: SIMD2(low[0], low[1]), maximum: SIMD2(high[0], high[1]))
                }
            }
            let sizes = clipboardFootprints.map { SIMD2($0.first ?? 0, $0.count > 1 ? $0[1] : 0) }
            let centers = StudioClonePlacement.pasteCenters(sizes: sizes, plate: bed, obstacles: obstacles)
            let response = try await command(["command": "paste_objects", "centers": centers.map { [$0.x, $0.y] }, "mesh": true])
            let pasted = ((response["pasted"] as? [String: Any])?["pasted"] as? [[String: Any]] ?? []).compactMap { $0["object_id"] as? String }
            if pasted.count == 1, let id = pasted.first { selectObject(id) }
            else if !pasted.isEmpty { selectedObjectIDs = pasted; selectedObjectID = pasted.last }
            try await saveRecovery()
        }
    }

    func deleteSelection() async {
        let count = selectedObjectIDs.count
        await groupEdit("Delete \(count) Objects", progress: "Deleting \(count) objects…",
                        ops: instanceOps { ["command": "delete", "object_id": $0.id, "instance_id": $1.id] })
    }

    /// Clone: one copy of each, shifted together beside the group so their
    /// layout is kept; the copies become the selection.
    private static let cloneClearanceMessage = "There isn’t room to clone with the print head clearance this plate needs. Move the objects apart or use another plate."

    func cloneSelection() async {
        let count = selectedObjectIDs.count
        let boxes = selectedObjects.flatMap { $0.instances }.compactMap { instance -> (Double, Double)? in
            guard let low = instance.boundsMin, let high = instance.boundsMax else { return nil }
            return (low[0], high[0])
        }
        let width = (boxes.map(\.1).max() ?? 0) - (boxes.map(\.0).min() ?? 0)
        let shift = width + 10
        var byPlate: [Int: [StudioInstance]] = [:]
        for object in selectedObjects {
            guard let instance = object.instances.first else { continue }
            let plate = plateLayout.plate(containing: object.id, instanceID: instance.id) ?? plateLayout.activePlate
            byPlate[plate.index, default: []].append(instance)
        }
        var offsets: [String: SIMD2<Double>] = [:]
        for plate in plateLayout.plates where plate.effectivePrintSequence == "by object" {
            guard let group = byPlate[plate.index] else { continue }
            guard let safe = StudioClonePlacement.sequentialTranslations(for: group, objects: objects, plate: plate, copies: 1).first else {
                report(StudioProblem.message(Self.cloneClearanceMessage))
                return
            }
            for instance in group { offsets[instance.id] = safe }
        }
        let ops: [[String: Any]] = selectedObjects.compactMap { object in
            guard let instance = object.instances.first else { return nil }
            let offset = offsets[instance.id] ?? SIMD2(shift, 0)
            return ["command": "duplicate", "object_id": object.id, "instance_id": instance.id, "translation_mm": [offset.x, offset.y, 0]]
        }
        await groupEdit("Clone \(count) Objects", progress: "Cloning \(count) objects…", ops: ops) { results in
            results.compactMap { $0["object_id"] as? String }
        }
    }

    func setFilamentForSelection(_ filament: Int) async {
        guard filament >= 1, filament <= selection.filaments.count else { return }
        let count = selectedObjectIDs.count
        let ops: [[String: Any]] = selectedObjects.map { ["command": "object_filament", "object_id": $0.id, "filament": filament] }
        await groupEdit("Change Filament of \(count) Objects", progress: "Changing filament…", ops: ops)
    }

    func orientSelection() async {
        let count = selectedObjectIDs.count
        await groupEdit("Auto Orient \(count) Objects", progress: "Orienting \(count) objects…",
                        ops: instanceOps { ["command": "orient", "object_id": $0.id, "instance_id": $1.id] })
    }

    func mirrorSelection(axis: Int) async {
        let count = selectedObjectIDs.count
        await groupEdit("Mirror \(count) Objects", progress: "Mirroring \(count) objects…",
                        ops: instanceOps { ["command": "mirror", "object_id": $0.id, "instance_id": $1.id, "axis": axis] })
    }

    func setPrintableForSelection(_ printable: Bool) async {
        let count = selectedObjectIDs.count
        await groupEdit((printable ? "Include " : "Exclude ") + "\(count) Objects", progress: "Updating \(count) objects…",
                        ops: instanceOps { ["command": "printable", "object_id": $0.id, "instance_id": $1.id, "printable": printable] })
    }

    /// What the refused slice needs, in plain words, with the move that clears it when there is room.
    var nozzleReachAdvice: StudioNozzleReachAdvice? {
        guard let reach = nozzleReach, reach.message == error,
              let profile = StudioToolReachability.Profile(settings: effectiveSettings) else { return nil }
        return StudioNozzleReachAdvice.make(reach, profile: profile)
    }

    /// One tap on the error: slide the refused parts (every part on the plate when it was a brim
    /// or skirt) just clear of the strip. One undo step; the plate is sliced again by the owner.
    @discardableResult
    func moveIntoNozzleReach() async -> Bool {
        guard let reach = nozzleReach, let advice = nozzleReachAdvice, let shift = advice.shift,
              let plate = plateLayout.plate(reach.plate) else { return false }
        let members = plate.members.filter { member in
            advice.targets.map { $0.contains(.init(objectID: member.objectID, instanceID: member.instanceID)) } ?? true
        }
        var ops: [[String: Any]] = []
        for member in members {
            guard let object = objects.first(where: { $0.id == member.objectID }),
                  let instance = object.instances.first(where: { $0.id == member.instanceID }) else { continue }
            let offset = (0..<3).map { instance.offset.indices.contains($0) ? instance.offset[$0] : 0 }
            ops.append(["command": "transform", "object_id": object.id, "instance_id": instance.id,
                        "offset_mm": [offset[0] + shift.x, offset[1] + shift.y, offset[2]],
                        "rotation_degrees": instance.rotation, "scale": instance.scale])
        }
        guard !ops.isEmpty else { return false }
        let before = revision
        await groupEdit("Move Into Nozzle Reach", progress: "Moving into the nozzle's reach…", ops: ops)
        guard revision != before else { return false }
        if error == reach.message { error = nil }
        return true
    }

    /// Moves every selected object by the same amount (a group drag, the
    /// arrow keys, the group bar's X and Y).
    @discardableResult
    func moveSelection(by delta: SIMD2<Double>) async -> Bool {
        guard simd_length(delta) > 1e-6 else { return false }
        let count = selectedObjectIDs.count
        let ops = instanceOps { object, instance in
            let offset = (0..<3).map { instance.offset.indices.contains($0) ? instance.offset[$0] : 0 }
            return ["command": "transform", "object_id": object.id, "instance_id": instance.id,
                    "offset_mm": [offset[0] + delta.x, offset[1] + delta.y, offset[2]],
                    "rotation_degrees": instance.rotation, "scale": instance.scale]
        }
        let before = revision
        await groupEdit("Move \(count) Objects", progress: "Moving \(count) objects…", ops: ops)
        return revision != before
    }

    private struct RotationInputCache {
        let project: UUID
        let revision: UInt64
        let selection: [String]
        let primary: String?
        let poses: String
        let meshIDs: Set<String>
        let settings: [String: String]
        let plates: StudioPlateLayout
        let sampled: Bool
        let targets: [StudioViewportRotationTarget]
    }
    private var rotationInputCache: RotationInputCache?
    private var rotationGeometryCache = StudioRotationGeometryCache()
    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    var diagnosticRotationGeometryBuildCount: Int { rotationGeometryCache.buildCount }
    var diagnosticRotationGeometryEntryCount: Int { rotationGeometryCache.entryCount }
    #endif
    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    // Owner-scoped, nonpublished evidence of real exact geometry preparation.
    private(set) var diagnosticRotationInputBuildCount = 0
    #endif

    var viewportRotationTargets: [StudioViewportRotationTarget] {
        let multiple = selectedObjectIDs.count > 1
        let chosen = multiple ? selectedObjects : (selectedObject.map { [$0] } ?? [])
        let poseKey = (selectedInstanceID ?? "") + "|" + chosen.flatMap { object in object.instances.map { instance in
            object.id + "/" + instance.id + ":" + String(describing: StudioPlacementPose(instance: instance))
        }}.joined(separator: "|")
        let chosenIDs = Set(chosen.map(\.id))
        let meshIDs = Set(meshes.filter { chosenIDs.contains($0.objectID) }.map(\.id))
        if let cached = rotationInputCache, cached.project == historyProjectID, cached.meshIDs == meshIDs, cached.revision == revision, cached.selection == selectedObjectIDs,
           cached.primary == selectedObjectID, cached.poses == poseKey, cached.settings == effectiveSettings,
           cached.plates == plateLayout, cached.sampled == displayMeshSampled { return cached.targets }
        #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        diagnosticRotationInputBuildCount += 1
        #endif
        let retainedKeys = Set(chosen.flatMap { object in
            (multiple ? object.instances : editingInstance(for: object).map { [$0] } ?? []).map { object.id + "\u{1}" + $0.id }
        })
        rotationGeometryCache.retain(owner: historyProjectID, keys: retainedKeys)
        let targets = chosen.flatMap { object -> [StudioViewportRotationTarget] in
            let instances = multiple ? object.instances : editingInstance(for: object).map { [$0] } ?? []
            return instances.map { instance in
                let pose = StudioPlacementPose(instance: instance)
                let parts = meshes.filter { $0.objectID == object.id && $0.instanceID == instance.id && $0.volumeType == 0 }
                let sources = parts.map { mesh -> StudioRotationGeometryCache.Source in
                    if let base = poseMeshBases[StudioSceneTranslation.key(mesh)], base.displayID == mesh.id,
                       let originalPose = base.placementPose {
                        return .init(id: base.baseID, volumeID: mesh.volumeID, vertices: base.vertices, pose: originalPose)
                    }
                    return .init(id: mesh.id, volumeID: mesh.volumeID, vertices: mesh.vertices, pose: pose)
                }
                let commonBasis = sources.first.map { first in sources.allSatisfy { $0.pose == first.pose } } ?? false
                let geometry = commonBasis ? rotationGeometryCache.geometry(key: object.id + "\u{1}" + instance.id,
                    sources: sources, sampled: displayMeshSampled) :
                    StudioPlacementGeometry.make(buffers: parts.map(\.vertices), pose: pose, sampled: displayMeshSampled)
                let context = StudioPlacementContext(pose: pose, geometry: geometry,
                    bed: placementBed(objectID: object.id, instanceID: instance.id),
                    extruders: placementExtruders(for: object), reportedBounds: instance.reportedPlacementBox)
                return StudioViewportRotationTarget(objectID: object.id, instanceID: instance.id, context: context)
            }
        }
        rotationInputCache = .init(project: historyProjectID, revision: revision, selection: selectedObjectIDs, primary: selectedObjectID,
            poses: poseKey, meshIDs: meshIDs, settings: effectiveSettings, plates: plateLayout, sampled: displayMeshSampled, targets: targets)
        return targets
    }

    var viewportRotationSource: StudioViewportRotationSource {
        let targets = viewportRotationTargets
        let keys = Set(targets.map(\.key))
        return StudioViewportRotationSource(revision: documentRevision, selectedObjectIDs: Set(selectedObjectIDs),
            primaryObjectID: selectedObjectID,
            poses: Dictionary(uniqueKeysWithValues: targets.map { ($0.key, $0.context.pose) }),
            meshIDs: Set(meshes.filter { keys.contains($0.objectID + "\u{1}" + $0.instanceID) }.map(\.id)))
    }

    /// Validate inside the lane: an Undo/edit ahead of this request may not
    /// have published its new revision when the gesture releases.
    @discardableResult
    func commitViewportRotation(_ commit: StudioViewportRotationCommit) async -> Bool {
        guard !commit.transforms.isEmpty else { return false }
        var applied = false
        let count = Set(commit.transforms.map(\.objectID)).count
        await perform(count > 1 ? "Rotating \(count) objects…" : "Rotating object…", resourceScope: .rotate) {
            guard viewportRotationSource == commit.source,
                  Set(commit.transforms.map { $0.objectID + "\u{1}" + $0.instanceID }) == Set(commit.source.poses.keys),
                  commit.transforms.count == commit.source.poses.count else {
                throw StudioActionConflict(message: "The selection changed before this rotation could run. Try the rotation again.")
            }
            var ops: [[String: Any]] = []
            for change in commit.transforms {
                guard let object = objects.first(where: { $0.id == change.objectID }),
                      let instance = try current(object).instances.first(where: { $0.id == change.instanceID }) else {
                    throw StudioActionConflict(message: "The object changed before this rotation could run.")
                }
                if Self.samePose(instance, change) { continue }
                // The exact single/group plan already owns its settling shift.
                // A second per-instance drop would destroy relative heights.
                ops.append(["command": "transform", "object_id": change.objectID, "instance_id": change.instanceID,
                            "offset_mm": change.offset, "rotation_degrees": change.rotation, "scale": change.scale])
            }
            guard !ops.isEmpty else { return }
            if commit.transforms.count == 1 {
                // One object: the engine puts it back on the plate itself, from its exact shape, as
                // desktop's do_rotate does (an object sunk on purpose stays sunk). The plan's own
                // lift comes from this app's single-precision copy of the mesh and can leave the
                // object a hair under the plate, which the print file's picture then refuses
                // (owner, 13 Nov 2026: "it should automatically lift it no?").
                var single = ops[0]; single["settle_on_bed"] = true
                _ = try await poseCommand(single)
            } else {
                _ = try await poseCommand(["command": "batch", "ops": ops, "label": "Rotate \(count) Objects"])
            }
            applied = true
            try await saveTranslationRecovery()
        }
        return applied
    }

    func rotateSelection(byDegrees degrees: Double, axis: Int = 2) async {
        guard degrees.isFinite, abs(degrees.truncatingRemainder(dividingBy: 360)) > 1e-9,
              let changes = StudioPrepareRotation.plans(viewportRotationTargets, axis: axis, degrees: degrees) else { return }
        let commit = StudioViewportRotationCommit(source: viewportRotationSource, transforms: changes.map(\.transform))
        await commitViewportRotation(commit)
    }

    /// Scales about the selection's XY centre and each instance's retained
    /// bottom. These planned offsets must not be independently settled again.
    func scaleSelection(by factor: Double) async {
        guard factor.isFinite, factor > 0, abs(factor - 1) > 1e-9, let center = selectionCenter else { return }
        let count = selectedObjectIDs.count
        let ops = instanceOps { object, instance in
            let pose = StudioPlacementPose(instance: instance)
            let bottom = instance.boundsMin.flatMap { $0.count == 3 ? $0[2] : nil } ?? pose.offset.z
            let scale = pose.scale * factor
            return ["command": "transform", "object_id": object.id, "instance_id": instance.id,
                    "offset_mm": [center.x + (pose.offset.x - center.x) * factor, center.y + (pose.offset.y - center.y) * factor,
                                  bottom + (pose.offset.z - bottom) * factor],
                    "rotation_degrees": pose.rotationArray, "scale": [scale.x, scale.y, scale.z]]
        }
        await groupEdit("Scale \(count) Objects", progress: "Scaling \(count) objects…", ops: ops)
    }

    /// Desktop's Scale to fit build volume (Selection::scale_to_fit_print_volume):
    /// the selection grows or shrinks evenly to fill the plate and the
    /// printable height, centred on its plate and resting on it. One undo step.
    func scaleSelectionToFit() async {
        let pairs = selectedObjects.flatMap { object in object.instances.map { (object, $0) } }
        let boxes = pairs.compactMap { pair -> ([Double], [Double])? in
            guard let low = pair.1.boundsMin, let high = pair.1.boundsMax, low.count == 3, high.count == 3 else { return nil }
            return (low, high)
        }
        guard !boxes.isEmpty, boxes.count == pairs.count else { return }
        let low = SIMD3((0..<3).map { axis in boxes.map { $0.0[axis] }.min()! })
        let high = SIMD3((0..<3).map { axis in boxes.map { $0.1[axis] }.max()! })
        // A hundredth of a millimetre on each side, as desktop, against rounding.
        let size = high - low + SIMD3(repeating: 0.01)
        let plate = selectedObjectID.flatMap { plateLayout.plate(containing: $0) } ?? activePlate
        let height = Double(effectiveSettings["printable_height"] ?? "") ?? 0
        guard plate.size.x > 0, plate.size.y > 0, height > 0, size.x > 0, size.y > 0, size.z > 0 else {
            error = "The plate's size isn't known yet."
            return
        }
        let factor = min(plate.size.x / size.x, plate.size.y / size.y, height / size.z)
        guard factor.isFinite, abs(factor - 1) > 1e-6 else { status = "It already fits the plate."; return }
        let center = SIMD2((low.x + high.x) / 2, (low.y + high.y) / 2), target = plate.origin + plate.size / 2
        let count = pairs.count
        let ops: [[String: Any]] = pairs.map { object, instance in
            let pose = StudioPlacementPose(instance: instance)
            let scale = pose.scale * factor
            return ["command": "transform", "object_id": object.id, "instance_id": instance.id,
                    "offset_mm": [target.x + (pose.offset.x - center.x) * factor, target.y + (pose.offset.y - center.y) * factor,
                                  low.z + (pose.offset.z - low.z) * factor],
                    "rotation_degrees": pose.rotationArray, "scale": [scale.x, scale.y, scale.z]]
        }
        await groupEdit(count == 1 ? "Scale to Fit" : "Scale \(count) Objects to Fit", progress: "Scaling to fit…", ops: ops)
    }

    /// Desktop's Align/Distribute (GLGizmoAlignment) for the selected objects:
    /// one undo step.
    func alignSelection(_ alignment: StudioAlignment) async {
        let pairs = selectedObjects.flatMap { object in object.instances.map { (object, $0) } }
        let boxes = pairs.compactMap { StudioAlignment.box(of: $0.1) }
        guard boxes.count == pairs.count, let offsets = alignment.offsets(boxes) else { return }
        var ops: [[String: Any]] = []
        for ((object, instance), delta) in zip(pairs, offsets) where simd_length(delta) > 1e-6 {
            let offset = (0..<3).map { instance.offset.indices.contains($0) ? instance.offset[$0] : 0 }
            ops.append(["command": "transform", "object_id": object.id, "instance_id": instance.id,
                        "offset_mm": [offset[0] + delta.x, offset[1] + delta.y, offset[2]],
                        "rotation_degrees": instance.rotation, "scale": instance.scale])
        }
        await groupEdit(alignment.title, progress: alignment.title + "…", ops: ops)
    }

    /// Desktop's Center (Plater::center_selection): the selection's middle on
    /// the plate's middle; one undo step.
    func centerSelection() async {
        let pairs = selectedObjects.flatMap { object in object.instances.map { (object, $0) } }
        let boxes = pairs.compactMap { StudioAlignment.box(of: $0.1) }
        guard !boxes.isEmpty, boxes.count == pairs.count else { return }
        let plate = selectedObjectID.flatMap { plateLayout.plate(containing: $0) } ?? activePlate
        let delta = StudioAlignment.centering(boxes, on: plate.origin + plate.size / 2)
        guard simd_length(delta) > 1e-6 else { return }
        let ops: [[String: Any]] = pairs.map { object, instance in
            let offset = (0..<3).map { instance.offset.indices.contains($0) ? instance.offset[$0] : 0 }
            return ["command": "transform", "object_id": object.id, "instance_id": instance.id,
                    "offset_mm": [offset[0] + delta.x, offset[1] + delta.y, offset[2]],
                    "rotation_degrees": instance.rotation, "scale": instance.scale]
        }
        await groupEdit(pairs.count == 1 ? "Center Object" : "Center \(pairs.count) Objects", progress: "Centering…", ops: ops)
    }

    func moveSelection(toPlate index: Int) async {
        let count = selectedObjectIDs.count
        await groupEdit("Move \(count) Objects to Plate \(index + 1)", progress: "Moving \(count) objects…",
                        ops: instanceOps { ["command": "move_to_plate", "object_id": $0.id, "instance_id": $1.id, "plate": index] })
    }

    // MARK: - Parts and modifiers (docs/specs/modifiers-and-per-object-settings.md)

    var focusedVolume: StudioVolume? {
        guard let id = focusedVolumeID else { return nil }
        return selectedObject?.volumes.first { $0.id == id }
    }

    /// Selects the object and edits this part of it.
    func focusVolume(_ volume: StudioVolume?, of object: StudioObject) {
        if selectedObjectID != object.id || isMultiSelection { selectObject(object.id) }
        focusedVolumeID = volume?.id
    }

    /// Desktop's Add part / negative part / modifier / support blocker /
    /// support enforcer: one undo step; the new volume is focused.
    func addVolume(_ kind: StudioVolumeKind, shape: StudioVolumeShape, to object: StudioObject) async {
        await perform(kind.addTitle + "…") {
            _ = try current(object)
            let result = try await command(["command": "add_volume", "object_id": object.id, "type": kind.wire, "shape": shape.rawValue])
            if let id = (result["added"] as? [String: Any])?["volume_id"] as? String {
                if selectedObjectID != object.id { selectObject(object.id) }
                focusedVolumeID = id
                objectFocusRequest += 1
            }
            try await saveRecovery()
        }
    }

    /// Desktop's Load…: the file's geometry joins the object as one part of
    /// `kind`, named after the file. The file is read from a private copy.
    /// Every model format but SVG (a STEP at Standard detail, colours left out).
    func addVolume(_ kind: StudioVolumeKind, fromFile url: URL, objectID: String) async {
        guard let object = objects.first(where: { $0.id == objectID }) else { error = "The object is gone."; return }
        if let problem = StudioImportFile.partProblem(with: url) { error = problem; return }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("part-import-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        // With the files it names beside it, when they are readable (a glTF's
        // buffers); off the main actor, since a file in iCloud may download.
        let copy: URL
        do {
            let staged = try await Task.detached(priority: .userInitiated) {
                try StudioImportFile.stage(url, companions: [], into: staging)
            }.value
            if let problem = StudioImportFile.missingBufferProblem(url, missing: staged.missing) { error = problem; return }
            copy = staged.url
        } catch {
            self.error = "Couldn't read \(url.lastPathComponent). " + error.localizedDescription
            return
        }
        await perform(kind.addTitle + "…") {
            _ = try current(object)
            let result = try await command(["command": "add_volume", "object_id": object.id, "type": kind.wire, "shape": "file", "path": copy.path])
            if let id = (result["added"] as? [String: Any])?["volume_id"] as? String {
                if selectedObjectID != object.id { selectObject(object.id) }
                focusedVolumeID = id
                objectFocusRequest += 1
            }
            try await saveRecovery()
        }
    }

    /// Desktop's Split › To objects (each separate piece becomes an object,
    /// selected afterwards) or To parts (`volume`, or the only solid part).
    func split(_ object: StudioObject, toParts: Bool, volume: StudioVolume? = nil) async {
        guard await applyPendingOwnSettings() else { return }
        await perform(toParts ? "Splitting into parts…" : "Splitting into objects…") {
            guard !hasPendingOwnSettings else {
                throw StudioActionConflict(message: "Object settings changed. Apply the remaining edits before continuing.")
            }
            _ = try current(object)
            var request: [String: Any] = ["command": "split", "object_id": object.id, "to": toParts ? "parts" : "objects"]
            if let volume { request["volume_id"] = volume.id }
            let result = try await command(request)
            let ids = ((result["split"] as? [String: Any])?["objects"] as? [[String: Any]] ?? []).compactMap { $0["object_id"] as? String }
            if !ids.isEmpty {
                selectedObjectID = ids.last
                selectedObjectIDs = ids
            }
            try await saveRecovery()
        }
    }

    // MARK: - Height range modifiers (desktop's layer_config_ranges)

    var focusedRange: StudioLayerRange? {
        guard let id = focusedRangeID else { return nil }
        return selectedObject?.layerRanges.first { $0.id == id }
    }

    /// Selects the object and edits this height range of it.
    func focusRange(_ range: StudioLayerRange?, of object: StudioObject) {
        if selectedObjectID != object.id || isMultiSelection { selectObject(object.id) }
        focusedRangeID = range?.id
    }

    /// Desktop's Height range modifier: 0–2 mm first, then 2 mm after the
    /// last, with the object's layer height. The new range is focused.
    func addLayerRange(_ object: StudioObject) async {
        await perform("Adding a height range…") {
            _ = try current(object)
            let result = try await command(["command": "layer_range", "object_id": object.id, "action": "add"])
            if let last = (result["layer_ranges"] as? [[Any]])?.last?.compactMap({ ($0 as? NSNumber)?.doubleValue }), last.count == 2 {
                if selectedObjectID != object.id { selectObject(object.id) }
                focusedRangeID = StudioLayerRange.id(from: last[0], to: last[1])
            }
            try await saveRecovery()
        }
    }

    func deleteLayerRange(_ range: StudioLayerRange, of object: StudioObject) async {
        await perform("Deleting the height range…") {
            _ = try current(object)
            _ = try await command(["command": "layer_range", "object_id": object.id, "action": "delete", "range": [range.from, range.to]])
            if focusedRangeID == range.id { focusedRangeID = nil }
            try await saveRecovery()
        }
    }

    /// Moves a range to new heights, keeping its settings. True when it moved.
    func moveLayerRange(_ range: StudioLayerRange, of object: StudioObject, from: Double, to: Double) async -> Bool {
        guard await applyPendingOwnSettings() else { return false }
        var moved = false
        await perform("Changing the height range…") {
            guard !hasPendingOwnSettings else {
                throw StudioActionConflict(message: "Object settings changed. Apply the remaining edits before continuing.")
            }
            _ = try current(object)
            _ = try await command(["command": "layer_range", "object_id": object.id, "action": "edit",
                                   "range": [range.from, range.to], "to": [from, to]])
            if focusedRangeID == range.id { focusedRangeID = StudioLayerRange.id(from: from, to: to) }
            moved = true
            try await saveRecovery()
        }
        return moved
    }

    /// Desktop's Simplify model: each solid part keeps `keep` (0.01–0.99) of
    /// its triangles; the status line says how many, and if paint went.
    func simplify(_ object: StudioObject, keep: Double) async {
        var outcome: String?
        await perform("Simplifying…") {
            _ = try current(object)
            let result = try await command(["command": "simplify", "object_id": object.id, "keep": keep])
            if let info = result["simplified"] as? [String: Any],
               let before = (info["before"] as? NSNumber)?.intValue, let after = (info["after"] as? NSNumber)?.intValue {
                outcome = "Simplified to \(after.formatted()) triangles (from \(before.formatted()))"
                    + ((info["paint_removed"] as? Bool ?? false) ? ". Its painting was cleared." : ".")
            }
            try await saveRecovery()
        }
        // After the action, so its finishing status doesn't replace it.
        if let outcome, error == nil { status = outcome }
    }

    /// The Simplify panel's try: the object simplified by `amount`, replacing
    /// the panel's previous try, so the canvas shows the result and one undo
    /// step is left. A refusal ("already as simple as that") comes back as
    /// words for the panel, not as a project error.
    func previewSimplify(objectID: String, amount: StudioSimplifyAmount) async -> Result<StudioSimplifyOutcome, StudioSimplifyRefusal> {
        var result: Result<StudioSimplifyOutcome, StudioSimplifyRefusal> = .failure(.init(message: "Simplify could not run now."))
        await perform("Simplifying…") {
            guard objects.contains(where: { $0.id == objectID }) else { result = .failure(.init(message: "That object is gone.")); return }
            var request: [String: Any] = ["command": "simplify", "object_id": objectID, "replace_previous": true]
            switch amount {
            case .keep(let fraction): request["keep"] = min(0.99, max(0.01, fraction))
            case .detail(let level): request["max_error"] = level.maxError
            }
            do {
                let reply = try await command(request)
                if let info = reply["simplified"] as? [String: Any],
                   let before = (info["before"] as? NSNumber)?.intValue, let after = (info["after"] as? NSNumber)?.intValue {
                    result = .success(.init(before: before, after: after, paintRemoved: info["paint_removed"] as? Bool ?? false))
                }
                // Each try is a committed edit; the saved copy follows it.
                try await saveRecovery()
            } catch let problem as StudioProblem {
                result = .failure(.init(message: problem.errorDescription ?? "Simplify failed."))
            }
        }
        return result
    }

    /// Done in the Simplify panel: the shown result stays (it was saved with its try).
    func keepSimplify(_ outcome: StudioSimplifyOutcome) async {
        // The suggestion goes once the model is no longer heavy.
        modelAdvice.removeAll { advice in
            advice.kind == .simplify && !(objects.first { $0.id == advice.objectID }?.volumes.first.map { $0.triangleCount >= StudioModelAdvice.heavyTriangles } ?? false)
        }
        if error == nil {
            status = "Simplified to \(outcome.after.formatted()) triangles (from \(outcome.before.formatted()))"
                + (outcome.paintRemoved ? ". Its painting was cleared." : ".")
        }
    }

    /// Cancel in the Simplify panel: the mesh from before the panel's try, with no Redo left.
    func discardSimplify(objectID: String) async {
        await perform("Restoring…") {
            guard objects.contains(where: { $0.id == objectID }) else { return }
            _ = try await command(["command": "simplify_discard", "object_id": objectID])
            try await saveRecovery()
        }
    }

    /// Opens the Simplify panel for an object (leaving any canvas tool first).
    func openSimplify(_ object: StudioObject) {
        if canvasMode != .select { exitCanvasMode() }
        if selectedObjectID != object.id { selectObject(object.id) }
        simplifyRequest = StudioSimplifyRequest(objectID: object.id)
    }

    /// Bambu's built-in mesh repair on the object's parts that report errors
    /// (open or non-manifold edges). One undo step; the status line says what is left.
    func repair(_ object: StudioObject) async {
        var outcome: String?
        await perform("Repairing…") {
            _ = try current(object)
            let result = try await command(["command": "repair_mesh", "object_id": object.id])
            if let info = result["repaired"] as? [String: Any],
               let before = (info["errors_before"] as? NSNumber)?.intValue, let after = (info["errors_after"] as? NSNumber)?.intValue {
                outcome = (after == 0 ? "Repaired: no errors left" : "Repaired \((before - after).formatted()) of \(before.formatted()) errors; \(after.formatted()) remain")
                    + ((info["paint_removed"] as? Bool ?? false) ? ". Its painting was cleared." : ".")
            }
            modelAdvice.removeAll { $0.objectID == object.id && $0.kind == .repair }
            try await saveRecovery()
        }
        if let outcome, error == nil { status = outcome }
    }

    /// Desktop's object-list drag, one step: the object changes places with
    /// the object before or after it on its plate. That list order is the
    /// order print-by-object prints in. One undo step.
    func moveInList(_ object: StudioObject, earlier: Bool) async {
        await perform(earlier ? "Moving up…" : "Moving down…") {
            let live = try current(object)
            guard let target = StudioObjectOrder.neighbor(of: live.id, earlier: earlier, objects: objects, plates: plateLayout) else { return }
            _ = try await command(["command": "reorder_object", "object_id": live.id, "to": target])
            try await saveRecovery()
        }
    }

    /// Desktop's preview-only G-code (Plater::load_gcode): the file's moves in
    /// Preview; the project is untouched and its own slice comes back on Close.
    /// A sliced project (.gcode.3mf) shows its plate's G-code: `plate`
    /// (1-based), else its first sliced plate.
    @discardableResult func openGcode(_ url: URL, plate: Int? = nil) async -> StudioImportResult {
        let previewOwner = beginPreviewLoad()
        let startingError = errorRevision
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("gcode-view-" + UUID().uuidString, isDirectory: true)
        let copy = staging.appendingPathComponent(url.lastPathComponent)
        var kept = false
        defer { if !kept { try? FileManager.default.removeItem(at: staging) } }
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let worker = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: copy)
                try Task.checkCancellation()
            }
            try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            guard previewLoadIsCurrent(previewOwner) else { throw CancellationError() }
        } catch is CancellationError { return .cancelled } catch {
            if previewLoadIsCurrent(previewOwner) { reportFileFailure(error, operation: .read, filename: url.lastPathComponent) }
            return StudioFilesFailure.isCancellation(error) ? .cancelled : .failed
        }
        do {
            var request: [String: Any] = ["command": "gcode_preview", "path": copy.path,
                                          "output_directory": staging.appendingPathComponent("preview").path, "binary_overview": true, "mesh": false]
            if let plate { request["plate"] = plate }
            let result = try await lane.run(.read, label: "Reading G-code…") { try await command(request) }
            guard previewLoadIsCurrent(previewOwner) else { throw CancellationError() }
            guard let info = result["gcode_preview"] as? [String: Any], let path = info["preview_path"] as? String,
                  let revision = (info["revision"] as? NSNumber)?.uint64Value else { throw StudioProblem.message("The G-code couldn't be read.") }
            let loader = sliceOutputLoader
            let loadTask = Task { try await loader(URL(fileURLWithPath: path), revision) }
            previewLoaderTask = loadTask
            let loaded = try await withTaskCancellationHandler(operation: { try await loadTask.value }, onCancel: { loadTask.cancel() })
            guard previewLoadIsCurrent(previewOwner) else { throw CancellationError() }
            previewLoaderTask = nil
            let detailURL = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("preview-layers.zip")
            let worker = Task { try await StudioPreviewPreparation.prepare(loaded, detail: detailURL, preloadGPU: true) }
            previewPreparationTask = worker
            let prepared = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            guard previewLoadIsCurrent(previewOwner), prepared.isPrepared else { throw CancellationError() }
            previewPreparationTask = nil
            if gcodeViewer == nil { projectPreviewBeforeGcode = (preview, summary, layerIndex) }
            preview = prepared
            summary = SliceSummary(estimatedSeconds: (info["estimated_seconds"] as? NSNumber)?.doubleValue ?? 0,
                                   layers: loaded.layerHeights.count, toolCount: (info["tools"] as? [Any])?.count ?? 1)
            layerIndex = max(0, loaded.layerHeights.count - 1)
            // A sliced project's name says which plate shows when it has several.
            var name = url.lastPathComponent
            if url.pathExtension.lowercased() == "3mf" {
                name = StudioImportFile.displayName(url)
                if let shown = (info["plate"] as? NSNumber)?.intValue, ((info["plates"] as? [Any])?.count ?? 0) > 1 { name += " · Plate \(shown)" }
            }
            gcodeViewer = StudioGcodeViewer(name: name, layers: loaded.layerHeights.count,
                                            estimatedSeconds: (info["estimated_seconds"] as? NSNumber)?.doubleValue ?? 0,
                                            filamentColors: Array((info["filament_colors"] as? [String] ?? []).prefix(256)),
                                            filamentNames: Array((info["filament_names"] as? [String] ?? []).prefix(256)))
            if let old = gcodeViewerStaging { try? FileManager.default.removeItem(at: old) }
            gcodeViewerStaging = staging
            kept = true
            if errorRevision == startingError, error != nil { error = nil; setStatus(restingStatus) }
            workspace = .preview
            return .success
        } catch is CancellationError { return .cancelled } catch {
            if previewLoadIsCurrent(previewOwner) {
                if error is StudioSliceOutputError {
                    self.error = "Couldn't display the toolpaths in “\(url.lastPathComponent)”. Try a fresh copy of the sliced file."
                    fileFailureDetails = error.localizedDescription
                } else if !StudioFilesFailure.isCancellation(error) {
                    self.error = error.localizedDescription
                }
            }
            return StudioFilesFailure.isCancellation(error) ? .cancelled : .failed
        }
    }

    /// Back to the project's own slice.
    func closeGcode() {
        cancelPreviewLoad()
        guard gcodeViewer != nil else { return }
        gcodeViewer = nil
        if let staging = gcodeViewerStaging { try? FileManager.default.removeItem(at: staging) }
        gcodeViewerStaging = nil
        if let saved = projectPreviewBeforeGcode { preview = saved.preview; summary = saved.summary; layerIndex = saved.layer }
        projectPreviewBeforeGcode = nil
    }

    /// Desktop's Calibration menu: a new project with the test's model and
    /// desktop's settings; slicing then varies the value by height. It
    /// replaces the project, like opening one. True when it was set up.
    func startCalibration(_ test: StudioCalibrationTest, mode: String? = nil, start: Double = 0, end: Double = 0, step: Double = 0,
                          pass: Int = 1) async -> Bool {
        guard await applyPendingSettings() else { return false }
        var started = false
        await perform("Setting up the \(test.title.lowercased())…") {
            let response = try await command(["command": "calibrate", "mode": mode ?? test.mode, "start": start, "end": end, "step": step, "pass": pass])
            let calibration = (response["calibrated"] as? [String: Any])?["calibration"] as? [String: Any]
            title = calibration?["title"] as? String ?? test.title
            historyProjectID = UUID()
            // Desktop warns when the range is taller than the model (it keeps all of it).
            if let warning = calibration?["warning"] as? String { notice = warning }
            changedSinceExport = false; projectFile = nil
            lane.projectReplaced()
            selectedObjectID = objects.first?.id
            workspace = .prepare
            try await reloadSettings()
            try await saveRecovery()
            started = true
        }
        return started
    }

    /// Device > Calibration > Flow dynamics: the system filament preset the
    /// engine builds the test with, for a slot's filament on this printer.
    func flowDynamicsPreset(filamentID: String, settingID: String, printer: String) async -> String? {
        guard !filamentID.isEmpty,
              let catalog = try? await lane.run(.read, label: "Loading filament presets…", { try await catalogState(printer: printer, process: "") })
        else { return nil }
        let candidates = catalog.filaments.filter { $0.system == true && $0.compatible && $0.filamentID == filamentID }
        return (candidates.first { !settingID.isEmpty && $0.settingID == settingID } ?? candidates.first)?.name
    }

    /// Device > Calibration > Flow dynamics: the engine replaces the open
    /// project with the calibration project (like the Calibration menu), and
    /// this iPad slices and packages it. Never contacts the printer, and
    /// leaves the workspace where it is (the wizard is open on Device). A
    /// failure is thrown for the wizard's own bar, not left in the window's.
    /// The wizard has already asked before replacing a project with objects.
    /// The answer's calibration.filaments says which chosen slot each of the
    /// project's filaments is; the print's AMS mapping is built from it.
    func prepareFlowDynamicsCalibration(_ request: [String: Any], plan: StudioFlowDynamicsPlan) async throws -> StudioFlowDynamicsPrepared {
        // Once the engine has answered, the open project is the calibration
        // test: a later failure says so, and the wizard doesn't ask to replace it again.
        var replaced = false
        func failure(_ fallback: String) -> StudioFlowDynamicsError {
            let text = error ?? fallback
            error = nil
            return replaced ? .replaced(text) : .message(text)
        }
        guard await applyPendingSettings() else { throw failure("Apply or discard the pending print settings first.") }
        var built = false
        var calibration: [String: Any]?
        await perform("Setting up the flow dynamics calibration…") {
            let response = try await command(request)
            replaced = true
            calibration = (response["calibrated"] as? [String: Any])?["calibration"] as? [String: Any]
            // The plain name; the job name the printer sees comes from the mode.
            title = calibration?["display_title"] as? String ?? "Flow dynamics calibration"
            historyProjectID = UUID()
            if let warning = calibration?["warning"] as? String { notice = warning }
            changedSinceExport = false; projectFile = nil
            lane.projectReplaced()
            selectedObjectID = objects.first?.id
            try await reloadSettings()
            try await saveRecovery()
            built = true
        }
        guard built else { throw failure("The calibration test couldn't be set up.") }
        // Checked before slicing: an answer that doesn't name every chosen
        // filament on its own nozzle's hotend stops here.
        let filaments: [StudioFlowDynamicsEngine.ProjectFilament]
        do { filaments = try StudioFlowDynamicsEngine.checkedFilaments(calibration, plan: plan) }
        catch { throw StudioFlowDynamicsError.replaced((error as? LocalizedError)?.errorDescription ?? "The calibration test doesn't match the chosen filaments. Nothing was sent.") }
        guard let package = await prepareControllerPackage(plate: 0) else {
            throw failure(packagePreparationFailure(for: 0) ?? "The calibration test couldn't be sliced.")
        }
        let seconds = plateCache[0]?.summary.estimatedSeconds ?? summary?.estimatedSeconds
        return StudioFlowDynamicsPrepared(package: package, minutes: seconds.map { max(1, Int(($0 / 60).rounded())) },
                                          filaments: filaments)
    }

    /// Desktop's Subdivision mesh ("Lost color"): the object's parts, or one
    /// part, get four times the triangles, smoothed. One undo step.
    func subdivide(_ object: StudioObject, volume: StudioVolume? = nil) async {
        var outcome: String?
        await perform("Subdividing…") {
            _ = try current(object)
            var request: [String: Any] = ["command": "subdivide", "object_id": object.id]
            if let volume { request["volume_id"] = volume.id }
            let result = try await command(request)
            if let info = result["subdivided"] as? [String: Any],
               let before = (info["before"] as? NSNumber)?.intValue, let after = (info["after"] as? NSNumber)?.intValue {
                outcome = "Subdivided to \(after.formatted()) triangles (from \(before.formatted()))"
                    + ((info["paint_removed"] as? Bool ?? false) ? ". Its painting was cleared." : ".")
            }
            try await saveRecovery()
        }
        if let outcome, error == nil { status = outcome }
    }

    /// Desktop's Replace with STL: the part's mesh from a model file (every
    /// format but SVG), in the same place with the same type and settings.
    /// One undo step.
    func replaceVolume(_ volumeID: String, of objectID: String, fromFile url: URL) async {
        guard let object = objects.first(where: { $0.id == objectID }) else { error = "The object is gone."; return }
        if let problem = StudioImportFile.partProblem(with: url, replacing: true) { error = problem; return }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("part-replace-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        // With the files it names beside it, when they are readable (a glTF's
        // buffers); off the main actor, since a file in iCloud may download.
        let copy: URL
        do {
            let staged = try await Task.detached(priority: .userInitiated) {
                try StudioImportFile.stage(url, companions: [], into: staging)
            }.value
            if let problem = StudioImportFile.missingBufferProblem(url, missing: staged.missing) { error = problem; return }
            copy = staged.url
        } catch {
            self.error = "Couldn't read \(url.lastPathComponent). " + error.localizedDescription
            return
        }
        var outcome: String?
        await perform("Replacing the part…") {
            _ = try current(object)
            let result = try await command(["command": "replace_volume", "object_id": object.id, "volume_id": volumeID, "path": copy.path])
            if let info = result["replaced"] as? [String: Any] {
                if let id = info["volume_id"] as? String {
                    if selectedObjectID != object.id { selectObject(object.id) }
                    focusedVolumeID = id
                }
                outcome = "Replaced with \(url.lastPathComponent)" + ((info["paint_removed"] as? Bool ?? false) ? ". Its painting was cleared." : ".")
            }
            try await saveRecovery()
        }
        if let outcome, error == nil { status = outcome }
    }

    /// Desktop's Assemble: the selected objects become one object with all
    /// their parts, where they were; it is selected afterwards.
    func assembleSelection() async {
        guard initialized, !busy, await applyPendingSettings() else { return }
        let ids = selectedObjectIDs
        guard ids.count > 1 else { return }
        await perform("Merging \(ids.count) objects…") {
            let result = try await command(["command": "assemble", "object_ids": ids])
            if let id = (result["assembled"] as? [String: Any])?["object_id"] as? String { selectObject(id) }
            multiSelectMode = false
            try await saveRecovery()
        }
    }

    /// Concatenate a multipart object's real meshes, as desktop's Merge into
    /// single part. The caller reviews loss of separate settings/assembly poses.
    /// A Boolean union is a separate operation and is never substituted here.
    func mergeParts(objectID: String, projectID: UUID, revision expectedRevision: UInt64) async -> Bool {
        guard initialized, !busy, historyProjectID == projectID, documentRevision == expectedRevision,
              objects.contains(where: { $0.id == objectID && $0.volumes.count > 1 }) else {
            error = "The selection changed. Choose Merge parts again."; return false
        }
        var merged = false
        await perform("Merging parts…") {
            guard historyProjectID == projectID, documentRevision == expectedRevision else {
                throw StudioActionConflict(message: "The project changed. Choose Merge parts again.")
            }
            _ = try await command(["command": "merge_parts", "object_id": objectID,
                "discard_part_assembly_poses": true, "mesh": true])
            selectObject(objectID); multiSelectMode = false
            focusedVolumeID = nil
            try await saveRecovery(); merged = true
        }
        return merged
    }

    /// Desktop's Mesh Boolean in object mode: `a` united or intersected, or
    /// `a` minus `b`, as one new object (selected afterwards). The inputs go
    /// unless `keepOriginals` (B always stays for a difference then). One undo step.
    @discardableResult
    func meshBooleanObjects(_ operation: StudioObjectBoolean, a: [String], b: [String], keepOriginals: Bool) async -> Bool {
        var made = false
        await perform("Combining objects…") {
            let result = try await command(["command": "mesh_boolean_objects", "a": a, "b": operation == .difference ? b : [String](),
                                            "operation": operation.rawValue, "keep_originals": keepOriginals])
            if let id = (result["boolean"] as? [String: Any])?["object_id"] as? String { selectObject(id) }
            made = true
            try await saveRecovery()
        }
        return made
    }

    /// Desktop's Measure assembly: moves what the second feature is on (its
    /// part within one object, else its object) relative to the first.
    /// `action`: "parallel", "center", "distance" (`distance` mm) or "point".
    func measureAssemble(_ first: Int, _ second: Int, action: String, distance: Double = 0) async -> Bool {
        var moved = false
        await perform("Assembling…") {
            let result = try await command(["command": "measure_assemble", "first": first, "second": second, "action": action,
                                            "distance_mm": distance])
            moved = (result["measure_assemble"] as? [String: Any])?["changed"] as? Bool ?? false
            try await saveRecovery()
        }
        return moved
    }

    /// Desktop's Mesh Boolean in part mode: the object's parts in `a` united
    /// or intersected into one, or each of `a` minus every part of `b`. The
    /// inputs go unless `keepOriginals` (B stays for a difference then). One undo step.
    @discardableResult
    func meshBooleanParts(_ operation: StudioObjectBoolean, of object: StudioObject, a: [String], b: [String],
                          keepOriginals: Bool) async -> Bool {
        var made = false
        await perform("Combining parts…") {
            _ = try current(object)
            let result = try await command(["command": "mesh_boolean_parts", "object_id": object.id, "a": a,
                                            "b": operation == .difference ? b : [String](), "operation": operation.rawValue,
                                            "keep_originals": keepOriginals])
            if let id = ((result["boolean"] as? [String: Any])?["volume_ids"] as? [String])?.first,
               objects.first(where: { $0.id == object.id })?.volumes.count ?? 0 > 1 {
                focusedVolumeID = id
            }
            made = true
            try await saveRecovery()
        }
        return made
    }

    /// Desktop's Mesh boolean between two parts: "union", "difference" (a
    /// minus b) or "intersection". The result replaces `a` and is focused.
    func meshBoolean(_ operation: String, _ a: StudioVolume, _ b: StudioVolume, of object: StudioObject) async {
        await perform("Combining parts…") {
            _ = try current(object)
            let result = try await command(["command": "mesh_boolean", "object_id": object.id, "a": a.id, "b": b.id, "operation": operation])
            if let id = (result["combined"] as? [String: Any])?["volume_id"] as? String,
               objects.first(where: { $0.id == object.id })?.volumes.count ?? 0 > 1 {
                focusedVolumeID = id
            }
            try await saveRecovery()
        }
    }

    /// Desktop's Text: the engine embosses `text` in `font` as a part,
    /// engraving or modifier on the object's top or front. True when added.
    /// Desktop's text extras: `rotation` turns it about its own axis,
    /// `charGap` spaces the letters; `surface` (a world point and its outward
    /// normal) lays it there instead of on the top or front.
    func addText(_ text: String, font: StudioTextFont, size: Double, depth: Double, style: StudioTextStyle,
                 placement: String, rotation: Double = 0, charGap: Double = 0,
                 surface: StudioSurfacePoint? = nil, to object: StudioObject) async -> Bool {
        guard let data = font.fileData() else { error = "\(font.title) isn't available on this iPad."; return false }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("text-font-\(UUID().uuidString).ttf")
        do { try data.write(to: file) } catch { self.error = "The font couldn't be prepared."; return false }
        defer { try? FileManager.default.removeItem(at: file) }
        var added = false
        await perform("Adding text…") {
            _ = try current(object)
            var request: [String: Any] = ["command": "add_text", "object_id": object.id, "text": text, "font_path": file.path,
                                          "font_name": font.rawValue, "size_mm": size, "depth_mm": depth, "type": style.rawValue,
                                          "placement": placement, "rotation_deg": rotation, "char_gap_mm": charGap]
            if let surface {
                guard !usesDisplayProxy(objectID: object.id) else { throw StudioProblem.message(Self.approximateArtworkSurfaceMessage) }
                request["position"] = surface.position
                request["normal"] = surface.normal
            }
            let result = try await command(request)
            if let id = (result["added"] as? [String: Any])?["volume_id"] as? String {
                if selectedObjectID != object.id { selectObject(object.id) }
                focusedVolumeID = id
            }
            added = true
            try await saveRecovery()
        }
        return added
    }

    /// Desktop's text edit: the part's letters made again in place. One undo step.
    func editText(_ volume: StudioVolume, of object: StudioObject, text: String, font: StudioTextFont, size: Double, depth: Double,
                  style: StudioTextStyle, rotation: Double, charGap: Double) async -> Bool {
        guard let data = font.fileData() else { error = "\(font.title) isn't available on this iPad."; return false }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("text-font-\(UUID().uuidString).ttf")
        do { try data.write(to: file) } catch { self.error = "The font couldn't be prepared."; return false }
        defer { try? FileManager.default.removeItem(at: file) }
        var edited = false
        await perform("Changing text…") {
            _ = try current(object)
            let result = try await command(["command": "edit_text", "object_id": object.id, "volume_id": volume.id, "text": text,
                                            "font_path": file.path, "font_name": font.rawValue, "size_mm": size, "depth_mm": depth,
                                            "type": style.rawValue, "rotation_deg": rotation, "char_gap_mm": charGap])
            if let id = (result["edited"] as? [String: Any])?["volume_id"] as? String { focusedVolumeID = id }
            edited = true
            try await saveRecovery()
        }
        return edited
    }

    /// Text waiting for a tap on an object (Add text › Where I tap).
    @Published var pendingText: StudioPendingText?
    /// An SVG waiting for a tap on an object (Add SVG › Where I tap).
    @Published var pendingSVG: StudioPendingSVG?

    /// What waits for a tap, for the canvas banner.
    var pendingPlacementName: String? { pendingText?.text ?? pendingSVG?.request.name }

    /// Leaves Where I tap without placing anything.
    func cancelPendingPlacement() {
        pendingText = nil
        if let svg = pendingSVG { try? FileManager.default.removeItem(at: svg.request.file.deletingLastPathComponent()) }
        pendingSVG = nil
    }

    private static let approximateArtworkSurfaceMessage = "Tap a model shown in detail to place text or an SVG."

    /// The tap for a pending text or SVG: it goes on that object, at that point, facing out.
    func placePendingText(objectID: String, at spot: StudioSurfacePoint) async {
        guard pendingPlacementName != nil, let object = objects.first(where: { $0.id == objectID }) else { return }
        guard !usesDisplayProxy(objectID: objectID) else {
            report(StudioProblem.message(Self.approximateArtworkSurfaceMessage))
            return
        }
        if let svg = pendingSVG {
            pendingSVG = nil
            _ = await addSVG(svg.request, to: object, width: svg.width, depth: svg.depth, style: svg.style, placement: "top",
                             rotation: svg.rotation, surface: spot)
            try? FileManager.default.removeItem(at: svg.request.file.deletingLastPathComponent())
            return
        }
        guard let pending = pendingText else { return }
        pendingText = nil
        _ = await addText(pending.text, font: pending.font, size: pending.size, depth: pending.depth, style: pending.style,
                          placement: "top", rotation: pending.rotation, charGap: pending.charGap, surface: spot, to: object)
    }

    /// Add to object › SVG…: the chosen file is copied privately, then the
    /// SVG sheet asks for its size and place.
    func prepareSVG(_ url: URL, objectID: String) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("svg-" + UUID().uuidString, isDirectory: true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: copy)
        } catch {
            self.error = "Couldn't read \(url.lastPathComponent). " + error.localizedDescription
            return
        }
        svgRequest = StudioSVGRequest(objectID: objectID, file: copy, name: url.lastPathComponent)
    }

    /// Desktop's SVG: the engine embosses its filled shapes. True when added.
    func addSVG(_ request: StudioSVGRequest, to object: StudioObject, width: Double, depth: Double, style: StudioTextStyle,
                placement: String, rotation: Double = 0, surface: StudioSurfacePoint? = nil) async -> Bool {
        var added = false
        await perform("Adding the SVG…") {
            _ = try current(object)
            var values: [String: Any] = ["command": "add_svg", "object_id": object.id, "path": request.file.path, "name": request.name,
                                         "width_mm": width, "depth_mm": depth, "type": style.rawValue, "placement": placement,
                                         "rotation_deg": rotation]
            if let surface {
                guard !usesDisplayProxy(objectID: object.id) else { throw StudioProblem.message(Self.approximateArtworkSurfaceMessage) }
                values["position"] = surface.position
                values["normal"] = surface.normal
            }
            let result = try await command(values)
            if let id = (result["added"] as? [String: Any])?["volume_id"] as? String {
                if selectedObjectID != object.id { selectObject(object.id) }
                focusedVolumeID = id
            }
            added = true
            try await saveRecovery()
        }
        return added
    }

    /// Desktop's SVG edit: the part's drawing made again at a new width,
    /// depth or style, where it is. One undo step.
    func editSVG(_ volume: StudioVolume, of object: StudioObject, width: Double, depth: Double, style: StudioTextStyle) async -> Bool {
        var edited = false
        await perform("Changing the SVG…") {
            _ = try current(object)
            let result = try await command(["command": "edit_svg", "object_id": object.id, "volume_id": volume.id,
                                            "width_mm": width, "depth_mm": depth, "type": style.rawValue])
            if let id = (result["edited"] as? [String: Any])?["volume_id"] as? String { focusedVolumeID = id }
            edited = true
            try await saveRecovery()
        }
        return edited
    }

    /// Edit SVG… for a part.
    @Published var svgEditRequest: StudioTextRequest?

    // MARK: - Brim ears (desktop's GLGizmoBrimEars)

    /// A tap on the plate in Brim ears: on an ear removes it, elsewhere adds one.
    func brimEarTap(_ point: SIMD2<Double>, diameter: Double) async {
        guard let object = selectedObject else { return }
        if let index = object.brimEars.firstIndex(where: { simd_distance($0.position, point) <= max($0.radius, 1) }) {
            await brimEars(object, ["action": "remove", "index": index], label: "Removing the ear…")
        } else {
            await brimEars(object, ["action": "add", "position": [point.x, point.y], "diameter_mm": diameter], label: "Adding an ear…")
        }
    }

    /// Desktop's Auto-generate: ears at the first layer's sharp corners.
    func autoBrimEars(diameter: Double, maxAngle: Double) async {
        guard let object = selectedObject else { return }
        await brimEars(object, ["action": "auto", "diameter_mm": diameter, "max_angle": maxAngle, "detection_radius": 1.0],
                       label: "Adding ears at the corners…")
    }

    func clearBrimEars() async {
        guard let object = selectedObject, !object.brimEars.isEmpty else { return }
        await brimEars(object, ["action": "clear"], label: "Removing the ears…")
    }

    private func brimEars(_ object: StudioObject, _ request: [String: Any], label: String) async {
        await perform(label) {
            _ = try current(object)
            var command = request
            command["command"] = "brim_ears"; command["object_id"] = object.id
            _ = try await self.command(command)
            try await saveRecovery()
        }
    }

    func deleteVolumes(_ ids: [String], of object: StudioObject) async {
        guard !ids.isEmpty else { return }
        await perform(ids.count == 1 ? "Deleting the part…" : "Deleting \(ids.count) parts…") {
            _ = try current(object)
            _ = try await command(["command": "delete_volume", "object_id": object.id, "volume_ids": ids])
            if let focused = focusedVolumeID, ids.contains(focused) { focusedVolumeID = nil }
            try await saveRecovery()
        }
    }

    func setVolumeKind(_ kind: StudioVolumeKind, for volume: StudioVolume, of object: StudioObject) async {
        guard volume.kind != kind else { return }
        await perform("Changing the part's type…") {
            _ = try current(object)
            _ = try await command(["command": "volume_type", "object_id": object.id, "volume_ids": [volume.id], "type": kind.wire])
            try await saveRecovery()
        }
    }

    /// A part's place in its object (object coordinates, degrees, factors).
    @discardableResult
    func transformVolume(_ volume: StudioVolume, of object: StudioObject, offset: [Double], rotation: [Double], scale: [Double]) async -> Bool {
        guard offset != volume.offset || rotation != volume.rotation || scale != volume.scale else { return false }
        var applied = false
        await perform("Moving the part…") {
            _ = try current(object)
            _ = try await command(["command": "volume_transform", "object_id": object.id, "volume_id": volume.id,
                                   "offset_mm": offset, "rotation_degrees": rotation, "scale": scale])
            applied = true
            try await saveRecovery()
        }
        return applied
    }

    /// Desktop's canvas pick (Selection::add): a modifier, hole, blocker or
    /// enforcer is picked on its own; a solid part goes back to the whole
    /// object unless it is the picked part already.
    func pickOnCanvas(objectID: String, volumeID: String) {
        guard selectedObjectID == objectID, !isMultiSelection,
              let volume = selectedObject?.volumes.first(where: { $0.id == volumeID }) else { return }
        if volume.kind != .part { focusedVolumeID = volume.id } else if focusedVolumeID != volume.id { focusedVolumeID = nil }
    }

    /// Desktop's part selection: a drag on the focused part, or the arrow
    /// keys, move just that part by a world X/Y amount, one undo step.
    @discardableResult
    func moveFocusedPart(byWorld delta: SIMD2<Double>) async -> Bool {
        guard let object = selectedObject, let volume = focusedVolume, let instance = editingInstance(for: object),
              delta.x.isFinite, delta.y.isFinite, delta != .zero else { return false }
        // The part's offset is in object coordinates: undo the instance's
        // rotation, scale and mirror.
        var local = SIMD3<Double>(delta.x, delta.y, 0)
        if let m = instance.linear, m.count == 9 {
            let linear = simd_double3x3(rows: [SIMD3(m[0], m[1], m[2]), SIMD3(m[3], m[4], m[5]), SIMD3(m[6], m[7], m[8])])
            guard abs(linear.determinant) > 1e-12 else { return false }
            local = linear.inverse * local
        }
        let offset = (0..<3).map { (volume.offset.indices.contains($0) ? volume.offset[$0] : 0) + local[$0] }
        return await transformVolume(volume, of: object, offset: offset, rotation: volume.rotation, scale: volume.scale)
    }

    func setVolumeFilament(_ filament: Int, for volume: StudioVolume, of object: StudioObject) async {
        guard volume.filament != filament else { return }
        await perform("Changing the part's filament…") {
            _ = try current(object)
            _ = try await command(["command": "volume_filament", "object_id": object.id, "volume_ids": [volume.id], "filament": filament])
            try await saveRecovery()
        }
    }

    func renameVolume(_ volume: StudioVolume, of object: StudioObject, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != volume.name else { return }
        await perform("Renaming…") {
            _ = try current(object)
            _ = try await command(["command": "rename_volume", "object_id": object.id, "volume_id": volume.id, "name": trimmed, "mesh": false])
            try await saveRecovery()
        }
    }

    // MARK: - Painting (StudioPaint.swift, docs/specs/painting.md)

    func paintBegin(_ object: StudioObject, instanceID: String, kind: StudioPaintKind) async -> [String: Any]? {
        var reply: [String: Any]?
        await perform("Getting ready to paint…") {
            _ = try current(object)
            guard !usesDisplayProxy(objectID: object.id, instanceID: instanceID) else {
                throw StudioProblem.message("Painting needs the model’s visible surface. This part is shown as an approximate shape.")
            }
            let result = try await command(["command": "paint_begin", "object_id": object.id, "instance_id": instanceID,
                                            "kind": kind.rawValue, "mesh": false])
            reply = result["paint"] as? [String: Any]
        }
        return reply
    }

    /// Brush steps: quiet, never an undo step on their own.
    func paintSection(objectID: String, instanceID: String, plane: [Double]) async -> [String: Any]? {
        guard let result = try? await lane.run(.read, label: "Section view…", {
            try await command(["command": "paint_section", "object_id": objectID, "instance_id": instanceID,
                               "section": plane, "mesh": false])
        }) else { return nil }
        return result["section_geometry"] as? [String: Any]
    }

    /// Brush steps: quiet, never an undo step on their own.
    /// `options`: angle_deg (Fill), height_mm (Height range), overhang_deg.
    func paintStroke(rays: [(SIMD3<Double>, SIMD3<Double>)], camera: SIMD3<Double>, tool: StudioPaintTool, radius: Double,
                     state: Int, startsStroke: Bool, options: [String: Any] = [:], operationID: UUID? = nil) async -> [String: Any]? {
        let wire: [[String: Any]] = rays.map { ray in
            ["origin": [ray.0.x, ray.0.y, ray.0.z], "direction": [ray.1.x, ray.1.y, ray.1.z]]
        }
        var request: [String: Any] = ["command": "paint_stroke", "rays": wire, "camera": [camera.x, camera.y, camera.z], "tool": tool.rawValue,
                                      "radius_mm": radius, "state": state, "stroke_start": startsStroke, "mesh": false]
        request.merge(options) { current, _ in current }
        if let operationID { request["operation_id"] = operationID.uuidString }
        do {
        let result = try await lane.run(.read, label: "Painting…", { [request] in
            try await command(request)
        })
        guard let reply = result["paint"] as? [String: Any] else {
            throw StudioProblem.message("The paint change didn't finish. Try again.")
        }
        if self.error != nil { self.error = nil }
        return reply
        } catch { self.error = error.localizedDescription; return nil }
    }

    func paintStep(redo: Bool, operationID: UUID? = nil) async -> [String: Any]? {
        do {
        let result = try await lane.run(.read, label: "Painting…", {
            try await command(["command": redo ? "paint_redo" : "paint_undo", "mesh": false, "operation_id": operationID?.uuidString ?? UUID().uuidString])
        })
        guard let reply = result["paint"] as? [String: Any] else {
            throw StudioProblem.message("The paint change didn't finish. Try again.")
        }
        if self.error != nil { self.error = nil }
        return reply
        } catch { self.error = error.localizedDescription; return nil }
    }

    func paintEraseAll(operationID: UUID? = nil) async -> [String: Any]? {
        do {
        let result = try await lane.run(.read, label: "Painting…", {
            try await command(["command": "paint_erase_all", "mesh": false, "operation_id": operationID?.uuidString ?? UUID().uuidString])
        })
        guard let reply = result["paint"] as? [String: Any] else {
            throw StudioProblem.message("The paint change didn't finish. Try again.")
        }
        if self.error != nil { self.error = nil }
        return reply
        } catch { self.error = error.localizedDescription; return nil }
    }

    /// Desktop's Gap fill: small patches take a neighbour's state.
    func paintGapFill(_ area: Double, operationID: UUID? = nil) async -> [String: Any]? {
        do {
        let result = try await lane.run(.read, label: "Painting…", {
            try await command(["command": "paint_gap_fill", "area_mm2": area, "mesh": false, "operation_id": operationID?.uuidString ?? UUID().uuidString])
        })
        guard let reply = result["paint"] as? [String: Any] else {
            throw StudioProblem.message("The paint change didn't finish. Try again.")
        }
        if self.error != nil { self.error = nil }
        return reply
        } catch { self.error = error.localizedDescription; return nil }
    }

    /// Done keeps the session's paint as one undo step; Cancel keeps nothing.
    @discardableResult
    func paintEnd(commit: Bool, kind: StudioPaintKind, operationID: UUID? = nil) async -> Bool {
        var ended = false
        await perform(commit ? "Keeping the paint…" : "Leaving paint…") {
            _ = try await command(["command": "paint_end", "commit": commit, "kind": kind.rawValue, "mesh": false, "operation_id": operationID?.uuidString ?? UUID().uuidString], didSucceed: { ended = true })
            if commit { try await saveRecovery() }
        }
        return ended
    }

    /// The group's box centre on the plate (for the group bar's X and Y).
    var selectionCenter: SIMD2<Double>? {
        let boxes = selectedObjects.flatMap { $0.instances }.compactMap { instance -> ([Double], [Double])? in
            guard let low = instance.boundsMin, let high = instance.boundsMax, low.count == 3, high.count == 3 else { return nil }
            return (low, high)
        }
        guard !boxes.isEmpty else { return nil }
        let minX = boxes.map { $0.0[0] }.min()!, maxX = boxes.map { $0.1[0] }.max()!
        let minY = boxes.map { $0.0[1] }.min()!, maxY = boxes.map { $0.1[1] }.max()!
        return SIMD2((minX + maxX) / 2, (minY + maxY) / 2)
    }

    /// Opens a file as the project (`append` false), or adds its models to
    /// the current project as one undo step (every model format desktop opens;
    /// a 3MF's own settings are not loaded, as desktop's "Import geometry only").
    @discardableResult func open(url: URL, append: Bool = false) async -> StudioImportResult {
        await importFiles([url], append: append)
    }

    /// Adds several files' models to the project, in the order chosen. Each
    /// file is its own undo step; one that can't load doesn't stop the rest.
    func addModels(_ urls: [URL]) async {
        await importFiles(urls, append: true)
    }

    /// Desktop's Plater::load_files for files from Files, a drop or Open in
    /// Studio. Opening (`append` false) opens the first model and adds the
    /// rest; adding adds each in the order chosen, its own undo step (one that
    /// can't load doesn't stop the rest). Files chosen with a model that it
    /// names (an OBJ's MTL, a glTF's .bin) are copied beside it. A sliced
    /// project (.gcode.3mf) shows its print in the G-code viewer instead.
    @discardableResult func importFiles(_ urls: [URL], append: Bool) async -> StudioImportResult {
        importingForPrinterSync += 1
        defer { importingForPrinterSync -= 1; printerSync.resumeIfDeferred() }
        if urls.contains(where: { StudioProjectHistory.isPoseArchive($0) }) {
            error = "Open this snapshot from Project history in the project menu to keep its object positions. Use Save project copy to make a normal 3MF."
            return .failed
        }
        // Managed archives may be hard links to an older checkpoint with
        // required position metadata stored separately. Their spelling can
        // change in Files, so guard the directories as well as pose suffixes.
        func isInManagedFolder(_ url: URL, name: String) -> Bool {
            guard url.isFileURL else { return false }
            let folder = root.appendingPathComponent(name, isDirectory: true).standardizedFileURL
            let lexical = url.standardizedFileURL.path
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
            let lexicalRoot = folder.path + "/"
            let resolvedRoot = folder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            return lexical.hasPrefix(lexicalRoot) || resolved.hasPrefix(resolvedRoot)
        }
        if urls.contains(where: { isInManagedFolder($0, name: "Projects") }) {
            error = "Open this saved version from Project history in the project menu. Use Save project copy to make a normal 3MF."
            return .failed
        }
        if urls.contains(where: { isInManagedFolder($0, name: "Library") }) {
            error = "Open this project from Projects Home, then use Save project copy to make a normal 3MF."
            return .failed
        }
        guard await applyPendingSettings() else { return .failed }
        if !append, !(await saveBeforeLeavingWorkspace()) { return .failed }
        let batch = StudioImportFile.group(urls)
        if batch.models.isEmpty && batch.slicedProjects.isEmpty {
            if let companion = batch.companions.first {
                error = "\u{201C}\(companion.lastPathComponent)\u{201D} belongs to a model. Choose it together with its model file."
            } else if let skipped = batch.skipped.first {
                error = StudioImportFile.problem(with: skipped)
            }
            return .failed
        }
        var failures: [String] = []
        var opened = false
        var cancelled = false
        importStopped = false
        for (index, url) in batch.models.enumerated() {
            // Stop ends the whole batch, not just the file it stopped.
            if importStopped { return opened ? .partial : .cancelled }
            let appending = append || index > 0
            // Desktop first adds the filaments a project file brings
            // (Plater::load_files, set_num_filaments), so its parts keep theirs.
            let imported = await importModel(url, companions: batch.companions, append: appending)
            // Nothing is added to a project that didn't open.
            if !appending && imported != true { return imported == nil ? .cancelled : .failed }
            if imported == true { opened = true }
            if imported == nil { cancelled = true }
            if imported == false, let error {
                failures.append(error.contains(url.lastPathComponent) ? error : "“\(url.lastPathComponent)” — " + error)
            }
        }
        if importStopped { return opened ? .partial : .cancelled }
        if let sliced = batch.slicedProjects.first {
            let outcome = await openGcode(sliced)
            if outcome.didOpen { opened = true }
            else if outcome == .cancelled { cancelled = true }
            else if let error { failures.append(error) }
            else { return opened ? .partial : .failed }
        }
        if failures.count > 1 {
            error = "\(failures.count) files couldn't be added."
            fileFailureDetails = failures.joined(separator: "\n")
            setStatus("Needs attention")
        } else if let failure = failures.first, error != failure {
            error = failure
            setStatus("Needs attention")
        }
        if !opened { return failures.isEmpty && cancelled ? .cancelled : .failed }
        return failures.isEmpty && !cancelled && batch.skipped.isEmpty && batch.slicedProjects.count <= 1 ? .success : .partial
    }

    /// One model through desktop's import steps: Import STEP's question, a
    /// private copy with the files it names, the file's colours, then the
    /// core's open or append (one undo step). True when it was imported,
    /// false when it failed (the error says why), nil when it was canceled.
    /// `announceImport` false keeps the import note to itself (the sample says nothing).
    private func importModel(_ url: URL, companions: [URL], append: Bool, announceImport: Bool = true) async -> Bool? {
        let kind = StudioImportFile.kind(of: url)
        let name = StudioImportFile.displayName(url)
        var options: [String: Any] = [:]
        if kind == .step {
            // Desktop StepMeshDialog, asked before anything is read.
            guard case .step(let chosen) = await ask(StudioImportQuestion(file: name, kind: .step)) else { return nil }
            chosen.remember()
            options["step"] = chosen.wire
        }
        let folder = root.appendingPathComponent("Imports/\(UUID().uuidString)", isDirectory: true)
        let label = (append ? "Adding " : "Opening ") + url.lastPathComponent + "…"
        let staged: (url: URL, missing: [String], recent: StudioRecentProject?, link: StudioProjectFileLink?, printer: ImportedPrinterSource?)
        let unsavable = unsavableFolders
        do {
            // Through the lane, so a slow copy (a file still in iCloud) shows
            // progress and waits its turn; no question is asked while it runs.
            staged = try await lane.run(append ? .importEdit : .document, label: label) {
                try await Task.detached(priority: .userInitiated) {
                    () -> (url: URL, missing: [String], recent: StudioRecentProject?, link: StudioProjectFileLink?, printer: ImportedPrinterSource?) in
                    let copy = try StudioImportFile.stage(url, companions: companions, into: folder)
                    guard !append else { return (copy.url, copy.missing, nil, nil, nil) }
                    // A project opened from Files joins the recent list (a bookmark, while access is open),
                    // and a 3MF project keeps a link for plain Save.
                    let granted = url.startAccessingSecurityScopedResource()
                    defer { if granted { url.stopAccessingSecurityScopedResource() } }
                    // Plain Save writes a Bambu project, so it may only replace a Bambu
                    // project: another slicer's 3MF (Prusa, Cura…) gets Save a copy instead.
                    let entries = (try? StudioImportFile.zipEntryNames(copy.url)) ?? []
                    let bambuProject = entries.contains("Metadata/project_settings.config")
                    let printer = kind == .threeMF && bambuProject ? ImportedPrinterSource.read(copy.url, entries: entries) : nil
                    return (copy.url, copy.missing, StudioRecentProjects.entry(for: url, localCopy: copy.url),
                            bambuProject ? StudioProjectFileLink.make(for: url, unsavable: unsavable) : nil, printer)
                }.value
            }
            if status == label { setStatus(restingStatus) }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            // Another project opened first: the lane says so (a notice).
            if error is StudioActionConflict { report(error); return nil }
            if error is StudioActionStopped || StudioFilesFailure.isCancellation(error) { return nil }
            reportFileFailure(error, operation: .read, filename: url.lastPathComponent)
            return false
        }
        // A glTF's geometry is in its buffers: without them there is nothing to import.
        if let problem = StudioImportFile.missingBufferProblem(url, missing: staged.missing) {
            try? FileManager.default.removeItem(at: folder)
            error = problem
            return false
        }
        if kind?.mayCarryColors == true {
            // Desktop TextureImportDialog: two or more colours ask which filaments print them.
            let colors = await importColors(staged.url, name: name)
            if importStopped {
                try? FileManager.default.removeItem(at: folder)
                return nil
            }
            if colors.shown.count >= 2 {
                switch await ask(StudioImportQuestion(file: name, kind: .colors(palette: colors.shown))) {
                case .colors(let choices):
                    guard let filaments = await colorFilaments(choices, palette: colors.shown) else {
                        try? FileManager.default.removeItem(at: folder)
                        return false
                    }
                    // The core's own count and colours, unchanged, so it builds
                    // the same clusters (and refuses if they came out different).
                    options["colors"] = ["count": colors.count, "palette": colors.wire, "filaments": filaments] as [String: Any]
                case .oneColor:
                    options["colors"] = "skip"
                default:
                    try? FileManager.default.removeItem(at: folder)
                    return nil
                }
            }
        }
        var selectedPlate: StudioImportPlate?
        let sourceRevision = revision
        if !append, kind == .threeMF, StudioPhoneLaunch.current == .slicer {
            do {
                let result = try await lane.run(.output, label: "Checking project plates…") {
                    try await command(["command": "linked_plate_choices", "path": staged.url.path, "mesh": false])
                }
                let choices = (result["plates"] as? [[String: Any]] ?? []).compactMap { row -> StudioImportPlate? in
                    guard let id = row["id"] as? Int, let available = Self.jsonBoolean(row["available"]),
                          let name = row["name"] as? String else { return nil }
                    return StudioImportPlate(id: id, name: name, available: available)
                }
                if !choices.isEmpty {
                    guard choices.contains(where: \.available) else {
                        throw StudioProblem.message("This project is too large to open. Save the plate you need as its own project in Bambu Studio, then open that copy.")
                    }
                    guard case .plate(let plate) = await ask(StudioImportQuestion(file: name, kind: .plate(choices))) else {
                        try? FileManager.default.removeItem(at: folder)
                        return nil
                    }
                    options["source_plate"] = plate.id
                    selectedPlate = plate
                }
            } catch {
                try? FileManager.default.removeItem(at: folder)
                if error is CancellationError { return nil }
                report(error)
                return false
            }
        }
        var imported = false, committed = false, offerRecovery = false
        // Only propose a palette here. Native append commits it with the
        // imported model, never as a separate profile or history change.
        var appendPalette: (selection: [String: Any], hasColors: Bool, added: Int)?
        if append, hasObjects, let file = StudioImportFile.projectFilaments(staged.url),
           min(file.names.count, 32) > selection.filaments.count {
            do {
                let checked = try await lane.run(.output, label: label) {
                    importStopLabel = "Checking"
                    defer { importStopLabel = nil }
                    return try await command(["command": "validate_3mf_append", "path": staged.url.path,
                                              "offer_geometry_recovery": true, "mesh": false])
                }
                let summary = checked["import"] as? [String: Any]
                if Self.jsonBoolean(summary?["validated_project"]) == true {
                    appendPalette = proposedAppendPalette(file)
                }
            } catch is StudioImportSettingsError {
                offerRecovery = true
            } catch {
                try? FileManager.default.removeItem(at: folder)
                if error is CancellationError || error is StudioActionStopped { return nil }
                report(error)
                return false
            }
        }
        func attemptImport(geometryOnly: Bool) async {
            await perform(label, kind: append ? .importEdit : .document) {
                guard !importStopped, !Task.isCancelled else { throw CancellationError() }
                if selectedPlate != nil || geometryOnly || appendPalette != nil, revision != sourceRevision {
                    throw StudioProblem.message("The current project changed during import. Open the file again.")
                }
                if !append { replacingProject = true }
                defer { replacingProject = false }
                let existing = Set(objects.map(\.id))
                var request: [String: Any] = ["command": append ? "append" : "open", "path": staged.url.path]
                if geometryOnly {
                    request["options"] = ["geometry_only": true]
                } else {
                    if !options.isEmpty { request["options"] = options }
                    if let appendPalette {
                        request["append_selection"] = appendPalette.selection
                        request["expected_revision"] = sourceRevision
                        request["apply_filament_colors"] = appendPalette.hasColors
                        request["repair_invalid_routing"] = routingState.globalRequiresRepair
                    }
                    if kind == .threeMF && selectedPlate == nil { request["offer_geometry_recovery"] = true }
                }
                importStopLabel = append ? "Adding" : "Opening"
                let response: [String: Any]
                do {
                    defer { importStopLabel = nil }
                    // The replacement scene has been decoded before native
                    // commit. Bind its saved-file identity at that same boundary.
                    response = try await command(request, didSucceed: { [self] in
                        committed = true; importStopLabel = nil
                        if !append {
                            title = selectedPlate.map { "\(name) – Plate \($0.id)" } ?? name
                            historyProjectID = UUID()
                            changedSinceExport = selectedPlate != nil || geometryOnly
                            projectFile = selectedPlate == nil && !geometryOnly ? staged.link : nil
                            if geometryOnly { invalidateSliceArtifacts() }
                            committedProjectReplacement()
                        }
                    })
                } catch is StudioImportSettingsError {
                    offerRecovery = true
                    return
                }
                if !geometryOnly, let added = appendPalette?.added {
                    notice = "Added \(added) \(added == 1 ? "filament" : "filaments") for \(url.lastPathComponent)."
                    noticeStays = true
                }
                if !geometryOnly, selectedPlate == nil, let entry = staged.recent { recent.add(entry) }
                // Select what was just opened or imported, never an old object.
                if append {
                    selectedObjectID = objects.first { !existing.contains($0.id) }?.id
                } else {
                    selectFirstMemberOnActivePlate()
                }
                prepareFramingRequest = StudioPrepareFramingRequest(objectIDs:
                    Set((append ? objects.filter { !existing.contains($0.id) } : objects).map(\.id)))
                let report = response["import"] as? [String: Any]
                if announceImport, let note = Self.importNote(report, file: url.lastPathComponent, missing: staged.missing) {
                    // An import note stays until dismissed; a units note can be undone from it.
                    notice = note
                    noticeStays = true
                    noticeAction = unitsRestoreAction(report, imported: (append ? objects.filter { !existing.contains($0.id) } : objects).map(\.id))
                }
                modelAdvice = StudioModelAdvice.advice(for: append ? objects.filter { !existing.contains($0.id) } : objects)
                // Imported source files can be temporary or security scoped; make
                // Studio's owned copy durable before releasing that source.
                workspace = .prepare
                try await reloadSettings()
                if !geometryOnly, let source = staged.printer { captureImportedPrinter(source) }
                try await saveRecoveryNow()
                imported = true
            }
        }
        if !offerRecovery { await attemptImport(geometryOnly: false) }
        if offerRecovery, !committed, !importStopped {
            let question = StudioImportQuestion(file: name, kind: .recoverGeometry(append: append))
            if await ask(question) == .geometryOnly, !importStopped, !Task.isCancelled {
                await attemptImport(geometryOnly: true)
            }
        }
        if imported {
            if append { printerSync.projectDidLoad() }
            return true
        }
        if !committed && !openCommitUnresolved { try? FileManager.default.removeItem(at: folder) }
        // Stopped: nothing to say, and the status no longer says "Canceling…".
        if error == nil { setStatus(restingStatus) }
        return error == nil ? nil : false
    }

    /// The core's import_colors: the file's colours in its cluster order, read
    /// without changing the project. `shown` is "#RRGGBB" for the sheet;
    /// `wire` and `count` go back to the core unchanged. Empty when it has
    /// none or they can't be read (then the shape is imported alone).
    private func importColors(_ file: URL, name: String) async -> (shown: [String], wire: [String], count: Int) {
        let label = "Reading the colors in \(name)…"
        defer { if status == label || status == "Canceling…" { setStatus(restingStatus) } }
        let result = try? await lane.run(.output, label: label) { () async throws -> [String: Any] in
            importStopLabel = "Reading colors"
            defer { importStopLabel = nil }
            return try await command(["command": "import_colors", "path": file.path])
        }
        let colors = result?["colors"] as? [String: Any]
        let wire = colors?["palette"] as? [String] ?? []
        let shown = wire.compactMap { StudioPrinterSync.normalizedColor($0).map { String($0.prefix(7)) } }
        // A colour that can't be shown can't be chosen for: the shape alone.
        guard shown.count == wire.count else { return ([], [], 0) }
        return (shown, wire, (colors?["count"] as? NSNumber)?.intValue ?? wire.count)
    }

    /// Desktop's TextureImportDialog adds a filament for each colour that has
    /// none in the project (a copy of the last filament, in that colour, up to
    /// 32), as one undo step before the coloured mesh import.
    /// The 1-based filament for each colour, or nil when they couldn't be added.
    private func colorFilaments(_ choices: [StudioImportColorChoice], palette: [String]) async -> [Int]? {
        let have = selection.filaments.count
        let plan = StudioImportColorMatch.resolve(choices, palette: palette, existing: have)
        guard !plan.newColors.isEmpty else { return plan.filaments }
        guard have + plan.newColors.count <= 32 else { error = "This project can have up to 32 filaments."; return nil }
        var proposed = selection
        var colors = effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        if colors?.count != have || colors?.allSatisfy({ StudioPrinterSync.normalizedColor($0) != nil }) != true { colors = nil }
        for (offset, color) in plan.newColors.enumerated() {
            StudioSidebar.addCopyOfLastFilament(&proposed, colors: &colors)
            if let color = StudioPrinterSync.normalizedColor(color), colors?.indices.contains(have + offset) == true {
                colors?[have + offset] = String(color.prefix(7))
            }
        }
        guard proposed.filaments.count == have + plan.newColors.count,
              await selectProfiles(proposed, expectedRevision: revision, materialColors: colors) else {
            if error == nil { error = "The filaments for its colors couldn't be added." }
            return nil
        }
        return plan.filaments
    }

    /// The import sheets' answer, Cancel included. A stale answer (for a
    /// question already answered) is ignored.
    func answerImport(_ answer: StudioImportAnswer, to id: UUID) {
        guard let pending = importContinuation, pending.id == id else { return }
        importContinuation = nil
        if importQuestionShown == id { importQuestionShown = nil }
        if importQuestion?.id == id { importQuestion = nil }
        pending.continuation.resume(returning: answer)
    }

    /// Asks between project actions, never inside one, so the action lane
    /// stays free while the sheet is up.
    private func ask(_ question: StudioImportQuestion) async -> StudioImportAnswer {
        if let importAnswerer { return await importAnswerer(question) }
        // A Files picker that just chose the file is still closing; its sheet
        // can't present over that.
        try? await Task.sleep(for: .milliseconds(500))
        // One question at a time: an older one still open is canceled.
        if let earlier = importContinuation { answerImport(.cancel, to: earlier.id) }
        // A sheet can't present over another one (a panel a page opened):
        // then the import is canceled instead of waiting for good.
        let id = question.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.importContinuation?.id == id, self.importQuestionShown != id else { return }
            self.answerImport(.cancel, to: id)
            self.error = "Close the open panel, then try again."
            self.setStatus("Needs attention")
        }
        return await withCheckedContinuation { continuation in
            importContinuation = (question.id, continuation)
            importQuestion = question
        }
    }

    /// The question's sheet is on screen (StudioImportQuestionSheet).
    func importQuestionAppeared(_ id: UUID) {
        if importContinuation?.id == id { importQuestionShown = id }
    }

    /// A 3MF project with more filaments than this project: add the rest
    /// (its own presets where this printer has them, else a copy of the
    /// last filament) with the file's colours, up to 32. One undo step.
    private func proposedAppendPalette(_ file: (names: [String], colors: [String]))
        -> (selection: [String: Any], hasColors: Bool, added: Int)? {
        let have = selection.filaments.count, want = min(file.names.count, 32)
        guard want > have else { return nil }
        var proposed = selection
        var colors = effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        if colors?.count != have || colors?.allSatisfy({ StudioPrinterSync.normalizedColor($0) != nil }) != true { colors = nil }
        for index in have..<want {
            StudioSidebar.addCopyOfLastFilament(&proposed, colors: &colors)
            let name = file.names[index]
            if catalog.filaments.contains(where: { $0.name == name && $0.compatible }) { proposed.filaments[index] = name }
            if file.colors.indices.contains(index), let color = StudioPrinterSync.normalizedColor(file.colors[index]) {
                colors?[index] = String(color.prefix(7))
            }
        }
        var values = proposed.commandValue
        if let colors {
            values["overrides"] = ["filament_colour": StudioSettingStringVectorCodec.encode(colors),
                                   "curr_bed_type": proposed.bedType]
        }
        return (values, colors != nil, want - have)
    }

    /// What an import changed beyond adding models, in plain words: units
    /// scaled (desktop converts silently; Tools › Units › Restore undoes it), colours
    /// painted, named files that weren't there, the core's warnings and
    /// filaments remapped.
    nonisolated static func importNote(_ result: [String: Any]?, file: String, missing: [String] = []) -> String? {
        var sentences: [String] = []
        let name = "\u{201C}" + StudioImportFile.displayName(fileName: file) + "\u{201D}"
        switch result?["units_converted"] as? String {
        case "inch":
            sentences.append("\(name) looked like it was in inches, so it was scaled up 25.4×. Object ⋯ › Tools › Units › Restore to inch undoes it.")
        case "meter":
            sentences.append("\(name) looked like it was in meters, so it was scaled up 1000×. Object ⋯ › Tools › Units › Restore to meter undoes it.")
        default: break
        }
        if let painted = (result?["colors_applied"] as? NSNumber)?.intValue, painted > 0 {
            sentences.append("\(name) keeps its colors on \(painted) \(painted == 1 ? "filament" : "filaments").")
        }
        if !missing.isEmpty {
            sentences.append("\(name) uses \(missing.formatted(.list(type: .and))), which \(missing.count == 1 ? "wasn't" : "weren't") "
                             + "chosen with it, so its colors were left out. Choose the files together to keep them.")
        }
        sentences += (result?["warnings"] as? [String] ?? []).filter { !$0.isEmpty }
        if let remap = result?["filament_remap"] as? [String: Any],
           let used = (remap["used"] as? NSNumber)?.intValue, let available = (remap["available"] as? NSNumber)?.intValue,
           used > available {
            let range = available + 1 == used ? "filament \(used)" : "filaments \(available + 1)–\(used)"
            sentences.append("\(file) uses \(used) filaments and this project has \(available). Its parts on \(range) now use filament 1.")
        }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }
    /// The units note's button: desktop's Restore to inch / meter on the
    /// models that import scaled (each still in those units), one undo step each.
    private func unitsRestoreAction(_ report: [String: Any]?, imported ids: [String]) -> StudioNoticeAction? {
        let conversion: UnitConversion, title: String
        switch report?["units_converted"] as? String {
        case "inch": conversion = .toInch; title = UnitConversion.toInch.title
        case "meter": conversion = .toMeter; title = UnitConversion.toMeter.title
        default: return nil
        }
        guard !ids.isEmpty else { return nil }
        return StudioNoticeAction(title: title) { [weak self] in
            guard let self else { return }
            self.notice = nil
            var restored = 0
            for id in ids {
                guard let object = self.objects.first(where: { $0.id == id }), conversion.applies(to: object) else { continue }
                await self.convertUnits(object, conversion)
                if self.error != nil { return }
                restored += 1
            }
            // Removed, or already restored from the object menu.
            if restored == 0 { self.notice = "Nothing left to restore." }
        }
    }
    #if targetEnvironment(simulator)
    /// Exact, isolated visual fixtures. No device/controller API is used.
    func openAwaySurfaceFixtureIfRequested() async {
        let environment = ProcessInfo.processInfo.environment
        guard environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil,
              let surface = environment["STUDIO_UI_TEST_AWAY_SURFACE"], let object = objects.first else { return }
        if surface == "colors" {
            _ = await ask(StudioImportQuestion(file: "Painted sample.3mf", kind: .colors(palette: ["#D92D20", "#127A42", "#2368BD"])))
        } else if surface == "svg" || surface == "svg-edit" {
            let file = root.appendingPathComponent("TestFixtures/Outline.svg")
            do {
                try "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"20\" height=\"20\" viewBox=\"0 0 20 20\"><circle cx=\"10\" cy=\"10\" r=\"8\"/></svg>".write(to: file, atomically: true, encoding: .utf8)
                if surface == "svg" { prepareSVG(file, objectID: object.id) }
                else {
                    let request = StudioSVGRequest(objectID: object.id, file: file, name: "Outline.svg")
                    guard await addSVG(request, to: object, width: 4, depth: 1, style: .raised, placement: "top"), let id = focusedVolumeID else { return }
                    svgEditRequest = StudioTextRequest(objectID: object.id, volumeID: id)
                }
            } catch { self.error = error.localizedDescription }
        }
    }
    #endif

    func openPackageUITestFixtureIfRequested() async {
        let environment = ProcessInfo.processInfo.environment
        guard initialized, !hasObjects,
              environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil else { return }
        #if targetEnvironment(simulator)
        if environment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] == "owner-preview-qualified" {
            guard let path = environment["STUDIO_UI_TEST_PRIVATE_3MF"],
                  path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else {
                error = "The private preview regression fixture is unavailable."
                return
            }
            await open(url: URL(fileURLWithPath: path))
            return
        }
        if environment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] == "owner-a1-sync" {
            guard let path = environment["STUDIO_UI_TEST_PRIVATE_3MF"],
                  path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else {
                error = "The private A1 import regression fixture is unavailable."
                return
            }
            await open(url: URL(fileURLWithPath: path))
            return
        }
        if environment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] == "controller-benchy" {
            do {
                let path = try StudioPackageUITestFixture.verifiedControllerBenchy(in: root)
                guard await selectProfiles(StudioPackageUITestFixture.controllerH2CSetup) else { return }
                await open(url: path)
                guard error == nil, hasObjects else { return }
                _ = await updateSettings(["enable_prime_tower": "0", "brim_type": "no_brim", "enable_support": "0",
                                          "curr_bed_type": "Textured PEI Plate", "textured_plate_temp": "55",
                                          "textured_plate_temp_initial_layer": "55"])
            } catch { self.error = error.localizedDescription; status = "Needs attention" }
            return
        }
        #endif
        guard environment["STUDIO_UI_TEST_PACKAGE_FIXTURE"] == "cube" else { return }
        #if targetEnvironment(simulator)
        var setup = environment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] == "native-package-workflow-no-owner" ||
            ["print-hotends", "print-hotends-away"].contains(StudioDeviceUIFixture.activeName ?? "")
            ? StudioPackageUITestFixture.controllerH2CSetup : StudioPackageUITestFixture.singleNozzleSetup
        if let fixture = StudioDeviceUIFixture.activeName, fixture.hasPrefix("sync-h3c-rack") || fixture.hasPrefix("sync-p3c-rack") {
            let rack: StudioRackPrinter = fixture.hasPrefix("sync-h3c-rack") ? .h3c : .p3c
            guard let printer = catalog.printers.first(where: { $0.name == rack.model + " 0.4 nozzle" }),
                  let available = await choices(printer: printer.name, process: printer.defaultProcess),
                  let filament = available.filaments.first(where: { $0.origin == .system && $0.compatible && $0.name.hasPrefix("Bambu PLA Basic") })
            else {
                error = "The simulator could not find the test printer's stock profile."
                return
            }
            setup.printer = printer.name
            setup.process = printer.defaultProcess
            setup.filaments = [filament.name]
            setup.nozzleConfiguration = StudioProfileChoice.defaultNozzles(for: printer)
            setup.nozzleVolumeTypes = StudioProfileChoice.defaultNozzleModes(for: printer)
            setup.bedType = "Textured PEI Plate"
            setup = StudioProfileChoice.adaptingRoutes(setup,
                previousPrinter: catalog.printers.first { $0.name == selection.printer }, printer: printer, choices: available)
        }
        if environment["STUDIO_UI_TEST_PRIME_TOWER"] == "1" {
            setup.filaments = ["Generic PLA", "Generic PLA"]
            setup.filamentMap = [1, 1]; setup.filamentVolumeMap = [0, 0]
        }
        // Color tests: one Generic PLA per listed color ("#FF0000;#0000FF;...").
        let fixtureColors = environment["STUDIO_UI_TEST_FILAMENT_COLORS"].map { $0.split(separator: ";").map(String.init) }
        if let fixtureColors, fixtureColors.count > 1 {
            setup.filaments = fixtureColors.map { _ in "Generic PLA" }
            setup.filamentMap = fixtureColors.map { _ in 1 }; setup.filamentVolumeMap = fixtureColors.map { _ in 0 }
        }
        #else
        let setup = StudioPackageUITestFixture.singleNozzleSetup
        let fixtureColors: [String]? = nil
        #endif
        guard await selectProfiles(setup, materialColors: (fixtureColors?.count ?? 0) > 1 ? fixtureColors : nil) else { return }
        let path = root.appendingPathComponent("TestFixtures/UI test cube.stl")
        do {
            #if targetEnvironment(simulator)
            // The UUID-session guard above also isolates this actual 20 mm
            // STL input for camera-framing qualification. Existing fixtures
            // keep their 5 mm geometry and slicing expectations.
            let cubeSize = environment["STUDIO_UI_TEST_CUBE_SIZE"] == "20" ? 20 : 5
            #else
            let cubeSize = 5
            #endif
            #if targetEnvironment(simulator)
            let warningFixture = environment["STUDIO_UI_TEST_PREVIEW_WARNINGS"] == "floating-regions"
                && environment["STUDIO_CONTROLLER_TEST_CONFIGURATION"] == "0"
                && (environment["STUDIO_UI_TEST_DEVICE_FIXTURE"] ?? "").isEmpty
                && (environment["STUDIO_UI_TEST_CONTROLLER_PRESENTATION_FIXTURE"] ?? "").isEmpty
            if warningFixture {
                try await Task.detached { try StudioPackageUITestFixture.writeFloatingRegions(to: path) }.value
            } else {
                try await Task.detached { try StudioPackageUITestFixture.writeCube(to: path, size: cubeSize) }.value
            }
            #else
            try await Task.detached { try StudioPackageUITestFixture.writeCube(to: path, size: cubeSize) }.value
            #endif
            #if targetEnvironment(simulator)
            if environment["STUDIO_UI_TEST_FRAMING_FILES"] == "1",
               let session = environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) {
                // Real, uniquely isolated STL inputs for the production Files picker.
                // Creating these files does not open, append, select or frame them.
                let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Phase3 Framing " + session.uuidString, isDirectory: true)
                try await Task.detached {
                    try StudioPackageUITestFixture.writeCube(to: folder.appendingPathComponent("Open cube 80 mm.stl"), size: 80)
                    try StudioPackageUITestFixture.writeCube(to: folder.appendingPathComponent("Added cube 20 mm.stl"), size: 20)
                }.value
            }
            #endif
            await open(url: path)
            #if targetEnvironment(simulator)
            if warningFixture, error == nil {
                _ = await updateSettings(["enable_support": "0", "enable_prime_tower": "0", "brim_type": "no_brim"])
            }
            if environment["STUDIO_UI_TEST_PRIME_TOWER"] == "1", error == nil {
                await addShape(.cube)
                if let object = objects.first(where: { $0.id == selectedObjectID }) { await setFilament(2, for: object) }
                _ = await updateSettings(["enable_prime_tower": "1", "wipe_tower_x": "180", "wipe_tower_y": "120",
                                          "filament_colour": "#00AE42;#FF8040"])
                if environment["STUDIO_UI_TEST_PREVIEW_MISSING_PRICE"] == "1" {
                    _ = await updateSettings(["filament_cost": "20,0"])
                }
                await arrangeAll()
                selectedObjectID = nil; selectedObjectIDs = []
            }
            // UI tests only: Import STEP's sheet over the cube (its Cancel keeps the project).
            if environment["STUDIO_UI_TEST_IMPORT_FIXTURE"] == "step", error == nil, hasObjects {
                let step = root.appendingPathComponent("TestFixtures/UI test bracket.step")
                try Data("ISO-10303-21;\nEND-ISO-10303-21;\n".utf8).write(to: step)
                Task { await importFiles([step], append: true) }
            }
            #endif
        } catch { self.error = error.localizedDescription; status = "Needs attention" }
    }

    /// Load and validate the complete empty document in the native staging
    /// session before replacing the current project in one commit.
    /// A portable full checkpoint stays immutable. Ordinary moves only add a
    /// bounded cumulative delta record; all other edits create a new full 3MF.
    nonisolated private static func translationBaseHash(_ url: URL) throws -> String {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size > 0, size <= 512 * 1024 * 1024 else {
            throw StudioProblem.message("The saved project checkpoint is unavailable.")
        }
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
            try Task.checkCancellation(); digest.update(data: chunk)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func restoreTranslatedProject(path: URL, poses: Data, projectID: UUID, archiveID: UUID, pointerCommitted: Bool = false,
                                          didSucceed: (() -> Void)? = nil) async throws {
        guard let journal = StudioTranslationRecovery.Journal.decode(poses),
              let value = try JSONSerialization.jsonObject(with: poses) as? [String: Any] else {
            throw StudioProblem.message("The project's saved position changes could not be read. Its full checkpoint has been kept.")
        }
        let reply = try await command(["command": "restore_translated_project", "path": path.path,
                                       "journal": value, "mesh": true], didSucceed: didSucceed)
        let scene: StudioTranslationRecovery.Checkpoint?
        if journal.schemaVersion == 2, let matrices = reply["pose_base_matrices"] as? [[[Double]]] {
            scene = StudioTranslationRecovery.Checkpoint.capturePoses(objects: objects, baseSHA256: journal.baseSHA256,
                layout: plateLayout, baseMatrices: matrices)
        } else if let offsets = reply["pose_base_offsets_mm"] as? [[[Double]]] {
            scene = StudioTranslationRecovery.Checkpoint.capture(objects: objects, baseSHA256: journal.baseSHA256,
                plateCount: plateLayout.count, baseOffsets: offsets)
        } else { scene = nil }
        if let scene {
            translationCheckpoint = TranslationCheckpoint(projectID: projectID, archiveID: archiveID,
                checksum: journal.baseSHA256, scene: scene)
        }
        poseRecoverySettings = journal.settings ?? [:]
        durableTranslationRevision = revision
        recoveryPending = !pointerCommitted; dirty = !pointerCommitted
    }

    private func restoreTranslatedLibraryRecord(_ saved: [String: String]) async throws {
        guard let project = saved["projectID"].flatMap(UUID.init(uuidString:)),
              let archive = saved["baseArchive"].flatMap(UUID.init(uuidString:)),
              saved["path"] == "Projects/" + archive.uuidString + ".3mf",
              let poses = saved["poses"].flatMap({ Data(base64Encoded: $0) }),
              saved["snapshotID"].flatMap(UUID.init(uuidString:)) != nil else {
            throw StudioProblem.message("The project's saved position details are incomplete. Its checkpoint has been kept.")
        }
        try StudioRecoveryProject.validateCheckpointPath(archive, root: root)
        let storage = root
        let path = try await Task.detached(priority: .userInitiated) {
            try StudioProjectLibrary.emptyBaseArchive(projectID: project, archiveID: archive, root: storage)
        }.value
        try await restoreTranslatedProject(path: path, poses: poses, projectID: project, archiveID: archive, pointerCommitted: true, didSucceed: { [self] in
            historyProjectID = project; title = saved["title"] ?? "Recovered project"
            projectFile = saved["file"].flatMap { Data(base64Encoded: $0) }.map(StudioProjectFileLink.init(bookmark:))
            changedSinceExport = saved["changed"] != "0"; recoveryRecord = saved
            committedProjectReplacement()
        })
        selectFirstMemberOnActivePlate()
        try await reloadSettings()
    }

    private func saveTranslationRecovery() async throws {
        if lane.running?.kind == .edit && autosaveSchedule.policy != .immediate {
            if scheduleRecovery(requiresFull: translationCheckpoint == nil) { return }
            try await saveRecoveryNow(); return
        }
        if autosaveSchedule.pending != nil { try await savePendingRecoveryNow(); return }
        try await writeTranslationRecovery()
    }

    private func writeTranslationRecovery() async throws {
        try requireResolvedOpenCommit()
        try StudioProjectLibrary.requireNotDeleted(historyProjectID, root: root)
        guard let checkpoint = translationCheckpoint, checkpoint.projectID == historyProjectID,
              let record = recoveryRecord, record["projectID"] == historyProjectID.uuidString,
              record["empty"] != "1",
              record["path"] == "Projects/" + checkpoint.archiveID.uuidString + ".3mf",
              let poses = checkpoint.scene.journal(objects: objects, layout: plateLayout, settings: poseRecoverySettings) ?? (poseRecoverySettings.isEmpty ? checkpoint.scene.journal(objects: objects, plateCount: plateLayout.count) : nil) else {
            try await writeRecovery(); return
        }
        let storage = root, project = historyProjectID, archive = checkpoint.archiveID
        // Check the retained immutable checkpoint before relying on it. A
        // missing/damaged copy falls back to a fresh full recovery from memory.
        let intact = await Task.detached(priority: .userInitiated) {
            guard let file = try? StudioProjectLibrary.emptyBaseArchive(projectID: project, archiveID: archive, root: storage),
                  let hash = try? Self.translationBaseHash(file) else { return false }
            return hash == checkpoint.checksum
        }.value
        guard intact else { translationCheckpoint = nil; try await writeRecovery(); return }
        let stateID = UUID(), modified = Date(), name = title, bookmark = projectFile?.bookmark
        let exported = changedSinceExport, count = objects.count, snapshotRevision = revision, sourceMeshes = meshes
        let thumbnail = await Task.detached(priority: .utility) { StudioProjectHistory.thumbnail(sourceMeshes) }.value
        var values = ["path": "Projects/" + archive.uuidString + ".3mf", "baseArchive": archive.uuidString,
            "projectID": project.uuidString, "title": name, "changed": exported ? "1" : "0",
            "poses": poses.base64EncodedString(), "snapshotID": stateID.uuidString,
            "modified": String(modified.timeIntervalSince1970)]
        if let bookmark { values["file"] = bookmark.base64EncodedString() }
        recoveryPending = true; dirty = true
        // Keep the same automatic-version contract as a full save. The small
        // pose sidecar and a hard link retain this edit without recompressing.
        _ = try await Task.detached(priority: .utility) {
            try StudioProjectHistory.writeTranslated(id: stateID, projectID: project, title: name,
                created: modified, objectCount: count, triangles: thumbnail,
                baseArchiveID: archive, poses: poses, root: storage)
        }.value
        try writeRecoveryPointer(values)
        recoveryRecord = values
        do {
            _ = try await Task.detached(priority: .utility) {
                try StudioProjectLibrary.publishTranslated(id: project, title: name, baseArchiveID: archive,
                    stateID: stateID, poses: poses, modified: modified, objectCount: count, triangles: thumbnail,
                    root: storage, fileBookmark: bookmark, changedSinceExport: exported)
            }.value
            await reloadProjectLibrary()
        } catch {
            libraryIssue = "Your move is safe in recovery, but its project tile could not be updated. " + error.localizedDescription
            throw StudioProblem.message(libraryIssue!)
        }
        durableTranslationRevision = snapshotRevision; recoveryPending = false; dirty = false
        scheduleCurrentProjectThumbnail()
        await Task.detached(priority: .utility) {
            Self.pruneRecoveryProjects(root: storage, keeping: "Projects/" + archive.uuidString + ".3mf", keepingVersionID: stateID)
        }.value
    }

    private func writeRecoveryPointer(_ values: [String: String]) throws {
        do {
            try JSONSerialization.data(withJSONObject: values).write(to: root.appendingPathComponent("last-project.json"), options: .atomic)
        } catch {
            throw StudioProblem.message("Your change is in this session, but automatic recovery could not be updated. Export the project to Files before closing. " + error.localizedDescription)
        }
    }

    private func restoreEmptyProject(path: URL, setup data: Data?, didSucceed: (() -> Void)? = nil) async throws {
        var request: [String: Any] = ["command": "restore_empty_project", "path": path.path, "mesh": true]
        if let data {
            guard data.count <= StudioProjectLibrary.metadataLimit / 2,
                  let setup = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  setup["schema_version"] as? Int == 1,
                  setup["config"] is [String: String], setup["selection"] is [String: Any] else {
                throw StudioProblem.message("The empty project's settings could not be restored.")
            }
            request["setup"] = setup
        }
        _ = try await command(request, didSucceed: didSucceed)
    }

    private func restoreEmptyLibraryRecord(_ saved: [String: String]) async throws {
        guard let project = saved["projectID"].flatMap(UUID.init(uuidString:)),
              let archive = saved["baseArchive"].flatMap(UUID.init(uuidString:)),
              saved["path"] == "Projects/" + archive.uuidString + ".3mf" else {
            throw StudioProblem.message("The empty project's recovery details are incomplete.")
        }
        try StudioRecoveryProject.validateCheckpointPath(archive, root: root)
        let storage = root
        let source = try await Task.detached(priority: .userInitiated) {
            try StudioProjectLibrary.emptyBaseArchive(projectID: project, archiveID: archive, root: storage)
        }.value
        try await restoreEmptyProject(path: source, setup: saved["setup"].flatMap { Data(base64Encoded: $0) }, didSucceed: { [self] in
            historyProjectID = project; title = saved["title"] ?? "Untitled project"
            projectFile = saved["file"].flatMap { Data(base64Encoded: $0) }.map(StudioProjectFileLink.init(bookmark:))
            selectedObjectID = nil; changedSinceExport = saved["changed"] != "0"; recoveryRecord = saved
        })
        try await reloadSettings()
    }

    /// The pointer is the recovery commit. If a crash happened just before the
    /// tile was published, reconcile the successfully reopened copy before Home
    /// can switch projects. This never reslices or recompresses the 3MF.
    private func reconcileRecoveredLibrary(_ saved: [String: String]) async throws {
        let storage = root, project = historyProjectID, name = title, bookmark = projectFile?.bookmark
        let changed = changedSinceExport, thumbnailMeshes = meshes, objectCount = objects.count
        guard let archive = (saved["empty"] == "1" ? saved["baseArchive"] : saved["path"].map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent })
            .flatMap(UUID.init(uuidString:)) else { throw StudioProblem.message("Project recovery details are incomplete.") }
        let poseData = saved["poses"].flatMap { Data(base64Encoded: $0) }
        let stateID = saved["snapshotID"].flatMap(UUID.init(uuidString:))
        let modified = saved["modified"].flatMap(Double.init).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
        do { try await Task.detached(priority: .utility) {
            if let poseData {
                guard let stateID, let modified else { throw StudioProblem.message("The project's saved position details are incomplete.") }
                try StudioProjectLibrary.publishTranslated(id: project, title: name, baseArchiveID: archive,
                    stateID: stateID, poses: poseData, modified: modified, objectCount: objectCount,
                    triangles: StudioProjectHistory.thumbnail(thumbnailMeshes), root: storage,
                    fileBookmark: bookmark, changedSinceExport: changed)
            } else if saved["empty"] == "1" {
                try StudioProjectLibrary.publishEmpty(id: project, title: name, baseArchiveID: archive, root: storage, fileBookmark: bookmark, setup: saved["setup"].flatMap { Data(base64Encoded: $0) })
            } else {
                let previous = try? StudioProjectHistory.metadata(archive, root: storage)
                let version = StudioProjectVersion(id: archive, projectID: project, title: name,
                    created: previous?.created ?? Date(), objectCount: objectCount, checkpoint: previous?.checkpoint ?? false,
                    triangles: previous?.triangles ?? StudioProjectHistory.thumbnail(thumbnailMeshes))
                try StudioProjectLibrary.publish(version, root: storage, fileBookmark: bookmark, changedSinceExport: changed)
            }
        }.value } catch { recoveryPending = true; dirty = true; throw error }
    }

    /// Desktop's File › New Project: an empty plate with the printer, filament
    /// and process in use. The caller asks about unsaved changes first.
    func newProject() async {
        guard await applyPendingSettings(), await saveBeforeLeavingWorkspace() else { return }
        await perform("Starting a new project…", kind: .document) {
            replacingProject = true
            defer { replacingProject = false }
            _ = try await command(["command": "new_project", "mesh": true], didSucceed: {
                self.title = "Untitled"; self.historyProjectID = UUID(); self.changedSinceExport = false
                self.projectFile = nil; self.committedProjectReplacement()
            })
            workspace = .prepare; try await reloadSettings()
            prepareFramingRequest = StudioPrepareFramingRequest(objectIDs: [], includesPlate: true)
            try await saveRecovery()
        }
    }

    /// Home switches between Studio-owned copies. Save the current work first;
    /// a failed save/open leaves the existing document and recovery intact.
    func openLibraryProject(_ project: StudioLibraryProject) async -> Bool {
        guard initialized, !busy, await applyPendingSettings(), await saveBeforeLeavingWorkspace() else { return false }
        var opened = false
        await perform("Opening project…", kind: .document, resourceScope: .openProject) {
            if dirty || recoveryPending || (hasObjects && !libraryProjects.contains(where: { $0.id == historyProjectID })) { try await saveRecovery() }
            let storage = root
            let current = try await Task.detached(priority: .userInitiated) { try StudioProjectLibrary.read(project.id, root: storage) }.value
            let path = try StudioProjectLibrary.archive(current, root: root)
            replacingProject = true
            defer { replacingProject = false }
            let bindIdentity = { [self] in
                title = current.title; historyProjectID = current.id
                projectFile = current.fileBookmark.map(StudioProjectFileLink.init(bookmark:))
                changedSinceExport = current.changedSinceExport
                committedProjectReplacement(); workspace = .prepare
                if current.poses != nil { recoveryPending = true; dirty = true }
            }
            if current.isEmpty { try await restoreEmptyProject(path: path, setup: current.emptySetup, didSucceed: bindIdentity) }
            else if let poses = current.poses {
                try await restoreTranslatedProject(path: path, poses: poses, projectID: current.id,
                    archiveID: current.archiveID, didSucceed: bindIdentity)
            } else { _ = try await command(["command": "open", "path": path.path], didSucceed: bindIdentity) }
            selectFirstMemberOnActivePlate()
            prepareFramingRequest = StudioPrepareFramingRequest(objectIDs: Set(objects.map(\.id)))
            try await reloadSettings()
            if let poses = current.poses, let stateID = current.snapshotID {
                recoveryPending = true; dirty = true
                var values = ["path": "Projects/" + current.archiveID.uuidString + ".3mf",
                    "baseArchive": current.archiveID.uuidString, "projectID": current.id.uuidString,
                    "title": current.title, "changed": current.changedSinceExport ? "1" : "0",
                    "poses": poses.base64EncodedString(), "snapshotID": stateID.uuidString,
                    "modified": String(current.modified.timeIntervalSince1970)]
                if let bookmark = current.fileBookmark { values["file"] = bookmark.base64EncodedString() }
                try writeRecoveryPointer(values)
                recoveryRecord = values; durableTranslationRevision = revision
                recoveryPending = false; dirty = false
            } else { try await saveRecovery() }
            scheduleCurrentProjectThumbnail()
            opened = true
        }
        return opened
    }

    func saveBeforeLeavingWorkspace() async -> Bool {
        await savedFilesMetadataTask?.value
        guard initialized, !busy, await applyPendingSettings() else { return false }
        do { try requireResolvedOpenCommit() }
        catch { report(error); return false }
        guard dirty || recoveryPending || (hasObjects && !libraryProjects.contains(where: { $0.id == historyProjectID })) else { return true }
        var saved = false
        await perform("Saving project…", kind: .output) {
            if dirty || recoveryPending || (hasObjects && !libraryProjects.contains(where: { $0.id == historyProjectID })) {
                try await saveRecovery()
            }
            saved = true
        }
        return saved
    }

    private func reloadProjectLibrary(migrate: Bool = false) async {
        let storage = root
        do {
            let result = try await Task.detached(priority: .utility) {
                // Finish only journaled additive restore transactions before
                // publishing Home's list; existing project identities are kept.
                try StudioBackupRestore.recoverInterrupted(root: storage)
                if migrate { try StudioProjectLibrary.migrateHistory(root: storage) }
                let projects = try StudioProjectLibrary.list(root: storage)
                return (projects, StudioProjectLibrary.unreadableCount(root: storage, readable: projects),
                        try StudioProjectLibrary.deletedProjects(root: storage))
            }.value
            if libraryProjects != result.0 { libraryProjects = result.0 }
            if library.deletedProjects != result.2 { library.deletedProjects = result.2 }
            let issue: String? = result.1 == 0 ? nil : "Some project tiles could not be read. Their files and saved versions have been kept."
            if libraryIssue != issue { libraryIssue = issue }
        } catch { libraryIssue = "Projects could not be loaded. Your recovery copies have been kept. " + error.localizedDescription }
    }

    /// The caller presents a named confirmation for this exact tile snapshot.
    /// Delete removes it from Home, retaining complete files under Recently deleted.
    func deleteLibraryProject(_ expected: StudioLibraryProject) async -> Bool {
        guard !Task.isCancelled, canManageLibraryProjects, lane.running == nil else { return false }
        let owner = historyProjectID, generation = lane.generation
        let wasCurrent = expected.id == owner
        // Home normally saves before appearing. A delayed edit after confirmation
        // needs another review; never silently delete newer, unsaved work.
        guard !wasCurrent || (!dirty && !recoveryPending && autosaveSchedule.pending == nil) else {
            notice = "Open this project to finish saving your latest changes, then return to Projects and delete it."
            return false
        }
        var deleted = false
        await perform("Deleting project…", kind: .document, flushPending: false) {
            try Task.checkCancellation()
            guard historyProjectID == owner, lane.generation == generation,
                  !hasPendingOwnSettings, settingsDraft?.hasChanges != true,
                  !wasCurrent || (!dirty && !recoveryPending && autosaveSchedule.pending == nil) else {
                throw StudioActionConflict(message: "The project changed. Review it on Projects before deleting it.")
            }
            replacingProject = true
            defer { replacingProject = false }
            let storage = root
            let removed: StudioDeletedLibraryProject
            do { removed = try StudioProjectLibrary.delete(expected, root: storage) }
            catch {
                // A stale confirmation must leave Home showing the newer disk
                // state so the owner can review it and try again.
                await reloadProjectLibrary()
                throw error
            }
            var resetCommitted = false
            do {
                if wasCurrent {
                    // The durable marker commits first. A failed native reset
                    // rolls it back; an accepted reset always keeps the new identity,
                    // even if its presentation refresh subsequently fails.
                    _ = try await command(["command": "new_project", "mesh": true], didSucceed: {
                        resetCommitted = true
                        self.title = "Untitled"; self.historyProjectID = UUID()
                        self.changedSinceExport = false; self.projectFile = nil
                        self.recoveryRecord = nil; self.recoveryPending = false; self.dirty = false
                        self.committedProjectReplacement()
                    })
                    workspace = .prepare
                    try await reloadSettings()
                    prepareFramingRequest = StudioPrepareFramingRequest(objectIDs: [], includesPlate: true)
                    try await saveRecovery()
                }
                await reloadProjectLibrary()
                deleted = true
            } catch {
                if wasCurrent && !resetCommitted {
                    // Rollback must still run if the action was canceled. Its
                    // exact marker token prevents touching a newer deletion.
                    do {
                        try await Task.detached(priority: .userInitiated) {
                            try StudioProjectLibrary.restore(removed, root: storage)
                        }.value
                    } catch {
                        await reloadProjectLibrary()
                        throw StudioProblem.message("The project is kept in Recently deleted. Restore it before continuing. " + error.localizedDescription)
                    }
                }
                await reloadProjectLibrary()
                throw error
            }
        }
        return deleted
    }

    func restoreDeletedLibraryProject(_ expected: StudioDeletedLibraryProject) async -> Bool {
        guard !Task.isCancelled, canManageLibraryProjects, lane.running == nil else { return false }
        var restored = false
        await perform("Restoring project…", kind: .output, flushPending: false) {
            try Task.checkCancellation()
            // Restoring a tile never replaces the current document or its Undo.
            do { try StudioProjectLibrary.restore(expected, root: root) }
            catch {
                // Another action may have restored or deleted it again. Show
                // that current state instead of keeping a stale Restore button.
                await reloadProjectLibrary()
                throw error
            }
            await reloadProjectLibrary()
            restored = true
        }
        return restored
    }

    func renameLibraryProject(_ project: StudioLibraryProject, to proposed: String) async -> Bool {
        let name = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !name.isEmpty, name.count <= 120, name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return false }
        var renamed = false
        await perform("Renaming project…", kind: .output) {
            if historyProjectID == project.id {
                title = name
                try await saveRecovery()
            } else {
                let storage = root
                try await Task.detached(priority: .utility) { try StudioProjectLibrary.rename(project.id, title: name, root: storage) }.value
                await reloadProjectLibrary()
            }
            renamed = true
        }
        return renamed
    }
    /// The start page's sample: a two-colour bridge.
    nonisolated static let sampleTitle = "Sample bridge in two colors"
    /// The bundled parity fixture behind the sample.
    nonisolated static var sampleFixture: URL { Bundle.main.bundleURL.appendingPathComponent("Fixtures/painted-two-material-bridge.3mf") }

    /// Open sample project (UX #6): the sample's models and colours on the
    /// printer, process and filaments in use, as desktop's "Import geometry
    /// only"; the file's own settings, printer and names never load. A
    /// one-filament project gets a second filament (a copy of the last, in
    /// the sample's colour) so the bridge prints in two colours. The caller
    /// asks about unsaved changes first, as for New project.
    func openSample() async {
        guard await applyPendingSettings() else { return }
        // UI tests use the bundled fixture with its own X1C settings as their
        // known starting point; STUDIO_UI_TEST_REAL_SAMPLE runs the real sample.
        let environment = ProcessInfo.processInfo.environment
        if environment["STUDIO_UI_TEST_SESSION"] != nil, environment["STUDIO_UI_TEST_REAL_SAMPLE"] == nil {
            await openSampleFixture()
            return
        }
        await newProject()
        // `perform` may leave an older profile note in `error`; only a project
        // that is still not empty means New project didn't happen.
        guard !hasObjects else { return }
        // A private copy with a plain name: progress and notes never show the fixture's file name.
        let folder = root.appendingPathComponent("Imports/\(UUID().uuidString)", isDirectory: true)
        let copy = folder.appendingPathComponent(Self.sampleTitle + ".3mf")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: Self.sampleFixture, to: copy)
        } catch {
            self.error = "The sample couldn't be opened. " + error.localizedDescription
            return
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        if selection.filaments.count < 2 { await addSampleFilament() }
        await keepSampleFilamentsOnTheirNozzles()
        guard await importModel(copy, companions: [], append: true, announceImport: false) == true else { return }
        await perform("Opening the sample\u{2026}", kind: .document) {
            title = Self.sampleTitle
            // New project already assigned this sample a fresh identity.
            // Updating that same tile avoids an intermediate duplicate on Home.
            // Plates keep their own names; a name the sample brought (never
            // desktop's "Plate N") becomes the sample's.
            for plate in 0..<plateLayout.count {
                guard let name = plateLayout.plate(plate)?.name, Self.isFixtureName(name) else { continue }
                _ = try await command(["command": "plate_rename", "plate": plate, "name": Self.sampleTitle, "mesh": false])
            }
            // A fresh sample has nothing to save.
            changedSinceExport = false; projectFile = nil
            selectFirstMemberOnActivePlate()
            workspace = .prepare
            try await saveRecovery()
        }
    }
    /// The sample's second filament: a copy of the one in use in the next
    /// colour, exactly as Add filament makes it. One undo step.
    private func addSampleFilament() async {
        var proposed = selection
        let have = proposed.filaments.count
        var colors = effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        if colors?.count != have || colors?.allSatisfy({ StudioPrinterSync.normalizedColor($0) != nil }) != true { colors = nil }
        StudioSidebar.addCopyOfLastFilament(&proposed, colors: &colors)
        guard proposed.filaments.count == have + 1 else { return }
        _ = await selectProfiles(proposed, expectedRevision: revision, materialColors: colors)
    }
    /// The print package refuses a slice whose automatic grouping moved a
    /// filament to the other nozzle. One tap fixes it: keep the nozzles that
    /// slice chose (Custom grouping, desktop's Manual), then slice again.
    var canKeepSlicedNozzles: Bool {
        selection.filamentMapMode.isAutomatic && completedRouting != nil && selection.nozzleConfiguration.count >= 2
    }
    func keepSlicedNozzlesAndSlice() async -> Bool {
        guard canKeepSlicedNozzles, let routing = completedRouting else { return false }
        var sides = Array(repeating: 0, count: selection.filaments.count)
        for material in routing.materials where sides.indices.contains(material.id - 1) {
            sides[material.id - 1] = material.nozzles.first?.extruder ?? 0
        }
        let settings = routingState.effective.isEmpty ? effectiveSettings : routingState.effective
        let context = StudioNozzleGrouping.Context(selection: selection, settings: settings, catalog: catalog)
        let proposed = StudioNozzleGrouping.switching(to: .custom, context: context, actualSides: sides)
        guard await selectProfiles(proposed, expectedRevision: revision) else { return false }
        await slice()
        return error == nil
    }
    /// On a two-nozzle printer (H2C) automatic grouping may move a filament to
    /// the other nozzle, which the print package refuses ("choose Custom"); the
    /// sample keeps each filament on the nozzle it is set to, so it prints as is.
    private func keepSampleFilamentsOnTheirNozzles() async {
        guard selection.nozzleConfiguration.count >= 2, selection.filamentMapMode.isAutomatic else { return }
        var proposed = selection
        proposed.filamentMapMode = .custom
        while proposed.filamentMap.count < proposed.filaments.count { proposed.filamentMap.append(StudioNozzleGrouping.left) }
        while proposed.filamentVolumeMap.count < proposed.filaments.count {
            proposed.filamentVolumeMap.append(proposed.filamentVolumeMap.last ?? 0)
        }
        _ = await selectProfiles(proposed, expectedRevision: revision)
    }
    /// A plate name that isn't the owner's and isn't desktop's default "Plate N".
    nonisolated static func isFixtureName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != sampleTitle else { return false }
        return trimmed.range(of: #"^Plate \d+$"#, options: .regularExpression) == nil
    }
    /// The bundled parity fixture opened as a project with its own settings
    /// (printer, process, filaments, names): the engine and settings tests'
    /// known starting point. The app itself opens `openSample()`.
    func openSampleFixture() async {
        await open(url: Self.sampleFixture)
    }
    func transform(_ object: StudioObject, offset: [Double], rotation: [Double], scale: [Double]) async {
        guard let instance = editingInstance(for: object) else { return }
        _ = await transform(.init(objectID: object.id, instanceID: instance.id, offset: offset, rotation: rotation, scale: scale))
    }
    /// A drag on the canvas (or an arrow-key nudge): one undoable engine transform.
    /// Desktop Lay on face, done in the engine on the real mesh: `normal` (the
    /// tapped face's outward normal, world space, measured on the simplified
    /// display mesh) snaps to the part's real hull within 8°, and the part
    /// turns onto the plate; a mirror is kept. One
    /// undo step. Returns whether it turned, or nil when it couldn't run.
    func layOnFace(objectID: String, instanceID: String, normal: SIMD3<Double>) async -> Bool? {
        guard let object = objects.first(where: { $0.id == objectID }) else { return nil }
        var changed: Bool?
        let facing = [normal.x, normal.y, normal.z]   // no SIMD3<Double> in the closure (StudioVector3)
        await perform("Laying \(object.name) flat…") {
            _ = try current(object)
            guard !usesDisplayProxy(objectID: objectID, instanceID: instanceID) else {
                throw StudioProblem.message("Lay on face needs the model’s visible surface. This part is shown as an approximate shape.")
            }
            let response = try await command(["command": "lay_on_face", "object_id": objectID, "instance_id": instanceID,
                                              "normal": facing, "snap_degrees": 8, "mesh": true])
            changed = ((response["lay_on_face"] as? [String: Any])?["changed"] as? Bool) ?? false
            if changed == true { try await saveRecovery() }
        }
        return changed
    }

    /// The flushing-volume table with Bambu's suggested volumes (read only).
    func flushMatrix() async -> StudioFlushMatrix? {
        var table: StudioFlushMatrix?
        await perform("Reading flushing volumes…", kind: .read) {
            let response = try await command(["command": "flush_matrix"])
            table = (response["flush_matrix"] as? [String: Any]).flatMap(StudioFlushMatrix.init(json:))
        }
        return table
    }

    /// Recheck the current printer after any earlier queued edits finish.
    func applyFlushMatrix(_ table: StudioFlushMatrix, revision expected: UInt64,
                          device: StudioDeviceStore, binding: StudioH2CObservationBinding?) async {
        _ = await updateSettings(table.settingValues, validate: {
            let current = StudioFlushCapability.current(model: self, device: device)
            return self.documentRevision == expected && table.problem(largeManual: current.allowsLargeManual(for: binding)) == nil
        }, acknowledge: nil)
    }

    // MARK: Layer markers (desktop layer slider: pause, filament change, G-code)

    /// The Preview slider's marker actions for the active plate.
    func layerMarkerActions() -> StudioLayerMarkerActions? {
        guard hasObjects else { return nil }
        return StudioLayerMarkerActions(
            markers: layerMarkers[plateLayout.active] ?? [], filamentCount: selection.filaments.count,
            add: { [weak self] kind, z, filament, gcode in Task { await self?.setLayerMarker(kind, z: z, filament: filament, gcode: gcode) } },
            delete: { [weak self] z in Task { await self?.deleteLayerMarker(z: z) } })
    }

    /// Adds a marker, switches a filament change's filament, or edits custom
    /// G-code; one undo step. The plate's slice is out of date afterwards, so
    /// Preview slices it again.
    func setLayerMarker(_ kind: StudioLayerMarker.Kind, z: Double, filament: Int = 0, gcode: String = "") async {
        let plate = plateLayout.active
        let replacing = (layerMarkers[plate] ?? []).contains { abs($0.z - z) < 1e-3 && $0.kind == kind }
        var applied = false
        await perform("Updating layer markers…") {
            _ = try await command(["command": "custom_gcode_set", "plate": plate, "z": z, "type": kind.rawValue,
                                   "filament": filament, "gcode": gcode, "replace": replacing, "mesh": false])
            applied = true
            try await saveRecovery()
        }
        if applied && workspace == .preview { await slice() }
    }

    func deleteLayerMarker(z: Double) async {
        let plate = plateLayout.active
        var applied = false
        await perform("Updating layer markers…") {
            let response = try await command(["command": "custom_gcode_delete", "plate": plate, "z": z, "mesh": false])
            applied = Self.jsonBoolean(response["changed"]) == true
            if applied { try await saveRecovery() }
        }
        if applied && workspace == .preview { await slice() }
    }

    /// Whether `change` would leave `instance` where it is (to 1 µm, 0.0001°, 1e-6 scale).
    static func samePose(_ instance: StudioInstance, _ change: StudioViewportTransform) -> Bool {
        return poseValuesClose(instance.offset, change.offset, tolerance: 0.001)
            && poseValuesClose(instance.rotation, change.rotation, tolerance: 0.0001)
            && poseValuesClose(instance.scale, change.scale, tolerance: 0.000_001)
    }

    private static func poseValuesClose(_ a: [Double], _ b: [Double], tolerance: Double) -> Bool {
        a.count == 3 && a.count == b.count && zip(a, b).allSatisfy {
            $0.isFinite && $1.isFinite && abs($0 - $1) <= tolerance
        }
    }

    static func transformScope(_ instance: StudioInstance, _ change: StudioViewportTransform) -> StudioSliceResourceSampler.Scope {
        if !poseValuesClose(instance.scale, change.scale, tolerance: 0.000_001) { return .scale }
        if !poseValuesClose(instance.rotation, change.rotation, tolerance: 0.0001) { return .rotate }
        return .move
    }

    /// Native preset_scopes comes from the pinned Preset::print_options,
    /// filament_options and printer_options lists. Only uniquely process-owned
    /// keys retain display geometry. Unknown/shared/printer definitions fail closed.
    /// This is independent of the deliberately narrower recovery journal codec.
    static func processSettingsPreserveDisplayGeometry(_ values: [String: String],
                                                       definitions: [StudioSettingDefinition]) -> Bool {
        guard !values.isEmpty else { return false }
        var found = Set<String>()
        for definition in definitions where values[definition.key] != nil {
            guard definition.presetScopes == ["process"], found.insert(definition.key).inserted else { return false }
        }
        return found.count == values.count
    }

    private static func retainsRecoveryCheckpoint(_ request: [String: Any]) -> Bool {
        if isPoseCommand(request) { return true }
        // Only this verified geometry-independent global setting has a bounded
        // recovery codec. Every other settings edit keeps the full-save path.
        return request["command"] as? String == "settings" && (request["values"] as? [String: String]).map { Set($0.keys) == ["layer_height"] } == true
    }

    private static func isPoseCommand(_ request: [String: Any]) -> Bool {
        let name = request["command"] as? String
        if name == "transform" || name == "arrange" { return true }
        if name == "batch", let ops = request["ops"] as? [[String: Any]], !ops.isEmpty {
            return ops.allSatisfy { $0["command"] as? String == "transform" }
        }
        return false
    }

    private func poseCommand(_ request: [String: Any], didSucceed: (() -> Void)? = nil) async throws -> [String: Any] {
        let before = objects, source = meshes
        let bases = StudioScenePose.retainingBases(meshes: source, bases: poseMeshBases, objects: before)
        poseMeshBases = bases
        var request = request; request["mesh"] = false
        let response = try await command(request, didSucceed: didSucceed)
        let after = objects, version = revision
        let result = await Task.detached(priority: .userInitiated) {
            StudioScenePose.apply(meshes: source, bases: bases, before: before, after: after, revision: version)
        }.value
        if let result {
            meshes = result.meshes; poseMeshBases = result.bases; translatedMeshBases = [:]
            geometryToken = nil
        } else {
            geometryToken = nil
            poseMeshBases = [:]; translatedMeshBases = [:]
            needsDocumentRefresh = true
            do {
                let refreshed = try await command(["command": "snapshot", "mesh": true])
                guard let document = refreshed["document"] as? [String: Any],
                      document["meshes"] is [[String: Any]] else {
                    throw StudioProblem.message("The changed model could not refresh. Reopen the project before editing it again.")
                }
            } catch { needsDocumentRefresh = true; throw error }
        }
        return response
    }

    func transform(_ change: StudioViewportTransform) async -> Bool {
        guard let object = objects.first(where: { $0.id == change.objectID }),
              let original = object.instances.first(where: { $0.id == change.instanceID }) else { return false }
        var applied = false
        let scope = Self.transformScope(original, change)
        await perform("Updating \(object.name)…", resourceScope: scope) {
            guard let live = try current(object).instances.first(where: { $0.id == change.instanceID }) else {
                throw StudioActionConflict(message: "\u{201C}\(object.name)\u{201D} changed before this move could run.")
            }
            // A field can commit the same value twice (Return, then losing
            // focus). Now that queued actions all run, a move that changes
            // nothing must not become an extra undo step.
            if Self.samePose(live, change) { return }
            let liveScope = Self.transformScope(live, change)
            _ = try await poseCommand(["command": "transform", "object_id": change.objectID, "instance_id": change.instanceID,
                "offset_mm": change.offset, "rotation_degrees": change.rotation, "scale": change.scale,
                "settle_on_bed": liveScope == .rotate || liveScope == .scale])
            applied = true
            try await saveTranslationRecovery()
        }
        return applied
    }
    /// Clones the selected object (its first instance) `copies` times into
    /// free spots on its plate, nearest first (desktop get_empty_cells); the
    /// last copy is selected and the camera stays where it is. The object is
    /// read again when the action runs, since queued actions may change it.
    func duplicateSelected(copies: Int = 1) async {
        await clone(copies: copies, fill: false)
    }

    /// Desktop's Fill bed with copies: as many copies as fit in the free
    /// space of the object's plate (up to 50), one undo step.
    func fillPlateWithCopies() async {
        await clone(copies: StudioClonePlacement.maximumCopies, fill: true)
    }

    private func clone(copies: Int, fill: Bool) async {
        guard let selected = selectedObject, let selectedInstanceID = editingInstance(for: selected)?.id else { return }
        let count = max(1, min(copies, StudioClonePlacement.maximumCopies))
        var full = false
        await perform(fill ? "Filling the plate with \(selected.name)…" : count > 1 ? "Cloning \(selected.name) ×\(count)…" : "Duplicating \(selected.name)…") {
            let object = try current(selected)
            guard let instance = object.instances.first(where: { $0.id == selectedInstanceID }) else { return }
            let shifts = StudioClonePlacement.translations(for: object, instance: instance, objects: objects,
                                                           plates: plateLayout, copies: count, fitOnly: fill)
            if fill && shifts.isEmpty { full = true; return }
            if !fill && shifts.count != count { throw StudioProblem.message(Self.cloneClearanceMessage) }
            var newest: String?
            if shifts.count == 1, let shift = shifts.first {
                let response = try await command(["command": "duplicate", "object_id": object.id, "instance_id": instance.id,
                                                  "translation_mm": [shift.x, shift.y, 0], "mesh": true])
                newest = (response["duplicate"] as? [String: Any])?["object_id"] as? String
            } else if !shifts.isEmpty {
                // Several copies are one undo step (core "batch"), named "Clone X ×N".
                let ops: [[String: Any]] = shifts.map { shift in
                    ["command": "duplicate", "object_id": object.id, "instance_id": instance.id,
                     "translation_mm": [shift.x, shift.y, 0]]
                }
                let response = try await command(["command": "batch", "ops": ops, "mesh": true])
                let results = (response["batch"] as? [String: Any])?["results"] as? [[String: Any]] ?? []
                newest = results.last?["object_id"] as? String
            }
            if let newest { selectObject(newest) }
            try await saveRecovery()
        }
        if full { notice = "There's no free room on the plate for another copy." }
    }
    // MARK: Plate and object tools (Bambu's object list and plate toolbar)

    enum Shape: String, CaseIterable, Identifiable {
        case cube, cylinder, sphere, cone
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var symbol: String {
            switch self {
            case .cube: return "cube"
            case .cylinder: return "cylinder"
            case .sphere: return "circle"
            case .cone: return "cone"
            }
        }
    }

    func delete(_ object: StudioObject) async {
        guard let instance = editingInstance(for: object) else { return }
        await perform("Deleting \(object.name)…") {
            _ = try current(object)
            _ = try await command(["command": "delete", "object_id": object.id, "instance_id": instance.id, "mesh": true])
            try await saveRecovery()
        }
    }
    func addShape(_ shape: Shape, size: Double = 20) async {
        await perform("Adding \(shape.title.lowercased())…") {
            let response = try await command(["command": "add_primitive", "kind": shape.rawValue, "size_mm": size, "mesh": true])
            if let added = response["added"] as? [String: Any], let id = added["object_id"] as? String {
                selectObject(id); objectFocusRequest += 1
            }
            try await saveRecovery()
        }
    }
    /// Desktop "Arrange all objects" (A): every unlocked plate; objects that
    /// don't fit move to further or new plates (at most 36).
    func arrangeAll(spacing: Double = 6) async {
        await perform(plateLayout.count > 1 ? "Arranging all plates…" : "Arranging the plate…", resourceScope: .arrange) {
            plateNotice = nil
            let response = try await poseCommand(["command": "arrange", "scope": "all", "spacing_mm": spacing,
                                                  "rotate": StudioArrangeOptions.rotate, "multi_material": StudioArrangeOptions.multiMaterial,
                                                  "align_y": StudioArrangeOptions.alignY, "mesh": true], didSucceed: { self.recoveryPending = true })
            // Arrange can recycle empty plates and select a different plate.
            try await reloadSettings()
            let skipped = ((response["arrange"] as? [String: Any])?["skipped_plates"] as? [NSNumber])?.map(\.intValue) ?? []
            if !skipped.isEmpty {
                plateNotice = "Skipped plates with their own arrange settings: " +
                    skipped.map { "Plate \($0)" }.joined(separator: ", ")
            }
            try await saveTranslationRecovery()
        }
    }
    /// Desktop plate icon "Arrange objects on current plate" (Shift+A).
    @discardableResult
    func arrangePlate(_ index: Int? = nil, spacing: Double? = nil) async -> Bool {
        let plate = index ?? plateLayout.active
        var usedAdaptivePacking = false
        await perform("Arranging plate \(plate + 1)…", resourceScope: .arrange) {
            plateNotice = nil
            guard let current = plateLayout.plate(plate), !current.isEmpty else {
                throw StudioActionConflict(message: "Plate \(plate + 1) has nothing to arrange.")
            }
            guard !current.locked else {
                throw StudioActionConflict(message: "Unlock Plate \(plate + 1) before arranging it.")
            }
            let automatic = spacing == nil && StudioArrangeOptions.usesAutomaticPlatePacking
            let response = try await poseCommand(["command": "arrange", "scope": "plate", "plate": plate,
                                                  "spacing_mm": spacing ?? StudioArrangeOptions.spacing,
                                                  "rotate": StudioArrangeOptions.rotate, "multi_material": StudioArrangeOptions.multiMaterial,
                                                  "align_y": StudioArrangeOptions.alignY, "adaptive_plate_packing": automatic, "mesh": true])
            if let arrange = response["arrange"] as? [String: Any],
               let retry = arrange["adaptive_packing"] as? [String: Any],
               let gap = retry["spacing_mm"] as? Double {
                usedAdaptivePacking = true
                plateNotice = "Arranged plate \(plate + 1) with rotation and a \(gap.formatted()) mm gap."
            }
            try await saveTranslationRecovery()
        }
        return usedAdaptivePacking
    }

    // MARK: Plates (Bambu's plate list)

    /// A one-off message from the last plate operation (desktop notification).
    @Published var plateNotice: String?

    /// Bumped when the owner adds or picks a plate: the canvas then frames it,
    /// so the (often empty) current plate is in view.
    @Published private(set) var plateFocusRequest = 0
    /// Adding geometry can put a close-up camera inside the new part.
    @Published private(set) var objectFocusRequest = 0

    func addPlate() async {
        guard plateLayout.canAdd else { return }
        var added = false
        await perform("Adding a plate…") {
            guard plateLayout.canAdd else { throw StudioActionConflict(message: "A project can have at most \(StudioPlateLayout.maximumPlates) plates.") }
            _ = try await command(["command": "plate_add", "mesh": true], didSucceed: { self.recoveryPending = true })
            try await reloadSettings()
            added = true
            try await saveRecovery()
        }
        if added { plateFocusRequest += 1 }
    }

    /// A tap on a plate: it becomes current and comes into view.
    func focusPlate(_ index: Int) async {
        await selectPlate(index)
        if plateLayout.active == index { plateFocusRequest += 1 }
    }
    func deletePlate(_ index: Int) async {
        guard plateLayout.canDelete, plateLayout.plate(index) != nil else { return }
        await perform("Removing plate \(index + 1)…") {
            guard plateLayout.canDelete, plateLayout.plate(index) != nil else {
                throw StudioActionConflict(message: "Plate \(index + 1) was already removed.")
            }
            let response = try await command(["command": "plate_delete", "plate": index, "mesh": true], didSucceed: { self.recoveryPending = true })
            try await reloadSettings()
            let moved = ((response["plate"] as? [String: Any])?["moved_instances"] as? NSNumber)?.intValue ?? 0
            if moved > 0 {
                plateNotice = "\(moved) \(moved == 1 ? "object" : "objects") from the removed plate moved to \(plateLayout.activePlate.displayName)."
            }
            try await saveRecovery()
        }
    }
    func renamePlate(_ index: Int, to name: String) async {
        guard let plate = plateLayout.plate(index), name != plate.name else { return }
        await perform("Renaming plate…") {
            _ = try await command(["command": "plate_rename", "plate": index, "name": name, "mesh": false])
            try await saveRecovery()
        }
    }
    /// Desktop's Move Plate: the plate goes to position `to` with its objects
    /// and becomes current; the plates between shift. One undo step.
    func movePlate(_ index: Int, to target: Int) async {
        guard plateLayout.plate(index) != nil, plateLayout.plate(target) != nil, index != target else { return }
        await perform("Moving plate \(index + 1)…") {
            _ = try await command(["command": "plate_move", "plate": index, "to": target, "mesh": true], didSucceed: { self.recoveryPending = true })
            try await reloadSettings()
            try await saveRecovery()
        }
    }
    func setPlateLocked(_ index: Int, _ locked: Bool) async {
        guard plateLayout.plate(index) != nil else { return }
        await perform(locked ? "Locking plate \(index + 1)…" : "Unlocking plate \(index + 1)…") {
            _ = try await command(["command": "plate_lock", "plate": index, "locked": locked, "mesh": false])
            try await saveRecovery()
        }
    }
    /// The active plate is where imports and shapes land and what Slice and
    /// Print use. Choosing it is not an edit (no undo step, no revision).
    func selectPlate(_ index: Int) async {
        guard plateLayout.plate(index) != nil else { return }
        let changed = index != plateLayout.active || index != appliedPlateIndex
        if !changed, !needsDocumentRefresh, profileMappingIssue == nil, workspace != .preview || (slicedPlate == index && preview != nil) { return }
        plateLayout.active = index
        let owner = beginPreviewLoad()
        if workspace == .preview { clearShownSlice() }
        if changed || needsDocumentRefresh || profileMappingIssue != nil {
            await perform("Selecting plate \(index + 1)…", kind: .read) {
                guard plateLayout.plate(index) != nil else { return }
                if needsDocumentRefresh {
                    _ = try await command(["command": "snapshot", "mesh": true])
                    guard !needsDocumentRefresh else { throw StudioProblem.message("The project could not refresh. Reopen it before continuing.") }
                }
                // Earlier queued taps may have succeeded or failed while this
                // one waited. Resolve the desired plate against native state.
                if index != appliedPlateIndex {
                    var accepted = false
                    do {
                        _ = try await command(["command": "plate_select", "plate": index, "mesh": false], didSucceed: { accepted = true })
                    } catch {
                        // The receipt runs before snapshot decoding. Only a
                        // rejected native selection restores the known plate;
                        // an accepted change with a failed refresh stays put.
                        if !accepted, previewLoadIsCurrent(owner) { plateLayout.active = appliedPlateIndex }
                        throw error
                    }
                }
                // Grouping belongs to the active plate even though selection
                // does not edit the project or advance its revision.
                do { try await reloadSettings() }
                catch { throw StudioProblem.message(profileMappingIssue ?? error.localizedDescription) }
            }
        }
        guard previewLoadIsCurrent(owner), plateLayout.active == index else { return }
        guard workspace == .preview, !needsDocumentRefresh, profileMappingIssue == nil else { return }
        guard let cached = plateCache[index], cached.revision == revision else { return }
        do {
            error = nil
            try await adopt(cached, owner: owner)
        } catch is CancellationError {
            // A newer plate/project owns the preview now.
        } catch {
            guard previewLoadIsCurrent(owner) else { return }
            self.error = "Couldn't load plate \(index + 1)'s preview. " + error.localizedDescription
            status = "Preview unavailable"
        }
    }
    /// Makes `id`'s plate current first (awaited), then selects it, so a
    /// following command on the selection is not dropped by the plate switch.
    func focus(objectID id: String, instanceID: String? = nil) async {
        guard let object = objects.first(where: { $0.id == id }),
              let instance = instanceID.flatMap({ target in object.instances.first { $0.id == target } })
                ?? (instanceID == nil ? editingInstance(for: object) ?? object.instances.first : nil) else { return }
        if selectedObjectIDs.count > 1 { selectedObjectIDs = [] }
        selectedObjectID = id; selectedInstanceID = instance.id
        if let plate = plateLayout.plate(containing: id, instanceID: instance.id), plate.index != appliedPlateIndex {
            await selectPlate(plate.index)
        }
    }
    /// Plate settings (desktop "Customize current plate"). Returns the
    /// desktop's advisory warnings, or nil when nothing was applied.
    @discardableResult
    func applyPlateSettings(_ index: Int, _ settings: StudioPlateSettings) async -> [String]? {
        guard plateLayout.plate(index) != nil else { return nil }
        var warnings: [String]?
        await perform("Updating plate \(index + 1) settings…") {
            let response = try await command(["command": "plate_settings", "plate": index,
                                              "settings": settings.commandValue, "mesh": false])
            warnings = ((response["plate_settings"] as? [String: Any])?["warnings"] as? [String]) ?? []
            try await reloadSettings()
            try await saveRecovery()
        }
        return warnings
    }

    @discardableResult
    func transformPrimeTower(plate: Int, position: SIMD2<Double>, rotation: Double) async -> Bool {
        var applied = false
        await perform("Moving prime tower…") {
            guard preparePrimeTowers.contains(where: { $0.plate == plate }) else { throw StudioProblem.message("This plate has no prime tower.") }
            _ = try await command(["command": "prime_tower_transform", "plate": plate,
                                   "position_mm": [position.x, position.y], "rotation_degrees": rotation, "mesh": false])
            try await reloadSettings()
            try await saveRecovery()
            applied = true
        }
        return applied
    }
    /// Moves the selected object's instances to another plate, keeping their
    /// plate-local placement.
    func moveSelected(toPlate index: Int) async {
        guard let object = selectedObject else { return }
        await move(object, toPlate: index)
    }
    func move(_ object: StudioObject, toPlate index: Int) async {
        guard plateLayout.plate(index) != nil else { return }
        await perform("Moving \(object.name) to plate \(index + 1)…") {
            let object = try current(object)
            for (offset, instance) in object.instances.enumerated() {
                _ = try await command(["command": "move_to_plate", "object_id": object.id, "instance_id": instance.id,
                                       "plate": index, "mesh": offset == object.instances.count - 1])
            }
            try await saveRecovery()
        }
    }
    /// Desktop "Slice all": every plate with objects, each its own result.
    func sliceAllPlates() async {
        let startedAt = Date()
        guard canSliceAllPlates, await applyPendingSettings(), canSliceAllPlates else { return }
        await perform("Slicing all plates…", kind: .slice) {
            let presentationOwner = beginPreviewLoad()
            let token = beginSliceOperation(package: false, startedAt: startedAt)
            defer { finishSliceOperation(token); sliceProgressRange = nil }
            let expected = revision
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            let resourceCapture = StudioSliceResourceSampler.shared.begin(scope: .sliceAll)
            var resourceOutcome: StudioSliceResourceSampler.Outcome = .failed
            defer {
                StudioSliceResourceSampler.shared.finish(resourceCapture,
                    outcome: Task.isCancelled || sliceOperation != token ? .cancelled : resourceOutcome)
            }
            #endif
            do {
                // One plate after another, each with its print package, so Print
                // and export on any of these plates reuse it instead of slicing again.
                let plates = plateLayout.nonEmptyPlates.map(\.index)
                var prepared: [StudioCachedPlateSlice] = []
                for (offset, plate) in plates.enumerated() {
                    sliceProgressRange = (Double(offset) / Double(plates.count), 1 / Double(plates.count), "Plate \(plate + 1): ")
                    do {
                        prepared.append(StudioCachedPlateSlice(try await prepareSlice(package: true, token: token, expectedRevision: expected, plate: plate,
                                                               acceptConflicts: true, allowPreviewOnly: true)))
                    } catch let problem as StudioProblem {
                        throw StudioProblem.message(StudioEngineMessage.onPlate(plate, problem.errorDescription ?? "The slice failed."))
                    }
                    try checkSliceOperation(token, revision: expected)
                }
                guard !prepared.isEmpty else { throw StudioProblem.message("No plate could be sliced.") }
                // All results passed verification. Commit only descriptors;
                // no await can expose a partially committed plate collection.
                for item in prepared { plateCache[item.plate] = item; plateSummaries[item.plate] = item.summary }
                recordSliceSuccess(token)
                if let current = prepared.first(where: { $0.plate == presentationOwner.activePlate }),
                   previewPresentationIsCurrent(presentationOwner) {
                    do { try await adopt(current, owner: previewLoadOwner(), allowPreviewJoin: true) }
                    catch is CancellationError {
                        // Navigation or choosing another plate does not cancel completed slices.
                        try checkSliceOperation(token, revision: expected)
                    }
                }
                #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                resourceOutcome = .succeeded
                #endif
            } catch {
                #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                if error is CancellationError { resourceOutcome = .cancelled }
                #endif
                throw error
            }
        }
    }
    /// Shows another plate's result from this revision's Slice all in Preview.
    func showSlicedPlate(_ index: Int) async {
        await selectPlate(index)
    }
    func orient(_ object: StudioObject) async {
        guard let instance = editingInstance(for: object) else { return }
        await perform("Orienting \(object.name)…") {
            _ = try current(object)
            _ = try await command(["command": "orient", "object_id": object.id, "instance_id": instance.id, "mesh": true])
            try await saveRecovery()
        }
    }
    /// Desktop "Auto orient" with nothing selected orients every object.
    func orientAll() async {
        await perform("Orienting all objects…") {
            // One undo step for the whole plate set (core "batch").
            let ops: [[String: Any]] = objects.flatMap { object in
                object.instances.map { ["command": "orient", "object_id": object.id, "instance_id": $0.id] }
            }
            guard !ops.isEmpty else { return }
            _ = try await command(["command": "batch", "ops": ops, "label": "Auto Orient All", "mesh": true])
            try await saveRecovery()
        }
    }
    func mirror(_ object: StudioObject, axis: Int) async {
        guard let instance = editingInstance(for: object) else { return }
        await perform("Mirroring \(object.name)…") {
            _ = try current(object)
            _ = try await command(["command": "mirror", "object_id": object.id, "instance_id": instance.id, "axis": axis, "mesh": true])
            try await saveRecovery()
        }
    }
    func setFilament(_ filament: Int, for object: StudioObject) async {
        // The chip and the canvas show the new filament at once; the core's
        // answer (or a refresh after a failure) replaces it.
        showFilament(filament, for: object.id)
        await perform("Changing \(object.name)'s filament…") {
            _ = try current(object)
            _ = try await command(["command": "object_filament", "object_id": object.id, "filament": filament, "mesh": true])
            try await saveRecovery()
        }
    }
    /// Optimistic: the object's chip and single-part mesh take the new colour.
    private func showFilament(_ filament: Int, for objectID: String) {
        guard let index = objects.firstIndex(where: { $0.id == objectID }), objects[index].filament != filament else { return }
        objects[index].filament = filament
        guard objects[index].partCount == 1 else { return }
        meshes = meshes.map { mesh in
            guard mesh.objectID == objectID, mesh.volumeType == 0 else { return mesh }
            var shown = mesh; shown.colorIndex = max(0, filament - 1); return shown
        }
    }
    func setPrintable(_ printable: Bool, for object: StudioObject) async {
        await perform(printable ? "Including \(object.name)…" : "Excluding \(object.name)…") {
            for instance in try current(object).instances {
                _ = try await command(["command": "printable", "object_id": object.id, "instance_id": instance.id,
                                       "printable": printable, "mesh": false])
            }
            try await saveRecovery()
        }
    }
    func rename(_ object: StudioObject, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != object.name else { return }
        await perform("Renaming…") {
            _ = try current(object)
            _ = try await command(["command": "rename", "object_id": object.id, "name": trimmed, "mesh": false])
            try await saveRecovery()
        }
    }
    func adaptiveLayers(_ object: StudioObject, quality: Double = 0.5, reset: Bool = false) async {
        await perform(reset ? "Resetting layer heights…" : "Computing adaptive layer heights…") {
            _ = try current(object)
            _ = try await command(["command": "adaptive_layers", "object_id": object.id, "quality": quality,
                                   "reset": reset, "mesh": false])
            try await saveRecovery()
        }
    }

    // Only the iPad workspace binds automatic project sync. The coordinator
    // observes committed imports, never speculative opens or cancelled sheets.
    let printerSync = StudioAutomaticPrinterSync()
    var automaticPrinterOrigin: StudioPrinterSyncAction.AutomaticOrigin?
    private var importingForPrinterSync = 0
    private var seededPrinterProject: UUID?
    var isUntouchedPrinterProject: Bool {
        !hasObjects && projectFile == nil && gcodeViewer == nil && !dirty && !changedSinceExport &&
            recoveryRecord?["projectID"] != historyProjectID.uuidString &&
            !libraryProjects.contains(where: { $0.id == historyProjectID }) &&
            (!canUndo || seededPrinterProject == historyProjectID) && !canRedo && !previewHasPendingEdits
    }
    var canAutomaticallySyncPrinter: Bool {
        guard initialized, !busy, !slicing, !preparingPackage, !previewHasPendingEdits,
              !needsDocumentRefresh, !settingsRefreshPending, !openCommitUnresolved,
              importingForPrinterSync == 0, importQuestion == nil, importStopLabel == nil,
              gcodeViewer == nil, lane.waitingKinds.isEmpty else { return false }
        // selectProfiles rechecks this inside its own serialized edit.
        return lane.running == nil || (lane.ownedByCurrentTask && lane.running?.kind == .edit)
    }

    // The workspace binds this once; no sidebar lifetime controls safety.
    private weak var groupingDevice: StudioDeviceStore?
    private var groupingBinding: UInt64 = 0
    private var printerReviewEditID = UUID()
    private var groupingUsedLiveContext = false
    private var groupingAppliedGeneration: Int?
    private var groupingNeedsSettingsReload = false

    private var groupingSubscriptions: Set<AnyCancellable> = []
    private var groupingReconcileTask: Task<Void, Never>?
    private var groupingExpiryTask: Task<Void, Never>?
    private var groupingReconcileRequested = false
    private var groupingCompletedKey: String?
    private var groupingRetryKey: String?
    private var groupingRetryCount = 0
    private var groupingRetryAt: TimeInterval = 0

    func bindGroupingDevice(_ device: StudioDeviceStore) {
        guard groupingDevice !== device else { return }
        groupingSubscriptions.removeAll()
        groupingExpiryTask?.cancel()
        groupingDevice = device
        groupingBinding &+= 1
        groupingCompletedKey = nil; groupingRetryKey = nil; groupingRetryCount = 0; groupingRetryAt = 0
        let wake: () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.requestGroupingReconcile() }
        }
        device.groupingInventoryChanges.sink { wake() }.store(in: &groupingSubscriptions)
        device.$phase.dropFirst().sink { _ in wake() }.store(in: &groupingSubscriptions)
        $selection.dropFirst().sink { _ in wake() }.store(in: &groupingSubscriptions)
        $catalog.dropFirst().sink { _ in wake() }.store(in: &groupingSubscriptions)
        $replacingProject.dropFirst().sink { [weak self] busy in
            guard !busy else { return }
            Task { @MainActor [weak self] in
                self?.groupingRetryAt = 0
                self?.requestGroupingReconcile()
            }
        }.store(in: &groupingSubscriptions)
        $initialized.dropFirst().sink { _ in wake() }.store(in: &groupingSubscriptions)
        groupingExpiryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { break }
                guard let self else { return }
                self.requestGroupingReconcile()
                self.printerSync.checkFreshness()
            }
        }
        requestGroupingReconcile()
    }

    /// The device store already resolves telemetry codes to canonical catalog
    /// model names and validates its live session. A different printer's loaded
    /// spools must never become this project's Convenience routing context.
    func groupingInventory(_ device: StudioDeviceStore) throws -> StudioPrinterSyncInventory {
        let inventory = try device.printerSyncInventory(.filaments, catalog: catalog)
        guard let model = catalog.printers.first(where: { $0.name == selection.printer })?.printerModel,
              !model.isEmpty, model == inventory.model else {
            throw StudioPrinterSyncError.incompatible("The connected printer differs from Print setup. Select the matching printer or choose another grouping mode.")
        }
        return inventory
    }

    /// A value describes only the latest report, its session and project.
    /// Computing it rereads current receipt ages; no evidence is renewed.
    private func desiredGroupingContext() -> (key: String, inventory: StudioPrinterSyncInventory?, payload: [[[String: Any]]])? {
        guard initialized, !busy, selection.filamentMapMode == .convenience, let device = groupingDevice else { return nil }
        let inventory = try? groupingInventory(device)
        let payload = inventory.map { StudioNozzleGrouping.machineFilaments($0.slots, catalog: catalog) } ?? []
        guard let bytes = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return nil }
        let key = device.activitySessionID.uuidString + "/\(lane.generation)/" +
            (inventory == nil ? "unavailable/" : "fresh/") + String(decoding: bytes, as: UTF8.self)
        return (key, inventory, payload)
    }

    /// Only for the initial review. The workspace owns the binding and the
    /// automatic machine-filament edit. Opening Printers never starts either.
    /// After this succeeds the sheet pins the exact revision, as usual.
    func waitForPrinterGrouping(device: StudioDeviceStore) async -> Bool {
        let project = historyProjectID, generation = lane.generation
        let session = device.activitySessionID, edit = printerReviewEditID
        let binding = groupingDevice === device ? groupingBinding : groupingBinding &+ 1
        let deadline = ContinuousClock.now + .seconds(5)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            guard initialized, !busy, !needsDocumentRefresh, !lane.ownedByCurrentTask,
                  historyProjectID == project, lane.generation == generation,
                  session == device.activitySessionID, edit == printerReviewEditID else { return false }
            if groupingBinding == binding {
                guard groupingDevice === device else { return false }
                if !working, groupingReconcileTask == nil,
                   selection.filamentMapMode != .convenience || groupingReconciliationIsCurrent {
                    return true
                }
            } else if groupingBinding &+ 1 != binding { return false }
            // A view task may precede the workspace's onChange. Don't wait
            // indefinitely on a queued native action or block cancellation.
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    // Read-only diagnostics for the serialized reconciliation tests.
    var groupingPreflightWasStopped: Bool { lane.runningWasStopped }
    var groupingReconciliationIsCurrent: Bool {
        guard let desired = desiredGroupingContext() else { return false }
        return groupingReconcileTask == nil && !groupingNeedsSettingsReload && desired.key == groupingCompletedKey
    }

    private func requestGroupingReconcile() {
        groupingReconcileRequested = true
        guard groupingReconcileTask == nil else { return }
        groupingReconcileTask = Task { [weak self] in
            guard let self else { return }
            await self.drainGroupingReconcile()
        }
    }

    private func drainGroupingReconcile() async {
        defer { groupingReconcileTask = nil }
        while groupingReconcileRequested && !Task.isCancelled {
            groupingReconcileRequested = false
            guard let desired = desiredGroupingContext() else { continue }
            if desired.key == groupingCompletedKey && !groupingNeedsSettingsReload { continue }
            let now = ProcessInfo.processInfo.systemUptime
            if desired.key == groupingRetryKey && now < groupingRetryAt { continue }
            if desired.key != groupingRetryKey { groupingRetryKey = nil; groupingRetryCount = 0; groupingRetryAt = 0 }
            // An unavailable report only clears a prior live context. It must
            // never invent one for an offline-authored project.
            if desired.inventory == nil && !groupingUsedLiveContext && !groupingNeedsSettingsReload {
                groupingCompletedKey = desired.key
                continue
            }
            let generation = lane.generation
            let applied = await updateMachineFilaments(desired.payload, automaticGrouping: true, validate: { [weak self] in
                guard let self, self.lane.generation == generation, let current = self.desiredGroupingContext() else { return false }
                return current.key == desired.key && current.inventory == desired.inventory
            })
            let current = desiredGroupingContext()
            if current?.key != desired.key || current?.inventory != desired.inventory {
                groupingReconcileRequested = true
                continue
            }
            if applied == nil {
                groupingRetryKey = desired.key
                groupingRetryCount = min(groupingRetryCount + 1, 6)
                groupingRetryAt = ProcessInfo.processInfo.systemUptime + min(60, pow(2, Double(groupingRetryCount)))
            } else {
                groupingCompletedKey = desired.key
                groupingRetryKey = nil; groupingRetryCount = 0; groupingRetryAt = 0
            }
        }
    }

    /// Called only inside the existing action lane, immediately before any
    /// slice/package or Convenience estimate. Re-read both the session-bound
    /// inventory and freshness after the asynchronous bridge call.
    private func checkGroupingLaneActive() throws {
        try Task.checkCancellation()
        guard !lane.runningWasStopped else { throw StudioActionStopped() }
    }

    private func reconcileGroupingInLane(mode: StudioFilamentMappingMode) async throws {
        try checkGroupingLaneActive()
        guard mode == .convenience else { return }
        if groupingAppliedGeneration != lane.generation {
            if groupingUsedLiveContext {
                groupingNeedsSettingsReload = true
                defer { if groupingNeedsSettingsReload { requestGroupingReconcile() } }
                let cleared = try await command(["command": "machine_filaments", "extruders": [], "mesh": false])
                try checkGroupingLaneActive()
                if Self.jsonBoolean(cleared["changed"]) == true { invalidateSliceArtifacts() }
                try await reloadSettings(stopForGrouping: true)
                groupingNeedsSettingsReload = false
                try checkGroupingLaneActive()
            }
            groupingUsedLiveContext = false
            groupingAppliedGeneration = lane.generation
        }
        guard let device = groupingDevice else {
            if groupingUsedLiveContext { throw StudioProblem.message("Reconnect the printer to refresh its loaded filaments before slicing.") }
            return
        }
        guard let inventory = try? groupingInventory(device) else {
            if groupingUsedLiveContext { throw StudioProblem.message("The printer's loaded filament report is unavailable or out of date. Reconnect or refresh it before slicing.") }
            return // Offline-authored projects retain their existing behavior.
        }
        let payload = StudioNozzleGrouping.machineFilaments(inventory.slots, catalog: catalog)
        let generation = lane.generation
        let pendingRefresh = groupingNeedsSettingsReload
        groupingNeedsSettingsReload = true
        defer { if groupingNeedsSettingsReload { requestGroupingReconcile() } }
        let result = try await command(["command": "machine_filaments", "extruders": payload, "mesh": false])
        // Even a superseded asynchronous response may have committed native
        // context; remember it before the post-command freshness check.
        groupingUsedLiveContext = !payload.isEmpty
        groupingAppliedGeneration = generation
        await groupingPreflightAfterApply?()
        try checkGroupingLaneActive()
        if Self.jsonBoolean(result["changed"]) == true || pendingRefresh {
            try await reloadSettings(stopForGrouping: true)
            try checkGroupingLaneActive()
        }
        groupingNeedsSettingsReload = false
        guard let current = try? groupingInventory(device), current == inventory,
              lane.generation == generation else {
            invalidateSliceArtifacts()
            throw StudioProblem.message("The printer's loaded filaments changed. Slice again after its report settles.")
        }
        // A new receipt/session with identical effective payload does not
        // invalidate a completed artifact. Native revision changes already
        // invalidate when the effective payload actually changes.
        groupingAppliedGeneration = lane.generation
        groupingUsedLiveContext = !payload.isEmpty
    }

    // MARK: - Nozzle grouping (StudioNozzleGrouping*.swift)
    // Quiet, read-only core work: no progress and no status change. It waits
    // its turn in the lane, and any user action stops it, so it never holds
    // up an edit.

    /// The core's grouping estimate for `proposed` on the active plate
    /// (DocumentSession::estimate_routing). Throws CancellationError when a
    /// user action took the core.
    func routingEstimate(for proposed: ProfileSelection) async throws -> [String: Any] {
        do {
            let result = try await lane.run(.estimate, label: "Estimating filament grouping…") {
                let generation = lane.generation
                try checkGroupingLaneActive()
                try await reconcileGroupingInLane(mode: proposed.filamentMapMode)
                try checkGroupingLaneActive()
                guard lane.generation == generation else { throw StudioActionStopped() }
                return try await command(["command": "routing_estimate", "selection": proposed.commandValue, "workers": 2])
            }
            return result["estimate"] as? [String: Any] ?? [:]
        } catch is StudioActionStopped { throw CancellationError() }
    }

    /// Hands Convenience Mode the printer's loaded filaments (session only,
    /// never sent anywhere). Empty clears it. True when it changed, false when
    /// the core already had it, nil when it couldn't be handed over now.
    @discardableResult
    func setMachineFilaments(_ extruders: [[[String: Any]]], validate: (() -> Bool)? = nil) async -> Bool? {
        await updateMachineFilaments(extruders, automaticGrouping: false, validate: validate)
    }

    private func updateMachineFilaments(_ extruders: [[[String: Any]]], automaticGrouping: Bool,
                                        validate: (() -> Bool)?) async -> Bool? {
        guard initialized else { return nil }
        return try? await lane.run(.read, label: "Reading the printer's filaments…") { () -> Bool in
            if let validate, !validate() { throw StudioPrinterSyncError.changed }
            groupingNeedsSettingsReload = true
            let result = try await command(["command": "machine_filaments", "extruders": extruders, "mesh": false],
                                           automaticGrouping: automaticGrouping)
            groupingUsedLiveContext = groupingDevice != nil && !extruders.isEmpty
            groupingAppliedGeneration = lane.generation
            let changed = Self.jsonBoolean(result["changed"]) == true
            if groupingNeedsSettingsReload {
                try await reloadSettings()
                groupingNeedsSettingsReload = false
            }
            return changed
        }
    }

    /// Stops a running or waiting grouping estimate (its sheet closed).
    func stopQuietWork() async { lane.stopEstimates() }

    /// Undoing geometry while a printer reports for the first time must
    /// not mark its settings handled. Compare applied values, never a draft.
    private func reloadHistorySettings() async throws {
        let prior = appliedSelection, colors = appliedColors
        try await reloadSettings()
        if prior != appliedSelection || colors != appliedColors {
            automaticPrinterOrigin = nil
            printerSync.projectChoicesDidChange()
        }
    }

    /// Each tap is one step, in order: three quick taps undo three edits.
    /// The status names the step ("Undid Clone Cube").
    func undo() async {
        var confirmation: String?
        await perform("Undoing…", completionStatus: { confirmation }) {
            guard canUndo else { throw StudioActionConflict(message: "Nothing more to undo.") }
            setStatus("Undoing…")
            let name = undoHistory.undoName
            _ = try await command(["command": "undo"], didSucceed: { self.undoHistory.didUndo() })
            if let name {
                confirmation = "Undid " + name
                setStatus("Undid " + name)
            }
            try await reloadHistorySettings(); try await saveRecovery()
        }
    }

    func redo() async {
        var confirmation: String?
        await perform("Redoing…", completionStatus: { confirmation }) {
            guard canRedo else { throw StudioActionConflict(message: "Nothing more to redo.") }
            setStatus("Redoing…")
            let name = undoHistory.redoName
            _ = try await command(["command": "redo"], didSucceed: { self.undoHistory.didRedo() })
            if let name {
                confirmation = "Redid " + name
                setStatus("Redid " + name)
            }
            try await reloadHistorySettings(); try await saveRecovery()
        }
    }
    /// A draft submission is acknowledged at the native commit boundary,
    /// before any effective-settings publication and before fallible recovery.
    @discardableResult
    func updateSettings(_ draft: StudioSettingsDraft) async -> StudioSettingsUpdateResult {
        guard let submission = draft.prepareSubmission() else {
            return .notApplied(message: draft.sliceBlockMessage ?? "There are no changed settings to apply.")
        }
        return await updateSettings(submission.changedValues, validate: {
            draft.canApply(submission, values: self.effectiveSettings, materialCount: self.selection.filaments.count)
        }, acknowledge: { accepted in
            draft.acknowledge(submission, values: accepted)
        })
    }

    @discardableResult
    func updateSettings(_ values: [String: String]) async -> StudioSettingsUpdateResult {
        await updateSettings(values, validate: nil, acknowledge: nil)
    }

    private func updateSettings(_ values: [String: String], validate: (() -> Bool)?,
                                acknowledge: (([String: String]) -> Void)?) async -> StudioSettingsUpdateResult {
        guard !values.isEmpty else { return .notApplied(message: "There are no changed settings to apply.") }
        var committed = false
        var recoverySaved = false
        await perform("Updating print settings…", resourceScope: .settings) {
            do {
                guard validate?() != false else {
                    throw StudioProblem.message("Print setup changed while these edits were pending. Review or discard the draft before applying it.")
                }
                var request: [String: Any] = ["command": "settings", "values": values]
                let journalsLayerHeight = Self.retainsRecoveryCheckpoint(request)
                if journalsLayerHeight || Self.processSettingsPreserveDisplayGeometry(values, definitions: settingDefinitions) {
                    request["mesh"] = false
                }
                let reply = try await command(request, didSucceed: { [self] in
                    committed = true
                    // This fallback keeps the accepted draft coherent if the
                    // authoritative config refresh is unavailable afterwards.
                    let accepted = effectiveSettings.merging(values, uniquingKeysWith: { _, new in new })
                    acknowledge?(accepted)
                    effectiveSettings = accepted
                    if hasObjects { recoveryPending = true; dirty = true }
                })
                try await reloadSettings()
                // The engine adjusted the edit as desktop does (100% infill → Rectilinear): say so.
                if let adjusted = reply["adjusted"] as? String { notice = adjusted }
                if journalsLayerHeight, let accepted = effectiveSettings["layer_height"] {
                    poseRecoverySettings["layer_height"] = accepted
                    try await saveTranslationRecovery()
                } else { try await saveRecovery() }
                recoverySaved = !recoveryPending
            } catch {
                guard committed else { throw error }
                translationCheckpoint = nil; durableTranslationRevision = nil
                throw StudioProblem.message("Settings applied, but recovery wasn't saved. Save a copy before closing. " + error.localizedDescription)
            }
        }
        if committed { return .committed(recoverySaved: recoverySaved, warning: error) }
        return .notApplied(message: error ?? "The settings could not be applied.")
    }
    /// Puts `keys` back to their preset values (desktop's reset arrow and
    /// "Discard changes to the preset") with one `settings` command, so it is
    /// one undo step. `filament` (0-based) limits filament keys to that
    /// filament; nil resets them on every filament.
    @discardableResult
    func resetToPreset(keys: [String], filament: Int? = nil) async -> StudioSettingsUpdateResult {
        let values = presetDifference.resetSettings(for: keys, filament: filament)
        guard !values.isEmpty else { return .notApplied(message: "These settings already use the preset's values.") }
        return await updateSettings(values)
    }

    /// Desktop's Invalidate cut info: the halves of a cut become ordinary objects.
    func unlinkCut(_ object: StudioObject) async {
        await perform("Unlinking \(object.name)…") {
            _ = try current(object)
            _ = try await command(["command": "invalidate_cut", "object_id": object.id, "mesh": false])
            try await saveRecovery()
        }
    }
    /// Desktop's unit conversions, offered by its rules: convert only parts
    /// not converted yet, restore only when every part was.
    enum UnitConversion: String, CaseIterable, Identifiable {
        case fromInch = "from_inch", toInch = "to_inch", fromMeter = "from_meter", toMeter = "to_meter"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .fromInch: return "Convert from inch"
            case .toInch: return "Restore to inch"
            case .fromMeter: return "Convert from meter"
            case .toMeter: return "Restore to meter"
            }
        }
        func applies(to object: StudioObject) -> Bool {
            let units = object.volumes.map(\.units)
            guard !units.isEmpty else { return false }
            switch self {
            case .fromInch, .fromMeter: return units.allSatisfy(\.isEmpty)
            case .toInch: return units.allSatisfy { $0 == "inch" }
            case .toMeter: return units.allSatisfy { $0 == "meter" }
            }
        }
    }
    func convertUnits(_ object: StudioObject, _ conversion: UnitConversion) async {
        await perform("Converting \(object.name)…") {
            _ = try current(object)
            let reply = try await command(["command": "convert_units", "object_id": object.id, "type": conversion.rawValue, "mesh": true])
            if let id = (reply["converted"] as? [String: Any])?["object_id"] as? String { selectObject(id) }
            try await saveRecovery()
        }
    }

    /// Desktop shows Flush options for an object whose plate prints with more
    /// than one filament (PartPlate::get_extruders).
    func plateUsesSeveralFilaments(for object: StudioObject) -> Bool {
        let plate = plateLayout.plate(containing: object.id) ?? plateLayout.activePlate
        let members = Set(plate.members.map(\.objectID))
        var used = Set<Int>()
        for item in objects where members.contains(item.id) {
            used.insert(item.filament)
            used.formUnion(item.partFilaments.filter { $0 > 0 })
        }
        return used.count > 1
    }
    /// A setting that is on: the object's own value, else the project's.
    func objectSettingIsOn(_ key: String, for object: StudioObject) -> Bool {
        let value = object.ownSettings[key] ?? effectiveSettings[key] ?? "0"
        return value == "1" || value == "true"
    }
    /// Desktop's Copy / Paste Process Settings (object list menu): an
    /// object's own settings, pasted onto another as one undo step.
    @Published private(set) var settingsClipboard: [String: String] = [:]
    func copySettings(of object: StudioObject) {
        settingsClipboard = object.ownSettings
        notice = "Copied \(object.ownSettings.count == 1 ? "1 setting" : "\(object.ownSettings.count) settings") of \(object.name)."
    }
    func pasteSettings(into object: StudioObject) async {
        guard !settingsClipboard.isEmpty else { return }
        await setObjectSettings(object, set: settingsClipboard)
    }

    /// Changes an object's own settings (desktop object list "Settings") in
    /// one undo step: `set` adds or replaces serialized values, `remove` goes
    /// back to Global for those keys. The filament is not a setting here
    /// (`setFilament(_:for:)`). Returns whether the core accepted the change.
    @discardableResult
    func setObjectSettings(_ object: StudioObject, volume: StudioVolume? = nil, range: StudioLayerRange? = nil,
                           others: [StudioObject] = [],
                           set values: [String: String] = [:], remove keys: [String] = [], expectedGeneration: Int? = nil,
                           draftTokens: [String: UUID]? = nil, validate: (() -> Bool)? = nil) async -> Bool {
        guard !values.isEmpty || !keys.isEmpty else { return false }
        let draftTarget = StudioOwnSettingsTarget(object: object, volume: volume, range: range, others: others)
        // Capture at the reset request, so values typed during its wait survive.
        let erasedDrafts = keys.compactMap { key -> (String, UUID)? in
            let id = draftTarget.id + "/" + key
            guard let token = ownSettingsEdits[id]?.token else { return nil }
            return (id, token)
        }
        var applied = false
        let owner = range != nil ? "the height range" : volume?.name ?? object.name
        await perform("Updating \(owner)'s settings…") {
            if let expectedGeneration, expectedGeneration != lane.generation {
                throw StudioActionConflict(message: "The project changed before its object settings could be applied.")
            }
            guard validate?() != false else { throw StudioActionConflict(message: "The object's settings changed before reset. Review its current values and try again.") }
            // Recheck inside the serial lane: a queued reset/deletion may have
            // canceled this submission after its snapshot was captured.
            let currentValues = values.filter { key, _ in
                guard let draftTokens else { return true }
                guard let token = draftTokens[key] else { return false }
                return ownSettingsEdits[draftTarget.id + "/" + key]?.token == token
            }
            if currentValues.isEmpty && keys.isEmpty { applied = true; return }
            _ = try current(object)
            var target: [String: Any] = ["object_id": object.id]
            if let volume { target["volume_id"] = volume.id }
            if let range { target["range"] = [range.from, range.to] }
            guard others.count < Self.ownSettingsTargetLimit else {
                throw StudioProblem.message("Select up to \(Self.ownSettingsTargetLimit) objects to change their settings together.")
            }
            for other in others { _ = try current(other) }
            let result = try await command(["command": "model_settings", "targets": [target] + others.map { ["object_id": $0.id] as [String: Any] },
                                            "set": currentValues, "erase": keys, "mesh": false], didSucceed: {
                // Erase was accepted even if later snapshot/recovery publication fails.
                for (id, token) in erasedDrafts where self.ownSettingsEdits[id]?.token == token {
                    self.ownSettingsEdits[id] = nil
                }
            })
            applied = true
            if let adjusted = result["adjusted"] as? String { notice = adjusted }
            if Self.jsonBoolean(result["changed"]) != false { try await saveRecovery() }
        }
        return applied
    }

    /// Slices the active plate (desktop "Slice plate"). It also builds the
    /// verified print package, so Print and export reuse this slice instead of
    /// slicing the same plate again. Path conflicts don't stop the preview;
    /// they are asked about before that package is printed or exported.
    func refreshLiveSlice(_ requestedRevision: UInt64) async {
        // The editor has already settled the draft. Give queued edits a
        // brief chance to supersede this revision before starting native work.
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        guard liveSliceRequest == requestedRevision else { return }
        await slice(liveRevision: requestedRevision)
        if !Task.isCancelled, liveSliceRequest == requestedRevision {
            sliceProblem = StudioSliceProblem(plate: plateLayout.active, revision: requestedRevision,
                                             project: historyProjectID, reason: error ?? "The preview couldn’t update.")
        }
    }

    func retryLiveSlice() {
        guard hasStaleLivePreview, !slicing else { return }
        sliceProblem = nil
    }

    func slice(liveRevision: UInt64? = nil) async {
        let startedAt = Date()
        if let liveRevision {
            guard !Task.isCancelled, liveSliceRequest == liveRevision else { return }
        } else {
            guard canSlice, await applyPendingSettings(), canSlice else { return }
        }
        let plate = plateLayout.active
        await perform(plateLayout.count > 1 ? "Preparing to slice plate \(plate + 1)…" : "Preparing to slice…", kind: .slice) {
            if let liveRevision {
                guard !Task.isCancelled, liveSliceRequest == liveRevision, plateLayout.active == plate else {
                    throw StudioActionStopped()
                }
            }
            let presentationOwner = beginPreviewLoad()
            if sliceProblem != nil { sliceProblem = nil }
            // Asked twice (a tap and Preview's automatic slice): the result is
            // already current, so show it instead of slicing again.
            if let cached = plateCache[plate], cached.revision == revision {
                if slicedPlate != plate || sliceRevision != revision || preview == nil {
                    try await adopt(cached, owner: presentationOwner, allowPreviewJoin: true)
                }
                return
            }
            guard hasObjects, let chosen = plateLayout.plate(plate), plateLayout.count == 1 || !chosen.isEmpty else {
                throw StudioActionConflict(message: "Plate \(plate + 1) has nothing to slice now.")
            }
            let token = beginSliceOperation(package: false, startedAt: startedAt)
            if hasStaleLivePreview { liveSliceOperation = token }
            defer { finishSliceOperation(token) }
            let expected = revision
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            let resourceCapture = StudioSliceResourceSampler.shared.begin(scope: .slicePlate)
            var resourceOutcome: StudioSliceResourceSampler.Outcome = .failed
            defer {
                StudioSliceResourceSampler.shared.finish(resourceCapture,
                    outcome: Task.isCancelled || sliceOperation != token ? .cancelled : resourceOutcome)
            }
            #endif
            do {
                // UI tests only: hold a slice open for 4 s so a test can see it
                // run and stop it; Stop and edits end the wait at once.
                if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SLOW_SLICE"] == "1" {
                    for _ in 0..<40 {
                        try await Task.sleep(nanoseconds: 100_000_000)
                        try checkSliceOperation(token, revision: expected)
                    }
                }
                let staged = try await prepareSlice(package: true, token: token, expectedRevision: expected, plate: plate,
                                                    acceptConflicts: true, allowPreviewOnly: true)
                try checkSliceOperation(token, revision: staged.revision)
                try checkPreviewProject(presentationOwner)
                if let liveRevision, liveSliceRequest != liveRevision { throw StudioActionStopped() }
                remember(staged)
                recordSliceSuccess(token)
                if staged.plate == presentationOwner.activePlate, previewPresentationIsCurrent(presentationOwner) {
                    adopt(staged)
                }
                let time = Duration.seconds(staged.summary.estimatedSeconds).formatted(.units(allowed: [.hours, .minutes], width: .wide))
                StudioAnnouncer.shared.announce("Slicing finished: \(time), \(staged.summary.layers) layers")
                #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                resourceOutcome = .succeeded
                #endif
            } catch {
                #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                if error is CancellationError { resourceOutcome = .cancelled }
                #endif
                // Preview's card says why the plate has no layers. A slice an
                // edit replaced is simply out of date: nothing to say then.
                if !sliceStoppedForEdit && !Task.isCancelled && !(error is StudioActionStopped) {
                    sliceProblem = StudioSliceProblem(plate: plate, revision: expected, project: presentationOwner.project,
                                                      reason: error is CancellationError ? nil : error.localizedDescription)
                }
                throw error
            }
        }
    }

    /// Desktop applies a Process edit straight away. Slice, Print and export
    /// first apply a clean pending draft; a draft with errors stops them with
    /// the reason. Returns false when the action must not go ahead.
    @discardableResult
    func applyPendingSettings() async -> Bool {
        let generation = lane.generation
        guard await applyPendingOwnSettings(), !hasPendingOwnSettings, generation == lane.generation else { return false }
        guard let draft = settingsDraft, draft.hasChanges else { return true }
        if let blocked = draft.sliceBlockMessage { error = blocked; status = "Needs attention"; return false }
        let result = await updateSettings(draft)
        guard result.didCommit else { return false }
        guard !draft.hasChanges, !hasPendingOwnSettings, generation == lane.generation else {
            error = "Settings changed while saving. Apply the remaining edits before continuing."
            status = "Needs attention"
            return false
        }
        return true
    }

    /// Prepare the same verified archive used by Files export without opening a
    /// file picker. The controller stages and verifies its own immutable copy.
    /// `plate` is 0-based (nil = the active plate); the package's G-code is
    /// Metadata/plate_<plate + 1>.gcode, the plate the printer is told to print.
    func prepareControllerPackage(plate: Int? = nil, confirmedConflict: StudioPackageConflict? = nil) async -> StudioPrintPackage? {
        let startedAt = Date()
        guard canExportSlicedPackage, await applyPendingSettings(), canExportSlicedPackage else { return nil }
        let target = plate ?? plateLayout.active
        guard let chosen = plateLayout.plate(target), plateLayout.count == 1 || !chosen.isEmpty else {
            error = "Plate \(target + 1) has no objects to print."; return nil
        }
        var prepared: StudioPrintPackage?
        await perform(plateLayout.count > 1 ? "Preparing plate \(target + 1) print file…" : "Preparing print file…", kind: .slice) {
            let acceptConflicts = try acceptPackageConflict(confirmedConflict, plate: target, purpose: .print)
            let expected = revision
            let presentationOwner = target == plateLayout.active ? beginPreviewLoad() : previewLoadOwner()
            let token = beginSliceOperation(package: true, startedAt: startedAt)
            defer { finishSliceOperation(token) }
            if let reusable = try reusablePackageSlice(plate: target, revision: expected, acceptConflicts: acceptConflicts, purpose: .print),
               let current = reusable.package {
                // Same revision and settings as the slice already made: no second slice.
                try checkSliceOperation(token, revision: expected)
                try checkPreviewProject(presentationOwner)
                if target == presentationOwner.activePlate, previewLoadIsCurrent(presentationOwner),
                   slicedPlate != target || printPackage != current || preview == nil {
                    try await adopt(reusable, owner: presentationOwner)
                }
                prepared = current
            } else {
                let generated = try await preparePackageSlice(token: token, expectedRevision: expected, plate: target,
                                                              acceptConflicts: acceptConflicts, purpose: .print)
                guard let package = generated.package else { throw StudioPrintPackageError.invalidReceipt }
                try checkSliceOperation(token, revision: expected)
                try checkPreviewProject(presentationOwner)
                remember(generated)
                recordSliceSuccess(token)
                adoptIfCurrent(generated, owner: presentationOwner)
                prepared = package
            }
        }
        guard !Task.isCancelled, let prepared, verifiedPackageRouting(prepared, plate: target) != nil else { return nil }
        return prepared
    }

    struct OfflineExportReview {
        enum File { case gcode(StudioExport), package(StudioPackageExportRequest) }
        let file: File
        let revision: UInt64
        let projectID: UUID?
    }
    @Published private(set) var offlineExportReview: OfflineExportReview?
    nonisolated static let offlineToolWarning = "This file selects additional tools. A stock Neptune 3 printer has one tool. Use a compatible material-change setup before printing."

    nonisolated static func requiresOfflineToolReview(report: [String: Any], settings: [String: String]) -> Bool {
        guard report["printer_vendor"] as? String == "Elegoo", jsonBoolean(report["is_bbl_printer"]) == false,
              settings["single_extruder_multi_material"] == "0",
              let tools = report["extrusion_tools"] as? [NSNumber],
              tools.contains(where: { exactRevision($0).map { $0 > 0 } ?? false }) else { return false }
        // The pinned Marlin writer emits T<material> when an extruded material
        // has a nonzero index. Look for a declared swap before warning.
        let toolChange = settings["change_filament_gcode"] ?? ""
        guard toolChange.split(whereSeparator: \.isNewline).allSatisfy({
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.isEmpty || line.hasPrefix(";")
        }) else { return false }
        return true
    }

    private func presentOfflineExport(_ file: OfflineExportReview.File, needsReview: Bool) {
        if needsReview {
            offlineExportReview = OfflineExportReview(file: file, revision: revision, projectID: historyProjectID)
        } else {
            showSlicedFileExport(file)
        }
    }

    private func showSlicedFileExport(_ file: OfflineExportReview.File) {
        switch file {
        case .gcode(let export): exportItem = export; showExporter = true
        case .package(let request): packageExportRequest = request
        }
    }

    func finishOfflineExportReview(export: Bool) {
        guard let review = offlineExportReview else { return }
        offlineExportReview = nil
        if export && review.revision == revision && review.projectID == historyProjectID && !previewHasPendingEdits {
            showSlicedFileExport(review.file)
        } else if case .package(let request) = review.file {
            packageExportStartedAt = nil
            // The staged export copy lives in its own temporary directory.
            try? FileManager.default.removeItem(at: request.url.deletingLastPathComponent())
        } else { gcodeExportStartedAt = nil }
    }

    func prepareSlicedPackageExport(plate: Int? = nil, confirmedConflict: StudioPackageConflict? = nil) async {
        let startedAt = Date()
        guard canExportSlicedPackage, await applyPendingSettings(), canExportSlicedPackage else { return }
        let target = plate ?? plateLayout.active
        guard plateLayout.nonEmptyPlates.contains(where: { $0.index == target }) else { return }
        await perform("Preparing sliced 3MF…", kind: .slice) {
            let acceptConflicts = try acceptPackageConflict(confirmedConflict, plate: target, purpose: .export)
            let expected = revision
            let token = beginSliceOperation(package: true, startedAt: startedAt)
            defer { finishSliceOperation(token) }
            var staged: StudioPreparedSlice?
            var reused: StudioCachedPlateSlice?
            let previewOwner = beginPreviewLoad()
            let package: StudioPrintPackage
            if let reusable = try reusablePackageSlice(plate: target, revision: expected, acceptConflicts: acceptConflicts, purpose: .export),
               let current = reusable.package {
                package = current
                if slicedPlate != target || printPackage != current || preview == nil { reused = reusable }
            } else {
                let generated = try await preparePackageSlice(token: token, expectedRevision: expected, plate: target,
                                                              acceptConflicts: acceptConflicts, purpose: .export)
                guard let generatedPackage = generated.package else { throw StudioPrintPackageError.invalidReceipt }
                staged = generated; package = generatedPackage
            }
            try checkSliceOperation(token, revision: expected)
            recordSliceSuccess(token)
            let exports = root.appendingPathComponent("PackageExports", isDirectory: true)
            let filename = StudioPackageExportRequest.filename(for: exportName(plate: target))
            let isX2D = catalog.printers.first { $0.name == selection.printer }?.printerModel == "Bambu Lab X2D"
            let completed = staged?.routing ?? plateCache[target]?.routing
            let hotends = isX2D ? Set(completed?.materials.flatMap { $0.nozzles.map(\.extruder) } ?? []).sorted() : []
            let x2dAMS = isX2D && StudioNozzleGrouping.directX2DAMS(effectiveSettings)
                ? StudioNozzleGrouping.X2DUSBAMS(serialized: effectiveSettings["extruder_ams_count"]) : nil
            let request = try await Task.detached(priority: .userInitiated) {
                let copy = try package.prepareExport(in: exports, filename: filename)
                guard isX2D else { return StudioPackageExportRequest(url: copy) }
                do { return try StudioPackageExportRequest(url: copy, x2dPlate: target + 1, hotends: hotends, ams: x2dAMS) }
                catch {
                    try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
                    throw error
                }
            }.value
            do { try checkSliceOperation(token, revision: expected) }
            catch {
                // This is only the new presentation copy, never a committed core
                // artifact. Cancellation cannot remove the completed slice.
                try? await Task.detached { try FileManager.default.removeItem(at: request.url.deletingLastPathComponent()) }.value
                throw error
            }
            do {
                try checkPreviewProject(previewOwner)
                if let reused, target == previewOwner.activePlate, previewLoadIsCurrent(previewOwner) {
                    try await adopt(reused, owner: previewOwner)
                }
            }
            catch {
                try? await Task.detached { try FileManager.default.removeItem(at: request.url.deletingLastPathComponent()) }.value
                throw error
            }
            if let staged { remember(staged); adoptIfCurrent(staged, owner: previewOwner) }
            let sliceWarnings = staged?.warnings ?? plateCache[target]?.warnings ?? []
            packageExportStartedAt = startedAt
            presentOfflineExport(.package(request),
                                 needsReview: sliceWarnings.contains(Self.offlineToolWarning))
        }
    }

    func prepareAllPlatesSlicedPackageExport(confirmedConflict: StudioPackageConflict? = nil) async {
        let startedAt = Date()
        guard canExportAllPlatesSlicedPackage, await applyPendingSettings(), canExportAllPlatesSlicedPackage else { return }
        await perform("Preparing all-plate sliced 3MF…", kind: .slice) {
            let acceptConflicts = try acceptPackageConflict(confirmedConflict, plate: -1, purpose: .exportAll)
            let expected = revision, plateCount = plateLayout.count
            let slicedPlates = plateLayout.nonEmptyPlates.map(\.index)
            let token = beginSliceOperation(package: true, startedAt: startedAt)
            defer { finishSliceOperation(token) }
            let output = root.appendingPathComponent("Slices/\(UUID().uuidString)", isDirectory: true)
            let result: [String: Any]
            do {
                let retirementProject = historyProjectID
                let retirement = try await retirePreviewResourcesForSlice()
                defer { previewResourceRetirement.release(retirement) }
                try checkSliceOperation(token, revision: expected)
                guard historyProjectID == retirementProject else { throw CancellationError() }
                result = try await command(["command": "slice_all_package", "expected_revision": expected,
                                            "output_directory": output.path, "workers": Self.sliceWorkers(),
                                            "accept_conflicts": acceptConflicts, "mesh": false])
                packageConflict = nil
            } catch let conflict as StudioPackageConflictRequired {
                // The core collects every plate's conflict before this prompt.
                packageConflict = StudioPackageConflict(message: conflict.message, plate: -1, revision: expected, purpose: .exportAll)
                throw conflict
            }
            try checkSliceOperation(token, revision: expected)
            guard Self.exactRevision(result["revision"]) == expected,
                  let path = result["collection_path"] as? String,
                  let receipt = result["collection_receipt"] as? [String: Any],
                  let report = result["report"] as? [String: Any],
                  Self.jsonBoolean(report["success"]) == true, Self.exactRevision(report["revision"]) == expected,
                  let reportReceipt = report["collection"] as? [String: Any],
                  let commit = result["source_commit"] as? String else { throw StudioPrintPackageError.invalidReceipt }
            _ = try Self.sliceArtifact(path, in: output)
            let collection = try StudioSlicedPlateCollection(path: path, receipt: receipt, expectedRevision: expected,
                sourceCommit: commit, expectedPlateCount: plateCount, expectedSlicedPlates: slicedPlates)
            guard collection == (try StudioSlicedPlateCollection(path: path, receipt: reportReceipt, expectedRevision: expected,
                sourceCommit: commit, expectedPlateCount: plateCount, expectedSlicedPlates: slicedPlates)) else {
                throw StudioPrintPackageError.invalidReceipt
            }
            let exports = root.appendingPathComponent("PackageExports", isDirectory: true)
            let filename = StudioPackageExportRequest.filename(for: title + " — All plates")
            let copy = try await Task.detached(priority: .userInitiated) {
                try collection.prepareExport(in: exports, filename: filename)
            }.value
            do { try checkSliceOperation(token, revision: expected) }
            catch {
                try? await Task.detached { try FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }.value
                throw error
            }
            if sliceStartedAt != nil, sliceOperation == token, Self.jsonBoolean(result["reused"]) != true {
                recordSliceSuccess(token)
            }
            // Preserve the selected plate, its preview and its printable cache.
            // A collection goes only to Files and never becomes printPackage.
            let plateReports = report["plates"] as? [[String: Any]] ?? []
            packageExportStartedAt = startedAt
            presentOfflineExport(.package(StudioPackageExportRequest(url: copy)), needsReview: plateReports.contains {
                Self.requiresOfflineToolReview(report: $0, settings: effectiveSettings)
            })
        }
    }

    func packageExportCompleted(requestID: UUID, destination: URL?) {
        guard packageExportRequest?.id == requestID else { return }
        packageExportRequest = nil
        if destination != nil, let packageExportStartedAt {
            recordUsage(.usbExport, packageExportStartedAt)
        }
        packageExportStartedAt = nil
        status = destination == nil ? "Sliced 3MF export canceled" : "Sliced 3MF exported to Files"
    }
    func packagePickerPresented(requestID: UUID) {
        if packageExportRequest?.id == requestID { packagePickerPresentedID = requestID }
    }
    func packagePickerDismissed(requestID: UUID) {
        packageExportCompleted(requestID: requestID, destination: nil)
        if packagePickerPresentedID == requestID { packagePickerPresentedID = nil }
    }

    private func recordSliceSuccess(_ token: UUID) {
        guard usageSliceOperation == token, sliceOperation == token, let sliceStartedAt else { return }
        usageSliceOperation = nil
        recordUsage(.sliceSuccess, sliceStartedAt)
    }
    private func beginSliceOperation(package: Bool, startedAt: Date) -> UUID {
        let token = UUID(); sliceOperation = token; sliceStartedAt = startedAt
        slicing = true; preparingPackage = package
        // Ask iPadOS for time to finish if Studio goes to the background.
        holdBackgroundTime()
        FileManager.default.createFile(atPath: interruptedSliceMarker.path, contents: Data())
        return token
    }
    private func finishSliceOperation(_ token: UUID) {
        if usageSliceOperation == token { usageSliceOperation = nil }
        if sliceOperation == token { sliceOperation = nil; sliceStartedAt = nil }
        if liveSliceOperation == token { liveSliceOperation = nil }
        try? FileManager.default.removeItem(at: interruptedSliceMarker)
    }
    private func checkSliceOperation(_ token: UUID, revision expected: UInt64) throws {
        try Task.checkCancellation()
        guard sliceOperation == token else { throw CancellationError() }
        guard revision == expected else { throw StudioProblem.message("The project changed since slicing. Slice again.") }
    }

    /// The Companion and calibration paths stop on collisions and show their
    /// own reason. Direct Print presents the confirmation from packageConflict.
    func packagePreparationFailure(for plate: Int) -> String? {
        if let error { return error }
        guard let conflict = packageConflict, conflict.purpose == .print,
              conflict.plate == plate, conflict.revision == revision else { return nil }
        return conflict.message
    }

    /// Approval is tied to the plate and revision shown in the warning, after
    /// saving pending settings and after the action takes its turn in the lane.
    private func acceptPackageConflict(_ conflict: StudioPackageConflict?, plate: Int, purpose: StudioPackageConflict.Purpose) throws -> Bool {
        guard let conflict else { return false }
        let isSelectedPlate = purpose != .export || plate == plateLayout.active
        guard conflict.purpose == purpose, conflict.plate == plate, conflict.revision == revision, isSelectedPlate else {
            throw StudioProblem.message("The plate or settings changed. Try again to review the current toolpath warnings.")
        }
        return true
    }

    /// A package slice that stops at path conflicts records them for the
    /// owner's confirmation (desktop's serious "Conflicts of gcode paths").
    private func preparePackageSlice(token: UUID, expectedRevision: UInt64, plate: Int, acceptConflicts: Bool,
                                     purpose: StudioPackageConflict.Purpose) async throws -> StudioPreparedSlice {
        do {
            let generated = try await prepareSlice(package: true, token: token, expectedRevision: expectedRevision, plate: plate,
                                                   acceptConflicts: acceptConflicts)
            packageConflict = nil
            return generated
        } catch let conflict as StudioPackageConflictRequired {
            packageConflict = StudioPackageConflict(message: conflict.message, plate: plate, revision: expectedRevision, purpose: purpose)
            throw conflict
        }
    }
    private func remember(_ staged: StudioPreparedSlice) {
        plateCache[staged.plate] = StudioCachedPlateSlice(staged); plateSummaries[staged.plate] = staged.summary
    }
    /// A package already made for this plate at this exact revision (settings
    /// edits and every other change make a new revision). Its path conflicts
    /// still need the owner's confirmation, like a fresh package slice.
    private func reusablePackageSlice(plate: Int, revision expected: UInt64, acceptConflicts: Bool,
                                      purpose: StudioPackageConflict.Purpose) throws -> StudioCachedPlateSlice? {
        guard let cached = plateCache[plate], cached.revision == expected, cached.package?.revision == expected,
              let url = cached.package?.url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        if let conflict = cached.conflict, !acceptConflicts {
            let message = StudioEngineMessage.toolpathConflict(conflict)
            packageConflict = StudioPackageConflict(message: message, plate: plate, revision: expected, purpose: purpose)
            throw StudioPackageConflictRequired(message: message)
        }
        packageConflict = nil
        return cached
    }
    /// Shows no result (Preview's "No current toolpath") but keeps every
    /// plate's result from this revision for switching back.
    private func clearShownSlice() {
        if let operation = liveSliceOperation, sliceOperation == operation {
            sliceOperation = nil; slicePreparationTask?.cancel(); bridge.cancel()
        }
        if liveSliceRevision != nil { liveSliceRevision = nil }
        liveSlicePreviousPreviewID = nil
        gcodeViewer = nil; projectPreviewBeforeGcode = nil
        if preview != nil { preview = nil }
        shownPreparedSlice = nil
        if summary != nil { summary = nil }
        if completedRouting != nil { completedRouting = nil }
        gcodeURL = nil; sliceRevision = nil
        if printPackage != nil { printPackage = nil }
        if slicedPlate != nil { slicedPlate = nil }
        if !warnings.isEmpty { warnings = [] }
    }

    private func retirePreviewResourcesForSlice() async throws -> UUID {
        let retirement = try await previewResourceRetirement.acquire()
        // The stream can still own a large GPU preload when a renderer has
        // not taken it. Keep the disk-backed picture available through reslice.
        await preview?.stream?.discardPreloadedResident()
        return retirement
    }

    private func prepareSlice(package: Bool, token: UUID, expectedRevision: UInt64, plate: Int,
                              acceptConflicts: Bool = false, allowPreviewOnly: Bool = false) async throws -> StudioPreparedSlice {
        let retirementProject = historyProjectID
        let retirement = try await retirePreviewResourcesForSlice()
        defer { previewResourceRetirement.release(retirement) }
        try checkSliceOperation(token, revision: expectedRevision)
        guard historyProjectID == retirementProject else { throw CancellationError() }
        let output = root.appendingPathComponent("Slices/\(UUID().uuidString)", isDirectory: true)
        var request: [String: Any] = ["command": package ? "slice_package" : "slice", "expected_revision": expectedRevision,
                                      "plate": plate, "output_directory": output.path, "workers": Self.sliceWorkers(), "binary_overview": true, "mesh": false]
        if package {
            request["accept_conflicts"] = acceptConflicts
            if allowPreviewOnly { request["allow_preview_only_on_package_failure"] = true }
        }
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        let commandStarted = CACurrentMediaTime()
        #endif
        let result: [String: Any]
        if let cached = plateCache[plate], cached.revision == expectedRevision, cached.projectID == historyProjectID,
           let identity = cached.sliceIdentity {
            var refresh: [String: Any] = ["command": "slice_revalidate", "token": identity.token,
                "plate": plate, "expected_revision": expectedRevision, "output_directory": output.path,
                "package": package, "mesh": false, "accept_conflicts": acceptConflicts]
            if allowPreviewOnly { refresh["allow_preview_only_on_package_failure"] = true }
            let candidate = try await command(refresh)
            try checkSliceOperation(token, revision: expectedRevision)
            if Self.jsonBoolean(candidate["reused"]) == true {
                guard candidate["slice_input_id"] as? String == identity.inputID else {
                    throw StudioProblem.message("This plate changed since its last slice. Slice again.")
                }
                result = candidate
            } else if StudioPlateSliceIdentity.safeCacheMiss(candidate, expectedRevision: expectedRevision, plate: plate) {
                result = try await command(request)
            } else { throw StudioProblem.message("The earlier slice of this plate can't be reused. Slice again.") }
        } else { result = try await command(request) }
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        StudioSliceResourceSampler.shared.note(.coreCommand, seconds: CACurrentMediaTime() - commandStarted)
        #endif
        try checkSliceOperation(token, revision: expectedRevision)
        guard (result["plate"] as? NSNumber)?.intValue == plate else {
            throw StudioProblem.message("The completed slice belongs to another plate.")
        }
        if allowPreviewOnly, let report = result["report"] as? [String: Any], Self.jsonBoolean(report["preview_only"]) == true {
            guard package, let message = report["package_error"] as? String, !message.isEmpty,
                  result["package_path"] == nil, result["package_receipt"] == nil,
                  report["package"] == nil, report["package_manifest_path"] == nil else { throw StudioPrintPackageError.invalidReceipt }
            return try await preparedSlice(from: result, output: output, package: false, sourceCommit: result["source_commit"] as? String,
                                           token: token, expectedRevision: expectedRevision, plate: plate)
        }
        return try await preparedSlice(from: result, output: output, package: package, sourceCommit: result["source_commit"] as? String,
                                       token: token, expectedRevision: expectedRevision, plate: plate)
    }

    /// Verifies one completed plate result (a slice response or one Slice-all entry).
    private func preparedSlice(from result: [String: Any], output: URL, package: Bool, sourceCommit: String?,
                               token: UUID, expectedRevision: UInt64, plate: Int) async throws -> StudioPreparedSlice {
        guard Self.jsonBoolean(result["success"]) == true else {
            if let invalid = Self.invalidSettingsMessage(result, title: { self.settingTitle($0) }) {
                throw StudioProblem.message(StudioEngineMessage.onPlate(plate, invalid))
            }
            throw StudioProblem.message(StudioEngineMessage.onPlate(plate, StudioEngineMessage.plain(result["error"] as? String ?? "The slice failed.")))
        }
        guard Self.exactRevision(result["revision"]) == expectedRevision,
              let previewPath = result["preview_path"] as? String, let gcodePath = result["gcode_path"] as? String,
              let report = result["report"] as? [String: Any], Self.exactRevision(report["revision"]) == expectedRevision,
              Self.exactRevision(report["schema_version"]) == 1, Self.jsonBoolean(report["success"]) == true,
              let routes = report["routing"] as? [String: Any],
              let estimate = report["estimated_seconds"] as? NSNumber, CFGetTypeID(estimate) != CFBooleanGetTypeID(),
              estimate.doubleValue.isFinite, estimate.doubleValue >= 0,
              let rawTools = report["extrusion_tools"] as? [Any], !rawTools.isEmpty,
              rawTools.allSatisfy({ Self.exactRevision($0).map { $0 <= 255 } ?? false }) else {
            throw StudioProblem.message("Slice again.")
        }
        if let reported = (report["plate"] as? [String: Any])?["index"] as? NSNumber, reported.intValue != plate {
            throw StudioProblem.message("The completed slice report belongs to another plate.")
        }
        let tools = rawTools.compactMap { Self.exactRevision($0) }
        guard Set(tools).count == tools.count else { throw StudioProblem.message("The slice came back with a filament listed twice. Slice again.") }
        let previewURL = try Self.sliceArtifact(previewPath, in: output)
        let gcode = try Self.sliceArtifact(gcodePath, in: output)
        let verifiedRouting = try StudioCompletedRouting(routes)
        var verifiedPackage: StudioPrintPackage?
        if package {
            guard let path = result["package_path"] as? String,
                  let receipt = result["package_receipt"] as? [String: Any],
                  let reportReceipt = report["package"] as? [String: Any],
                  let commit = sourceCommit else { throw StudioPrintPackageError.invalidReceipt }
            _ = try Self.sliceArtifact(path, in: output)
            // The printer is told Metadata/plate_<N>.gcode; it must be this plate's.
            guard (receipt["plate_number"] as? NSNumber)?.intValue == plate + 1,
                  receipt["gcode_member"] as? String == "Metadata/plate_\(plate + 1).gcode" else { throw StudioPrintPackageError.invalidReceipt }
            let artifact = try StudioPrintPackage(path: path, receipt: receipt, expectedRevision: expectedRevision, sourceCommit: commit)
            guard artifact == (try StudioPrintPackage(path: path, receipt: reportReceipt, expectedRevision: expectedRevision, sourceCommit: commit)) else {
                throw StudioPrintPackageError.invalidReceipt
            }
            verifiedPackage = artifact
        }
        let identity = StudioPlateSliceIdentity(response: result, report: report, expectedRevision: expectedRevision)
        if StudioPlateSliceIdentity.hasIdentityFields(result) || StudioPlateSliceIdentity.hasIdentityFields(report) {
            guard identity != nil else { throw StudioProblem.message("The earlier slice of this plate can't be reused. Slice again.") }
        }
        if Self.jsonBoolean(result["reused"]) == true, identity == nil {
            throw StudioProblem.message("The earlier slice of this plate can't be reused. Slice again.")
        }
        let artifactRevision = identity?.artifactRevision ?? expectedRevision
        let expectedGcodeHash = verifiedPackage?.gcodeSHA256
        if sliceOperation == token {
            if let range = sliceProgressRange {
                progress = range.offset + range.span * 0.97; status = range.prefix + "Loading preview…"
            } else { progress = 0.97; status = "Loading preview…" }
            activityProgress.set(line: status)
        }
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        var stepStarted = CACurrentMediaTime()
        #endif
        let loaded = try await sliceOutputLoader(previewURL, artifactRevision)
        try checkSliceOperation(token, revision: expectedRevision)
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        StudioSliceResourceSampler.shared.note(.previewLoad, seconds: CACurrentMediaTime() - stepStarted)
        stepStarted = CACurrentMediaTime()
        #endif
        try await Task.detached(priority: .userInitiated) { try Self.verifyGcode(gcode, expectedHash: expectedGcodeHash) }.value
        try checkSliceOperation(token, revision: expectedRevision)
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        StudioSliceResourceSampler.shared.note(.gcodeVerify, seconds: CACurrentMediaTime() - stepStarted)
        stepStarted = CACurrentMediaTime()
        #endif
        let detailURL = previewURL.deletingLastPathComponent().appendingPathComponent("preview-layers.zip")
        // Simulator-only QA: genuinely reduce a real sliced overview, preserving its
        // full layer archive. Exercises simplified/detail UI without a huge model.
        var reduceOverviewForUITest = false
        #if targetEnvironment(simulator)
        let testEnvironment = ProcessInfo.processInfo.environment
        reduceOverviewForUITest = testEnvironment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil
            && testEnvironment["STUDIO_UI_TEST_PREVIEW_SAMPLED"] == "1"
        #endif
        let reduceOverview = reduceOverviewForUITest
        // Only the plate about to be shown gets its GPU copy during preparation.
        let preload = plate == plateLayout.active
        let worker = Task { try await StudioPreviewPreparation.prepare(loaded, detail: detailURL, reduceForUITest: reduceOverview, preloadGPU: preload) }
        slicePreparationTask = worker
        defer { slicePreparationTask = nil }
        let preparedPreview = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        StudioSliceResourceSampler.shared.note(.previewPrepare, seconds: CACurrentMediaTime() - stepStarted)
        #endif
        try checkSliceOperation(token, revision: expectedRevision)
        guard preparedPreview.isPrepared else { throw CancellationError() }
        let rawWarnings = (report["warnings"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String }
        let conflict = report["conflict"] as? [String: Any]
        let names = Dictionary(objects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let members = plateLayout.plate(plate)?.members ?? []
        var warnings: [String] = []
        var warningTargets: [String: StudioPreviewWarningTarget] = [:]
        var ambiguousMessages: Set<String> = []
        if Self.requiresOfflineToolReview(report: report, settings: effectiveSettings) {
            warnings.append(Self.offlineToolWarning)
        }
        for raw in rawWarnings {
            // The combined empty-layer warning lists the owner after each range group.
            let multipleOwners = raw.split(whereSeparator: \.isNewline).lazy.filter { $0.hasPrefix("Object: ") }.prefix(2).count == 2
            let message = multipleOwners ? raw : StudioEngineMessage.sliceWarning(raw)
            warnings.append(message)
            guard !ambiguousMessages.contains(message), let target = StudioPreviewWarningTarget.decode(
                raw.trimmingCharacters(in: .whitespacesAndNewlines), conflict: conflict, layerHeights: loaded.layerHeights,
                membersNamed: { name in members.filter { names[$0.objectID] == name } }),
                !target.members.isEmpty || !target.layerRanges(in: loaded.layerHeights).isEmpty else { continue }
            if let previous = warningTargets[message], previous != target {
                warningTargets[message] = nil
                ambiguousMessages.insert(message)
            } else {
                warningTargets[message] = target
            }
        }
        return StudioPreparedSlice(preview: preparedPreview, previewURL: previewURL, reducedOverviewForUITest: reduceOverview,
            summary: SliceSummary(estimatedSeconds: estimate.doubleValue, layers: loaded.layerHeights.count, toolCount: tools.count,
                                  statisticsJSON: (report["statistics"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }),
            routing: verifiedRouting, gcode: gcode, revision: expectedRevision,
            warnings: warnings, package: verifiedPackage,
            plate: plate, sliceIdentity: identity, projectID: historyProjectID,
            conflict: conflict?["message"] as? String, warningTargets: warningTargets)
    }

    private func cancelPreviewLoad() {
        previewLoadToken = UUID(); loadingPlatePreview = nil
        if let task = previewLoaderTask { previewResourceRetirement.retainCancelled(task) }
        previewLoaderTask = nil
        if let task = previewPreparationTask { previewResourceRetirement.retainCancelled(task) }
        previewPreparationTask = nil
    }
    private func beginPreviewLoad() -> PreviewLoadOwner {
        cancelPreviewLoad()
        return previewLoadOwner()
    }
    private func previewLoadOwner() -> PreviewLoadOwner {
        PreviewLoadOwner(token: previewLoadToken, project: historyProjectID, generation: lane.generation,
                                revision: revision, activePlate: plateLayout.active, workspace: workspace,
                                navigationRevision: workspaceNavigationRevision)
    }
    private func previewLoadIsCurrent(_ owner: PreviewLoadOwner) -> Bool {
        previewLoadToken == owner.token && historyProjectID == owner.project && lane.generation == owner.generation &&
            revision == owner.revision && plateLayout.active == owner.activePlate && workspace == owner.workspace &&
            workspaceNavigationRevision == owner.navigationRevision
    }
    /// A single explicit Prepare → Preview navigation joins an in-flight slice.
    /// Any other navigation supersedes its automatic presentation.
    private func previewPresentationIsCurrent(_ owner: PreviewLoadOwner) -> Bool {
        guard previewLoadToken == owner.token, historyProjectID == owner.project, lane.generation == owner.generation,
              revision == owner.revision, plateLayout.active == owner.activePlate else { return false }
        return (workspace == owner.workspace && workspaceNavigationRevision == owner.navigationRevision) ||
            (owner.workspace == .prepare && workspace == .preview && workspaceNavigationRevision == owner.navigationRevision &+ 1)
    }
    private func checkPreviewProject(_ owner: PreviewLoadOwner) throws {
        try Task.checkCancellation()
        guard historyProjectID == owner.project, lane.generation == owner.generation,
              revision == owner.revision else { throw CancellationError() }
    }
    private func adoptIfCurrent(_ result: StudioPreparedSlice, owner: PreviewLoadOwner) {
        guard result.plate == owner.activePlate, previewLoadIsCurrent(owner) else { return }
        adopt(result)
    }
    private func checkPreviewLoad(_ owner: PreviewLoadOwner, cached: StudioCachedPlateSlice, allowPreviewJoin: Bool = false) throws {
        try Task.checkCancellation()
        guard !needsDocumentRefresh, (allowPreviewJoin ? previewPresentationIsCurrent(owner) : previewLoadIsCurrent(owner)), cached.plate == owner.activePlate, cached.revision == revision,
              plateCache[cached.plate]?.previewID == cached.previewID else { throw CancellationError() }
    }
    private func adopt(_ cached: StudioCachedPlateSlice, owner: PreviewLoadOwner, allowPreviewJoin: Bool = false) async throws {
        try checkPreviewLoad(owner, cached: cached, allowPreviewJoin: allowPreviewJoin)
        if let shown = shownPreparedSlice, shown.preview.id == cached.previewID {
            // An edit on another plate can revalidate these same toolpaths for
            // a newer revision while their decoded picture remains on screen.
            adopt(cached.prepared(shown.preview))
            return
        }
        loadingPlatePreview = cached.plate
        defer {
            if previewLoadToken == owner.token {
                loadingPlatePreview = nil; previewLoaderTask = nil; previewPreparationTask = nil
            }
        }
        let loader = sliceOutputLoader, url = cached.previewURL, expected = cached.artifactRevision
        let loadTask = Task { try await loader(url, expected) }
        previewLoaderTask = loadTask
        let loaded = try await withTaskCancellationHandler(operation: { try await loadTask.value }, onCancel: { loadTask.cancel() })
        try checkPreviewLoad(owner, cached: cached, allowPreviewJoin: allowPreviewJoin)
        previewLoaderTask = nil
        guard loaded.layerHeights == cached.layerHeights else { throw StudioSliceOutputError.invalidPreview }
        let detailURL = cached.detailArchive, reduce = cached.reducedOverviewForUITest, identity = cached.previewID
        let worker = Task { try await StudioPreviewPreparation.prepare(loaded, detail: detailURL,
            artifact: cached.chunkArtifact, reduceForUITest: reduce, preloadGPU: true) }
        previewPreparationTask = worker
        var prepared = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        try checkPreviewLoad(owner, cached: cached, allowPreviewJoin: allowPreviewJoin)
        guard prepared.isPrepared else { throw CancellationError() }
        prepared.id = identity
        let result = cached.prepared(prepared)
        // Retain a newly recaptured private lease if the OS purged the old one.
        // This still stores only the lightweight descriptor, never the actor.
        plateCache[cached.plate] = StudioCachedPlateSlice(result)
        adopt(result)
    }

    /// Retry only the derived complete-preview cache from its immutable source.
    /// Keeps drafts, verified package, G-code and the shown result on failure.
    func reloadCompletePreview() async {
        guard !busy, let current = preview, let source = current.stream else { return }
        let owner = beginPreviewLoad(), artifact = source.artifact
        loadingPlatePreview = slicedPlate ?? plateLayout.active
        defer { if previewLoadToken == owner.token { loadingPlatePreview = nil; previewPreparationTask = nil } }
        do {
            let worker = Task { SlicePreview(stream: try await StudioPreviewStreamSource.rebuild(artifact,
                heights: current.layerHeights, revision: source.index.revision)) }
            previewPreparationTask = worker
            var loaded = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            guard previewLoadIsCurrent(owner), preview?.id == current.id else { throw CancellationError() }
            loaded.id = current.id
            if let shown = shownPreparedSlice, shown.preview.id == current.id {
                let replaced = StudioCachedPlateSlice(shown).prepared(loaded)
                shownPreparedSlice = replaced
                if !hasStaleLivePreview { remember(replaced) }
            }
            preview = loaded; previewPreparationTask = nil
        } catch is CancellationError {} catch {
            if previewLoadIsCurrent(owner), preview?.id == current.id { self.error = error.localizedDescription }
        }
    }

    private func adopt(_ staged: StudioPreparedSlice) {
        // No await between validation and publishing the complete result.
        if hasStaleLivePreview, staged.plate == slicedPlate, preview?.id != staged.preview.id {
            liveSlicePreviousPreviewID = preview?.id
            keepShownLayer()
        } else if preview?.id != staged.preview.id {
            liveSlicePreviousPreviewID = nil
        }
        if liveSliceRevision != nil { liveSliceRevision = nil }
        shownPreparedSlice = staged
        preview = staged.preview; summary = staged.summary; completedRouting = staged.routing
        gcodeURL = staged.gcode; sliceRevision = staged.revision
        printPackage = staged.package?.revision == staged.revision ? staged.package : nil
        slicedPlate = staged.plate
        layerIndex = openingLayer(staged)
        warnings = staged.warnings
        workspace = .preview
    }
    /// A slice opens at its top layer. The same plate sliced again after an
    /// edit made in Preview opens at the layer nearest the height shown then.
    private func openingLayer(_ staged: StudioPreparedSlice) -> Int {
        let heights = staged.preview.layerHeights
        defer { resliceLayerHeight = nil }
        guard let kept = resliceLayerHeight, kept.plate == staged.plate, kept.project == historyProjectID,
              let nearest = heights.indices.min(by: { abs(heights[$0] - kept.z) < abs(heights[$1] - kept.z) })
        else { return heights.count - 1 }
        return nearest
    }
    private func keepShownLayer() {
        guard workspace == .preview, gcodeViewer == nil, let shown = preview, let plate = slicedPlate else { return }
        let heights = shown.layerHeights
        resliceLayerHeight = layerIndex >= 0 && layerIndex < heights.count - 1
            ? (plate: plate, project: historyProjectID, z: heights[layerIndex]) : nil
    }

    /// Plate indices can be reused. Retain a picture only when the accepted
    /// snapshot still describes the same active bed and its same instances.
    private func canRetainLivePreview(after command: String, snapshot: [String: Any]?) -> Bool {
        guard (workspace == .preview || workspace == .prepare), gcodeViewer == nil, let shown = shownPreparedSlice,
              shown.projectID == historyProjectID, shown.plate == plateLayout.active,
              !["open", "new_project", "restore_empty_project", "restore_translated_project",
                "calibrate", "plate_move", "plate_delete"].contains(command),
              let view = snapshot?["plate_view"] as? [String: Any] else { return false }
        let next = StudioPlateLayout(view)
        return next.active == shown.plate && next.count == plateLayout.count &&
            !next.activePlate.isEmpty && next.activePlate.members == plateLayout.activePlate.members
    }

    private func invalidateSliceArtifacts(keeping dependencies: [Int: String] = [:], for nextRevision: UInt64? = nil,
                                          retainLivePreview: Bool = false) {
        let retained: [Int: StudioCachedPlateSlice]
        if let nextRevision {
            retained = plateCache.compactMapValues { cached in
                guard cached.projectID == historyProjectID, let identity = cached.sliceIdentity,
                      dependencies[cached.plate] == identity.inputID, identity.artifactRevision <= nextRevision else { return nil }
                return cached.validated(at: nextRevision)
            }
        } else { retained = [:] }
        let preservedShown: StudioPreparedSlice? = {
            guard workspace == .preview, let shown = shownPreparedSlice, let cached = retained[shown.plate],
                  cached.previewID == shown.preview.id else { return nil }
            return cached.prepared(shown.preview)
        }()

        let keepLastPicture = retainLivePreview && nextRevision != nil && preservedShown == nil
        keepShownLayer()
        // Each published write (even of an equal value) redraws the window,
        // and every edit runs this: write only what changes.
        if gcodeViewer != nil { gcodeViewer = nil }; projectPreviewBeforeGcode = nil
        sliceOperation = nil
        if let task = slicePreparationTask { previewResourceRetirement.retainCancelled(task) }
        slicePreparationTask = nil; cancelPreviewLoad()
        if completedRouting != nil { completedRouting = nil }; sliceRevision = nil; gcodeURL = nil
        if printPackage != nil { printPackage = nil }
        if packageExportRequest != nil { packageExportRequest = nil; packageExportStartedAt = nil }
        plateCache = retained
        let retainedSummaries = retained.mapValues(\.summary)
        if Set(plateSummaries.keys) != Set(retainedSummaries.keys) { plateSummaries = retainedSummaries }
        if packageConflict != nil { packageConflict = nil }
        if keepLastPicture {
            liveSliceRevision = nextRevision
        } else if let preservedShown {
            adopt(preservedShown)
        } else {
            clearShownSlice()
        }
        // Preview stays open: it shows the unsliced card with Slice plate
        // (StudioPreviewSliceCard) instead of sending the user back to Prepare.
        // A G-code file shown with no project has no card to show: back to Prepare.
        if workspace == .preview && !hasObjects { workspace = .prepare }
    }
    /// Desktop export name: the project, plus "_<plate name>" or "_plate_<N>"
    /// when the project has more than one plate (Plater.cpp:16576-16600).
    func exportName(plate: Int) -> String {
        guard plateLayout.count > 1, let chosen = plateLayout.plate(plate) else { return title }
        let suffix = chosen.name.isEmpty ? "plate_\(plate + 1)" : chosen.name
        return title + "_" + String(suffix.unicodeScalars.filter { !"<>[]:/\\|?*\"".unicodeScalars.contains($0) })
    }
    /// A setting's plain name, as the settings lists show it.
    func settingTitle(_ key: String) -> String {
        settingDefinitions.first { $0.key == key }?.title ?? StudioSettingPolicy.title(for: key)
    }
    /// The engine's "Configuration validation failed" carries the keys it
    /// refused (`report.config_errors`, key → reason; Slice all per plate):
    /// say which settings, by their plain names. Nil when it names none.
    static func invalidSettingsMessage(_ result: [String: Any], title: (String) -> String) -> String? {
        func keys(_ entry: [String: Any]) -> [String] {
            guard let errors = (entry["report"] as? [String: Any])?["config_errors"] as? [String: Any] else { return [] }
            return errors.keys.sorted()
        }
        var plate: Int?
        var found = keys(result)
        if found.isEmpty {
            for entry in result["plates"] as? [[String: Any]] ?? [] {
                found = keys(entry)
                if !found.isEmpty { plate = (entry["plate"] as? NSNumber)?.intValue; break }
            }
        }
        guard !found.isEmpty else { return nil }
        var names: [String] = []
        for key in found {
            let name = title(key)
            if !names.contains(name) { names.append(name) }
        }
        let quoted = names.map { "\u{201C}" + $0 + "\u{201D}" }
        let sentence = quoted.count == 1
            ? quoted[0] + " has a value that can't be used. Change it, then slice again."
            : "These settings have values that can't be used: " + quoted.formatted(.list(type: .and)) + ". Change them, then slice again."
        return (plate.map { "Plate \($0 + 1): " } ?? "") + sentence
    }
    nonisolated private static func jsonBoolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
    nonisolated private static func exactRevision(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let revision = UInt64(number.stringValue) else { return nil }
        return revision
    }
    nonisolated private static func sliceArtifact(_ path: String, in directory: URL) throws -> URL {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard path.hasPrefix("/"), url.deletingLastPathComponent() == directory.standardizedFileURL else {
            throw StudioProblem.message("Slice again.")
        }
        return url
    }
    nonisolated private static func verifyGcode(_ url: URL, expectedHash: String?) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0 else {
            throw StudioProblem.message("The completed G-code is missing or unreadable.")
        }
        guard let expectedHash else { return }
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty { try Task.checkCancellation(); hash.update(data: chunk) }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == expectedHash else {
            throw StudioPrintPackageError.changedArtifact
        }
    }
    /// Choose the native budget before each request: on eligible nominal devices
    /// one worker per core up to 9 (8 with eight cores), otherwise 4.
    /// Serious/critical pressure or Low Power Mode uses 2.
    /// Nine on a nine-core iPad (3 fast + 6 slow cores) measured 41 s against
    /// 42 to 45 s with eight on the owner's large project, with no higher memory peak.
    nonisolated static func sliceWorkers(thermal: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState,
                                         lowPower: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
                                         activeProcessors: Int = ProcessInfo.processInfo.activeProcessorCount,
                                         physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                                         diagnosticsOverride: String? = nil) -> Int {
        guard !lowPower else { return 2 }
        switch thermal {
        case .nominal: break
        case .fair: return 4
        default: return 2
        }
        let minimumMemory: UInt64 = 6 * 1024 * 1024 * 1024
        let normalWorkers = physicalMemory >= minimumMemory && activeProcessors >= 8 ? (activeProcessors >= 9 ? 9 : 8) : 4
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        // Explicit measurement opt-in may lower the normal budget or measure
        // six or nine workers. Power/thermal/device guards apply to every override.
        let requested = diagnosticsOverride ?? ProcessInfo.processInfo.environment["STUDIO_SLICE_WORKERS"]
        if let requested, ["4", "6", "8", "9"].contains(requested), let workers = Int(requested),
           activeProcessors >= workers, physicalMemory >= minimumMemory {
            return workers
        }
        #endif
        return normalWorkers
    }
    func cancel() {
        cancelPreviewLoad()
        if slicing { sliceOperation = nil; slicePreparationTask?.cancel(); status = "Canceling…"; bridge.cancel() }
        else if importStopLabel != nil { importStopped = true; status = "Canceling…"; bridge.cancel() }
    }
    /// A running slice keeps going in the background for as long as iPadOS
    /// allows. When that time ends Studio is suspended, and the slice simply
    /// continues when you come back; nothing is canceled or thrown away.
    func enteredBackground() {
        if slicing { holdBackgroundTime() }
        guard autosaveBackgroundTask == .invalid,
              autosaveSchedule.pending != nil || recoveryPending || lane.running?.kind == .edit || lane.running?.kind == .importEdit || lane.waitingKinds.contains(.edit) || lane.waitingKinds.contains(.importEdit) else { return }
        autosaveBackgroundTask = backgroundActivity.begin("Saving project") { [weak self] in self?.releaseAutosaveBackgroundTime() }
        Task { [weak self] in
            await StudioActionLane.$owner.withValue(nil) {
                guard let self else { return }
                _ = await self.flushAutosave()
                self.releaseAutosaveBackgroundTime()
            }
        }
    }

    private func releaseAutosaveBackgroundTime() {
        guard autosaveBackgroundTask != .invalid else { return }
        let task = autosaveBackgroundTask; autosaveBackgroundTask = .invalid
        backgroundActivity.end(task)
    }

    private func holdBackgroundTime() {
        guard sliceBackgroundTask == .invalid else { return }
        sliceBackgroundTask = backgroundActivity.begin("Slicing") { [weak self] in self?.backgroundTimeExpired() }
    }
    /// iPadOS needs its time back now. Hand it back (never cancel the slice):
    /// a suspended slice resumes in the foreground. If iPadOS later closes
    /// Studio instead, the next launch says so (reportInterruptedSlice).
    private func backgroundTimeExpired() {
        if slicing { status = "Slicing pauses while Polyform Slicer is in the background…" }
        releaseBackgroundTime()
    }
    private func releaseBackgroundTime() {
        guard sliceBackgroundTask != .invalid else { return }
        let task = sliceBackgroundTask
        sliceBackgroundTask = .invalid
        backgroundActivity.end(task)
    }

    func projectVersions(projectID: UUID? = nil, offset: Int = 0) async throws -> [StudioProjectVersion] {
        let storage = root
        let task = Task.detached(priority: .utility) { try StudioProjectHistory.list(root: storage, projectID: projectID, offset: offset) }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    func saveProjectVersion() async -> Bool {
        guard hasObjects, !busy, await applyPendingSettings() else { return false }
        var success = false
        await perform("Saving a version…", kind: .output, flushPending: false) {
            try await saveRecovery()
            guard let path = recoveryRecord?["path"], let id = UUID(uuidString: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent) else {
                throw StudioProblem.message("The current version could not be saved.")
            }
            let storage = root
            try await Task.detached(priority: .utility) { try StudioProjectHistory.preserve(id, root: storage) }.value
            success = true
        }
        return success
    }

    func restoreProjectVersion(_ version: StudioProjectVersion) async -> Bool {
        guard !busy, await applyPendingSettings() else { return false }
        var success = false
        await perform("Restoring saved version…", kind: .document) {
            let storage = root
            let (path, savedVersion) = try await Task.detached(priority: .utility) {
                let path = try StudioProjectHistory.archive(version.id, root: storage)
                // Reread the strict sidecar at the restore boundary. A stale
                // UI row cannot supply missing or changed position metadata.
                let metadata = try StudioProjectHistory.metadata(version.id, root: storage)
                guard StudioProjectHistory.isPoseArchive(path) == (metadata?.poses != nil),
                      metadata.map({ $0.projectID == version.projectID && $0.poses == version.poses }) ?? true else {
                    throw StudioProblem.message("This saved version's position details changed or could not be read. Close Project history and open it again. Its files have been kept.")
                }
                let saved = metadata ?? StudioProjectVersion(id: version.id, projectID: version.projectID, title: version.title,
                        created: version.created, objectCount: version.objectCount, checkpoint: version.checkpoint,
                        triangles: version.triangles)
                try StudioProjectHistory.preserve(version.id, root: storage)
                return (path, saved)
            }.value
            if hasObjects {
                try await saveRecovery()
                guard let current = recoveryRecord?["path"], let id = UUID(uuidString: URL(fileURLWithPath: current).deletingPathExtension().lastPathComponent) else {
                    throw StudioProblem.message("Save your current work before restoring a version.")
                }
                try await Task.detached(priority: .utility) { try StudioProjectHistory.preserve(id, root: storage) }.value
            }
            replacingProject = true
            defer { replacingProject = false }
            let restoredProjectID: UUID
            if let original = savedVersion.projectID, try StudioProjectLibrary.isDeleted(original, root: root) {
                // Explicit history recovery creates a new project. The deleted
                // original stays recoverable without automatic resurrection.
                restoredProjectID = UUID()
            } else { restoredProjectID = savedVersion.projectID ?? UUID() }
            let bindIdentity = { [self] in
                title = savedVersion.title; historyProjectID = restoredProjectID
                projectFile = nil; changedSinceExport = true; committedProjectReplacement(); workspace = .prepare
                recoveryPending = true; dirty = true
            }
            if let poses = savedVersion.poses {
                try await restoreTranslatedProject(path: path, poses: poses, projectID: restoredProjectID,
                    archiveID: savedVersion.id, didSucceed: bindIdentity)
            } else {
                _ = try await command(["command": "open", "path": path.path], didSucceed: bindIdentity)
            }
            selectFirstMemberOnActivePlate()
            prepareFramingRequest = StudioPrepareFramingRequest(objectIDs: Set(objects.map(\.id)))
            try await reloadSettings(); try await saveRecovery()
            success = true
        }
        return success
    }

    /// Ordinary edits can coalesce their expensive full recovery writes. The
    /// lane remains the only owner of native saves and project replacement.
    private func saveRecovery() async throws {
        // No user document exists yet. A coalesced save would mark default
        // setup dirty until the timer fires, preventing a later AMS seed.
        if StudioAutomaticPrinterSync.applying, seededPrinterProject == historyProjectID,
           isUntouchedPrinterProject { return }
        if lane.running?.kind == .edit && autosaveSchedule.policy != .immediate {
            if scheduleRecovery() { return }
            try await saveRecoveryNow(); return
        }
        try await saveRecoveryNow()
    }

    @discardableResult
    private func scheduleRecovery(requiresFull: Bool = true) -> Bool {
        pendingRecoveryRequiresFull = pendingRecoveryRequiresFull || requiresFull
        recoveryPending = true; dirty = true
        let owner = StudioAutosaveSchedule.Owner(projectID: historyProjectID, generation: lane.generation)
        guard let pending = autosaveSchedule.record(owner: owner, revision: revision, at: ProcessInfo.processInfo.systemUptime) else { return false }
        armAutosave(pending)
        return true
    }

    private func armAutosave(_ pending: StudioAutosaveSchedule.Pending, retry: Bool = false) {
        autosaveTimer?.cancel()
        let delay = retry ? 10 : max(0, pending.deadline - ProcessInfo.processInfo.systemUptime)
        autosaveTimer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(min(delay, 86400) * 1_000_000_000)) } catch { return }
            await StudioActionLane.$owner.withValue(nil) {
                guard let self, !Task.isCancelled else { return }
                do {
                    try await self.lane.run(.read, label: "Saving project") {
                        guard self.autosaveSchedule.pending == pending,
                              pending.owner.projectID == self.historyProjectID,
                              pending.owner.generation == self.lane.generation else { return }
                        if ProcessInfo.processInfo.systemUptime < pending.deadline && !retry {
                            self.armAutosave(pending); return
                        }
                        if self.needsDocumentRefresh {
                            _ = try await self.command(["command": "snapshot", "mesh": true])
                            guard !self.needsDocumentRefresh else { throw StudioProblem.message("The project could not refresh before saving.") }
                        }
                        try await self.savePendingRecoveryNow()
                    }
                } catch {
                    self.reportAutosaveFailure(error)
                    if self.autosaveSchedule.pending == pending { self.armAutosave(pending, retry: true) }
                }
            }
        }
    }

    /// Flushes a pending autosave; callers must not proceed on failure.
    @discardableResult
    func flushAutosave() async -> Bool {
        do {
            try await lane.run(.read, label: "Saving project") {
                if needsDocumentRefresh {
                    _ = try await command(["command": "snapshot", "mesh": true])
                    guard !needsDocumentRefresh else { throw StudioProblem.message("The project could not refresh before saving.") }
                }
                try await flushAutosaveInLane()
            }
            return true
        } catch { reportAutosaveFailure(error); return false }
    }

    private func flushAutosaveInLane() async throws {
        guard autosaveSchedule.pending != nil || recoveryPending else { return }
        try await savePendingRecoveryNow()
    }

    private func savePendingRecoveryNow() async throws {
        if autosaveSchedule.pending != nil && !pendingRecoveryRequiresFull {
            let pending = autosaveSchedule.pending
            try await writeTranslationRecovery()
            if let pending, autosaveSchedule.complete(pending) {
                pendingRecoveryRequiresFull = false
                autosaveTimer?.cancel(); autosaveTimer = nil
                clearAutosaveFailure()
            }
        } else {
            try await saveRecoveryNow()
        }
    }

    private func saveRecoveryNow() async throws {
        let pending = autosaveSchedule.pending
        try await writeRecovery()
        if let pending, autosaveSchedule.complete(pending) {
            pendingRecoveryRequiresFull = false
            autosaveTimer?.cancel(); autosaveTimer = nil
            clearAutosaveFailure()
        } else if pending == nil {
            pendingRecoveryRequiresFull = false
            clearAutosaveFailure()
        }
    }

    private func writeRecovery() async throws {
        try requireResolvedOpenCommit()
        try StudioProjectLibrary.requireNotDeleted(historyProjectID, root: root)
        // An untouched new project has no tile. An owned project emptied by
        // Delete all gets a durable empty record, while keeping its last archive
        // for configuration and undo/history; reopening must not resurrect it.
        guard hasObjects else {
            let owned = libraryProjects.first { $0.id == historyProjectID }
            let prior = recoveryRecord?["projectID"] == historyProjectID.uuidString ? recoveryRecord : nil
            let baseID = prior?["baseArchive"].flatMap(UUID.init(uuidString:))
                ?? prior?["path"].flatMap { UUID(uuidString: URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent) } ?? owned?.archiveID
            guard let baseID else {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("last-project.json"))
                recoveryRecord = nil; recoveryPending = false; dirty = false; return
            }
            recoveryPending = true; dirty = true; changedSinceExport = true
            let configResult = try await command(["command": "config", "mesh": false])
            guard let config = configResult["config"] as? [String: String] else { throw StudioProblem.message("The empty project settings could not be saved.") }
            let setup = try JSONSerialization.data(withJSONObject: ["schema_version": 1, "config": config, "selection": appliedSelection.commandValue])
            guard setup.count <= StudioProjectLibrary.metadataLimit / 2 else { throw StudioProblem.message("The empty project settings are too large to save. Keep a model in this project before closing.") }
            var values = ["empty": "1", "baseArchive": baseID.uuidString, "path": "Projects/" + baseID.uuidString + ".3mf",
                          "title": title, "projectID": historyProjectID.uuidString, "changed": "1", "setup": setup.base64EncodedString()]
            if let projectFile { values["file"] = projectFile.bookmark.base64EncodedString() }
            try JSONSerialization.data(withJSONObject: values).write(to: root.appendingPathComponent("last-project.json"), options: .atomic)
            recoveryRecord = values
            let storage = root, project = historyProjectID, name = title, bookmark = projectFile?.bookmark
            try await Task.detached(priority: .utility) {
                try StudioProjectLibrary.publishEmpty(id: project, title: name, baseArchiveID: baseID, root: storage, fileBookmark: bookmark, setup: setup)
            }.value
            await reloadProjectLibrary()
            recoveryPending = false; dirty = false; return
        }
        let relativePath = "Projects/\(UUID().uuidString).3mf"
        let path = root.appendingPathComponent(relativePath)
        recoveryPending = true; dirty = true
        // A recovery copy skips the reopen-and-compare check; Save/Export to Files keep it.
        _ = try await command(["command": "save", "path": path.path, "mesh": false, "recovery": true])
        let thumbnailMeshes = meshes
        let thumbnail = await Task.detached(priority: .utility) { StudioProjectHistory.thumbnail(thumbnailMeshes) }.value
        let version = StudioProjectVersion(id: UUID(uuidString: path.deletingPathExtension().lastPathComponent)!, projectID: historyProjectID,
            title: String(title.prefix(2048)), created: Date(), objectCount: objects.count, checkpoint: false,
            triangles: thumbnail)
        let historyRoot = root
        try await Task.detached(priority: .utility) { try StudioProjectHistory.write(version, root: historyRoot) }.value
        var values = ["path": relativePath, "title": title, "changed": changedSinceExport ? "1" : "0", "projectID": historyProjectID.uuidString]
        if let projectFile { values["file"] = projectFile.bookmark.base64EncodedString() }
        let record = try JSONSerialization.data(withJSONObject: values)
        do {
            try record.write(to: root.appendingPathComponent("last-project.json"), options: .atomic)
            recoveryPending = false; dirty = false; recoveryRecord = values
        } catch {
            throw StudioProblem.message("Your change is in this session, but automatic recovery could not be updated. Export the project to Files before closing. " + error.localizedDescription)
        }
        let storage = root
        let bookmark = projectFile?.bookmark, exported = changedSinceExport
        do {
            try await Task.detached(priority: .utility) {
                try StudioProjectLibrary.publish(version, root: storage, fileBookmark: bookmark, changedSinceExport: exported)
            }.value
            await reloadProjectLibrary()
        } catch {
            libraryIssue = "This change is safe in recovery, but its project tile could not be updated. " + error.localizedDescription
            recoveryPending = true; dirty = true
            throw StudioProblem.message(libraryIssue!)
        }
        scheduleCurrentProjectThumbnail()
        await Task.detached(priority: .utility) { Self.pruneRecoveryProjects(root: storage, keeping: relativePath) }.value
        translationCheckpoint = nil; durableTranslationRevision = nil
        if let hash = try? await Task.detached(priority: .utility, operation: { try Self.translationBaseHash(path) }).value,
           let scene = StudioTranslationRecovery.Checkpoint.capturePoses(objects: objects, baseSHA256: hash, layout: plateLayout) {
            translationCheckpoint = TranslationCheckpoint(projectID: historyProjectID, archiveID: version.id, checksum: hash, scene: scene)
        }
    }

    /// Automatic history remains available until the owner explicitly removes it.
    nonisolated static let keptRecoveryProjects = 10
    /// Preserve all recovery archives, including legacy and unreadable entries.
    /// The previous global limit could erase another project's history.
    nonisolated static func pruneRecoveryProjects(root: URL, keeping relativePath: String?, keepingVersionID: UUID? = nil) {
        // Retention must not remove existing project history without an explicit
        // owner-controlled policy. Call sites remain so a future policy can be
        // introduced without changing the save and recovery paths.
    }
    /// Launch: slice results, import and export copies from earlier sessions
    /// are never used again. They're moved aside at once and deleted in the
    /// background; these folders are also kept out of iCloud backups.
    nonisolated static func sweepStorage(root: URL) {
        let manager = FileManager.default
        let trash = root.appendingPathComponent(".Removed", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        for name in ["Slices", "Imports", "Exports", "PackageExports"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            if manager.fileExists(atPath: folder.path) {
                try? manager.createDirectory(at: trash, withIntermediateDirectories: true)
                try? manager.moveItem(at: folder, to: trash.appendingPathComponent(name, isDirectory: true))
            }
            guard (try? manager.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { continue }
            var excluded = folder
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try? excluded.setResourceValues(values)
        }
        let removed = root.appendingPathComponent(".Removed", isDirectory: true)
        if manager.fileExists(atPath: removed.path) {
            Task.detached(priority: .background) { try? FileManager.default.removeItem(at: removed) }
        }
        var pointer: String?, stateID: UUID?
        if let data = try? Data(contentsOf: root.appendingPathComponent("last-project.json")),
           let saved = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            pointer = saved["path"]; stateID = saved["snapshotID"].flatMap(UUID.init(uuidString:))
            if let encoded = saved["poses"],
               (Data(base64Encoded: encoded).flatMap(StudioTranslationRecovery.Journal.decode) == nil || stateID == nil) {
                pointer = nil
            }
        }
        // An unreadable record keeps every copy: they may be the only way back.
        if pointer != nil { pruneRecoveryProjects(root: root, keeping: pointer, keepingVersionID: stateID) }
    }
    /// Runs after pending changes have been saved on the project action lane.
    /// The file work is detached so the interface can continue to render.
    func prepareBackupRestore(from source: URL) async -> StudioBackupRestore.Plan? {
        var prepared: StudioBackupRestore.Plan?
        await perform("Checking backup…", kind: .read, flushPending: false) {
            let storage = root
            let worker = Task.detached(priority: .utility) {
                try StudioBackupRestore.prepareCoordinated(source: source, root: storage)
            }
            let plan = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            if Task.isCancelled {
                await Task.detached(priority: .utility) { try? StudioBackupRestore.discardPrepared(plan, root: storage) }.value
                throw CancellationError()
            }
            prepared = plan
        }
        return prepared
    }

    func discardBackupRestore(_ plan: StudioBackupRestore.Plan) async {
        let storage = root
        await Task.detached(priority: .utility) { try? StudioBackupRestore.discardPrepared(plan, root: storage) }.value
    }

    func restoreBackup(_ plan: StudioBackupRestore.Plan) async -> StudioBackupRestore.Result? {
        guard !Task.isCancelled else { return nil }
        var restored: StudioBackupRestore.Result?
        await perform("Restoring projects…", kind: .output, flushPending: false) {
            await savedFilesMetadataTask?.value
            let storage = root
            // Confirmation commits independent copies. Once publication is
            // journaled, finish it even if presentation is dismissed/backgrounded.
            restored = try await Task.detached(priority: .utility) {
                try StudioBackupRestore.commit(plan, root: storage)
            }.value
            await reloadProjectLibrary()
        }
        return restored
    }

    func backupAllProjects(to destination: URL) async -> Data? {
        var completedIndex: Data?
        await perform("Backing up projects…", kind: .output) {
            await savedFilesMetadataTask?.value
            let storage = root
            let task = Task.detached(priority: .utility) {
                try StudioProjectBackup.createCoordinated(root: storage, destination: destination)
            }
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            completedIndex = try Data(contentsOf: result.appendingPathComponent("backup-index.json"))
        }
        return completedIndex
    }

    func confirmBackupOutsideIPad(index: Data) async {
        UserDefaults.standard.set(index, forKey: Self.backupStatusKey)
        await refreshBackupStatus()
    }

    func refreshBackupStatus() async {
        let request = UUID(); backupStatusRequest = request; backupIsCurrent = false
        let storage = root, index = UserDefaults.standard.data(forKey: Self.backupStatusKey)
        let result = await Task.detached(priority: .utility) { () -> (Bool, Int64?) in
            let current = index.flatMap { try? StudioProjectBackup.matchesCurrent(root: storage, indexData: $0) } ?? false
            return (current, try? StudioProjectBackup.historySize(root: storage))
        }.value
        guard backupStatusRequest == request else { return }
        backupIsCurrent = result.0; historyBytes = result.1
    }

    func prepareProjectExport() async {
        // Pending sidebar edits belong in the saved file.
        guard hasObjects, await applyPendingSettings() else { return }
        // A verified copy remains the escape route if recovery is unavailable.
        await perform("Preparing project…", kind: .output, flushPending: false) {
            let path = root.appendingPathComponent("Exports/\(UUID().uuidString).3mf")
            _ = try await command(["command": "save", "path": path.path, "mesh": false])
            // Exported by copying the verified file; never loaded whole into memory.
            exportItem = StudioExport(document: StudioFileDocument(url: path), type: .studioProject, name: title + ".3mf")
            projectExportRevision = revision
            showExporter = true
        }
    }
    /// Plain Save (UX #19): writes the project back to the 3MF it was opened
    /// from in Files (`canSaveInPlace`), never to any other file. The engine
    /// saves a verified copy first, as Save copy does; then that copy replaces
    /// the file, coordinated with Files. False when it can't (the shell then
    /// offers Save copy) or when the save failed (`error` says why).
    func saveProject() async -> Bool {
        guard canSaveInPlace, let link = projectFile else { return false }
        let projectID = historyProjectID
        // Pending sidebar edits belong in the saved file.
        guard await applyPendingSettings() else { return false }
        var saved = false
        await perform("Saving\u{2026}", kind: .output) {
            guard historyProjectID == projectID, projectFile == link, canSaveInPlace else {
                throw StudioActionConflict(message: "The project changed before it could be saved. Save the current project again.")
            }
            let path = root.appendingPathComponent("Exports/\(UUID().uuidString).3mf")
            defer { try? FileManager.default.removeItem(at: path) }
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try await command(["command": "save", "path": path.path, "mesh": false])
            let savedRevision = revision
            guard historyProjectID == projectID, projectFile == link else { return }
            let written = try await Task.detached(priority: .userInitiated) { try link.write(path) }.value
            // The same project may have been replaced while the file was written.
            guard historyProjectID == projectID, projectFile == link else { return }
            if let renewed = written.renewed { projectFile = renewed }
            saved = true
            // Only this exact revision is in Files now.
            if savedRevision == revision, !needsDocumentRefresh { markSavedToFiles() }
            // The recent list shows when it was last saved.
            let granted = written.url.startAccessingSecurityScopedResource()
            defer { if granted { written.url.stopAccessingSecurityScopedResource() } }
            if let entry = StudioRecentProjects.entry(for: written.url) { recent.add(entry) }
            if dirty || recoveryPending { try await saveRecovery() }
        }
        return saved
    }

    /// Desktop asks before exporting STLs when negative parts exist.
    var hasNegativeParts: Bool { objects.contains { $0.volumes.contains { $0.kind == .negative } } }
    /// Desktop's Export all objects as one STL / as STLs: every object at every
    /// copy. `boolean` takes negative parts out first.
    func prepareAllSTLExport(separate: Bool, boolean: Bool) async {
        guard hasObjects else { return }
        await perform(separate ? "Preparing STLs…" : "Preparing STL…", kind: .output) {
            let holder = root.appendingPathComponent("Exports/\(UUID().uuidString)")
            let base = title.isEmpty ? "Objects" : title
            let target = separate ? holder.appendingPathComponent(base + " STLs") : holder.appendingPathComponent(base + ".stl")
            try FileManager.default.createDirectory(at: separate ? target : holder, withIntermediateDirectories: true)
            let reply = try await command(["command": "export_stl_all", "path": target.path, "separate": separate, "boolean": boolean])
            // Desktop's "Unable to perform boolean operation on model meshes": those keep their parts.
            let fallbacks = (reply["stl"] as? [String: Any])?["fallbacks"] as? [String] ?? []
            if !fallbacks.isEmpty {
                notice = "Couldn't take the negative parts out of " + fallbacks.joined(separator: ", ") + ". Their parts were exported as they are."
            }
            exportItem = separate ? StudioExport(document: StudioFileDocument(url: target), type: .folder, name: base + " STLs")
                                  : StudioExport(document: StudioFileDocument(url: target), type: StudioImportFile.stl, name: base + ".stl")
            showExporter = true
        }
    }
    /// Desktop's Export as STL: the object's solid parts as placed, to Files.
    func prepareSTLExport(_ object: StudioObject) async {
        await perform("Preparing STL…", kind: .output) {
            _ = try current(object)
            let path = root.appendingPathComponent("Exports/\(UUID().uuidString).stl")
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try await command(["command": "export_stl", "object_id": object.id, "path": path.path])
            let name = object.name.isEmpty ? "Object" : (object.name as NSString).deletingPathExtension
            exportItem = StudioExport(document: StudioFileDocument(url: path), type: StudioImportFile.stl, name: name + ".stl")
            showExporter = true
        }
    }
    func prepareGcodeExport() async {
        let startedAt = Date()
        guard canExportGcode, offlineExportReview == nil, let expectedURL = gcodeURL,
              let plate = slicedPlate, plate == plateLayout.active else { return }
        let project = historyProjectID, expectedRevision = revision
        await perform("Preparing G-code…", kind: .output) {
            guard canExportGcode, historyProjectID == project, revision == expectedRevision,
                  slicedPlate == plate, plateLayout.active == plate, let url = gcodeURL, url == expectedURL else {
                throw StudioProblem.message("The plate changed. Slice it again before exporting.")
            }
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw StudioProblem.message("The completed G-code is missing or unreadable.") }
            let item = StudioExport(document: StudioFileDocument(url: url), type: .studioGcode, name: exportName(plate: plate) + ".gcode")
            gcodeExportStartedAt = startedAt
            presentOfflineExport(.gcode(item), needsReview: warnings.contains(Self.offlineToolWarning))
        }
    }
    /// Desktop's Export toolpaths as OBJ: Preview's toolpaths (as `request`
    /// says) from the full G-code, an OBJ and its .mtl in one folder.
    var canExportToolpaths: Bool {
        guard preview != nil, previewGcodeFile != nil else { return false }
        return gcodeViewer != nil || canExportGcode
    }
    private var toolpathExportFolder: URL?
    func prepareToolpathExport(_ request: StudioToolpathExportRequest, previewID: UUID? = nil) async {
        let expected = previewID ?? preview?.id
        guard canExportToolpaths, preview?.id == expected, let gcode = previewGcodeFile else { return }
        await perform("Exporting toolpaths…", kind: .output) {
            guard canExportToolpaths, preview?.id == expected, previewGcodeFile == gcode else { throw CancellationError() }
            guard FileManager.default.isReadableFile(atPath: gcode.path) else { throw StudioProblem.message("The G-code is missing or unreadable.") }
            let base = gcodeViewer.map { ($0.name as NSString).deletingPathExtension } ?? exportName(plate: slicedPlate ?? plateLayout.active)
            let name = base.isEmpty ? "Toolpaths" : base
            // One export folder at a time: the last one has been handed to Files.
            if let old = toolpathExportFolder { try? FileManager.default.removeItem(at: old) }
            let holder = root.appendingPathComponent("Exports/toolpaths-\(UUID().uuidString)")
            toolpathExportFolder = holder
            let folder = holder.appendingPathComponent(name + " toolpaths")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try await command(["command": "export_toolpaths", "gcode_path": gcode.path,
                                   "path": folder.appendingPathComponent(name + ".obj").path, "options": request.options])
            guard canExportToolpaths, preview?.id == expected, previewGcodeFile == gcode else {
                try? FileManager.default.removeItem(at: holder)
                throw CancellationError()
            }
            exportItem = StudioExport(document: StudioFileDocument(url: folder), type: .folder, name: name + " toolpaths")
            showExporter = true
        }
    }
    func exportCompleted(_ result: Result<URL, Error>) {
        if case .success = result, exportItem?.type == .studioGcode, let gcodeExportStartedAt {
            recordUsage(.usbExport, gcodeExportStartedAt)
        }
        gcodeExportStartedAt = nil
        let projectRevision = exportItem?.type == .studioProject ? projectExportRevision : nil
        projectExportRevision = nil
        switch result {
        case .success(let url):
            status = "Exported to Files"
            // Only a project copy of exactly this revision puts the work in Files.
            if let projectRevision, projectRevision == revision, !needsDocumentRefresh { markSavedToFiles() }
            // A project copy saved to Files is a recent project too.
            if projectRevision != nil {
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                if let entry = StudioRecentProjects.entry(for: url) { recent.add(entry) }
            }
        case .failure(let failure): reportFileFailure(failure, operation: .export, filename: exportItem?.name)
        }
    }
    private func markSavedToFiles() {
        changedSinceExport = false
        guard var record = recoveryRecord else { return }
        record["changed"] = "0"
        // Best effort: an old "changed" mark only means one extra question later.
        if let data = try? JSONSerialization.data(withJSONObject: record),
           (try? data.write(to: root.appendingPathComponent("last-project.json"), options: .atomic)) != nil {
            recoveryRecord = record
        }
        let storage = root, project = historyProjectID, bookmark = projectFile?.bookmark
        guard let archive = record["path"].flatMap({ UUID(uuidString: URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent) }) else { return }
        let stateID = record["snapshotID"].flatMap(UUID.init(uuidString:)) ?? archive
        let previous = savedFilesMetadataTask
        savedFilesMetadataTask = Task {
            await previous?.value
            do {
                try await Task.detached(priority: .utility) {
                    try StudioProjectLibrary.markSavedToFiles(id: project, archiveID: archive, stateID: stateID, fileBookmark: bookmark, root: storage)
                }.value
                await reloadProjectLibrary()
            } catch { libraryIssue = "Saved to Files, but its project tile could not be updated. " + error.localizedDescription }
        }
    }

    private func loadSettingDefinitions() async throws {
        guard settingDefinitions.isEmpty else { return }
        let response = try await command(["command": "settings_schema"])
        guard let value = response["schema"] as? [String: Any] else {
            throw StudioProblem.message("Settings couldn't load. Reinstall Polyform Slicer.")
        }
        let encoded = try JSONSerialization.data(withJSONObject: value)
        // Decoding ~1,000 definitions is the slow part: off the main actor.
        let schema = try await Task.detached(priority: .userInitiated) { try JSONDecoder().decode(StudioSettingsSchema.self, from: encoded) }.value
        guard (1...2).contains(schema.version), !schema.definitions.isEmpty else {
            throw StudioProblem.message("Settings couldn't load. Reinstall Polyform Slicer.")
        }
        settingDefinitions = schema.definitions
        let scopes = response["model_scopes"] as? [String: Any] ?? [:]
        objectSettingKeys = (scopes["object"] as? [String] ?? []).sorted()
        partSettingKeys = (scopes["part"] as? [String] ?? []).sorted()
        modifierSettingKeys = (scopes["modifier"] as? [String] ?? []).sorted()
    }

    private func reloadSettings(stopForGrouping: Bool = false) async throws {
        if stopForGrouping { try checkGroupingLaneActive() }
        let previousMappingIssue = profileMappingIssue
        var refreshed = false, routingRead = false
        defer {
            let refreshFailure = "Print setup couldn't refresh. Select this plate again or reopen the project before slicing."
            if refreshed {
                settingsRefreshPending = false
            } else if routingRead {
                // The core answered. The routes just read are current, including
                // whether they need repair, and a mapping problem is already in
                // profileMappingIssue. Replacing them would hide "Repair grouping"
                // and turn a lasting mapping problem into a generic message.
                if profileMappingIssue == nil { profileMappingIssue = refreshFailure; settingsRefreshPending = true }
            } else {
                profileMappingIssue = refreshFailure
                // A successful plate operation can precede a failed config
                // read without a revision change. Never expose its old routes.
                routingState = StudioRoutingState(["editable": false, "issue": refreshFailure])
                settingsRefreshPending = true
            }
            // A quiet printer-context refresh can resolve the routing issue
            // after startup. Retire only that issue's banner, preserving any
            // unrelated error raised while the report was being read.
            if let previousMappingIssue, error == previousMappingIssue {
                error = profileMappingIssue
            }
        }
        let result = try await command(["command": "config"])
        if stopForGrouping { try checkGroupingLaneActive() }
        let nextSettings = result["config"] as? [String: String] ?? [:]
        if effectiveSettings != nextSettings { effectiveSettings = nextSettings }
        // Read-only and optional: without an answer nothing is hidden or greyed.
        let rules = ((try? await command(["command": "setting_rules", "relations": true]))?["setting_rules"] as? [String: Any])
            .map(StudioSettingRules.init) ?? .none
        if settingRules != rules { settingRules = rules }
        appliedColors = effectiveSettings["filament_colour"]
        let routing = result["routing"] as? [String: Any] ?? [:]
        offlinePrinterPreset = routing["offline_printer_preset"] as? String
        let nextRouting = StudioRoutingState(routing)
        if routingState != nextRouting { routingState = nextRouting }
        routingRead = true
        var applied = appliedSelection
        // Publish the applied selection on every path, before the preset
        // comparison below reads it.
        defer {
            if appliedSelection != applied { appliedSelection = applied; refreshShownSelection() }
            // The document snapshot arrives before config. Retained object,
            // part and range editors must inherit the newly read profiles too.
            for session in scopedSettingsSessions.values { refreshScopedSession(session) }
        }
        if let printer = effectiveSettings["printer_settings_id"], !printer.isEmpty { applied.printer = printer }
        if let process = effectiveSettings["print_settings_id"], !process.isEmpty { applied.process = process }
        if let bed = effectiveSettings["curr_bed_type"] { applied.bedType = bed }
        if let names = effectiveSettings["filament_settings_id"] {
            let parsed = ProfileSelection.parseSerializedStrings(names); if !parsed.isEmpty { applied.filaments = parsed }
        }
        // Sidebar dropdowns list presets compatible with the current printer
        // and process, so the catalog follows either one changing.
        if initialized {
            try await refreshProjectCatalog(applied)
            if stopForGrouping { try checkGroupingLaneActive() }
        }
        do {
            let active = routingState.effective.isEmpty ? effectiveSettings : routingState.effective
            try applied.readMappings(from: active)
            let issue: String?
            if applied.filamentMapMode == .convenience && !routingState.machineContext {
                issue = "Convenience needs a current filament report. Check the connection in Printers or choose another grouping mode."
            } else if applied.filamentMapMode == .quality,
                      Set((active["extruder_type"] ?? "").split(separator: ",")).count < 2 {
                issue = "Quality Mode needs two different nozzle types. Pick another grouping mode."
            } else { issue = routingState.issue }
            if profileMappingIssue != issue { profileMappingIssue = issue }
            appliedSelection = applied; refreshShownSelection()
        }
        catch {
            presetDifference = StudioPresetDifference()
            // The effective configuration remains intact in the core. Never
            // present the previous document's mappings as this import's setup.
            applied.filamentMap = []; applied.filamentVolumeMap = []; applied.nozzleVolumeTypes = []; applied.nozzleConfiguration = []
            profileMappingIssue = error.localizedDescription
            throw error
        }
        if stopForGrouping { try checkGroupingLaneActive() }
        refreshed = true
        await refreshPresetDifference()
    }

    /// The selection on screen: the applied one with every waiting profile
    /// edit laid over it, so a filament chip or colour shows its new state at
    /// once. Each edit is applied for real when its turn comes.
    private func refreshShownSelection() {
        var shown = appliedSelection
        var colors = appliedColors.flatMap(StudioSettingStringVectorCodec.decode)
        for pending in pendingSelectionEdits { pending.edit.apply(&shown, &colors) }
        if selection != shown { selection = shown }
        let shownColors = colors.map(StudioSettingStringVectorCodec.encode) ?? appliedColors
        if let shownColors, effectiveSettings["filament_colour"] != shownColors { effectiveSettings["filament_colour"] = shownColors }
    }

    /// Read-only, quiet: compares the project with its current presets. A
    /// failure (for example a project preset this iPad doesn't have) shows no
    /// marks rather than stale ones.
    private func refreshPresetDifference() async {
        guard let result = try? await command(["command": "preset_diff", "selection": appliedSelection.commandValue]),
              let value = result["preset_diff"] as? [String: Any] else {
            let empty = StudioPresetDifference()
            if presetDifference != empty { presetDifference = empty }
            return
        }
        let nextDifference = StudioPresetDifference(value)
        if presetDifference != nextDifference { presetDifference = nextDifference }
    }
    nonisolated private static func decodeMeshes(_ values: [[String: Any]], shown: [String: [Float]], version: UInt64) throws -> [SceneMesh] {
        try autoreleasepool {
            try values.enumerated().map { index, mesh in
                guard let object = mesh["object_id"] as? String, let instance = mesh["instance_id"] as? String else {
                    throw StudioProblem.message("The model couldn't be shown. Reopen the project.")
                }
                let volume = (mesh["volume_id"] as? String) ?? "\(index)"
                let key = mesh["display_key"] as? String
                let id = key.map { "\(instance)-\(volume)-\($0)" } ?? "\(version)-\(instance)-\(volume)"
                let floats = try StudioMeshVertexCodec.decode(mesh, cached: key == nil ? nil : shown[id])
                return SceneMesh(id: id, objectID: object, instanceID: instance, vertices: floats,
                    colorIndex: max(0, (mesh["extruder"] as? Int ?? 1) - 1), volumeType: mesh["type"] as? Int ?? 0,
                    volumeID: volume, isDisplayProxy: mesh["display_proxy"] as? Bool ?? false)
            }
        }
    }

    private func apply(_ document: [String: Any], includesMesh: Bool, preparedMeshes: [SceneMesh]? = nil,
                       sliceInvalidated: Bool = false) throws {
        guard let nextRevision = Self.exactRevision(document["revision"]) else {
            invalidateSliceArtifacts(); needsDocumentRefresh = true
            throw StudioProblem.message("Something went wrong. Save a copy before closing.")
        }
        needsDocumentRefresh = false
        if nextRevision != revision && !sliceInvalidated {
            invalidateSliceArtifacts(keeping: StudioPlateSliceIdentity.dependencies(document), for: nextRevision)
        }
        revision = nextRevision
        let nextDirty = recoveryPending || ((document["dirty"] as? Bool ?? dirty) && durableTranslationRevision != nextRevision)
        if dirty != nextDirty { dirty = nextDirty }
        let nextCanUndo = document["can_undo"] as? Bool ?? false, nextCanRedo = document["can_redo"] as? Bool ?? false
        if canUndo != nextCanUndo { canUndo = nextCanUndo }
        if canRedo != nextCanRedo { canRedo = nextCanRedo }
        let markers = StudioLayerMarker.plates(from: document["custom_gcode"])
        if markers != layerMarkers { layerMarkers = markers }
        var history = undoHistory; history.reconcile(canUndo: canUndo, canRedo: canRedo)
        if history != undoHistory { undoHistory = history }
        let nextObjects: [StudioObject] = (document["objects"] as? [[String: Any]] ?? []).compactMap { value in
            guard let id = value["id"] as? String else { return nil }
            let bounds = value["bounds"] as? [String: Any] ?? [:]
            let lower = bounds["min"] as? [Double] ?? [0,0,0], upper = bounds["max"] as? [Double] ?? [0,0,0]
            let dimensions = lower.count == 3 && upper.count == 3 ? zip(upper, lower).map { $0.0 - $0.1 } : [0,0,0]
            let instances = (value["instances"] as? [[String: Any]] ?? []).compactMap { item -> StudioInstance? in
                guard let id = item["id"] as? String else { return nil }
                let instanceBounds = item["bounds"] as? [String: Any] ?? [:]
                let linear = (item["linear"] as? [Double]).flatMap { $0.count == 9 ? $0 : nil }
                return StudioInstance(id: id, offset: item["offset_mm"] as? [Double] ?? [0,0,0],
                                      rotation: item["rotation_degrees"] as? [Double] ?? [0,0,0], scale: item["scale"] as? [Double] ?? [1,1,1],
                                      printable: item["printable"] as? Bool ?? true,
                                      mirror: (item["mirror"] as? [Double]).flatMap { $0.count == 3 ? $0 : nil } ?? [1, 1, 1],
                                      linear: linear,
                                      boundsMin: (instanceBounds["min"] as? [Double]).flatMap { $0.count == 3 ? $0 : nil },
                                      boundsMax: (instanceBounds["max"] as? [Double]).flatMap { $0.count == 3 ? $0 : nil })
            }
            var object = StudioObject(id: id, name: value["name"] as? String ?? "Object", instances: instances, dimensions: dimensions)
            object.bottom = lower.count == 3 && lower[2].isFinite ? lower[2] : 0
            let config = value["config"] as? [String: Any] ?? [:]
            let extruder = (config["extruder"] as? String).flatMap(Int.init) ?? (config["extruder"] as? NSNumber)?.intValue
            let volumes = value["volumes"] as? [[String: Any]] ?? []
            let parts = volumes.filter { ($0["type"] as? NSNumber)?.intValue ?? 0 == 0 }
            object.partFilaments = Array(Set(parts.compactMap { ($0["extruder"] as? NSNumber)?.intValue }.filter { $0 > 0 })).sorted()
            object.filament = extruder.flatMap { $0 > 0 ? $0 : nil } ?? object.partFilaments.first ?? 1
            object.printable = (value["printable"] as? Bool ?? true) && instances.contains { $0.printable }
            object.adaptiveLayers = !((value["adaptive_layers"] as? [Any])?.isEmpty ?? true)
            object.partCount = max(1, parts.count)
            object.volumes = volumes.compactMap(StudioVolume.init(json:))
            object.layerRanges = (value["layer_ranges"] as? [[String: Any]] ?? []).compactMap(StudioLayerRange.init(json:))
            object.brimEars = (value["brim_ears"] as? [[String: Any]] ?? []).compactMap { ear in
                guard let at = (ear["position"] as? [Any])?.compactMap({ ($0 as? NSNumber)?.doubleValue }), at.count == 2,
                      let radius = (ear["radius"] as? NSNumber)?.doubleValue else { return nil }
                return StudioBrimEar(position: SIMD2(at[0], at[1]), radius: radius)
            }
            object.ownSettings = StudioObject.ownSettingValues(from: config)
            object.cutLinked = value["cut_linked"] as? Bool ?? false
            return object
        }
        if objects != nextObjects { objects = nextObjects }
        if document["objects"] is [[String: Any]] { discardRemovedOwnSettingsTargets() }
        if objects.isEmpty { dirty = false }
        let nextLayout = StudioPlateLayout(document["plate_view"] as? [String: Any] ?? [:])
        appliedPlateIndex = nextLayout.active
        if plateLayout != nextLayout { plateLayout = nextLayout }
        let nextTowers = (document["prepare_prime_towers"] as? [[String: Any]] ?? []).compactMap(StudioPreparePrimeTower.init)
        if preparePrimeTowers != nextTowers { preparePrimeTowers = nextTowers }
        // An edit never picks a selection: a deleted object leaves nothing
        // selected (desktop), and a deselected project stays deselected. Only
        // opening, importing, adding and cloning select their new objects.
        // Objects that are gone drop out of a multi-selection; the primary
        // falls back to the last one still there.
        let kept = selectedObjectIDs.filter { id in objects.contains { $0.id == id } }
        if kept != selectedObjectIDs {
            selectedObjectIDs = kept
            if let id = selectedObjectID, !kept.contains(id) { selectedObjectID = kept.last }
        }
        if let id = selectedObjectID, !objects.contains(where: { $0.id == id }) { selectedObjectID = nil }
        if selectedObjectID != nil, selectedInstance == nil { selectedObjectID = nil }
        // mesh=false responses preserve the existing GPU scene; new revisions
        // always request mesh=true from editing/import commands.
        if includesMesh, let values = document["meshes"] as? [[String: Any]] {
            translatedMeshBases = [:]; poseMeshBases = [:]
            // The same display key is the same triangles: keep the converted
            // array (and the viewport's GPU buffer) instead of decoding again.
            let shown = Dictionary(meshes.map { ($0.id, $0.vertices) }, uniquingKeysWith: { first, _ in first })
            meshes = try preparedMeshes ?? Self.decodeMeshes(values, shown: shown, version: revision)
            geometryToken = document["geometry_token"] as? String
            displayMeshSampled = document["display_mesh_sampled"] as? Bool ?? false
        } else if objects.isEmpty { meshes = []; geometryToken = nil; translatedMeshBases = [:]; poseMeshBases = [:] }
        else {
            // Geometry unchanged: a part's filament may still have changed.
            var extruders: [String: Int] = [:]
            for object in document["objects"] as? [[String: Any]] ?? [] {
                for volume in object["volumes"] as? [[String: Any]] ?? [] {
                    if let id = volume["id"] as? String, let extruder = (volume["extruder"] as? NSNumber)?.intValue { extruders[id] = extruder }
                }
            }
            if meshes.contains(where: { mesh in extruders[mesh.volumeID].map { max(0, $0 - 1) != mesh.colorIndex } ?? false }) {
                meshes = meshes.map { mesh in
                    var updated = mesh
                    if let extruder = extruders[mesh.volumeID] { updated.colorIndex = max(0, extruder - 1) }
                    return updated
                }
            }
        }
        if let token = document["colour_paint_token"] as? String {
            if let paint = document["colour_paint"] as? [Any] {
                colourPaint = paint.compactMap { ($0 as? [String: Any]).flatMap(StudioColourPaint.init(json:)) }
                colourPaintToken = token
            } else if token.isEmpty, !colourPaintToken.isEmpty {
                colourPaint = []; colourPaintToken = ""
            }
        }
        // The core's document notes are import notes, never slice warnings.
        let notes = StudioImportNote.notes(fromDocumentWarnings: document["warnings"])
        if importNotes != notes { importNotes = notes }
    }
}

/// The engine refused to publish a package because of path conflicts.
struct StudioPackageConflictRequired: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// A package waiting for the owner's confirmation of reported path conflicts.
struct StudioPackageConflict: Equatable, Identifiable {
    enum Purpose: Equatable { case print, export, exportAll }
    let id = UUID()
    let message: String
    /// 0-based plate.
    let plate: Int
    let revision: UInt64
    let purpose: Purpose
    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// Why a plate's last Slice plate ended without layers. Preview's card says
/// so (and offers Slice again) instead of "Not sliced".
struct StudioSliceProblem: Equatable {
    /// 0-based plate.
    let plate: Int
    let revision: UInt64
    let project: UUID
    /// The failure's reason; nil when the slice was stopped.
    let reason: String?
}

/// A canvas notice's one button ("Restore to inch"). Equal only to itself,
/// so a new notice with the same title still replaces the old button.
struct StudioNoticeAction: Equatable {
    let id = UUID()
    let title: String
    let run: @MainActor () async -> Void
    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// One thing opening a project changed or left out: the core's document
/// `warnings`, which it writes only while reading a file (a project from
/// another Bambu Studio version, a saved slice that will be redone, settings
/// taken from the project's presets). Informational notes about the import,
/// shown once when the project opens; never slicing warnings.
struct StudioImportNote: Equatable, Identifiable, Sendable {
    /// One setting the note is about, exactly as the core named it.
    struct Setting: Equatable, Hashable, Sendable {
        enum Change: Equatable, Hashable, Sendable {
            /// This version has no such setting, so it was left out.
            case leftOut
            /// This version couldn't use the saved value, so it uses its default.
            case setToDefault
            /// Kept in the archive, but this version does not apply it to slices.
            case preservedUnapplied
            /// The saved value didn't fit this version's nozzle layout: the project's presets supplied it.
            case fromPresets
        }
        let key: String
        /// The plate (1-based) for a plate's own value; nil for the project's.
        let plate: Int?
        let change: Change
        /// The project's saved value, when the core gives it.
        var was = ""
    }

    let message: String
    let settings: [Setting]
    var id: String { message }

    var containsOnlyPrinterDetails: Bool {
        !settings.isEmpty && settings.allSatisfy(\.isPreservedPrinterDetail)
    }

    /// The start of the core's "The slice saved in this project will be redone when you slice."
    static let savedSlicePrefix = "The slice saved in this project"
    var isSavedSliceNote: Bool { message.hasPrefix(Self.savedSlicePrefix) }

    /// The notes in a document snapshot's `warnings`, in the core's order,
    /// each once. A saved-slice note whose project holds no G-code (desktop
    /// saves plate pictures with every project) has nothing to redo: left out.
    static func notes(fromDocumentWarnings value: Any?) -> [StudioImportNote] {
        var notes: [StudioImportNote] = []
        var seenMessages = Set<String>()
        for entry in value as? [[String: Any]] ?? [] {
            guard let message = (entry["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !message.isEmpty else { continue }
            if message.hasPrefix(savedSlicePrefix), let parts = entry["parts"] as? [Any],
               !parts.contains(where: { ($0 as? String)?.lowercased().hasSuffix(".gcode") == true }) { continue }
            guard seenMessages.insert(message).inserted else { continue }
            let preservesUnknown = message.hasSuffix("are preserved in the project archive but are not interpreted by this engine.")
            var settings: [Setting] = [], seen = Set<String>()
            for item in entry["settings"] as? [Any] ?? [] {
                guard let setting = Setting(core: item, preservesUnknown: preservesUnknown), seen.insert("\(setting.plate ?? 0):\(setting.key)").inserted else { continue }
                settings.append(setting)
            }
            let printSettings = settings.filter { !$0.isPreservedPrinterDetail }.count
            let headline: String
            if preservesUnknown && !settings.isEmpty {
                switch printSettings {
                case 0: headline = "Printer details saved with the project."
                case 1: headline = "One saved setting isn't applied when slicing."
                default: headline = "\(printSettings) saved settings aren't applied when slicing."
                }
            } else {
                headline = message
            }
            notes.append(StudioImportNote(message: headline, settings: settings))
        }
        return notes
    }

    /// The one line shown before details: the note itself, or how many there are.
    static func headline(_ notes: [StudioImportNote]) -> String {
        notes.count == 1 ? notes[0].message : "\(notes.count) notes from opening this project"
    }

    /// Why settings are listed at all, for a note that left some out or reset them.
    var explanation: String? {
        if settings.contains(where: { $0.change == .preservedUnapplied }) {
            return "Polyform Slicer keeps these settings in the project file. Review them in the slicer that created the file if they matter to your print."
        }
        guard settings.contains(where: { $0.change != .fromPresets }) else { return nil }
        return "Bambu Studio adds and changes settings between versions. These settings couldn't be used as saved."
    }

    /// One row of a note's details: the setting's plain name, its key, and what happened to it.
    struct Row: Equatable, Identifiable {
        let name: String
        let key: String
        let detail: String
        let id: String
    }

    /// The settings as rows, by name (the project's before a plate's own).
    /// `title` gives a setting's plain name ("Layer height"); a setting this
    /// version doesn't know keeps a readable form of its key.
    func rows(title: (String) -> String) -> [Row] {
        let named = settings.map { setting -> (plate: Int, row: Row) in
            let name = title(setting.key)
            return (setting.plate ?? 0, Row(name: setting.plate.map { name + " · Plate \($0)" } ?? name, key: setting.key,
                                            detail: setting.isPreservedPrinterDetail ? "Printer information kept in the editable project." : setting.changeText, id: "\(setting.plate ?? 0):\(setting.key)"))
        }
        return named.sorted { a, b in
            if a.plate != b.plate { return a.plate < b.plate }
            let order = a.row.name.localizedStandardCompare(b.row.name)
            return order == .orderedSame ? a.row.key < b.row.key : order == .orderedAscending
        }
        .map { $0.row }
    }
}

extension StudioImportNote.Setting {
    var isPreservedPrinterDetail: Bool {
        change == .preservedUnapplied && ["nozzle_type", "extruder_ams_count"].contains(key)
    }

    /// One entry of a note's core `settings`: {key, was, now} for a setting
    /// this version left out (no values) or reset; "key" or "plate N: key" for
    /// one taken from the project's presets. Nil for anything else.
    init?(core item: Any, preservesUnknown: Bool = false) {
        if let row = item as? [String: Any] {
            guard let key = (row["key"] as? String)?.trimmingCharacters(in: .whitespaces), !key.isEmpty else { return nil }
            let was = row["was"] as? String ?? "", now = row["now"] as? String ?? ""
            let change: Change = was.isEmpty && now.isEmpty ? (preservesUnknown ? .preservedUnapplied : .leftOut) : .setToDefault
            self.init(key: key, plate: nil, change: change, was: was)
        } else if let text = (item as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty {
            let prefix = "plate "
            if text.hasPrefix(prefix), let colon = text.firstIndex(of: ":"),
               let plate = Int(text[text.index(text.startIndex, offsetBy: prefix.count)..<colon]), plate > 0 {
                let key = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty else { return nil }
                self.init(key: key, plate: plate, change: .fromPresets)
            } else {
                self.init(key: text, plate: nil, change: .fromPresets)
            }
        } else {
            return nil
        }
    }

    /// What happened to it, in a few words. A short saved value is named;
    /// long lists (per-nozzle or per-filament values) are not.
    var changeText: String {
        switch change {
        case .leftOut: return "Left out"
        case .preservedUnapplied: return "Kept in the project file"
        case .fromPresets: return "From the project's presets"
        case .setToDefault:
            let saved = was.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !saved.isEmpty, saved.count <= 32, !saved.contains("\n") else { return "Set to the default" }
            return "Set to the default (was \u{201C}\(saved)\u{201D})"
        }
    }
}

/// Which projects' import notes were put away, so each project's show once:
/// the project and a signature of its notes (different notes on the same
/// project show again). Kept in UserDefaults, newest last, at most `limit`.
enum StudioImportNoteMemory {
    static let defaultsKey = "studio.importNotes.dismissed"
    static let limit = 64

    /// A short, stable digest; a different set of settings can change a note
    /// without changing the count in its headline.
    static func signature(_ notes: [StudioImportNote]) -> String {
        guard !notes.isEmpty else { return "" }
        var digestInput = notes.map(\.message)
        for note in notes where note.settings.contains(where: { $0.change == .preservedUnapplied }) {
            digestInput += note.settings.map(\.key).sorted()
        }
        let digest = SHA256.hash(data: Data(digestInput.joined(separator: "\n").utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(project: UUID, signature: String) -> String { project.uuidString + ":" + signature }

    /// The list with `fingerprint` as its newest entry, oldest dropped past `limit`.
    static func remembering(_ fingerprint: String, in list: [String]) -> [String] {
        var kept = list.filter { $0 != fingerprint }
        kept.append(fingerprint)
        return Array(kept.suffix(limit))
    }
}

/// Background time for a running slice (UIApplication's background task).
/// Tests supply their own so no real background task is needed.
struct StudioBackgroundActivity: Sendable {
    let begin: @MainActor @Sendable (_ name: String, _ expired: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    let end: @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void

    static var application: StudioBackgroundActivity {
        StudioBackgroundActivity(
            begin: { name, expired in
                UIApplication.shared.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { expired() } }
            },
            end: { UIApplication.shared.endBackgroundTask($0) })
    }
}

/// Applied setting edits that a preset switch would replace.
struct StudioPresetEdits: Equatable {
    struct Edit: Equatable {
        let key: String
        let title: String
        /// 0-based project filament for filament settings.
        let filament: Int?
        /// The project's value and the new preset's, as the engine writes them.
        var yours = ""
        var preset = ""
    }
    var edits: [Edit] = []
    /// The kept values, ready to apply on the new presets.
    var keep: [String: String] = [:]
    var isEmpty: Bool { edits.isEmpty }

    init() {}
    init(_ value: [String: Any], definitions: [StudioSettingDefinition]) {
        let titles = Dictionary(definitions.map { ($0.key, $0.title) }, uniquingKeysWith: { first, _ in first })
        edits = (value["edits"] as? [[String: Any]] ?? []).compactMap { row in
            guard let key = row["key"] as? String else { return nil }
            let filament = (row["filament"] as? NSNumber)?.intValue
            return Edit(key: key, title: titles[key] ?? key, filament: filament,
                        yours: row["yours"] as? String ?? "", preset: row["preset"] as? String ?? "")
        }
        keep = (value["keep"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
    }

    /// Native comparison omits expanded vectors and its keep value combines
    /// *all* source differences, including unedited older defaults. Rebuild
    /// each supported vector from target cells and explicitly authored rows.
    func checkedImport(authored: [Set<String>], source: [String], target: [String],
                       values: [String: String], definitions: [StudioSettingDefinition]) throws -> Self {
        let conflict = StudioProblem.message("Your custom filament settings were kept. The new printer’s filament rows couldn’t be matched safely.")
        guard authored.count == source.count + 2, authored.last?.isEmpty == true else { throw conflict }
        var result = Self()
        result.edits = edits.filter { $0.filament == nil && authored[0].contains($0.key) }
        let process = Set(result.edits.map(\.key))
        result.keep = keep.filter { process.contains($0.key) }
        guard source != target else { return result }

        var requested: [String: Set<Int>] = [:]
        for row in source.indices {
            for key in authored[row + 1] { requested[key, default: []].insert(row) }
        }
        for (key, desired) in requested {
            // Text, scripts, unaligned rows and unverified variants stay
            // untouched. One scalar per project material is required.
            guard !process.contains(key), source.count == target.count,
                  let definition = definitions.first(where: { $0.key == key }),
                  definition.scalarElementDefinition != nil, !definition.isMaterialTextVector,
                  let raw = values[key], let merged = keep[key] else { throw conflict }
            let original = raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            let evidence = merged.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard original.count == source.count, evidence.count == target.count else { throw conflict }
            var next = Array(repeating: "", count: target.count)
            var seen = Set<Int>()
            for edit in edits where edit.key == key {
                guard let row = edit.filament, source.indices.contains(row), source[row] != target[row],
                      seen.insert(row).inserted, !edit.yours.isEmpty, original[row] == edit.yours,
                      evidence[row] == edit.yours, !edit.preset.isEmpty, !edit.preset.contains(",") else { throw conflict }
                if desired.contains(row) {
                    result.edits.append(edit)
                    next[row] = original[row]
                } else { next[row] = edit.preset }
            }
            guard seen.count == target.count else { throw conflict }
            result.keep[key] = next.joined(separator: ",")
        }
        return result
    }

    var question: String { edits.count == 1 ? "Keep your change?" : "Keep your \(edits.count) changes?" }

    /// One row per setting for the switch sheet: its values (per filament for
    /// filament settings, shown as Compare Presets shows them) and whether it
    /// can move to the new preset.
    struct Row: Equatable, Identifiable {
        struct Value: Equatable { let filament: Int?; let yours: String; let preset: String }
        let key: String
        let title: String
        let values: [Value]
        let movable: Bool
        var id: String { key }
    }
    func rows(_ definitions: [StudioSettingDefinition]) -> [Row] {
        let byKey = Dictionary(definitions.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var order: [String] = [], grouped: [String: [Edit]] = [:]
        for edit in edits {
            if grouped[edit.key] == nil { order.append(edit.key) }
            grouped[edit.key, default: []].append(edit)
        }
        return order.map { key in
            let group = grouped[key] ?? [], definition = byKey[key]
            return Row(key: key, title: group.first?.title ?? key,
                       values: group.map { Row.Value(filament: $0.filament, yours: StudioPresetComparison.shown($0.yours, definition),
                                                     preset: StudioPresetComparison.shown($0.preset, definition)) },
                       movable: keep[key] != nil)
        }
    }
    /// The values to keep without the settings switched off; nil keeps none.
    func keeping(except dropped: Set<String>) -> [String: String]? {
        let kept = keep.filter { !dropped.contains($0.key) }
        return kept.isEmpty ? nil : kept
    }
    var message: String {
        var names: [String] = []
        for edit in edits {
            let name = edit.filament.map { "\(edit.title) (filament \($0 + 1))" } ?? edit.title
            if !names.contains(name) { names.append(name) }
        }
        let shown = names.prefix(4).joined(separator: ", ") + (names.count > 4 ? " and \(names.count - 4) more" : "")
        let movable = edits.filter { keep[$0.key] != nil }.count
        let note = movable < edits.count ? " Some can't move to the new preset and use its values." : ""
        return "You changed \(shown). The new preset replaces " + (edits.count == 1 ? "it" : "them") + " unless you keep " +
            (edits.count == 1 ? "it." : "them.") + note
    }
}
