import SwiftUI
import UIKit
import simd

/// A value boundary for project operations only. Printer reports may update
/// the surrounding workspace without replacing an unchanged native menu host.
/// Captured values drive equality; no live Binding/store reads occur in ==.
/// The contained view keeps its own model observation and local State.
struct StudioObjectOperationInputs: Equatable {
    var modelOwner: ObjectIdentifier
    var projectID: UUID
    var revision: UInt64
    var object: StudioObject
    var selectedID: String?
    var selectedInstanceID: String?
    var selectedIDs: [String]
    var focusedVolumeID: String?
    var focusedRangeID: String?
    var initialized: Bool
    var busy: Bool
    var profiles: ProfileSelection
    var plates: StudioPlateLayout
    var filamentTitles: [String]
    var settings: [String: String]
    var settingsClipboard: [String: String]
    var canCut: Bool
    var canPaste: Bool

    @MainActor init(model: StudioModel, object: StudioObject) {
        modelOwner = ObjectIdentifier(model)
        projectID = model.historyProjectID
        revision = model.documentRevision
        self.object = object
        selectedID = model.selectedObjectID
        selectedInstanceID = model.selectedInstanceID
        selectedIDs = model.selectedObjectIDs
        focusedVolumeID = model.focusedVolumeID
        focusedRangeID = model.focusedRangeID
        initialized = model.initialized
        busy = model.busy
        profiles = model.selection
        plates = model.plateLayout
        filamentTitles = model.selection.filaments.map { name in
            model.catalog.filaments.first { $0.name == name }?.displayName ?? name
        }
        settings = model.effectiveSettings
        settingsClipboard = model.settingsClipboard
        canCut = model.canCut
        canPaste = model.canPaste
    }
}

struct StudioObjectOperationBoundary<Content: View>: UIViewControllerRepresentable {
    /// Parent-only values and closure owner are explicit. Both current call
    /// sites supply fixed action callbacks backed by these stable State owners.
    /// If callback availability becomes conditional, add it to this value.
    enum Parent: Equatable {
        case sidebar(owner: ObjectIdentifier, enabled: Bool)
        case canvas(owner: ObjectIdentifier, colors: StudioMaterialColors,
                    settingsOpen: Bool, severalFilaments: Bool)
    }
    /// Copy values used by the row/bar's layout and appearance. Comparing
    /// these values never reads a live model or a Binding from equality.
    struct PresentationEnvironment: Equatable {
        let scheme: ColorScheme
        let contrast: ColorSchemeContrast
        let typeSize: DynamicTypeSize
        let direction: LayoutDirection
        let locale: Locale
        let enabled: Bool
        let horizontal: UserInterfaceSizeClass?
        let vertical: UserInterfaceSizeClass?
        let legibility: LegibilityWeight?
        let displayScale: CGFloat
        let reduceMotion: Bool
        let reduceTransparency: Bool
        let differentiateWithoutColor: Bool

        init(_ values: EnvironmentValues) {
            scheme = values.colorScheme
            contrast = values.colorSchemeContrast
            typeSize = values.dynamicTypeSize
            direction = values.layoutDirection
            locale = values.locale
            enabled = values.isEnabled
            horizontal = values.horizontalSizeClass
            vertical = values.verticalSizeClass
            legibility = values.legibilityWeight
            displayScale = values.displayScale
            reduceMotion = values.accessibilityReduceMotion
            reduceTransparency = values.accessibilityReduceTransparency
            differentiateWithoutColor = values.accessibilityDifferentiateWithoutColor
        }
    }
    let inputs: StudioObjectOperationInputs
    let parent: Parent
    private let contextMenu: (() -> StudioNativeContextMenu.Content?)?
    private let makeContent: () -> Content

    init(inputs: StudioObjectOperationInputs, parent: Parent,
         contextMenu: (() -> StudioNativeContextMenu.Content?)? = nil,
         @ViewBuilder content: @escaping () -> Content) {
        self.inputs = inputs
        self.parent = parent
        self.contextMenu = contextMenu
        self.makeContent = content
    }

    // Compare only the captured root inputs/parent, not representable behavior.
    // Context-menu providers refresh independently before the coordinator's
    // explicit inputs/parent/environment guard filters hosted-root replacement.
    nonisolated static func hasSameCapturedInputsAndParent(_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.inputs == rhs.inputs && lhs.parent == rhs.parent
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIHostingController<AnyView> {
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.view.backgroundColor = .clear
        host.sizingOptions = [.intrinsicContentSize]
        context.coordinator.updateContextMenu(host, content: contextMenu, enabled: context.environment.isEnabled)
        context.coordinator.update(host, inputs: inputs, parent: parent,
                                   environment: context.environment, makeContent: makeContent)
        return host
    }

    func updateUIViewController(_ host: UIHostingController<AnyView>, context: Context) {
        context.coordinator.updateContextMenu(host, content: contextMenu, enabled: context.environment.isEnabled)
        context.coordinator.update(host, inputs: inputs, parent: parent,
                                   environment: context.environment, makeContent: makeContent)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController host: UIHostingController<AnyView>,
                      context: Context) -> CGSize? {
        // The sidebar and canvas supply a bounded width. Let UIKit use the
        // host's intrinsic size for ideal/unbounded probes; never invent a
        // screen width or a fixed 52-point height for a wrapping/notice bar.
        guard let width = proposal.width, width.isFinite, width >= 0 else { return nil }
        let height = proposal.height.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            ?? UIView.layoutFittingExpandedSize.height
        // Every window update lays the rows out again, and measuring each
        // hosted tree is synchronous: a sidebar row (one fixed-height line)
        // reuses its size while the proposal, the hosted root and the
        // content's own size are unchanged. The canvas bar can wrap a notice
        // to more lines without changing its ideal size: always measured.
        var key: Coordinator.SizeKey?
        if case .sidebar = parent {
            key = Coordinator.SizeKey(width: width, height: height, root: context.coordinator.rootGeneration,
                                      intrinsic: host.view.intrinsicContentSize)
            if let cached = context.coordinator.measured, cached.key == key { return cached.size }
        }
        let size = host.sizeThatFits(in: CGSize(width: width, height: height))
        guard size.width.isFinite, size.height.isFinite, size.width >= 0, size.height >= 0 else { return nil }
        if let key { context.coordinator.measured = (key, size) }
        return size
    }

    static func dismantleUIViewController(_ host: UIHostingController<AnyView>, coordinator: Coordinator) {
        coordinator.contextInteraction.invalidate()
    }

    @MainActor final class Coordinator {
        struct SizeKey: Equatable { let width: CGFloat, height: CGFloat, root: Int, intrinsic: CGSize }
        /// Bumped whenever the hosted root is replaced (see sizeThatFits).
        private(set) var rootGeneration = 0
        var measured: (key: SizeKey, size: CGSize)?
        let contextInteraction = StudioNativeContextMenu()
        func updateContextMenu(_ host: UIHostingController<AnyView>, content: (() -> StudioNativeContextMenu.Content?)?, enabled: Bool) {
            contextInteraction.setInheritedEnabled(enabled)
            contextInteraction.content = content
            contextInteraction.refresh()
            if content != nil { contextInteraction.install(on: host.view) }
            else { contextInteraction.invalidate() }
        }
        private var installedInputs: StudioObjectOperationInputs?
        private var installedParent: Parent?
        private var installedEnvironment: PresentationEnvironment?

        func update(_ host: UIHostingController<AnyView>, inputs: StudioObjectOperationInputs, parent: Parent,
                    environment: EnvironmentValues, makeContent: () -> Content) {
            let appearance = PresentationEnvironment(environment)
            guard installedInputs != inputs || installedParent != parent || installedEnvironment != appearance else {
                return
            }
            // Only this branch constructs/replaces the hosted root. The
            // retained child's own observations and local State stay active.
            // Keep framework-owned accessibility/presentation scope local to
            // the new SwiftUI root. Copy only supported public appearance values.
            // Read-only contrast/accessibility preferences follow UIKit and the
            // hosted root's normal system observation; no private setters.
            host.rootView = AnyView(makeContent()
                .environment(\.colorScheme, appearance.scheme)
                .environment(\.dynamicTypeSize, appearance.typeSize)
                .environment(\.layoutDirection, appearance.direction)
                .environment(\.locale, appearance.locale)
                .environment(\.isEnabled, appearance.enabled)
                .environment(\.horizontalSizeClass, appearance.horizontal)
                .environment(\.verticalSizeClass, appearance.vertical)
                .environment(\.legibilityWeight, appearance.legibility)
                .environment(\.displayScale, appearance.displayScale))
            installedInputs = inputs
            installedParent = parent
            installedEnvironment = appearance
            rootGeneration &+= 1; measured = nil
            host.view.invalidateIntrinsicContentSize()
            host.view.setNeedsLayout()
        }
    }
}

/// The Bar's action tree; common shape/tool definitions stay owned by the
/// existing Sidebar descriptor, and placement execution stays in StudioObjectBar.
struct StudioBarObjectMenuDescriptor {
    typealias Shared = StudioSidebarObjectMenuDescriptor
    typealias Scope = Shared.Scope
    typealias Entry = StudioNativeMenuButton.Entry
    typealias Item = StudioNativeMenuButton.Item

