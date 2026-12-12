import SwiftUI
import simd

// The Prepare canvas chrome (redesign spec 2.3): Bambu Studio's labelled top
// toolbar, the plate-edge buttons on the right, and the "Deleted … · Undo"
// banner that replaces delete confirmations for anything Undo can restore
// (spec §5.1).

// MARK: - Top toolbar (2.3.1)

/// One tool on the canvas toolbar. The toolbar is data-driven: `StudioView`
/// builds the list, so tools owned by other specs (Lay on face mode, Cut,
/// Paint, Select multiple) appear by adding items, without editing this file.
struct StudioCanvasToolItem: Identifiable {
    enum Kind {
        case action(() -> Void)
        /// A tool that opens a menu (Add). The view is the menu's content.
        case menu(AnyView)
        /// A tap runs the action; a long press opens the menu (Arrange and its options).
        case split(() -> Void, AnyView)
    }

    /// The accessibility identifier, e.g. `tool.orient`.
    let id: String
    let title: String
    let symbol: String
    /// Shown in the pointer help, e.g. "Orient (Q)". Only set it when the shortcut works.
    var shortcut: String? = nil
    /// A mode that is on (Lay on face, Select multiple).
    var active = false
    /// Why the tool can't be used now; nil = enabled.
    var reason: String? = nil
    /// A hairline goes before this tool: it opens a new group (spec: [Add] | [Orient, Arrange] | [Move …]).
    var startsGroup = false
    /// A short visible label where the title is too long to show (plate-edge buttons).
    var caption: String? = nil
    let kind: Kind
}

/// Bambu's top canvas toolbar with labels: one centred chrome capsule
/// (radius 20, calm Main.dc.html), 4 pt padding, 66 × 58 tools with 12 pt
/// labels and hairlines between the tool groups. Prefer labels for all tools,
/// then the most common import and placement tools on a compact canvas.
/// The narrowest layout scrolls sideways, fading at the edges.
struct StudioCanvasToolbar: View {
    let items: [StudioCanvasToolItem]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(items: [StudioCanvasToolItem]) {
        self.items = items
    }

    /// The capsule's corner radius (Main.dc.html: a 60 pt capsule with radius 20).
    static let radius: CGFloat = 20
    /// Width of the fade at either end of a scrolling strip.
    static let fade: CGFloat = 20

    var body: some View {
        let size: StudioToolButton.Size = dynamicTypeSize.isAccessibilitySize ? .icon : .labeled
        ViewThatFits(in: .horizontal) {
            strip(size)
                .fixedSize()
                .studioChrome(radius: Self.radius)
            if size == .labeled && dynamicTypeSize <= .large {
                strip(.icon, labelPlacement: true)
                    .fixedSize()
                    .studioChrome(radius: Self.radius)
                strip(.icon)
                    .fixedSize()
                    .studioChrome(radius: Self.radius)
            }
            scrollingStrip(size)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tools")
        .accessibilityIdentifier("canvas.toolbar")
    }

    private func strip(_ size: StudioToolButton.Size, labelPlacement: Bool = false) -> some View {
        HStack(spacing: StudioSpace.toolGap) {
            ForEach(items) { item in
                let showName = labelPlacement && ["tool.add", "tool.move", "tool.rotate", "tool.scale", "tool.layOnFace"].contains(item.id)
                if item.startsGroup && item.id != items.first?.id { groupDivider(size) }
                tool(item, size: showName ? .labeled : size)
            }
        }
        .padding(StudioSpace.x4)
    }

    /// The labelled strip in a sideways scroll: every label stays readable at
    /// large text, and the ends fade so it reads as "more this way".
    private func scrollingStrip(_ size: StudioToolButton.Size) -> some View {
        ScrollView(.horizontal) {
            strip(size).padding(.horizontal, Self.fade - StudioSpace.x4)
        }
        .scrollIndicators(.hidden)
        .mask {
            HStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: Self.fade)
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: Self.fade)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .studioChrome(radius: Self.radius)
    }

    /// The spec's hairline between tool groups (2 pt each side, so the 13 tools still fit).
    private func groupDivider(_ size: StudioToolButton.Size) -> some View {
        StudioBarDivider(height: size == .labeled ? 36 : 24)
            .padding(.horizontal, StudioSpace.x2)
    }

    @ViewBuilder private func tool(_ item: StudioCanvasToolItem, size: StudioToolButton.Size) -> some View {
        switch item.kind {
        case .action(let action):
            StudioToolButton(item.title, symbol: item.symbol, size: size, shortcut: item.shortcut,
                             active: item.active, reason: item.reason, identifier: item.id, action: action)
        case .menu(let content):
            StudioToolMenu(item.title, symbol: item.symbol, size: size, shortcut: item.shortcut,
                           active: item.active, reason: item.reason, identifier: item.id) { content }
        case .split(let action, let content):
            // A tap acts at once; a long press or secondary click shows the options.
            StudioToolButton(item.title, symbol: item.symbol, size: size, shortcut: item.shortcut,
                             active: item.active, reason: item.reason, identifier: item.id, action: action)
                .contextMenu { content }
                .menuOrder(.fixed)
        }
    }
}

/// Builds the Prepare toolbar's items from plain values, so the order and
/// the disabled reasons are unit-tested without a model.
enum StudioCanvasTools {
    struct Context: Equatable {
        var hasObjects: Bool
        /// The selected object's name; nil when nothing is selected.
        var selectedName: String?
        var busy: Bool
        var canAddPlate: Bool
        /// Set when the whole canvas is blocked (e.g. the settings sheet is open).
        var blockedReason: String? = nil
        /// The canvas tool that is on; its toolbar button shows as active.
        var activeMode: StudioCanvasMode = .select
        /// Touch Select multiple is on.
        var selectMultipleOn = false
    }

    struct Actions {
        var addMenu: AnyView
        var addPlate: () -> Void
        var orient: () -> Void
        var arrange: () -> Void
        /// Turns the Move, Rotate, Scale or Lay on face canvas tool on or off.
        var transform: (StudioTransformTool) -> Void
        /// Turns the Measure tool on or off (nil hides it).
        var measure: (() -> Void)? = nil
        /// Turns Variable layer height on or off (nil hides it).
        var layerHeight: (() -> Void)? = nil
        /// Turns Cut on or off (nil hides it).
        var cut: (() -> Void)? = nil
        /// Opens paint mode (nil hides it).
        var paint: (() -> Void)? = nil
        /// Turns touch Select multiple on or off (nil hides it).
        var selectMultiple: (() -> Void)? = nil
        /// Arrange's long-press options (StudioArrangeMenu); a plain tap still arranges all.
        var arrangeMenu: AnyView? = nil
    }

    static let busyReason = "Wait for the current task to finish"
    static let noObjectsReason = "Add an object first"
    static let selectReason = "Select an object first"
    static let plateLimitReason = "A project can have at most \(StudioPlateLayout.maximumPlates) plates"

    /// The tools in mockup order: Add, Add plate, Orient, Arrange, Move, Rotate,
    /// Scale, Lay on face. Cut, Paint and Text are left out until their
    /// commands exist (spec §5 and 2.3.1: hidden, never faked).
    static func prepare(_ context: Context, actions: Actions) -> [StudioCanvasToolItem] {
        let blocked = context.blockedReason ?? (context.busy ? busyReason : nil)
        let needsObjects = blocked ?? (context.hasObjects ? nil : noObjectsReason)
        let needsSelection = blocked ?? (context.selectedName == nil ? selectReason : nil)
        var items = [
            StudioCanvasToolItem(id: "tool.add", title: "Add", symbol: "plus.square", reason: blocked, kind: .menu(actions.addMenu)),
            StudioCanvasToolItem(id: "plate.add", title: "Add plate", symbol: "rectangle.badge.plus",
                                 reason: blocked ?? (context.canAddPlate ? nil : plateLimitReason), kind: .action(actions.addPlate)),
            StudioCanvasToolItem(id: "tool.orient", title: "Orient", symbol: "rotate.3d", reason: needsObjects, startsGroup: true,
                                 kind: .action(actions.orient)),
            StudioCanvasToolItem(id: "tool.arrange", title: "Arrange", symbol: "square.grid.2x2", reason: needsObjects,
                                 kind: actions.arrangeMenu.map { .split(actions.arrange, $0) } ?? .action(actions.arrange)),
        ]
        // Desktop puts Variable layer height after Arrange, before the gizmos.
        if let layerHeight = actions.layerHeight {
            // The short label keeps every tool labelled on the canvas and
            // doesn't repeat the "Layer height" setting; the mode itself
            // keeps desktop's "Variable layer height".
            items.append(StudioCanvasToolItem(id: "tool.layerHeight", title: "Variable layers",
                                              symbol: StudioCanvasMode.layerHeight.symbol,
                                              active: context.activeMode == .layerHeight, reason: needsSelection,
                                              kind: .action(layerHeight)))
        }
        let transforms: [(StudioTransformTool, String, String)] = [
            (.move, "tool.move", "Move"),
            (.rotate, "tool.rotate", "Rotate"),
            (.scale, "tool.scale", "Scale"),
            (.layOnFace, "tool.layOnFace", "Lay on face"),
        ]
        for (tool, id, title) in transforms {
            let mode = StudioCanvasMode(tool)
            items.append(StudioCanvasToolItem(id: id, title: title, symbol: mode.symbol, shortcut: mode.shortcut.map { String($0).uppercased() },
                                              active: context.activeMode == mode, reason: needsSelection,
                                              startsGroup: tool == .move, kind: .action { actions.transform(tool) }))
        }
        // Desktop's gizmo order: … Lay on face, Cut, … Measure.
        if let cut = actions.cut {
            items.append(StudioCanvasToolItem(id: "tool.cut", title: "Cut", symbol: StudioCanvasMode.cut.symbol, shortcut: "C",
                                              active: context.activeMode == .cut, reason: needsSelection, kind: .action(cut)))
        }
        // Desktop's painting gizmos (supports L, colour N, seam P) as one tool.
        if let paint = actions.paint {
            items.append(StudioCanvasToolItem(id: "tool.paint", title: "Paint", symbol: StudioCanvasMode.paint.symbol,
                                              active: context.activeMode == .paint, reason: needsSelection, kind: .action(paint)))
        }
        // Measure reads any part of the plate, so it needs objects, not a selection.
        if let measure = actions.measure {
            items.append(StudioCanvasToolItem(id: "tool.measure", title: "Measure", symbol: "ruler", shortcut: "U",
                                              active: context.activeMode == .measure,
                                              reason: context.blockedReason ?? (context.hasObjects ? nil : noObjectsReason),
                                              kind: .action(measure)))
        }
        // Touch multi-select (spec lay-on-face-and-multiselect §2.3); Cmd/Shift-click works without it.
        if let selectMultiple = actions.selectMultiple {
            items.append(StudioCanvasToolItem(id: "tool.selectMultiple", title: "Multi-select", symbol: "checkmark.rectangle.stack",
                                              active: context.selectMultipleOn,
                                              reason: context.blockedReason ?? (context.hasObjects ? nil : noObjectsReason),
                                              kind: .action(selectMultiple)))
        }
        return items
    }
}

