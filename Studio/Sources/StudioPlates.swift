import SwiftUI

extension StudioModel {
    /// Authoring materials for these objects, including feature/support routes.
    /// Missing or painted part evidence and height modifiers use the complete
    /// project palette until the core supplies exact per-region usage.
    func toolReachMaterials(for objects: [StudioObject]) -> [Int] {
        var materials = Set<Int>()
        let featureKeys = ["wall_filament", "sparse_infill_filament", "solid_infill_filament"]
        func include(_ settings: [String: String]) {
            let support: Bool? = settings["enable_support"].flatMap { value in
                if ["1", "true"].contains(value) { return true }
                if ["0", "false"].contains(value) { return false }
                return nil
            }
            let raft = settings["raft_layers"].flatMap(Int.init)
            var keys = featureKeys
            if support == true || (raft ?? 0) > 0 {
                keys += ["support_filament", "support_interface_filament"]
            } else if support == nil || raft == nil {
                // Do not assume support is disabled when the effective flags
                // are missing but an explicit support route exists.
                if ["support_filament", "support_interface_filament"].contains(where: {
                    settings[$0].flatMap(Int.init).map { $0 > 0 } == true
                }) { materials.insert(-1) }
            }
            for key in keys {
                guard let text = settings[key] else { continue }
                guard let material = Int(text.trimmingCharacters(in: .whitespaces)), material >= 0 else {
                    materials.insert(-1); continue
                }
                if material > 0 { materials.insert(material) }
            }
        }
        for object in objects {
            materials.insert(object.filament)
            materials.formUnion(object.partFilaments)
            let parts = object.volumes.filter { $0.kind == .part }
            if parts.isEmpty || parts.contains(where: { $0.materialPainted != false }) || !object.layerRanges.isEmpty {
                materials.formUnion(1...max(1, selection.filaments.count))
            }
            var settings = effectiveSettings
            settings.merge(object.ownSettings) { _, value in value }
            include(settings)
            for volume in object.volumes where volume.kind == .part || volume.kind == .modifier {
                if volume.filament > 0 { materials.insert(volume.filament) }
                var volumeSettings = settings
                volumeSettings.merge(volume.ownSettings) { _, value in value }
                include(volumeSettings)
            }
            for range in object.layerRanges {
                var rangeSettings = settings
                rangeSettings.merge(range.ownSettings) { _, value in value }
                include(rangeSettings)
            }
        }
        return materials.sorted()
    }

    /// Each plate has its own scope. Selecting an object on one plate never
    /// gives another plate that object's nozzle assignment.
    func toolReachability(for plate: StudioPlate, selectedIDs: [String], primeTower: Bool, preview: Bool) -> StudioToolReachability? {
        guard gcodeViewer == nil, profileMappingIssue == nil, !hasPendingOwnSettings,
              settingsDraft?.hasChanges != true,
              let profile = StudioToolReachability.Profile(settings: effectiveSettings) else { return nil }
        // The current viewport grid starts at plate.origin, not at
        // plate.origin + printable_area.min. Custom nonzero-origin beds need
        // a separately qualified grid/mesh coordinate contract first.
        guard profile.bed.min == .zero, profile.bed.max == plate.size else { return nil }
        let usage: StudioToolReachability.Usage
        let scope: String
        if preview {
            if slicedPlate == plate.index, let routing = completedRouting {
                let tools = Set(routing.materials.flatMap { $0.nozzles.map { $0.extruder - 1 } })
                usage = !tools.isEmpty && tools.allSatisfy({ profile.areas.indices.contains($0) }) ? .known(tools) : .unresolved
            } else { usage = .unresolved }
            scope = "Sliced plate"
        } else if primeTower {
            // The core validates the tower/brim against every nozzle polygon,
            // including when current authoring materials use just one head.
            usage = .known(Set(profile.areas.indices)); scope = "Prime tower"
        } else if plate.index != activePlate.index {
            // selection.filamentMap belongs to the active plate. A saved
            // inactive plate can override it; that route is not in StudioPlate.
            usage = .unresolved; scope = plate.displayName
        } else {
            let members = Set(plate.members.map(\.objectID))
            let printable = objects.filter { object in
                members.contains(object.id) && object.printable && object.instances.contains { instance in
                    instance.printable && plate.members.contains { $0.objectID == object.id && $0.instanceID == instance.id }
                }
            }
            let selected = printable.filter { selectedIDs.contains($0.id) }
            let scoped = selected.isEmpty ? printable : selected
            scope = selected.isEmpty ? plate.displayName : "Selection"
            usage = .resolve(materials: toolReachMaterials(for: scoped), filamentMap: selection.filamentMap,
                toolCount: profile.areas.count, automatic: selection.filamentMapMode.isAutomatic)
        }
        return StudioToolReachability(profile: profile, usage: usage, scope: scope)
    }
}

