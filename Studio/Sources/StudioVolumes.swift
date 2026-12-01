import SwiftUI

/// Desktop's "Add part / negative part / modifier / support blocker /
/// support enforcer" submenus with its shapes (GUI_Factories.cpp), for the
/// object row, the object bar and the canvas menus.
struct StudioAddVolumeMenu: View {
    @ObservedObject var model: StudioModel
    let object: StudioObject

    var body: some View {
        // One entry, so the object menus stay short; the five types inside.
        Menu {
            ForEach(StudioVolumeKind.allCases) { kind in
                Menu {
                    Section(kind.subtitle) {
                        ForEach(StudioVolumeShape.allCases) { shape in
                            Button(shape.title, systemImage: shape.symbol) {
                                Task { await model.addVolume(kind, shape: shape, to: object) }
                            }
                            .accessibilityIdentifier("volume.add.\(kind.wire).\(shape.rawValue)")
                        }
                    }
                    // Desktop's Load…: any model file from Files but SVG (STEP, OBJ, 3MF, …).
                    Button("From File…", systemImage: "doc") {
                        model.volumeFileRequest = StudioVolumeFileRequest(kind: kind, objectID: object.id)
                    }
                    .accessibilityIdentifier("volume.add.\(kind.wire).file")
                } label: {
                    Label(kind.addTitle, systemImage: kind.symbol)
                }
                .accessibilityIdentifier("volume.add.\(kind.wire)")
            }
            // Desktop's SVG: a drawing's filled shapes, raised or engraved.
            Button("SVG…", systemImage: "scribble") {
                model.volumeFileRequest = StudioVolumeFileRequest(kind: .part, objectID: object.id, svg: true)
            }
            .accessibilityIdentifier("svg.open")
            // Desktop's Text: raised or engraved letters.
            Button("Text…", systemImage: "textformat") { model.textRequest = StudioTextRequest(objectID: object.id) }
                .accessibilityIdentifier("text.open")
            // Desktop's Height range modifier: settings between two heights.
            Button("Height range modifier", systemImage: "square.3.layers.3d") { Task { await model.addLayerRange(object) } }
                .accessibilityIdentifier("range.add")
        } label: {
            Label("Add to object", systemImage: "plus.square.on.square")
        }
        .accessibilityIdentifier("volume.add")
    }
}

/// Desktop's Split: each separate piece becomes its own object, or its own
/// part of this object. A one-piece object says it can't be split.
struct StudioSplitMenu: View {
    @ObservedObject var model: StudioModel
    let object: StudioObject

    var body: some View {
        Menu {
            Button("To objects", systemImage: "square.on.square") { Task { await model.split(object, toParts: false) } }
                .accessibilityIdentifier("split.objects")
            Button("To parts", systemImage: "square.split.2x1") { Task { await model.split(object, toParts: true) } }
                .disabled(object.volumes.filter { $0.kind == .part }.count > 1)
                .accessibilityIdentifier("split.parts")
        } label: {
            Label("Split", systemImage: "square.split.2x1")
        }
        .accessibilityIdentifier("split")
    }
}