// MARK: - Plate-edge buttons (2.3.2)

/// Plate-scoped actions on the canvas's right edge. Full labels distinguish
/// these from the project toolbar; accessibility text sizes use 48 pt icons.
/// Delete remains in the plate chip menu, where Undo can restore it.
struct StudioPlateEdgeBar: View {
    @ObservedObject var model: StudioModel
    let openSettings: (Int) -> Void
    var deleted: ((String) -> Void)? = nil
    /// Set when the whole canvas is blocked (e.g. the settings sheet is open).
    var blockedReason: String? = nil

    var body: some View {
        let layout = model.plateLayout
        let plate = layout.activePlate
        let items = Self.items(plate: plate, busy: model.busy, blockedReason: blockedReason)
        VStack(alignment: .trailing, spacing: StudioSpace.x8) {
            ForEach(items) { item in
                StudioToolButton(item.title, symbol: item.symbol, size: .plateEdge, active: item.active,
                                 reason: item.reason, identifier: item.id, caption: item.caption) { run(item.id, plate: plate) }
                    .accessibilityValue(item.id == "plate.edge.lock" ? (plate.locked ? "Locked" : "Unlocked") : "")
            }
        }
        .accessibilityElement(children: .contain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(plate.displayName + " tools")
        .accessibilityIdentifier("plate.edge")
    }

    static let lockedReason = "Unlock the plate first"
    static let emptyReason = "This plate is empty"

    /// The buttons and their states, from plain values (unit-tested).
    static func items(plate: StudioPlate, busy: Bool, blockedReason: String? = nil) -> [StudioCanvasToolItem] {
        let blocked = blockedReason ?? (busy ? StudioCanvasTools.busyReason : nil)
        let none: () -> Void = {}
        return [
            StudioCanvasToolItem(id: "plate.edge.arrange", title: "Arrange plate", symbol: "square.grid.2x2",
                                 reason: blocked ?? (plate.locked ? lockedReason : (plate.isEmpty ? emptyReason : nil)),
                                 caption: "Arrange plate", kind: .action(none)),
            StudioCanvasToolItem(id: "plate.edge.lock", title: plate.locked ? "Unlock plate" : "Lock plate", symbol: plate.locked ? "lock.fill" : "lock.open",
                                 active: plate.locked, reason: blocked, caption: plate.locked ? "Unlock" : "Lock", kind: .action(none)),
            StudioCanvasToolItem(id: "plate.edge.settings", title: "Plate settings", symbol: "gearshape",
                                 reason: blocked, caption: "Plate settings", kind: .action(none)),
        ]
    }

    private func run(_ id: String, plate: StudioPlate) {
        switch id {
        case "plate.edge.arrange":
            Task {
                let before = model.profileRevision
                let usedAdaptivePacking = await model.arrangePlate(plate.index)
                if model.profileRevision != before && !usedAdaptivePacking { deleted?("Arranged \(plate.displayName)") }
            }
        case "plate.edge.lock": Task { await model.setPlateLocked(plate.index, !plate.locked) }
        case "plate.edge.settings": openSettings(plate.index)
        default: break
        }
    }
}

// MARK: - Deletes without a question (spec §5.1)

/// Deletes that Undo can restore happen at once. Each returns the banner text
/// ("Deleted Cube") when the engine removed the item, or nil when it refused.
@MainActor enum StudioCanvasDeletion {
    static func deleteObject(_ model: StudioModel, _ object: StudioObject) async -> String? {
        guard !model.busy else { return nil }
        await model.delete(object)
        guard model.error == nil, !model.objects.contains(where: { $0.id == object.id }) else { return nil }
        return "Deleted " + (object.name.isEmpty ? "the object" : object.name)
    }

    static func deletePlate(_ model: StudioModel, _ index: Int) async -> String? {
        guard let plate = model.plateLayout.plate(index), model.plateLayout.canDelete, !model.busy else { return nil }
        let before = model.plateLayout.count
        let notice = model.plateNotice
        await model.deletePlate(index)
        guard model.error == nil, model.plateLayout.count < before else { return nil }
        // One message instead of two: the moved-objects notice joins the banner.
        if model.plateNotice != notice { model.plateNotice = nil }
        return bannerText(plate: plate, destination: model.plateLayout.activePlate.displayName)
    }

    static func bannerText(plate: StudioPlate, destination: String) -> String {
        switch plate.objectCount {
        case 0: return "Deleted \(plate.displayName)"
        case 1: return "Deleted \(plate.displayName). Its object moved to \(destination)."
        default: return "\(plate.displayName) deleted. \(plate.objectCount) objects moved to \(destination)."
        }
    }
}

/// What the Undo banner shows; it is only valid while the project is still
/// at the revision the delete produced, so Undo never undoes a later edit.
struct StudioUndoNotice: Equatable, Identifiable {
    let id = UUID()
    let text: String
    let revision: UInt64

    @MainActor init(_ text: String, model: StudioModel) {
        self.text = text
        self.revision = model.profileRevision
    }
}

/// "Deleted Cube · Undo" for about 6 seconds (stays while VoiceOver or Switch
/// Control runs). ⌘Z works too; any later edit hides it.
struct StudioUndoBanner: View {
    @ObservedObject var model: StudioModel
    @Binding var notice: StudioUndoNotice?

    /// UI tests get longer so a loaded simulator can still reach Undo.
    static let seconds: Double = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] == nil ? 6 : 30

    var body: some View {
        if let current = notice, model.profileRevision == current.revision {
            StudioCanvasNotice(current.text, identifier: "undo.banner",
                               undo: model.canUndo ? { notice = nil; Task { await model.undo() } } : nil,
                               dismiss: { notice = nil })
                .disabled(model.busy)
                .task(id: current.id) {
                    guard !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else { return }
                    try? await Task.sleep(for: .seconds(Self.seconds))
                    if !Task.isCancelled, notice?.id == current.id { notice = nil }
                }
        }
    }
}

/// A one-line canvas message on floating chrome: the text, an optional Undo or
/// one action button ("Restore to inches"), and a 44 pt close button. Used for
/// the Undo banner, the plate notice and the placement notice above the object bar.
/// Identifiers: `identifier`, `identifier.undo`, `identifier.action`, `identifier.dismiss`.
struct StudioCanvasNotice: View {
    let text: String
    let identifier: String
    let undo: (() -> Void)?
    /// One small secondary button; it runs, then the notice dismisses itself.
    let action: StudioNoticeAction?
    let dismiss: () -> Void
    @State private var running = false

    init(_ text: String, identifier: String, undo: (() -> Void)? = nil, action: StudioNoticeAction? = nil,
         dismiss: @escaping () -> Void) {
        self.text = text
        self.identifier = identifier
        self.undo = undo
        self.action = action
        self.dismiss = dismiss
    }

    var body: some View {
        HStack(spacing: StudioSpace.x4) {
            HStack(spacing: StudioSpace.x8) {
                StudioSymbol("info.circle", size: 16, relativeTo: .subheadline, color: StudioColor.textSecondary)
                Text(text)
                    .studioFont(.rowLabel)
                    .foregroundStyle(StudioColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, StudioSpace.x8)
            .frame(minHeight: StudioSize.minimumTarget)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(identifier)
            if let undo {
                StudioNoticeTextButton("Undo", identifier: identifier + ".undo", action: undo)
                    .help("Undo (⌘Z)")
            }
            if let action {
                Button {
                    running = true
                    Task {
                        await action.run()
                        running = false
                        dismiss()
                    }
                } label: {
                    Text(action.title)
                }
                .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, height: 32))
                .disabled(running)
                .accessibilityIdentifier(identifier + ".action")
            }
            StudioIconButton("Dismiss", symbol: "xmark", tint: StudioColor.textTertiary, identifier: identifier + ".dismiss", action: dismiss)
        }
        .padding(.leading, StudioSpace.x16)
        .padding(.trailing, StudioSpace.x2)
        .studioChrome(radius: StudioRadius.panel)
        .accessibilityElement(children: .contain)
    }
}

