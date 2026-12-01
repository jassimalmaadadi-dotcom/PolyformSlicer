import SwiftUI
import simd

/// Value description for the Group bar's More only. Group fields, filament
/// picker, Boolean sheet and announcements remain owned by StudioGroupBar.
struct StudioGroupMoreMenuDescriptor {
    typealias Entry = StudioNativeMenuButton.Entry
    typealias Item = StudioNativeMenuButton.Item
    struct Context {
        var projectID: UUID
        var generation: Int
        var documentRevision: UInt64
        var objects: [StudioObject]
        var selectedIDs: [String]
        var primaryID: String?
        var initialized: Bool
        var busy: Bool
        var canCut: Bool
        var plates: StudioPlateLayout

        var members: [StudioObject] {
            let byID = Dictionary(grouping: objects, by: \.id)
            return selectedIDs.compactMap { id in
                guard let values = byID[id], values.count == 1 else { return nil }
                return values[0]
            }
        }
    }
    struct Scope: Hashable {
        let projectID: UUID
        let generation: Int
        let documentRevision: UInt64
        /// Model selection order is meaningful: the last member is primary.
        let selectedIDs: [String]
        let primaryID: String?

        init(_ context: Context) {
            projectID = context.projectID; generation = context.generation
            documentRevision = context.documentRevision
            selectedIDs = context.selectedIDs; primaryID = context.primaryID
        }
        func allows(_ context: Context) -> Bool {
            guard let primaryID, selectedIDs.count > 1, Set(selectedIDs).count == selectedIDs.count,
                  selectedIDs.last == primaryID, context.selectedIDs == selectedIDs,
                  context.primaryID == primaryID else { return false }
            let lifetime = StudioSidebarObjectMenuDescriptor.Scope(projectID: projectID, generation: generation,
                documentRevision: documentRevision, objectID: primaryID)
            guard lifetime.allows(projectID: context.projectID, generation: context.generation,
                documentRevision: context.documentRevision, objects: context.objects,
                initialized: context.initialized, busy: context.busy) else { return false }
            return context.members.count == selectedIDs.count
        }
    }
    enum Intent: Hashable {
        case orient, assemble, boolean, center, fit
        case align(StudioAlignment), mirror(Int), moveToPlate(Int), printable(Bool)
        case copy, cut, selectOnly(String), deselect
    }
    struct Resolution {
        let intent: Intent
        let members: [StudioObject]
        let destination: StudioPlate?
    }
    let entries: [Entry]
    let intents: [String: Intent]

