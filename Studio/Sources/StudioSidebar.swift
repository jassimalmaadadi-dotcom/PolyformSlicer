import Combine
import SwiftUI
import UIKit

/// A native colour well with a real touch-sized control around the small swatch.
private struct StudioFilamentNativeColorWell: UIViewRepresentable {
    @Binding var color: Color
    let enabled: Bool
    let title: String
    let identifier: String
    let value: String

    func makeCoordinator() -> Coordinator { Coordinator(color: $color) }
    func makeUIView(context: Context) -> UIColorWell {
        let well = UIColorWell(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        well.supportsAlpha = false
        well.title = title
        well.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return well
    }
    func updateUIView(_ well: UIColorWell, context: Context) {
        context.coordinator.color = $color
        well.title = title
        well.isAccessibilityElement = true
        well.accessibilityIdentifier = identifier
        well.accessibilityLabel = title
        well.accessibilityValue = value
        well.isEnabled = enabled
        let selected = UIColor(color)
        if well.selectedColor != selected { well.selectedColor = selected }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIColorWell, context: Context) -> CGSize? {
        CGSize(width: 44, height: 44)
    }
    final class Coordinator: NSObject {
        var color: Binding<Color>
        init(color: Binding<Color>) { self.color = color }
        @MainActor @objc func changed(_ sender: UIColorWell) {
            guard sender.isEnabled, let selected = sender.selectedColor else { return }
            color.wrappedValue = Color(uiColor: selected)
        }
    }
}

/// Actions the sidebar hands back to the workspace, which owns the sheets.
struct StudioSidebarActions {
    var openProfiles: (_ section: StudioProfileSection, _ materialIndex: Int, _ adding: Bool, _ printer: String?) -> Void
    var openSync: (StudioPrinterSyncKind) -> Void
    var openSettings: (StudioSettingsScope, Int) -> Void
    var openTransform: (StudioTransformTool) -> Void
    var duplicate: () -> Void
    var importModel: () -> Void
    /// Opens the full settings sheet (every scope) with its search focused.
    /// Nil: the sidebar opens All settings and asks the sheet to focus search.
    var openSettingsSearch: (() -> Void)? = nil
    var openPrinterSetup: (() -> Void)? = nil
    var resizeSidebar: (() -> Void)? = nil
    var sidebarExpanded = false
}

/// The Process section's scope: the whole project or the object list.
enum StudioProcessScope: String, CaseIterable, Hashable {
    case global, objects
    var title: String { self == .global ? "Global" : "Objects" }
}

private struct StudioMergePartsReview {
    let objectID: String
    let projectID: UUID
    let revision: UInt64
}

/// Value-only description shared by the Sidebar ellipsis and long press;
/// no Device/store or presentation reads live in the descriptor.
struct StudioSidebarObjectMenuDescriptor {
    typealias Entry = StudioNativeMenuButton.Entry
    typealias Item = StudioNativeMenuButton.Item

    struct Scope: Hashable {
        let projectID: UUID
        let generation: Int
        let documentRevision: UInt64
        let objectID: String

        func allows(projectID: UUID, generation: Int, documentRevision: UInt64,
                    objects: [StudioObject], initialized: Bool, busy: Bool) -> Bool {
            initialized && !busy && self.projectID == projectID && self.generation == generation &&
                self.documentRevision == documentRevision && objects.filter { $0.id == objectID }.count == 1
        }
    }

    struct Filament {
        let number: Int
        let title: String
        let color: String
    }

    enum Intent: Hashable {
        case rename, clone, delete, center, move, rotate, scale, orient
        case mirror(Int)
        case addVolume(StudioVolumeKind, StudioVolumeShape)
        case file(StudioVolumeKind, svg: Bool)
        case text, addRange
        case split(toParts: Bool)
        case simplify(percent: Int)
        /// The Simplify panel (any amount, with the result on the canvas), and Bambu's mesh repair.
        case simplifyPanel, repair
        /// One step up or down the object list (the print-by-object order).
        case reorder(earlier: Bool)
        case subdivide, brimEars, exportSTL
        case adaptive(reset: Bool)
        case moveToPlate(Int), filament(Int), printable(Bool)
    }

    let entries: [Entry]
    let intents: [String: Intent]

    /// Identical common value trees consumed by the Bar; no presentation/callback owner.
    struct SharedTrees {
        let addVolume: Entry
        let split: Entry
        let simplify: Entry
        let subdivide: Entry
        let brim: Entry
        let exportSTL: Entry
    }
    let shared: SharedTrees

    struct Context {
        var projectID: UUID
        var generation: Int
        var documentRevision: UInt64
        var objects: [StudioObject]
        var initialized: Bool
        var busy: Bool
        var plates: StudioPlateLayout
        var filaments: [Filament]
    }

    struct Resolution {
        let intent: Intent
        let object: StudioObject
    }

    @MainActor static func context(model: StudioModel) -> Context {
        let colors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) ?? []
        let filaments = model.selection.filaments.enumerated().map { index, name in
            Filament(number: index + 1,
                title: "\(index + 1) · " + (model.catalog.filaments.first { $0.name == name }?.displayName ?? name),
                color: colors.indices.contains(index) ? colors[index] : "#808080")
        }
        return Context(projectID: model.historyProjectID, generation: model.lane.generation,
                       documentRevision: model.documentRevision,
                       objects: model.objects, initialized: model.initialized, busy: model.busy,
                       plates: model.plateLayout, filaments: filaments)
    }

    /// A retained action is a request for the displayed operation, never a
    /// license to reinterpret that ID after its object/availability changes.
    @MainActor static func resolve(id: String, expected: Intent, scope: Scope, context: Context) -> Resolution? {
        guard scope.allows(projectID: context.projectID, generation: context.generation,
                           documentRevision: context.documentRevision, objects: context.objects,
                           initialized: context.initialized, busy: context.busy),
              let object = context.objects.first(where: { $0.id == scope.objectID }) else { return nil }
        let current = Self(object: object, plates: context.plates, filaments: context.filaments, order: context.objects)
        let matches = current.entries.flatMap(\.items).filter { $0.id == id }
        guard matches.count == 1, matches[0].enabled, let intent = current.intents[id], intent == expected else { return nil }
        return Resolution(intent: intent, object: object)
    }

    /// `order`: every object in list order (for the List order entries; empty leaves them out).
    @MainActor init(object: StudioObject, plates: StudioPlateLayout, filaments: [Filament], order: [StudioObject] = []) {
        var intents: [String: Intent] = [:]
        func action(_ id: String, _ title: String, _ image: String? = nil,
                    enabled: Bool = true, selected: Bool? = nil, swatch: String? = nil,
                    destructive: Bool = false, intent: Intent) -> Entry {
            intents[id] = intent
            return .action(Item(id: id, title: title, systemImage: image, selected: selected,
                                enabled: enabled, swatchHex: swatch, destructive: destructive,
                                dispatchToken: AnyHashable(intent)))
        }
        func group(_ id: String, _ title: String, _ image: String? = nil,
                   inline: Bool = false, children: [Entry]) -> Entry {
            .group(id: id, title: title, inline: inline, children: children, systemImage: image)
        }
        let solidParts = object.volumes.filter { $0.kind == .part }
        let triangles = solidParts.reduce(0) { $0 + $1.triangleCount }
        let addKinds = StudioVolumeKind.allCases.map { kind -> Entry in
            let prefix = "volume.add." + kind.wire
            let shapes = StudioVolumeShape.allCases.map { shape in
                action(prefix + "." + shape.rawValue, shape.title, shape.symbol, intent: .addVolume(kind, shape))
            }
            return group(prefix, kind.addTitle, kind.symbol, children: [
                group(prefix + ".shapes", kind.subtitle, inline: true, children: shapes),
                action(prefix + ".file", "From File…", "doc", intent: .file(kind, svg: false))
            ])
        }
        let split = group("split", "Split", "square.split.2x1", children: [
            action("split.objects", "To objects", "square.on.square", intent: .split(toParts: false)),
            action("split.parts", "To parts", "square.split.2x1", enabled: solidParts.count <= 1, intent: .split(toParts: true))
        ])
        let simplify = group("simplify", "Simplify", "triangle", children: [
            group("simplify.levels", triangles > 0 ? "\(triangles.formatted()) triangles now" : "", inline: true,
                  children: [75, 50, 25, 10].map { percent in
                action("simplify.\(percent)", "Keep \(percent)%", intent: .simplify(percent: percent))
            }),
            action("simplify.custom", "Choose amount…", "slider.horizontal.3", intent: .simplifyPanel)
        ])
        // Desktop marks a model with mesh errors in the object list; its own repair is offered here.
        let issues = object.meshIssues
        let repair = action("repair", object.hasMeshErrors ? "Repair (\(issues?.errorWords ?? "mesh errors"))" : "Repair",
                            "bandage", enabled: object.hasMeshErrors, intent: .repair)
        let place = StudioObjectOrder.place(of: object.id, objects: order, plates: plates)
        let mates = order.filter { plates.plate(containing: $0.id)?.index == plates.plate(containing: object.id)?.index }.count
        // Only an object with a neighbour on its plate has an order to change (an entry that is not
        // shown must not have an intent either).
        let listOrder: Entry? = mates > 1 ? group("object.order", "List order", "list.number", children: [
            group("object.order.steps", place.map { "Place \($0) of \(mates) · the print-by-object order" } ?? "",
                  inline: true, children: [
                action("object.order.earlier", "Move up", "arrow.up", enabled: (place ?? 1) > 1, intent: .reorder(earlier: true)),
                action("object.order.later", "Move down", "arrow.down", enabled: (place ?? mates) < mates, intent: .reorder(earlier: false))
            ])
        ]) : nil
        let mirror = group("object.mirror", "Mirror", "arrow.left.and.right.righttriangle.left.righttriangle.right",
                           children: ["X", "Y", "Z"].enumerated().map { axis, name in
            action("object.mirror.\(name)", "Along \(name) axis", intent: .mirror(axis))
        })
        let addVolume = group("volume.add", "Add to object", "plus.square.on.square", children: addKinds + [
                action("svg.open", "SVG…", "scribble", intent: .file(.part, svg: true)),
                action("text.open", "Text…", "textformat", intent: .text),
                action("range.add", "Height range modifier", "square.3.layers.3d", intent: .addRange)
            ])
        let subdivide = action("subdivide", "Subdivision mesh (loses paint)", "square.grid.3x3", intent: .subdivide)
        let brim = action("brim.open", "Brim ears…", StudioCanvasMode.brimEars.symbol, intent: .brimEars)
        let exportSTL = action("export.stl", "Export as STL…", "square.and.arrow.up", intent: .exportSTL)
        var roots: [Entry] = [
            group("object.actions", "", inline: true, children: [
                action("object.rename", "Rename…", "pencil", intent: .rename),
                action("object.clone", "Clone", StudioObjectBar.cloneSymbol, intent: .clone),
                action("object.delete", "Delete", "trash", destructive: true, intent: .delete)
            ]),
            addVolume,
            group("object.tools", "Tools", "wrench.and.screwdriver", children: [
                action("object.center", "Center on plate", "dot.scope", intent: .center), split, simplify,
                subdivide,
                repair,
                brim,
                exportSTL
            ]),
            group("object.transforms", "", inline: true, children: [
                action("object.move", "Move", "arrow.up.and.down.and.arrow.left.and.right", intent: .move),
                action("object.rotate", "Rotate", "rotate.right", intent: .rotate),
                action("object.scale", "Scale", "arrow.up.left.and.arrow.down.right", intent: .scale),
                action("object.orient", "Auto orient", "rotate.3d.fill", intent: .orient), mirror
            ]),
            group("object.layers", "Layer height", inline: true, children: [
                action("object.adaptive", "Adaptive layer height", "wand.and.stars", intent: .adaptive(reset: false)),
                action("object.adaptive.reset", "Reset layer height", "arrow.counterclockwise",
                       enabled: object.adaptiveLayers, intent: .adaptive(reset: true))
            ])
        ]
        if let listOrder { roots.append(listOrder) }
        if plates.count > 1 {
            roots.append(group("object.moveToPlate", "Move to plate", "arrow.right.square", children: plates.plates.map { plate in
                action("object.moveToPlate.\(plate.index)", plate.displayName,
                       enabled: !plate.contains(objectID: object.id), intent: .moveToPlate(plate.index))
            }))
        }
        roots.append(group("object.printing", "", inline: true, children: [
            group("object.filaments", "Filament", "circle.hexagongrid", children: filaments.map { filament in
                let current = object.filament == filament.number
                return action("object.filament.\(filament.number)", filament.title,
                              selected: current, swatch: current ? nil : filament.color, intent: .filament(filament.number))
            }),
            action("object.printable", object.printable ? "Don't print" : "Print", object.printable ? "eye.slash" : "eye",
                   intent: .printable(!object.printable))
        ]))
        self.entries = roots
        self.intents = intents
        self.shared = SharedTrees(addVolume: addVolume, split: split, simplify: simplify, subdivide: subdivide, brim: brim, exportSTL: exportSTL)
    }
}

/// Kept independent of the descriptor so a test can mount this exact owner
/// boundary without constructing connection stores or starting an engine.
struct StudioSidebarObjectMenuPresenter: View {
    let scope: StudioSidebarObjectMenuDescriptor.Scope
    let entries: [StudioNativeMenuButton.Entry]
    let actions: [String: () -> Void]
    let name: String
    let enabled: Bool

    var body: some View {
        StudioNativeMenuLabel(entries: entries, actions: actions,
            title: "More for \(name)", value: nil, identifier: "object.menu.\(scope.objectID)", enabled: enabled) {
                StudioSymbol("ellipsis", size: 18, relativeTo: .body, color: StudioColor.textMuted)
                    .frame(width: StudioSize.iconButton, height: StudioSize.iconButton)
                    .contentShape(Rectangle())
            }
            .id(scope)
            .studioIconButton("More for \(name)", symbol: "ellipsis")
    }
}

struct StudioSidebarSubdivisionConfirmation {
    let scope: StudioSidebarObjectMenuDescriptor.Scope
    let intent: StudioSubdivisionIntent

    @MainActor func liveIntent(in context: StudioSidebarObjectMenuDescriptor.Context) -> StudioSubdivisionIntent? {
        guard let resolved = StudioSidebarObjectMenuDescriptor.resolve(id: "subdivide", expected: .subdivide,
                                                                      scope: scope, context: context) else { return nil }
        let live = StudioSubdivisionIntent(object: resolved.object)
        return live == intent ? live : nil
    }
}

/// A separate modifier keeps the sidebar's long presentation chain tractable
/// while retaining its owner and fresh-intent confirmation checks.
private struct StudioSidebarSubdivisionAlert: ViewModifier {
    @ObservedObject var model: StudioModel
    @Binding var request: StudioSidebarSubdivisionConfirmation?

    private var isPresented: Binding<Bool> {
        Binding(get: { request != nil }, set: { if !$0 { request = nil } })
    }

    func body(content: Content) -> some View {
        content
            .alert(request?.intent.title ?? "", isPresented: isPresented, presenting: request) { pending in
                Button("Subdivide") {
                    request = nil
                    guard let live = pending.liveIntent(in: StudioSidebarObjectMenuDescriptor.context(model: model)) else { return }
                    live.run(on: model)
                }
                Button("Cancel", role: .cancel) { request = nil }
            } message: { pending in
                Text(pending.intent.message)
            }
            .onChange(of: model.historyProjectID) { _, _ in request = nil }
            .onChange(of: model.lane.generation) { _, _ in request = nil }
            .onChange(of: model.documentRevision) { _, _ in request = nil }
            .onChange(of: model.objects) { _, _ in
                if let pending = request,
                   pending.liveIntent(in: StudioSidebarObjectMenuDescriptor.context(model: model)) == nil { request = nil }
            }
    }
}

/// Project replacements can keep the UUID and object IDs. Observe the model
/// here so its established lane generation reaches the native owner even when
/// the outer root-cache snapshots otherwise compare equal.
struct StudioSidebarNativeObjectMenu: View {
    @ObservedObject var model: StudioModel
    let objectID: String
    let activate: (StudioSidebarObjectMenuDescriptor.Scope, String, StudioSidebarObjectMenuDescriptor.Intent) -> Void

    var body: some View {
        let context = StudioSidebarObjectMenuDescriptor.context(model: model)
        if let object = context.objects.first(where: { $0.id == objectID }) {
            let scope = StudioSidebarObjectMenuDescriptor.Scope(projectID: context.projectID,
                generation: context.generation, documentRevision: context.documentRevision, objectID: objectID)
            let description = StudioSidebarObjectMenuDescriptor(object: object, plates: context.plates, filaments: context.filaments, order: context.objects)
            StudioSidebarObjectMenuPresenter(scope: scope, entries: description.entries,
                actions: handlers(description, scope: scope), name: object.name.isEmpty ? "Untitled object" : object.name,
                enabled: context.initialized && !context.busy)
        }
    }

    private func handlers(_ description: StudioSidebarObjectMenuDescriptor,
                          scope: StudioSidebarObjectMenuDescriptor.Scope) -> [String: () -> Void] {
        description.intents.map { id, expected in
            (id, { self.activate(scope, id, expected) })
        }.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
}

/// Bambu Studio's left panel rebuilt for iPad as one scrolling column:
/// Only printer-dependent regions observe the report stream. Settings below
/// them keep their own model/draft observation without subscribing to telemetry.
/// The printer inventory the filament rows use, published only when it
/// changes. A connected printer reports several times a second; redrawing the
/// filament rows (spool matching and every preset menu) for each report froze
/// scrolling on the iPad for 130-185 ms at a time.
///
/// Display only: a short gap is held (`StudioSidebarDisplayHold`). The H2C
/// re-sends its AMS block only when something changes or on the five-minute
/// pushall, so its inventory reads nil once that evidence is 30 s old while
/// the printer is still connected and reporting; each nil and its return
/// rebuilt the whole filament section and moved the rows mid-scroll. A
/// different inventory, a phase change (stale, reconnecting, disconnected…)
/// or a catalog change still shows at once, and every menu action revalidates
/// against the live report when chosen. A held inventory offers no spool
/// choices (`holding`): the live report has none, so each would fail.
/// Display-only labels from an explicit current Sync origin and independent
/// current sensor evidence; never a print-routing or command input.
struct StudioSyncedRoutingPresentation {
    let slot: String?
    let nozzle: String?
    let loaded: Bool
    private static let singleModels: Set<String> = ["Bambu Lab X1 Carbon", "Bambu Lab X1", "Bambu Lab P1P", "Bambu Lab P1S", "Bambu Lab X1E", "Bambu Lab A1 mini", "Bambu Lab A1", "Bambu Lab P2S", "Bambu Lab N8", "Bambu Lab A2L", "Bambu Lab H2S"]
    private static let dualModels: Set<String> = ["Bambu Lab H2C", "Bambu Lab H2D", "Bambu Lab H2D Pro", "Bambu Lab X2D"]

    /// Use the same model-wide consistency checks as generic Sync. H2C's
    /// existing Sync path uses [1, 0] when its catalog mapping is absent.
    static func topology(model: String?, catalog: ProfileCatalogState) -> [Int]? {
        guard let model, singleModels.contains(model) || dualModels.contains(model) else { return nil }
        let variants = catalog.printers.filter { $0.system == true && $0.printerModel == model }
        guard let first = variants.first else { return nil }
        let count = first.nozzleCount
        let fallback = model == "Bambu Lab H2C" && first.physicalExtruderMap.isEmpty
        let mapping = fallback ? [1, 0] : first.physicalExtruderMap
        guard count == (singleModels.contains(model) ? 1 : 2), mapping.count == count,
              Set(mapping).count == count, mapping.allSatisfy({ $0 >= 0 }),
              variants.allSatisfy({ preset in
                  preset.nozzleCount == count && (fallback ? preset.physicalExtruderMap.isEmpty : preset.physicalExtruderMap == mapping) &&
                  (model == "Bambu Lab H2C" ||
                   (preset.nozzleDiameters.count == count && preset.nozzleDiameters.allSatisfy({ $0.isFinite && $0 > 0 }) &&
                    preset.nozzleCapabilities.count == count &&
                    preset.nozzleCapabilities.enumerated().allSatisfy({ $0.element.logicalExtruder == $0.offset + 1 })))
              }) else { return nil }
        return mapping
    }

    init(origin: StudioPrinterSyncSlot?, model: String?, topology: [Int]?, titles: [String], sensors: [Int: StudioFilamentSlot]) {
        guard let origin,
              ((0...3).contains(origin.amsID) && (0...3).contains(origin.trayID)) ||
              (model == "Bambu Lab A2L" && origin.amsID == 16 && (0...3).contains(origin.trayID)) ||
              ((128...135).contains(origin.amsID) && origin.trayID == 0) else {
            slot = nil; nozzle = nil; loaded = false; return
        }
        let address = StudioFilamentSlot(amsID: origin.amsID, slotID: origin.trayID)
        slot = origin.amsID == 16 ? origin.label : address.name()
        var resolved: String?
        if let model, let topology, let index = topology.firstIndex(of: origin.physicalExtruderID),
           (origin.logicalExtruderID == nil ? model == "Bambu Lab H2C" : origin.logicalExtruderID == index + 1) {
            if Self.singleModels.contains(model), topology.count == 1, index == 0 { resolved = "Nozzle" }
            else if Self.dualModels.contains(model), topology.count == 2, titles.count == 2 {
                let expected = model == "Bambu Lab X2D" ? ["Main Extruder", "Auxiliary Extruder"] : ["Left Extruder", "Right Extruder"]
                if titles == expected { resolved = StudioNozzleGrouping.sideTitle(index + 1, printerModel: model) }
            }
        }
        nozzle = resolved
        loaded = resolved != nil && sensors[origin.physicalExtruderID] == address
    }
}

@MainActor final class StudioSidebarInventorySignal: ObservableObject {
    /// How long a connected printer's last inventory keeps showing after it
    /// stops reading.
    nonisolated static let holdSeconds: TimeInterval = 45
    struct Context: Equatable {
        var phase: StudioDeviceStore.Phase
        /// Bumped by every catalog publication.
        var catalog: Int
    }
    @Published private(set) var inventory: StudioPrinterSyncInventory?
    /// `inventory` is the last one, held through a gap in the live report:
    /// display only. Publishes when a gap starts and ends, not per report.
    @Published private(set) var holding = false
    @Published private(set) var loaded: [Int: StudioFilamentSlot] = [:]
    private var hold = StudioSidebarDisplayHold<StudioPrinterSyncInventory, Context>(grace: StudioSidebarInventorySignal.holdSeconds)
    private var watches: [AnyCancellable] = []
    private weak var device: StudioDeviceStore?
    private weak var model: StudioModel?
    private var scheduled = false
    private var catalogGeneration = 0
    private var expiry: Task<Void, Never>?
    private var expiryDeadline: TimeInterval?
    private let uptime: () -> TimeInterval

    init(uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.uptime = uptime
    }

    func bind(device: StudioDeviceStore, model: StudioModel) {
        guard self.device !== device || self.model !== model else { return }
        self.device = device; self.model = model
        watches = [device.objectWillChange.sink { [weak self] _ in self?.schedule() },
                   model.$catalog.sink { [weak self] _ in
                       self?.catalogGeneration &+= 1
                       self?.schedule()
                   }]
        refresh()
    }

    /// Will-change fires before the new value is stored, often several times
    /// for one report: read once, on the next main-actor turn.
    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            scheduled = false
            refresh()
        }
    }

    func refresh() {
        guard let device, let model else { return }
        let currentLoaded = device.freshLoadedFilamentSlots
        if loaded != currentLoaded { loaded = currentLoaded }
        show(try? device.printerSyncInventory(.filaments, catalog: model.catalog),
             context: .init(phase: device.phase, catalog: catalogGeneration))
    }

    /// One read of the live inventory (nil: none right now).
    func show(_ next: StudioPrinterSyncInventory?, context: Context) {
        var held = false
        switch hold.update(next, context: context, now: uptime()) {
        case .changed:
            cancelExpiry()
            if inventory != hold.shown { inventory = hold.shown }
        case .unchanged:
            cancelExpiry()
        case .holding(let until):
            held = true
            scheduleExpiry(at: until)
        }
        if holding != held { holding = held }
    }

    /// Reads again when a held gap ends; a report before then reads anyway.
    private func scheduleExpiry(at deadline: TimeInterval) {
        guard expiryDeadline != deadline else { return }
        expiry?.cancel()
        expiryDeadline = deadline
        let delay = max(0, deadline - uptime()) + 0.05
        expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            expiry = nil; expiryDeadline = nil
            refresh()
        }
    }

    private func cancelExpiry() {
        expiry?.cancel(); expiry = nil; expiryDeadline = nil
    }
}