/// A quiet text button inside a canvas notice (Undo, Select): neutral, semibold,
/// never green (green is only for the one primary action).
struct StudioNoticeTextButton: View {
    let title: String
    let identifier: String
    let action: () -> Void

    init(_ title: String, identifier: String, action: @escaping () -> Void) {
        self.title = title
        self.identifier = identifier
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .studioFont(.bodyStrong)
                .foregroundStyle(StudioColor.textPrimary)
                .padding(.horizontal, StudioSpace.x12)
                .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.control))
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Undo names (backlog §11)

/// The names of the project's undo steps, oldest first ("Delete Cube"). The
/// core keeps the steps themselves and reports only whether Undo and Redo are
/// possible, so this follows each committed edit and trims itself whenever the
/// core says a side is empty. The lay-on-face spec's `StudioUndoBridge`
/// (§5.3) can take these names over unchanged when it lands.
struct StudioUndoHistory: Equatable {
    private(set) var undoNames: [String] = []
    private(set) var redoNames: [String] = []
    /// The core keeps 50 steps (DocumentSession::State::undo_depth).
    static let depth = 50

    var undoName: String? { undoNames.last }
    var redoName: String? { redoNames.last }
    var undoTitle: String { undoName.map { "Undo " + $0 } ?? "Undo" }
    var redoTitle: String { redoName.map { "Redo " + $0 } ?? "Redo" }

    mutating func committed(_ name: String) {
        undoNames.append(name)
        if undoNames.count > Self.depth { undoNames.removeFirst(undoNames.count - Self.depth) }
        redoNames.removeAll()
    }
    mutating func didUndo() { if let name = undoNames.popLast() { redoNames.append(name) } }
    mutating func didRedo() { if let name = redoNames.popLast() { undoNames.append(name) } }
    /// After every snapshot: a side the core reports empty has no names either.
    mutating func reconcile(canUndo: Bool, canRedo: Bool) {
        if !canUndo && !undoNames.isEmpty { undoNames.removeAll() }
        if !canRedo && !redoNames.isEmpty { redoNames.removeAll() }
    }
    mutating func clear() { undoNames.removeAll(); redoNames.removeAll() }
    /// The core dropped its newest step without a Redo (Cancel in the Simplify panel).
    mutating func droppedNewest() { _ = undoNames.popLast() }

    /// Called for every committed core mutation. Undo and redo move names
    /// themselves; opening a project starts a new history.
    mutating func record(_ request: [String: Any], objects: [StudioObject], plates: StudioPlateLayout) {
        guard let command = request["command"] as? String else { return }
        switch command {
        case "undo", "redo": return
        case "open", "calibrate", "new_project", "restore_empty_project": clear()
        default: committed(Self.name(for: request, objects: objects))
        }
    }

    /// A short name for a core edit, with the object's name where there is one.
    static func name(for request: [String: Any], objects: [StudioObject]) -> String {
        let command = request["command"] as? String ?? ""
        let object = (request["object_id"] as? String).flatMap { id in objects.first { $0.id == id } }
        let objectName = object.map { $0.name.isEmpty ? "Object" : $0.name }
        func named(_ verb: String) -> String { objectName.map { verb + " " + $0 } ?? verb }
        let plateNumber = (request["plate"] as? Int).map { $0 + 1 }
        switch command {
        case "transform":
            if let object, let instanceID = request["instance_id"] as? String,
               let instance = object.instances.first(where: { $0.id == instanceID }) {
                if let scale = Self.numbers(request["scale"]), !Self.same(scale, instance.scale, tolerance: 1e-6) { return named("Scale") }
                if let rotation = Self.numbers(request["rotation_degrees"]), !Self.sameAngles(rotation, instance.rotation) { return named("Rotate") }
            }
            return named("Move")
        case "duplicate": return named("Clone")
        case "paste_objects": return "Paste"
        case "invalidate_cut": return named("Unlink Cut")
        case "convert_units":
            switch request["type"] as? String {
            case "from_inch": return named("Convert from Inch")
            case "to_inch": return named("Restore to Inch")
            case "from_meter": return named("Convert from Meter")
            default: return named("Restore to Meter")
            }
        case "delete": return named("Delete")
        case "add_primitive": return "Add " + ((request["kind"] as? String)?.capitalized ?? "Shape")
        case "arrange": return (request["scope"] as? String) == "plate" ? "Arrange Plate" : "Arrange"
        case "orient": return named("Auto Orient")
        case "lay_on_face": return named("Lay Flat")
        case "custom_gcode_set":
            switch request["type"] as? String {
            case "pause": return "Add Pause"
            case "filament_change": return "Change Filament at Layer"
            default: return "Edit Layer G-code"
            }
        case "custom_gcode_delete": return "Delete Layer Marker"
        case "custom_gcode_clear": return "Delete Layer Markers"
        case "mirror": return named("Mirror")
        case "object_filament": return objectName.map { "Change Filament of " + $0 } ?? "Change Filament"
        case "printable": return (request["printable"] as? Bool ?? true) ? named("Include") : named("Exclude")
        case "rename": return named("Rename")
        case "adaptive_layers": return (request["reset"] as? Bool ?? false) ? "Reset Layer Height" : "Adaptive Layer Height"
        case "cut": return named("Cut")
        case "split": return (request["to"] as? String) == "parts" ? "Split to Parts" : "Split to Objects"
        case "assemble": return "Merge Objects"
        case "merge_parts": return "Merge Parts"
        case "simplify": return named("Simplify")
        case "repair_mesh": return named("Repair")
        case "reorder_object": return objectName.map { "Reorder " + $0 } ?? "Reorder"
        case "subdivide": return named("Subdivide")
        case "replace_volume": return named("Replace with STL")
        case "add_text": return "Add Text"
        case "edit_text": return "Edit Text"
        case "edit_svg": return "Edit SVG"
        case "add_svg": return "Add SVG"
        case "brim_ears":
            switch request["action"] as? String {
            case "add": return "Add Brim Ear"
            case "remove": return "Remove Brim Ear"
            case "auto": return "Auto Brim Ears"
            default: return "Remove Brim Ears"
            }
        case "mesh_boolean":
            switch request["operation"] as? String {
            case "union": return "Unite Parts"
            case "difference": return "Subtract Part"
            default: return "Intersect Parts"
            }
        case "measure_assemble":
            switch request["action"] as? String {
            case "parallel": return "Make Faces Parallel"
            case "center": return "Center Faces"
            case "distance": return "Set Face Distance"
            case "flip": return "Flip by Face"
            case "rotate": return "Rotate Around Face"
            default: return "Snap Points Together"
            }
        case "mesh_boolean_parts":
            switch request["operation"] as? String {
            case "union": return "Unite Parts"
            case "difference": return "Subtract Parts"
            default: return "Intersect Parts"
            }
        case "mesh_boolean_objects":
            switch request["operation"] as? String {
            case "union": return "Unite Objects"
            case "difference": return "Subtract Objects"
            default: return "Intersect Objects"
            }
        case "layer_range":
            switch request["action"] as? String {
            case "add": return "Add Height Range"
            case "delete": return "Delete Height Range"
            default: return "Change Height Range"
            }
        case "add_volume":
            let kind = StudioVolumeKind.allCases.first { $0.wire == request["type"] as? String } ?? .part
            return kind.addTitle.prefix(1).uppercased() + kind.addTitle.dropFirst()
        case "delete_volume": return ((request["volume_ids"] as? [Any])?.count ?? 1) > 1 ? "Delete Parts" : "Delete Part"
        case "volume_type": return "Change Part Type"
        case "volume_transform": return "Move Part"
        case "volume_filament": return "Change Part Filament"
        case "rename_volume": return "Rename Part"
        case "paint_end": return StudioPaintKind(rawValue: request["kind"] as? String ?? "")?.undoName ?? "Paint"
        case "layer_height_stroke": return "Edit Layer Height"
        case "layer_height_smooth": return "Smooth Layer Height"
        case "plate_add": return "Add Plate"
        case "plate_delete": return plateNumber.map { "Delete Plate \($0)" } ?? "Delete Plate"
        case "plate_rename": return "Rename Plate"
        case "plate_move": return plateNumber.map { "Move Plate \($0)" } ?? "Move Plate"
        case "plate_lock": return (request["locked"] as? Bool ?? true) ? "Lock Plate" : "Unlock Plate"
        case "plate_settings": return "Change Plate Settings"
        case "prime_tower_transform": return "Move Prime Tower"
        case "move_to_plate": return named("Move") + (plateNumber.map { " to Plate \($0)" } ?? "")
        case "append": return "Import"
        case "batch":
            // One undo step for several edits: "Clone Cube ×3", "Auto Orient All".
            if let label = request["label"] as? String { return label }
            let ops = request["ops"] as? [[String: Any]] ?? []
            guard let first = ops.first else { return "Change Objects" }
            let single = name(for: first, objects: objects)
            return ops.count > 1 ? single + " ×\(ops.count)" : single
        case "profiles", "routing": return "Change Presets"
        default: return "Change Settings"
        }
    }