// Bambu Studio's plates for iPad: the plate strip over the Prepare canvas
// (the desktop's per-plate icons: select, add, remove, lock, rename, arrange,
// "Customize current plate"), the Preview plate toolbar, and the Plate
// Settings dialog (GUI/PlateSettingsDialog.cpp, Plater.cpp:26696-26782).

extension StudioPlateLayout {
    /// The viewport's beds in world space; Preview shows the sliced plate
    /// alone at the origin, where its plate-local toolpaths are.
    func viewportPlates(preview: Bool, slicedPlate: Int?) -> [StudioViewportPlate] {
        if preview {
            let plate = slicedPlate.flatMap(plate) ?? activePlate
            return [StudioViewportPlate(index: plate.index, origin: .zero,
                                        size: SIMD2(Float(plate.size.x), Float(plate.size.y)), active: true, locked: plate.locked)]
        }
        return plates.map {
            StudioViewportPlate(index: $0.index, origin: SIMD2(Float($0.origin.x), Float($0.origin.y)),
                                size: SIMD2(Float($0.size.x), Float($0.size.y)), active: $0.index == active, locked: $0.locked)
        }
    }
}

/// Bed type labels and the printer model's supported subset (machine model
/// not_support_bed_type), shared by the plate strip and the settings dialog.
@MainActor enum StudioPlateTypes {
    static let fallback = ["Cool Plate", "Engineering Plate", "High Temp Plate", "Textured PEI Plate", "Supertack Plate"]
    static func choices(_ model: StudioModel) -> [StudioSettingChoice] {
        var choices = model.settingDefinitions.first { $0.key == "curr_bed_type" }?.enumChoices ?? []
        if choices.isEmpty { choices = fallback.map { StudioSettingChoice(value: $0, label: $0) } }
        return choices
    }
    static func supported(_ model: StudioModel) -> [StudioSettingChoice] {
        let printerModel = model.catalog.printers.first { $0.name == model.selection.printer }?.printerModel ?? ""
        let excluded = StudioSidebar.unsupportedPlates[printerModel] ?? []
        return choices(model).filter { !excluded.contains($0.value) && !excluded.contains($0.label) }
    }
    static func label(_ value: String, _ model: StudioModel) -> String {
        choices(model).first { $0.value == value }?.label ?? value
    }
}

/// The plate list at the bottom centre of the Prepare canvas (Main.dc.html):
/// one 52 pt chrome capsule with a 44 pt chip per plate (number, name, lock,
/// customized and empty marks), the current plate a white 14 % pill. Shown
/// only for more than one plate; Add plate is on the canvas toolbar and the
/// plate tools are on the plate edge.
/// Each chip has a visible actions menu. Deleting a plate does not ask: Undo
/// restores it, and `deleted` reports the text for the Undo banner.
struct StudioPlateStrip: View {
    @ObservedObject var model: StudioModel
    var openSettings: (Int) -> Void
    var deleted: ((String) -> Void)? = nil
    @State private var renaming: StudioPlate?
    @State private var renameText = ""