/// Holds a displayed value through short gaps. A new value shows at once; a
/// gap (the value reading nil) in the same context keeps the last value for
/// `grace` seconds, then shows the gap. A context change shows a gap at once.
struct StudioSidebarDisplayHold<Value: Equatable, Context: Equatable> {
    enum Outcome: Equatable {
        case unchanged
        case changed
        /// Still showing the last value through a gap; read again at `until`.
        case holding(until: TimeInterval)
    }

    let grace: TimeInterval
    private(set) var shown: Value?
    private var shownContext: Context?
    private var gapStarted: TimeInterval?

    init(grace: TimeInterval) { self.grace = grace }

    mutating func update(_ next: Value?, context: Context, now: TimeInterval) -> Outcome {
        if let next {
            gapStarted = nil
            shownContext = context
            guard next != shown else { return .unchanged }
            shown = next
            return .changed
        }
        guard shown != nil else { gapStarted = nil; return .unchanged }
        guard context == shownContext else { return clear() }
        let started = gapStarted ?? now
        gapStarted = started
        let until = started + grace
        guard now < until else { return clear() }
        return .holding(until: until)
    }

    private mutating func clear() -> Outcome {
        shown = nil; shownContext = nil; gapStarted = nil
        return .changed
    }
}

private struct StudioSidebarInventoryRegion<Content: View>: View {
    @ObservedObject var signal: StudioSidebarInventorySignal
    let content: () -> Content

    init(signal: StudioSidebarInventorySignal, @ViewBuilder content: @escaping () -> Content) {
        self.signal = signal
        self.content = content
    }

    var body: some View { content() }
}

/// The printer line's text and dot, published only when they change: the
/// device store publishes for nearly every report (temperatures), and the
/// line used to redraw inside the scrolling column for each one.
@MainActor final class StudioSidebarPrinterStatusSignal: ObservableObject {
    struct Status: Equatable {
        enum Tone: Equatable { case neutral, success, warning, danger }
        var tone: Tone
        var text: String
    }
    @Published private(set) var status = Status(tone: .neutral, text: "No printer connected")
    private var watch: AnyCancellable?
    private var controllerWatch: AnyCancellable?
    private var pairAgainWatch: AnyCancellable?
    private weak var device: StudioDeviceStore?
    private weak var controller: StudioControllerStore?
    private var scheduled = false

    /// The Device screen's chip, in the sidebar: one word and one colour, whatever route carries
    /// the connection (owner, 12 Nov 2026). Never the session's inner state.
    nonisolated static func status(endpointName: String?, level: StudioPrinterConnectionAction.Level) -> Status {
        guard let name = endpointName else { return .init(tone: .neutral, text: "No printer connected") }
        switch level {
        case .connected: return .init(tone: .success, text: name + " · Connected")
        case .connecting: return .init(tone: .warning, text: name + " · Connecting…")
        case .attention: return .init(tone: .warning, text: name + " · Needs attention")
        case .disconnected: return .init(tone: .danger, text: name + " · Not connected")
        }
    }

    func bind(device: StudioDeviceStore, controller: StudioControllerStore? = nil) {
        guard self.device !== device || self.controller !== controller else { return }
        self.device = device; self.controller = controller
        watch = device.objectWillChange.sink { [weak self] _ in self?.schedule() }
        controllerWatch = controller?.objectWillChange.sink { [weak self] _ in self?.schedule() }
        pairAgainWatch = StudioPairAgain.shared.objectWillChange.sink { [weak self] _ in self?.schedule() }
        refresh()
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

    func refresh() {
        guard let device else { return }
        let level: StudioPrinterConnectionAction.Level
        if let controller { level = StudioPrinterConnectionAction.presentation(device: device, controller: controller).level }
        else { level = StudioPrinterConnectionAction.presentation(.init(devicePhase: device.phase, monitoringFresh: device.statusIsFresh,
                                                                        deviceBusy: device.isBusy)).level }
        let next = Self.status(endpointName: device.endpoint?.displayName, level: level)
        if next != status { status = next }
    }
}

private struct StudioSidebarPrinterStatus: View {
    @ObservedObject var signal: StudioSidebarPrinterStatusSignal
    var identifier = "printer.status"
    var projectProfile: String

    var body: some View {
        let status = signal.status
        let dot: Color = switch status.tone {
        case .success: StudioColor.success
        case .warning: StudioColor.warning
        case .danger: StudioColor.danger
        case .neutral: StudioColor.textTertiary
        }
        HStack(spacing: StudioSpace.x8) {
            Circle().fill(dot).frame(width: 7, height: 7).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: StudioSpace.x2) {
                Text(projectProfile).studioFont(.footnote, weight: .semibold)
                    .foregroundStyle(StudioColor.textPrimary)
                    .accessibilityLabel("Project profile, " + projectProfile)
                Text(status.text).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            }
            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: StudioSize.minimumTarget)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}

/// Printer, Project Filaments, then Process. The Process header, preset bar
/// and page tabs stay pinned while the rows scroll. Every dropdown is a
/// native menu; anything that needs a review opens the existing full sheet.
private struct StudioSettingsDraftInput: Equatable {
    let values: [String: String]
    let materialCount: Int
}

private struct StudioAlternateSpoolLabel: View {
    let slot: String
    let color: String

    private var slotLabel: String {
        slot.hasPrefix("AMS ") && slot.count == 6 ? String(slot.dropFirst(4)) : slot
    }

    var body: some View {
        HStack(spacing: StudioSpace.x4) {
            if let swatch = StudioMaterialColors.Value(hex: color) {
                Circle().fill(swatch.color).frame(width: 8, height: 8)
                    .overlay(Circle().strokeBorder(StudioColor.fieldBorder, lineWidth: 1))
            }
            ViewThatFits(in: .horizontal) {
                Text(slotLabel + " · Other color").fixedSize(horizontal: true, vertical: false)
                Text(slotLabel == "External spool" ? "External" : slotLabel).lineLimit(1)
            }
            .studioFont(.caption)
            .foregroundStyle(StudioColor.textSecondary)
        }
        .accessibilityHidden(true)
    }
}

struct StudioSidebar: View {
    @ObservedObject var model: StudioModel
    let device: StudioDeviceStore
    /// Not observed here: only the printer line reads it, through its own signal.
    var controller: StudioControllerStore? = nil
    /// Not observed here: a keystroke redrew the whole sidebar. The settings
    /// panels and the fix bar (`StudioSidebarFixBar`) observe it themselves.
    let draft: StudioSettingsDraft
    @ObservedObject var presentation: StudioSettingsPresentation
    let actions: StudioSidebarActions

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var processScope: StudioProcessScope {
        get { presentation.processScope }
        nonmutating set {
            presentation.processScope = newValue
            let tab: StudioInspectorTab = newValue == .objects ? .objects : .process
            if presentation.inspectorTab != tab { presentation.inspectorTab = tab }
        }
    }
    @State private var renaming: StudioObject?
    @State private var renameText = ""
    /// A part being renamed, and a part whose place is being typed.
    @State private var renamingVolume: StudioOwnSettingsTarget?
    @State private var transformingVolume: StudioOwnSettingsTarget?
    @State private var subdivision: StudioSidebarSubdivisionConfirmation?
    @State private var colorTasks: [Int: Task<Void, Never>] = [:]
    @State private var filamentColourSheet: StudioFilamentColourSheet?
    /// A preset choice waiting for "Keep changes" or "Use preset values".
    @State private var presetSwitch: StudioPresetSwitch?
    /// Save Preset As (desktop's save icon beside each preset).
    @State private var savingPreset: StudioPresetSaveRequest?
    /// Import Presets… (desktop "Import Preset" in its File menu).
    @State private var importingPresets = false
    @State private var presetImport: StudioPresetImportResult?
    @State private var presetImportURLs: [URL] = []
    @State private var comparingPresets: StudioPresetSaveRequest?
    /// "Removed filament 3 · Undo" / "Deleted Cube · Undo" (decision 5.1).
    /// The app's one Undo banner (`StudioUndoBanner`), shown in the section
    /// where the delete happened.
    @State private var undoNotice: StudioUndoNotice?
    private enum UndoArea { case printer, filaments, objects }
    /// One-tap Sync (StudioPrinterSyncAction): running, its inline answer,
    /// and the nozzle sizes to pick from when the report doesn't decide.
    @State private var syncing = false
    @State private var syncMessage: SyncMessage?
    @State private var syncNozzleChoice: StudioPrinterSyncAction.NozzleChoice?
    @State private var syncNozzles = true
    /// When Sync last applied or confirmed the printer's setup (status line).
    /// The folded large-text printer summary, opened by a tap.
    @State private var printerUnfolded = false
    private enum SyncMessage: Equatable { case connect, info(String), failure(String) }
    @State private var editingRange: StudioOwnSettingsTarget?
    // The inspector's tabs choose what is shown; nothing folds any more.
    private var printerCollapsed: Bool { false }
    private var filamentCollapsed: Bool { false }
    private var processCollapsed: Bool {
        get { false }
        nonmutating set {}
    }
    private var tab: StudioInspectorTab { presentation.inspectorTab.panel }
    private func select(_ requested: StudioInspectorTab) {
        // The filaments live on the printer's panel: asking for them opens it there.
        let tab = requested.panel
        if requested == .filaments { filamentScrollRequest = UUID() }
        guard presentation.inspectorTab != tab else { return }
        Self.dismissEditor()
        presentation.inspectorTab = tab
        if tab == .objects { presentation.processScope = .objects } else if tab == .process { presentation.processScope = .global }
    }
    private static func dismissEditor() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    @State private var flushingOpen = false
    @State private var mergePartsReview: StudioMergePartsReview?
    private struct PageScrollRequest: Equatable {
        let id = UUID()
        let category: String
        var ownSettings = false
    }
    @State private var pageScrollRequest: PageScrollRequest?
    @State private var filamentScrollRequest: UUID?
    private static let filamentsAnchor = "sidebar.filaments.top"
    /// The panel's rows as one scroll target, and whether a finger or a fling moves the list
    /// (kept out of view state: a scroll must not redraw the panel).
    private static let panelRowsAnchor = "sidebar.rows"
    private final class PanelScrollState {
        enum Past { case inside, short, long }
        var idle = true
    }
    @State private var panelScroll = PanelScrollState()
    @FocusState private var processSearchFocused: Bool
    private static let processTopAnchor = "sidebar.process.top"
    private static let ownSettingsAnchor = "sidebar.process.own-settings"
    @StateObject private var autoCommit = StudioSettingsAutoCommit()
    @StateObject private var inventorySignal = StudioSidebarInventorySignal()
    /// The printer's reported hotends, for the nozzle chip on each filament row.
    @StateObject private var groupingHotends = StudioNozzleGroupingHotendSignal()
    @State private var groupingEditorOpen = false
    @StateObject private var printerStatusSignal = StudioSidebarPrinterStatusSignal()
    /// The page tabs the Process rows show, for the pinned header.
    @StateObject private var tabsSignal = StudioSettingsTabsSignal()
    @State private var settingsLayoutCache = StudioSettingsPanelCache()