    private static func numbers(_ value: Any?) -> [Double]? {
        if let doubles = value as? [Double] { return doubles }
        return (value as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue }
    }
    private static func same(_ a: [Double], _ b: [Double], tolerance: Double) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) <= tolerance * max(1, abs($1)) }
    }
    private static func sameAngles(_ a: [Double], _ b: [Double]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { lhs, rhs in
            let turn = (lhs - rhs).truncatingRemainder(dividingBy: 360)
            return min(abs(turn), 360 - abs(turn)) < 0.05
        }
    }
}

// MARK: - Parts over the plate edge (backlog §12)

/// Desktop keeps a warning on the canvas while a part is not wholly on a
/// plate, selected or not. Slicing refuses such a plate, so this says so
/// first, names the part and selects it on request. The canvas tints the
/// same parts orange (StudioViewport).
struct StudioOffPlateNotice: View {
    @ObservedObject var model: StudioModel
    /// Hidden until the set of parts changes.
    @State private var dismissed: [String]?

    /// Objects with an instance that is not wholly on any plate, in list order.
    static func offPlate(_ objects: [StudioObject], plates: [StudioPlate]) -> [StudioObject] {
        let beds = plates.filter { $0.size.x > 0 && $0.size.y > 0 }
            .map { (origin: SIMD2<Float>(Float($0.origin.x), Float($0.origin.y)), size: SIMD2<Float>(Float($0.size.x), Float($0.size.y))) }
        guard !beds.isEmpty else { return [] }
        return objects.filter { object in
            object.instances.contains { instance in
                guard let low = instance.boundsMin, let high = instance.boundsMax, low.count >= 2, high.count >= 2 else { return false }
                return !StudioViewportPlacement.isOnAPlate(minimum: SIMD2(Float(low[0]), Float(low[1])),
                                                            maximum: SIMD2(Float(high[0]), Float(high[1])), plates: beds)
            }
        }
    }

    static func text(_ parts: [StudioObject]) -> String {
        guard let first = parts.first else { return "" }
        let name = first.name.isEmpty ? "A part" : first.name
        return parts.count == 1 ? "\(name) is over the plate edge. Move it onto the plate to slice."
            : "\(parts.count) parts are over the plate edge. Move them onto the plate to slice."
    }

    var body: some View {
        let parts = Self.offPlate(model.objects, plates: model.plateLayout.plates)
        let ids = parts.map(\.id)
        if !parts.isEmpty, dismissed != ids {
            HStack(spacing: StudioSpace.x4) {
                HStack(spacing: StudioSpace.x8) {
                    StudioSymbol("exclamationmark.triangle.fill", size: 16, relativeTo: .subheadline, color: StudioColor.warning)
                    Text(Self.text(parts))
                        .studioFont(.rowLabel)
                        .foregroundStyle(StudioColor.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, StudioSpace.x8)
                .frame(minHeight: StudioSize.minimumTarget)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("placement.offPlate")
                // Select the next one each time, so every part can be reached.
                if let target = parts.first(where: { $0.id != model.selectedObjectID }) ?? parts.first,
                   target.id != model.selectedObjectID || parts.count > 1 {
                    StudioNoticeTextButton("Select", identifier: "placement.offPlate.select") {
                        Task { await model.focus(objectID: target.id) }
                    }
                    .disabled(model.busy)
                    .accessibilityLabel("Select " + (target.name.isEmpty ? "the part" : target.name))
                }
                StudioIconButton("Dismiss", symbol: "xmark", tint: StudioColor.textTertiary,
                                 identifier: "placement.offPlate.dismiss") { dismissed = ids }
            }
            .padding(.leading, StudioSpace.x16)
            .padding(.trailing, StudioSpace.x2)
            .studioChrome(radius: StudioRadius.panel)
            .accessibilityElement(children: .contain)
            .frame(maxWidth: 560)
        }
    }
}

// MARK: - Canvas context menu (backlog §4)

/// The long-press / secondary-click menu on the Prepare canvas. On a part it
/// offers that part's tools (lay-on-face spec 2.7 order, single object); on
/// the empty bed it offers what adds to the plate. A second route only: every
/// item is also on the toolbar, the object bar or the object list.
@MainActor enum StudioCanvasContextMenu {
    struct Actions {
        var clone: () -> Void
        var delete: () -> Void
        var openTool: (StudioTransformTool) -> Void
        var importModel: () -> Void
        /// Desktop's Cut and Paste, with the Undo banner.
        var cut: () -> Void = {}
        var paste: () -> Void = {}
    }

    /// Clipboard Cut's symbol everywhere (menus, bars), so it is never the Cut tool's scissors.
    static let clipboardCutSymbol = "arrow.up.doc.on.clipboard"

    /// The long-press menu's configuration. `.fixed` keeps the items in the
    /// order built here: by default UIKit reverses a menu that opens upwards
    /// so the first item sits nearest the finger.
    static func configuration(_ menu: UIMenu) -> UIContextMenuConfiguration {
        let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
        configuration.preferredMenuElementOrder = .fixed
        return configuration
    }

    static func menu(_ model: StudioModel, objectID: String?, actions: Actions) -> UIMenu? {
        guard model.initialized, !model.busy else { return nil }
        if let objectID {
            guard let object = model.objects.first(where: { $0.id == objectID }) else { return nil }
            return objectMenu(model, object, actions: actions)
        }
        return bedMenu(model, actions: actions)
    }

    private static func objectMenu(_ model: StudioModel, _ object: StudioObject, actions: Actions) -> UIMenu {
        let filaments = model.selection.filaments.enumerated().map { index, name in
            let title = "\(index + 1) · " + (model.catalog.filaments.first { $0.name == name }?.displayName ?? name)
            return UIAction(title: title, state: object.filament == index + 1 ? .on : .off) { _ in
                Task { await model.setFilament(index + 1, for: object) }
            }
        }
        let mirror = ["X", "Y", "Z"].enumerated().map { axis, name in
            UIAction(title: "Along \(name) axis") { _ in Task { await model.mirror(object, axis: axis) } }
        }
        var tools: [UIMenuElement] = [
            UIAction(title: "Lay on face", image: UIImage(systemName: "square.bottomthird.inset.filled")) { _ in actions.openTool(.layOnFace) },
            UIAction(title: "Auto orient", image: UIImage(systemName: "rotate.3d")) { _ in Task { await model.orient(object) } },
            UIMenu(title: "Filament", image: UIImage(systemName: "circle.hexagongrid"), children: filaments),
            UIMenu(title: "Mirror", image: UIImage(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right"), children: mirror),
        ]
        if model.plateLayout.count > 1 {
            let plates = model.plateLayout.plates.map { plate in
                let action = UIAction(title: plate.displayName) { _ in Task { await model.move(object, toPlate: plate.index) } }
                if plate.contains(objectID: object.id) { action.attributes = .disabled }
                return action
            }
            tools.append(UIMenu(title: "Move to plate", image: UIImage(systemName: "arrow.right.square"), children: plates))
        }
        tools.append(UIAction(title: object.printable ? "Don't print" : "Print",
                              image: UIImage(systemName: object.printable ? "eye.slash" : "eye")) { _ in
            Task { await model.setPrintable(!object.printable, for: object) }
        })
        let clone = UIAction(title: "Clone", image: UIImage(systemName: StudioObjectBar.cloneSymbol)) { _ in actions.clone() }
        let delete = UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in actions.delete() }
        // Desktop's Add part / negative part / modifier / blocker / enforcer (spec 2.1).
        let volumes = StudioVolumeKind.allCases.map { kind in
            UIMenu(title: kind.addTitle, subtitle: kind.subtitle, image: UIImage(systemName: kind.symbol),
                   children: StudioVolumeShape.allCases.map { shape in
                       UIAction(title: shape.title, image: UIImage(systemName: shape.symbol)) { _ in
                           Task { await model.addVolume(kind, shape: shape, to: object) }
                       }
                   })
        }
        // Desktop's Copy, Cut and Paste (the clipboard outlives the project).
        let copy = UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in Task { await model.copySelection() } }
        let cut = UIAction(title: "Cut", image: UIImage(systemName: clipboardCutSymbol)) { _ in actions.cut() }
        if !model.canCut { cut.attributes = .disabled }
        let paste = UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { _ in actions.paste() }
        if !model.canPaste { paste.attributes = .disabled }
        return UIMenu(title: object.name.isEmpty ? "Object" : object.name, children: [
            UIMenu(options: .displayInline, children: tools),
            UIMenu(title: "Add to object", image: UIImage(systemName: "plus.square.on.square"), children: volumes),
            UIMenu(options: .displayInline, children: [copy, cut, paste]),
            UIMenu(options: .displayInline, children: [clone, delete]),
        ])
    }

