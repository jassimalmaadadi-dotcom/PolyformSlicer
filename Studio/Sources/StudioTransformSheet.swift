import SwiftUI
import simd

// Bambu Studio's object manipulation panel (GizmoObjectManipulation.cpp) for
// one selected object: Move / Rotate / Scale with World or Object
// coordinates, plus Lay on face (GLGizmoFlatten). Typed values are a draft
// saved by Apply; the placement buttons apply at once. Either way each change
// is a single engine transform, so one undo step.

enum StudioTransformTool: String, CaseIterable {
    case move = "Move", rotate = "Rotate", scale = "Scale", layOnFace = "Lay on face"
}

extension StudioModel {
    /// The plate the edited instance sits on (an object's instances can be on
    /// different plates), or the active plate when it's on none.
    func placementPlate(objectID: String, instanceID: String?) -> StudioPlate {
        guard let instanceID else { return activePlate }
        return plateLayout.placementPlate(objectID: objectID, instanceID: instanceID) ?? activePlate
    }

    /// That plate's printable volume in world coordinates, knowing where the
    /// other plates are (an instance moved wholly onto one isn't off the plate).
    func placementBed(objectID: String, instanceID: String?) -> StudioPlacementBed {
        let plate = placementPlate(objectID: objectID, instanceID: instanceID)
        return StudioPlacementBed(settings: effectiveSettings, origin: plate.origin, fallbackSize: plate.size,
                                  otherOrigins: plateLayout.plates.filter { $0.index != plate.index }.map(\.origin))
    }

    /// The same selected-object routing evidence used by the visible nozzle
    /// boundaries. Paint/automatic/unknown routing stays conservative.
    func placementExtruders(for object: StudioObject) -> Set<Int> {
        let count = max(selection.nozzleConfiguration.count,
            StudioToolReachability.Profile(settings: effectiveSettings)?.areas.count ?? 1)
        // A transform can move this instance onto another plate whose saved
        // route is not exposed here. Keep every nozzle in the advisory check.
        if plateLayout.plates.count > 1 || profileMappingIssue != nil || hasPendingOwnSettings || settingsDraft?.hasChanges == true { return Set(0..<count) }
        let usage = StudioToolReachability.Usage.resolve(materials: toolReachMaterials(for: [object]),
            filamentMap: selection.filamentMap, toolCount: count, automatic: selection.filamentMapMode.isAutomatic)
        if case .known(let tools) = usage { return tools }
        return Set(0..<count)
    }

    /// One placement edit as a single engine transform of that instance.
    /// True when the engine applied it (independent of `error`, which can
    /// also carry a standing profile-mapping notice after a success).
    func applyPlacement(_ plan: StudioPlacementPlan, objectID: String, instanceID: String) async -> Bool {
        await transform(StudioViewportTransform(objectID: objectID, instanceID: instanceID, offset: plan.pose.offsetArray,
                                                rotation: plan.pose.rotationArray, scale: plan.pose.scaleArray))
    }
}

/// The panel's field texts for a pose, with the exact values behind them so
/// an untouched field never re-applies a rounded number. Positions are shown
/// relative to the object's plate (`origin` is that plate's world origin).
private struct StudioPlacementFieldValues {
    var offset: [String]
    var rotation: [String]
    var scale: [String]
    var exact: [String: Double] = [:]

    init(pose: StudioPlacementPose, origin: SIMD2<Double>) {
        let angles = StudioPlacementMath.eulerDegrees(pose.rotationMatrix)
        let percent = pose.scale * 100
        let position = pose.offset - SIMD3(origin.x, origin.y, 0)
        offset = []; rotation = []; scale = []
        for axis in 0..<3 {
            offset.append(StudioPlacementFormat.text(position[axis])); exact["offset.\(axis)"] = position[axis]
            rotation.append(StudioPlacementFormat.text(angles[axis])); exact["rotation.\(axis)"] = angles[axis]
            scale.append(StudioPlacementFormat.text(percent[axis])); exact["scale.\(axis)"] = percent[axis]
        }
    }
}