/// A height range's start and end (mm above the object's bottom). Apply is
/// one undo step; the engine refuses overlaps.
struct StudioLayerRangeSheet: View {
    @ObservedObject var model: StudioModel
    let object: StudioObject
    let range: StudioLayerRange
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var from = ""
    @State private var to = ""
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        field("From", text: $from, id: "range.from")
                        field("To", text: $to, id: "range.to")
                    } header: {
                        StudioFormHeader("Height above the object's bottom")
                    }
                }
                .studioFormRow()
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            .studioFormSheet()
            .safeAreaInset(edge: .top, spacing: 0) {
                if let problem {
                    StudioSheetValidationNotice(message: problem, identifier: "range.problem")
                }
            }
            .listSectionSpacing(12)
            .navigationTitle("Height range").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.buttonStyle(.studioQuiet).keyboardShortcut(.cancelAction)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    // The sheet's one primary.
                    Button("Apply") { apply() }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .keyboardShortcut(.defaultAction).accessibilityIdentifier("range.apply")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .onAppear { from = format(range.from); to = format(range.to) }
        .frame(idealWidth: 480, idealHeight: dynamicTypeSize.isAccessibilitySize ? 620 : 320)
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
    }

    private func field(_ label: String, text: Binding<String>, id: String) -> some View {
        // Match the other compact editors. iPad's floating decimal keypad can
        // cover this short sheet's Apply button while a height is being edited.
        StudioSheetNumberRow(label: label, text: text, unit: "mm", identifier: id)
    }

    private func format(_ value: Double) -> String { value.formatted(.number.grouping(.never).precision(.fractionLength(0...2))) }

    private func apply() {
        guard let low = StudioPlacementFormat.number(from), let high = StudioPlacementFormat.number(to), low >= 0, high > low else {
            problem = "Type a start from 0 and an end above it."
            return
        }
        Task {
            if await model.moveLayerRange(range, of: object, from: low, to: high) { dismiss() } else { problem = model.error }
        }
    }
}

/// Desktop's Brim ears from the object menu.
struct StudioBrimEarsButton: View {
    @ObservedObject var model: StudioModel
    let object: StudioObject

    var body: some View {
        Button("Brim ears…", systemImage: StudioCanvasMode.brimEars.symbol) {
            if model.selectedObjectID != object.id { model.selectObject(object.id) }
            model.enterCanvasMode(.brimEars)
        }
        .accessibilityIdentifier("brim.open")
    }
}

/// Desktop's Simplify model: fewer triangles for every solid part, so big
/// models stay quick. Painting on it is cleared (desktop does the same).
struct StudioSimplifyMenu: View {
    @ObservedObject var model: StudioModel
    let object: StudioObject

    private var triangles: Int { object.volumes.filter { $0.kind == .part }.reduce(0) { $0 + $1.triangleCount } }

    var body: some View {
        Menu {
            Section(triangles > 0 ? "\(triangles.formatted()) triangles now" : "") {
                ForEach([75, 50, 25, 10], id: \.self) { percent in
                    Button("Keep \(percent)%") { Task { await model.simplify(object, keep: Double(percent) / 100) } }
                        .accessibilityIdentifier("simplify.\(percent)")
                }
            }
            Button("Choose amount…", systemImage: "slider.horizontal.3") { model.openSimplify(object) }
                .accessibilityIdentifier("simplify.custom")
        } label: {
            Label("Simplify", systemImage: "triangle")
        }
        .accessibilityIdentifier("simplify")
    }
}

/// The object the Simplify panel is open for, and whether the canvas draws its triangles.
struct StudioSimplifyRequest: Identifiable, Equatable {
    let objectID: String
    var wireframe = false
    var id: String { objectID }
}

/// How much the Simplify panel asks for: desktop's Decimate ratio (as what is kept), or its Detail level.
enum StudioSimplifyAmount: Equatable, Sendable {
    /// The fraction of the triangles kept, 0.01 to 0.99.
    case keep(Double)
    case detail(StudioSimplifyDetail)
}

/// Desktop's Detail level (GLGizmoSimplify): how far a triangle may move from the surface.
enum StudioSimplifyDetail: String, CaseIterable, Identifiable, Sendable {
    case extraHigh, high, medium, low, extraLow
    var id: String { rawValue }
    var title: String {
        switch self {
        case .extraHigh: return "Extra high"
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        case .extraLow: return "Extra low"
        }
    }
    /// The desktop's max_error for the level.
    var maxError: Double {
        switch self {
        case .extraHigh: return 0.001
        case .high: return 0.01
        case .medium: return 0.1
        case .low: return 0.5
        case .extraLow: return 1
        }
    }
}

struct StudioSimplifyOutcome: Equatable, Sendable {
    let before: Int
    let after: Int
    let paintRemoved: Bool
}