    private static func bedMenu(_ model: StudioModel, actions: Actions) -> UIMenu {
        let shapes = StudioModel.Shape.allCases.map { shape in
            UIAction(title: shape.title, image: UIImage(systemName: shape.symbol)) { _ in Task { await model.addShape(shape) } }
        }
        var items: [UIMenuElement] = [
            UIAction(title: "Import model…", image: UIImage(systemName: "square.and.arrow.down")) { _ in actions.importModel() },
            UIMenu(title: "Add shape", image: UIImage(systemName: "plus.square"), children: shapes),
        ]
        if model.canPaste {
            items.append(UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { _ in actions.paste() })
        }
        let addPlate = UIAction(title: "Add plate", image: UIImage(systemName: "rectangle.badge.plus")) { _ in Task { await model.addPlate() } }
        if !model.plateLayout.canAdd { addPlate.attributes = .disabled }
        items.append(addPlate)
        if model.hasObjects {
            items.append(UIAction(title: "Arrange all plates", image: UIImage(systemName: "square.grid.2x2")) { _ in
                Task { await model.arrangeAll(spacing: StudioArrangeOptions.spacing) }
            })
        }
        return UIMenu(children: items)
    }
}

// MARK: - Arrange options (backlog §12)

/// The arrange options, kept between launches: the gap, "Rotate to fit" (desktop "Auto
/// rotate for arrangement"), "Allow multiple materials on same plate" and "Align to Y axis".
/// Arrange all and Arrange plate send the same ones, as desktop's init_arrange_params does.
enum StudioArrangeOptions {
    static let rotateKey = "studio.arrange.rotate"
    static var rotate: Bool { UserDefaults.standard.bool(forKey: rotateKey) }
    /// Desktop "Allow multiple materials on same plate": on unless switched off.
    static let multiMaterialKey = "studio.arrange.multiMaterial"
    static var multiMaterial: Bool { UserDefaults.standard.object(forKey: multiMaterialKey) as? Bool ?? true }
    /// Desktop "Align to Y axis" (not together with Rotate to fit).
    static let alignYKey = "studio.arrange.alignY"
    static var alignY: Bool { UserDefaults.standard.bool(forKey: alignYKey) && !rotate }
    static let key = "studio.arrange.spacing"
    static let choices: [Double] = [2, 4, 6, 10, 15, 20]
    static let standard = 6.0
    static var usesAutomaticPlatePacking: Bool {
        [key, rotateKey, alignYKey].allSatisfy { UserDefaults.standard.object(forKey: $0) == nil }
    }
    static var spacing: Double {
        let value = UserDefaults.standard.double(forKey: key)
        return choices.contains(value) ? value : standard
    }
}

/// Arrange's long-press menu: all plates, this plate, and the gap.
struct StudioArrangeMenu: View {
    @ObservedObject var model: StudioModel
    @AppStorage(StudioArrangeOptions.key) private var spacing = StudioArrangeOptions.standard
    @AppStorage(StudioArrangeOptions.rotateKey) private var rotate = false
    @AppStorage(StudioArrangeOptions.multiMaterialKey) private var multiMaterial = true
    @AppStorage(StudioArrangeOptions.alignYKey) private var alignY = false

    var body: some View {
        Button(model.plateLayout.count > 1 ? "Arrange all plates" : "Arrange", systemImage: "square.grid.2x2") {
            Task { await model.arrangeAll(spacing: StudioArrangeOptions.spacing) }
        }
        Button("Arrange this plate", systemImage: "square.grid.2x2.fill") {
            Task { await model.arrangePlate() }
        }
        .disabled(model.plateLayout.activePlate.locked)
        Picker("Gap between objects", selection: $spacing) {
            ForEach(StudioArrangeOptions.choices, id: \.self) { value in
                Text(value.formatted(.number.precision(.fractionLength(0))) + " mm").tag(value)
            }
        }
        .pickerStyle(.menu)
        Toggle("Rotate to fit", systemImage: "rotate.right", isOn: $rotate)
        // Desktop's two other arrange options, in its words.
        Toggle("Allow multiple materials on same plate", systemImage: "circle.hexagongrid", isOn: $multiMaterial)
            .accessibilityIdentifier("arrange.multiMaterial")
        Toggle("Align to Y axis", systemImage: "arrow.up.and.down", isOn: $alignY)
            .disabled(rotate) // as desktop: not together with auto rotate
            .accessibilityIdentifier("arrange.alignY")
    }
}

// MARK: - Canvas tools as modes (owner feedback 2026-10-20; lay-on-face spec §2.5, §5.2)

/// One canvas tool at a time, like desktop's gizmos. Select is the default.
/// Move, Rotate and Scale show their handles and a small panel with their
/// fields; Lay on face turns a tap on the part into "put this face down".
/// The lay-on-face spec's paint, cut, measure and text modes add cases here.
enum StudioCanvasMode: Hashable, Sendable {
    case select, move, rotate, scale, layOnFace, cut, paint, measure, layerHeight, brimEars

    init(_ tool: StudioTransformTool) {
        switch tool {
        case .move: self = .move
        case .rotate: self = .rotate
        case .scale: self = .scale
        case .layOnFace: self = .layOnFace
        }
    }

    var title: String {
        switch self {
        case .select: return "Select"
        case .move: return "Move"
        case .rotate: return "Rotate"
        case .scale: return "Scale"
        case .layOnFace: return "Lay on face"
        case .cut: return "Cut"
        case .paint: return "Paint"
        case .measure: return "Measure"
        case .layerHeight: return "Variable layer height"
        case .brimEars: return "Brim ears"
        }
    }
    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .move: return "arrow.up.and.down.and.arrow.left.and.right"
        case .rotate: return "arrow.clockwise"
        case .scale: return "arrow.up.left.and.arrow.down.right"
        case .layOnFace: return "arrow.down.to.line"
        case .cut: return "scissors"
        case .paint: return "paintbrush.pointed"
        case .measure: return "ruler"
        case .layerHeight: return "square.3.layers.3d"
        case .brimEars: return "smallcircle.filled.circle"
        }
    }
    var accessibilityID: String {
        switch self {
        case .select: return "mode.select"
        case .move: return "mode.move"
        case .rotate: return "mode.rotate"
        case .scale: return "mode.scale"
        case .layOnFace: return "mode.layOnFace"
        case .cut: return "mode.cut"
        case .paint: return "mode.paint"
        case .measure: return "mode.measure"
        case .layerHeight: return "mode.layerHeight"
        case .brimEars: return "mode.brimEars"
        }
    }
    /// Desktop's single keys: M, R, S, F, C, U (Variable layer height has none).
    var shortcut: Character? {
        switch self {
        case .select, .layerHeight, .paint, .brimEars: return nil
        case .move: return "m"
        case .rotate: return "r"
        case .scale: return "s"
        case .layOnFace: return "f"
        case .cut: return "c"
        case .measure: return "u"
        }
    }
    /// Rotate also works on a selection; the other transform tools use one object.
    /// Measure can work on any part of the plate.
    var needsSingleObject: Bool { self != .select && self != .measure && self != .rotate }
    var needsObjectSelection: Bool { needsSingleObject || self == .rotate }
    /// Desktop's toolbar order: Variable layer height, then the gizmos.
    static let tools: [StudioCanvasMode] = [.layerHeight, .move, .rotate, .scale, .layOnFace, .cut, .paint, .measure]
}

/// Why a tool can't turn on now, or nil (pure, for tests and tooltips).
func studioCanvasModeBlock(_ mode: StudioCanvasMode, workspace: StudioWorkspace, hasSelection: Bool, busy: Bool,
                           hasObjects: Bool = true) -> String? {
    guard mode != .select else { return nil }
    if workspace != .prepare { return "Open Prepare first" }
    if mode == .measure { return hasObjects ? nil : "Add an object to measure." }
    if busy { return StudioCanvasTools.busyReason }
    if mode.needsObjectSelection && !hasSelection { return StudioCanvasTools.selectReason }
    return nil
}

/// Tracks work already submitted by canvas fields. This does not queue edits:
/// it holds only the latest requested tool destination until those edits finish.
@MainActor final class StudioCanvasFieldCommitBoundary {
    struct Context: Equatable {
        let workspace: StudioWorkspace
        let project: UUID
        let generation: Int
        let revision: UInt64
        let selection: [String]
        let primary: String?
    }

    private var context: Context?
    private var cohort: UInt64 = 0
    private var pending: [UUID: UInt64] = [:]
    private var failed = false
    private var transition: ((UInt64) -> Void)?

    var hasPending: Bool { !pending.isEmpty }

    private var currentHasPending: Bool { pending.values.contains(cohort) }

    private func use(_ next: Context) {
        guard context != next else { return }
        context = next
        cohort &+= 1
        failed = false
        transition = nil
    }

    func begin(context: Context) -> UUID {
        use(context)
        if !currentHasPending { failed = false }
        let id = UUID()
        pending[id] = cohort
        return id
    }

    func finish(_ id: UUID, applied: Bool, revision: UInt64) {
        // A superseded edit still completes under the existing engine guards,
        // but cannot reject navigation requested for a different field source.
        guard let owner = pending.removeValue(forKey: id), owner == cohort else { return }
        failed = failed || !applied
        guard !currentHasPending else { return }
        let next = transition
        transition = nil
        if !failed { next?(revision) }
    }

    /// True means the transition was accepted and will run after the field edit.
    func deferTransition(context: Context, _ action: @escaping (UInt64) -> Void) -> Bool {
        use(context)
        guard currentHasPending else { return false }
        transition = action
        return true
    }

    /// A selection/workspace change or automatic exit supersedes navigation,
    /// but does not undo an already accepted field edit.
    func cancelTransition() { transition = nil }
}

extension StudioModel {
    /// Turns a tool on (or off when it is already on). True also means a tool
    /// change accepted while its current field edit is finishing.
    @discardableResult
    func toggleCanvasMode(_ mode: StudioCanvasMode, afterEntering: (() -> Void)? = nil) -> Bool {
        let destination: StudioCanvasMode = canvasMode == mode ? .select : mode
        return requestCanvasMode(destination, afterEntering: afterEntering)
    }