    var body: some View {
        let layout = model.plateLayout
        if layout.count > 1 {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: StudioSpace.x4) {
                        ForEach(layout.plates) { plate in chip(plate).id(plate.index) }
                    }
                    .padding(StudioSpace.x4)
                }
                .frame(maxWidth: 560)
                .fixedSize(horizontal: layout.count <= 6, vertical: false)
                .onChange(of: layout.active) { _, active in withAnimation { proxy.scrollTo(active) } }
            }
            .frame(minHeight: StudioCanvasInsets.bottomBarHeight)
            .studioChrome()
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Plates")
            .alert("Rename plate", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Plate name", text: $renameText)
                Button("Rename") {
                    if let plate = renaming { Task { await model.renamePlate(plate.index, to: String(renameText.prefix(250))) } }
                    renaming = nil
                }
                .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) { renaming = nil }
            } message: {
                Text("Leave it empty to use “Plate \((renaming?.number).map(String.init) ?? "")”. Names can't contain < > : / \\ | ? * or quotation marks.")
            }
        }
    }

    /// The current plate's pill: white 14 % on the chrome (Main.dc.html), neutral, never green.
    static let currentFill = StudioButtonFill(normal: Color.white.opacity(0.14), pressed: StudioColor.raised)
    /// A plate name's widest run in its chip; longer names truncate.
    private static let nameWidth: CGFloat = 220

    private func chip(_ plate: StudioPlate) -> some View {
        let active = plate.index == model.plateLayout.active
        let foreground = active ? StudioColor.textPrimary : StudioColor.textValue
        return HStack(spacing: 0) {
            Button {
                Task { await model.focusPlate(plate.index) }
            } label: {
                HStack(spacing: StudioSpace.x8) {
                    Text("\(plate.number)").studioFont(.body, weight: .semibold, monospacedDigits: true)
                    if !plate.name.isEmpty {
                        Text(plate.name).studioFont(.footnote, weight: active ? .semibold : nil)
                            .lineLimit(1).frame(maxWidth: Self.nameWidth)
                    }
                    badges(plate)
                    if plate.isEmpty {
                        Circle().fill(StudioColor.textTertiary).frame(width: 6, height: 6).accessibilityHidden(true)
                    }
                }
                .foregroundStyle(foreground)
                .padding(.horizontal, StudioSpace.x12)
                .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(StudioPressStyle(fill: .clear, capsule: true))
            .contextMenu { menu(plate) }
            .accessibilityLabel(plate.displayName + (plate.locked ? ", locked" : "") + (plate.isEmpty ? ", empty" : ", \(plate.objectCount) objects"))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityHint("Makes this the current plate.")
            .accessibilityIdentifier("plate.chip.\(plate.number)")

            Menu { menu(plate) } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(foreground)
                    .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(StudioPressStyle(fill: .clear, capsule: true))
            .accessibilityLabel(plate.displayName + " actions")
            .accessibilityHint("Rename, arrange, customize or delete this plate.")
            .accessibilityIdentifier("plate.menu.\(plate.number)")
        }
        .background(active ? Self.currentFill.normal : .clear, in: Capsule())
        .disabled(model.busy)
    }

    @ViewBuilder private func badges(_ plate: StudioPlate) -> some View {
        if plate.locked { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(StudioColor.textSecondary).accessibilityHidden(true) }
        if plate.hasOverrides {
            Image(systemName: "slider.horizontal.3").font(.caption2).foregroundStyle(StudioColor.textSecondary).accessibilityHidden(true)
        }
    }

    /// The desktop plate icons and plate right-click menu.
    @ViewBuilder private func menu(_ plate: StudioPlate) -> some View {
        let layout = model.plateLayout
        Section(plate.displayName) {
            if plate.index != layout.active {
                Button("Make current plate", systemImage: "checkmark.circle") { Task { await model.focusPlate(plate.index) } }
            }
            Button("Customize plate…", systemImage: "slider.horizontal.3") { openSettings(plate.index) }
            Button("Rename plate…", systemImage: "pencil") { renameText = plate.name; renaming = plate }
            Button(plate.locked ? "Unlock plate" : "Lock plate", systemImage: plate.locked ? "lock.open" : "lock") {
                Task { await model.setPlateLocked(plate.index, !plate.locked) }
            }
            // Desktop's Move Plate: to another position, objects and all.
            if layout.count > 1 {
                Menu("Move plate to", systemImage: "arrow.left.arrow.right") {
                    ForEach(0..<layout.count, id: \.self) { position in
                        if position != plate.index {
                            Button("Position \(position + 1)") { Task { await model.movePlate(plate.index, to: position) } }
                        }
                    }
                }
                .accessibilityIdentifier("plate.move")
            }
        }
        Section {
            Button("Arrange objects on this plate", systemImage: "square.grid.2x2") {
                Task { await model.arrangePlate(plate.index) }
            }
                .disabled(plate.locked || plate.isEmpty)
                .accessibilityIdentifier("plate.arrange")
            if let selected = model.selectedObject, !plate.contains(objectID: selected.id) {
                Button("Move \(selected.name.isEmpty ? "selected object" : selected.name) here", systemImage: "arrow.right.square") {
                    Task { await model.moveSelected(toPlate: plate.index) }
                }
            }
        }
        Section {
            Button("Delete plate", systemImage: "trash", role: .destructive) {
                Task { if let text = await StudioCanvasDeletion.deletePlate(model, plate.index) { deleted?(text) } }
            }
            .disabled(!layout.canDelete)
            .accessibilityIdentifier("plate.delete")
        }
    }
}