    init(model: StudioModel, device: StudioDeviceStore, controller: StudioControllerStore? = nil, draft: StudioSettingsDraft,
         presentation: StudioSettingsPresentation,
         actions: StudioSidebarActions) {
        self.model = model
        self.device = device
        self.controller = controller
        self.draft = draft
        self.presentation = presentation
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 0) {
        inspectorTabs
        statusStrip
        // The Process header stays put above its own scroll view: nothing is
        // pinned inside the scrolling rows any more.
        if tab == .process || tab == .objects {
            processHeader(onPageSelected: {
                pageScrollRequest = .init(category: presentation.category)
            })
        }
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    switch tab {
                    case .printer, .filaments:
                        printerSection
                        StudioSidebarInventoryRegion(signal: inventorySignal) { filamentSection }
                            .id(Self.filamentsAnchor)
                    case .process:
                        // A stable target for "back to the top of this page".
                        Color.clear.frame(height: 1).id(Self.processTopAnchor).accessibilityHidden(true)
                        processRows
                    case .objects:
                        Color.clear.frame(height: 1).id(Self.processTopAnchor).accessibilityHidden(true)
                        objectsSection
                    }
                }
                .background { StudioSettingsScrollProbe().allowsHitTesting(false) }
                .id(Self.panelRowsAnchor)
            }
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("sidebar")
            // The rows can get much shorter under the list: an object's settings go away
            // when nothing, or several objects, are selected. The list then sat scrolled
            // past its end and the panel was blank on every tab (owner, 13 Nov 2026:
            // "when i multiselect and then deselect the settings menu disappears").
            .onScrollPhaseChange { _, phase in panelScroll.idle = phase == .idle }
            .onScrollGeometryChange(for: PanelScrollState.Past.self) { geometry in
                let limit = max(0, geometry.contentSize.height + geometry.contentInsets.bottom - geometry.containerSize.height)
                return geometry.contentOffset.y > limit + 1 ? (limit <= 0 ? .short : .long) : .inside
            } action: { _, past in
                // A finger pulling past the end is not this; it springs back by itself.
                guard past != .inside, panelScroll.idle else { return }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { scroll.scrollTo(Self.panelRowsAnchor, anchor: past == .short ? .top : .bottom) }
            }
            .task(id: pageScrollRequest?.id) {
                guard let request = pageScrollRequest else { return }
                // Let the new form, menu dismissal and field resignation settle
                // into the same update before moving their owning scroll view.
                await Task.yield()
                guard !Task.isCancelled, pageScrollRequest?.id == request.id else { return }
                defer { pageScrollRequest = nil }
                guard presentation.category == request.category, !processCollapsed,
                      processScope == (request.ownSettings ? .objects : .global) else { return }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if request.ownSettings { scroll.scrollTo(Self.ownSettingsAnchor, anchor: .center) }
                    else { scroll.scrollTo(Self.processTopAnchor, anchor: .top) }
                }
            }
            .task(id: filamentScrollRequest) {
                guard filamentScrollRequest != nil else { return }
                // After the panel has changed, if it had to.
                await Task.yield()
                guard !Task.isCancelled, tab == .printer else { return }
                withAnimation(.easeOut(duration: 0.2)) { scroll.scrollTo(Self.filamentsAnchor, anchor: .top) }
                filamentScrollRequest = nil
            }
            .onDisappear { pageScrollRequest = nil }
        }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                StudioSidebarFixBar(draft: draft, presentation: presentation, autoCommit: autoCommit,
                                    showSetting: { showSetting($0) })
                if processScope == .objects && !processCollapsed &&
                    (model.multiSelectMode || model.isMultiSelection || (model.selectedObject?.volumes.count ?? 0) > 1) {
                    objectSelectionBar
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(StudioColor.surface)
        // One Undo notice for the whole inspector, on every tab (Sync on the Printer tab also
        // changes the filaments). It floats over the panel's bottom edge: no row moves for it.
        .overlay(alignment: .bottom) {
            if undoNotice != nil {
                undoBanner.padding(.horizontal, Self.inset).padding(.bottom, StudioSpace.x12)
            }
        }
        // Sync's answer when nothing changed, it failed or no printer is connected: the thin bar.
        .studioNotice(syncNoticeText, tone: syncNoticeTone,
                      identifier: "sync.result", dismissIdentifier: "sync.result.dismiss",
                      action: syncMessage == .connect ? StudioNoticeHost.Action(title: "Connect", identifier: "sync.connect") { connectForSync() } : nil,
                      dismiss: { syncMessage = nil })
        .task(id: syncMessage) {
            // A plain note ("Already matches the printer") clears itself.
            guard case .info(let text) = syncMessage, !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled, syncMessage == .info(text) { syncMessage = nil }
        }
        .disabled(!model.initialized)
        .confirmationDialog("Merge into a single part?", isPresented: Binding(get: { mergePartsReview != nil },
            set: { if !$0 { mergePartsReview = nil } }), titleVisibility: .visible) {
            Button("Merge parts") {
                guard let review = mergePartsReview else { return }
                mergePartsReview = nil
                Task { _ = await model.mergeParts(objectID: review.objectID, projectID: review.projectID, revision: review.revision) }
            }
            Button("Cancel", role: .cancel) { mergePartsReview = nil }
        } message: {
            Text("Separate part settings, filament assignments and assembly-view positions become one. The last part's settings are used. Painted faces are kept. You can Undo.")
        }
        .onAppear {
            refreshDraft(); autoCommit.enabled = isEnabled
            inventorySignal.bind(device: device, model: model)
            groupingHotends.bind(device: device, model: model)
            printerStatusSignal.bind(device: device, controller: controller)
        }
        .onChange(of: isEnabled) { _, enabled in autoCommit.enabled = enabled }
        // Another printer was picked: the panel's printer signals follow it.
        .onChange(of: ObjectIdentifier(device)) { _, _ in
            inventorySignal.bind(device: device, model: model)
            groupingHotends.bind(device: device, model: model)
            printerStatusSignal.bind(device: device, controller: controller)
        }
        .sheet(item: $mixedRequest) { request in
            StudioMixedFilamentSheet(model: model, request: request) { mixedRequest = nil }
                .presentationDetents([.large])
        }
        .sheet(item: $filamentColourSheet) { item in
            StudioFilamentColourEditor(model: model, target: item.target, color: item.color) { filamentColourSheet = nil }
                .presentationDetents([.medium, .large])
                .presentationBackground(StudioColor.surface)
        }
        .sheet(item: $savingPreset) { request in
            StudioPresetSaveSheet(model: model, request: request) { savingPreset = nil }
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $comparingPresets) { request in
            let process = request.scope == .process
            let presets = process ? model.catalog.processes : model.catalog.filaments
            let current = process ? model.selection.process
                : request.filament.flatMap { model.selection.filaments.indices.contains($0) ? model.selection.filaments[$0] : nil } ?? ""
            // Right defaults to the preset it is based on (desktop compares with
            // the parent), else the one used before, else another compatible one.
            let parent = presets.first { $0.name == current }?.inherits ?? ""
            let previous = (process ? model.previousProcess : request.filament.flatMap { model.previousFilaments[$0] }) ?? ""
            let shown = presets.filter { $0.compatible || $0.name == current }
            let right = [parent, previous].first { name in !name.isEmpty && name != current && shown.contains { $0.name == name } }
                ?? shown.first { $0.name != current }?.name ?? current
            StudioPresetCompareSheet(model: model, type: request.scope.rawValue, presets: shown,
                                     left: current, right: right) { comparingPresets = nil }
        }
        .fileImporter(isPresented: $importingPresets, allowedContentTypes: StudioPresetFile.contentTypes,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): if !urls.isEmpty { importPresets(urls, replace: false) }
            case .failure(let error): model.error = error.localizedDescription
            }
        }
        .alert(presetImport?.title ?? "", isPresented: Binding(get: { presetImport != nil }, set: { if !$0 { presetImport = nil } }),
               presenting: presetImport) { result in
            if result.replaceable > 0 {
                Button(result.replaceable == 1 ? "Replace my preset" : "Replace my \(result.replaceable) presets", role: .destructive) {
                    importPresets(presetImportURLs, replace: true)
                }
                Button("Keep mine", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { result in
            Text(result.message)
        }
        .presetSwitchConfirmation($presetSwitch, model: model)
        .onChange(of: settingsDraftInput) { _, _ in refreshDraft() }
        .onChange(of: model.settingDefinitions.count) { _, _ in refreshDraft() }
        .onChange(of: model.selectedObjectID) { _, _ in flushOwnEdits() }
        // A typed value belongs to the objects selected when it was typed.
        .onChange(of: model.selectedObjectIDs) { _, _ in flushOwnEdits() }
        .onChange(of: model.focusedVolumeID) { _, id in
            flushOwnEdits()
            // A new or picked part shows its row and settings (spec 2.3).
            if id != nil { processScope = .objects }
        }
        .onChange(of: model.focusedRangeID) { _, id in
            flushOwnEdits()
            // So does a new or picked height range.
            if id != nil { processScope = .objects }
        }
        .alert("Rename part", isPresented: Binding(get: { renamingVolume != nil }, set: { if !$0 { renamingVolume = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let target = renamingVolume, let volume = target.volume {
                    let name = renameText
                    Task { await model.renameVolume(volume, of: target.object, to: name) }
                }
                renamingVolume = nil
            }
            Button("Cancel", role: .cancel) { renamingVolume = nil }
        }
        .sheet(item: $transformingVolume) { target in
            if let volume = target.volume {
                StudioVolumeTransformSheet(model: model, object: target.object, volume: volume)
            }
        }
        .alert("Rename object", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let object = renaming { Task { await model.rename(object, to: renameText) } }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .modifier(StudioSidebarSubdivisionAlert(model: model, request: $subdivision))
        .sheet(isPresented: $flushingOpen) {
            StudioFlushingVolumesSheet(model: model) { flushingOpen = false }
                .presentationDetents([.large])
        }
        .sheet(item: $editingRange) { target in
            if let range = target.range { StudioLayerRangeSheet(model: model, object: target.object, range: range) }
        }
    }

    private var settingsDraftInput: StudioSettingsDraftInput {
        StudioSettingsDraftInput(values: model.effectiveSettings, materialCount: model.selection.filaments.count)
    }

    private func refreshDraft() {
        guard !model.effectiveSettings.isEmpty else { return }
        draft.begin(values: model.effectiveSettings, definitions: model.settingDefinitions,
                    materialCount: model.selection.filaments.count)
    }

    /// Only while a project opens (`model.busy`); other work never disables.
    private var busyReason: String? { model.busy ? "Wait for the project to finish opening" : nil }

    // MARK: - Printer (2.2.1)

    private var currentPrinter: StudioPreset? { model.catalog.printers.first { $0.name == model.selection.printer } }
    private var nozzleCount: Int { max(1, currentPrinter?.nozzleCount ?? model.selection.nozzleConfiguration.count) }
    private func extruderTitle(_ index: Int) -> String {
        let titles = StudioDesktopSettingsLayout.bundled?.extruderTitlesByPrinterModel[model.effectiveSettings["printer_model"] ?? ""] ?? []
        guard titles.indices.contains(index) else { return nozzleCount == 1 ? "Nozzle" : "Nozzle \(index + 1)" }
        return titles[index].replacingOccurrences(of: " Extruder", with: " Nozzle")
    }
    private func nozzleCaption(_ index: Int) -> String {
        let title = extruderTitle(index)
        return title.hasSuffix(" Nozzle") ? String(title.dropLast(" Nozzle".count)) + " nozzle" : title
    }

    // Calm sidebar geometry (spec "Sidebar"): one 20 pt inset on both sides.
    // `StudioSectionHeader` pads 16 leading, so headers add the difference;
    // its 8 pt trailing pad already puts a 44 pt icon button's glyph on the inset.
    private static let inset = StudioSpace.sidebarInset
    private static let headerLead = StudioSpace.sidebarInset - StudioSpace.x16
    /// A 44 pt icon button's glyph sits 12 pt inside its frame: trailing
    /// buttons use this pad so the glyph, not the frame, lines up with the inset.
    private static let iconTrail = StudioSpace.sidebarInset - StudioSpace.x12

    /// Section headers in the sidebar's inset (spec: section gap 24, no band).
    private func sidebarHeader<Trailing: View>(_ title: String, symbol: String, collapsed: Binding<Bool>,
                                               @ViewBuilder trailing: () -> Trailing) -> some View {
        // The tab names the section; the header keeps its actions and a quiet label.
        StudioSectionHeader(title, symbol: symbol, style: .plain, collapsed: nil,
                            displayTitle: title.uppercased(), trailing: trailing)
            .padding(.leading, Self.headerLead)
    }

    // MARK: - Tabs and status strip

    private var inspectorTabs: some View {
        HStack(spacing: 0) {
            ForEach(StudioInspectorTab.shown, id: \.self) { item in
                let selected = tab == item
                Button { select(item) } label: {
                    Text(item.title)
                        .studioFont(.rowLabel, weight: selected ? .semibold : nil)
                        .foregroundStyle(selected ? StudioColor.accentText : StudioColor.textSecondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                        .overlay(alignment: .bottom) {
                            Capsule().fill(selected ? StudioColor.accent : .clear).frame(height: 3)
                                .padding(.horizontal, StudioSpace.x12)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.raised), radius: StudioRadius.control))
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("inspector.tab." + item.rawValue)
                .accessibilityShowsLargeContentViewer { Text(item.title) }
            }
        }
        // The names share one row: like a system tab bar they stop growing
        // at the largest standard size and offer the large-content viewer.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.horizontal, StudioSpace.x8)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Inspector")
    }

    /// Always in view under the tabs: the printer's state and the project's
    /// filament colors. Tapping either side opens its tab.
    private var statusStrip: some View {
        let colors = StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"])
        let count = model.selection.filaments.count
        let shown = min(count, 6)
        let profile = currentPrinter?.printerGroupTitle ?? model.selection.printer
        return HStack(spacing: StudioSpace.x8) {
            Button { select(.printer) } label: {
                StudioSidebarPrinterStatus(signal: printerStatusSignal, identifier: "inspector.status",
                                           projectProfile: Self.shortPrinterName(profile))
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows printer, plate, nozzle and filament settings.")
            // The panel below lists the filaments itself; the chips are for the other tabs.
            if tab != .printer {
            Button { select(.filaments) } label: {
                HStack(spacing: StudioSpace.x4) {
                    ForEach(0..<shown, id: \.self) { index in
                        StudioFilamentChip(number: index + 1, color: colors.value(at: index), size: StudioSize.swatchMedium)
                    }
                    if count == 1 && dynamicTypeSize < .xxLarge {
                        Text(filamentName(0)).studioFont(.footnote)
                            .foregroundStyle(StudioColor.textPrimary)
                            .lineLimit(2).truncationMode(.middle).frame(maxWidth: 100, alignment: .leading)
                    }
                    if count > shown {
                        Text("+\(count - shown)").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    }
                }
                .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(count == 1 ? "Project filament, " + filamentName(0) : "\(count) project filaments")
            .accessibilityHint("Shows the filaments")
            .accessibilityIdentifier("inspector.filaments")
            }
            if let resize = actions.resizeSidebar {
                StudioIconButton(actions.sidebarExpanded ? "Narrow project panel" : "Widen project panel",
                                 symbol: actions.sidebarExpanded ? "arrow.right.and.left" : "arrow.left.and.right",
                                 tint: StudioColor.textSecondary, identifier: "sidebar.resize", action: resize)
                    .accessibilityValue(actions.sidebarExpanded ? "Expanded" : "Compact")
            }
        }
        .padding(.horizontal, Self.inset)
        .frame(minHeight: 36)
        .background(StudioColor.surfaceHeader)
        .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true) }
    }

    private var printerSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sidebarHeader("Printer", symbol: "printer", collapsed: .constant(false)) {
                // Folded to one line (large text), the Sync info tile is not shown: Sync stays here.
                if foldsPrinter && !printerUnfolded { syncHeaderButton }
                StudioIconButton("Printer settings", symbol: "gearshape", tint: StudioColor.textSecondary, reason: busyReason,
                                 identifier: "settings.printer.open") {
                    actions.openSettings(.printer, 0)
                }
            }
            if !printerCollapsed {
                if foldsPrinter && !printerUnfolded {
                    printerSummary
                        .padding(.horizontal, Self.inset).padding(.bottom, StudioSpace.x8)
                } else {
                    // UX #18 / calm spec: one printer row, the plate, a tile per
                    // nozzle and one status line, instead of three 116 pt cards.
                    // Laid out as Bambu Studio 2.9.1 lays it out (owner's screenshot,
                    // 12 Nov 2026): printer, plate and Sync info as three tiles, then
                    // the Nozzle box.
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        printerTiles
                        plateOwnTypeNote
                        nozzleBox
                    }
                    .padding(.horizontal, Self.inset)
                    .padding(.bottom, StudioSpace.x12)
                }
            }
        }
    }

    /// From XXL text up the block folds to one line once a model is loaded,
    /// so the settings rows keep the room (UX #18).
    private var foldsPrinter: Bool { dynamicTypeSize >= .xxLarge && !model.objects.isEmpty }

    private var printerSummary: some View {
        let name = currentPrinter?.printerGroupTitle ?? model.selection.printer
        let nozzles = (0..<nozzleCount).map { diameterLabel($0) + " mm" }
        let text = ([name, plateShortLabel] + (Set(nozzles).count == 1 ? [nozzles[0]] : nozzles)).joined(separator: " · ")
        return Button { withAnimation(.easeOut(duration: 0.2)) { printerUnfolded = true } } label: {
            HStack(spacing: StudioSpace.x8) {
                Text(text).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                StudioSymbol("chevron.down", size: 11, relativeTo: .caption, weight: .semibold, color: StudioColor.textTertiary)
            }
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.field))
        .accessibilityLabel("Printer, " + text)
        .accessibilityHint("Shows the printer, plate and nozzles")
        .accessibilityIdentifier("printer.summary")
    }

    /// The cover's light well: covers come on white, so a fixed light frame
    /// (multiplied, so white melts into it) never looks pasted in (fix 11).
    private static let coverWell = Color(red: 0xE8 / 255, green: 0xE8 / 255, blue: 0xEC / 255)
    private static let coverSize: CGFloat = 56

    /// Decoded once per printer model: the sidebar body runs on every model
    /// change, and reading the cover from disk there stalled each redraw.
    @MainActor private static var printerImages: [String: UIImage?] = [:]
    private var printerImage: UIImage? {
        guard let printerModel = currentPrinter?.printerModel, !printerModel.isEmpty else { return nil }
        if let cached = Self.printerImages[printerModel] { return cached }
        let image = Bundle.main.resourceURL.flatMap {
            UIImage(contentsOfFile: $0.appendingPathComponent("CoreResources/profiles/BBL/\(printerModel)_cover.png").path)
        }
        Self.printerImages[printerModel] = image
        return image
    }

    private var printerCover: some View {
        ZStack {
            RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous).fill(Self.coverWell)
            if let image = printerImage {
                Image(uiImage: image).resizable().scaledToFit()
                    .padding(StudioSpace.x4)
                    .blendMode(.multiply)
            } else {
                StudioSymbol("printer.fill", size: 24, relativeTo: .title3, color: Color(white: 0.38))
            }
        }
        .compositingGroup()
        .frame(width: Self.coverSize, height: Self.coverSize)
        .accessibilityHidden(true)
    }

    private static let tileHeight: CGFloat = 92

    /// Printer, plate and Sync info side by side.
    private var printerTiles: some View {
        HStack(spacing: StudioSpace.x8) {
            printerTile
            plateTile.frame(width: 112)
            syncTile.frame(width: 88)
        }
        .frame(height: Self.tileHeight)
    }

    private func tileLabel(_ text: String, enabled: Bool) -> some View {
        HStack(spacing: StudioSpace.x4) {
            StudioSymbol("chevron.down", size: 10, relativeTo: .caption, weight: .semibold,
                         color: enabled ? StudioColor.textTertiary : StudioColor.textDisabled)
            Text(text).studioFont(.rowLabel).foregroundStyle(enabled ? StudioColor.textPrimary : StudioColor.textDisabled)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
    }

    /// Keep the model identifier visible even on the smallest printer tile.
    /// The menu and VoiceOver retain the manufacturer's full name.
    private static func shortPrinterName(_ name: String) -> String {
        let prefix = "Bambu Lab "
        return name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : name
    }

    private var printerTile: some View {
        let name = currentPrinter?.printerGroupTitle ?? model.selection.printer
        let menu = printerNativeMenu
        return StudioNativeMenuLabel(entries: menu.entries, actions: menu.actions, title: "Printer", value: name,
                                     identifier: "profiles.printer.open", enabled: !model.busy) {
            VStack(spacing: StudioSpace.x8) {
                printerCover
                tileLabel(Self.shortPrinterName(name), enabled: !model.busy)
            }
            .padding(.horizontal, StudioSpace.x8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.tile))
        .accessibilityLabel("Printer").accessibilityValue(name)
        .help(busyReason ?? "Printer")
        .accessibilityIdentifier("profiles.printer.open")
        .studioDisabledReason(busyReason)
    }

    private var printerNativeMenu: SidebarMenu {
        typealias Entry = StudioNativeMenuButton.Entry
        typealias Item = StudioNativeMenuButton.Item
        var entries: [Entry] = []
        var handlers: [String: () -> Void] = [:]
        let groups = Dictionary(grouping: model.catalog.printers.filter { $0.origin == .system }, by: \.printerGroupTitle)
        let system = groups.keys.sorted().map { title -> Entry in
            let id = "profiles.printer.model." + title
            handlers[id] = { choosePrinterModel(groups[title] ?? []) }
            return .action(Item(id: id, title: title, selected: title == currentPrinter?.printerGroupTitle))
        }
        entries.append(.group(id: "printer.system", title: "System presets", inline: true, children: system))
        let user = model.catalog.printers.filter { $0.origin == .user || $0.origin == .project }
        if !user.isEmpty {
            let choices = user.map { preset -> Entry in
                let id = "profiles.printer.user." + preset.name
                handlers[id] = { actions.openProfiles(.printer, 0, false, preset.name) }
                return .action(Item(id: id, title: preset.displayName, selected: preset.name == model.selection.printer))
            }
            entries.append(.group(id: "printer.user", title: "User presets", inline: true, children: choices))
        }
        handlers["profiles.printer.browse"] = { actions.openProfiles(.printer, 0, false, nil) }
        handlers["settings.printer.open"] = { actions.openSettings(.printer, 0) }
        entries.append(.group(id: "printer.tools", title: "", inline: true, children: [
            .action(Item(id: "profiles.printer.browse", title: "Select or remove printers…", systemImage: "list.bullet")),
            .action(Item(id: "settings.printer.open", title: "Printer settings…", systemImage: "slider.horizontal.3"))
        ]))
        return SidebarMenu(entries: entries, actions: handlers)
    }

    /// A model keeps the current nozzle size when that variant exists. A
    /// printer change re-matches process and filaments, so it is reviewed.
    private func choosePrinterModel(_ variants: [StudioPreset]) {
        guard let current = currentPrinter else { actions.openProfiles(.printer, 0, false, variants.first?.name); return }
        if variants.contains(where: { $0.name == current.name }) { return }
        let size = current.nozzleDiameters.first
        let sameNozzle = variants.first { preset in
            guard let size else { return false }
            return !preset.nozzleDiameters.isEmpty && preset.nozzleDiameters.allSatisfy { abs($0 - size) < 0.0001 }
        } ?? variants.first { $0.nozzleDiameters.allSatisfy { abs($0 - 0.4) < 0.0001 } } ?? variants.first
        actions.openProfiles(.printer, 0, false, sameNozzle?.name)
    }

    private var plateChoices: [StudioSettingChoice] {
        var choices = model.settingDefinitions.first { $0.key == "curr_bed_type" }?.enumChoices ?? []
        if choices.isEmpty {
            choices = ["Cool Plate", "Engineering Plate", "High Temp Plate", "Textured PEI Plate", "Supertack Plate"]
                .map { StudioSettingChoice(value: $0, label: $0) }
        }
        // Plates the printer model doesn't support (machine model not_support_bed_type).
        let excluded = Self.unsupportedPlates[currentPrinter?.printerModel ?? ""] ?? []
        return choices.filter { !excluded.contains($0.value) && !excluded.contains($0.label) }
    }

    /// True when the project's plate type is one this printer model can't use.
    static func plateUnsupported(_ plate: String, printerModel: String?) -> Bool {
        unsupportedPlates[printerModel ?? ""]?.contains(plate) == true
    }

    /// Pinned resources/profiles/BBL/machine/<model>.json not_support_bed_type
    /// (values or labels, as Bambu Studio compares them; enum values added).
    static let unsupportedPlates: [String: Set<String>] = [
        "Bambu Lab A1 mini": ["Cool Plate", "Engineering Plate"],
        "Bambu Lab A2L": ["Cool Plate"],
        "Bambu Lab H2C": ["Cool Plate", "High Temp Plate", "Smooth PEI Plate / High Temp Plate"],
        "Bambu Lab H3C": ["Cool Plate", "High Temp Plate", "Smooth PEI Plate / High Temp Plate"],
        "Bambu Lab P3C": ["Cool Plate", "High Temp Plate", "Smooth PEI Plate / High Temp Plate", "3D Effect Plate"],
        "Bambu Lab H2D Pro": ["Cool Plate"], "Bambu Lab H2D": ["Cool Plate"], "Bambu Lab H2S": ["Cool Plate"],
        "Bambu Lab P2S": ["Cool Plate"], "Bambu Lab X2D": ["Cool Plate"],
    ]

    private var plateLabel: String {
        plateChoices.first { $0.value == model.selection.bedType }?.label ?? model.selection.bedType
    }

    private var plateShortLabel: String {
        plateLabel.replacingOccurrences(of: " Plate", with: "").replacingOccurrences(of: " PEI", with: "")
    }

    /// The row above is the project's plate type. A plate can have its own
    /// (Plate settings › Bed type); when the plate in view does, say so here,
    /// so the row never appears to contradict what will be sliced.
    static func plateOwnTypeNote(plate: StudioPlate, globalType: String, label: (String) -> String) -> String? {
        guard let own = plate.settings.bedType, !own.isEmpty, own != globalType else { return nil }
        return "Plate \(plate.index + 1) uses \(label(own)), set in Plate settings."
    }

    @ViewBuilder private var plateOwnTypeNote: some View {
        if let note = Self.plateOwnTypeNote(plate: model.activePlate, globalType: model.selection.bedType,
                                            label: { StudioPlateTypes.label($0, model) }) {
            Label(note, systemImage: "info.circle")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("profiles.plate.ownType")
        }
    }

    /// The plate as a tile: a small plate over its short name.
    private var plateTile: some View {
        let current = plateLabel
        let unsupported = Self.plateUnsupported(model.selection.bedType, printerModel: currentPrinter?.printerModel)
        let enabled = !model.busy
        let menu = plateNativeMenu
        return StudioNativeMenuLabel(entries: menu.entries, actions: menu.actions, title: "Plate type",
                                     value: unsupported ? current + ", not supported by this printer" : current,
                                     identifier: "profiles.plate.open", enabled: enabled) {
            VStack(spacing: StudioSpace.x8) {
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(StudioColor.control)
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioColor.fieldBorder, lineWidth: 1))
                        .overlay { StudioSymbol("square.grid.3x3", size: 18, relativeTo: .body, color: StudioColor.textTertiary) }
                        .frame(width: 44, height: 44)
                    if unsupported {
                        StudioSymbol("exclamationmark.triangle.fill", size: 13, relativeTo: .footnote, color: StudioColor.warning)
                            .offset(x: 6, y: -6)
                    }
                }
                .frame(height: Self.coverSize)
                .accessibilityHidden(true)
                tileLabel(plateShortLabel, enabled: enabled)
            }
            .padding(.horizontal, StudioSpace.x8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.tile))
        .accessibilityLabel("Plate type").accessibilityValue(unsupported ? current + ", not supported by this printer" : current)
        .help(busyReason ?? "Plate type")
        .accessibilityIdentifier("profiles.plate.open")
        .studioDisabledReason(busyReason)
    }

    private var plateNativeMenu: SidebarMenu {
        typealias Entry = StudioNativeMenuButton.Entry
        var handlers: [String: () -> Void] = [:]
        let choices = plateChoices.map { choice -> Entry in
            let id = "profiles.plate.choice." + choice.value
            handlers[id] = {
                guard choice.value != model.selection.bedType else { return }
                var proposed = model.selection; proposed.bedType = choice.value
                Task { await apply(proposed, fallback: .printer) }
            }
            return .action(.init(id: id, title: choice.label, selected: choice.value == model.selection.bedType))
        }
        let unsupported = Self.plateUnsupported(model.selection.bedType, printerModel: currentPrinter?.printerModel)
        let title = unsupported ? "\(plateLabel) isn't supported by this printer. Choose another plate." : "Plate type"
        return SidebarMenu(entries: [.group(id: "plate.choices", title: title, inline: true, children: choices)], actions: handlers)
    }

    /// Sync in the Printer header: a neutral capsule (calm spec), one tap.
    /// Sync as a small header button, for the folded section only.
    private var syncHeaderButton: some View {
        let review = printerSyncReview
        let target = syncTargetModel(review.printerModel)
        return Button { syncNow(nozzles: true, reviewed: review) } label: {
            HStack(spacing: StudioSpace.x8) {
                if syncing && syncNozzles {
                    ProgressView().controlSize(.small).tint(StudioColor.textSecondary)
                } else {
                    StudioSymbol("arrow.triangle.2.circlepath", size: 14, relativeTo: .footnote, weight: .semibold)
                }
                Text(target.map { "Use " + $0 } ?? "Sync")
            }
        }
        .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, height: 32))
        .accessibilityLabel(target.map { "Use " + $0 } ?? "Sync printer information")
        .accessibilityValue(syncing ? "Syncing" : "")
        .help("Sync the printer's nozzles and AMS filaments into this project")
        .accessibilityIdentifier("profiles.printer.sync")
        .studioDisabledReason(busyReason)
        .popover(isPresented: nozzleSizeChoicePresented) { nozzleSizeChoice }
    }

    /// "Sync info": the printer's nozzles and AMS filaments into this project.
    private func syncTargetModel(_ reportedModel: String?) -> String? {
        let current = model.catalog.printers.first { $0.name == model.selection.printer }?.printerModel
        guard let current, !current.isEmpty, let connected = reportedModel,
              current != connected else { return nil }
        return connected.replacingOccurrences(of: "Bambu Lab ", with: "")
    }

    private var printerSyncReview: StudioPrinterSyncAction.Review {
        .init(model: model, device: device, hardware: try? device.printerSyncInventory(.printer, catalog: model.catalog))
    }

    private var syncTile: some View {
        let offline = device.endpoint == nil
        let review = printerSyncReview
        let target = syncTargetModel(review.printerModel)
        return Button { syncNow(nozzles: true, reviewed: review) } label: {
            VStack(spacing: StudioSpace.x8) {
                if syncing && syncNozzles {
                    ProgressView().controlSize(.small).tint(StudioColor.accent)
                } else {
                    StudioSymbol("arrow.triangle.2.circlepath", size: 20, relativeTo: .body, weight: .medium,
                                 color: offline ? StudioColor.textSecondary : StudioColor.accent)
                }
                Text(target.map { "Use " + $0 } ?? "Sync setup").studioFont(.rowLabel, weight: .semibold)
                    .foregroundStyle(offline ? StudioColor.textSecondary : StudioColor.accentText)
                    .lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous)
                .strokeBorder(offline ? StudioColor.fieldBorder : StudioColor.accent, lineWidth: offline ? 1 : 1.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.tile))
        .accessibilityLabel(target.map { "Use " + $0 } ?? "Sync printer information")
        .accessibilityValue(syncing ? "Syncing" : "")
        .help("Sync the printer's nozzles and AMS filaments into this project")
        .accessibilityIdentifier("profiles.printer.sync")
        .studioDisabledReason(busyReason)
        .popover(isPresented: nozzleSizeChoicePresented) { nozzleSizeChoice }
    }

    private var nozzleSizeChoicePresented: Binding<Bool> {
        Binding(get: { syncNozzleChoice != nil }, set: { if !$0 { syncNozzleChoice = nil } })
    }
    /// The only question Sync asks: which nozzle size, when the report
    /// doesn't pick one preset (mixed sizes, or a size without a preset).
    private var nozzleSizeChoice: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            Text("Which nozzle size?").studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
            if let choice = syncNozzleChoice {
                Text("The printer reports " + choice.reported.map { String(format: "%g mm", $0) }.joined(separator: " and ") + ".")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(choice.sizes, id: \.self) { size in
                    Button {
                        guard syncNozzleChoice == choice else { return }
                        syncNozzleChoice = nil
                        syncNow(nozzles: true, diameter: size, reviewed: choice.review)
                    } label: {
                        Text(String(format: "%g mm", size)).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("sync.nozzle.\(String(format: "%g", size))")
                }
                Button("Cancel", role: .cancel) { syncNozzleChoice = nil }
                    .buttonStyle(.studioSecondary)
                    .accessibilityIdentifier("sync.nozzle.cancel")
            }
        }
        .padding(StudioSpace.x16)
        .frame(width: 260)
    }

    /// Sync's answer when there is nothing to undo: why it couldn't, that nothing changed, or
    /// "Connect to your printer to sync". (What changed shows with Undo, `showUndo`.)
    private var syncNoticeText: String? {
        switch syncMessage {
        case .connect: return StudioPrinterSyncAction.connectText
        case .info(let text), .failure(let text): return text
        case nil: return nil
        }
    }

    private var syncNoticeTone: StudioInlineStatus.Tone {
        if case .failure = syncMessage { return .failure }
        return .info
    }

    private func connectForSync() {
        syncMessage = nil
        if device.endpoint != nil, device.savedAccessCodeAvailable { _ = device.reconnectSavedConnection() }
        else if let openSetup = actions.openPrinterSetup { openSetup() }
        else { model.workspace = .device; device.showsConnection = true }
    }

    /// One tap: the printer's nozzles (the Sync card) and AMS filaments go
    /// into the project as one undo step. Nothing is sent to the printer.
    private func syncNow(nozzles: Bool, diameter: Double? = nil, reviewed: StudioPrinterSyncAction.Review? = nil) {
        guard !syncing else { return }
        syncing = true; syncNozzles = nozzles; syncMessage = nil
        let review = reviewed ?? .init(model: model, device: device, hardware: nil)
        Task {
            defer { syncing = false }
            switch await StudioPrinterSyncAction.run(model: model, device: device, nozzles: nozzles,
                                                     diameter: diameter, reviewed: review) {
            case .synced(let text): showUndo(text, in: nozzles ? .printer : .filaments)
            case .unchanged(let text): syncMessage = .info(text)
            case .needsConnection: syncMessage = .connect
            case .chooseNozzle(let choice): syncNozzleChoice = choice
            case .failed(let text): syncMessage = .failure(text)
            }
        }
    }

    /// Left / Right nozzle as raised tiles, "0.4 mm · Standard" (calm spec).
    /// One menu per nozzle holds its diameter and flow (backlog §17: full words).
    /// Passive rack slots can be narrower than a tappable menu. An entire row
    /// scrolls only when those minimum widths no longer fit in the panel.
    private static let nozzleSlotWidth: CGFloat = 53
    private static let nozzleSlotMinimum: CGFloat = 38

    private var nozzleBox: some View {
        typealias Box = StudioNozzleBoxPresentation
        let printer = currentPrinter
        let chosen = printer?.nozzleDiameters.first
        // The printer's own hotends when the connected printer is this project's model; else the project's setup.
        let reported = groupingHotends.value
        let live: [Box.Slot]? = reported.printerModel != nil && reported.printerModel == printer?.printerModel
            ? Box.slots(left: reported.left, right: reported.right ?? [], chosen: chosen) : nil
        // Several sizes on one plate: the project's own hotends, each with its size, are what slices.
        let several = model.selection.severalSizes
        let slots = (several ? nil : live) ?? Box.slots(
            runs: (0..<nozzleCount).map { side in
                model.selection.nozzleConfiguration.indices.contains(side)
                    ? model.selection.nozzleConfiguration[side] : [StudioNozzleCount(volumeType: 0, count: 1)]
            }, diameters: printer?.nozzleDiameters ?? [])
        let severalSupport = printer?.severalSizes
        let held: [Double]? = live == nil ? nil
            : ([reported.left] + (reported.right ?? []).map(Optional.some)).compactMap { $0?.diameter }
        let sizes = Box.sizes(
            variants: model.catalog.printers.filter { $0.system == true && !$0.printerModel.isEmpty && $0.printerModel == printer?.printerModel }
                .compactMap { preset in preset.nozzleDiameters.first.map { (name: preset.name, diameter: $0) } },
            selected: model.selection.printer, held: held)
        let spools: [StudioPrinterSyncSlot]? = inventory.flatMap {
            StudioProjectSpoolMatcher.printerMatches(selection: model.selection, catalog: model.catalog, inventory: $0) ? $0.slots : nil
        }
        let enabled = busyReason == nil
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack(spacing: StudioSpace.x8) {
                Text("Nozzle").studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: StudioSpace.x8)
                Button { actions.openProfiles(.printer, 0, false, nil) } label: {
                    HStack(spacing: StudioSpace.x4) {
                        StudioSymbol("gearshape", size: 13, relativeTo: .footnote, color: StudioColor.textSecondary)
                        Text("Settings").studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                        StudioSymbol("chevron.right", size: 10, relativeTo: .caption, weight: .semibold, color: StudioColor.textTertiary)
                    }
                    .frame(minHeight: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Nozzle settings")
                .accessibilityIdentifier("profiles.nozzle.settings")
                .studioDisabledReason(busyReason)
            }
            if sizes.count > 1 {
                HStack(spacing: StudioSpace.x8) {
                    ForEach(sizes) { size in
                        let selected = size.selected && !several
                        Button {
                            guard !selected else { return }
                            // In several-sizes mode the printer preset is already this size's: back to one size here.
                            if several && size.preset == model.selection.printer { Task { _ = await model.useOneSize() } }
                            else { actions.openProfiles(.printer, 0, false, size.preset) }
                        } label: {
                            sizePill(size.label, selected: selected, available: size.available && enabled, width: 48)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(size.label + " millimeter nozzles")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("profiles.nozzle.size." + size.label)
                        .studioDisabledReason(busyReason ?? (size.available || several ? nil : "The printer holds no \(size.label) mm hotend."))
                    }
                    // Desktop's "Multi-diameter mode" (H3C): each hotend keeps its own size.
                    if severalSupport != nil {
                        Button {
                            guard !several else { return }
                            Task { _ = await model.useSeveralSizes() }
                        } label: {
                            sizePill("Mixed", selected: several, available: enabled, width: 64)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Several nozzle sizes")
                        .accessibilityHint("Each hotend keeps its own size, and each filament picks the size it prints with.")
                        .accessibilityAddTraits(several ? .isSelected : [])
                        .accessibilityIdentifier("profiles.nozzle.size.mixed")
                        .studioDisabledReason(busyReason)
                    }
                }
            }
            // Three points leave room for two 44 pt menus and five rack slots in the compact panel.
            let row = HStack(spacing: 3) {
                ForEach(Array(slots.enumerated()), id: \.element.id) { position, slot in
                    nozzleSlot(slot, position: position, of: slots)
                }
            }
            ViewThatFits(in: .horizontal) {
                row.frame(maxWidth: .infinity, alignment: .leading)
                ScrollView(.horizontal, showsIndicators: false) { row }
            }
            if let spools, nozzleCount == 2 {
                HStack(spacing: StudioSpace.x12) {
                    nozzleSide("L", units: Box.units(spools, side: 1))
                    Rectangle().fill(StudioColor.divider).frame(width: 1, height: 18).accessibilityHidden(true)
                    nozzleSide("R", units: Box.units(spools, side: 2))
                    Spacer(minLength: 0)
                }
                .padding(.top, StudioSpace.x2)
            }
        }
        .padding(StudioSpace.x12)
        .overlay(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("profiles.nozzle.box")
    }

    private func sizePill(_ label: String, selected: Bool, available: Bool, width: CGFloat) -> some View {
        Text(label).studioFont(.rowLabel, weight: selected ? .semibold : nil).monospacedDigit()
            .foregroundStyle(selected ? StudioColor.onAccent : (available ? StudioColor.textPrimary : StudioColor.textDisabled))
            .frame(width: width, height: 30)
            .background(selected ? StudioColor.accentFill : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? Color.clear : StudioColor.fieldBorder, lineWidth: 1))
            .contentShape(Rectangle())
    }

    /// Several sizes: the nozzle size a filament prints with, and its menu. It offers the sizes the
    /// hotends are set to that this filament has a preset for; a size with more than one flow names
    /// the flow. TPU285 hotends serve 2.85 mm TPU only (is_nozzle_printable_for_filament).
    private func filamentSizeMenu(_ index: Int, preset: StudioPreset?) -> (size: String, menu: SidebarMenu) {
        let selection = model.selection
        let size = selection.alignedNozzleSizes.indices.contains(index) ? selection.alignedNozzleSizes[index] : "?"
        let flow = selection.filamentVolumeMap.indices.contains(index) ? selection.filamentVolumeMap[index] : 0
        let wantsTPU285 = preset?.filamentExtruderVariants.contains { $0.contains("TPU285") } ?? false
        let runs = selection.nozzleConfiguration.first?.filter { $0.count > 0 } ?? []
        var pairs: [(size: String, flow: Int)] = []
        for run in runs {
            guard let runSize = run.diameter, (run.volumeType == 4) == wantsTPU285,
                  preset?.nozzleSizes.isEmpty != false || preset!.nozzleSizes.contains(runSize),
                  !pairs.contains(where: { $0.size == runSize && $0.flow == run.volumeType }) else { continue }
            pairs.append((runSize, run.volumeType))
        }
        pairs.sort { (Double($0.size) ?? 0, $0.flow) < (Double($1.size) ?? 0, $1.flow) }
        var handlers: [String: () -> Void] = [:]
        let entries = pairs.map { pair -> StudioNativeMenuButton.Entry in
            let id = "profiles.filament.size.\(index + 1).\(pair.size).\(pair.flow)"
            let named = pairs.filter { $0.size == pair.size }.count > 1
            handlers[id] = { Task { _ = await model.setFilamentNozzle(index, size: pair.size, flow: pair.flow) } }
            return .action(.init(id: id, title: pair.size + " mm" + (named ? " · " + StudioNozzleFlow.label(pair.flow) : ""),
                                 selected: pair.size == size && (!named || pair.flow == flow)))
        }
        return (size, SidebarMenu(entries: entries, actions: handlers))
    }

    @ViewBuilder private func filamentSizeChip(_ index: Int, preset: StudioPreset?) -> some View {
        let (size, menu) = filamentSizeMenu(index, preset: preset)
        let entries = menu.entries
        let enabled = busyReason == nil
        Text(size).studioFont(.rowLabel, weight: .semibold).monospacedDigit()
            .foregroundStyle(enabled ? StudioColor.textPrimary : StudioColor.textDisabled)
            .frame(width: 40, height: 30)
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioColor.fieldBorder, lineWidth: 1))
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
            .accessibilityHidden(true)
            .overlay {
                StudioNativeMenuButton(entries: [.group(id: "profiles.filament.sizes.\(index + 1)", title: "Filament \(index + 1) · Nozzle size",
                                                        inline: true, children: entries)],
                    enabled: enabled && !entries.isEmpty, actions: menu.actions,
                    accessibilityLabel: "Filament \(index + 1) nozzle size",
                    accessibilityValue: size + " millimeters",
                    identifier: "profiles.filament.size.\(index + 1)")
            }
            .help(busyReason ?? "Nozzle size for filament \(index + 1)")
            .studioDisabledReason(busyReason ?? (entries.isEmpty ? "No hotend fits this filament. Set a hotend's size in the Nozzle box." : nil))
    }

    /// Several sizes: one hotend's menu, its size and its flow (only pairs Bambu makes).
    private func hotendMenu(_ position: Int, size current: String, flow currentFlow: Int, support: StudioSeveralSizes) -> SidebarMenu {
        var handlers: [String: () -> Void] = [:]
        let prefix = "profiles.nozzle.hotend.\(position + 1)."
        let sizes = support.sizes.map { size -> StudioNativeMenuButton.Entry in
            let id = prefix + "size." + size
            let flows = support.flows(at: size)
            let flow = flows.contains(currentFlow) ? currentFlow : (flows.first ?? 0)
            handlers[id] = { Task { _ = await model.setHotend(extruder: 0, slot: position, size: size, flow: flow) } }
            return .action(.init(id: id, title: size + " mm", selected: size == current))
        }
        let flows = support.flows(at: current).map { flow -> StudioNativeMenuButton.Entry in
            let id = prefix + "flow.\(flow)"
            handlers[id] = { Task { _ = await model.setHotend(extruder: 0, slot: position, size: current, flow: flow) } }
            return .action(.init(id: id, title: StudioNozzleFlow.label(flow), selected: flow == currentFlow))
        }
        return SidebarMenu(entries: [
            .group(id: prefix + "sizes", title: "Hotend \(position + 1) · Size", inline: true, children: sizes),
            .group(id: prefix + "flows", title: "Flow", inline: true, children: flows),
        ], actions: handlers)
    }

    /// One hotend slot. The first slot of each nozzle carries that nozzle's
    /// menu (size, flow, setup), as the two nozzle tiles did.
    @ViewBuilder private func nozzleSlot(_ slot: StudioNozzleBoxPresentation.Slot, position: Int,
                                         of slots: [StudioNozzleBoxPresentation.Slot]) -> some View {
        let face = VStack(spacing: 2) {
            StudioHotendGlyph(label: slot.label, dimmed: slot.dimmed)
            Text(slot.diameter).studioFont(.rowLabel, weight: slot.dimmed ? .regular : .semibold).monospacedDigit()
                .foregroundStyle(slot.dimmed ? StudioColor.textTertiary : StudioColor.textPrimary)
            Text(slot.flow.isEmpty ? " " : slot.flow).studioFont(.caption)
                .foregroundStyle(slot.dimmed ? StudioColor.textTertiary : StudioColor.textSecondary)
        }
        .lineLimit(1).minimumScaleFactor(0.7)
        .padding(.vertical, StudioSpace.x8)
        .frame(maxWidth: .infinity)
        .background(StudioColor.raised.opacity(slot.dimmed ? 0.45 : 1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        // Which nozzle's menu this slot opens: the first slot of the left, the first of the right.
        let firstRight = slots.firstIndex { $0.label.hasPrefix("R") }
        let nozzle: Int? = position == 0 ? 0 : (position == firstRight && nozzleCount > 1 ? 1 : nil)
        let hotends = model.selection.nozzleConfiguration.first?.filter { $0.count > 0 }.flatMap { Array(repeating: $0, count: $0.count) } ?? []
        let individualMenu = model.selection.severalSizes && hotends.indices.contains(position)
            ? currentPrinter?.severalSizes : nil
        let minimumWidth = nozzle != nil || individualMenu != nil ? StudioSize.minimumTarget : Self.nozzleSlotMinimum
        Group {
            if let support = individualMenu {
                // Several sizes: every hotend has its own size and flow.
                let hotend = hotends[position]
                let menu = hotendMenu(position, size: hotend.diameter ?? support.anchor, flow: hotend.volumeType, support: support)
                StudioNativeMenuLabel(entries: menu.entries, actions: menu.actions, title: "Hotend \(position + 1)", value: slot.spoken,
                                      identifier: "profiles.nozzle.slot." + slot.label, enabled: busyReason == nil) { face.contentShape(Rectangle()) }
                    .menuStyle(.button).menuIndicator(.hidden)
                    .buttonStyle(StudioPressStyle(fill: .raised, radius: 8))
                    .accessibilityLabel("Hotend \(position + 1)")
                    .accessibilityValue(slot.spoken)
                    .accessibilityIdentifier("profiles.nozzle.slot." + slot.label)
                    .studioDisabledReason(busyReason)
            } else if let nozzle {
                let menu = nozzleNativeMenu(nozzle)
                let flow = flowLabel(nozzle)
                let value = diameterLabel(nozzle) + " mm" + (flow == "–" ? "" : ", " + flowTitle(nozzle))
                StudioNativeMenuLabel(entries: menu.entries, actions: menu.actions, title: extruderTitle(nozzle), value: value,
                                      identifier: "profiles.nozzle.\(nozzle + 1)", enabled: busyReason == nil) { face.contentShape(Rectangle()) }
                    .menuStyle(.button).menuIndicator(.hidden)
                    .buttonStyle(StudioPressStyle(fill: .raised, radius: 8))
                    .accessibilityLabel(extruderTitle(nozzle))
                    .accessibilityValue(value)
                    .accessibilityIdentifier("profiles.nozzle.\(nozzle + 1)")
                    .help(busyReason ?? extruderTitle(nozzle))
                    .studioDisabledReason(busyReason)
            } else {
                face.accessibilityElement(children: .ignore).accessibilityLabel(slot.spoken)
                    .accessibilityIdentifier("profiles.nozzle.slot." + slot.label)
            }
        }
        .frame(minWidth: minimumWidth, idealWidth: minimumWidth, maxWidth: Self.nozzleSlotWidth)
    }

    /// "L" or "R" with that side's AMS units as small icons.
    private func nozzleSide(_ title: String, units: [StudioNozzleBoxPresentation.Unit]) -> some View {
        HStack(spacing: StudioSpace.x8) {
            Text(title).studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
            if units.isEmpty {
                Text("No AMS").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            } else {
                ForEach(units) { StudioAMSMiniIcon(unit: $0) }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((title == "L" ? "Left" : "Right") + " nozzle: "
            + (units.isEmpty ? "no AMS" : "\(units.count) AMS unit\(units.count == 1 ? "" : "s"), \(units.flatMap(\.colors).compactMap { $0 }.count) spools"))
        .accessibilityIdentifier("profiles.nozzle.ams." + title)
    }

    private func diameterLabel(_ index: Int) -> String {
        guard let diameters = currentPrinter?.nozzleDiameters, !diameters.isEmpty else { return currentPrinter?.printerVariant ?? "–" }
        return String(format: "%g", diameters[min(index, diameters.count - 1)])
    }

    private func nozzleNativeMenu(_ index: Int) -> SidebarMenu {
        typealias Entry = StudioNativeMenuButton.Entry
        var handlers: [String: () -> Void] = [:]
        let prefix = "profiles.nozzle.\(index + 1)."
        // One catalog lookup, not one per catalog printer.
        let current = currentPrinter
        let printerModel = current?.printerModel ?? ""
        let variants = model.catalog.printers.filter {
            $0.system == true && $0.printerModel == printerModel && !$0.printerModel.isEmpty
        }.sorted {
            let lhs = $0.nozzleDiameters.first ?? 0, rhs = $1.nozzleDiameters.first ?? 0
            return lhs == rhs ? $0.name < $1.name : lhs < rhs
        }
        let diameters = variants.map { preset -> Entry in
            let id = prefix + "diameter." + preset.name
            handlers[id] = {
                if preset.name != model.selection.printer { actions.openProfiles(.printer, 0, false, preset.name) }
            }
            return .action(.init(id: id, title: preset.nozzleDiameters.first.map { String(format: "%g mm", $0) } ?? preset.displayName,
                                 selected: preset.name == model.selection.printer))
        }
        let flows = current?.nozzleCapabilities.indices.contains(index) == true ? current!.nozzleCapabilities[index].flows : []
        let choices = flows.map { choice -> Entry in
            let id = prefix + "flow.\(choice.value)"
            handlers[id] = { chooseFlow(choice.value, extruder: index) }
            return .action(.init(id: id, title: choice.label,
                                 selected: model.selection.nozzleVolumeTypes.indices.contains(index) && model.selection.nozzleVolumeTypes[index] == choice.value))
        }
        handlers[prefix + "setup"] = { actions.openProfiles(.printer, 0, false, nil) }
        return SidebarMenu(entries: [
            .group(id: prefix + "diameters", title: extruderTitle(index) + " · Nozzle diameter", inline: true, children: diameters),
            .group(id: prefix + "flows", title: "Flow", inline: true, children: choices),
            .group(id: prefix + "tools", title: "", inline: true, children: [
                .action(.init(id: prefix + "setup", title: "Nozzle setup…", systemImage: "slider.horizontal.3"))
            ])
        ], actions: handlers)
    }

    private func flowLabel(_ index: Int) -> String {
        guard model.selection.nozzleVolumeTypes.indices.contains(index) else { return "–" }
        let mode = model.selection.nozzleVolumeTypes[index]
        return mode == 2 ? "Mixed" : StudioNozzleFlow.label(mode)
    }

    private func flowTitle(_ index: Int) -> String {
        let label = flowLabel(index)
        return label == "Standard" ? "Standard flow" : label == "Mixed" ? "Mixed flow" : label
    }

    /// A menu's choices as an inline picker, so the checkmark gets its own
    /// column and every row lines up (a checkmark Label indented only the
    /// chosen row; aesthetic-pro C1).
    private func menuPicker<Value: Hashable>(_ title: String, current: Value, options: [(value: Value, label: String)],
                                             choose: @escaping (Value) -> Void) -> some View {
        Picker(title, selection: Binding(get: { current }, set: { choose($0) })) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in Text(option.label).tag(option.value) }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    private func chooseFlow(_ flow: Int, extruder index: Int) {
        guard !model.selection.nozzleVolumeTypes.indices.contains(index) || model.selection.nozzleVolumeTypes[index] != flow else { return }
        var proposed = model.selection
        guard proposed.nozzleVolumeTypes.indices.contains(index), proposed.nozzleConfiguration.indices.contains(index) else { return }
        let total = max(1, proposed.nozzleConfiguration[index].reduce(0) { $0 + $1.count })
        proposed.nozzleVolumeTypes[index] = flow
        proposed.nozzleConfiguration[index] = [StudioNozzleCount(volumeType: flow, count: total)]
        for filament in proposed.filaments.indices where proposed.filamentMap.indices.contains(filament) &&
            proposed.filamentMap[filament] == index + 1 && proposed.filamentVolumeMap.indices.contains(filament) {
            proposed.filamentVolumeMap[filament] = flow
        }
        Task { await apply(proposed, fallback: .printer) }
    }

    // MARK: - Project Filaments (2.2.2)

    private var materialColors: [String] {
        model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) ?? []
    }

    private var purgeDefinition: StudioSettingDefinition? {
        model.settingDefinitions.first { $0.key == "prime_volume_mode" && !$0.enumChoices.isEmpty }
    }

    /// The project's mixed filaments (StudioMixedFilament.swift), by 0-based slot.
    private var mixes: [Int: StudioMixedFilament] { model.mixedFilaments }
    @State private var mixedRequest: StudioMixedFilamentRequest?
    /// Why a mix can't be added now; nil when it can.
    private var mixReason: String? {
        if let busyReason { return busyReason }
        if model.selection.filaments.count >= 32 { return "A project holds up to 32 filaments" }
        if model.selection.filaments.count - mixes.count < 2 { return "A mix needs two filaments in the project" }
        return nil
    }

    private var addReason: String? {
        if let busyReason { return busyReason }
        if model.selection.filaments.count >= 32 { return "A project holds up to 32 filaments" }
        // Mixes come after the filaments they are made of (the engine counts on it).
        if !mixes.isEmpty { return "Remove the mixed filaments before adding another filament" }
        if model.selection.filamentMapMode == .customNozzles { return "Custom nozzles are set for each filament. Choose another Filament grouping mode to add filaments." }
        return nil
    }

    private var removeReason: String? {
        if let busyReason { return busyReason }
        if model.selection.filaments.count <= 1 { return "A project needs at least one filament" }
        return nil
    }

    /// Desktop's "Project Filaments": − and + in the header (calm spec), the
    /// rarer tools in its ⋯ menu, then one calm row per filament.
    private var filamentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sidebarHeader("This project's filaments", symbol: "circle.hexagongrid", collapsed: .constant(false)) {
                Menu { filamentToolsMenu } label: {
                    StudioSymbol("ellipsis.circle", size: 20, relativeTo: .body,
                                 color: model.busy ? StudioColor.textDisabled : StudioColor.textSecondary)
                        .frame(width: StudioSize.iconButton, height: StudioSize.iconButton)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button).menuIndicator(.hidden)
                .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.control))
                .studioIconButton("Filament options", symbol: "ellipsis.circle")
                .accessibilityIdentifier("profiles.filament.manage")
                .disabled(model.busy)
                StudioIconButton("Remove the last filament", symbol: "minus", tint: StudioColor.textSecondary, reason: removeReason,
                                 identifier: "profiles.filament.remove") { removeLastFilament() }
                StudioIconButton("Duplicate last filament", symbol: "plus", tint: StudioColor.textSecondary, reason: addReason,
                                 identifier: "profiles.filament.add.open") { addFilament() }
            }
            if !filamentCollapsed { filamentBody }
        }
    }

    /// Which nozzle prints each filament, on a two-nozzle printer.
    private struct NozzleGrouping {
        let context: StudioNozzleGrouping.Context
        let filaments: [StudioNozzleGrouping.Filament]
        /// An automatic mode decides the sides when the plate is sliced.
        let pending: Bool
        let slicedSides: [Int]?
    }
    private var nozzleGrouping: NozzleGrouping? {
        let context = StudioNozzleGroupingEditor.context(model: model, hotends: groupingHotends.value)
        guard context.nozzleCount == 2 else { return nil }
        var sides: [Int]?
        if model.selection.filamentMapMode.isAutomatic, let routing = model.completedRouting {
            var found = Array(repeating: 0, count: model.selection.filaments.count)
            for material in routing.materials where found.indices.contains(material.id - 1) {
                found[material.id - 1] = material.nozzles.first?.extruder ?? 0
            }
            sides = found
        }
        return NozzleGrouping(context: context, filaments: StudioNozzleGrouping.filaments(context, actualSides: sides),
                              pending: model.selection.filamentMapMode.isAutomatic && sides == nil, slicedSides: sides)
    }

    /// The nozzle a filament prints on, as a chip that changes it: none on a
    /// one-nozzle printer, "Auto" until an automatic mode has been sliced,
    /// otherwise the side. Choosing a side moves the filament there.
    @ViewBuilder private func nozzleChip(_ index: Int, grouping: NozzleGrouping) -> some View {
        if let filament = grouping.filaments.first(where: { $0.index == index }) {
            nozzleChip(index, filament: filament, grouping: grouping)
        }
    }

    private func nozzleChip(_ index: Int, filament: StudioNozzleGrouping.Filament, grouping: NozzleGrouping) -> some View {
        do {
            let printerModel = grouping.context.printer?.printerModel
            let current = StudioNozzleGrouping.sideTitle(filament.side, printerModel: printerModel)
            let title = grouping.pending ? "Auto" : current
            let enabled = busyReason == nil
            let sides = [StudioNozzleGrouping.left, StudioNozzleGrouping.right]
            let prefix = "profiles.filament.nozzle.\(index + 1)"
            let choices = sides.map { side -> StudioNativeMenuButton.Entry in
                let blocked = StudioNozzleGrouping.flow(for: index, on: side, context: grouping.context) == nil
                    ? (StudioNozzleGrouping.blockedMove(index, to: side, context: grouping.context) ?? "Not available for this filament") : nil
                return .action(.init(id: prefix + ".side.\(side)",
                                     title: StudioNozzleGrouping.sideTitle(side, printerModel: printerModel) + " nozzle",
                                     selected: !grouping.pending && filament.side == side,
                                     enabled: blocked == nil || filament.side == side, subtitle: blocked))
            }
            let entries: [StudioNativeMenuButton.Entry] = [
                .group(id: prefix + ".sides", title: grouping.pending ? "Decided when you slice. Choose a side to set it yourself." : "Prints on",
                       inline: true, children: choices),
                .group(id: prefix + ".more", title: "", inline: true,
                       children: [.action(.init(id: prefix + ".edit", title: "Edit grouping…", systemImage: "slider.horizontal.3"))])]
            var actions: [String: () -> Void] = [prefix + ".edit": { groupingEditorOpen = true }]
            let context = grouping.context, slicedSides = grouping.slicedSides
            for side in sides {
                actions[prefix + ".side.\(side)"] = {
                    guard grouping.pending || filament.side != side else { return }
                    Task {
                        if let issue = await StudioNozzleGroupingEditor.move(index, to: side, model: model, context: context, actualSides: slicedSides) {
                            model.error = issue
                        }
                    }
                }
            }
            return HStack(spacing: StudioSpace.x4) {
                Text(title).studioFont(.caption, weight: .semibold)
                StudioSymbol("chevron.down", size: 8, relativeTo: .caption2, weight: .bold,
                             color: enabled ? StudioColor.textTertiary : StudioColor.textDisabled)
            }
            .foregroundStyle(enabled ? StudioColor.textPrimary : StudioColor.textDisabled)
            .padding(.horizontal, StudioSpace.x8)
            .frame(minHeight: 26)
            .background(StudioColor.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(StudioColor.panelBorder, lineWidth: 1))
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
            .accessibilityHidden(true)
            .overlay {
                StudioNativeMenuButton(entries: entries, enabled: enabled, actions: actions,
                                       accessibilityLabel: "Filament \(index + 1) nozzle",
                                       accessibilityValue: grouping.pending ? "Decided when you slice" : current,
                                       identifier: prefix)
            }
            .help(busyReason ?? "The nozzle this filament prints on")
            .studioDisabledReason(busyReason)
        }
    }

    private var filamentBody: some View {
        // Compute the complete project-to-spool match once per presentation.
        // The inventory is display-only and held through short report gaps
        // (StudioSidebarInventorySignal); menu actions revalidate it live, and
        // a held one offers no spool choices: the live report has none.
        let inventory = self.inventory
        let menuSource = FilamentMenuSource(inventory: inventory, choosable: !inventorySignal.holding,
                                            catalog: model.catalog, rank: vendorRank)
        let currentModel = (try? device.printerSyncInventory(.filaments, catalog: model.catalog))?.model
        let currentTopology = StudioSyncedRoutingPresentation.topology(model: currentModel, catalog: model.catalog)
        let currentTitles = StudioDesktopSettingsLayout.bundled?.extruderTitlesByPrinterModel[currentModel ?? ""] ?? []
        // Once for all rows: it reads the printer's report and scans the catalog.
        let grouping = nozzleGrouping
        // Which of the project's filaments the connected printer holds right now.
        // A mixed filament is not a spool: its own filaments are judged on their rows.
        let mixedSlots = Set(mixes.keys)
        let presence = inventory.flatMap {
            StudioProjectPrinterPresence.states(selection: model.selection, colours: materialColors, catalog: model.catalog,
                inventory: $0, routing: model.completedRouting, syncedSlots: model.currentSyncedFilamentSlots(in: $0, device: device))
        }.map { StudioProjectPrinterPresence.ignoringMixes($0, mixed: mixedSlots) }
        return VStack(alignment: .leading, spacing: 0) {
            // Sync would move the grouping to where the spools are.
            let followable = presence?.contains(where: \.isOnOtherSide) == true && inventory.flatMap {
                StudioPrinterSyncAction.followedRoutes(selection: model.selection, colours: materialColors, catalog: model.catalog, inventory: $0)
            } != nil
            if let note = presence.flatMap({ StudioProjectPrinterPresence.summary($0, followable: followable) }) {
                HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x8) {
                    Circle().fill(StudioColor.warning).frame(width: 6, height: 6).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
                    Text(note).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, Self.inset).padding(.bottom, StudioSpace.x8)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("profiles.filament.presence.summary")
            }
            if let connected = syncTargetModel(device.reportedSetupModel) {
                let project = model.catalog.printers.first { $0.name == model.selection.printer }?.printerModel ?? model.selection.printer
                Text("Project uses " + project + ". Connected to " + connected + ".")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .padding(.horizontal, Self.inset).padding(.bottom, StudioSpace.x8)
                    .accessibilityIdentifier("profiles.filament.printerMismatch")
            }
            if dynamicTypeSize >= .xxLarge {
                // Large text keeps one filament per line.
                VStack(spacing: 0) {
                    ForEach(Array(model.selection.filaments.enumerated()), id: \.offset) { index, name in
                        if let mix = mixes[index] { mixedCell(index, mix: mix) } else {
                        filamentRow(index, name: name, menuSource: menuSource, currentModel: currentModel, topology: currentTopology,
                                    titles: currentTitles, grouping: grouping,
                                    presence: presence.flatMap { $0.indices.contains(index) ? $0[index] : nil })
                        }
                    }
                }
                .padding(.horizontal, Self.inset)
            } else {
                // Reserve space for the swatch, full preset name and settings.
                // A solitary filament or a size assignment gets the whole row.
                let single = model.selection.severalSizes || model.selection.filaments.count == 1
                LazyVGrid(columns: single ? [GridItem(.flexible(), spacing: 0)]
                                   : [GridItem(.adaptive(minimum: 204), spacing: StudioSpace.x12)],
                          alignment: .leading, spacing: StudioSpace.x4) {
                    ForEach(Array(model.selection.filaments.enumerated()), id: \.offset) { index, name in
                        filamentCell(index, name: name, menuSource: menuSource, currentModel: currentModel, topology: currentTopology,
                                     titles: currentTitles,
                                     presence: presence.flatMap { $0.indices.contains(index) ? $0[index] : nil })
                    }
                }
                .padding(.horizontal, Self.inset)
                // What the dots mean, only for the dots on show. With nothing
                // in the printer the note above has already said so.
                if let presence, presence.contains(where: \.isHere) {
                    HStack(spacing: StudioSpace.x12) {
                        HStack(spacing: StudioSpace.x4) {
                            Circle().fill(StudioColor.success).frame(width: 7, height: 7)
                            Text("In the printer")
                        }
                        // The amber dot's meaning, for the dots on show: a spool on the
                        // other nozzle's side is in the printer.
                        if presence.contains(where: { !$0.isHere }) {
                            HStack(spacing: StudioSpace.x4) {
                                Circle().fill(StudioColor.warning).frame(width: 7, height: 7)
                                Text("Check spool")
                            }
                        }
                    }
                    .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                    .padding(.horizontal, Self.inset).padding(.top, StudioSpace.x8)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("profiles.filament.presence.legend")
                }
                Color.clear.frame(height: StudioSpace.x8)
            }
            // The legend for the rows' "Loaded" mark: only while a row carries one
            // (the two-column list keeps its dot for "in the printer").
            if dynamicTypeSize >= .xxLarge, model.selection.filaments.indices.contains(where: { index in
                StudioSyncedRoutingPresentation(origin: model.currentSyncedFilamentSlot(index, device: device), model: currentModel,
                                                topology: currentTopology, titles: currentTitles, sensors: inventorySignal.loaded).loaded
            }) {
                HStack(spacing: StudioSpace.x8) {
                    Circle().fill(StudioColor.success).frame(width: 6, height: 6)
                    Text("Loaded in nozzle").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                }
                .padding(.horizontal, Self.inset).padding(.vertical, StudioSpace.x8)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("profiles.filament.routingLegend")
            }
            // ---- Nozzle grouping hook (Milestone 1b): the H2C grouping row
            // (calm spec: under the filament rows) and its editor sheet live
            // in StudioNozzleGroupingSummary.swift.
            StudioNozzleGroupingSummary(model: model, device: device)
                .sheet(isPresented: $groupingEditorOpen) { StudioNozzleGroupingEditor(model: model, device: device) }
            // ---- End nozzle grouping hook
            Color.clear.frame(height: StudioSpace.x8)
        }
    }

    @ViewBuilder private var filamentToolsMenu: some View {
        Button("Add a different filament…", systemImage: "plus.circle") { actions.openProfiles(.filament, 0, true, nil) }
            .disabled(addReason != nil)
            .accessibilityIdentifier("profiles.filament.addDifferent")
        Button("Add mixed filament…", systemImage: "circle.lefthalf.filled") {
            // As desktop: a new mix starts from the last one listed, so similar mixes are quick to make.
            if let last = mixes.max(by: { $0.key < $1.key })?.value { mixedRequest = .init(slot: nil, mix: last) }
            else if let mix = StudioMixedFilament.initial(physicalCount: model.selection.filaments.count - mixes.count) {
                mixedRequest = .init(slot: nil, mix: mix)
            }
        }
        .disabled(mixReason != nil)
        .accessibilityIdentifier("profiles.filament.mix.add")
        Button("Import filament presets…", systemImage: "square.and.arrow.down") { importingPresets = true }
            .accessibilityIdentifier("profiles.filament.import")
        Divider()
        Button("Use AMS materials and colors", systemImage: "tray.and.arrow.down") {
            if device.reportedSetupModel == StudioPrinterSyncObservedInventory.a1MiniModel
                || device.observedPrinterSyncInventory?.modelConflict == true {
                actions.openSync(.filaments)
            } else { syncNow(nozzles: false) }
        }
            .disabled(model.busy)
            .accessibilityIdentifier("profiles.filament.sync")
        if let purge = purgeDefinition {
            Picker("Purge mode", selection: Binding(
                get: { model.effectiveSettings["prime_volume_mode"] ?? "" },
                set: { value in Task { await model.updateSettings(["prime_volume_mode": value]) } })) {
                ForEach(purge.enumChoices) { choice in
                    VStack {
                        Text(choice.label)
                        Text(purgeDescription(choice.value))
                    }.tag(choice.value)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("profiles.purge-mode")
        }
        Button("Add or remove filaments…", systemImage: "list.bullet") { actions.openProfiles(.filament, 0, false, nil) }
        if model.selection.filaments.count > 1 {
            Button("Flushing volumes…", systemImage: "drop") { flushingOpen = true }
                .accessibilityIdentifier("profiles.flushing")
        }
    }

    private func purgeDescription(_ value: String) -> String {
        value.lowercased().contains("sav") || value.lowercased().contains("prime")
            ? "Less waste, faster. Colors may mix slightly."
            : "Best quality."
    }

    /// One filament in the two-column list: its number on its color (tap to
    /// change the color; a dot says whether the printer holds it), its name
    /// (the preset menu) and an edit button (its settings).
    @ViewBuilder private func filamentCell(_ index: Int, name: String, menuSource: FilamentMenuSource, currentModel: String?, topology: [Int]?,
                                           titles: [String], presence: StudioProjectPrinterPresence.State?) -> some View {
        if let mix = mixes[index] { mixedCell(index, mix: mix) }
        else { physicalFilamentCell(index, name: name, menuSource: menuSource, currentModel: currentModel, topology: topology,
                                    titles: titles, presence: presence) }
    }

    /// A mixed filament in the list: its blended color, what it is made of, and a tap to change it.
    private func mixedCell(_ index: Int, mix: StudioMixedFilament) -> some View {
        let colors = StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"])
        let enabled = busyReason == nil
        // The half-circle says "mix"; the cell is narrow, so the text is only what it is made of.
        let title = mix.compactTitle
        return HStack(spacing: StudioSpace.x4) {
            StudioFilamentChip(number: index + 1, color: colors.value(at: index), size: 28)
                .frame(width: 36, height: StudioSize.minimumTarget)
                .accessibilityHidden(true)
            Button { mixedRequest = .init(slot: index, mix: mix) } label: {
                HStack(spacing: StudioSpace.x4) {
                    StudioSymbol("circle.lefthalf.filled", size: 11, relativeTo: .caption, weight: .semibold,
                                 color: enabled ? StudioColor.textTertiary : StudioColor.textDisabled)
                    Text(title).studioFont(.rowLabel).foregroundStyle(enabled ? StudioColor.textPrimary : StudioColor.textDisabled)
                        .lineLimit(1).truncationMode(.tail)
                }
                .padding(.horizontal, StudioSpace.x8)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(StudioColor.fieldBorder, lineWidth: 1))
                .frame(minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Filament \(index + 1)")
            .accessibilityValue("Mixed filament, " + mix.title)
            .accessibilityHint("Changes the mix")
            .accessibilityIdentifier("profiles.filament.mix.\(index + 1)")
            .studioDisabledReason(busyReason)
            Button { removeFilament(index) } label: {
                StudioSymbol("trash", size: 12, relativeTo: .caption, weight: .semibold,
                             color: enabled ? StudioColor.textSecondary : StudioColor.textDisabled)
                    .frame(width: 30, height: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove mixed filament \(index + 1)")
            .accessibilityIdentifier("profiles.filament.mix.remove.\(index + 1)")
            .studioDisabledReason(busyReason)
        }
    }

    private func physicalFilamentCell(_ index: Int, name: String, menuSource: FilamentMenuSource, currentModel: String?, topology: [Int]?,
                                      titles: [String], presence: StudioProjectPrinterPresence.State?) -> some View {
        let colors = StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"])
        let value = colors.value(at: index)
        let preset = model.catalog.filaments.first { $0.name == name }
        let shown = preset?.displayName ?? name
        let origin = model.currentSyncedFilamentSlot(index, device: device)
        let routing = StudioSyncedRoutingPresentation(origin: origin, model: currentModel, topology: topology, titles: titles, sensors: inventorySignal.loaded)
        // Only what Sync established; a filament not matched to a slot says so.
        let detail = [routing.slot, routing.nozzle, routing.loaded ? "Loaded" : nil].compactMap { $0 }.joined(separator: ", ")
        let enabled = busyReason == nil
        let menu = filamentMenu(index, source: menuSource)
        return HStack(spacing: StudioSpace.x4) {
            ZStack {
                StudioFilamentChip(number: index + 1, color: value, size: 28, materialName: preset?.filamentType)
                    .overlay(alignment: .topTrailing) {
                        if let presence {
                            Circle().fill(presence.isHere ? StudioColor.success : StudioColor.warning)
                                .frame(width: 10, height: 10)
                                .overlay(Circle().strokeBorder(StudioColor.surface, lineWidth: 2))
                                .offset(x: 4, y: -4)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityHidden(true)
                StudioFilamentNativeColorWell(color: colorBinding(index, current: value.color),
                    enabled: !model.busy && materialColors.count == model.selection.filaments.count,
                    title: "Project filament \(index + 1) color",
                    identifier: "profiles.filament.color.\(index + 1)",
                    value: Self.hexString(value.color) ?? "Custom color")
                    .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                    .opacity(0.02)
            }
            .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)

            HStack(spacing: StudioSpace.x4) {
                StudioSymbol("chevron.down", size: 10, relativeTo: .caption, weight: .semibold,
                             color: enabled ? StudioColor.textTertiary : StudioColor.textDisabled)
                VStack(alignment: .leading, spacing: 0) {
                    Text(shown).studioFont(.rowLabel).foregroundStyle(enabled ? StudioColor.textPrimary : StudioColor.textDisabled)
                        .lineLimit(1).truncationMode(.middle)
                    if case let .alternate(slot, color) = presence {
                        StudioAlternateSpoolLabel(slot: slot, color: color)
                    }
                }
            }
            .padding(.horizontal, StudioSpace.x8)
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(StudioColor.fieldBorder, lineWidth: 1))
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
            .accessibilityHidden(true)
            .overlay {
                StudioNativeMenuButton(entries: menu.entries, enabled: enabled, actions: menu.actions,
                    accessibilityLabel: "Filament \(index + 1)",
                    accessibilityValue: ([shown] + (detail.isEmpty ? [] : [detail])
                        + (presence.map { [StudioProjectPrinterPresence.text($0)] } ?? [])).joined(separator: ", "),
                    identifier: index == 0 ? "profiles.filament.open" : "profiles.filament.open.\(index + 1)")
            }
            .help(busyReason ?? "Filament \(index + 1)")
            .studioDisabledReason(busyReason)

            if model.selection.severalSizes { filamentSizeChip(index, preset: preset) }

            Button { actions.openSettings(.filament, index) } label: {
                StudioSymbol("ellipsis", size: 11, relativeTo: .caption, weight: .bold,
                             color: enabled ? StudioColor.textSecondary : StudioColor.textDisabled)
                    .frame(width: 22, height: 22)
                    .overlay(Circle().strokeBorder(enabled ? StudioColor.textTertiary : StudioColor.textDisabled, lineWidth: 1.2))
                    .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Filament \(index + 1) settings")
            .accessibilityIdentifier("profiles.filament.edit.\(index + 1)")
            .studioDisabledReason(busyReason)
        }
        .contextMenu {
            Button("Filament settings…", systemImage: "slider.horizontal.3") { actions.openSettings(.filament, index) }
            Button("Change preset…", systemImage: "list.bullet") { actions.openProfiles(.filament, index, false, nil) }
            Button("Delete", systemImage: "trash", role: .destructive) { removeFilament(index) }
                .disabled(removeReason != nil || model.selection.filaments.count < 2)
            if model.selection.filaments.count > 1 {
                Menu("Merge with", systemImage: "arrow.triangle.merge") {
                    ForEach(model.selection.filaments.indices.filter { $0 != index }, id: \.self) { other in
                        Button("Filament \(other + 1) · " + filamentName(other)) { removeFilament(index, mergingInto: other) }
                    }
                }
                .disabled(removeReason != nil)
            }
        }
    }

    private func filamentRow(_ index: Int, name: String, menuSource: FilamentMenuSource, currentModel: String?, topology: [Int]?,
                             titles: [String], grouping: NozzleGrouping?,
                             presence: StudioProjectPrinterPresence.State? = nil) -> some View {
        let colors = StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"])
        let value = colors.value(at: index)
        let preset = model.catalog.filaments.first { $0.name == name }
        let shown = preset?.displayName ?? name
        let origin = model.currentSyncedFilamentSlot(index, device: device)
        let routing = StudioSyncedRoutingPresentation(origin: origin, model: currentModel, topology: topology, titles: titles, sensors: inventorySignal.loaded)
        let slotName = routing.slot, nozzle = routing.nozzle, loaded = routing.loaded
        // Only say what Sync established. A project filament that has not been
        // matched to a printer slot shows no routing at all, not "Unknown".
        let detail = [slotName, nozzle, loaded ? "Loaded" : nil].compactMap { $0 }.joined(separator: ", ")
        let enabled = busyReason == nil
        return HStack(spacing: StudioSpace.x12) {
            Text("\(index + 1)").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                .frame(width: 16)
            ZStack {
                Circle().fill(value.color).frame(width: 18, height: 18)
                    .overlay(Circle().strokeBorder(StudioColor.fieldBorder, lineWidth: 1))
                    .accessibilityHidden(true)
                StudioFilamentNativeColorWell(color: colorBinding(index, current: value.color),
                    enabled: !model.busy && materialColors.count == model.selection.filaments.count,
                    title: "Project filament \(index + 1) color",
                    identifier: "profiles.filament.color.\(index + 1)",
                    value: Self.hexString(value.color) ?? "Custom color")
                    .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                    .opacity(0.02)
            }
            // A 44 pt target whose swatch still starts on the inset.
            .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)

            let menu = filamentMenu(index, source: menuSource)
            let routingLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
                : AnyLayout(HStackLayout(spacing: StudioSpace.x8))
            routingLayout {
                VStack(alignment: .leading, spacing: 1) {
                    Text(shown).studioFont(.body).foregroundStyle(enabled ? StudioColor.textPrimary : StudioColor.textDisabled)
                        .lineLimit(1).truncationMode(.middle)
                    // Whether the connected printer holds this filament: the dot carries the color, the words stay grey.
                    if let presence {
                        HStack(spacing: StudioSpace.x4) {
                            if case let .alternate(slot, color) = presence {
                                StudioAlternateSpoolLabel(slot: slot, color: color)
                            } else {
                                Circle().fill(presence.isHere ? StudioColor.success : StudioColor.warning).frame(width: 6, height: 6)
                                Text(StudioProjectPrinterPresence.text(presence)).studioFont(.caption)
                                    .foregroundStyle(StudioColor.textSecondary).lineLimit(1).minimumScaleFactor(0.85)
                            }
                        }
                        .accessibilityIdentifier("profiles.filament.presence.\(index + 1)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let slotName { Text(slotName).studioFont(.caption).foregroundStyle(StudioColor.textSecondary) }
                if grouping == nil, let nozzle { Text(nozzle).studioFont(.caption).foregroundStyle(StudioColor.textSecondary) }
                if loaded {
                    HStack(spacing: 3) {
                        Circle().fill(StudioColor.success).frame(width: 6, height: 6)
                        Text("Loaded").studioFont(.caption)
                    }.foregroundStyle(StudioColor.successText)
                }
                StudioSymbol("chevron.up.chevron.down", size: 11, relativeTo: .caption, weight: .semibold,
                             color: enabled ? StudioColor.textSecondary : StudioColor.textDisabled)
            }
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
            .accessibilityHidden(true)
            .overlay {
                StudioNativeMenuButton(entries: menu.entries, enabled: enabled, actions: menu.actions,
                    accessibilityLabel: "Filament \(index + 1)",
                    accessibilityValue: ([shown] + (detail.isEmpty ? [] : [detail])
                        + (presence.map { [StudioProjectPrinterPresence.text($0)] } ?? [])).joined(separator: ", "),
                    identifier: index == 0 ? "profiles.filament.open" : "profiles.filament.open.\(index + 1)")
            }
            .help(busyReason ?? "Filament \(index + 1)")
            .studioDisabledReason(busyReason)
            if let grouping { nozzleChip(index, grouping: grouping) }
        }
        .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true) }
        .contextMenu {
            Button("Filament settings…", systemImage: "slider.horizontal.3") { actions.openSettings(.filament, index) }
            Button("Change preset…", systemImage: "list.bullet") { actions.openProfiles(.filament, index, false, nil) }
            // Desktop's Delete: any filament; its objects and paint move to filament 1.
            Button("Delete", systemImage: "trash", role: .destructive) { removeFilament(index) }
                .disabled(removeReason != nil || model.selection.filaments.count < 2)
            // Desktop's Merge with: this filament leaves and its objects and paint use the chosen one.
            if model.selection.filaments.count > 1 {
                Menu("Merge with", systemImage: "arrow.triangle.merge") {
                    ForEach(model.selection.filaments.indices.filter { $0 != index }, id: \.self) { other in
                        Button("Filament \(other + 1) · " + filamentName(other)) { removeFilament(index, mergingInto: other) }
                    }
                }
                .disabled(removeReason != nil)
            }
        }
    }

    /// A filament's preset name as the list shows it.
    private func filamentName(_ index: Int) -> String {
        guard model.selection.filaments.indices.contains(index) else { return "" }
        let name = model.selection.filaments[index]
        return model.catalog.filaments.first { $0.name == name }?.displayName ?? name
    }

    private func colorBinding(_ index: Int, current: Color) -> Binding<Color> {
        let target = StudioFilamentColorTarget(model: model, index: index)
        return Binding(get: { current }, set: { newValue in
            guard let target, let hex = Self.hexString(newValue), target.isCurrent(model) else { return }
            colorTasks[index]?.cancel()
            colorTasks[index] = Task { @MainActor in
                // The colour well reports every drag position; apply the last
                // only to the same project and material slot that opened it.
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled else { return }
                _ = await target.apply(hex, to: model)
            }
        })
    }

    static func hexString(_ color: Color) -> String? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        func byte(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }

    /// The latest inventory, read when it changes (StudioSidebarInventorySignal);
    /// menu actions still validate against the live report when chosen.
    private var inventory: StudioPrinterSyncInventory? { inventorySignal.inventory }

    private func slotBadge(_ slot: StudioPrinterSyncSlot) -> String {
        if (0..<4).contains(slot.amsID), (0..<4).contains(slot.trayID) {
            return String(UnicodeScalar(65 + slot.amsID)!) + "\(slot.trayID + 1)"
        }
        if slot.amsID >= 128 { return "HT-\(String(UnicodeScalar(65 + slot.amsID - 128)!))" }
        return "Ext"
    }

    private func swatch(_ hex: String) -> Image {
        let color = StudioMaterialColors.Value(hex: StudioPrinterSync.normalizedColor(hex) ?? "#808080")?.color ?? .gray
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 18, height: 18))
        let image = renderer.image { context in
            UIColor(color).setFill()
            UIBezierPath(roundedRect: CGRect(x: 1, y: 1, width: 16, height: 16), cornerRadius: 4).fill()
            UIColor.white.withAlphaComponent(0.35).setStroke()
            UIBezierPath(roundedRect: CGRect(x: 1, y: 1, width: 16, height: 16), cornerRadius: 4).stroke()
        }
        return Image(uiImage: image.withRenderingMode(.alwaysOriginal))
    }

    private struct SidebarMenu {
        var entries: [StudioNativeMenuButton.Entry] = []
        var actions: [String: () -> Void] = [:]
    }

    /// The printer report and catalog work every filament row's menu shares,
    /// done once per sidebar update. Each row used to read the inventory again
    /// and match every reported spool against the whole catalog, and that ran
    /// on every printer report while connected.
    private struct FilamentMenuSource {
        let inventory: StudioPrinterSyncInventory?
        /// False while `inventory` is held through a report gap: its spools
        /// show, disabled, since choosing one would fail validation.
        let choosable: Bool
        /// The preset each reported spool offers, by slot.
        let slotPresets: [String: StudioPreset]
        /// The owner's own presets by brand, like the system ones (owner, 15 Nov 2026: "organized by
        /// brand, not a whole list of filaments all together").
        let user: [(brand: String, presets: [StudioPreset])]
        let project: [StudioPreset]
        let vendors: [(vendor: String, types: [(type: String, presets: [StudioPreset])])]

        init(inventory: StudioPrinterSyncInventory?, choosable: Bool, catalog: ProfileCatalogState, rank: (String) -> Int) {
            self.inventory = inventory
            self.choosable = choosable
            var slots: [String: StudioPreset] = [:]
            for slot in inventory?.slots ?? [] where slots[slot.id] == nil {
                if let preset = StudioPrinterSync.presets(for: slot, catalog: catalog).first { slots[slot.id] = preset }
            }
            slotPresets = slots
            func sorted(_ values: [StudioPreset]) -> [StudioPreset] {
                values.sorted { $0.displayName == $1.displayName ? $0.name < $1.name : $0.displayName < $1.displayName }
            }
            let compatible = catalog.filaments.filter(\.compatible)
            let known = Array(Set(catalog.filaments.map(\.filamentVendor).filter { !$0.isEmpty }))
            let mine = Dictionary(grouping: compatible.filter { $0.origin == .user }) { StudioPresetBrand.of($0, known: known) }
            user = mine.keys.sorted { (rank($0), $0.lowercased()) < (rank($1), $1.lowercased()) }.map { ($0, sorted(mine[$0] ?? [])) }
            project = sorted(compatible.filter { $0.origin == .project })
            let byVendor = Dictionary(grouping: compatible.filter { $0.origin == .system }) {
                $0.filamentVendor.isEmpty ? "Other" : $0.filamentVendor
            }
            vendors = byVendor.keys.sorted { rank($0) == rank($1) ? $0 < $1 : rank($0) < rank($1) }.map { vendor in
                let types = Dictionary(grouping: byVendor[vendor] ?? []) { $0.filamentType.isEmpty ? "Other" : $0.filamentType }
                return (vendor, types.keys.sorted().map { ($0, sorted(types[$0] ?? [])) })
            }
        }
    }

    /// Compare a complete value tree before touching UIKit's open menu. Device
    /// reports may refresh callbacks without replacing its scroll/submenu state.
    private func filamentMenu(_ index: Int, source: FilamentMenuSource) -> SidebarMenu {
        typealias Entry = StudioNativeMenuButton.Entry
        typealias Item = StudioNativeMenuButton.Item
        var entries: [Entry] = []
        var handlers: [String: () -> Void] = [:]
        let prefix = "profiles.filament.\(index)."
        let current = model.selection.filaments.indices.contains(index) ? model.selection.filaments[index] : ""
        let target = StudioFilamentColorTarget(model: model, index: index)
        func action(_ item: Item, _ handler: @escaping () -> Void) -> Entry {
            handlers[item.id] = handler
            return .action(item)
        }
        func presets(_ values: [StudioPreset], group: String) -> [Entry] {
            values.map { preset in
                action(Item(id: prefix + group + "." + preset.name, title: preset.displayName, selected: preset.name == current)) {
                    choose(preset.name, index: index, color: nil)
                }
            }
        }
        if let inventory = source.inventory {
            for extruder in Set(inventory.slots.map(\.logicalExtruder)).sorted() {
                let items = inventory.slots.filter { $0.logicalExtruder == extruder }.sorted {
                    $0.amsID == $1.amsID ? $0.trayID < $1.trayID : $0.amsID < $1.amsID
                }.map { slot in
                    let candidate = source.slotPresets[slot.id]
                    let color = StudioPrinterSync.normalizedColor(slot.color) ?? "#808080"
                    let contentID = (candidate?.name ?? "unavailable") + "." + color
                    let choice = !source.choosable || StudioPrinterSync.normalizedColor(slot.color) == nil ? nil : candidate.flatMap { preset in
                        target.map { StudioReportedSpoolChoice(target: $0, inventory: inventory, slot: slot, presetName: preset.name) }
                    }
                    return action(Item(id: prefix + "slot.\(slot.amsID).\(slot.trayID).\(extruder)." + contentID,
                                       title: slotBadge(slot) + "  " + (candidate?.displayName ?? slot.material),
                                       enabled: choice != nil,
                                       swatchHex: color)) {
                        if let choice { choose(choice.presetName, index: index, color: slot.color, reported: choice) }
                    }
                }
                entries.append(.group(id: prefix + "extruder.\(extruder)",
                    title: "Use spool: replace project material and color · " + extruderTitle(extruder - 1).replacingOccurrences(of: " Nozzle", with: ""),
                    inline: true, children: items))
            }
        }
        if !source.user.isEmpty {
            // One submenu per brand, as the system presets below.
            let brands = source.user.map { brand, values -> Entry in
                .group(id: prefix + "user." + brand, title: brand, inline: false, children: presets(values, group: "user." + brand))
            }
            entries.append(.group(id: prefix + StudioPresetOrigin.user.title, title: StudioPresetOrigin.user.title, inline: true, children: brands))
        }
        if !source.project.isEmpty {
            entries.append(.group(id: prefix + StudioPresetOrigin.project.title, title: StudioPresetOrigin.project.title, inline: true,
                                  children: presets(source.project, group: StudioPresetOrigin.project.title)))
        }
        let vendorEntries = source.vendors.map { vendor, types -> Entry in
            let groups = types.map { type, values -> Entry in
                .group(id: prefix + "system.\(vendor).\(type)", title: type, inline: true,
                       children: presets(values, group: "system.\(vendor).\(type)"))
            }
            return .group(id: prefix + "vendor." + vendor, title: vendor, inline: false, children: groups)
        }
        entries.append(.group(id: prefix + "system", title: "System presets", inline: true, children: vendorEntries))
        var tools: [Entry] = []
        tools.append(action(Item(id: prefix + "project-colour", title: "Change project color…", systemImage: "paintpalette", enabled: target != nil)) {
            guard let target, target.isCurrent(model) else { return }
            filamentColourSheet = StudioFilamentColourSheet(target: target,
                color: StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"]).value(at: index).color)
        })
        if model.catalog.filaments.contains(where: { !$0.compatible }) {
            tools.append(action(Item(id: prefix + "unsupported", title: "Show unsupported presets…", systemImage: "eye")) {
                actions.openProfiles(.filament, index, false, nil)
            })
        }
        tools.append(action(Item(id: prefix + "browse", title: "Add or remove filaments…", systemImage: "plus.circle")) {
            actions.openProfiles(.filament, index, false, nil)
        })
        tools.append(action(Item(id: "settings.filament.open" + (index > 0 ? ".\(index + 1)" : ""),
                                 title: "Filament settings…", systemImage: "slider.horizontal.3")) {
            actions.openSettings(.filament, index)
        })
        entries.append(.group(id: prefix + "tools", title: "", inline: true, children: tools))
        let request = StudioPresetSaveRequest(scope: .filament, filament: index)
        let modified = model.presetDifference.filaments.indices.contains(index) && !model.presetDifference.filaments[index].isEmpty
        var saving: [Entry] = []
        if model.catalog.filaments.first(where: { $0.name == current })?.origin == .user {
            saving.append(action(Item(id: "preset.save." + request.id, title: "Save preset", systemImage: "square.and.arrow.down",
                                      enabled: modified && !model.busy)) {
                Task { _ = await model.savePreset(request, name: current, replace: true) }
            })
        }
        saving.append(action(Item(id: "preset.saveAs." + request.id, title: "Save preset as…",
                                  systemImage: "square.and.arrow.down.on.square", enabled: !model.busy)) { savingPreset = request })
        saving.append(action(Item(id: "preset.import", title: "Import presets…",
                                  systemImage: "square.and.arrow.down.on.square.fill", enabled: !model.busy)) { importingPresets = true })
        saving.append(action(Item(id: "preset.compare." + request.id, title: "Compare presets…",
                                  systemImage: "rectangle.split.2x1", enabled: !model.busy)) { comparingPresets = request })
        entries.append(.group(id: prefix + "saving", title: "", inline: true, children: saving))
        return SidebarMenu(entries: entries, actions: handlers)
    }

    private func importPresets(_ urls: [URL], replace: Bool) {
        presetImportURLs = urls
        Task { presetImport = await model.importPresets(from: urls, replace: replace) }
    }

    private func vendorRank(_ vendor: String) -> Int {
        vendor.hasPrefix("Bambu") ? 0 : vendor == "Generic" ? 1 : 2
    }

    private func choose(_ name: String, index: Int, color: String?, reported: StudioReportedSpoolChoice? = nil) {
        let validate: (() throws -> Void)? = reported.map { choice in
            { try choice.validate(model: model, inventory: device.printerSyncInventory(.filaments, catalog: model.catalog)) }
        }
        do { try validate?() } catch { model.error = error.localizedDescription; return }
        var proposed = model.selection
        guard proposed.filaments.indices.contains(index) else { return }
        proposed.filaments[index] = name
        var colors: [String]?
        if let color, let normalized = StudioPrinterSync.normalizedColor(color) {
            var current = materialColors
            if current.count == proposed.filaments.count, current.allSatisfy({ StudioPrinterSync.normalizedColor($0) != nil }) {
                current[index] = String(normalized.prefix(7)); colors = current
            }
        }
        if reported != nil && colors == nil {
            model.error = "The project filament colors are incomplete. Review them before using this spool."
            return
        }
        if proposed == model.selection && colors == nil { return }
        let color = colors.map { $0[index] }
        var didApply: (() -> Void)?
        if let reported, let colors {
            var slots = model.currentSyncedFilamentSlots(in: reported.inventory, device: device)
            slots[index] = reported.slot
            didApply = {
                model.recordChosenFilamentSlots(project: reported.target.project, selection: proposed,
                    colors: colors, inventory: reported.inventory, slots: slots, chosenIndex: index, device: device)
            }
        }
        Task {
            await apply(proposed, colors: colors, fallback: .filament, materialIndex: index,
                        rebase: reported == nil ? StudioSelectionEdit { selection, current in
                            guard selection.filaments.indices.contains(index) else { return }
                            selection.filaments[index] = name
                            if let color, current?.indices.contains(index) == true { current?[index] = color }
                        } : nil,
                        expectedRevision: reported?.target.revision, validateContext: validate,
                        syncedFilamentColorIndices: reported == nil ? nil : [index], didApply: didApply)
        }
    }

    /// Bambu's default filament colours, offered in order to a new filament.
    /// The green is the mockup's #5BC236, not the app's accent (#00AE42), so
    /// a filament swatch never reads as the primary action (fix 1).
    static let newFilamentColors = ["#5BC236", "#F7D959", "#FF6A13", "#0A2989", "#E8AFCF", "#A3D8E1", "#C12E1F",
                                    "#8E9089", "#F2F2EE", "#161616", "#9D2235", "#5E43B7"]

    /// The next colour no project filament uses yet (nil when all are used).
    static func nextFilamentColor(after used: [String]) -> String? {
        let taken = Set(used.compactMap { StudioPrinterSync.normalizedColor($0)?.prefix(7).uppercased() })
        let free = newFilamentColors.filter { !taken.contains($0.uppercased()) }
        // Prefer a colour that reads as different from every one in use (a second
        // green next to Bambu green looks like one colour); else the next unused one.
        let usedRGB = taken.compactMap { rgb(String($0)) }
        return free.first { candidate in
            guard let c = rgb(candidate) else { return false }
            return usedRGB.allSatisfy { u in
                let d = (c.0 - u.0) * (c.0 - u.0) + (c.1 - u.1) * (c.1 - u.1) + (c.2 - u.2) * (c.2 - u.2)
                return d >= 120 * 120
            }
        } ?? free.first
    }

    /// "#RRGGBB" as 0–255 channels.
    private static func rgb(_ hex: String) -> (Int, Int, Int)? {
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : Substring(hex)
        guard digits.count >= 6, let value = Int(digits.prefix(6), radix: 16) else { return nil }
        return ((value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF)
    }

    /// + adds a copy of the last filament with the next unused colour in one
    /// tap (backlog §8); anything that needs a review opens the sheet.
    private func addFilament() {
        guard addReason == nil, let last = model.selection.filaments.last else { return }
        let count = model.selection.filaments.count
        var proposed = model.selection
        proposed.filaments.append(last)
        if proposed.filamentMap.count == count { proposed.filamentMap.append(proposed.filamentMap.last ?? 1) }
        if proposed.filamentVolumeMap.count == count {
            proposed.filamentVolumeMap.append(proposed.filamentVolumeMap.last ?? (proposed.nozzleConfiguration.first?.first?.volumeType ?? -1))
        }
        var colors = materialColors
        let usable = colors.count == count && colors.allSatisfy { StudioPrinterSync.normalizedColor($0) != nil }
        if usable { colors.append(Self.nextFilamentColor(after: colors) ?? colors.last ?? "#808080") }
        Task {
            await apply(proposed, colors: usable ? colors : nil, fallback: .filament, materialIndex: count, adding: true,
                        rebase: StudioSelectionEdit { selection, current in Self.addCopyOfLastFilament(&selection, colors: &current) })
        }
    }

    /// + as an edit of whatever is current (see `StudioSelectionEdit`).
    static func addCopyOfLastFilament(_ selection: inout ProfileSelection, colors: inout [String]?) {
        guard let last = selection.filaments.last else { return }
        let count = selection.filaments.count
        selection.filaments.append(last)
        if selection.filamentMap.count == count { selection.filamentMap.append(selection.filamentMap.last ?? 1) }
        if selection.filamentVolumeMap.count == count {
            selection.filamentVolumeMap.append(selection.filamentVolumeMap.last ?? (selection.nozzleConfiguration.first?.first?.volumeType ?? -1))
        }
        if var shown = colors, shown.count == count {
            shown.append(nextFilamentColor(after: shown) ?? shown.last ?? "#808080"); colors = shown
        } else { colors = nil }
    }

    /// − as an edit of whatever is current: the last filament leaves.
    static func removeLastFilament(_ selection: inout ProfileSelection, colors: inout [String]?) {
        removeFilament(selection.filaments.count - 1, &selection, colors: &colors)
    }

    /// One filament leaves, with its nozzle and colour entries.
    static func removeFilament(_ index: Int, _ selection: inout ProfileSelection, colors: inout [String]?) {
        guard selection.filaments.count > 1, selection.filaments.indices.contains(index) else { return }
        let count = selection.filaments.count
        selection.filaments.remove(at: index)
        if selection.filamentMap.count == count { selection.filamentMap.remove(at: index) }
        if selection.filamentVolumeMap.count == count { selection.filamentVolumeMap.remove(at: index) }
        if selection.filamentNozzleMap.count == count { selection.filamentNozzleMap.remove(at: index) }
        if selection.severalSizes {
            var sizes = selection.filamentNozzleSizes
            while sizes.count < count { sizes.append(sizes.last ?? "0.4") }
            sizes.remove(at: index); selection.filamentNozzleSizes = sizes
        }
        if colors?.count == count { colors?.remove(at: index) }
    }

    /// Desktop's delete filament for the last one: objects and painted
    /// regions on it move to filament 1, and Undo puts everything back.
    private func removeLastFilament() { removeFilament(model.selection.filaments.count - 1) }

    /// Desktop's Delete filament: objects and painted regions on it move to
    /// filament 1, later filaments shift down, and Undo puts everything back.
    private func removeFilament(_ index: Int, mergingInto target: Int? = nil) {
        guard removeReason == nil, model.selection.filaments.count > 1, model.selection.filaments.indices.contains(index) else { return }
        // Mixes name their filaments by number: an ordinary filament leaves only after the mixes.
        if !mixes.isEmpty && mixes[index] == nil {
            model.error = "Remove the mixed filaments first: they are made of this project's filaments by number."
            return
        }
        let text = target.map { "Merged filament \(index + 1) into filament \($0 + 1)." }
            ?? Self.removalText(selection: model.selection, objects: model.objects, catalog: model.catalog, index: index)
        var proposed = model.selection
        var colors: [String]? = materialColors
        if colors?.count != proposed.filaments.count || colors?.allSatisfy({ StudioPrinterSync.normalizedColor($0) != nil }) != true { colors = nil }
        Self.removeFilament(index, &proposed, colors: &colors)
        Task {
            if await apply(proposed, colors: colors, fallback: .filament, removing: index, mergingInto: target,
                           rebase: StudioSelectionEdit { selection, current in Self.removeFilament(index, &selection, colors: &current) }) {
                showUndo(text, in: .filaments)
            }
        }
    }

    /// "Removed filament 3 (PLA Basic). 2 objects now use filament 1."
    static func removalText(selection: ProfileSelection, objects: [StudioObject], catalog: ProfileCatalogState, index: Int? = nil) -> String {
        let number = (index ?? selection.filaments.count - 1) + 1
        let removed = selection.filaments.indices.contains(number - 1) ? selection.filaments[number - 1] : nil
        let name = removed.map { last in catalog.filaments.first { $0.name == last }?.displayName ?? last } ?? ""
        let moved = objects.filter { $0.filament == number || $0.partFilaments.contains(number) }.count
        let head = "Removed filament \(number)" + (name.isEmpty ? "." : " (\(name)).")
        switch moved {
        case 0: return head
        case 1: return head + " 1 object now uses filament 1."
        default: return head + " \(moved) objects now use filament 1."
        }
    }

    /// Applies a sidebar choice directly when it is fully compatible; any
    /// nozzle, routing or compatibility question opens the reviewed sheet.
    /// Returns true when the choice was applied here.
    @discardableResult
    @MainActor private func apply(_ proposed: ProfileSelection, colors: [String]? = nil,
                                  fallback: StudioProfileSection, materialIndex: Int = 0, adding: Bool = false,
                                  removing: Int? = nil, mergingInto: Int? = nil, rebase: StudioSelectionEdit? = nil,
                                  expectedRevision: UInt64? = nil, validateContext: (() throws -> Void)? = nil,
                                  syncedFilamentColorIndices: [Int]? = nil, didApply: (() -> Void)? = nil) async -> Bool {
        do { try validateContext?() } catch { model.error = error.localizedDescription; return false }
        var choices = model.catalog
        if proposed.printer != model.selection.printer || proposed.process != model.selection.process {
            guard let refreshed = await model.choices(printer: proposed.printer, process: proposed.process) else { return false }
            choices = refreshed
        }
        let printer = choices.printers.first { $0.name == proposed.printer }
        let ready = choices.printers.contains { $0.name == proposed.printer && $0.compatible } &&
            choices.processes.contains { $0.name == proposed.process && $0.compatible } &&
            proposed.filaments.allSatisfy { name in choices.filaments.contains { $0.name == name && $0.compatible } } &&
            StudioProfileChoice.nozzleIssue(proposed, printer: printer) == nil &&
            proposed.filaments.indices.allSatisfy { StudioProfileChoice.materialIssue(proposed, index: $0, choices: choices) == nil }
        guard ready else {
            actions.openProfiles(fallback, adding ? 0 : materialIndex, adding, nil)
            return false
        }
        // Desktop asks before a preset switch replaces applied edits.
        let edits = await model.presetEdits(for: proposed)
        do { try validateContext?() } catch { model.error = error.localizedDescription; return false }
        guard edits.isEmpty else {
            presetSwitch = StudioPresetSwitch(proposed: proposed, colors: colors, expectedRevision: expectedRevision ?? model.profileRevision,
                                             edits: edits, validateContext: validateContext, syncedFilamentColorIndices: syncedFilamentColorIndices, didApply: didApply)
            return false
        }
        let success = await model.selectProfiles(proposed, expectedRevision: expectedRevision ?? model.profileRevision, materialColors: colors,
                                          removingFilament: removing, mergingInto: mergingInto, rebase: rebase, validateContext: validateContext,
                                          syncedFilamentColorIndices: syncedFilamentColorIndices)
        if success { didApply?() }
        return success
    }

    // MARK: - Undo banner (decision 5.1)

    private var undoBanner: some View {
        StudioUndoBanner(model: model, notice: $undoNotice)
    }

    /// `area` says where the action was taken; the notice itself is shown above every tab.
    private func showUndo(_ text: String, in area: UndoArea) {
        undoNotice = StudioUndoNotice(text, model: model)
    }

    // MARK: - Process header, preset bar and tabs (2.2.3, 2.2.4)

    private var currentProcess: StudioPreset? { model.catalog.processes.first { $0.name == model.selection.process } }
    private var processDifference: StudioPresetDifference.Scope { model.presetDifference.process }

    /// Two calm rows (drift C), so nothing clips: "Process" with search, then
    /// Global/Objects with the Advanced switch; then the preset and the tabs.
    private func processHeader(onPageSelected: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            if tab == .process {
                presetBar
                    .padding(.top, StudioSpace.x8)
                if presentation.processSearchVisible || !presentation.search.isEmpty { processSearch }
                if presentation.changedOnly { changedOnlyBar }
                // A value view over the rows' published tabs: it does not
                // observe the model, draft or presentation.
                StudioSidebarPageTabs(signal: tabsSignal, model: model, draft: draft, presentation: presentation,
                                      onPageSelected: onPageSelected, sharedCache: settingsLayoutCache)
                    .equatable()
            } else if !model.isMultiSelection, let object = model.selectedObject {
                let context = model.focusedRange.map { object.name + " · " + $0.title }
                    ?? model.focusedVolume.map { object.name + " · " + $0.name }
                    ?? object.name
                Label(context.isEmpty ? "Untitled object" : context,
                      systemImage: model.focusedVolume?.kind.symbol ?? (model.focusedRange == nil ? "cube" : "ruler"))
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Self.inset).padding(.vertical, StudioSpace.x8)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Editing settings for " + context)
                    .accessibilityIdentifier("process.scope.context")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("process.header")
    }

    /// Process matches use the same editors and draft as the selected page.
    /// Other scopes retain their existing material/nozzle-aware inspector.
    private var processSearch: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            HStack(spacing: StudioSpace.x8) {
                Image(systemName: "magnifyingglass").foregroundStyle(StudioColor.textMuted)
                    .accessibilityHidden(true)
                TextField("Search process settings", text: $presentation.search)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .studioFont(.rowLabel).focused($processSearchFocused)
                    .submitLabel(.search).onSubmit { processSearchFocused = false }
                    .accessibilityIdentifier("process.search")
                if !presentation.search.isEmpty {
                    Button {
                        presentation.search = ""
                        processSearchFocused = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(StudioColor.textMuted).studioMinimumTarget()
                    }
                    .accessibilityLabel("Clear process search")
                    .accessibilityIdentifier("process.search.clear")
                    .keyboardShortcut(.escape, modifiers: [])
                }
            }
            .padding(.leading, StudioSpace.x12).padding(.trailing, StudioSpace.x4)
            .frame(minHeight: StudioSize.minimumTarget)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.control))
            if !presentation.search.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: StudioSpace.x12) { searchOtherScopes }
                    VStack(alignment: .leading, spacing: 0) { searchOtherScopes }
                }
            }
        }
        .padding(.horizontal, Self.inset).padding(.bottom, StudioSpace.x8)
    }

    @ViewBuilder private var searchOtherScopes: some View {
        Button("Search filament…") { openSearchScope(.filament) }
            .frame(minHeight: StudioSize.minimumTarget)
            .accessibilityIdentifier("process.search.filament")
        Button("Search printer…") { openSearchScope(.printer) }
            .frame(minHeight: StudioSize.minimumTarget)
            .accessibilityIdentifier("process.search.printer")
    }

    private func openSearchScope(_ scope: StudioSettingsScope) {
        processSearchFocused = false
        StudioSettingsPresentation.pendingSearch = presentation.search
        actions.openSettings(scope, presentation.materialIndex)
    }

    /// While the filter is on: what is shown, and the way back.
    private var changedOnlyBar: some View {
        let count = processDifference.keys.count
        return HStack(spacing: StudioSpace.x8) {
            StudioSymbol("line.3.horizontal.decrease.circle.fill", size: 14, relativeTo: .footnote, color: StudioColor.modified)
            Text(count == 0 ? "No settings differ from the preset" : "\(count) changed setting\(count == 1 ? "" : "s")")
                .studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button("Show all") { presentation.changedOnly = false }
                .studioFont(.footnote, weight: .semibold)
                .foregroundStyle(StudioColor.accentText)
                .frame(minHeight: StudioSize.compactSettingRow)
                .accessibilityIdentifier("settings.changedOnly.clear")
        }
        .padding(.horizontal, Self.inset)
        .frame(minHeight: StudioSize.compactSettingRow)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.changedOnly.bar")
    }

    private var presetBar: some View {
        let modified = !processDifference.isEmpty
        let name = currentProcess?.displayName ?? model.selection.process
        // The preset tile carries the "Edited" chip (fix 10, no "* " prefix);
        // its quiet reset arrow appears only while something differs.
        let menu = processNativeMenu
        return HStack(spacing: StudioSpace.x4) {
            StudioMenuField(title: "Process preset", value: name, entries: menu.entries, actions: menu.actions,
                            modified: modified, identifier: "profiles.process.open", reason: busyReason, filled: true)
            if modified {
                StudioResetButton(.preset, enabled: !model.busy, identifier: "settings.preset.reset") { resetProcessPreset() }
            }
            StudioIconButton("Search process settings", symbol: "magnifyingglass", tint: StudioColor.textSecondary,
                             identifier: "process.search.toggle") {
                presentation.processSearchVisible.toggle()
                if presentation.processSearchVisible { processSearchFocused = true } else { presentation.search = "" }
            }
            Menu {
                Toggle("Advanced settings", isOn: $presentation.advanced)
                    .accessibilityIdentifier("settings.advanced")
                Toggle("Changed settings only", isOn: $presentation.changedOnly)
                    .accessibilityIdentifier("settings.changedOnly")
                Button("Search all settings…", systemImage: "magnifyingglass") { openSettingsSearch() }
                    .keyboardShortcut("f", modifiers: .command)
                    .accessibilityIdentifier("settings.open")
            } label: {
                StudioSymbol("ellipsis.circle", size: 20, relativeTo: .body, color: StudioColor.textSecondary)
                    .frame(width: StudioSize.iconButton, height: StudioSize.iconButton)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.control))
            .studioIconButton("Process options", symbol: "ellipsis.circle")
            .accessibilityIdentifier("process.options")
        }
        .padding(.leading, Self.inset).padding(.trailing, Self.iconTrail)
        .padding(.bottom, StudioSpace.x4)
    }

    /// One `settings` command, so one undo step. A pending sidebar edit is
    /// dropped first: the preset values replace it anyway.
    private func resetProcessPreset() {
        let keys = processDifference.keys
        guard !keys.isEmpty else { return }
        autoCommit.cancel()
        if draft.hasChanges { draft.discardChanges() }
        Task {
            let result = await model.resetToPreset(keys: keys)
            if case .notApplied(let message) = result { presentation.commitMessage = message }
            else { draft.adoptApplied(model.effectiveSettings, keys: keys); presentation.commitMessage = nil }
        }
    }

    private func openSettingsSearch() {
        if let open = actions.openSettingsSearch { open(); return }
        StudioSettingsPresentation.pendingSearch = ""
        actions.openSettings(.all, 0)
    }

    private var processNativeMenu: SidebarMenu {
        typealias Entry = StudioNativeMenuButton.Entry
        typealias Item = StudioNativeMenuButton.Item
        var entries: [Entry] = []
        var handlers: [String: () -> Void] = [:]
        let compatible = model.catalog.processes.filter(\.compatible)
        for origin in [StudioPresetOrigin.user, .project, .system] {
            let values = compatible.filter { $0.origin == origin }.sorted {
                $0.displayName == $1.displayName ? $0.name < $1.name : $0.displayName < $1.displayName
            }
            guard !values.isEmpty else { continue }
            let choices = values.map { preset -> Entry in
                let id = "profiles.process." + origin.title + "." + preset.name
                handlers[id] = { chooseProcess(preset) }
                return .action(Item(id: id, title: preset.displayName, selected: preset.name == model.selection.process))
            }
            entries.append(.group(id: "process." + origin.title, title: origin == .system ? "System presets" : origin.title,
                                  inline: true, children: choices))
        }
        var tools: [Entry] = []
        func action(_ item: Item, _ handler: @escaping () -> Void) -> Entry {
            handlers[item.id] = handler; return .action(item)
        }
        tools.append(action(Item(id: "profiles.process.browse", title: "Browse process presets…", systemImage: "list.bullet")) {
            actions.openProfiles(.process, 0, false, nil)
        })
        if !processDifference.isEmpty {
            tools.append(action(Item(id: "profiles.process.discard", title: "Discard changes to the preset",
                                     systemImage: "arrow.counterclockwise", enabled: !model.busy)) { resetProcessPreset() })
        }
        entries.append(.group(id: "process.tools", title: "", inline: true, children: tools))
        let request = StudioPresetSaveRequest(scope: .process)
        let current = model.selection.process
        var saving: [Entry] = []
        if model.catalog.processes.first(where: { $0.name == current })?.origin == .user {
            saving.append(action(Item(id: "preset.save." + request.id, title: "Save preset", systemImage: "square.and.arrow.down",
                                      enabled: !model.presetDifference.process.isEmpty && !model.busy)) {
                Task { _ = await model.savePreset(request, name: current, replace: true) }
            })
        }
        saving.append(action(Item(id: "preset.saveAs." + request.id, title: "Save preset as…",
                                  systemImage: "square.and.arrow.down.on.square", enabled: !model.busy)) { savingPreset = request })
        saving.append(action(Item(id: "preset.import", title: "Import presets…",
                                  systemImage: "square.and.arrow.down.on.square.fill", enabled: !model.busy)) { importingPresets = true })
        saving.append(action(Item(id: "preset.compare." + request.id, title: "Compare presets…",
                                  systemImage: "rectangle.split.2x1", enabled: !model.busy)) { comparingPresets = request })
        entries.append(.group(id: "process.saving", title: "", inline: true, children: saving))
        return SidebarMenu(entries: entries, actions: handlers)
    }

    private func chooseProcess(_ preset: StudioPreset) {
        guard preset.name != model.selection.process else { return }
        var proposed = model.selection; proposed.process = preset.name
        Task {
            // Apply a pending sidebar edit first, so the "Keep your
            // changes?" question covers it too.
            guard await model.applyPendingSettings() else { return }
            // A process change can re-match filament identities; compatible
            // names carry over, anything else is reviewed in the sheet.
            if let choices = await model.choices(printer: proposed.printer, process: preset.name) {
                proposed.filaments = StudioProfileChoice.materials(proposed.filaments, previous: model.catalog, choices: choices)
                await apply(proposed, fallback: .process)
            }
        }
    }

    // MARK: - Setting rows (2.2.5)

    private var processRows: some View {
        StudioEmbeddedSettingsRows(model: model, draft: draft, presentation: presentation, autoCommit: autoCommit,
                                   sharedCache: settingsLayoutCache, tabsSignal: tabsSignal)
            .equatable()
    }

    /// Shows a setting that needs fixing: a Process row in place, anything
    /// else in the full sheet.
    private func showSetting(_ key: String) {
        if let index = draft.firstInvalidMaterialIndex(for: key) { presentation.materialIndex = index }
        if draft.definition(for: key)?.presetScopes.contains("process") == true {
            processScope = .global
            presentation.search = key
        } else {
            StudioSettingsPresentation.pendingSearch = key
            actions.openSettings(.all, presentation.materialIndex)
        }
    }

    // MARK: - Objects scope (2.2.6)

    /// Bambu Studio's object list: every object with its filament, its own
    /// settings and whether it prints; the object tools are in its … menu.
    private var objectsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: StudioSpace.x8) {
                Text(model.multiSelectMode ? "Select objects" : "Objects").studioFont(.rowLabel, weight: .semibold)
                Spacer(minLength: StudioSpace.x8)
                if model.multiSelectMode {
                    Button("All") { model.selectAllObjects() }
                        .frame(minWidth: 44, minHeight: 44).accessibilityIdentifier("objects.selectAll")
                }
                addObjectButton
                Button(model.multiSelectMode ? "Done" : "Select") { model.toggleMultiSelectMode() }
                    .frame(minWidth: 52, minHeight: 44).accessibilityIdentifier("objects.selectMultiple")
                    .disabled(model.objects.isEmpty)
            }
            .studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
            .padding(.horizontal, Self.inset).disabled(model.busy)
            HStack(spacing: 0) {
                HStack(spacing: StudioSpace.x8) {
                    Text("Name")
                    Text("\(model.objects.count)").monospacedDigit()
                        .accessibilityLabel(model.objects.count == 1 ? "1 object" : "\(model.objects.count) objects")
                        .accessibilityIdentifier("objects.count")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // The row actions keep their full spoken labels. At
                // accessibility sizes these fixed-width captions become
                // fragments, so retain just the readable Name/count heading.
                if !dynamicTypeSize.isAccessibilitySize {
                    Text("Filament").frame(width: 64)
                    Text("Settings").frame(width: 44)
                    Text("Show").frame(width: 44)
                    // The … column; multi-select adds its Select here.
                    Color.clear.frame(width: 44)
                }
            }
            .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.leading, Self.inset).padding(.trailing, Self.iconTrail)
            .frame(height: 36)
            .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("objects.columns")
            .accessibilityAddTraits(.isHeader)

            ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
            if model.plateLayout.count > 1 {
                // Desktop object list: each plate row, then its objects.
                ForEach(model.plateLayout.plates) { plate in
                    plateRow(plate)
                    ForEach(model.objects.filter { plate.contains(objectID: $0.id) }) { object in
                        isolatedObjectRow(object)
                        if !model.multiSelectMode { volumeRows(object); rangeRows(object) }
                    }
                }
            } else {
                ForEach(model.objects) { object in
                    isolatedObjectRow(object)
                    if !model.multiSelectMode { volumeRows(object); rangeRows(object) }
                }
            }
            }
            }
            .frame(height: objectTreeHeight)
            .accessibilityIdentifier("objects.tree")
            if model.objects.isEmpty {
                Text("Objects on the plate appear here.").studioFont(.rowLabel).foregroundStyle(StudioColor.textTertiary)
                    .padding(.horizontal, Self.inset).padding(.vertical, StudioSpace.x12)
            }
            if !model.isMultiSelection, let object = model.selectedObject {
                Color.clear.frame(height: 1).id(Self.ownSettingsAnchor).accessibilityHidden(true)
                ownSettingsPanel(object, volume: model.focusedVolume, range: model.focusedRange)
            } else if model.isMultiSelection, let object = model.selectedObject {
                // Several objects: one form, every change goes to all of them.
                Color.clear.frame(height: 1).id(Self.ownSettingsAnchor).accessibilityHidden(true)
                ownSettingsPanel(object, others: model.selectedObjects.filter { $0.id != object.id })
            } else if !model.objects.isEmpty {
                Text(model.isMultiSelection ? "Select one object to edit its settings." : "Select an object to edit its settings.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .padding(.horizontal, Self.inset).padding(.vertical, StudioSpace.x12)
                    .accessibilityIdentifier("object.own.select")
            }
            Color.clear.frame(height: StudioSpace.x24)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("objects.section")
    }

    private var objectTreeHeight: CGFloat {
        let children = model.multiSelectMode ? 0 : model.objects.reduce(0) { count, object in
            count + (object.volumes.count > 1 || object.volumes.contains(where: { !$0.ownSettings.isEmpty }) ? object.volumes.count : 0)
                + object.layerRanges.count
        }
        let plates = model.plateLayout.count > 1 ? model.plateLayout.count : 0
        return min(260, CGFloat(model.objects.count * 52 + (children + plates) * 44))
    }

    private var objectSelectionBar: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: StudioSpace.x8) { objectSelectionCount; objectSelectionAction }
            } else {
                HStack(spacing: StudioSpace.x12) { objectSelectionCount; objectSelectionAction }
            }
        }
        .padding(.horizontal, Self.inset).padding(.vertical, StudioSpace.x8)
        .background(StudioColor.surface)
        .overlay(alignment: .top) { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }
        .disabled(model.busy)
    }
    private var objectSelectionCount: some View {
        Text("\(model.selectedObjectIDs.count) selected").studioFont(.footnote)
            .foregroundStyle(StudioColor.textSecondary).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("objects.selectionCount")
    }
    @ViewBuilder private var objectSelectionAction: some View {
            if model.isMultiSelection {
                Button("Merge", systemImage: "square.stack.3d.up") { Task { await model.assembleSelection() } }
                    .buttonStyle(.studioPrimary).accessibilityIdentifier("objects.merge")
                    .accessibilityHint("Keeps each object as a separate part in one assembly.")
            } else if let object = model.selectedObject, object.volumes.count > 1 {
                Button("Merge parts", systemImage: "square.stack.3d.up.fill") {
                    mergePartsReview = .init(objectID: object.id, projectID: model.historyProjectID, revision: model.documentRevision)
                }
                .buttonStyle(.studioSecondary).accessibilityIdentifier("objects.mergeParts")
                .accessibilityHint("Review before turning this object's parts into one part.")
            } else {
                Text("Choose two or more").studioFont(.footnote).foregroundStyle(StudioColor.textMuted)
            }
    }

    private var addObjectButton: some View {
        Menu {
            Button("Import model…", systemImage: "square.and.arrow.down") { actions.importModel() }
            Section("Shapes") {
                ForEach(StudioModel.Shape.allCases) { shape in
                    Button(shape.title, systemImage: shape.symbol) { Task { await model.addShape(shape) } }
                }
            }
        } label: {
            StudioSymbol("plus", size: 16, relativeTo: .body, color: StudioColor.textSecondary)
                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.field))
        .accessibilityLabel("Add object")
        .accessibilityIdentifier("objects.add")
        .disabled(model.busy)
    }

    private func plateRow(_ plate: StudioPlate) -> some View {
        let active = plate.index == model.plateLayout.active
        return Button { Task { await model.selectPlate(plate.index) } } label: {
            HStack(spacing: StudioSpace.x8) {
                StudioSymbol("square.3.layers.3d", size: 14, relativeTo: .caption, weight: .semibold,
                             color: active ? StudioColor.textPrimary : StudioColor.textTertiary)
                Text(plate.displayName).studioFont(.rowLabel, weight: .semibold).lineLimit(1)
                    .foregroundStyle(active ? StudioColor.textPrimary : StudioColor.textSecondary)
                if plate.locked { StudioSymbol("lock.fill", size: 12, relativeTo: .caption, color: StudioColor.textTertiary) }
                if plate.hasOverrides { StudioSymbol("slider.horizontal.3", size: 12, relativeTo: .caption, color: StudioColor.textSecondary) }
                Spacer(minLength: 0)
                Text(plate.isEmpty ? "Empty" : "\(plate.objectCount)").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            }
            .padding(.horizontal, Self.inset)
            .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
        }
        // The current plate is a neutral selected row (fix 1), not green text.
        .buttonStyle(StudioPressStyle(fill: active ? .selectedRow : .clear, radius: 0))
        .disabled(model.busy)
        .accessibilityLabel(plate.displayName + (active ? ", current plate" : ""))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("objects.plate.\(plate.number)")
    }

    private func isolatedObjectRow(_ object: StudioObject) -> some View {
        StudioObjectOperationBoundary(inputs: .init(model: model, object: object),
            parent: .sidebar(owner: ObjectIdentifier(presentation), enabled: isEnabled),
            contextMenu: { self.longPressMenuContent(objectID: object.id) }) {
                objectRow(object)
            }
    }

    private func objectRow(_ object: StudioObject) -> some View {
        // Every selected object is highlighted, not only the primary one.
        let selected = model.selectedObjectIDs.contains(object.id)
        let colors = StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"])
        let value = colors.value(at: max(0, object.filament - 1))
        let name = model.displayName(for: object)
        return HStack(spacing: 0) {
            Button { if model.multiSelectMode { model.toggleSelection(object.id) } else { model.selectObject(object.id) } } label: {
                HStack(spacing: StudioSpace.x8) {
                    StudioSymbol(model.multiSelectMode ? (selected ? "checkmark.circle.fill" : "circle") : "cube", size: 18, relativeTo: .body,
                                 color: model.multiSelectMode && selected ? StudioColor.accentText : (object.printable ? StudioColor.textSecondary : StudioColor.iconOff))
                    Text(name).studioFont(.body, weight: selected ? .semibold : .regular).lineLimit(1)
                        .foregroundStyle(object.printable ? StudioColor.textPrimary : StudioColor.textMuted)
                    if object.adaptiveLayers {
                        StudioSymbol("wand.and.stars", size: 12, relativeTo: .caption, color: StudioColor.textMuted)
                            .accessibilityLabel("Adaptive layers")
                    }
                    // Desktop's object-list warning: the mesh still has errors (Repair is in the object's menu).
                    if object.hasMeshErrors {
                        StudioSymbol("exclamationmark.triangle.fill", size: 12, relativeTo: .caption, color: StudioColor.warning)
                            .accessibilityLabel("Mesh errors: " + (object.meshIssues?.errorWords ?? "found"))
                            .accessibilityIdentifier("object.meshErrors.\(object.id)")
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Double-tap the name to rename it, as desktop edits it in place (backlog §17).
            .simultaneousGesture(TapGesture(count: 2).onEnded { if !model.multiSelectMode { renameText = object.name; renaming = object } })
            .accessibilityAction(named: "Rename") { renameText = object.name; renaming = object }
            .accessibilityLabel(name)
            .accessibilityValue(object.dimensions.map { String(format: "%.1f", $0) }.joined(separator: " by ") + " millimeters"
                                + (object.partFilaments.count > 1 ? ", \(object.partFilaments.count) filaments" : ""))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("project.object.\(object.id)")
            Menu { filamentChoices(for: object) } label: {
                StudioFilamentChip(number: object.filament, color: value, size: StudioSize.swatchLarge)
                    .frame(width: 64, height: 52)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
            .accessibilityLabel("Filament for \(name)").accessibilityValue("Filament \(object.filament)")
            .help(busyReason ?? "Filament for \(name)")
            .accessibilityIdentifier("object.filament.\(object.id)")
            .studioDisabledReason(busyReason)
            StudioIconButton("Settings for \(name)", symbol: "slider.horizontal.3", tint: StudioColor.textSecondary,
                             reason: busyReason, identifier: "object.settings.\(object.id)") {
                openObjectSettings(object)
            }
            .accessibilityValue(object.hasOwnSettings ? "\(object.ownSettings.count) overrides" : "Uses Global settings")
            .frame(width: 44)
            StudioIconButton(object.printable ? "Printable, \(name)" : "Not printed, \(name)",
                             symbol: object.printable ? "eye" : "eye.slash",
                             tint: object.printable ? StudioColor.textSecondary : StudioColor.iconOff,
                             reason: busyReason, identifier: "object.printable.\(object.id)") {
                Task { await model.setPrintable(!object.printable, for: object) }
            }
            nativeObjectMenuButton(object)
        }
        .padding(.leading, Self.inset).padding(.trailing, Self.iconTrail)
        // Selected rows are neutral (fix 1): selection here is not an action.
        .background(selected ? StudioColor.selectedRow : Color.clear)
        .overlay(alignment: .bottom) { rowDivider }
    }

    // MARK: Parts (docs/specs/modifiers-and-per-object-settings.md §2.2)

    /// An object's parts, holes, modifiers, blockers and enforcers under its row
    /// (only when it has more than one volume, as desktop's tree).
    @ViewBuilder private func volumeRows(_ object: StudioObject) -> some View {
        if object.volumes.count > 1 || object.volumes.contains(where: { !$0.ownSettings.isEmpty }) {
            ForEach(object.volumes) { volume in volumeRow(object, volume) }
        }
    }

    /// The canvas's colours (desktop's): holes grey, modifiers yellow,
    /// support blockers red, support enforcers blue.
    private func volumeTint(_ kind: StudioVolumeKind) -> Color {
        if kind == .part { return StudioColor.textSecondary }
        let tint = StudioViewport.Coordinator.volumeTint(kind.rawValue)
        return Color(red: Double(tint.x), green: Double(tint.y), blue: Double(tint.z))
    }

    @ViewBuilder private func rangeRows(_ object: StudioObject) -> some View {
        ForEach(object.layerRanges) { range in rangeRow(object, range) }
    }

    private func rangeRow(_ object: StudioObject, _ range: StudioLayerRange) -> some View {
        let focused = model.selectedObjectID == object.id && model.focusedRangeID == range.id
        return HStack(spacing: 0) {
            Button { model.focusRange(focused ? nil : range, of: object) } label: {
                HStack(spacing: StudioSpace.x8) {
                    StudioSymbol("square.3.layers.3d", size: 15, relativeTo: .body, color: StudioColor.textSecondary)
                    Text("Height range " + range.title).studioFont(.rowLabel).lineLimit(1)
                        .foregroundStyle(StudioColor.textPrimary)
                    if !range.ownSettings.isEmpty {
                        StudioSymbol("slider.horizontal.3", size: 12, relativeTo: .caption, color: StudioColor.textSecondary)
                            .accessibilityLabel("\(range.ownSettings.count) own settings")
                    }
                }
                .padding(.leading, StudioSpace.x24)
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Height range, " + range.title)
            .accessibilityAddTraits(focused ? .isSelected : [])
            .accessibilityIdentifier("project.range.\(range.id)")
            Menu { rangeMenu(object, range) } label: {
                StudioSymbol("ellipsis", size: 18, relativeTo: .body, color: StudioColor.textMuted)
                    .frame(width: StudioSize.iconButton, height: StudioSize.iconButton)
                    .contentShape(Rectangle())
            }
            .disabled(model.busy)
            .studioIconButton("More for the height range " + range.title, symbol: "ellipsis")
            .accessibilityIdentifier("range.menu.\(range.id)")
        }
        .padding(.leading, Self.inset).padding(.trailing, Self.iconTrail)
        .background(focused ? StudioColor.selectedRow : Color.clear)
        .overlay(alignment: .bottom) { rowDivider }
        .contextMenu { rangeMenu(object, range) }
    }

    @ViewBuilder private func rangeMenu(_ object: StudioObject, _ range: StudioLayerRange) -> some View {
        Section {
            Button("Settings…", systemImage: "slider.horizontal.3") { model.focusRange(range, of: object) }
            Button("Change heights…", systemImage: "arrow.up.and.down") { editingRange = StudioOwnSettingsTarget(object: object, volume: nil, range: range) }
                .accessibilityIdentifier("range.edit")
            Button("Add range after", systemImage: "plus") { Task { await model.addLayerRange(object) } }
        }
        Section {
            Button("Delete", systemImage: "trash", role: .destructive) { Task { await model.deleteLayerRange(range, of: object) } }
                .accessibilityIdentifier("range.delete")
        }
    }

    private func volumeRow(_ object: StudioObject, _ volume: StudioVolume) -> some View {
        let focused = model.selectedObjectID == object.id && model.focusedVolumeID == volume.id
        let name = volume.name.isEmpty ? "Untitled part" : volume.name
        let colors = StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"])
        return HStack(spacing: 0) {
            Button { model.focusVolume(focused ? nil : volume, of: object) } label: {
                HStack(spacing: StudioSpace.x8) {
                    StudioSymbol(volume.kind.symbol, size: 15, relativeTo: .body, color: volumeTint(volume.kind))
                    Text(name).studioFont(.rowLabel).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(StudioColor.textPrimary)
                }
                .padding(.leading, StudioSpace.x24)
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(volume.kind.title + ", " + name)
            .accessibilityAddTraits(focused ? .isSelected : [])
            .accessibilityIdentifier("project.volume.\(volume.id)")
            if volume.kind.hasSettings {
                Menu { volumeFilamentChoices(object, volume) } label: {
                    Group {
                        if volume.filament > 0 {
                            StudioFilamentChip(number: volume.filament, color: colors.value(at: volume.filament - 1), size: StudioSize.swatchLarge)
                        } else {
                            Text("–").studioFont(.rowLabel).foregroundStyle(StudioColor.textMuted)
                        }
                    }
                    .frame(width: 64, height: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
                }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                .disabled(model.busy)
                .accessibilityLabel("Filament for \(name)").accessibilityValue(volume.filament > 0 ? "Filament \(volume.filament)" : "Default")
                .accessibilityIdentifier("volume.filament.\(volume.id)")
            } else {
                Color.clear.frame(width: 64)
            }
            // The object row's Settings and Show columns, so the chip and the
            // own-settings icon sit under the object's.
            ZStack {
                if !volume.ownSettings.isEmpty {
                    let count = volume.ownSettings.count
                    StudioIconButton("\(name)'s own settings", symbol: "slider.horizontal.3",
                                     tint: StudioColor.textSecondary, identifier: "volume.settings.\(volume.id)") {
                        model.focusVolume(volume, of: object)
                    }
                    .accessibilityValue(count == 1 ? "1 setting" : "\(count) settings")
                }
            }
            .frame(width: 44)
            Color.clear.frame(width: 44)
            Menu { volumeMenu(object, volume) } label: {
                StudioSymbol("ellipsis", size: 18, relativeTo: .body, color: StudioColor.textMuted)
                    .frame(width: StudioSize.iconButton, height: StudioSize.iconButton)
                    .contentShape(Rectangle())
            }
            .disabled(model.busy)
            .studioIconButton("More for \(name)", symbol: "ellipsis")
            .accessibilityIdentifier("volume.menu.\(volume.id)")
        }
        .padding(.leading, Self.inset).padding(.trailing, Self.iconTrail)
        .background(focused ? StudioColor.selectedRow : Color.clear)
        .overlay(alignment: .bottom) { rowDivider }
        .contextMenu { volumeMenu(object, volume) }
    }

    /// A 0.5 pt row divider that starts on the inset.
    private var rowDivider: some View {
        Rectangle().fill(StudioColor.divider).frame(height: 0.5).padding(.leading, Self.inset).accessibilityHidden(true)
    }

    @ViewBuilder private func volumeFilamentChoices(_ object: StudioObject, _ volume: StudioVolume) -> some View {
        // Aligned checkmarks instead of a typed "✓ " prefix (`menuPicker`).
        let filaments = model.selection.filaments.enumerated().map { index, name in
            (value: index + 1, label: "\(index + 1) · " + (model.catalog.filaments.first { $0.name == name }?.displayName ?? name))
        }
        menuPicker("Filament for this part", current: volume.filament,
                   options: (volume.kind == .modifier ? [(value: 0, label: "Default")] : []) + filaments) { number in
            guard number != volume.filament else { return }
            Task { await model.setVolumeFilament(number, for: volume, of: object) }
        }
    }

    @ViewBuilder private func volumeMenu(_ object: StudioObject, _ volume: StudioVolume) -> some View {
        let solidParts = object.volumes.filter { $0.kind == .part }.count
        let lastSolid = volume.kind == .part && solidParts <= 1
        Section {
            if volume.kind.hasSettings {
                Button("Settings…", systemImage: "slider.horizontal.3") { model.focusVolume(volume, of: object) }
                Menu("Filament", systemImage: "circle.fill") { volumeFilamentChoices(object, volume) }
            }
            Menu("Change type", systemImage: "arrow.triangle.swap") {
                ForEach(StudioVolumeKind.allCases.filter { $0 != volume.kind }) { kind in
                    Button(kind.title, systemImage: kind.symbol) { Task { await model.setVolumeKind(kind, for: volume, of: object) } }
                        .disabled(lastSolid)
                }
            }
            Button("Rename…", systemImage: "pencil") {
                renameText = volume.name; renamingVolume = StudioOwnSettingsTarget(object: object, volume: volume)
            }
            Button("Move, rotate, scale…", systemImage: "arrow.up.and.down.and.arrow.left.and.right") {
                transformingVolume = StudioOwnSettingsTarget(object: object, volume: volume)
            }
            .accessibilityIdentifier("volume.transform.open")
            Button("Split to parts", systemImage: "square.split.2x1") { Task { await model.split(object, toParts: true, volume: volume) } }
                .accessibilityIdentifier("volume.split")
            // Desktop's Replace with STL and Subdivision mesh for one part.
            Button("Replace with STL…", systemImage: "arrow.triangle.2.circlepath.doc.on.clipboard") {
                model.volumeFileRequest = StudioVolumeFileRequest(kind: volume.kind, objectID: object.id, replaceVolumeID: volume.id)
            }
            .accessibilityIdentifier("volume.replace")
            if volume.text != nil {
                Button("Edit text…", systemImage: "character.cursor.ibeam") {
                    model.textRequest = StudioTextRequest(objectID: object.id, volumeID: volume.id)
                }
                .accessibilityIdentifier("volume.editText")
            }
            if volume.svg != nil {
                Button("Edit SVG…", systemImage: "scribble") {
                    model.svgEditRequest = StudioTextRequest(objectID: object.id, volumeID: volume.id)
                }
                .accessibilityIdentifier("volume.editSVG")
            }
            StudioSubdivideButton(model: model, object: object, volume: volume)
            // Desktop's Mesh boolean: this part with another of the object.
            let others = object.volumes.filter { $0.id != volume.id && ($0.kind == .part || $0.kind == .negative) }
            if volume.kind == .part && !others.isEmpty {
                Menu("Boolean", systemImage: "square.on.square.intersection.dashed") {
                    ForEach([("union", "Unite with"), ("difference", "Subtract"), ("intersection", "Intersect with")], id: \.0) { operation, title in
                        Menu(title) {
                            ForEach(others) { other in
                                Button(other.name.isEmpty ? "Untitled part" : other.name) {
                                    Task { await model.meshBoolean(operation, volume, other, of: object) }
                                }
                            }
                        }
                    }
                }
                .accessibilityIdentifier("volume.boolean")
            }
        }
        Section {
            Button("Delete", systemImage: "trash", role: .destructive) {
                Task { await model.deleteVolumes([volume.id], of: object) }
            }
            .disabled(lastSolid)
            .accessibilityIdentifier("volume.delete")
        }
    }

    @ViewBuilder private func filamentChoices(for object: StudioObject) -> some View {
        let colors = materialColors
        ForEach(Array(model.selection.filaments.enumerated()), id: \.offset) { index, name in
            let preset = model.catalog.filaments.first { $0.name == name }
            Button {
                Task { await model.setFilament(index + 1, for: object) }
            } label: {
                Label { Text("\(index + 1) · " + (preset?.displayName ?? name)) } icon: {
                    object.filament == index + 1 ? Image(systemName: "checkmark")
                        : swatch(colors.indices.contains(index) ? colors[index] : "#808080")
                }
            }
        }
    }

    private func longPressMenuContent(objectID: String) -> StudioNativeContextMenu.Content? {
        let context = StudioSidebarObjectMenuDescriptor.context(model: model)
        guard isEnabled, context.initialized, !context.busy,
              context.objects.filter({ $0.id == objectID }).count == 1,
              let object = context.objects.first(where: { $0.id == objectID }) else { return nil }
        let scope = StudioSidebarObjectMenuDescriptor.Scope(projectID: context.projectID,
            generation: context.generation, documentRevision: context.documentRevision, objectID: objectID)
        let description = StudioSidebarObjectMenuDescriptor(object: object, plates: context.plates, filaments: context.filaments, order: context.objects)
        let actions = description.intents.map { id, expected in
            (id, { self.dispatchObjectMenuAction(scope: scope, id: id, expected: expected) })
        }.reduce(into: [String: () -> Void]()) { $0[$1.0] = $1.1 }
        return .init(entries: description.entries, actions: actions, enabled: true, owner: AnyHashable(scope))
    }

    private func nativeObjectMenuButton(_ object: StudioObject) -> some View {
        StudioSidebarNativeObjectMenu(model: model, objectID: object.id) { scope, id, expected in
            self.dispatchObjectMenuAction(scope: scope, id: id, expected: expected)
        }
    }

    private func dispatchObjectMenuAction(scope: StudioSidebarObjectMenuDescriptor.Scope,
                                          id: String, expected: StudioSidebarObjectMenuDescriptor.Intent) {
        guard let live = StudioSidebarObjectMenuDescriptor.resolve(id: id, expected: expected, scope: scope,
            context: StudioSidebarObjectMenuDescriptor.context(model: model)) else { return }
        performObjectMenuIntent(live.intent, object: live.object)
    }

    private func performObjectMenuIntent(_ intent: StudioSidebarObjectMenuDescriptor.Intent, object: StudioObject) {
        switch intent {
        case .rename: renameText = object.name; renaming = object
        case .clone: Task { await model.focus(objectID: object.id); actions.duplicate() }
        case .delete: delete(object)
        case .center:
            model.selectObject(object.id)
            Task { await model.centerSelection() }
        case .move: model.selectObject(object.id); actions.openTransform(.move)
        case .rotate: model.selectObject(object.id); actions.openTransform(.rotate)
        case .scale: model.selectObject(object.id); actions.openTransform(.scale)
        case .orient: Task { await model.orient(object) }
        case .mirror(let axis): Task { await model.mirror(object, axis: axis) }
        case .addVolume(let kind, let shape): Task { await model.addVolume(kind, shape: shape, to: object) }
        case .file(let kind, let svg): model.volumeFileRequest = StudioVolumeFileRequest(kind: kind, objectID: object.id, svg: svg)
        case .text: model.textRequest = StudioTextRequest(objectID: object.id)
        case .addRange: Task { await model.addLayerRange(object) }
        case .split(let toParts): Task { await model.split(object, toParts: toParts) }
        case .simplify(let percent): Task { await model.simplify(object, keep: Double(percent) / 100) }
        case .simplifyPanel: model.openSimplify(object)
        case .repair: Task { await model.repair(object) }
        case .reorder(let earlier): Task { await model.moveInList(object, earlier: earlier) }
        case .subdivide:
            let request = StudioSubdivisionIntent(object: object)
            if request.requiresConfirmation {
                subdivision = StudioSidebarSubdivisionConfirmation(
                    scope: .init(projectID: model.historyProjectID, generation: model.lane.generation,
                                 documentRevision: model.documentRevision, objectID: object.id),
                    intent: request)
            } else { request.run(on: model) }
        case .brimEars:
            if model.selectedObjectID != object.id { model.selectObject(object.id) }
            model.enterCanvasMode(.brimEars)
        case .exportSTL: Task { await model.prepareSTLExport(object) }
        case .adaptive(let reset): Task { await model.adaptiveLayers(object, reset: reset) }
        case .moveToPlate(let index): Task { await model.move(object, toPlate: index) }
        case .filament(let number): Task { await model.setFilament(number, for: object) }
        case .printable(let on): Task { await model.setPrintable(on, for: object) }
        }
    }

    @ViewBuilder private func objectMenu(_ object: StudioObject) -> some View {
        Section {
            Button("Rename…", systemImage: "pencil") { renameText = object.name; renaming = object }
            Button("Clone", systemImage: StudioObjectBar.cloneSymbol) {
                // Switch to the object's plate first, then clone (one task).
                Task { await model.focus(objectID: object.id); actions.duplicate() }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { delete(object) }
        }
        StudioAddVolumeMenu(model: model, object: object)
        Menu("Tools", systemImage: "wrench.and.screwdriver") {
            Button("Center on plate", systemImage: "dot.scope") {
                model.selectObject(object.id)
                Task { await model.centerSelection() }
            }
            StudioSplitMenu(model: model, object: object)
            StudioSimplifyMenu(model: model, object: object)
            StudioSubdivideButton(model: model, object: object)
            StudioBrimEarsButton(model: model, object: object)
            StudioExportSTLButton(model: model, object: object)
        }
        Section {
            Button("Move", systemImage: "arrow.up.and.down.and.arrow.left.and.right") {
                model.selectObject(object.id); actions.openTransform(.move)
            }
            Button("Rotate", systemImage: "rotate.right") { model.selectObject(object.id); actions.openTransform(.rotate) }
            Button("Scale", systemImage: "arrow.up.left.and.arrow.down.right") {
                model.selectObject(object.id); actions.openTransform(.scale)
            }
            Button("Auto orient", systemImage: "rotate.3d.fill") { Task { await model.orient(object) } }
            Menu("Mirror", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                Button("Along X axis") { Task { await model.mirror(object, axis: 0) } }
                Button("Along Y axis") { Task { await model.mirror(object, axis: 1) } }
                Button("Along Z axis") { Task { await model.mirror(object, axis: 2) } }
            }
        }
        Section("Layer height") {
            Button("Adaptive layer height", systemImage: "wand.and.stars") { Task { await model.adaptiveLayers(object) } }
            Button("Reset layer height", systemImage: "arrow.counterclockwise") {
                Task { await model.adaptiveLayers(object, reset: true) }
            }
            .disabled(!object.adaptiveLayers)
        }
        if model.plateLayout.count > 1 {
            Menu("Move to plate", systemImage: "arrow.right.square") {
                ForEach(model.plateLayout.plates) { plate in
                    Button(plate.displayName) { Task { await model.move(object, toPlate: plate.index) } }
                        .disabled(plate.contains(objectID: object.id))
                }
            }
        }
        Section {
            Menu("Filament", systemImage: "circle.hexagongrid") { filamentChoices(for: object) }
            Button(object.printable ? "Don't print" : "Print", systemImage: object.printable ? "eye.slash" : "eye") {
                Task { await model.setPrintable(!object.printable, for: object) }
            }
        }
    }

    /// Undo restores a deleted object, so it goes at once with an Undo
    /// banner instead of a question (decision 5.1).
    private func delete(_ object: StudioObject) {
        let name = object.name.isEmpty ? "object" : object.name
        Task {
            let before = model.objects.count
            await model.delete(object)
            if model.objects.count < before { showUndo("Deleted \(name)", in: .objects) }
        }
    }

    // MARK: - An object's own settings

    private func openObjectSettings(_ object: StudioObject) {
        model.focusVolume(nil, of: object)
        model.focusRange(nil, of: object)
        processScope = .objects
        processCollapsed = false
        pageScrollRequest = .init(category: presentation.category, ownSettings: true)
    }

    private func ownSettingsPanel(_ object: StudioObject, volume: StudioVolume? = nil, range: StudioLayerRange? = nil,
                                  others: [StudioObject] = []) -> some View {
        let target = StudioOwnSettingsTarget(object: object, volume: volume, range: range, others: others)
        let objectName = model.displayName(for: object)
        let name = !others.isEmpty ? "\(others.count + 1) objects"
            : range.map { "Height range · " + $0.title }
            ?? volume.map { $0.kind.title + " · " + ($0.name.isEmpty ? "Untitled part" : $0.name) }
            ?? objectName
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                Label(name, systemImage: !others.isEmpty ? "square.on.square" : volume?.kind.symbol ?? (range == nil ? "cube" : "ruler"))
                    .studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                    .accessibilityIdentifier("object.own.title")
                Text(!others.isEmpty ? "A change applies to all \(others.count + 1). Values shown are \(objectName)'s."
                     : volume != nil || range != nil ? "Other values follow the object and Global." : "Other values follow Global.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("object.own.inheritance")
            }
            .padding(.horizontal, Self.inset).padding(.vertical, StudioSpace.x12)
            if let volume, !volume.kind.hasSettings {
                Text("This part type has no settings.").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .padding(.horizontal, Self.inset).padding(.bottom, StudioSpace.x12)
            } else {
                StudioScopedSettingsEditor(model: model, target: target, presentation: presentation,
                    onPageSelected: { pageScrollRequest = .init(category: presentation.category, ownSettings: true) })
                    .id(model.historyProjectID.uuidString + "/\(model.lane.generation)/" + target.id)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("object.own")
    }

    private func flushOwnEdits() {
        guard model.ownSettingsBlockMessage == nil else { return }
        Task { await model.applyPendingOwnSettings() }
    }
}

/// Edits apply by themselves; this slim row only appears when one can't.
/// The only part of the sidebar that observes the draft, so a keystroke
/// redraws this row, not the whole sidebar.
private struct StudioSidebarFixBar: View {
    @ObservedObject var draft: StudioSettingsDraft
    @ObservedObject var presentation: StudioSettingsPresentation
    let autoCommit: StudioSettingsAutoCommit
    let showSetting: (String) -> Void

    var body: some View {
        if needsFixBar { fixBar }
    }

    private var needsFixBar: Bool {
        !draft.errors.isEmpty || presentation.commitMessage != nil || draft.contextIssue != nil
    }

    private var fixBar: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            if let message = presentation.commitMessage ?? draft.contextIssue {
                HStack(alignment: .top, spacing: StudioSpace.x8) {
                    Text(message).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("settings.commit-error")
                    if draft.contextIssue != nil {
                        Button { autoCommit.cancel(); draft.discardChanges(); presentation.commitMessage = nil } label: {
                            Text("Discard edits").studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                                .padding(.horizontal, StudioSpace.x12)
                                .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                        }.buttonStyle(StudioPressStyle(fill: .neutral, radius: StudioRadius.control))
                            .accessibilityIdentifier("settings.context.discard")
                    } else if draft.errors.isEmpty {
                        Button { presentation.commitMessage = nil } label: {
                            StudioSymbol("xmark", size: 14, relativeTo: .subheadline, weight: .semibold, color: StudioColor.textMuted)
                                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget).contentShape(Rectangle())
                        }.buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.control))
                            .studioIconButton("Dismiss", symbol: "xmark")
                            .accessibilityIdentifier("settings.commit-error.dismiss")
                    }
                }
            }
            if !draft.errors.isEmpty {
                HStack(spacing: StudioSpace.x12) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(draft.errors.count == 1 ? "1 value needs fixing" : "\(draft.errors.count) values need fixing")
                            .studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                            .accessibilityIdentifier("settings.fix-status")
                        if let blocked = draft.sliceBlockMessage {
                            // Slice and Print stay off until this is fixed.
                            Text(blocked).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                                .accessibilityIdentifier("settings.slice-blocked")
                        }
                    }
                    Spacer(minLength: StudioSpace.x8)
                    if let key = draft.firstErrorKey {
                        Button { showSetting(key) } label: {
                            Text("Show").studioFont(.bodyStrong).foregroundStyle(StudioColor.onAccent)
                                .padding(.horizontal, StudioSpace.x16)
                                .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                        }
                        .buttonStyle(StudioPressStyle(fill: .accent, radius: StudioRadius.control))
                        .accessibilityHint("Shows the setting that needs fixing")
                        .accessibilityIdentifier("settings.show-error")
                    }
                }
            }
        }
        .padding(.horizontal, StudioSpace.sidebarInset).padding(.vertical, StudioSpace.x12)
        .background(StudioColor.surfaceHeader)
        .overlay(alignment: .top) { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }
    }
}

/// Identity captured when a project-colour well is opened. Numeric filament
/// indices alone are not stable when slots are removed or a project changes.
@MainActor struct StudioFilamentColorTarget {
    let project: UUID
    let generation: Int
    let revision: UInt64
    let selection: ProfileSelection
    let colors: [String]
    let index: Int

    init?(model: StudioModel, index: Int) {
        guard let colors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode),
              colors.count == model.selection.filaments.count, colors.indices.contains(index),
              colors.allSatisfy({ StudioPrinterSync.normalizedColor($0) != nil }) else { return nil }
        self.project = model.historyProjectID; self.generation = model.lane.generation
        self.revision = model.profileRevision; self.selection = model.selection
        self.colors = colors; self.index = index
    }

    func isCurrent(_ model: StudioModel) -> Bool {
        model.historyProjectID == project && model.lane.generation == generation && model.profileRevision == revision &&
        model.selection == selection &&
        model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) == colors
    }

    func apply(_ color: String, to model: StudioModel) async -> Bool {
        guard isCurrent(model), StudioPrinterSync.normalizedColor(color) != nil else { return false }
        var next = colors; next[index] = color
        guard next != colors else { return true }
        return await model.selectProfiles(selection, expectedRevision: revision, materialColors: next,
            validateContext: {
                guard self.isCurrent(model) else {
                    throw StudioProblem.message("The project or filament changed. Choose its color again.")
                }
            }, editedFilamentColorIndex: index)
    }
}