    @MainActor static func context(model: StudioModel) -> Context {
        .init(projectID: model.historyProjectID, generation: model.lane.generation,
              documentRevision: model.documentRevision, objects: model.objects,
              selectedIDs: model.selectedObjectIDs, primaryID: model.selectedObjectID,
              initialized: model.initialized, busy: model.busy, canCut: model.canCut, plates: model.plateLayout)
    }
    @MainActor static func resolve(id: String, expected: Intent, scope: Scope, context: Context) -> Resolution? {
        guard scope.allows(context) else { return nil }
        let live = Self(context)
        let matches = live.entries.flatMap(\.items).filter { $0.id == id }
        guard matches.count == 1, matches[0].enabled, live.intents[id] == expected else { return nil }
        var destination: StudioPlate?
        if case .moveToPlate(let index) = expected {
            let plates = context.plates.plates.filter { $0.index == index }
            guard plates.count == 1 else { return nil }
            destination = plates[0]
        }
        return .init(intent: expected, members: context.members, destination: destination)
    }
    @MainActor init(_ context: Context) {
        var intents: [String: Intent] = [:]
        func action(_ id: String, _ title: String, _ image: String? = nil,
                    enabled: Bool = true, intent: Intent) -> Entry {
            intents[id] = intent
            return .action(Item(id: id, title: title, systemImage: image, enabled: enabled,
                                dispatchToken: AnyHashable(intent)))
        }
        func group(_ id: String, _ title: String, _ image: String? = nil,
                   inline: Bool = false, children: [Entry]) -> Entry {
            .group(id: id, title: title, inline: inline, children: children, systemImage: image)
        }
        let count = context.selectedIDs.count
        var operations: [Entry] = [
            action("group.orient", "Auto orient", "rotate.3d", intent: .orient),
            action("group.assemble", "Merge into one object", "square.stack.3d.up", intent: .assemble),
            action("group.boolean", "Mesh boolean…", "square.on.square.intersection.dashed", intent: .boolean),
            action("group.center", "Center on plate", "dot.scope", intent: .center),
            action("group.fit", "Scale to fit plate", "arrow.up.left.and.down.right.and.arrow.up.right.and.down.left", intent: .fit),
            group("group.align", "Align/Distribute", "align.horizontal.left", children: StudioAlignment.allCases.map { alignment in
                action("group.align." + alignment.rawValue, alignment.title, alignment.symbol,
                       enabled: alignment.applies(toCount: count), intent: .align(alignment))
            }),
            group("group.mirror", "Mirror", "arrow.left.and.right.righttriangle.left.righttriangle.right",
                  children: ["X", "Y", "Z"].enumerated().map { axis, name in
                action("group.mirror." + name, "Along " + name, intent: .mirror(axis))
            })
        ]
        if context.plates.count > 1 {
            operations.append(group("group.moveToPlate", "Move to plate", "arrow.right.square", children: context.plates.plates.map { plate in
                // Original Group menu enables every destination, including current plate.
                action("group.moveToPlate.\(plate.index)", plate.displayName, intent: .moveToPlate(plate.index))
            }))
        }
        let allPrintable = context.members.allSatisfy(\.printable)
        operations.append(action("group.printable", allPrintable ? "Don't print" : "Print",
                                 allPrintable ? "eye.slash" : "eye", intent: .printable(!allPrintable)))
        let primary = context.members.first { $0.id == context.primaryID }
        entries = [
            group("group.operations", "", inline: true, children: operations),
            group("group.clipboard", "", inline: true, children: [
                action("group.copy", "Copy", "doc.on.doc", intent: .copy),
                action("group.cut", "Cut", StudioCanvasContextMenu.clipboardCutSymbol, enabled: context.canCut, intent: .cut)
            ]),
            group("group.selection", "", inline: true, children: [
                action("group.selectOnly", "Select only \(primary?.name ?? "this object")", "cursorarrow",
                       intent: .selectOnly(context.primaryID ?? "")),
                action("group.deselect", "Deselect all", "xmark.circle", intent: .deselect)
            ])
        ]
        self.intents = intents
    }
}

struct StudioGroupMoreMenuPresenter: View {
    let scope: StudioGroupMoreMenuDescriptor.Scope
    let entries: [StudioNativeMenuButton.Entry]
    let actions: [String: () -> Void]
    let enabled: Bool

    var body: some View {
        StudioNativeMenuLabel(entries: entries, actions: actions, title: "More group tools", value: nil,
                              identifier: "group.more", enabled: enabled) {
            StudioSymbol("ellipsis", size: 18, relativeTo: .body, weight: .semibold, color: StudioColor.textPrimary)
                .frame(width: StudioSize.iconButton, height: StudioSize.iconButton)
                .contentShape(Rectangle())
        }
        .id(scope)
        .studioIconButton("More group tools", symbol: "ellipsis")
    }
}

/// The bar for several selected objects (spec lay-on-face-and-multiselect
/// §2.6): "3 objects", one filament for all, the group's X and Y, Clone,
/// Delete and the group tools. Every edit is one undo step for all of them.
struct StudioGroupBar: View {
    @ObservedObject var model: StudioModel
    let colors: StudioMaterialColors
    /// Shows "… · Undo" on the canvas.
    var announce: (String) -> Void = { _ in }
    @State private var fieldReset = 0
    @State private var notice: String?
    @State private var booleanOpen = false

    private var count: Int { model.selectedObjectIDs.count }
    private var plateOrigin: SIMD2<Double> {
        guard let primary = model.selectedObject else { return .zero }
        let origin = model.placementPlate(objectID: primary.id, instanceID: primary.instances.first?.id).origin
        return SIMD2(origin.x, origin.y)
    }
    /// One filament when all share it, else nil ("–").
    private var sharedFilament: Int? {
        let filaments = Set(model.selectedObjects.map(\.filament))
        return filaments.count == 1 ? filaments.first : nil
    }