struct StudioTransformSheet: View {
    @ObservedObject var model: StudioModel
    let object: StudioObject
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var offset: [String]
    @State private var rotation: [String]
    @State private var scale: [String]
    @State private var translate = ["0", "0", "0"]
    @State private var originalOffset: [String]
    @State private var originalRotation: [String]
    @State private var originalScale: [String]
    @State private var exact: [String: Double]
    /// The uniform-scale lock's proportions (percent, object axes).
    @State private var ratios: SIMD3<Double>
    /// "Reset current rotation to the value when open the rotation tool."
    @State private var openingRotation: SIMD3<Double>
    /// World origin of the plate the Position fields are relative to.
    @State private var fieldOrigin: SIMD2<Double>
    @State private var uniform = true
    @State private var scaleFocused = false
    @State private var sizes = ["", "", ""]
    @State private var sizeFocus: Int?
    @State private var tool: StudioTransformTool
    @State private var frame: StudioPlacementFrame = .world
    @State private var confirmsDiscard = false
    @State private var analysis: StudioPlacementAnalysis?
    @State private var measuring = true

    private static let untranslated = ["0", "0", "0"]

    private let editingInstanceID: String?

    init(model: StudioModel, object: StudioObject, startingTool: StudioTransformTool) {
        self.model = model; self.object = object
        editingInstanceID = model.editingInstance(for: object)?.id
        let pose = StudioPlacementPose(instance: model.editingInstance(for: object))
        let origin = model.placementPlate(objectID: object.id, instanceID: model.editingInstance(for: object)?.id).origin
        let fields = StudioPlacementFieldValues(pose: pose, origin: origin)
        _fieldOrigin = State(initialValue: origin)
        _offset = State(initialValue: fields.offset); _originalOffset = State(initialValue: fields.offset)
        _rotation = State(initialValue: fields.rotation); _originalRotation = State(initialValue: fields.rotation)
        _scale = State(initialValue: fields.scale); _originalScale = State(initialValue: fields.scale)
        _exact = State(initialValue: fields.exact)
        _ratios = State(initialValue: pose.scale * 100)
        _openingRotation = State(initialValue: StudioPlacementMath.eulerDegrees(pose.rotationMatrix))
        _tool = State(initialValue: startingTool)
    }

    // MARK: Live state

    private var liveObject: StudioObject { model.objects.first { $0.id == object.id } ?? object }
    private var liveInstance: StudioInstance? { liveObject.instances.first { $0.id == editingInstanceID } }
    private var livePose: StudioPlacementPose { StudioPlacementPose(instance: liveInstance) }
    private var extruders: Set<Int> { model.placementExtruders(for: liveObject) }
    private var instanceID: String? { liveInstance?.id }
    private var plate: StudioPlate { model.placementPlate(objectID: object.id, instanceID: instanceID) }
    private var placement: StudioPlacementContext {
        StudioPlacementContext(pose: livePose, geometry: analysis?.geometry,
                               bed: model.placementBed(objectID: object.id, instanceID: instanceID), extruders: extruders,
                               reportedBounds: liveInstance?.reportedPlacementBox)
    }

    private func values(_ group: String, _ texts: [String]) -> SIMD3<Double>? {
        var result = SIMD3<Double>.zero
        for axis in 0..<3 {
            if let value = exact["\(group).\(axis)"], StudioPlacementFormat.text(value) == texts[axis] { result[axis] = value }
            else if let value = StudioPlacementFormat.number(texts[axis]) { result[axis] = value }
            else { return nil }
        }
        return result
    }