    enum Intent: Hashable {
        case common(Shared.Intent)
        case copy, cut, paste, rename, unlink, lay, center, drop, fit, exact, boolean, layerHeight
        case cloneSeveral, fillPlate
        case units(StudioModel.UnitConversion)
        case flush(StudioFlushOption, on: Bool)
        case copySettings, pasteSettings
    }
    struct Context {
        var shared: Shared.Context
        var selectedID: String?
        var multiple: Bool
        var mirrored: Bool
        var measuring: Bool
        var hasCut: Bool
        var hasPaste: Bool
        var canCut: Bool
        var canPaste: Bool
        var severalFilaments: Bool
        var primeTower: Bool
        var flush: [StudioFlushOption: Bool]
        var hasSettingsClipboard: Bool
    }
    struct Resolution { let intent: Intent; let object: StudioObject }
    let entries: [Entry]
    let intents: [String: Intent]

    @MainActor static func context(model: StudioModel, objectID: String, mirrored: Bool, measuring: Bool,
                                   hasCut: Bool, hasPaste: Bool) -> Context {
        let object = model.objects.first { $0.id == objectID }
        let flush = Dictionary(uniqueKeysWithValues: StudioFlushOption.allCases.map { option in
            (option, object.map { model.objectSettingIsOn(option.key, for: $0) } ?? false)
        })
        return Context(shared: Shared.context(model: model), selectedID: model.selectedObjectID,
            multiple: model.isMultiSelection, mirrored: mirrored, measuring: measuring, hasCut: hasCut, hasPaste: hasPaste,
            canCut: model.canCut, canPaste: model.canPaste,
            severalFilaments: object.map { model.plateUsesSeveralFilaments(for: $0) } ?? false,
            primeTower: model.effectiveSettings["enable_prime_tower"] == "1" || model.effectiveSettings["enable_prime_tower"] == "true",
            flush: flush, hasSettingsClipboard: !model.settingsClipboard.isEmpty)
    }

    @MainActor static func resolve(id: String, expected: Intent, scope: Scope, context: Context) -> Resolution? {
        let c = context.shared
        guard !context.measuring, !context.multiple, context.selectedID == scope.objectID,
              scope.allows(projectID: c.projectID, generation: c.generation, documentRevision: c.documentRevision,
                           objects: c.objects, initialized: c.initialized, busy: c.busy),
              let object = c.objects.first(where: { $0.id == scope.objectID }) else { return nil }
        let current = Self(object: object, context: context)
        let matches = current.entries.flatMap(\.items).filter { $0.id == id }
        guard matches.count == 1, matches[0].enabled, let intent = current.intents[id], intent == expected else { return nil }
        return Resolution(intent: intent, object: object)
    }