    var body: some View {
        VStack(spacing: StudioSpace.x8) {
            if let notice {
                StudioCanvasNotice(notice, identifier: "group.notice", dismiss: { self.notice = nil })
                    .frame(maxWidth: 560)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The same editable tiles as the single-object bar.
            HStack(spacing: StudioSpace.x4) {
                Text("\(count) objects")
                    .studioFont(.rowLabel, weight: .semibold)
                    .foregroundStyle(StudioColor.textPrimary)
                    .padding(.horizontal, StudioSpace.x12)
                    .accessibilityIdentifier("group.title")
                filamentMenu
                StudioBarDivider()
                let center = (model.selectionCenter ?? .zero) - plateOrigin
                StudioBarField(label: "X", unit: "mm", showsUnit: false, value: center.x,
                               limit: StudioPlacementLimits.maximumValue, width: 54, identifier: "group.x", resetToken: fieldReset,
                               rejected: { notice = $0 }, filled: true, expands: false) { x in move(by: SIMD2(x - center.x, 0)) }
                StudioBarField(label: "Y", unit: "mm", showsUnit: false, value: center.y,
                               limit: StudioPlacementLimits.maximumValue, width: 54, identifier: "group.y", resetToken: fieldReset,
                               rejected: { notice = $0 }, filled: true, expands: false) { y in move(by: SIMD2(0, y - center.y)) }
                // Relative: typed turns and sizes apply to the whole group.
                StudioBarField(symbol: "arrow.trianglehead.clockwise.rotate.90", label: "Turn by", unit: "°", value: 0, digits: 0...1,
                               limit: 360, identifier: "group.rotation", resetToken: fieldReset,
                               rejected: { notice = $0 }, filled: true, expands: false) { degrees in
                    run("Rotated \(count) objects") { await model.rotateSelection(byDegrees: degrees); fieldReset += 1 }
                }
                StudioBarField(label: "Scale", unit: "%", value: 100, digits: 0...1, minimum: 1,
                               limit: StudioPlacementLimits.maximumScaleFactor * 100, width: 48, identifier: "group.scale",
                               resetToken: fieldReset, rejected: { notice = $0 }, filled: true, expands: false) { percent in
                    run("Scaled \(count) objects") { await model.scaleSelection(by: percent / 100); fieldReset += 1 }
                }
                StudioBarDivider()
                StudioIconButton("Clone \(count) objects", symbol: StudioObjectBar.cloneSymbol, shortcut: "⌘D",
                                 identifier: "group.clone") {
                    run("Cloned \(count) objects") { await model.cloneSelection() }
                }
                StudioIconButton("Delete \(count) objects", symbol: "trash",
                                 identifier: "group.delete") {
                    run("Deleted \(count) objects") { await model.deleteSelection() }
                }
                moreMenu
            }
            .padding(StudioSpace.x4)
            .frame(minHeight: StudioCanvasInsets.bottomBarHeight)
            .fixedSize()
            .studioChrome()
            .disabled(model.busy)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(count) selected objects")
            .accessibilityIdentifier("group.bar")
            .sheet(isPresented: $booleanOpen) {
                StudioObjectBooleanSheet(model: model) { text in announce(text) }
            }
        }
    }

    private var filamentMenu: some View {
        Menu {
            ForEach(Array(model.selection.filaments.enumerated()), id: \.offset) { index, name in
                Button("\(index + 1) · " + (model.catalog.filaments.first { $0.name == name }?.displayName ?? name)) {
                    run("Changed the filament of \(count) objects") { await model.setFilamentForSelection(index + 1) }
                }
            }
        } label: {
            HStack(spacing: StudioSpace.x8) {
                if let shared = sharedFilament {
                    StudioFilamentChip(number: shared, color: colors.value(at: max(0, shared - 1)), size: StudioSize.swatchLarge)
                } else {
                    Text("–").studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
                        .frame(width: StudioSize.swatchLarge, height: StudioSize.swatchLarge)
                }
                StudioSymbol("chevron.down", size: 11, relativeTo: .caption, color: StudioColor.textTertiary)
            }
            .padding(.horizontal, StudioSpace.x8)
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), capsule: true))
        .accessibilityLabel("Filament for \(count) objects")
        .accessibilityValue(sharedFilament.map { "Filament \($0)" } ?? "Mixed")
        .accessibilityIdentifier("group.filament")
    }

    private var moreMenuContext: StudioGroupMoreMenuDescriptor.Context {
        StudioGroupMoreMenuDescriptor.context(model: model)
    }
    private var moreMenu: some View {
        let context = moreMenuContext
        let scope = StudioGroupMoreMenuDescriptor.Scope(context)
        let menu = StudioGroupMoreMenuDescriptor(context)
        let actions = menu.intents.map { id, expected in
            (id, { self.dispatchMoreAction(scope: scope, id: id, expected: expected) })
        }.reduce(into: [String: () -> Void]()) { $0[$1.0] = $1.1 }
        return StudioGroupMoreMenuPresenter(scope: scope, entries: menu.entries, actions: actions,
                                            enabled: scope.allows(context))
    }
    private func dispatchMoreAction(scope: StudioGroupMoreMenuDescriptor.Scope, id: String,
                                    expected: StudioGroupMoreMenuDescriptor.Intent) {
        guard let live = StudioGroupMoreMenuDescriptor.resolve(id: id, expected: expected, scope: scope,
                                                               context: moreMenuContext) else { return }
        let count = live.members.count
        switch live.intent {
        case .orient:
            runMoreAction("Oriented \(count) objects", scope: scope, id: id, expected: expected) { await model.orientSelection() }
        case .assemble:
            runMoreAction("Assembled \(count) objects", scope: scope, id: id, expected: expected) { await model.assembleSelection() }
        case .boolean: booleanOpen = true
        case .center:
            runMoreAction("Centered \(count) objects", scope: scope, id: id, expected: expected) { await model.centerSelection() }
        case .fit:
            runMoreAction("Scaled \(count) objects to fit", scope: scope, id: id, expected: expected) { await model.scaleSelectionToFit() }
        case .align(let alignment):
            runMoreAction(alignment.title, scope: scope, id: id, expected: expected) { await model.alignSelection(alignment) }
        case .mirror(let axis):
            runMoreAction("Mirrored \(count) objects", scope: scope, id: id, expected: expected) { await model.mirrorSelection(axis: axis) }
        case .moveToPlate(let index):
            guard let plate = live.destination else { return }
            runMoreAction("Moved \(count) objects to \(plate.displayName)", scope: scope, id: id, expected: expected) {
                await model.moveSelection(toPlate: index)
            }
        case .printable(let on):
            let text = on ? "\(count) objects will print" : "\(count) objects won't print"
            runMoreAction(text, scope: scope, id: id, expected: expected) { await model.setPrintableForSelection(on) }
        case .copy:
            Task {
                guard StudioGroupMoreMenuDescriptor.resolve(id: id, expected: expected, scope: scope,
                                                             context: moreMenuContext) != nil else { return }
                await model.copySelection()
            }
        case .cut:
            runMoreAction("Cut \(count) objects", scope: scope, id: id, expected: expected) { await model.cutSelection() }
        case .selectOnly(let primary): model.selectObject(primary)
        case .deselect: model.deselectAll()
        }
    }
    private func runMoreAction(_ text: String, scope: StudioGroupMoreMenuDescriptor.Scope, id: String,
                               expected: StudioGroupMoreMenuDescriptor.Intent, _ work: @escaping () async -> Void) {
        run(text) {
            // The queued Task must not retarget a group changed after the tap.
            guard StudioGroupMoreMenuDescriptor.resolve(id: id, expected: expected, scope: scope,
                                                         context: moreMenuContext) != nil else { return }
            await work()
        }
    }

    private func move(by delta: SIMD2<Double>) {
        Task {
            await model.moveSelection(by: delta)
            fieldReset += 1
        }
    }

    /// Runs a group edit and, when it changed the project, says so with Undo.
    private func run(_ text: String, _ work: @escaping () async -> Void) {
        Task {
            let before = model.profileRevision
            await work()
            if model.profileRevision != before && model.error == nil { announce(text) }
        }
    }
}