/// Why a try in the Simplify panel changed nothing, in words for the panel.
struct StudioSimplifyRefusal: Error, Equatable {
    let message: String
}

/// Desktop's Simplify model dialog as a canvas tool capsule: how much to keep (typed or dragged)
/// or a detail level, the triangles that leaves, the wireframe, Cancel and Done. Every amount is
/// applied to the model at once, so the canvas shows the result; trying several leaves one undo
/// step, and Cancel puts the mesh from before the panel back.
struct StudioSimplifyCapsule: View {
    @ObservedObject var model: StudioModel
    let request: StudioSimplifyRequest
    @State private var keepPercent: Double = 50
    @State private var detail: StudioSimplifyDetail?
    @State private var outcome: StudioSimplifyOutcome?
    @State private var refusal: String?
    @State private var resetToken = 0

    private var object: StudioObject? { model.objects.first { $0.id == request.objectID } }
    private var triangles: Int {
        object.map { $0.volumes.filter { $0.kind == .part }.reduce(0) { $0 + $1.triangleCount } } ?? 0
    }
    /// "25,440 of 101,760 triangles" after a try; the count alone before one.
    static func countText(now: Int, outcome: StudioSimplifyOutcome?) -> String {
        if let outcome { return "\(outcome.after.formatted()) of \(outcome.before.formatted()) triangles" }
        return "\(now.formatted()) triangles"
    }

    var body: some View {
        VStack(spacing: StudioSpace.x8) {
            StudioModeCapsule(identifier: "simplify.panel", doneIdentifier: "simplify.done", done: done) {
                StudioModeLabel("Simplify")
                StudioBarDivider()
                StudioBarField(label: "Keep", unit: "%", value: keepPercent, digits: 0...0, minimum: 1, limit: 99, width: 40,
                               identifier: "simplify.keep", resetToken: resetToken, rejected: { refusal = $0 }) { value in
                    keepPercent = value; detail = nil; apply()
                }
                Slider(value: $keepPercent, in: 1...99, step: 1) { editing in
                    if !editing { detail = nil; resetToken += 1; apply() }
                }
                .tint(StudioColor.accent)
                .frame(width: 132)
                .accessibilityLabel("Triangles kept")
                .accessibilityValue("\(Int(keepPercent)) percent")
                .accessibilityIdentifier("simplify.slider")
                Menu {
                    Picker("Detail level", selection: Binding(get: { detail }, set: { detail = $0; if $0 != nil { apply() } })) {
                        ForEach(StudioSimplifyDetail.allCases) { level in Text(level.title).tag(Optional(level)) }
                    }
                    Toggle("Show wireframe", systemImage: "triangle",
                           isOn: Binding(get: { request.wireframe }, set: { on in model.simplifyRequest?.wireframe = on }))
                        .accessibilityIdentifier("simplify.wireframe")
                } label: {
                    StudioModeLabel(detail == nil ? "Detail level" : "Detail", value: detail?.title)
                }
                .accessibilityIdentifier("simplify.detail")
                StudioBarDivider()
                Text(Self.countText(now: triangles, outcome: outcome))
                    .studioFont(.value).foregroundStyle(StudioColor.textValue)
                    .lineLimit(1).monospacedDigit()
                    .padding(.horizontal, StudioSpace.x8)
                    .accessibilityIdentifier("simplify.count")
                StudioModePill("Cancel", identifier: "simplify.cancel", action: cancel)
            }
            .disabled(model.busy)
            .fixedSize()
            if let refusal {
                Text(refusal)
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 420)
                    .accessibilityIdentifier("simplify.notice")
            } else if outcome?.paintRemoved == true {
                Text("Painting on this object was cleared.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("simplify.notice")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Simplify tool")
        // The object went away (deleted, another project): nothing left to simplify.
        .onChange(of: object == nil) { _, gone in if gone { model.simplifyRequest = nil } }
    }

    private func apply() {
        let amount: StudioSimplifyAmount = detail.map { .detail($0) } ?? .keep(keepPercent / 100)
        let objectID = request.objectID
        refusal = nil
        Task {
            switch await model.previewSimplify(objectID: objectID, amount: amount) {
            case .success(let result): outcome = result
            case .failure(let problem): refusal = problem.message
            }
        }
    }

    private func done() {
        let kept = outcome
        model.simplifyRequest = nil
        if let kept { Task { await model.keepSimplify(kept) } }
    }

    private func cancel() {
        let objectID = request.objectID, tried = outcome != nil
        model.simplifyRequest = nil
        if tried { Task { await model.discardSimplify(objectID: objectID) } }
    }
}

/// What a just-imported model needs before printing: a repair (the engine found mesh errors) or
/// simplifying (desktop suggests it from one million triangles in a single part).
struct StudioModelAdvice: Identifiable, Equatable {
    enum Kind: Equatable { case repair, simplify }
    let kind: Kind
    let objectID: String
    let text: String
    var id: String { objectID + (kind == .repair ? ".repair" : ".simplify") }
    var actionTitle: String { kind == .repair ? "Repair" : "Simplify…" }