/// A small top view of the real plate meshes, drawn without another Metal viewport.
private struct StudioPlateMiniature: View {
    let plate: StudioPlate
    let meshes: [SceneMesh]
    let materials: StudioMaterialColors

    var body: some View {
        Canvas { canvas, size in
            let bed = CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)
            canvas.fill(Path(roundedRect: bed, cornerRadius: 4), with: .color(StudioColor.raised))
            canvas.stroke(Path(roundedRect: bed, cornerRadius: 4), with: .color(StudioColor.divider))
            var drawing = canvas
            drawing.clip(to: Path(bed.insetBy(dx: 1, dy: 1)))
            var silhouettes: [(Path, Color)] = []
            var footprint = CGRect.null
            // One scene can have hundreds of detailed parts. Sample triangles
            // per volume instead of building another full display mesh.
            for mesh in meshes.prefix(48) {
                let triangles = mesh.vertices.count / 18
                guard triangles > 0 else { continue }
                let interval = max(1, (triangles + 70) / 71)
                var shape = Path()
                for index in stride(from: 0, to: triangles, by: interval) {
                    let start = index * 18
                    let points = [0, 6, 12].map { offset in
                        CGPoint(x: CGFloat(mesh.vertices[start + offset]) - CGFloat(plate.origin.x),
                                y: CGFloat(plate.origin.y) - CGFloat(mesh.vertices[start + offset + 1]))
                    }
                    guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { continue }
                    shape.move(to: points[0]); shape.addLine(to: points[1]); shape.addLine(to: points[2]); shape.closeSubpath()
                }
                if !shape.isEmpty {
                    footprint = footprint.union(shape.boundingRect)
                    silhouettes.append((shape, materials.value(at: mesh.colorIndex).color))
                }
            }
            guard !footprint.isNull else { return }
            let scale = min((bed.width - 8) / max(1, footprint.width), (bed.height - 8) / max(1, footprint.height))
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                tx: bed.midX - footprint.midX * scale, ty: bed.midY - footprint.midY * scale)
            for (shape, color) in silhouettes {
                let positions = shape.applying(transform)
                drawing.fill(positions, with: .color(color))
                drawing.stroke(positions, with: .color(color), lineWidth: 0.55)
            }
        }
        .frame(width: 38, height: 38)
        .accessibilityHidden(true)
    }
}

/// Preview's plate strip keeps one stable position above the move slider.
struct StudioPlatePreviewBar: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        let layout = model.plateLayout
        let materials = StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"])
        let meshes = Dictionary(grouping: model.meshes.filter { $0.volumeType == 0 }, by: \.instanceID)
        return HStack(spacing: StudioSpace.x8) {
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: StudioSpace.x4) {
                        ForEach(layout.plates) { plate in
                            plateTile(plate, meshes: plate.members.flatMap { meshes[$0.instanceID] ?? [] }, materials: materials)
                                .id(plate.index)
                        }
                    }
                }
                .defaultScrollAnchor(.leading)
                .scrollIndicators(.hidden)
                .onChange(of: layout.active, initial: true) { _, active in reader.scrollTo(active, anchor: .center) }
            }
            .frame(maxWidth: CGFloat(layout.count) * 86)
            StudioBarDivider().accessibilityHidden(true)
            Button { Task { await model.sliceAllPlates() } } label: {
                Label("Slice all", systemImage: "square.stack.3d.up.fill")
                    .studioFont(.rowLabel, weight: .semibold)
                    .lineLimit(1)
                    .padding(.horizontal, StudioSpace.x8)
                    .frame(minHeight: StudioSize.minimumTarget)
            }
            .buttonStyle(StudioPressStyle(fill: .clear, capsule: true))
            .disabled(!model.canSliceAllPlates || model.waitingForCurrentPreview)
            .accessibilityIdentifier("preview.slice-all")
        }
        .padding(StudioSpace.x4)
        .frame(height: 56)
        .studioChrome()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preview.plate.strip")
    }

    private func plateTile(_ plate: StudioPlate, meshes: [SceneMesh], materials: StudioMaterialColors) -> some View {
        let selected = model.plateLayout.active == plate.index
        let sliced = model.plateSummaries[plate.index] != nil
        let warning = model.plateHasSliceWarnings(plate.index)
        let state = plate.isEmpty ? "empty" : warning ? "has warnings" : sliced ? "sliced" : "needs slicing"
        return Button {
            Task {
                await model.selectPlate(plate.index)
                if !sliced, model.plateLayout.active == plate.index { await model.slice() }
            }
        } label: {
            HStack(spacing: StudioSpace.x4) {
                StudioPlateMiniature(plate: plate, meshes: meshes, materials: materials)
                VStack(spacing: StudioSpace.x2) {
                    Text("\(plate.number)").studioFont(.footnote, weight: .semibold, monospacedDigits: true)
                    Image(systemName: warning ? "exclamationmark.triangle.fill" : sliced ? "checkmark.circle.fill" : "circle.dashed")
                        .font(.caption2).foregroundStyle(warning ? StudioColor.warning : StudioColor.textSecondary)
                }
            }
            .foregroundStyle(plate.isEmpty ? StudioColor.textDisabled : StudioColor.textPrimary)
            .frame(minWidth: 76, minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: selected ? StudioPlateStrip.currentFill : .clear, radius: StudioRadius.tile))
        .disabled(model.busy || plate.isEmpty)
        .accessibilityLabel(plate.displayName + ", " + state)
        .accessibilityHint(sliced || plate.isEmpty ? "" : "Slices this plate")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("preview.plate.\(plate.number)")
    }
}