private struct StudioFilamentColourSheet: Identifiable {
    let id = UUID()
    let target: StudioFilamentColorTarget
    let color: Color
}

private struct StudioFilamentColourEditor: View {
    @ObservedObject var model: StudioModel
    let target: StudioFilamentColorTarget
    @State private var color: Color
    @State private var saving = false
    @State private var issue: String?
    let close: () -> Void

    init(model: StudioModel, target: StudioFilamentColorTarget, color: Color, close: @escaping () -> Void) {
        self.model = model; self.target = target; self._color = State(initialValue: color); self.close = close
    }
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: StudioSpace.x16) {
                HStack(spacing: StudioSpace.x16) {
                    RoundedRectangle(cornerRadius: StudioRadius.field)
                        .fill(color).frame(width: 56, height: 56)
                        .overlay { RoundedRectangle(cornerRadius: StudioRadius.field).strokeBorder(StudioColor.fieldBorder) }
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: StudioSpace.x4) {
                        Text("Project color").studioFont(.sectionTitle)
                        Text(StudioSidebar.hexString(color) ?? "Custom color")
                            .studioFont(.body).monospaced().foregroundStyle(StudioColor.textSecondary)
                    }
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: StudioSpace.x8) {
                    ForEach(Self.palette.indices, id: \.self) { index in
                        let swatch = Self.palette[index]
                        Button {
                            color = StudioMaterialColors.Value(hex: swatch.hex)?.color ?? .gray
                        } label: {
                            Circle().fill(StudioMaterialColors.Value(hex: swatch.hex)?.color ?? .gray)
                                .overlay { Circle().strokeBorder(StudioColor.fieldBorder) }
                                .frame(width: 32, height: 32)
                                .overlay {
                                    if StudioSidebar.hexString(color)?.uppercased() == swatch.hex {
                                        Image(systemName: "checkmark").font(.system(size: 14, weight: .bold))
                                            .foregroundStyle(swatch.light ? Color.black : Color.white)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel(swatch.name)
                        .accessibilityAddTraits(StudioSidebar.hexString(color)?.uppercased() == swatch.hex ? .isSelected : [])
                    }
                }
                ColorPicker("Choose another color", selection: $color, supportsOpacity: false)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .accessibilityIdentifier("profiles.filament.project-color-picker")
                Text("This color is used in your project. Loaded spools are managed in Device.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                if let issue { Text(issue).studioFont(.footnote).foregroundStyle(StudioColor.warning) }
                Spacer()
            }.padding(StudioSpace.x20).background(StudioColor.surface)
                .navigationTitle("Filament \(target.index + 1) color")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: close).disabled(saving)
                            .accessibilityIdentifier("profiles.filament.project-color.cancel")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            guard let hex = StudioSidebar.hexString(color) else { issue = "Choose a valid color."; return }
                            saving = true
                            Task {
                                defer { saving = false }
                                if await target.apply(hex, to: model) { close() }
                                else { issue = model.error ?? "The project or filament changed. Open the color picker again." }
                            }
                        }.disabled(saving).accessibilityIdentifier("profiles.filament.project-color.done")
                    }
                }
        }
    }

    private static let palette: [(name: String, hex: String, light: Bool)] = [
        ("Black", "#000000", false), ("White", "#FFFFFF", true), ("Gray", "#808080", false),
        ("Red", "#E53935", false), ("Orange", "#FF8A00", true), ("Yellow", "#FFD600", true),
        ("Green", "#43A047", false), ("Blue", "#1E88E5", false), ("Purple", "#8E24AA", false),
        ("Pink", "#EC407A", false), ("Brown", "#795548", false), ("Natural", "#E8DCC4", true)
    ]
}