/// Touch Select multiple's capsule under the toolbar: what a tap does now,
/// how many are selected, Select all and Done (the shared `StudioModeCapsule`:
/// symmetric insets, Done as a neutral secondary).
struct StudioMultiSelectPanel: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        StudioModeCapsule(identifier: "multiselect.panel", doneIdentifier: "multiselect.done",
                          done: { model.multiSelectMode = false }) {
            Text(model.selectedObjectIDs.isEmpty ? "Tap objects to select them" : "\(model.selectedObjectIDs.count) selected")
                .studioFont(.rowLabel)
                .foregroundStyle(StudioColor.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, StudioSpace.x12)
                .accessibilityIdentifier("multiselect.count")
            Button("Select all") { model.selectAllObjects() }
                .buttonStyle(.studioQuiet)
                .disabled(model.selectedObjectIDs.count == model.objects.count)
                .accessibilityIdentifier("multiselect.all")
        }
        .fixedSize()
        .accessibilityLabel("Select multiple")
    }
}

/// Desktop's Mesh Boolean operations (GLGizmoMeshBoolean, MeshBooleanUI).
enum StudioObjectBoolean: String, CaseIterable, Identifiable, Sendable {
    case union, intersection, difference
    var id: String { rawValue }
    var title: String {
        switch self {
        case .union: return "Union"
        case .intersection: return "Intersection"
        case .difference: return "Difference"
        }
    }
    var help: String {
        switch self {
        case .union: return "The objects become one."
        case .intersection: return "Only where all the objects overlap is kept."
        case .difference: return "The B objects are cut out of the A objects."
        }
    }
    /// Why it can't run on these groups, or nil (desktop's warnings).
    func problem(a: Int, b: Int) -> String? {
        switch self {
        case .union: return a < 2 ? "Union operation requires at least two objects." : nil
        case .intersection: return a < 2 ? "Intersection operation requires at least two objects." : nil
        case .difference: return a < 1 || b < 1 ? "Difference operation requires at least one object in both A and B lists." : nil
        }
    }
}