    /// GLGizmoSimplify::add_simplify_suggestion_notification's threshold.
    static let heavyTriangles = 1_000_000

    static func advice(for objects: [StudioObject]) -> [StudioModelAdvice] {
        var result: [StudioModelAdvice] = []
        for object in objects {
            let name = object.name.isEmpty ? "This model" : "\u{201C}\(object.name)\u{201D}"
            if object.hasMeshErrors, let issues = object.meshIssues {
                result.append(.init(kind: .repair, objectID: object.id, text: "\(name) has mesh errors (\(issues.errorWords)). It may print with gaps."))
            }
            // Desktop suggests it for a single part only.
            if object.volumes.count == 1, let part = object.volumes.first, part.triangleCount >= heavyTriangles {
                result.append(.init(kind: .simplify, objectID: object.id,
                                    text: "\(name) has \(part.triangleCount.formatted()) triangles. Simplifying it makes slicing faster."))
            }
        }
        return result
    }
}

/// Desktop's object-list order, which print-by-object prints in: one step up or down among the
/// objects that share the object's plate.
enum StudioObjectOrder {
    /// The list position the object takes when it changes places with its neighbour on the same
    /// plate; nil when it is already first (or last) there.
    static func neighbor(of objectID: String, earlier: Bool, objects: [StudioObject], plates: StudioPlateLayout) -> Int? {
        guard let index = objects.firstIndex(where: { $0.id == objectID }) else { return nil }
        let plate = plates.plate(containing: objectID)?.index
        let candidates = earlier ? Array(objects.indices[..<index].reversed()) : Array(objects.indices[(index + 1)...])
        return candidates.first { plates.plate(containing: objects[$0].id)?.index == plate }
    }

    /// 1-based place of the object among its plate's objects (print-by-object prints in this order).
    static func place(of objectID: String, objects: [StudioObject], plates: StudioPlateLayout) -> Int? {
        guard objects.contains(where: { $0.id == objectID }) else { return nil }
        let plate = plates.plate(containing: objectID)?.index
        let mates = objects.filter { plates.plate(containing: $0.id)?.index == plate }
        return mates.firstIndex { $0.id == objectID }.map { $0 + 1 }
    }
}

/// Desktop's Export as STL for one object.
struct StudioExportSTLButton: View {
    @ObservedObject var model: StudioModel
    let object: StudioObject

    var body: some View {
        Button("Export as STL…", systemImage: "square.and.arrow.up") { Task { await model.prepareSTLExport(object) } }
            .accessibilityIdentifier("export.stl")
    }
}

/// Add to object › a type › From File…: the Files picker opens for it.
struct StudioVolumeFileRequest: Equatable {
    let id = UUID()
    let kind: StudioVolumeKind
    let objectID: String
    /// Add to object › SVG…: the picker shows SVG files.
    var svg = false
    /// A part's Replace with STL…: the file replaces this part's mesh.
    var replaceVolumeID: String?
}

/// One shared confirmation decision for SwiftUI menus and retained native actions.
/// Engine validation and mutation remain in StudioModel.subdivide.
struct StudioSubdivisionIntent: Equatable {
    let object: StudioObject
    var volume: StudioVolume? = nil