    private func requestCanvasMode(_ mode: StudioCanvasMode, afterEntering: (() -> Void)? = nil) -> Bool {
        guard studioCanvasModeBlock(mode, workspace: workspace, hasSelection: selectedObject != nil, busy: busy,
                                    hasObjects: hasObjects) == nil else { return false }
        // Native end editing synchronously captures and registers the field
        // commit before a one-object destination can narrow its group.
        guard StudioNumericField.finishCompactEditing() else { return false }
        let sourceMode = canvasMode, sourceWorkspace = workspace
        let selection = selectedObjectIDs, primary = selectedObjectID, instance = selectedInstanceID
        let project = historyProjectID, generation = lane.generation
        let change: (UInt64) -> Void = { [weak self] revision in
            guard let self, self.documentRevision == revision,
                  self.historyProjectID == project, self.lane.generation == generation,
                  self.workspace == sourceWorkspace, self.canvasMode == sourceMode,
                  self.selectedObjectIDs == selection, self.selectedObjectID == primary, self.selectedInstanceID == instance,
                  studioCanvasModeBlock(mode, workspace: self.workspace, hasSelection: self.selectedObject != nil,
                      busy: self.busy, hasObjects: self.hasObjects) == nil else { return }
            if mode != .select {
                self.multiSelectMode = false
                if mode.needsSingleObject, self.isMultiSelection, let primary { self.selectObject(primary) }
            }
            self.canvasMode = mode
            afterEntering?()
        }
        let context = StudioCanvasFieldCommitBoundary.Context(workspace: sourceWorkspace, project: project,
            generation: generation, revision: documentRevision, selection: selection, primary: primary)
        if !canvasFieldCommits.deferTransition(context: context, change) { change(documentRevision) }
        return true
    }

    func exitCanvasMode(commitEditing: Bool = true) {
        if !commitEditing {
            canvasFieldCommits.cancelTransition()
            StudioNumericField.cancelCompactEditing()
            canvasMode = .select
            return
        }
        guard canvasMode != .select else { return }
        _ = requestCanvasMode(.select)
    }

    /// Turns a tool on (never off). The callback runs only after it actually
    /// enters, including when a pending group field edit must complete first.
    @discardableResult
    func enterCanvasMode(_ mode: StudioCanvasMode, afterEntering: (() -> Void)? = nil) -> Bool {
        if canvasMode == mode {
            canvasFieldCommits.cancelTransition()
            afterEntering?()
            return true
        }
        return toggleCanvasMode(mode, afterEntering: afterEntering)
    }

    /// Finish any typed angle first. The same selection and revision checks as
    /// a tool change protect the subsequent, relative world-space half turn.
    func flipCanvasSelection(axis: Int, finished: @escaping () -> Void) {
        guard canvasMode == .rotate, axis == 0 || axis == 1 else { return }
        _ = requestCanvasMode(.rotate) { [weak self] in
            guard let self else { return }
            self.commitCanvasRelativeRotation(byDegrees: 180, axis: axis, selection: self.selectedObjectIDs,
                                              primary: self.selectedObjectID, finished: finished)
        }
    }

    /// Capture the typed relative turn synchronously. The existing rotation
    /// commit still validates exact selection, revision, poses and meshes in
    /// the serial lane; a later task must never discover a different target.
    func commitCanvasRelativeRotation(byDegrees degrees: Double, axis: Int,
                                   selection: [String], primary: String?, finished: @escaping () -> Void) {
        guard selectedObjectIDs == selection, selectedObjectID == primary, !selection.isEmpty,
              degrees.isFinite, abs(degrees.truncatingRemainder(dividingBy: 360)) > 1e-9,
              let changes = StudioPrepareRotation.plans(viewportRotationTargets, axis: axis, degrees: degrees) else {
            finished()
            return
        }
        let commit = StudioViewportRotationCommit(source: viewportRotationSource, transforms: changes.map(\.transform))
        let context = StudioCanvasFieldCommitBoundary.Context(workspace: workspace, project: historyProjectID,
            generation: lane.generation, revision: commit.source.revision, selection: selection, primary: primary)
        let token = canvasFieldCommits.begin(context: context)
        Task {
            let applied = await commitViewportRotation(commit)
            finished()
            canvasFieldCommits.finish(token, applied: applied, revision: documentRevision)
        }
    }

    /// Leaves a one-part tool when nothing is selected any more.
    func canvasModeSelectionChanged() {
        if canvasMode.needsObjectSelection && selectedObject == nil { exitCanvasMode(commitEditing: false) }
    }
}

// MARK: Lay on face picking

/// A flat face of the selected part in world space: its outward normal and a point on it.
struct StudioFacePlane: Equatable, Sendable {
    var normal: SIMD3<Double>
    var point: SIMD3<Double>
}

/// A tap (or hover) on the selected part: where, and the triangle's normal facing the camera.
struct StudioFacePick: Equatable, Sendable {
    var objectID: String
    var instanceID: String
    var point: SIMD3<Double>
    var normal: SIMD3<Double>
}

enum StudioLayOnFacePick {
    /// Within this angle of the tapped triangle a hull face counts (about 25°).
    static let minimumAlignment = 0.9
    /// … and its plane must pass this close to the tapped point (mm).
    static let maximumGap = 2.0

    /// The flat face a pick means: the aligned candidate whose plane passes
    /// nearest the point, or nil when none fits (then the tapped facet itself is used).
    static func choose(_ planes: [StudioFacePlane], for pick: StudioFacePick) -> Int? {
        guard simd_length_squared(pick.normal) > 0 else { return nil }
        let normal = simd_normalize(pick.normal)
        var best: Int?
        var bestGap = Double.infinity
        for (index, plane) in planes.enumerated() where simd_dot(plane.normal, normal) >= minimumAlignment {
            let gap = abs(simd_dot(plane.normal, pick.point - plane.point))
            if gap <= maximumGap, gap < bestGap { best = index; bestGap = gap }
        }
        return best
    }

    /// The plane to highlight and lay down for a pick.
    static func plane(for pick: StudioFacePick, in planes: [StudioFacePlane]) -> StudioFacePlane {
        if let index = choose(planes, for: pick) { return planes[index] }
        let normal = simd_length_squared(pick.normal) > 0 ? simd_normalize(pick.normal) : SIMD3(0, 0, -1)
        return StudioFacePlane(normal: normal, point: pick.point)
    }
}

// MARK: Mode controller

/// Measures the selected part off the main thread and runs the tools' edits.
/// Each edit is one engine transform, so Undo takes it back.
@MainActor final class StudioCanvasModeController: ObservableObject {
    /// The selected part's hull faces and placement geometry, for the pose it was measured in.
    @Published private(set) var analysis: StudioPlacementAnalysis?
    @Published private(set) var measuring = false
    /// The last edit's plate warning, shown in the panel until the next edit.
    @Published var notice: String?

    static func measureKey(_ model: StudioModel) -> String {
        guard let object = model.selectedObject, let instance = model.editingInstance(for: object) else { return "" }
        let meshes = model.meshes.filter { $0.objectID == object.id && $0.instanceID == instance.id && $0.volumeType == 0 }.map(\.id)
        let pose = StudioPlacementPose(instance: instance)
        return ([object.id, instance.id] + meshes + ["\(pose.offsetArray)\(pose.rotationArray)\(pose.scaleArray)",
                                                     model.displayMeshSampled ? "sampled" : ""]).joined(separator: "|")
    }

    /// Builds the hull faces and geometry for the selected part (off the main actor).
    func measure(_ model: StudioModel) async {
        let key = Self.measureKey(model)
        guard !key.isEmpty, let object = model.selectedObject, let instance = model.editingInstance(for: object) else { analysis = nil; return }
        if analysis?.key == key { return }
        let buffers = StudioPlacementGeometry.buffers(meshes: model.meshes, objectID: object.id, instanceID: instance.id)
        let pose = StudioPlacementPose(instance: instance), sampled = model.displayMeshSampled
        measuring = true
        let result = await Task.detached(priority: .userInitiated) {
            StudioPlacementAnalysis.compute(key: key, buffers: buffers, pose: pose, sampled: sampled)
        }.value
        measuring = false
        guard !Task.isCancelled, Self.measureKey(model) == key else { return }
        analysis = result
    }

    /// Geometry built on the main actor while the background analysis is still
    /// running, kept per pose so a re-render doesn't hash every vertex again.
    private var interimGeometry: (key: String, geometry: StudioPlacementGeometry?)?

    /// The selected part's placement now, measured on what the canvas draws.
    func context(_ model: StudioModel) -> StudioPlacementContext? {
        guard let object = model.selectedObject, let instance = model.editingInstance(for: object) else { return nil }
        let pose = StudioPlacementPose(instance: instance)
        let key = Self.measureKey(model)
        let geometry: StudioPlacementGeometry?
        if let measured = analysis, measured.key == key {
            geometry = measured.geometry
        } else if let interim = interimGeometry, interim.key == key {
            geometry = interim.geometry
        } else {
            geometry = StudioPlacementGeometry.make(meshes: model.meshes, objectID: object.id, instanceID: instance.id,
                                                    pose: pose, sampled: model.displayMeshSampled)
            interimGeometry = (key, geometry)
        }
        return StudioPlacementContext(pose: pose, geometry: geometry,
                                      bed: model.placementBed(objectID: object.id, instanceID: instance.id),
                                      extruders: model.placementExtruders(for: object),
                                      reportedBounds: instance.reportedPlacementBox)
    }