/// Desktop's Mesh Boolean for the selected objects (object mode): the
/// operation, which objects are A and B for a difference, and Keep original
/// models; the result is one new object.
struct StudioObjectBooleanSheet: View {
    @ObservedObject var model: StudioModel
    /// Part mode (desktop's): this object's parts instead of the selected objects.
    var partsOf: String? = nil
    var announce: (String) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var sheetScale: CGFloat = 1
    @State private var operation = StudioObjectBoolean.union
    @State private var keepOriginals = false
    /// Items in group B (subtracted); the rest are A.
    @State private var subtracted: Set<String> = []
    @State private var working = false

    private struct Item: Identifiable { let id: String; let name: String; let solid: Bool }
    private var partObject: StudioObject? { partsOf.flatMap { id in model.objects.first { $0.id == id } } }
    private var objects: [Item] {
        if let partObject {
            return partObject.volumes.filter { $0.kind == .part || $0.kind == .negative }
                .map { Item(id: $0.id, name: $0.name, solid: $0.kind == .part) }
        }
        return model.selectedObjects.map { Item(id: $0.id, name: $0.name, solid: true) }
    }
    private var groupA: [String] { objects.filter { $0.solid && (operation != .difference || !subtracted.contains($0.id)) }.map(\.id) }
    private var groupB: [String] { operation == .difference ? objects.filter { !$0.solid || subtracted.contains($0.id) }.map(\.id) : [] }