    @MainActor init(object: StudioObject, context: Context) {
        let common = Shared(object: object, plates: context.shared.plates, filaments: context.shared.filaments)
        var intents = common.intents.mapValues(Intent.common)
        func action(_ id: String, _ title: String, _ image: String? = nil, enabled: Bool = true,
                    selected: Bool? = nil, intent: Intent) -> Entry {
            intents[id] = intent
            return .action(Item(id: id, title: title, systemImage: image, selected: selected, enabled: enabled,
                                dispatchToken: AnyHashable(intent)))
        }
        func group(_ id: String, _ title: String, _ image: String? = nil, inline: Bool = false,
                   presentation: StudioNativeMenuButton.GroupPresentation = .init(), children: [Entry]) -> Entry {
            .group(id: id, title: title, inline: inline, children: children, systemImage: image, presentation: presentation)
        }
        var clipboard = [action("selection.copy", "Copy", "doc.on.doc", intent: .copy)]
        if context.hasCut {
            clipboard.append(action("selection.cut", "Cut", StudioCanvasContextMenu.clipboardCutSymbol,
                                    enabled: context.canCut, intent: .cut))
        }
        if context.hasPaste {
            clipboard.append(action("selection.paste", "Paste", "doc.on.clipboard", enabled: context.canPaste, intent: .paste))
        }
        var roots = [group("selection.clipboard", "", inline: true, presentation: .init(palette: true), children: clipboard),
                     action("selection.rename", "Rename…", "pencil", intent: .rename)]
        if object.cutLinked {
            roots.append(action("selection.unlinkCut", "Unlink cut parts", "link.badge.plus", intent: .unlink))
        }
        // Bambu Studio's Clone (with a count) and Fill bed with copies. The bar's
        // Clone button makes one copy; these make several.
        roots.append(group("selection.copies", "", inline: true, children: [
            action("selection.clone.several", "Clone several…", StudioObjectBar.cloneSymbol, intent: .cloneSeveral),
            action("selection.clone.fillPlate", "Fill the plate with copies", "square.grid.3x3", intent: .fillPlate)
        ]))
        roots.append(group("selection.placement", "", inline: true, children: [
            action("selection.orient", "Auto orient", "rotate.3d", intent: .common(.orient)),
            action("placement.bar.layOnFace", "Lay on largest face", "square.bottomthird.inset.filled",
                   enabled: !context.mirrored, intent: .lay),
            group("selection.mirror", "Mirror", "arrow.left.and.right.righttriangle.left.righttriangle.right",
                  children: ["X", "Y", "Z"].enumerated().map { axis, name in
                action("selection.mirror.\(name)", "Along \(name) axis", intent: .common(.mirror(axis)))
            }),
            group("selection.place", "Place on plate", "scope", children: [
                action("placement.bar.center", "Center on plate", "scope", enabled: !context.mirrored, intent: .center),
                action("placement.bar.drop", "Drop to plate", "arrow.down.to.line",
                       enabled: abs(object.bottom) >= 0.001 && !context.mirrored, intent: .drop),
                action("placement.bar.fit", "Scale to fit plate", "arrow.up.backward.and.arrow.down.forward",
                       enabled: !context.mirrored, intent: .fit)
            ]),
            action("selection.exact", "Exact position & size…", "slider.horizontal.3", intent: .exact)
        ]))
        roots.append(common.shared.addVolume)
        var tools: [Entry] = [common.shared.split, common.shared.simplify, common.shared.subdivide,
            action("selection.boolean", "Mesh boolean…", "square.on.square.intersection.dashed",
                   enabled: object.volumes.filter { $0.kind == .part }.count >= 2, intent: .boolean), common.shared.brim,
            group("selection.layers", "Layer height", StudioCanvasMode.layerHeight.symbol, children: [
                action("selection.layerHeight", "Variable layer height", StudioCanvasMode.layerHeight.symbol, intent: .layerHeight),
                action("selection.adaptive", "Adaptive layer height", "wand.and.stars", intent: .common(.adaptive(reset: false))),
                action("selection.adaptive.reset", "Reset layer height", "arrow.counterclockwise",
                       enabled: object.adaptiveLayers, intent: .common(.adaptive(reset: true)))
            ]), common.shared.exportSTL]
        let conversions = StudioModel.UnitConversion.allCases.filter { $0.applies(to: object) }
        if !conversions.isEmpty && !object.cutLinked {
            tools.append(group("selection.units", "Units", "ruler", children: conversions.map { conversion in
                action("selection.units." + conversion.rawValue, conversion.title, intent: .units(conversion))
            }))
        }
        if context.severalFilaments {
            tools.append(group("selection.flush", "Flush options", "drop.halffull",
                presentation: .init(enabled: context.primeTower), children: StudioFlushOption.allCases.map { option in
                    let on = context.flush[option] ?? false
                    return action("selection.flush." + option.key, option.title, selected: on, intent: .flush(option, on: !on))
                }))
        }
        tools.append(group("selection.processSettings", "", inline: true, children: [
            action("selection.copySettings", "Copy process settings", "doc.on.doc", enabled: !object.ownSettings.isEmpty,
                   intent: .copySettings),
            action("selection.pasteSettings", "Paste process settings", "doc.on.clipboard", enabled: context.hasSettingsClipboard,
                   intent: .pasteSettings)
        ]))
        roots.append(group("selection.tools", "Tools", "wrench.and.screwdriver", children: tools))
        entries = roots
        let used = Set(roots.flatMap(\.items).map(\.id))
        self.intents = intents.filter { used.contains($0.key) }
    }
}

struct StudioBarSubdivisionConfirmation {
    let scope: StudioBarObjectMenuDescriptor.Scope
    let intent: StudioSubdivisionIntent

    @MainActor func liveIntent(in context: StudioBarObjectMenuDescriptor.Context) -> StudioSubdivisionIntent? {
        guard let resolved = StudioBarObjectMenuDescriptor.resolve(id: "subdivide", expected: .common(.subdivide),
                                                                  scope: scope, context: context) else { return nil }
        let current = StudioSubdivisionIntent(object: resolved.object)
        return current == intent ? current : nil
    }
}

struct StudioBarObjectMenuPresenter: View {
    let scope: StudioBarObjectMenuDescriptor.Scope
    let entries: [StudioNativeMenuButton.Entry]
    let actions: [String: () -> Void]
    let enabled: Bool

    var body: some View {
        StudioNativeMenuLabel(entries: entries, actions: actions, title: "More object tools", value: nil,
                              identifier: "selection.more", enabled: enabled) {
            StudioSymbol("ellipsis", size: 18, relativeTo: .body, weight: .semibold, color: StudioColor.textPrimary)
                .frame(width: StudioSize.iconButton, height: StudioSize.iconButton)
                .contentShape(Rectangle())
        }
        .id(scope)
        .studioIconButton("More object tools", symbol: "ellipsis")
    }
}

/// Keep the extra presentation expression outside the already large Bar body.
private struct StudioBarSubdivisionPresentation: ViewModifier {
    @ObservedObject var model: StudioModel
    @Binding var pending: StudioBarSubdivisionConfirmation?
    let context: () -> StudioBarObjectMenuDescriptor.Context