    /// The selected part's flat faces in world space (empty until measured).
    func facePlanes(_ model: StudioModel) -> [StudioFacePlane] {
        guard let analysis, let instance = model.selectedInstance else { return [] }
        let pose = StudioPlacementPose(instance: instance)
        guard analysis.facesAreCurrent(for: pose) else { return [] }
        return analysis.faces.map { StudioFacePlane(normal: $0.worldNormal(pose), point: pose.world($0.centroid)) }
    }

    /// Applies the captured owner's plan; only its panel receives the plate warning.
    @discardableResult
    func apply(_ plan: StudioPlacementPlan?, _ model: StudioModel, objectID: String, instanceID: String,
               ownsUI: () -> Bool) async -> Bool {
        guard let plan, !model.busy else { return false }
        if ownsUI() { notice = nil }
        // The plan and its target were captured together before the task began.
        // A later selection changes only where completion feedback belongs.
        let applied = await model.applyPlacement(plan, objectID: objectID, instanceID: instanceID)
        if applied && ownsUI() && !plan.newIssues.isEmpty { notice = plan.newIssues.map(\.message).joined(separator: " ") }
        return applied
    }

    static let alreadyDown = "That face is already on the plate."

    /// A tap on a face: lays the part on it. Returns the Undo banner text, or nil.
    func layOnFace(_ pick: StudioFacePick, _ model: StudioModel) async -> String? {
        guard let object = model.selectedObject, object.id == pick.objectID else { return nil }
        let plane = StudioLayOnFacePick.plane(for: pick, in: facePlanes(model))
        if simd_dot(plane.normal, SIMD3(0, 0, -1)) > 1 - 1e-6 { notice = Self.alreadyDown; return nil }
        // The engine turns the part on its exact hull face (mirrors included).
        notice = nil
        switch await model.layOnFace(objectID: object.id, instanceID: pick.instanceID, normal: plane.normal) {
        case true?: return "Laid flat on the plate"
        case false?: notice = Self.alreadyDown; return nil
        case nil: return nil
        }
    }

    /// The panel's "Lay on largest face".
    func layOnLargestFace(_ model: StudioModel) async -> String? {
        guard let object = model.selectedObject, var context = context(model) else { return nil }
        if let block = context.blocked { notice = block.message; return nil }
        guard let analysis, analysis.key == Self.measureKey(model) else { notice = "Still measuring the part. Try again in a moment."; return nil }
        guard analysis.hullAvailable, let face = analysis.faces.first else {
            notice = analysis.hullAvailable ? StudioPlacementFlatten.tooSmallWarning : "This part is flat, so it has no faces to lay on."
            return nil
        }
        context.geometry = analysis.geometry
        if context.restingFace(in: analysis.faces) == 0 { notice = StudioObjectBar.alreadyFlatNote; return nil }
        guard let instance = model.editingInstance(for: object) else { return nil }
        let normal = face.worldNormal(StudioPlacementPose(instance: instance))
        switch await model.layOnFace(objectID: object.id, instanceID: instance.id, normal: normal) {
        case true?: return "Laid flat on the plate"
        case false?: notice = StudioObjectBar.alreadyFlatNote; return nil
        case nil: return nil
        }
    }
}

// MARK: Mode panel

/// The active tool's slim capsule under the toolbar (calm style draft
/// 2026-10-20): that tool's fields or one instruction, at most two buttons,
/// and Done. Not modal: the canvas, the object bar and the toolbar keep
/// working, and every value applies on Return, at once, as one undo step.
struct StudioCanvasModePanel: View {
    @ObservedObject var model: StudioModel
    @ObservedObject var controller: StudioCanvasModeController
    /// The Measure tool's picks and result (desktop GLGizmoMeasure).
    @ObservedObject var measure: StudioMeasureSession
    /// Variable layer height's brush (desktop layer editing).
    @ObservedObject var layerHeight: StudioLayerHeightSession
    /// The Cut tool's plane and choices (desktop GLGizmoAdvancedCut).
    @ObservedObject var cut: StudioCutSession
    /// Brim ears' size and auto-generate angle (desktop GLGizmoBrimEars).
    @ObservedObject var brimEars: StudioBrimEarsSession
    /// Shows "… · Undo" on the canvas.
    var announce: (String) -> Void = { _ in }
    var scaleBounds: CGRect?
    var scaleToolbarTop: CGFloat = 0
    @State private var lockRatio = true
    @State private var fieldReset = 0
    @AppStorage("studio.rotate.flipHintSeen") private var flipHintSeen = false
    @State private var scaleCardSize = CGSize(width: 376, height: 56)

    static let height: CGFloat = StudioCanvasInsets.bottomBarHeight
    /// Legacy: the capsule fill before `.studioChrome()`; now the `chrome` token.
    static let fill = StudioColor.chrome

    private var mode: StudioCanvasMode { model.canvasMode }

    private struct SelectionOwner: Hashable {
        let objectIDs: [String]
        let primaryID: String?
        let instanceID: String?
    }
    private var selectionOwner: SelectionOwner {
        SelectionOwner(objectIDs: model.selectedObjectIDs, primaryID: model.selectedObjectID, instanceID: model.selectedInstanceID)
    }

    private struct CompletionOwner: Equatable {
        let selection: SelectionOwner
        let mode: StudioCanvasMode
        let workspace: StudioWorkspace
        let project: UUID
        let generation: Int
    }
    private var completionOwner: CompletionOwner {
        CompletionOwner(selection: selectionOwner, mode: mode, workspace: model.workspace,
                        project: model.historyProjectID, generation: model.lane.generation)
    }

    var body: some View {
        // Selection cancellation ends the old native session synchronously.
        // Give the new owner's fields fresh text/focus State as well, even
        // when both owners use the same axis identifiers and displayed zero.
        Group {
            if mode == .scale { scaleWorkspace } else { content }
        }
            .id(selectionOwner)
            .onChange(of: selectionOwner) { _, _ in controller.notice = nil }
    }