    private var draft: StudioPlacementDraftValues? {
        guard let position = values("offset", offset), let angles = values("rotation", rotation),
              let percent = values("scale", scale), let shift = values("translate", translate) else { return nil }
        let limit = StudioPlacementLimits.maximumValue
        guard (0..<3).allSatisfy({ abs(position[$0]) <= limit && abs(shift[$0]) <= limit }),
              StudioPlacementMath.isValidScale(percent: percent, unscaledSize: analysis?.geometry.unscaledLocalSize) else { return nil }
        // Fields are plate-relative; the engine works in world coordinates.
        return StudioPlacementDraftValues(offset: position + SIMD3(fieldOrigin.x, fieldOrigin.y, 0),
                                          offsetEdited: (0..<3).map { offset[$0] != originalOffset[$0] },
                                          rotation: angles, scale: percent / 100, translate: shift)
    }
    private var valid: Bool { draft != nil }
    private var hasChanges: Bool {
        offset != originalOffset || rotation != originalRotation || scale != originalScale || translate != Self.untranslated
    }

    /// Placement buttons start from what the fields show: typed values are
    /// folded into the same single transform. Nil while a field is invalid.
    private func actionBase(_ context: StudioPlacementContext) -> StudioPlacementContext? {
        guard hasChanges else { return context }
        guard let draft else { return nil }
        return context.applying(draft).map { context.with(pose: $0.pose) }
    }

    /// Which object axis each X/Y/Z field edits: itself in Object coordinates,
    /// the matching axis in World coordinates when every turn is a multiple of
    /// 90°, nil when the object is tilted (World scaling is uniform then).
    private var fieldAxes: [Int]? {
        guard frame == .world else { return [0, 1, 2] }
        let angles = values("rotation", rotation) ?? livePose.rotation
        return StudioPlacementMath.axisPermutation(StudioPlacementMath.rotationMatrix(degrees: angles))
    }
    private var locked: Bool { uniform || fieldAxes == nil }
    private var ratiosEqual: Bool { abs(ratios.x - ratios.y) < 1e-9 && abs(ratios.x - ratios.z) < 1e-9 }

    // MARK: Body