/// The selected reported spool is a proposal based on a particular project,
/// report and catalog; it does not itself map a physical printer slot.
@MainActor struct StudioReportedSpoolChoice {
    let target: StudioFilamentColorTarget
    let inventory: StudioPrinterSyncInventory
    let slot: StudioPrinterSyncSlot
    let presetName: String

    func validate(model: StudioModel, inventory current: StudioPrinterSyncInventory) throws {
        guard target.isCurrent(model), current.kind == inventory.kind, current.binding == inventory.binding,
              current.model == inventory.model, current.slots.filter({ $0.id == slot.id }) == [slot],
              StudioPrinterSync.presets(for: slot, catalog: model.catalog).first?.name == presetName else {
            throw StudioPrinterSyncError.changed
        }
    }
}

/// A preset switch that would replace applied edits (desktop
/// UnsavedChangesDialog: transfer or discard), asked once.
struct StudioPresetSwitch: Identifiable {
    let id = UUID()
    let proposed: ProfileSelection
    var colors: [String]? = nil
    /// The project revision the choice was made on; a changed project refuses.
    let expectedRevision: UInt64
    let edits: StudioPresetEdits
    var validateContext: (() throws -> Void)? = nil
    var syncedFilamentColorIndices: [Int]? = nil
    var didApply: (() -> Void)? = nil
}