    var after: Int { (volume.map { [$0] } ?? object.volumes).reduce(0) { $0 + $1.triangleCount } * 4 }
    var requiresConfirmation: Bool { after > 1_000_000 }
    var title: String { "Subdivide \u{201C}\(volume?.name ?? object.name)\u{201D}?" }
    var message: String { "It will have \(after.formatted()) triangles, which may make slicing slower." }

    @MainActor func run(on model: StudioModel) {
        Task { await model.subdivide(object, volume: volume) }
    }
}

/// Desktop's Subdivision mesh ("Lost color"): every triangle becomes four,
/// smoothed. Past a million triangles it asks first, as desktop does.
struct StudioSubdivideButton: View {
    @ObservedObject var model: StudioModel
    let object: StudioObject
    var volume: StudioVolume? = nil
    @State private var confirming = false

    private var intent: StudioSubdivisionIntent { .init(object: object, volume: volume) }

    var body: some View {
        Button("Subdivision mesh (loses paint)", systemImage: "square.grid.3x3") {
            if intent.requiresConfirmation { confirming = true } else { run() }
        }
        .accessibilityIdentifier(volume == nil ? "subdivide" : "volume.subdivide")
        .alert(intent.title, isPresented: $confirming) {
            Button("Subdivide") { run() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(intent.message)
        }
    }

    @MainActor private func run() { intent.run(on: model) }
}

/// Display precision is not model precision. Keep the source double when a
/// field still represents its initial rounded display, as desktop manipulation
/// does; an edit to one axis must not quantize every other component.
enum StudioVolumeTransformFields {
    static func text(_ value: Double) -> String {
        let shown = value.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
        return StudioPlacementFormat.number(shown) == 0
            ? 0.0.formatted(.number.grouping(.never).precision(.fractionLength(0...2))) : shown
    }
    static func values(_ fields: [String], original: [Double], multiplier: Double = 1) -> [Double]? {
        guard fields.count == 3, original.count == 3, multiplier.isFinite, multiplier > 0 else { return nil }
        var result: [Double] = []
        for (field, source) in zip(fields, original) {
            let displayValue = source * multiplier
            guard source.isFinite, displayValue.isFinite,
                  let value = StudioPlacementFormat.number(field), value.isFinite,
                  let displayed = StudioPlacementFormat.number(text(displayValue)) else { return nil }
            let resolved = value == displayed ? source : value / multiplier
            guard resolved.isFinite else { return nil }
            result.append(resolved)
        }
        return result
    }
}

/// A part's place in its object: position (object coordinates), rotation and
/// scale, as desktop's object manipulation panel shows for a part. Apply is
/// one undo step.
struct StudioVolumeTransformSheet: View {
    @ObservedObject var model: StudioModel
    let object: StudioObject
    let volume: StudioVolume
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var offset: [String] = []
    @State private var rotation: [String] = []
    @State private var scale: [String] = []
    @State private var problem: String?
    @FocusState private var focusedAxis: String?

    private static let axes = ["X", "Y", "Z"]