/// Totals over every sliced plate (desktop "Statistics of All Plates" time table).
struct StudioAllPlatesSummary: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        // Desktop "Statistics of All Plates" appears only once every non-empty
        // plate is sliced (GLCanvas3D.cpp:9601-9640); never a partial "Total".
        let nonEmpty = model.plateLayout.nonEmptyPlates
        let rows = nonEmpty.compactMap { plate in model.plateSummaries[plate.index].map { (key: plate.index, value: $0) } }
        if nonEmpty.count > 1 && rows.count == nonEmpty.count {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                Text("Time estimate, all plates").studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                ForEach(rows, id: \.key) { row in
                    HStack {
                        Text(model.plateLayout.plate(row.key)?.displayName ?? "Plate \(row.key + 1)")
                            .foregroundStyle(StudioColor.textSecondary)
                        Spacer()
                        Text(Self.duration(row.value.estimatedSeconds)).monospacedDigit().foregroundStyle(StudioColor.textValue)
                    }.studioFont(.footnote)
                }
                Rectangle().fill(StudioColor.divider).frame(height: 0.5)
                HStack {
                    Text("Total").foregroundStyle(StudioColor.textPrimary)
                    Spacer()
                    Text(Self.duration(rows.reduce(0) { $0 + $1.value.estimatedSeconds })).monospacedDigit()
                        .foregroundStyle(StudioColor.textValue)
                }
                .studioFont(.footnote, weight: .semibold)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("preview.all-plates")
        }
    }

    static func duration(_ seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, rest = total % 60
        if hours > 0 { return "\(hours)h\(minutes)m\(rest)s" }
        return minutes > 0 ? "\(minutes)m\(rest)s" : "\(rest)s"
    }
}

/// Bambu Studio's "Plate Settings" dialog for one plate.
struct StudioPlateSettingsSheet: View {
    @ObservedObject var model: StudioModel
    let plateIndex: Int
    let close: () -> Void

    @State private var loaded = false
    @State private var bedType = ""          // "" = Same as Global Plate Type
    @State private var sequence = ""         // "" = Same as Global Print Sequence
    @State private var spiral = 0            // 0 Same as Global, 1 Enable, 2 Disable
    @State private var firstCustom = false
    @State private var firstOrder: [Int] = []
    @State private var otherCustom = false
    @State private var otherRows: [StudioPlateLayerRange] = []
    @State private var confirmSpiral = false
    @State private var problem: String?
    @State private var advisories: [String] = []