    func body(content: Content) -> some View {
        content.alert(pending?.intent.title ?? "", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { request in
            Button("Subdivide") {
                pending = nil
                guard let live = request.liveIntent(in: context()) else { return }
                live.run(on: model)
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: { request in
            Text(request.intent.message)
        }
        .onChange(of: model.historyProjectID) { _, _ in pending = nil }
        .onChange(of: model.lane.generation) { _, _ in pending = nil }
        .onChange(of: model.documentRevision) { _, _ in pending = nil }
        .onChange(of: model.selectedObjectID) { _, _ in pending = nil }
        .onChange(of: model.selectedInstanceID) { _, _ in pending = nil }
        .onChange(of: model.objects) { _, _ in
            if let request = pending, request.liveIntent(in: context()) == nil { pending = nil }
        }
    }
}

/// The selected object's floating bar on the Prepare canvas (redesign spec
/// 2.3.3): filament, X, Y, rotation and scale typed in place, then Clone,
/// Delete and the object tools menu. Dragging on the canvas changes the same
/// values. Edits follow Bambu Studio's placement rules (StudioPlacementTools)
/// and each one is a single undoable transform. Nothing here asks first:
/// a placement Bambu would warn about is applied and explained inline with
/// Undo, and Delete is undone from the canvas's Undo banner (spec §5.1).
struct StudioObjectBar: View {
    @ObservedObject var model: StudioModel
    let object: StudioObject
    let colors: StudioMaterialColors
    let openExact: () -> Void
    let duplicate: () -> Void
    /// Deletes the selected object and shows the Undo banner (the same path as
    /// the keyboard Delete key). Without it the bar deletes directly.
    var delete: (() -> Void)? = nil
    /// Desktop's Cut and Paste with the Undo banner; hidden without them.
    var cut: (() -> Void)? = nil
    var paste: (() -> Void)? = nil
    /// Turns on a canvas tool (Rotate, Scale); nil opens `openExact` instead.
    var openTool: ((StudioTransformTool) -> Void)? = nil

    /// An inline message above the bar. `revision` is set when the message
    /// explains an applied edit that Undo can take back.
    struct Notice: Equatable {
        let text: String
        let revision: UInt64?
    }
    @State private var notice: Notice?
    @State private var fieldReset = 0
    @State private var measuring = false
    /// The drawn mesh is mirrored: placement edits are off (see StudioPlacementBlock.mirrored).
    @State private var mirrored = false
    /// Placement geometry built off the main actor for the drawn mesh
    /// (meshKey) and pose it was measured with.
    @State private var measured: (key: String, pose: StudioPlacementPose, geometry: StudioPlacementGeometry?)?
    @State private var renaming = false
    @State private var renameText = ""
    @State private var cloneCount = 2
    @State private var choosingCopies = false
    @State private var partBooleanOpen = false
    @State private var subdivision: StudioBarSubdivisionConfirmation?

    private var instance: StudioInstance? { model.editingInstance(for: object) }
    private var pose: StudioPlacementPose { StudioPlacementPose(instance: instance) }
    /// Heading about world Z, whatever Euler triplet the engine reports.
    private var yaw: Double { StudioPlacementMath.yawDegrees(pose.rotationMatrix) }
    /// X and Y are shown from the edited instance's plate origin.
    private var plateOrigin: SIMD2<Double> { model.placementPlate(objectID: object.id, instanceID: instance?.id).origin }
    private var meshKey: String {
        model.meshes.filter { $0.objectID == object.id && $0.instanceID == instance?.id && $0.volumeType == 0 }
            .map(\.id).joined(separator: "|")
    }
    static let approximateNote = "Approximate. Check it in Preview."
    static let unmeasuredNote = "Still loading this object."
    static let mirroredNote = "Mirrored: drag to move it, or Undo to type values again."
    static let alreadyFlatNote = "Already lying on its largest face."

    var body: some View {
        VStack(spacing: StudioSpace.x8) {
            if let notice, notice.revision == nil || notice.revision == model.profileRevision {
                StudioCanvasNotice(notice.text, identifier: "selection.notice",
                                   undo: notice.revision != nil && model.canUndo
                                       // Re-read the fields once the undo has run, so the
                                       // bar shows the restored values, not the typed ones.
                                       ? { self.notice = nil; Task { await model.undo(); fieldReset += 1 } } : nil,
                                   dismiss: { self.notice = nil; fieldReset += 1 })
                    .frame(maxWidth: 560)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if mirrored {
                // The numbers need an unmirrored pose; say so instead of greying out silently.
                Text(Self.mirroredNote)
                    .studioFont(.footnote)
                    .foregroundStyle(StudioColor.textSecondary)
                    .padding(.horizontal, StudioSpace.x16).padding(.vertical, StudioSpace.x8)
                    .studioChrome(radius: StudioRadius.panel)
                    .accessibilityIdentifier("selection.mirrored")
            }
            // The name gets at least 160 pt; it shortens only on a narrow
            // canvas or at large text, and goes last.
            ViewThatFits(in: .horizontal) {
                bar(nameWidth: 220)
                bar(nameWidth: Self.minimumNameWidth)
                bar(nameWidth: 96)
                bar(nameWidth: nil)
                // With an expanded inspector or a narrow window even the
                // unnamed row can overflow. Only scroll the values, keeping
                // the filament and object actions in their usual places.
                bar(nameWidth: nil, scrollValues: true)
            }
            // Keep the menu outside the adaptive bar variants.
            .overlay(alignment: .trailing) {
                moreMenu.padding(.trailing, StudioSpace.x4)
            }
            .disabled(model.busy || measuring)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Selected object")
            .accessibilityIdentifier("selection.bar")
        }
        .task(id: meshKey) { await measureHandedness() }
        .modifier(StudioBarSubdivisionPresentation(model: model, pending: $subdivision, context: { self.objectMenuContext }))
        .alert("Rename object", isPresented: $renaming) {
            TextField("Name", text: $renameText)
                .accessibilityIdentifier("selection.rename.field")
            Button("Rename") { let name = renameText; Task { await model.rename(object, to: name) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// A rejected typed value says what is allowed instead of snapping back silently.
    private func reject(_ message: String) {
        notice = Notice(text: message, revision: nil)
    }

    /// Mirrored instances are detected from the drawn mesh, and the
    /// placement geometry the edits measure is built, off the main actor.
    /// A mirrored instance stays editable when the engine reports its exact
    /// matrix (`pose.fromMatrix`): rotation and scale then describe it
    /// exactly and the engine keeps the mirror across the edit. Only an
    /// instance without that matrix keeps the fields off.
    private func measureHandedness() async {
        guard let instance else { mirrored = false; measured = nil; return }
        let sampled = model.displayMeshSampled, key = meshKey + (sampled ? "|sampled" : ""), pose = StudioPlacementPose(instance: instance)
        let buffers = StudioPlacementGeometry.buffers(meshes: model.meshes, objectID: object.id, instanceID: instance.id)
        let (leftHanded, geometry) = await Task.detached(priority: .utility) {
            (StudioPlacementGeometry.handedness(buffers), StudioPlacementGeometry.make(buffers: buffers, pose: pose, sampled: sampled))
        }.value
        guard !Task.isCancelled else { return }
        mirrored = Self.blocksEdits(leftHanded: leftHanded, pose: pose)
        measured = (key, pose, geometry)
    }

    /// Whether a mirrored mesh turns the typed fields off: only when the
    /// engine's exact transform is unknown (the same rule as `StudioPlacementContext.blocked`).
    nonisolated static func blocksEdits(leftHanded: Bool?, pose: StudioPlacementPose) -> Bool {
        leftHanded == true && !pose.fromMatrix
    }

    /// The object name's width before the bar starts to shorten it (calm drift B4).
    static let minimumNameWidth: CGFloat = 160

    /// An uneven scale has no single percentage to type.
    static let mixedScaleReason = "Sizes differ per axis. Use the Scale tool for each axis."

    /// Editable values share the settings' quiet filled tiles. The name and
    /// object actions keep their places at either end.
    private func bar(nameWidth: CGFloat?, scrollValues: Bool = false) -> some View {
        HStack(spacing: StudioSpace.x4) {
            filamentMenu(nameWidth: nameWidth)
            StudioBarDivider()
            if scrollValues {
                ScrollView(.horizontal) { transformFields.fixedSize() }
                    .frame(height: StudioSize.minimumTarget)
            } else {
                transformFields
            }
            StudioBarDivider()
            StudioIconButton("Clone", symbol: StudioObjectBar.cloneSymbol, shortcut: "⌘D", identifier: "object.duplicate", action: duplicate)
                .popover(isPresented: $choosingCopies) { copiesPopover }
                .sheet(isPresented: $partBooleanOpen) { StudioObjectBooleanSheet(model: model, partsOf: object.id) }
            StudioIconButton("Delete object", symbol: "trash", pressedTint: StudioColor.dangerText,
                             identifier: "tool.delete") {
                if let delete { delete() } else { Task { _ = await StudioCanvasDeletion.deleteObject(model, object) } }
            }
            // Reserve the existing 44-point target within every candidate.
            Color.clear
                .frame(width: StudioSize.iconButton, height: StudioSize.iconButton)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
        .padding(StudioSpace.x4)
        .frame(minHeight: StudioCanvasInsets.bottomBarHeight)
        .fixedSize(horizontal: !scrollValues, vertical: true)
        .studioChrome()
    }

    private var transformFields: some View {
        HStack(spacing: StudioSpace.x4) {
            StudioBarField(label: "X", unit: "mm", showsUnit: false, value: pose.offset.x - plateOrigin.x,
                           limit: StudioPlacementLimits.maximumValue, width: 54, identifier: "selection.x", resetToken: fieldReset,
                           rejected: reject, filled: true, expands: false) { move(x: $0) }
                .disabled(mirrored)
            StudioBarField(label: "Y", unit: "mm", showsUnit: false, value: pose.offset.y - plateOrigin.y,
                           limit: StudioPlacementLimits.maximumValue, width: 54, identifier: "selection.y", resetToken: fieldReset,
                           rejected: reject, filled: true, expands: false) { move(y: $0) }
                .disabled(mirrored)
            StudioBarField(symbol: "arrow.trianglehead.clockwise.rotate.90", label: "Rotation", unit: "°",
                           value: yaw, digits: 0...1, width: StudioBarField.rotationValueWidth, identifier: "selection.rotation", resetToken: fieldReset,
                           rejected: reject, filled: true, expands: false) { rotate(toYaw: $0) }
                .disabled(mirrored)
            StudioBarField(label: "Scale", unit: "%", value: pose.scale.x * 100, digits: 0...1, minimum: 1,
                           limit: StudioPlacementLimits.maximumScaleFactor * 100, width: StudioBarField.scaleValueWidth,
                           identifier: "selection.scale", resetToken: fieldReset, rejected: reject, filled: true, expands: false,
                           shownText: pose.isUniformScale ? nil : "Mixed") { resize(percent: $0) }
                .disabled(mirrored)
                // Say why instead of greying out silently.
                .studioDisabledReason(pose.isUniformScale ? nil : Self.mixedScaleReason)
        }
    }

    private var objectMenuContext: StudioBarObjectMenuDescriptor.Context {
        StudioBarObjectMenuDescriptor.context(model: model, objectID: object.id, mirrored: mirrored, measuring: measuring,
                                              hasCut: cut != nil, hasPaste: paste != nil)
    }

    private var moreMenu: some View {
        let context = objectMenuContext
        let selectedInstanceID = model.selectedInstanceID
        let scope = StudioBarObjectMenuDescriptor.Scope(projectID: context.shared.projectID,
            generation: context.shared.generation, documentRevision: context.shared.documentRevision, objectID: object.id)
        let live = context.shared.objects.first { $0.id == object.id } ?? object
        let description = StudioBarObjectMenuDescriptor(object: live, context: context)
        return StudioBarObjectMenuPresenter(scope: scope, entries: description.entries,
            actions: description.intents.map { id, expected in
                (id, { if model.selectedInstanceID == selectedInstanceID { self.dispatchObjectMenuAction(scope: scope, id: id, expected: expected) } })
            }.reduce(into: [:]) { $0[$1.0] = $1.1 },
            enabled: context.shared.initialized && !context.shared.busy && !context.measuring &&
                     !context.multiple && context.selectedID == object.id)
    }

    private func dispatchObjectMenuAction(scope: StudioBarObjectMenuDescriptor.Scope, id: String,
                                          expected: StudioBarObjectMenuDescriptor.Intent) {
        guard let live = StudioBarObjectMenuDescriptor.resolve(id: id, expected: expected, scope: scope,
                                                               context: objectMenuContext) else { return }
        switch live.intent {
        case .copy: Task { await model.copySelection() }
        case .cut: cut?()
        case .paste: paste?()
        case .rename: renameText = live.object.name; renaming = true
        case .unlink: Task { await model.unlinkCut(live.object) }
        case .lay: layOnLargestFace()
        case .center: run(explain: true) { $0.centered() }
        case .drop: run(explain: true) { $0.droppedToBed() }
        case .fit: run(explain: true) { $0.fittedToPlate() }
        case .exact: openExact()
        case .cloneSeveral: choosingCopies = true
        case .fillPlate: Task { await model.fillPlateWithCopies() }
        case .boolean: partBooleanOpen = true
        case .layerHeight: model.enterCanvasMode(.layerHeight)
        case .units(let conversion): Task { await model.convertUnits(live.object, conversion) }
        case .flush(let option, let on):
            Task { await model.setObjectSettings(live.object, set: [option.key: on ? "1" : "0"]) }
        case .copySettings: model.copySettings(of: live.object)
        case .pasteSettings: Task { await model.pasteSettings(into: live.object) }
        case .common(let intent):
            switch intent {
            case .orient: Task { await model.orient(live.object) }
            case .mirror(let axis): Task { await model.mirror(live.object, axis: axis) }
            case .addVolume(let kind, let shape): Task { await model.addVolume(kind, shape: shape, to: live.object) }
            case .file(let kind, let svg):
                model.volumeFileRequest = StudioVolumeFileRequest(kind: kind, objectID: live.object.id, svg: svg)
            case .text: model.textRequest = StudioTextRequest(objectID: live.object.id)
            case .addRange: Task { await model.addLayerRange(live.object) }
            case .split(let toParts): Task { await model.split(live.object, toParts: toParts) }
            case .simplify(let percent): Task { await model.simplify(live.object, keep: Double(percent) / 100) }
            case .simplifyPanel: model.openSimplify(live.object)
            case .subdivide:
                let request = StudioSubdivisionIntent(object: live.object)
                if request.requiresConfirmation { subdivision = .init(scope: scope, intent: request) }
                else { request.run(on: model) }
            case .brimEars:
                if model.selectedObjectID != live.object.id { model.selectObject(live.object.id) }
                model.enterCanvasMode(.brimEars)
            case .exportSTL: Task { await model.prepareSTLExport(live.object) }
            case .adaptive(let reset): Task { await model.adaptiveLayers(live.object, reset: reset) }
            // Only the deliberately shared value trees enter this namespace.
            // The parity test pins the supported common intents and paths.
            case .rename, .clone, .delete, .center, .move, .rotate, .scale, .moveToPlate, .filament, .printable, .repair, .reorder: return
            }
        }
    }

    /// Clone's own symbol, unlike Add's "plus.square" (backlog §12 look-alike icons).
    static let cloneSymbol = "square.on.square"

    /// "Clone several…": how many copies, placed in free spots on the plate.
    private var copiesPopover: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Stepper(value: $cloneCount, in: 1...StudioClonePlacement.maximumCopies) {
                Text("Copies: \(cloneCount)").studioFont(.body).monospacedDigit().foregroundStyle(StudioColor.textPrimary)
            }
            .frame(minHeight: StudioSize.minimumTarget)
            .accessibilityIdentifier("selection.clone.count")
            HStack {
                Button("Cancel", role: .cancel) { choosingCopies = false }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.studioQuiet)
                Spacer()
                Button("Clone \(cloneCount)") {
                    choosingCopies = false
                    let copies = cloneCount
                    Task { await model.duplicateSelected(copies: copies) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.studioPrimary)
                .accessibilityIdentifier("selection.clone.confirm")
            }
        }
        .padding(StudioSpace.x16)
        .frame(width: 280)
        .presentationCompactAdaptation(.popover)
    }

    private var sizeText: String {
        object.dimensions.map { $0.formatted(.number.precision(.fractionLength(0...1))) }.joined(separator: " × ") + " mm"
    }

    /// Display only: the stored name keeps its extension.
    private var displayName: String { StudioDisplayFormat.objectTitle(object.name) }

    private func filamentMenu(nameWidth: CGFloat?) -> some View {
        let value = colors.value(at: max(0, object.filament - 1))
        return Menu {
            Section("Filament") {
                ForEach(Array(model.selection.filaments.enumerated()), id: \.offset) { index, name in
                    Button {
                        Task { await model.setFilament(index + 1, for: object) }
                    } label: {
                        let title = "\(index + 1) · " + (model.catalog.filaments.first { $0.name == name }?.displayName ?? name)
                        if object.filament == index + 1 { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            }
        } label: {
            HStack(spacing: StudioSpace.x8) {
                StudioFilamentChip(number: object.filament, color: value, size: StudioSize.swatchLarge)
                if let nameWidth {
                    Text(displayName)
                        .studioFont(.rowLabel)
                        .foregroundStyle(StudioColor.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: nameWidth, alignment: .leading)
                }
            }
            .padding(.leading, StudioSpace.x8)
            .padding(.trailing, StudioSpace.x12)
            .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        // No box inside the capsule: a quiet press fill only.
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), capsule: true))
        .help(displayName + " · " + sizeText + " · change filament")
        .accessibilityLabel(displayName + ", filament \(object.filament)")
        .accessibilityValue(sizeText)
        .accessibilityHint("Changes the filament")
        .accessibilityIdentifier("selection.filament")
    }

    @ViewBuilder private var menuItems: some View {
        // Desktop's Copy, Cut and Paste as one compact row (the clipboard outlives the project).
        ControlGroup {
            Button("Copy", systemImage: "doc.on.doc") { Task { await model.copySelection() } }
                .accessibilityIdentifier("selection.copy")
            if let cut {
                Button("Cut", systemImage: StudioCanvasContextMenu.clipboardCutSymbol, action: cut)
                    .disabled(!model.canCut)
                    .accessibilityIdentifier("selection.cut")
            }
            if let paste {
                Button("Paste", systemImage: "doc.on.clipboard", action: paste)
                    .disabled(!model.canPaste)
                    .accessibilityIdentifier("selection.paste")
            }
        }
        // Desktop's Invalidate cut info: needed before Clone, Split and other edits on a cut half.
        if object.cutLinked {
            Button("Unlink cut parts", systemImage: "link.badge.plus") { Task { await model.unlinkCut(object) } }
                .accessibilityIdentifier("selection.unlinkCut")
        }
        Section {
            Button("Auto orient", systemImage: "rotate.3d") { Task { await model.orient(object) } }
            Button("Lay on largest face", systemImage: "square.bottomthird.inset.filled") { layOnLargestFace() }
                .disabled(mirrored)
                .accessibilityIdentifier("placement.bar.layOnFace")
            Menu("Mirror", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                Button("Along X axis") { Task { await model.mirror(object, axis: 0) } }
                Button("Along Y axis") { Task { await model.mirror(object, axis: 1) } }
                Button("Along Z axis") { Task { await model.mirror(object, axis: 2) } }
            }
            .accessibilityIdentifier("selection.mirror")
            // Rotate and Scale are on the canvas toolbar; the menu stays one page.
            Menu("Place on plate", systemImage: "scope") {
                Button("Center on plate", systemImage: "scope") { run(explain: true) { $0.centered() } }
                    .disabled(mirrored)
                    .accessibilityIdentifier("placement.bar.center")
                Button("Drop to plate", systemImage: "arrow.down.to.line") { run(explain: true) { $0.droppedToBed() } }
                    .disabled(abs(object.bottom) < 0.001 || mirrored)
                    .accessibilityIdentifier("placement.bar.drop")
                Button("Scale to fit plate", systemImage: "arrow.up.backward.and.arrow.down.forward") {
                    run(explain: true) { $0.fittedToPlate() }
                }
                .disabled(mirrored)
                .accessibilityIdentifier("placement.bar.fit")
            }
            Button("Exact position & size…", systemImage: "slider.horizontal.3", action: openExact)
                .accessibilityIdentifier("selection.exact")
        }
        StudioAddVolumeMenu(model: model, object: object)
        // The less frequent tools in one place, so the menu fits on screen.
        Menu("Tools", systemImage: "wrench.and.screwdriver") {
            // Center on plate and Scale to fit plate live once, under Place on plate.
            StudioSplitMenu(model: model, object: object)
            StudioSimplifyMenu(model: model, object: object)
            StudioSubdivideButton(model: model, object: object)
            // Desktop's Mesh Boolean, part mode: needs two solid parts.
            Button("Mesh boolean…", systemImage: "square.on.square.intersection.dashed") { partBooleanOpen = true }
                .disabled(object.volumes.filter { $0.kind == .part }.count < 2)
                .accessibilityIdentifier("selection.boolean")
            StudioBrimEarsButton(model: model, object: object)
            Menu("Layer height", systemImage: StudioCanvasMode.layerHeight.symbol) {
                Button("Variable layer height", systemImage: StudioCanvasMode.layerHeight.symbol) { model.enterCanvasMode(.layerHeight) }
                    .accessibilityIdentifier("selection.layerHeight")
                Button("Adaptive layer height", systemImage: "wand.and.stars") { Task { await model.adaptiveLayers(object) } }
                    .accessibilityIdentifier("selection.adaptive")
                Button("Reset layer height", systemImage: "arrow.counterclockwise") {
                    Task { await model.adaptiveLayers(object, reset: true) }
                }
                .disabled(!object.adaptiveLayers)
            }
            StudioExportSTLButton(model: model, object: object)
            // Desktop's Convert from inch / meter (models drawn in other units) and Restore.
            let conversions = StudioModel.UnitConversion.allCases.filter { $0.applies(to: object) }
            if !conversions.isEmpty && !object.cutLinked {
                Menu("Units", systemImage: "ruler") {
                    ForEach(conversions) { conversion in
                        Button(conversion.title) { Task { await model.convertUnits(object, conversion) } }
                    }
                }
                .accessibilityIdentifier("selection.units")
            }
            // Desktop's Flush options: where a filament change's purge goes.
            // Shown on plates with several filaments; they need the prime tower.
            if model.plateUsesSeveralFilaments(for: object) {
                Menu("Flush options", systemImage: "drop.halffull") {
                    ForEach(StudioFlushOption.allCases) { option in
                        Toggle(option.title, isOn: Binding(
                            get: { model.objectSettingIsOn(option.key, for: object) },
                            set: { on in Task { await model.setObjectSettings(object, set: [option.key: on ? "1" : "0"]) } }))
                    }
                }
                .disabled(!(model.effectiveSettings["enable_prime_tower"] == "1" || model.effectiveSettings["enable_prime_tower"] == "true"))
                .accessibilityIdentifier("selection.flush")
            }
            // Desktop's Copy / Paste Process Settings: this object's own settings.
            Section {
                Button("Copy process settings", systemImage: "doc.on.doc") { model.copySettings(of: object) }
                    .disabled(object.ownSettings.isEmpty)
                    .accessibilityIdentifier("selection.copySettings")
                Button("Paste process settings", systemImage: "doc.on.clipboard") { Task { await model.pasteSettings(into: object) } }
                    .disabled(model.settingsClipboard.isEmpty)
                    .accessibilityIdentifier("selection.pasteSettings")
            }
        }
        .accessibilityIdentifier("selection.tools")
    }

    // MARK: Edits (each one undoable engine transform)

    /// The live first instance's placement, measured from the meshes the
    /// canvas draws, on the plate that instance sits on.
    private func placement() -> StudioPlacementContext? {
        guard let live = model.objects.first(where: { $0.id == object.id }), let first = model.editingInstance(for: live) else { return nil }
        let pose = StudioPlacementPose(instance: first)
        // Normally ready from the background measurement; built here only if
        // the mesh or pose changed since.
        let shownKey = meshKey + (model.displayMeshSampled ? "|sampled" : "")
        let geometry = measured.flatMap { $0.key == shownKey && $0.pose == pose && first.id == instance?.id ? $0.geometry : nil }
            ?? StudioPlacementGeometry.make(meshes: model.meshes, objectID: live.id, instanceID: first.id,
                                            pose: pose, sampled: model.displayMeshSampled)
        return StudioPlacementContext(pose: pose, geometry: geometry,
                                      bed: model.placementBed(objectID: live.id, instanceID: first.id),
                                      extruders: model.placementExtruders(for: live),
                                      reportedBounds: first.reportedPlacementBox)
    }

    /// Runs an action on the live placement; a blocked placement says why.
    private func run(explain: Bool = false, _ action: (StudioPlacementContext) -> StudioPlacementPlan?) {
        guard let context = placement() else { fieldReset += 1; return }
        if let block = context.blocked {
            notice = Notice(text: block == .unmeasured ? Self.unmeasuredNote : block.message, revision: nil)
            fieldReset += 1
            return
        }
        commit(action(context), explain: explain)
    }

    /// A result Bambu would warn about (off the plate, over its edge, too
    /// tall, in a single-nozzle strip), or a whole-object action measured on a
    /// simplified display mesh, is applied and then explained above the bar
    /// with Undo (research line 59), instead of asking first.
    private func commit(_ plan: StudioPlacementPlan?, explain: Bool = false) {
        guard let plan, let first = model.objects.first(where: { $0.id == object.id }).flatMap({ model.editingInstance(for: $0) }) else {
            fieldReset += 1
            return
        }
        // The approximate-mesh caveat is not repeated here: the canvas already
        // says "Reduced display detail" (backlog §12).
        let reasons = plan.newIssues.map(\.message)
        let change = StudioViewportTransform(objectID: object.id, instanceID: first.id, offset: plan.pose.offsetArray,
                                             rotation: plan.pose.rotationArray, scale: plan.pose.scaleArray)
        notice = nil
        Task {
            let applied = await model.transform(change)
            fieldReset += 1
            if applied && !reasons.isEmpty {
                notice = Notice(text: reasons.joined(separator: " "), revision: model.profileRevision)
            }
        }
    }

    /// Typed X / Y are plate-relative; the engine moves in world coordinates.
    private func move(x: Double? = nil, y: Double? = nil) {
        run { context in
            let origin = context.bed.origin
            return context.moved(to: SIMD3(x.map { $0 + origin.x } ?? context.pose.offset.x,
                                           y.map { $0 + origin.y } ?? context.pose.offset.y, context.pose.offset.z))
        }
    }

    private func rotate(toYaw degrees: Double) {
        run { $0.yawed(to: degrees) }
    }

    /// Uniform size in percent around the object's centre (Bambu's do_scale).
    private func resize(percent: Double) {
        guard percent > 0 else { return }
        run { $0.scaled(to: SIMD3(repeating: percent / 100)) }
    }

    /// Lay on face with the largest convex-hull face (GLGizmoFlatten ranking).
    private func layOnLargestFace() {
        guard let context = placement(), let first = model.objects.first(where: { $0.id == object.id }).flatMap({ model.editingInstance(for: $0) }) else { return }
        if let block = context.blocked {
            notice = Notice(text: block == .unmeasured ? Self.unmeasuredNote : block.message, revision: nil)
            return
        }
        let buffers = StudioPlacementGeometry.buffers(meshes: model.meshes, objectID: object.id, instanceID: first.id)
        let pose = context.pose, sampled = model.displayMeshSampled
        measuring = true
        Task {
            let analysis = await Task.detached(priority: .userInitiated) {
                StudioPlacementAnalysis.compute(key: "", buffers: buffers, pose: pose, sampled: sampled)
            }.value
            measuring = false
            // The object may have changed while measuring; start again then.
            guard let live = model.objects.first(where: { $0.id == object.id }).flatMap({ model.editingInstance(for: $0) }),
                  StudioPlacementPose(instance: live) == pose else { return }
            guard let analysis, analysis.hullAvailable else {
                notice = Notice(text: "This object is flat, so it has no faces to lay on.", revision: nil)
                return
            }
            guard let face = analysis.faces.first else {
                notice = Notice(text: StudioPlacementFlatten.tooSmallWarning, revision: nil)
                return
            }
            var current = context
            current.geometry = analysis.geometry
            guard current.restingFace(in: analysis.faces) != 0 else {
                notice = Notice(text: Self.alreadyFlatNote, revision: nil)
                return
            }
            commit(current.laidOnFace(face), explain: true)
        }
    }
}

/// A compact 44 pt value typed in place (the mockup's X / Y / Scale: the
/// label inside, no − / +). It applies on Return or when focus leaves.
/// `filled` gives a quiet tile; `expands` lets card fields fill their column
/// while object-bar fields keep a compact width. Focus and rejected edits
/// have a visible ring in either presentation.
struct StudioBarField: View {
    // The compact object footer needs room for a signed one-decimal angle
    // and a three-digit percentage; the unit has its own separate label.
    static let rotationValueWidth: CGFloat = 68
    static let scaleValueWidth: CGFloat = 64
    var symbol: String? = nil
    let label: String
    let unit: String
    /// The unit is spoken always; drawn only when set (the mockup omits "mm").
    var showsUnit = true
    let value: Double
    var digits: ClosedRange<Int> = 0...1
    var minimum: Double? = nil
    /// Largest magnitude accepted (Bambu clamps position and size to 9,999.99).
    var limit: Double? = nil
    var width: CGFloat = 46
    let identifier: String
    /// Changing it shows the current value again (e.g. after a declined edit).
    var resetToken = 0
    /// Told what is allowed when a typed value is refused (the field also flashes red).
    var rejected: ((String) -> Void)? = nil
    /// A quiet `raised` tile instead of the bare field (fields on a card).
    var filled = false
    var expands = true
    /// Shown instead of the number and its unit (the Scale tile's "Mixed");
    /// the owner keeps the field disabled while it is set.
    var shownText: String? = nil
    let commit: (Double) -> Void

    @State private var text = ""
    @State private var refused = false
    @State private var focused = false
    @Environment(\.isEnabled) private var isEnabled
    /// The value grows with Dynamic Type, so its box does too (capped at 2×).
    @ScaledMetric(relativeTo: .subheadline) private var textScale: CGFloat = 1

    init(symbol: String? = nil, label: String, unit: String, showsUnit: Bool = true, value: Double,
         digits: ClosedRange<Int> = 0...1, minimum: Double? = nil, limit: Double? = nil, width: CGFloat = 46,
         identifier: String, resetToken: Int = 0, rejected: ((String) -> Void)? = nil, filled: Bool = false, expands: Bool = true,
         shownText: String? = nil, commit: @escaping (Double) -> Void) {
        self.symbol = symbol; self.label = label; self.unit = unit; self.showsUnit = showsUnit; self.value = value
        self.digits = digits; self.minimum = minimum; self.limit = limit; self.width = width; self.identifier = identifier
        self.resetToken = resetToken; self.rejected = rejected; self.filled = filled; self.expands = expands
        self.shownText = shownText; self.commit = commit
    }

    /// "Scale: 1 to 100,000 %" — what a refused value should have been.
    static func allowedRange(label: String, unit: String, minimum: Double?, limit: Double?) -> String {
        func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...2))) }
        let suffix = StudioDisplayFormat.unitSuffix(unit)
        switch (minimum, limit) {
        case let (low?, high?): return "\(label): \(number(low)) to \(number(high))\(suffix)"
        case let (nil, high?): return "\(label): \(number(-high)) to \(number(high))\(suffix)"
        case let (low?, nil): return "\(label): \(number(low))\(suffix) or more"
        default: return "\(label): type a number"
        }
    }

    private var spokenLabel: String {
        switch unit {
        case "mm": return label + " position in millimeters"
        case "%": return label + " in percent"
        case "°": return label + " in degrees"
        default: return label
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: StudioRadius.control, style: .continuous)
        HStack(spacing: StudioSpace.x8) {
            Group {
                if let symbol {
                    StudioSymbol(symbol, size: 14, relativeTo: .footnote, weight: .semibold)
                } else {
                    Text(label).studioFont(.footnote)
                }
            }
            .foregroundStyle(isEnabled ? StudioColor.textPrimary : StudioColor.textDisabled)
            // The short label never gives way to the number (a narrow tile squeezed "X" to a sliver).
            .fixedSize()
            .accessibilityHidden(true)
            // A filled tile stretches to its cell: label left, value right.
            if filled && expands { Spacer(minLength: 0) }
            HStack(spacing: StudioDisplayFormat.unitSuffix(unit).hasPrefix(" ") ? StudioSpace.x4 : 0) {
                field
                // ° and % sit right after the number.
                if showsUnit && shownText == nil {
                    Text(unit)
                        .studioFont(.value)
                        .foregroundStyle(isEnabled ? StudioColor.textPrimary : StudioColor.textDisabled)
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal, StudioSpace.x8)
        .frame(maxWidth: filled && expands ? .infinity : nil, minHeight: StudioSize.minimumTarget, maxHeight: StudioSize.minimumTarget)
        .background(filled && !expands ? StudioColor.control : (filled || focused) ? StudioColor.raised : Color.clear, in: shape)
        .overlay {
            if refused || focused {
                shape.strokeBorder(refused ? StudioColor.dangerText : StudioColor.textPrimary.opacity(0.6), lineWidth: 1.5)
            } else if filled && !expands {
                // The floating bar itself uses the raised colour. A distinct
                // fill and quiet edge keep these editable tiles visible on it.
                shape.strokeBorder(StudioColor.fieldBorder, lineWidth: 0.5)
            }
        }
        .task(id: refused) {
            guard refused else { return }
            try? await Task.sleep(for: .seconds(2))
            refused = false
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .help(label)
        .onAppear { text = shownText ?? formatted(value) }
        .onChange(of: value) { _, newValue in if !focused { text = shownText ?? formatted(newValue) } }
        .onChange(of: shownText) { _, newText in if !focused { text = newText ?? formatted(value) } }
        .onChange(of: resetToken) { _, _ in if !focused { text = shownText ?? formatted(value) } }
    }

    private var field: some View {
        StudioNumericField(text: $text, title: spokenLabel, identifier: identifier,
                           allowsNegative: minimum.map { $0 < 0 } ?? true,
                           placeholderOverride: label,
                           compactFontSize: StudioFont.value.size * min(textScale, 2),
                           isFocused: $focused,
                           onEditingEnded: { finalText in
                               // Set the local focus state before synchronous
                               // owner normalization/reset, even if UIKit's
                               // queued focus publication is later dismantled.
                               focused = false
                               apply(finalText)
                           })
            .frame(width: width * min(textScale, 2), height: StudioSize.minimumTarget)
    }

    private func formatted(_ number: Double) -> String {
        StudioDisplayFormat.number(number, digits: digits)
    }

    /// Commits only a real change: leaving or confirming an untouched field,
    /// or typing the value already shown, does nothing (like Bambu's
    /// rounded-value cache in GizmoObjectManipulation), so no rounded value
    /// is ever applied by accident.
    private func apply(_ finalText: String) {
        if let shownText { text = shownText; return }
        let shown = formatted(value)
        guard finalText != shown else { return }
        let parsed = StudioPlacementFormat.number(finalText)
        guard let parsed, minimum.map({ parsed >= $0 }) ?? true, limit.map({ abs(parsed) <= $0 }) ?? true else {
            text = shown
            refused = true
            rejected?(Self.allowedRange(label: label, unit: unit, minimum: minimum, limit: limit))
            return
        }
        if let displayed = StudioPlacementFormat.number(shown), abs(parsed - displayed) < 1e-9 { text = shown; return }
        commit(parsed)
    }
}

/// Desktop's Flush options (FREQ_SETTINGS_BUNDLE_FFF "Flush options"), in its menu order.
enum StudioFlushOption: String, CaseIterable, Identifiable {
    case infill = "flush_into_infill", object = "flush_into_objects", support = "flush_into_support"
    var id: String { rawValue }
    var key: String { rawValue }
    var title: String {
        switch self {
        case .infill: return "Flush into objects' infill"
        case .object: return "Flush into this object"
        case .support: return "Flush into objects' support"
        }
    }
}