private struct StudioPresetSwitchConfirmation: ViewModifier {
    @Binding var pending: StudioPresetSwitch?
    @ObservedObject var model: StudioModel
    var applied: () -> Void = {}
    /// "Save as Preset First…": the edits go to the owner's own preset,
    /// then the switch goes ahead with the new preset's values.
    @State private var saveFirst: SaveFirst?
    @State private var queuedSave: SaveFirst?

    private struct SaveFirst: Identifiable { let id = UUID(); let change: StudioPresetSwitch }

    func body(content: Content) -> some View {
        // Save as Preset First opens its sheet once the switch sheet has closed.
        content.sheet(item: $pending, onDismiss: { if let next = queuedSave { queuedSave = nil; saveFirst = next } }) { change in
            StudioPresetSwitchSheet(model: model, change: change, offersSaveFirst: offersSaveFirst(change),
                                    apply: { kept in pending = nil; apply(change, keeping: kept) },
                                    saveFirst: { queuedSave = SaveFirst(change: change); pending = nil },
                                    close: { pending = nil })
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $saveFirst) { item in
            StudioPresetSaveSheet(model: model, request: StudioPresetSaveRequest(scope: .process), close: { saveFirst = nil },
                                  onSaved: {
                                      Task {
                                          // The edits are safe in the new file; switch with the new preset's values.
                                          if await model.selectProfiles(item.change.proposed, materialColors: item.change.colors,
                                                                        validateContext: item.change.validateContext,
                                                                        syncedFilamentColorIndices: item.change.syncedFilamentColorIndices) {
                                              item.change.didApply?()
                                              applied()
                                          }
                                      }
                                  })
                .presentationDetents([.medium, .large])
        }
    }