    private var plate: StudioPlate? { model.plateLayout.plate(plateIndex) }
    private var filamentCount: Int { max(1, model.selection.filaments.count) }
    /// PlateSettingsDialog.cpp:517-536: mixed filaments disable custom sequences.
    private var hasMixedFilaments: Bool {
        (model.effectiveSettings["filament_is_mixed"] ?? "").split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == "1" }
    }
    private static let mixedText = "Ignored with mixed filaments."

    /// ConfigManipulation.cpp:1278-1298, exact desktop wording.
    var spiralMessage: String {
        var text = "Spiral mode only works when wall loops is 1, support is disabled, clumping detection by probing is disabled, top shell layers is 0, sparse infill density is 0, timelapse type is instant, smoothing wall speed in z direction is false, alternate extra wall is disabled and periodic modifier is disabled."
        if (model.effectiveSettings["printer_structure"] ?? "").lowercased() == "i3" {
            text += " But machines with I3 structure will not generate timelapse videos."
        }
        return text + "\n\nChange these settings automatically? \nYes - Change these settings and enable spiral mode automatically\nNo  - Give up using spiral mode this time"
    }

    /// The bed types the menu offers: "same as global", the printer's
    /// supported plates, and a stored unsupported one so it still shows.
    private var bedOptions: [(value: String, label: String)] {
        var options: [(value: String, label: String)] = [("", "Same as global plate type")]
        let supported = StudioPlateTypes.supported(model)
        options += supported.map { ($0.value, $0.label) }
        if !bedType.isEmpty, !supported.contains(where: { $0.value == bedType }) {
            options.append((bedType, StudioPlateTypes.label(bedType, model) + " (not supported by this printer)"))
        }
        return options
    }

    var body: some View {
        NavigationStack {
            Form {
                if let plate {
                    Section {
                        StudioMenuValue("Bed type", selection: $bedType, options: bedOptions, identifier: "plate.settings.bed")
                        StudioMenuValue("Print sequence", selection: $sequence,
                                        options: [("", "Same as global print sequence"), ("by layer", "By layer"), ("by object", "By object")],
                                        identifier: "plate.settings.sequence")
                        StudioMenuValue("Spiral vase", selection: $spiral,
                                        options: [(0, "Same as global"), (1, "Enable"), (2, "Disable")],
                                        identifier: "plate.settings.spiral")
                    } header: {
                        StudioFormHeader(plate.displayName)
                    } footer: {
                        Text("Global: " + StudioPlateTypes.label(model.plateLayout.globalBedType.isEmpty ? model.selection.bedType : model.plateLayout.globalBedType, model) +
                             ", " + (model.plateLayout.globalPrintSequence == "by object" ? "by object" : "by layer") +
                             (model.plateLayout.globalSpiral ? ", spiral vase on" : ""))
                            .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                    }
                    .studioFormRow()
                    firstLayerSection.studioFormRow()
                    otherLayersSection.studioFormRow()
                    if !advisories.isEmpty {
                        Section {
                            ForEach(advisories, id: \.self) { Text($0).studioFont(.footnote).foregroundStyle(StudioColor.warning) }
                        }
                        .studioFormRow()
                    }
                    if let problem {
                        Section {
                            Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(StudioColor.warning)
                        }
                        .studioFormRow()
                    }
                } else {
                    Text("This plate no longer exists.").foregroundStyle(StudioColor.textSecondary)
                }
            }
            .studioFormSheet()
            .navigationTitle("Plate settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { close() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    // The sheet's one primary: a green capsule, not weighted like Cancel.
                    Button("OK") { submit() }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .disabled(model.busy || plate == nil)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("plate.settings.ok")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .toolbarBackground(StudioColor.surface, for: .navigationBar)
            .alert("Spiral vase", isPresented: $confirmSpiral) {
                Button("Yes") { Task { await apply() } }
                Button("No", role: .cancel) { spiral = plate?.settings.spiralMode.map { $0 ? 1 : 2 } ?? 0 }
            } message: { Text(spiralMessage) }
        }
        .tint(StudioColor.textPrimary)
        .onAppear(perform: load)
    }

    // MARK: Filament sequences

    @ViewBuilder private var firstLayerSection: some View {
        Section {
            StudioSegmented("First layer filament sequence", selection: $firstCustom,
                            options: [(false, "Auto"), (true, "Customize")], identifierPrefix: "plate.settings.first",
                            isEnabled: { _ in !hasMixedFilaments }, reason: { _ in Self.mixedText })
            .onChange(of: firstCustom) { _, custom in if custom && firstOrder.count != filamentCount { firstOrder = Array(1...filamentCount) } }
            if firstCustom && !hasMixedFilaments {
                orderList($firstOrder)
            }
        } header: {
            StudioFormHeader("First layer filament sequence")
        } footer: {
            Group {
                if hasMixedFilaments { Text(Self.mixedText) }
                else if firstCustom { Text("First-layer print order. Tap ‹ to move one earlier.") }
            }
            .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
        }
    }

    @ViewBuilder private var otherLayersSection: some View {
        Section {
            StudioSegmented("Other layer filament sequence", selection: $otherCustom,
                            options: [(false, "Auto"), (true, "Customize")], identifierPrefix: "plate.settings.other",
                            isEnabled: { _ in !hasMixedFilaments }, reason: { _ in Self.mixedText })
            .onChange(of: otherCustom) { _, custom in
                if custom && otherRows.isEmpty {
                    otherRows = [StudioPlateLayerRange(begin: 2, end: StudioPlateLayerRange.endLayer, order: Array(1...filamentCount))]
                }
            }
            if otherCustom && !hasMixedFilaments {
                ForEach($otherRows) { $row in
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        HStack(spacing: StudioSpace.x8) {
                            Text("Layer").foregroundStyle(StudioColor.textSecondary)
                            layerField($row.begin, openEnded: false)
                            Text("to").foregroundStyle(StudioColor.textSecondary)
                            layerField($row.end, openEnded: true)
                        }
                        orderList($row.order)
                    }
                    .padding(.vertical, StudioSpace.x4)
                }
                HStack {
                    Button("Add range", systemImage: "plus") {
                        otherRows.append(StudioPlateLayerRange(begin: 2, end: StudioPlateLayerRange.endLayer, order: Array(1...filamentCount)))
                    }
                    .foregroundStyle(StudioColor.textPrimary)
                    Spacer()
                    // PlateSettingsDialog.cpp:326-335: "−" removes the last row, never the only one.
                    Button("Remove last", systemImage: "minus", role: .destructive) { otherRows.removeLast() }
                        .disabled(otherRows.count <= 1)
                }
                .buttonStyle(.borderless)
            }
        } header: {
            StudioFormHeader("Other layer filament sequence")
        } footer: {
            if otherCustom && !hasMixedFilaments {
                Text("Layers start at 2. Choose End to continue to the last layer.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
            }
        }
    }

    private func layerField(_ value: Binding<Int>, openEnded: Bool) -> some View {
        HStack(spacing: 4) {
            if openEnded && value.wrappedValue >= StudioPlateLayerRange.endLayer {
                Text("End").monospacedDigit().foregroundStyle(StudioColor.textValue).frame(minWidth: 52)
                Button("Choose layer") { value.wrappedValue = 2 }.buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, height: 36))
            } else {
                TextField("2", value: value, format: .number).keyboardType(.numberPad)
                    .studioFont(.value).foregroundStyle(StudioColor.textValue)
                    .multilineTextAlignment(.center).frame(width: 64, height: 36)
                    .background(StudioColor.control, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                if openEnded {
                    Button("End") { value.wrappedValue = StudioPlateLayerRange.endLayer }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, height: 36))
                }
            }
        }
    }

    /// The desktop drag canvas, as a reorderable row of filament swatches.
    private func orderList(_ order: Binding<[Int]>) -> some View {
        let colors = StudioMaterialColors(serialized: model.effectiveSettings["filament_colour"])
        // Scrolls sideways when 44 pt arrows for many filaments don't fit.
        return ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: StudioSpace.x8) {
            ForEach(Array(order.wrappedValue.enumerated()), id: \.offset) { position, filament in
                let value = colors.value(at: max(0, filament - 1))
                HStack(spacing: 2) {
                    if position > 0 {
                        Button { order.wrappedValue.swapAt(position, position - 1) } label: {
                            Image(systemName: "chevron.left").font(.caption.weight(.bold))
                                .foregroundStyle(StudioColor.textSecondary)
                                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Move filament \(filament) earlier")
                    }
                    // The project's one filament swatch.
                    StudioFilamentChip(number: filament, color: value, size: StudioSize.swatchLarge)
                        .accessibilityLabel("Filament \(filament), position \(position + 1)")
                }
            }
        } }
    }

    // MARK: Load and apply

    private func load() {
        guard !loaded, let plate else { return }
        loaded = true
        // Plater.cpp:26698-26722
        bedType = plate.settings.bedType ?? ""
        sequence = plate.settings.printSequence ?? ""
        spiral = plate.settings.spiralMode.map { $0 ? 1 : 2 } ?? 0
        if let order = plate.settings.firstLayerOrder, !order.isEmpty, order != [0] { firstCustom = true; firstOrder = order }
        if let rows = plate.settings.otherLayers, !rows.isEmpty { otherCustom = true; otherRows = rows }
    }

    private var requested: StudioPlateSettings {
        var settings = StudioPlateSettings()
        settings.bedType = bedType.isEmpty ? nil : bedType
        settings.printSequence = sequence.isEmpty ? nil : sequence
        settings.spiralMode = spiral == 0 ? nil : spiral == 1
        settings.firstLayerOrder = firstCustom && !hasMixedFilaments ? firstOrder : nil
        settings.otherLayers = otherCustom && !hasMixedFilaments ? otherRows : nil
        return settings
    }

    private func submit() {
        problem = nil
        // PlateSettingsDialog.cpp:257-273
        if otherCustom && !hasMixedFilaments && otherRows.contains(where: { $0.begin < 2 || $0.end < 2 }) {
            problem = "Enter a layer of 2 or more."; return
        }
        if otherCustom && otherRows.contains(where: { $0.begin > $0.end }) {
            problem = "A layer range must start before it ends."; return
        }
        // set_spiral_vase_mode: confirm only when spiral turns on.
        if spiral == 1, plate?.effectiveSpiral == false { confirmSpiral = true; return }
        Task { await apply() }
    }

    @MainActor private func apply() async {
        guard let warnings = await model.applyPlateSettings(plateIndex, requested) else {
            problem = model.error; return
        }
        if warnings.isEmpty { close() } else { advisories = warnings; problem = nil }
    }
}