    init(model: StudioModel, object: StudioObject, volume: StudioVolume) {
        self.model = model
        self.object = object
        self.volume = volume
        _offset = State(initialValue: volume.offset.map { StudioVolumeTransformFields.text($0) })
        _rotation = State(initialValue: volume.rotation.map { StudioVolumeTransformFields.text($0) })
        _scale = State(initialValue: volume.scale.map { StudioVolumeTransformFields.text($0 * 100) })
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section { fields($offset, kind: "position", unit: "mm") } header: { StudioFormHeader("Position in object") }
                    Section { fields($rotation, kind: "rotation", unit: "°") } header: { StudioFormHeader("Rotation") }
                    Section { fields($scale, kind: "scale", unit: "%") } header: { StudioFormHeader("Scale") }
                }
                .studioFormRow()
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }
            .studioFormSheet()
            .safeAreaInset(edge: .top, spacing: 0) {
                if let problem {
                    StudioSheetValidationNotice(message: problem, identifier: "volume.transform.problem")
                }
            }
            .listSectionSpacing(12)
            .navigationTitle(volume.kind.title + " · " + (volume.name.isEmpty ? "Untitled part" : volume.name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.buttonStyle(.studioQuiet).keyboardShortcut(.cancelAction)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    // The sheet's one primary.
                    Button("Apply") { apply() }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("volume.transform.apply")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .frame(idealWidth: 560, idealHeight: dynamicTypeSize.isAccessibilitySize ? 760 : 460)
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
    }

    @ViewBuilder private func fields(_ values: Binding<[String]>, kind: String, unit: String) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            stackedFields(values, kind: kind, unit: unit)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: StudioSpace.x12) {
                    ForEach(Array(Self.axes.enumerated()), id: \.offset) { index, axis in
                        axisField(axis, text: binding(values, at: index), kind: kind, unit: unit)
                    }
                }
                stackedFields(values, kind: kind, unit: unit)
            }
        }
    }

    private func stackedFields(_ values: Binding<[String]>, kind: String, unit: String) -> some View {
        VStack(spacing: StudioSpace.x8) {
            ForEach(Array(Self.axes.enumerated()), id: \.offset) { index, axis in
                StudioSheetNumberRow(label: axis, text: binding(values, at: index), unit: unit,
                                     identifier: "volume.transform.\(kind).\(axis.lowercased())",
                                     accessibilityName: "\(kind) \(axis)")
            }
        }
    }

    private func binding(_ values: Binding<[String]>, at index: Int) -> Binding<String> {
        Binding(get: { values.wrappedValue.indices.contains(index) ? values.wrappedValue[index] : "" },
                set: { if values.wrappedValue.indices.contains(index) { values.wrappedValue[index] = $0 } })
    }

    private func axisField(_ axis: String, text: Binding<String>, kind: String, unit: String) -> some View {
        HStack(spacing: StudioSpace.x8) {
            Text(axis).studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("volume.transform.\(kind).\(axis.lowercased()).label")
            TextField(axis, text: text)
                .focused($focusedAxis, equals: "volume.transform.\(kind).\(axis.lowercased())")
                .keyboardType(.numbersAndPunctuation)
                .multilineTextAlignment(.trailing)
                .studioFont(.value)
                .foregroundStyle(StudioColor.textValue)
                .tint(StudioColor.textPrimary)
                .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                .accessibilityLabel("\(kind) \(axis)")
                .accessibilityIdentifier("volume.transform.\(kind).\(axis.lowercased())")
            Text(unit).studioFont(.caption).foregroundStyle(StudioColor.textTertiary).fixedSize()
        }
        .padding(.horizontal, StudioSpace.x8)
        .frame(minWidth: 140, maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
        .background(StudioColor.control, in: RoundedRectangle(cornerRadius: StudioRadius.field))
        // The native text line can be shorter than the tile. Tapping its label,
        // unit, or vertical padding must focus this same axis as well.
        .contentShape(Rectangle())
        .onTapGesture { focusedAxis = "volume.transform.\(kind).\(axis.lowercased())" }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("volume.transform.\(kind).\(axis.lowercased()).target")
    }

    private func apply() {
        guard let offset = StudioVolumeTransformFields.values(offset, original: volume.offset),
              let rotation = StudioVolumeTransformFields.values(rotation, original: volume.rotation),
              let scale = StudioVolumeTransformFields.values(scale, original: volume.scale, multiplier: 100) else {
            problem = "Type a number in every field."
            return
        }
        guard scale.allSatisfy({ $0 > 0 && $0 <= 1_000 }) else { problem = "Scale: above 0 and up to 100,000 %."; return }
        dismiss()
        Task { await model.transformVolume(volume, of: object, offset: offset, rotation: rotation, scale: scale) }
    }
}