    var body: some View {
        let context = placement
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: StudioSpace.x20) {
                    header(context)
                    // The app's light-pill segments (UX #21): they grow with the text size.
                    StudioSegmented("Transform", selection: $tool,
                                    options: StudioTransformTool.allCases.map { (value: $0, label: $0.rawValue) },
                                    identifierPrefix: "transform.tool")
                        .accessibilityIdentifier("transform.tool")
                    if tool != .layOnFace {
                        StudioSegmented("Coordinates", selection: $frame,
                                        options: StudioPlacementFrame.allCases.map { (value: $0, label: $0.rawValue) },
                                        identifierPrefix: "placement.frame")
                            .accessibilityIdentifier("placement.frame")
                    }
                    switch tool {
                    case .move: moveSection(context)
                    case .rotate: rotateSection(context)
                    case .scale: scaleSection(context)
                    case .layOnFace: flattenSection(context)
                    }
                    notes(context)
                }.padding(StudioSpace.x20).disabled(model.busy)
            }
            // The app's sheet look (fix 8): surface ground, 15 pt body.
            .studioFormSheet()
            .navigationTitle("Position & size").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if hasChanges { confirmsDiscard = true } else { dismiss() } }
                        .disabled(model.busy).keyboardShortcut(.escape, modifiers: [])
                }
                ToolbarItem(placement: .confirmationAction) {
                    // The sheet's one primary: a green capsule, not weighted like Cancel.
                    Button("Apply") {
                        guard hasChanges, let draft else { return }
                        commit(placement.applying(draft), dismissAfter: true)
                    }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .disabled(!hasChanges || !valid || model.busy || liveObject.instances.isEmpty || context.blocked != nil)
                        .accessibilityIdentifier("transform.apply")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .toolbarBackground(StudioColor.surface, for: .navigationBar)
            .onChange(of: scale) { _, _ in
                if !uniform, let percent = values("scale", scale) { ratios = percent }
                refreshSizes()
            }
            .onChange(of: rotation) { _, _ in refreshSizes() }
            .onChange(of: frame) { _, _ in refreshSizes() }
            .onChange(of: uniform) { _, on in if on, let percent = values("scale", scale) { ratios = percent } }
            .onChange(of: livePose) { _, _ in if !hasChanges { rebaseline() } }
            .onChange(of: plate.origin) { _, _ in if !hasChanges { rebaseline() } }
            .task(id: analysisKey) { await measure() }
            .onAppear { refreshSizes() }
        }
        .interactiveDismissDisabled(model.busy || hasChanges)
        .alert("Discard transform changes?", isPresented: $confirmsDiscard) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
    }

    private func header(_ context: StudioPlacementContext) -> some View {
        let size = context.box?.size ?? SIMD3<Double>((0..<3).map { liveObject.dimensions.indices.contains($0) ? liveObject.dimensions[$0] : 0 })
        return VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Label(liveObject.name, systemImage: "cube").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
            Text((0..<3).map { size[$0].formatted(.number.precision(.fractionLength(0...1))) }.joined(separator: " × ") + " mm")
                .studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textTertiary)
        }
    }

    // Accessibility text needs one axis pair or placement action per row.
    // Keep the existing compact arrangement for standard text sizes.
    private var placementActionLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: StudioSpace.x12))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x12))
    }

    private var quarterTurnLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x16))
            : AnyLayout(HStackLayout(spacing: StudioSpace.x16))
    }

    private func placementActionLabel(_ title: String, systemImage: String, identifier: String) -> some View {
        Label {
            // Override the capsule's one-line default only for these full-width
            // accessibility actions, so their distinguishing words remain visible.
            Text(title)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                .accessibilityIdentifier(identifier + ".title")
        } icon: {
            Image(systemName: systemImage)
        }
    }

    // MARK: Move

    @ViewBuilder private func moveSection(_ context: StudioPlacementContext) -> some View {
        if frame == .world {
            StudioNumberRow(title: "Position", unit: "mm on \(plate.displayName)", values: $offset)
        } else {
            StudioNumberRow(title: "Translate (relative)", unit: "mm", values: $translate,
                            identifierPrefix: "placement.translate", allowsNegative: true)
        }
        placementActionLayout {
            placementButton("Drop to bed", systemImage: "arrow.down.to.line", identifier: "placement.dropToBed",
                            context) { $0.droppedToBed() }
            placementButton("Center on plate", systemImage: "scope", identifier: "placement.center",
                            context) { $0.centered() }
        }
        Text(frame == .world
             ? "X and Y are measured from \(plate.displayName)'s origin. Objects can't float: a higher Z settles back onto the plate, a lower Z sinks the object into it, as in Bambu Studio."
             : "Moves the object along its own axes by the typed distances.")
            .studioFont(.caption).foregroundStyle(StudioColor.textTertiary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Rotate

    @ViewBuilder private func rotateSection(_ context: StudioPlacementContext) -> some View {
        StudioNumberRow(title: "Rotation", unit: "degrees", values: $rotation)
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Text("Quarter turns about the \(frame.shortTitle.lowercased()) axes").studioFont(.sectionHeader)
                .foregroundStyle(StudioColor.textSecondary)
            quarterTurnLayout {
                ForEach(0..<3, id: \.self) { axis in
                    HStack(spacing: StudioSpace.x8) {
                        Text(["X", "Y", "Z"][axis]).studioFont(.caption, weight: .semibold).foregroundStyle(StudioColor.textTertiary)
                        turnButton(axis: axis, degrees: -90, context)
                        turnButton(axis: axis, degrees: 90, context)
                    }
                }
            }
        }
        placementActionLayout {
            placementButton("Reset to zero", systemImage: "arrow.counterclockwise", identifier: "placement.rotation.reset",
                            context) { $0.rotationReset() }
            placementButton("Back to opening rotation", systemImage: "clock.arrow.circlepath",
                            identifier: "placement.rotation.revert", context) { base in
                base.rotationReset(to: openingRotation)
            }
        }
        Text("Turns keep the object's center in place and an object that was on the plate stays on it.")
            .studioFont(.caption).foregroundStyle(StudioColor.textTertiary).fixedSize(horizontal: false, vertical: true)
    }

    private func turnButton(axis: Int, degrees: Double, _ context: StudioPlacementContext) -> some View {
        let name = ["x", "y", "z"][axis]
        let available = actionBase(context)?.rotated(axis: axis, degrees: degrees, frame: frame) != nil
        return Button {
            commit(actionBase(placement)?.rotated(axis: axis, degrees: degrees, frame: frame))
        } label: {
            // Each signed turn remains one readable label at every text size.
            Text(degrees < 0 ? "−90°" : "+90°")
                .studioFont(.rowLabel, weight: .semibold, monospacedDigits: true)
                .lineLimit(1)
                .fixedSize()
                .accessibilityIdentifier("placement.rotate.\(name).\(degrees < 0 ? "minus90" : "plus90").title")
                .foregroundStyle(available && !model.busy ? StudioColor.textPrimary : StudioColor.textDisabled)
                .padding(.horizontal, StudioSpace.x12)
                .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                .contentShape(Capsule())
        }
        .buttonStyle(StudioPressStyle(fill: .control, capsule: true))
        .disabled(!available || model.busy)
        .accessibilityLabel("Rotate \(degrees < 0 ? "minus" : "plus") 90 degrees about \(name.uppercased())")
        .accessibilityIdentifier("placement.rotate.\(name).\(degrees < 0 ? "minus90" : "plus90")")
    }

    // MARK: Scale

    @ViewBuilder private func scaleSection(_ context: StudioPlacementContext) -> some View {
        let axes = fieldAxes
        Toggle("Uniform scale", isOn: $uniform).tint(StudioColor.accent).frame(minHeight: StudioSize.minimumTarget)
            .disabled(axes == nil).accessibilityIdentifier("placement.uniform")
        if axes == nil {
            Text("Tilted: World scales evenly. Use Object to scale one axis.")
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
        if locked && ratiosEqual {
            VStack(alignment: .leading, spacing: StudioSpace.x12) {
                Text("Scale").studioFont(.sectionHeader).foregroundStyle(StudioColor.textSecondary)
                HStack {
                    StudioNumericField(text: Binding(get: { scale[0] }, set: { scaleEdited(axis: 0, text: $0) }),
                                       title: "Uniform scale, percent",
                                       identifier: "transform.scale.uniform", isFocused: $scaleFocused)
                        .frame(minHeight: StudioSize.minimumTarget)
                    Text("%").foregroundStyle(StudioColor.textTertiary)
                }
                .padding(.horizontal, StudioSpace.x16).frame(minHeight: StudioSize.settingRow)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
            }
        } else if let axes {
            StudioNumberRow(title: "Scale", unit: "%", values: scaleBinding(axes))
        } else {
            LabeledContent("Scale (object axes)") {
                Text(scale.joined(separator: " × ") + " %").studioFont(.value).foregroundStyle(StudioColor.textValue)
            }
        }
        StudioNumberRow(title: "Size", unit: "mm", values: sizeBinding, identifierPrefix: "placement.size",
                        allowsNegative: false, focus: $sizeFocus)
            .disabled(analysis == nil)
        placementActionLayout {
            placementButton("Reset scale", systemImage: "arrow.uturn.backward", identifier: "placement.scale.reset",
                            context) { $0.scaleReset() }
            placementButton("Scale to fit plate", systemImage: "arrow.up.backward.and.arrow.down.forward",
                            identifier: "placement.fitToPlate", context) { $0.fittedToPlate() }
        }
        Text(frame == .world ? "Size is the object's extent along the plate's axes." : "Size is the object's extent along its own axes.")
            .studioFont(.caption).foregroundStyle(StudioColor.textTertiary).fixedSize(horizontal: false, vertical: true)
    }

    private func scaleBinding(_ axes: [Int]) -> Binding<[String]> {
        Binding(get: { axes.map { scale[$0] } }, set: { values in
            for field in 0..<3 where values[field] != scale[axes[field]] { scaleEdited(axis: axes[field], text: values[field]) }
        })
    }

    /// A typed percent; with the lock on the other axes keep their proportions.
    private func scaleEdited(axis: Int, text: String) {
        scale[axis] = text
        exact["scale.\(axis)"] = nil
        guard locked, let value = StudioPlacementFormat.number(text),
              let proportional = StudioPlacementMath.proportional(ratios: ratios, axis: axis, value: value) else { return }
        for other in 0..<3 where other != axis { setScale(axis: other, percent: proportional[other]) }
    }

    private func setScale(axis: Int, percent: Double) {
        scale[axis] = StudioPlacementFormat.text(percent)
        exact["scale.\(axis)"] = percent
    }

    private var sizeBinding: Binding<[String]> {
        Binding(get: { sizes }, set: { values in
            for axis in 0..<3 where values[axis] != sizes[axis] {
                sizes[axis] = values[axis]
                sizeEdited(axis: axis, text: values[axis])
            }
        })
    }

    /// Size in mm along a field's axis at the given percent scale.
    private func displayedSizes(percent: SIMD3<Double>?) -> SIMD3<Double>? {
        guard let geometry = analysis?.geometry, let percent else { return nil }
        switch frame {
        case .object:
            return geometry.unscaledLocalSize.map { $0 * percent / 100 }
        case .world:
            var pose = livePose
            pose.rotation = values("rotation", rotation) ?? pose.rotation
            pose.scale = percent / 100
            return geometry.worldBox(for: pose)?.size
        }
    }

    /// A typed size becomes scale (GizmoObjectManipulation::change_size_value).
    private func sizeEdited(axis: Int, text: String) {
        guard let value = StudioPlacementFormat.number(text), value > 0 else { return }
        if locked {
            guard let base = displayedSizes(percent: ratios), base[axis] > 0 else { return }
            let percent = ratios * (value / base[axis])
            for other in 0..<3 { setScale(axis: other, percent: percent[other]) }
        } else if let axes = fieldAxes, let unscaled = analysis?.geometry.unscaledLocalSize,
                  let percent = StudioPlacementMath.percent(size: value, unscaled: unscaled[axes[axis]]) {
            setScale(axis: axes[axis], percent: percent)
        }
    }

    private func refreshSizes() {
        let size = displayedSizes(percent: values("scale", scale))
        for axis in 0..<3 where sizeFocus != axis {
            let text = size.map { StudioPlacementFormat.text($0[axis]) } ?? ""
            if sizes[axis] != text { sizes[axis] = text }
        }
    }

    // MARK: Lay on face

    @ViewBuilder private func flattenSection(_ context: StudioPlacementContext) -> some View {
        let base = actionBase(context)
        let faces = currentFaces
        let resting = base?.restingFace(in: faces)
        Text("Largest face first.")
            .studioFont(.body).foregroundStyle(StudioColor.textPrimary).fixedSize(horizontal: false, vertical: true)
        flattenStatus(faces: faces, resting: resting)
        HStack(spacing: StudioSpace.x12) {
            // Placement buttons apply at once; Apply stays the sheet's one primary.
            Button {
                commit(actionBase(placement)?.laidOnFace(faces[0]))
            } label: {
                Label("Lay on largest face", systemImage: "square.bottomthird.inset.filled")
            }
            .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: true))
            .disabled(base == nil || context.blocked != nil || faces.isEmpty || resting == 0 || model.busy)
            .accessibilityIdentifier("placement.flatten.largest")
            Button {
                let next = ((resting ?? -1) + 1) % faces.count
                commit(actionBase(placement)?.laidOnFace(faces[next]))
            } label: {
                Label("Next face", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
            }
            .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: true))
            .disabled(base == nil || context.blocked != nil || faces.isEmpty || (faces.count == 1 && resting == 0) || model.busy)
            .accessibilityIdentifier("placement.flatten.next")
        }
    }

    @ViewBuilder private func flattenStatus(faces: [StudioPlacementFace], resting: Int?) -> some View {
        let measured = analysis.map { $0.facesAreCurrent(for: livePose) } ?? false
        if let analysis, !analysis.hullAvailable {
            Label("This object is flat, so it has no faces to lay on.", systemImage: "exclamationmark.triangle")
                .studioFont(.caption).foregroundStyle(StudioColor.warning)
                .accessibilityIdentifier("placement.flatten.warning")
        } else if let analysis, measured, analysis.faces.isEmpty {
            Label(StudioPlacementFlatten.tooSmallWarning, systemImage: "exclamationmark.triangle")
                .studioFont(.caption).foregroundStyle(StudioColor.warning)
                .accessibilityIdentifier("placement.flatten.warning")
        } else if faces.isEmpty {
            HStack(spacing: StudioSpace.x8) {
                if measuring || !measured { ProgressView().controlSize(.small) }
                Text(measuring || !measured ? "Measuring the object…" : "Apply the typed scale to find its faces.")
            }
            .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            .accessibilityElement(children: .combine).accessibilityIdentifier("placement.flatten.status")
        } else {
            let count = "\(faces.count) candidate face\(faces.count == 1 ? "" : "s")"
            let detail = resting.map { index in
                " · resting on face \(index + 1), " + faces[index].area.formatted(.number.precision(.fractionLength(0...1))) + " mm²"
            } ?? " · not resting on one of them"
            Text(count + detail)
                .studioFont(.caption, monospacedDigits: true).foregroundStyle(StudioColor.textTertiary)
                .accessibilityIdentifier("placement.flatten.status")
        }
    }

    /// Candidates measured at the scale that will be in effect.
    private var currentFaces: [StudioPlacementFace] {
        guard let analysis else { return [] }
        var pose = livePose
        if let percent = values("scale", scale) { pose.scale = percent / 100 }
        return analysis.facesAreCurrent(for: pose) ? analysis.faces : []
    }

    // MARK: Shared

    @ViewBuilder private func notes(_ context: StudioPlacementContext) -> some View {
        if let block = context.blocked {
            Label(block == .unmeasured && !measuring
                  ? "Still loading. Placement is off."
                  : block.message, systemImage: block == .mirrored ? "arrow.left.and.right.righttriangle.left.righttriangle.right" : "hourglass")
                .studioFont(.caption).foregroundStyle(block == .mirrored ? StudioColor.warning : StudioColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("placement.blocked")
        }
        ForEach(context.issues, id: \.self) { issue in
            Label(issue.message, systemImage: "exclamationmark.triangle.fill")
                .studioFont(.caption).foregroundStyle(StudioColor.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("placement.warning")
        }
        if liveObject.instances.count > 1 {
            Text("Changes apply to the first instance.")
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("placement.liveNote")
        }
        if !valid {
            Label("Enter valid numbers. Positions and sizes go up to 9,999.99 mm; scale must be greater than 0% and no more than 100,000%.",
                  systemImage: "exclamationmark.circle")
                .studioFont(.caption).foregroundStyle(StudioColor.warning).accessibilityIdentifier("transform.validation")
        }
        if let error = model.error {
            Label(error, systemImage: "exclamationmark.triangle").studioFont(.footnote).foregroundStyle(StudioColor.warning)
        }
    }

    private func placementButton(_ title: String, systemImage: String, identifier: String, _ context: StudioPlacementContext,
                                 action: @escaping (StudioPlacementContext) -> StudioPlacementPlan?) -> some View {
        let available = actionBase(context).flatMap(action) != nil
        return Button {
            commit(actionBase(placement).flatMap(action))
        } label: {
            placementActionLabel(title, systemImage: systemImage, identifier: identifier)
        }
        .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: true))
        .disabled(!available || model.busy || liveObject.instances.isEmpty)
        .accessibilityIdentifier(identifier)
    }

    /// One engine transform, applied at once like desktop (Undo takes it
    /// back). A result Bambu would warn about (off the plate, over its edge,
    /// too tall, in a single-nozzle strip) keeps the sheet open so the
    /// warnings below the fields explain it.
    private func commit(_ plan: StudioPlacementPlan?, dismissAfter: Bool = false) {
        guard let plan, !model.busy, let instanceID else { return }
        let dismissAfter = dismissAfter && plan.newIssues.isEmpty
        let objectID = object.id
        Task {
            // Success is the engine's answer, not `model.error`, which can hold
            // a standing profile-mapping notice after a successful edit.
            guard await model.applyPlacement(plan, objectID: objectID, instanceID: instanceID) else { return }
            if dismissAfter { dismiss() } else { rebaseline() }
        }
    }

    /// Fields follow the object after a placement button or an outside edit.
    private func rebaseline() {
        let pose = livePose
        let origin = plate.origin
        let fields = StudioPlacementFieldValues(pose: pose, origin: origin)
        fieldOrigin = origin
        offset = fields.offset; rotation = fields.rotation; scale = fields.scale; translate = Self.untranslated
        originalOffset = fields.offset; originalRotation = fields.rotation; originalScale = fields.scale
        exact = fields.exact
        ratios = pose.scale * 100
        refreshSizes()
    }

    // MARK: Measuring (off the main actor)

    private var analysisKey: String {
        guard let instance = liveInstance else { return "" }
        let meshes = model.meshes.filter { $0.objectID == object.id && $0.instanceID == instance.id && $0.volumeType == 0 }
        let pose = livePose
        return meshes.map(\.id).joined(separator: "|") + "@\(pose.offsetArray)\(pose.rotationArray)\(pose.scaleArray)"
    }

    private func measure() async {
        let key = analysisKey
        guard let instance = liveInstance else { analysis = nil; measuring = false; return }
        guard analysis?.key != key else { measuring = false; return }
        let buffers = StudioPlacementGeometry.buffers(meshes: model.meshes, objectID: object.id, instanceID: instance.id)
        guard !buffers.isEmpty else { analysis = nil; measuring = false; return }
        let pose = livePose, sampled = model.displayMeshSampled
        measuring = true
        let result = await Task.detached(priority: .userInitiated) {
            StudioPlacementAnalysis.compute(key: key, buffers: buffers, pose: pose, sampled: sampled)
        }.value
        guard !Task.isCancelled else { return }
        analysis = result
        measuring = false
        refreshSizes()
    }
}