/// A Label as title and icon, or the icon alone when space is short.
struct StudioIconOnlyLabelStyle: LabelStyle {
    let iconOnly: Bool
    func makeBody(configuration: Configuration) -> some View {
        if iconOnly {
            configuration.icon
        } else {
            HStack(spacing: StudioSpace.x8) { configuration.icon; configuration.title }
        }
    }
}

/// Prime tower authoring uses desktop's plate-local XY and project rotation.
struct StudioPrimeTowerBar: View {
    @ObservedObject var model: StudioModel
    let tower: StudioPreparePrimeTower
    let close: () -> Void
    @State private var reset = 0
    var body: some View {
        VStack(spacing: StudioSpace.x8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: StudioSpace.x12) {
                    Text("Prime tower").fixedSize()
                    fields
                    done
                }.fixedSize(horizontal: true, vertical: false)
                VStack(spacing: StudioSpace.x8) {
                    header
                    HStack(spacing: StudioSpace.x12) { fields }
                        .fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    header
                    fields
                }
            }
            Text("Estimated size · Rotation applies to all plates")
                .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(StudioSpace.x12).studioChrome()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tower.bar")
    }
    private var header: some View {
        HStack { Text("Prime tower"); Spacer(minLength: StudioSpace.x12); done }
    }
    private var done: some View {
        Button("Done", action: close).buttonStyle(.studioSecondary).accessibilityIdentifier("tower.done")
    }
    private var fields: some View {
        Group {
            StudioBarField(label: "X", unit: "mm", value: Double(tower.position.x), width: 62,
                           identifier: "tower.x", resetToken: reset) { change(axis: 0, value: $0) }
            StudioBarField(label: "Y", unit: "mm", value: Double(tower.position.y), width: 62,
                           identifier: "tower.y", resetToken: reset) { change(axis: 1, value: $0) }
            StudioBarField(label: "Rotation", unit: "°", value: Double(tower.rotationDegrees), limit: 360, width: 62,
                           identifier: "tower.rotation", resetToken: reset) { change(axis: 2, value: $0) }
        }
        .fixedSize(horizontal: true, vertical: false)
        .disabled(model.busy || model.plateLayout.plate(tower.plate)?.locked == true)
    }
    private func change(axis: Int, value: Double) {
        Task {
            guard let live = model.preparePrimeTowers.first(where: { $0.plate == tower.plate }) else { return }
            var position = SIMD2(Double(live.position.x), Double(live.position.y))
            if axis < 2 { position[axis] = value }
            _ = await model.transformPrimeTower(plate: tower.plate, position: position,
                                               rotation: axis == 2 ? value : Double(live.rotationDegrees))
            reset += 1
        }
    }
}