/// Brim ears' settings while the tool is on (desktop GLGizmoBrimEars): the
/// diameter of new ears and Auto-generate's max angle.
@MainActor final class StudioBrimEarsSession: ObservableObject {
    @Published var diameter = 8.0 { didSet { if diameter != oldValue { diameter = min(max(diameter, 0.5), 50) } } }
    @Published var maxAngle = 125.0 { didSet { if maxAngle != oldValue { maxAngle = min(max(maxAngle, 0), 180) } } }

    /// The ears on the canvas: discs on the plate.
    nonisolated static func markers(object: StudioObject?) -> StudioMeasureMarkers {
        var markers = StudioMeasureMarkers()
        for ear in object?.brimEars ?? [] {
            markers.circles.append((center: SIMD3(ear.position.x, ear.position.y, 0.05), radius: ear.radius, normal: SIMD3(0, 0, 1)))
        }
        return markers
    }
}

/// Brim ears' mode capsule: the tool's name and what to do, new ears'
/// diameter and the count; Auto-generate (with its max angle) and Remove all
/// are in ⋯. Taps on the plate add or remove ears.
struct StudioBrimEarsFields: View {
    @ObservedObject var session: StudioBrimEarsSession
    @ObservedObject var model: StudioModel
    @State private var resetToken = 0

    /// Desktop's default is 125°; a typed-in value stays in the list.
    private var angles: [Double] {
        Array(Set([90.0, 105, 125, 145, 165, 180, session.maxAngle])).sorted()
    }

    var body: some View {
        HStack(spacing: StudioSpace.x8) {
            Text("Brim ears").studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
            Text("Tap around the model’s base to add").studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, StudioSpace.x12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("brim.hint")
        StudioBarDivider()
        StudioBarField(label: "Diameter", unit: "mm", value: session.diameter, digits: 0...1, minimum: 0.5, limit: 50, width: 48,
                       identifier: "brim.diameter", resetToken: resetToken) { session.diameter = $0; resetToken += 1 }
        StudioBarDivider()
        // The count reads as a value, at the capsule's own size.
        Text(Self.count(model.selectedObject?.brimEars.count ?? 0))
            .studioFont(.value).foregroundStyle(StudioColor.textValue)
            .padding(.horizontal, StudioSpace.x8)
            .accessibilityIdentifier("brim.count")
        Menu {
            Button("Auto-generate", systemImage: "wand.and.stars") {
                Task { await model.autoBrimEars(diameter: session.diameter, maxAngle: session.maxAngle) }
            }
            .accessibilityIdentifier("brim.auto")
            // Auto-generate puts ears at the first layer's corners sharper than this.
            Picker(selection: $session.maxAngle) {
                ForEach(angles, id: \.self) { Text("\(Int($0.rounded()))°").tag($0) }
            } label: {
                Label("Max angle · \(Int(session.maxAngle.rounded()))°", systemImage: "angle")
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("brim.angle")
            Divider()
            Button("Remove all", systemImage: "trash", role: .destructive) { Task { await model.clearBrimEars() } }
                .disabled(model.selectedObject?.brimEars.isEmpty ?? true)
                .accessibilityIdentifier("brim.clear")
        } label: {
            StudioSymbol("ellipsis", size: 18, relativeTo: .body, weight: .semibold, color: StudioColor.textPrimary)
                .frame(width: StudioSize.iconButton, height: StudioSize.iconButton).contentShape(Capsule())
        }
        .menuStyle(.button).menuIndicator(.hidden)
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), capsule: true))
        .help("Auto-generate ears at sharp corners, or remove them all")
        .accessibilityLabel("More brim ear options")
        .accessibilityIdentifier("brim.more")
    }

    /// "1 ear", "4 ears".
    static func count(_ ears: Int) -> String { ears == 1 ? "1 ear" : "\(ears) ears" }
}