    private var scaleWorkspace: some View {
        GeometryReader { geometry in
            let size = geometry.size
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, scaleToolbarTop)
            if let context = controller.context(model), let bounds = scaleBounds, context.box != nil {
                scaleDimensions(context)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { scaleCardSize = $0 }
                    .position(scaleCardPosition(in: size, modelBox: bounds))
            }
        }
    }

    private func scaleCardPosition(in size: CGSize, modelBox: CGRect) -> CGPoint {
        let halfWidth = min(size.width / 2, scaleCardSize.width / 2)
        let halfHeight = scaleCardSize.height / 2
        let edge = StudioCanvasInsets.edge
        let right = modelBox.maxX + halfWidth + edge
        let left = modelBox.minX - halfWidth - edge
        let fitsRight = right + halfWidth + edge < size.width
        let fitsLeft = left - halfWidth - edge > 0
        let x = fitsRight ? right : fitsLeft ? left : modelBox.midX
        let y = fitsRight || fitsLeft ? modelBox.midY : modelBox.maxY + halfHeight + edge
        let leftLimit = min(size.width / 2, halfWidth + edge)
        let topLimit = scaleToolbarTop + halfHeight + 55
        return .init(x: max(leftLimit, min(size.width - leftLimit, x)),
                     y: max(topLimit, min(size.height - halfHeight - 60, y)))
    }

    @ViewBuilder private var content: some View {
        if mode == .measure {
            StudioModeCapsule(identifier: "mode.panel", doneIdentifier: "mode.done", done: { model.exitCanvasMode() }) {
                StudioMeasureFields(session: measure)
            }
            .fixedSize()
            .accessibilityLabel("Measure tool")
        } else if mode != .select, model.selectedObject != nil {
            // Only the placement tools read placement; Cut, Paint, Layer height and
            // Brim ears don't measure (a hull can take seconds on a large part).
            let placementTool = [StudioCanvasMode.move, .rotate, .scale, .layOnFace].contains(mode)
            let context = placementTool ? controller.context(model) : nil
            VStack(spacing: StudioSpace.x8) {
                // The shared tool-mode capsule: symmetric insets, Done as a neutral secondary.
                StudioModeCapsule(identifier: "mode.capsule", doneIdentifier: "mode.done", done: { model.exitCanvasMode() }) {
                    switch mode {
                    case .move: moveFields(context)
                    case .rotate: rotateFields(context)
                    case .scale: scaleFields(context)
                    case .layOnFace: layOnFaceFields
                    case .layerHeight: StudioLayerHeightFields(session: layerHeight)
                    case .cut: StudioCutFields(session: cut, model: model) { model.exitCanvasMode(commitEditing: false) }
                    case .brimEars: StudioBrimEarsFields(session: brimEars, model: model)
                    case .select, .measure, .paint: EmptyView()
                    }
                }
                .disabled(model.busy && mode != .layOnFace && mode != .layerHeight && mode != .cut && mode != .brimEars)
                .fixedSize()
                if let message = context?.blocked?.message ?? controller.notice {
                    Text(message)
                        .studioFont(.footnote)
                        .foregroundStyle(StudioColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                        .accessibilityIdentifier("mode.notice")
                } else if mode == .rotate && !flipHintSeen {
                    Text("Drag the background to orbit the view. Flip turns the model 180°. Use Lay on face for precise placement.")
                        .studioFont(.footnote)
                        .foregroundStyle(StudioColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                        .accessibilityIdentifier("mode.rotate.hint")
                        .onDisappear { flipHintSeen = true }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(mode.title + " tool")
            .accessibilityIdentifier("mode.panel")
            .task(id: placementTool ? StudioCanvasModeController.measureKey(model) : "") {
                if placementTool { await controller.measure(model) }
            }
            .onChange(of: mode) { _, _ in controller.notice = nil }
        }
    }

    /// A quiet text button inside the capsule.
    private func pill(_ title: String, identifier: String, action: @escaping () -> Void) -> some View {
        StudioModePill(title, identifier: identifier, action: action)
    }

    private func field(_ label: String, unit: String, value: Double, minimum: Double? = nil, limit: Double?,
                       identifier: String, commit: @escaping (Double) -> Void) -> some View {
        StudioBarField(label: label, unit: unit, showsUnit: false, value: value, digits: 0...1, minimum: minimum, limit: limit,
                       width: 56, identifier: identifier, resetToken: fieldReset,
                       rejected: { controller.notice = $0 }, commit: commit)
    }

    private func run(_ make: (StudioPlacementContext) -> StudioPlacementPlan?) {
        guard let object = model.selectedObject, let instance = model.editingInstance(for: object),
              let context = controller.context(model) else { return }
        let plan = make(context), owner = completionOwner
        let objectID = object.id, instanceID = instance.id
        let pendingAngle = mode == .rotate ? model.canvasFieldCommits.begin(context: .init(
            workspace: owner.workspace, project: owner.project, generation: owner.generation,
            revision: model.documentRevision, selection: owner.selection.objectIDs, primary: owner.selection.primaryID)) : nil
        Task {
            var applied = false
            defer {
                if let pendingAngle {
                    model.canvasFieldCommits.finish(pendingAngle, applied: applied, revision: model.documentRevision)
                }
            }
            // A project can change before this task reaches the serial lane.
            // Selection changes keep the accepted target; replacement does not.
            guard model.historyProjectID == owner.project, model.lane.generation == owner.generation else { return }
            applied = await controller.apply(plan, model, objectID: objectID, instanceID: instanceID,
                                   ownsUI: { completionOwner == owner })
            if completionOwner == owner { fieldReset += 1 }
        }
    }

    // Move: X / Y on the plate, Z above it.
    @ViewBuilder private func moveFields(_ context: StudioPlacementContext?) -> some View {
        let pose = context?.pose ?? StudioPlacementPose(instance: nil)
        let origin = context?.bed.origin ?? .zero
        field("X", unit: "mm", value: pose.offset.x - origin.x, limit: StudioPlacementLimits.maximumValue, identifier: "mode.move.x") { x in
            run { $0.moved(to: SIMD3(x + $0.bed.origin.x, $0.pose.offset.y, $0.pose.offset.z)) }
        }
        field("Y", unit: "mm", value: pose.offset.y - origin.y, limit: StudioPlacementLimits.maximumValue, identifier: "mode.move.y") { y in
            run { $0.moved(to: SIMD3($0.pose.offset.x, y + $0.bed.origin.y, $0.pose.offset.z)) }
        }
        field("Z", unit: "mm", value: pose.offset.z, limit: StudioPlacementLimits.maximumValue, identifier: "mode.move.z") { z in
            run { $0.moved(to: SIMD3($0.pose.offset.x, $0.pose.offset.y, z)) }
        }
    }

    // Absolute Euler degrees for one object; relative world turns for a group.
    @ViewBuilder private func rotateFields(_ context: StudioPlacementContext?) -> some View {
        let pose = context?.pose ?? StudioPlacementPose(instance: nil)
        let selection = model.selectedObjectIDs, primary = model.selectedObjectID
        let owner = completionOwner
        let group = selection.count > 1
        ForEach(Array(["X", "Y", "Z"].enumerated()), id: \.offset) { axis, name in
            StudioBarField(label: name, unit: "°", showsUnit: true, value: group ? 0 : pose.rotation[axis],
                           digits: 0...1, minimum: -360, limit: 360, width: 64,
                           identifier: "mode.rotate.\(name.lowercased())", resetToken: fieldReset,
                           rejected: { controller.notice = $0 }) { degrees in
                if group {
                    model.commitCanvasRelativeRotation(byDegrees: degrees, axis: axis, selection: selection, primary: primary) {
                        if completionOwner == owner { fieldReset += 1 }
                    }
                } else {
                    run { context in
                        var rotation = context.pose.rotation
                        rotation[axis] = degrees
                        return context.applying(StudioPlacementDraftValues(offset: context.pose.offset,
                            offsetEdited: [false, false, false], rotation: rotation, scale: context.pose.scale, translate: .zero))
                    }
                }
            }
        }
        if group { Text("Relative").studioFont(.caption).foregroundStyle(StudioColor.textSecondary) }
        ForEach(0..<2, id: \.self) { axis in
            let name = axis == 0 ? "X" : "Y"
            pill("Flip \(name) 180°", identifier: "mode.rotate.flip.\(name.lowercased())") {
                model.flipCanvasSelection(axis: axis) {
                    if completionOwner == owner { fieldReset += 1 }
                }
            }
            .disabled(context == nil || context?.blocked != nil)
            .accessibilityHint("Turns the selection 180 degrees around the plate’s \(name) axis.")
        }
    }

    private func scaleDimensions(_ context: StudioPlacementContext) -> some View {
        let pose = context.pose
        let size = context.box?.size ?? .zero
        let axes = StudioPlacementMath.axisPermutation(pose.rotationMatrix)
        let locked = lockRatio || axes == nil
        return HStack(spacing: StudioSpace.x4) {
            ForEach(Array(["Width", "Depth", "Height"].enumerated()), id: \.offset) { axis, name in
                let axisID = ["x", "y", "z"][axis]
                StudioBarField(label: name, unit: "mm", value: size[axis], digits: 0...1, minimum: 0.01,
                               limit: StudioPlacementLimits.maximumValue, width: 74, identifier: "mode.scale." + axisID,
                               resetToken: fieldReset, rejected: { controller.notice = $0 }) { value in
                guard size[axis] > 0 else { return }
                let factor = value / size[axis]
                run { context in
                    var scale = context.pose.scale
                    if locked { scale *= factor } else if let axes { scale[axes[axis]] *= factor }
                    return context.scaled(to: scale)
                }
                }
            }
        }
        .padding(StudioSpace.x4)
        .studioChrome()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mode.scale.dimensions")
    }

    // The ratio lock and percentage stay beside Done while exact sizes follow the part.
    @ViewBuilder private func scaleFields(_ context: StudioPlacementContext?) -> some View {
        let pose = context?.pose ?? StudioPlacementPose(instance: nil)
        let axes = StudioPlacementMath.axisPermutation(pose.rotationMatrix)
        let locked = lockRatio || axes == nil
        let lockReason: String? = axes == nil ? "A tilted part scales evenly; rotate it in 90° steps to scale one axis." : nil
        if pose.isUniformScale {
            field("%", unit: "%", value: pose.scale.x * 100, minimum: 1, limit: StudioPlacementLimits.maximumScaleFactor * 100,
                  identifier: "mode.scale.percent") { percent in
                run { $0.scaled(to: SIMD3(repeating: percent / 100)) }
            }
        }
        Button { lockRatio.toggle() } label: {
            StudioSymbol(locked ? "lock.fill" : "lock.open", size: 16, relativeTo: .body,
                         color: axes == nil ? StudioColor.textDisabled : StudioColor.textPrimary)
                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(lockReason ?? (locked ? "Ratio locked" : "Ratio unlocked"))
        .accessibilityLabel("Lock ratio")
        .accessibilityValue(locked ? "On" : "Off")
        .accessibilityIdentifier("mode.scale.lock")
        .studioDisabledReason(lockReason)
    }

    // Lay on face: one instruction and the largest-face shortcut.
    @ViewBuilder private var layOnFaceFields: some View {
        Text("Tap a flat face to put it on the plate")
            .studioFont(.rowLabel)
            .foregroundStyle(StudioColor.textPrimary)
            .lineLimit(1)
            .padding(.horizontal, StudioSpace.x12)
            .accessibilityIdentifier("mode.layOnFace.hint")
        pill("Largest face", identifier: "mode.layOnFace.largest") {
            Task { if let text = await controller.layOnLargestFace(model) { announce(text) } }
        }
        .disabled(model.busy || controller.measuring)
    }
}

/// A quiet text button inside a tool-mode capsule ("X 90°", "Largest face"):
/// the neutral selected-row fill, never a second primary.
struct StudioModePill: View {
    let title: String
    let identifier: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, identifier: String, action: @escaping () -> Void) {
        self.title = title
        self.identifier = identifier
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .studioFont(.rowLabel)
                .foregroundStyle(isEnabled ? StudioColor.textPrimary : StudioColor.textDisabled)
                .lineLimit(1)
                .padding(.horizontal, StudioSpace.x12)
                .frame(minHeight: StudioSize.minimumTarget)
                .contentShape(Capsule())
        }
        .buttonStyle(StudioPressStyle(fill: .selectedRow, capsule: true))
        .accessibilityIdentifier(identifier)
    }
}