    var body: some View {
        NavigationStack {
            Form {
                Group { sections }.studioFormRow()
            }
            .studioFormSheet()
            .accessibilityIdentifier("boolean.review")
            // Preservation is a review choice, not another object-list row.
            // A long selection can scroll without carrying this choice away.
            .safeAreaInset(edge: .bottom, spacing: 0) { preservationFooter }
            .navigationTitle("Mesh boolean")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .buttonStyle(.studioQuiet)
                        .accessibilityIdentifier("boolean.cancel")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    // Plain word for the confirm: "Execute" said nothing about the result.
                    // The one primary: green capsule, not weighted like Cancel.
                    Button("Combine") { execute() }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .disabled(working || operation.problem(a: groupA.count, b: groupB.count) != nil)
                        .accessibilityIdentifier("boolean.execute")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .toolbarBackground(StudioColor.surface, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .onAppear {
                // A difference starts with the first as A and the rest as B.
                subtracted = Set(objects.filter(\.solid).dropFirst().map(\.id))
            }
        }
        // Sized to its content (no empty bottom third) and opaque, so the
        // canvas capsules behind it never show through its header.
        .frame(idealWidth: Self.width,
               idealHeight: min(Self.idealHeight(rows: objects.count, operation: operation) * max(sheetScale, 1), 760))
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .presentationBackground(StudioColor.surface)
        .accessibilityIdentifier("boolean.sheet")
    }

    @ViewBuilder private var sections: some View {
        Section {
            operationPicker
            Text(operation.help).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Section {
            ForEach(objects) { object in
                HStack {
                    Text(object.name).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                    Spacer()
                    if operation == .difference && object.solid {
                        StudioSegmented(object.name + ": A keeps it, B cuts it out",
                                        selection: Binding(get: { subtracted.contains(object.id) ? "B" : "A" },
                                                           set: { if $0 == "B" { subtracted.insert(object.id) } else { subtracted.remove(object.id) } }),
                                        options: [(value: "A", label: "A"), (value: "B", label: "B")],
                                        identifierPrefix: "boolean.group." + object.id)
                            .frame(width: 120)
                    }
                }
            }
        } header: {
            StudioFormHeader(partsOf == nil ? "Selected objects" : "Selected parts")
        }
    }

    /// One set of buttons changes axis without replacing selection state.
    /// Full-width accessibility rows keep each operation word on one line.
    private var operationLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: StudioSpace.x4))
            : AnyLayout(HStackLayout(spacing: 0))
    }

    private var operationPicker: some View {
        operationLayout {
            ForEach(StudioObjectBoolean.allCases) { choice in
                let selected = operation == choice
                Button { operation = choice } label: {
                    Text(choice.title)
                        .studioFont(.footnote, weight: selected ? .semibold : .regular)
                        .foregroundStyle(selected ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, StudioSpace.x8)
                        .padding(.vertical, StudioSpace.x8)
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                        .background(selected ? StudioColor.segmentSelected : .clear,
                                    in: RoundedRectangle(cornerRadius: StudioRadius.control, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: .clear),
                                             radius: StudioRadius.control))
                .accessibilityLabel(choice.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("boolean.operation." + choice.rawValue)
            }
        }
        .padding(StudioSpace.x4)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Operation")
    }

    private var preservationFooter: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            StudioSwitchRow("Keep original models", isOn: $keepOriginals, identifier: "boolean.keep")
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("boolean.keep.row")
            if let problem = operation.problem(a: groupA.count, b: groupB.count) {
                Text(problem).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("boolean.problem")
            }
        }
        .padding(StudioSpace.x16)
        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
        .padding(.horizontal, StudioSpace.x20)
        .padding(.vertical, StudioSpace.x12)
        .background(StudioColor.surface)
    }

    static let width: CGFloat = 540

    /// Bar, operation, help, the list and Keep originals, capped so a long list scrolls.
    static func idealHeight(rows: Int, operation: StudioObjectBoolean = .union) -> CGFloat {
        let fixed: CGFloat = 56 + 3 * 36 + 56 + 44 + 2 * 44 + 24
        // Difference adds an A/B selector and its row insets for each model.
        let rowHeight = StudioSize.minimumTarget + (operation == .difference ? 40 : 0)
        return min(fixed + CGFloat(max(rows, 1)) * rowHeight, 760)
    }

    private func execute() {
        let a = groupA, b = groupB, chosen = operation, keep = keepOriginals
        working = true
        Task {
            let done: Bool
            if let partObject {
                done = await model.meshBooleanParts(chosen, of: partObject, a: a, b: b, keepOriginals: keep)
            } else {
                done = await model.meshBooleanObjects(chosen, a: a, b: b, keepOriginals: keep)
            }
            working = false
            if done {
                switch chosen {
                case .union: announce("United \(a.count) objects")
                case .intersection: announce("Intersected \(a.count) objects")
                case .difference: announce("Subtracted \(b.count) from \(a.count)")
                }
                dismiss()
            }
        }
    }
}