struct StudioNumberRow: View {
    let title: String
    let unit: String
    @Binding var values: [String]
    var identifierPrefix: String?
    var allowsNegative: Bool
    /// Shared focus when the owner needs to know which axis is being typed.
    var focus: Binding<Int?>?
    @State private var focusedIndex: Int?

    init(title: String, unit: String, values: Binding<[String]>, identifierPrefix: String? = nil,
         allowsNegative: Bool? = nil, focus: Binding<Int?>? = nil) {
        self.title = title; self.unit = unit; _values = values
        self.identifierPrefix = identifierPrefix
        self.allowsNegative = allowsNegative ?? (title != "Scale")
        self.focus = focus
    }

    private var prefix: String { identifierPrefix ?? "transform." + title.lowercased() }

    private func isFocused(_ index: Int) -> Binding<Bool> {
        Binding(get: { (focus?.wrappedValue ?? focusedIndex) == index }, set: { focused in
            if let focus {
                if focused { focus.wrappedValue = index } else if focus.wrappedValue == index { focus.wrappedValue = nil }
            } else {
                if focused { focusedIndex = index } else if focusedIndex == index { focusedIndex = nil }
            }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            HStack {
                Text(title).studioFont(.sectionHeader).foregroundStyle(StudioColor.textSecondary)
                Spacer()
                Text(unit).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            }
            HStack(spacing: StudioSpace.x12) {
                ForEach(0..<3) { index in
                    HStack(spacing: StudioSpace.x8) {
                        Text(["X", "Y", "Z"][index]).studioFont(.caption, weight: .semibold)
                            .foregroundStyle(StudioColor.textTertiary)
                        StudioNumericField(text: $values[index], title: "\(title), \(["X", "Y", "Z"][index]), \(unit)",
                                           identifier: prefix + "." + ["x", "y", "z"][index],
                                           allowsNegative: allowsNegative,
                                           isFocused: isFocused(index))
                            .frame(minHeight: StudioSize.minimumTarget)
                    }
                    .padding(.horizontal, StudioSpace.x12)
                    .frame(minHeight: StudioSize.settingRow)
                    .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                }
            }
        }
    }
}