    /// Desktop's Save option, for a process switch whose edits are all
    /// process settings (filament edits can't go into a process preset).
    private func offersSaveFirst(_ change: StudioPresetSwitch) -> Bool {
        change.proposed.process != model.selection.process && !change.edits.isEmpty
            && change.edits.edits.allSatisfy { $0.filament == nil }
            && change.proposed.filaments == model.selection.filaments
    }

    private func apply(_ change: StudioPresetSwitch, keeping kept: [String: String]?) {
        Task {
            if await model.selectProfiles(change.proposed, expectedRevision: change.expectedRevision, materialColors: change.colors,
                                          keeping: kept, validateContext: change.validateContext,
                                          syncedFilamentColorIndices: change.syncedFilamentColorIndices) {
                change.didApply?()
                applied()
            }
        }
    }
}

extension View {
    /// Asks which changed settings to keep for a pending preset switch.
    func presetSwitchConfirmation(_ pending: Binding<StudioPresetSwitch?>, model: StudioModel,
                                  applied: @escaping () -> Void = {}) -> some View {
        modifier(StudioPresetSwitchConfirmation(pending: pending, model: model, applied: applied))
    }
}

/// Whose own settings the Objects view edits: the object, or one of its parts.
struct StudioOwnSettingsTarget: Identifiable {
    let object: StudioObject
    let volume: StudioVolume?
    var range: StudioLayerRange? = nil
    /// The other selected objects: an edit applies to `object` and to each of
    /// these (owner, 13 Nov 2026: "select multiple objects and adjust their
    /// settings"). The values on show are `object`'s. Objects only.
    var others: [StudioObject] = []
    var id: String {
        object.id + "/" + (volume?.id ?? "") + "/" + (range?.id ?? "")
            + (others.isEmpty ? "" : "+" + others.map(\.id).joined(separator: "+"))
    }
}


/// The brand a preset is listed under. Its own vendor, unless that is empty or "Generic" and its
/// name starts with a known brand ("Sunlu PLA+ 2.0", built on Generic PLA, is a SUNLU filament).
/// Spelled as the profiles spell it ("Sunlu" is listed under "SUNLU").
enum StudioPresetBrand {
    static func of(_ preset: StudioPreset, known: [String]) -> String {
        let vendor = preset.filamentVendor.trimmingCharacters(in: .whitespaces)
        let brands = known.sorted { $0.count > $1.count }   // "SIRAYA Tech" before "SIRAYA"
        func canonical(_ name: String) -> String {
            brands.first { $0.caseInsensitiveCompare(name) == .orderedSame } ?? name
        }
        if !vendor.isEmpty, vendor.caseInsensitiveCompare("Generic") != .orderedSame { return canonical(vendor) }
        let name = (preset.alias.isEmpty ? preset.name : preset.alias).lowercased()
        if let brand = brands.first(where: { $0.caseInsensitiveCompare("Generic") != .orderedSame && name.hasPrefix($0.lowercased() + " ") }) {
            return brand
        }
        return vendor.isEmpty ? "Other" : canonical(vendor)
    }
}
