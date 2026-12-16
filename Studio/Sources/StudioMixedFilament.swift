import SwiftUI

/// A project filament that is a mix of two or three of the project's own
/// filaments (Bambu Studio 2.9.1 "Mixed Filament"). The slicer prints its
/// regions by alternating the components in thin sublayers, in the given
/// shares, or as a gradient from one to the other over the height.
struct StudioMixedFilament: Equatable {
    /// 1-based numbers of the component filaments, in order.
    var components: [Int]
    /// Percent per component; they add up to 100.
    var shares: [Int]
    /// Two components only: the mix changes over the height.
    var gradient = false
    /// Gradient direction: false = starts mostly as the first and ends mostly as the second.
    var reversed = false
    /// Gradient per part of an object instead of over the whole object.
    var perPart = false

    /// Desktop MixedFilamentDialog: MAX_COMPONENTS, MIN_COMPONENT_RATIO.
    static let maximumComponents = 3
    static let minimumShare = 10

    /// "1 + 2 · 70/30", or "1 → 2" for a gradient.
    var title: String {
        if gradient, components.count == 2 {
            let order = reversed ? components.reversed() : components
            return order.map(String.init).joined(separator: " → ")
        }
        return components.map(String.init).joined(separator: " + ") + " · " + shares.map(String.init).joined(separator: "/")
    }

    /// The same without spaces around "+", for the narrow cell of the filament list: "1+2 · 70/30".
    var compactTitle: String {
        gradient && components.count == 2 ? title
            : components.map(String.init).joined(separator: "+") + " · " + shares.map(String.init).joined(separator: "/")
    }

    /// An even mix of the first two filaments: where a new one starts.
    static func initial(physicalCount: Int) -> StudioMixedFilament? {
        physicalCount >= 2 ? StudioMixedFilament(components: [1, 2], shares: [50, 50]) : nil
    }
}

/// How a project's mixes are read from and written to its settings (the
/// engine's own keys: `filament_is_mixed`, `filament_mixed_components`,
/// `filament_mixed_sublayer_ratios`, `filament_mixed_gradient*`).
enum StudioMixedFilaments {
    static let keys = ["filament_is_mixed", "filament_mixed_components", "filament_mixed_sublayer_ratios",
                       "filament_mixed_gradient", "filament_mixed_gradient_range", "filament_mixed_gradient_curve",
                       "filament_mixed_gradient_per_part"]

    private static func flags(_ text: String?, count: Int) -> [Bool] {
        var values = (text ?? "").split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }.map { $0 == "1" || $0.lowercased() == "true" }
        values = Array(values.prefix(count)); values += Array(repeating: false, count: count - values.count)
        return values
    }
    private static func strings(_ text: String?, count: Int) -> [String] {
        var values = text.flatMap(StudioSettingStringVectorCodec.decode) ?? []
        values = Array(values.prefix(count)); values += Array(repeating: "", count: count - values.count)
        return values
    }

    /// The mixes of a project, by 0-based filament slot. A slot whose definition
    /// can't be read (no components) is still a mix: it shows as one that needs fixing.
    static func parse(_ settings: [String: String], count: Int) -> [Int: StudioMixedFilament] {
        guard count > 0 else { return [:] }
        let mixed = flags(settings["filament_is_mixed"], count: count)
        guard mixed.contains(true) else { return [:] }
        let components = strings(settings["filament_mixed_components"], count: count)
        let ratios = strings(settings["filament_mixed_sublayer_ratios"], count: count)
        let gradient = flags(settings["filament_mixed_gradient"], count: count)
        let ranges = strings(settings["filament_mixed_gradient_range"], count: count)
        let perPart = flags(settings["filament_mixed_gradient_per_part"], count: count)
        var result: [Int: StudioMixedFilament] = [:]
        for slot in 0..<count where mixed[slot] {
            let parts = components[slot].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            var shares = ratios[slot].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                .map { Int(($0 * 100).rounded()) }
            if shares.count != parts.count || shares.contains(where: { $0 <= 0 }) { shares = even(parts.count) }
            else { shares = normalized(shares) }
            var mix = StudioMixedFilament(components: parts, shares: shares)
            mix.gradient = gradient[slot] && parts.count == 2
            if mix.gradient {
                // Desktop read_mixed_filament_slot: the range is the first component's share at the bottom and at the top.
                let ends = ranges[slot].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                mix.reversed = ends.count == 2 && ends[0] <= ends[1]
                mix.perPart = perPart[slot]
            }
            result[slot] = mix
        }
        return result
    }

    static func even(_ count: Int) -> [Int] {
        guard count > 0 else { return [] }
        var shares = Array(repeating: 100 / count, count: count)
        shares[0] += 100 - shares.reduce(0, +)
        return shares
    }

    /// Whole percents that add up to exactly 100 (the first takes the rounding).
    static func normalized(_ shares: [Int]) -> [Int] {
        let total = shares.reduce(0, +)
        guard total > 0, !shares.isEmpty else { return even(shares.count) }
        var result = shares.map { Int((Double($0) * 100 / Double(total)).rounded()) }
        result[0] += 100 - result.reduce(0, +)
        return result
    }

    /// One share set to a value; the others give or take the difference in their own
    /// proportion. Every share stays between the minimum and what the others leave.
    static func setting(_ shares: [Int], at index: Int, to value: Int) -> [Int] {
        let count = shares.count
        guard count >= 2, shares.indices.contains(index) else { return shares }
        let minimum = StudioMixedFilament.minimumShare
        let chosen = min(max(value, minimum), 100 - (count - 1) * minimum)
        var result = shares
        result[index] = chosen
        let others = shares.indices.filter { $0 != index }
        let left = 100 - chosen
        let weight = others.map { max(shares[$0], 1) }.reduce(0, +)
        var given = 0
        for (position, other) in others.enumerated() {
            if position == others.count - 1 { result[other] = left - given; break }
            let part = max(minimum, Int((Double(left) * Double(max(shares[other], 1)) / Double(weight)).rounded()))
            result[other] = min(part, left - given - (others.count - position - 1) * minimum)
            given += result[other]
        }
        if let last = others.last, result[last] < minimum, let donor = others.dropLast().max(by: { result[$0] < result[$1] }) {
            let need = minimum - result[last]
            result[donor] -= need; result[last] = minimum
        }
        return result
    }

    /// What stops a mix from being used, in plain words; nil when it is fine.
    /// `types`: the material type of every project filament; `mixedSlots`: the slots that are mixes.
    static func issue(_ mix: StudioMixedFilament, types: [String], mixedSlots: Set<Int>) -> String? {
        let count = mix.components.count
        guard (2...StudioMixedFilament.maximumComponents).contains(count) else { return "Choose two or three filaments to mix." }
        guard Set(mix.components).count == count else { return "Choose a different filament for each part of the mix." }
        guard mix.components.allSatisfy({ types.indices.contains($0 - 1) && !mixedSlots.contains($0 - 1) }) else {
            return "Choose project filaments that are not mixes themselves."
        }
        let materials = Set(mix.components.map { types[$0 - 1].trimmingCharacters(in: .whitespaces).uppercased() })
        guard materials.count == 1 else { return "Only filaments of the same material can be mixed." }
        guard mix.shares.count == count, mix.shares.reduce(0, +) == 100,
              mix.shares.allSatisfy({ $0 >= StudioMixedFilament.minimumShare }) else {
            return "Each filament needs at least \(StudioMixedFilament.minimumShare)% of the mix."
        }
        if mix.gradient && count != 2 { return "A gradient needs exactly two filaments." }
        return nil
    }

    /// The settings after `mix` is written into `slot` (0-based) of a project with `count`
    /// filament slots, every other slot kept exactly as `current` has it. Desktop's
    /// add_mixed_filament / edit_mixed_filament (Plater.cpp) touch only that slot too:
    /// a mix made in Bambu Studio keeps its custom gradient curve, range and ratios when
    /// another mix is edited here. `previous`: the mix in that slot before (nil when added);
    /// its custom curve is kept while the mix stays the same two-filament gradient in the
    /// same direction, and dropped otherwise (the curve would override the new direction).
    static func writing(_ mix: StudioMixedFilament, at slot: Int, count: Int, into current: [String: String],
                        previous: StudioMixedFilament?) -> [String: String] {
        guard (0..<count).contains(slot) else { return [:] }
        // Flags are bare comma lists ("1,0"); the untouched entries keep their own text.
        func flags(_ key: String, _ value: Bool) -> String {
            var values = (current[key] ?? "").split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if values == [""] { values = [] }
            values = Array(values.prefix(count)).map { $0.isEmpty ? "0" : $0 }
            values += Array(repeating: "0", count: count - values.count)
            values[slot] = value ? "1" : "0"
            return values.joined(separator: ",")
        }
        func strings(_ key: String, _ value: String) -> String {
            var values = current[key].flatMap(StudioSettingStringVectorCodec.decode) ?? []
            values = Array(values.prefix(count)); values += Array(repeating: "", count: count - values.count)
            values[slot] = value
            return StudioSettingStringVectorCodec.encodeForEditor(values)
        }
        let gradient = mix.gradient && mix.components.count == 2
        let oldCurve = entry(of: current["filament_mixed_gradient_curve"], at: slot)
        let keepsCurve = gradient && previous.map { $0.gradient && $0.components == mix.components && $0.reversed == mix.reversed } == true
        let ratios = normalized(mix.shares).map { String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), Double($0) / 100) }
        return ["filament_is_mixed": flags("filament_is_mixed", true),
                "filament_mixed_components": strings("filament_mixed_components", mix.components.map(String.init).joined(separator: ",")),
                "filament_mixed_sublayer_ratios": strings("filament_mixed_sublayer_ratios", ratios.joined(separator: ",")),
                "filament_mixed_gradient": flags("filament_mixed_gradient", gradient),
                "filament_mixed_gradient_range": strings("filament_mixed_gradient_range",
                    gradient ? (mix.reversed ? "0.1000,0.9000" : "0.9000,0.1000") : ""),
                "filament_mixed_gradient_curve": strings("filament_mixed_gradient_curve", keepsCurve ? oldCurve : ""),
                "filament_mixed_gradient_per_part": flags("filament_mixed_gradient_per_part", gradient && mix.perPart)]
    }

    private static func entry(of text: String?, at slot: Int) -> String {
        let values = text.flatMap(StudioSettingStringVectorCodec.decode) ?? []
        return values.indices.contains(slot) ? values[slot] : ""
    }

    /// The settings that define `mixes` for a project of `count` filament slots,
    /// in the engine's own text forms (desktop write_mixed_filament_slot).
    static func settings(_ mixes: [Int: StudioMixedFilament], count: Int) -> [String: String] {
        var mixed = Array(repeating: "0", count: count), gradient = mixed, perPart = mixed
        var components = Array(repeating: "", count: count), ratios = components, ranges = components
        let curves = components
        for (slot, mix) in mixes where (0..<count).contains(slot) {
            mixed[slot] = "1"
            components[slot] = mix.components.map(String.init).joined(separator: ",")
            ratios[slot] = normalized(mix.shares).map { String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), Double($0) / 100) }.joined(separator: ",")
            if mix.gradient && mix.components.count == 2 {
                gradient[slot] = "1"
                ranges[slot] = mix.reversed ? "0.1000,0.9000" : "0.9000,0.1000"
                if mix.perPart { perPart[slot] = "1" }
            }
        }
        return ["filament_is_mixed": mixed.joined(separator: ","),
                "filament_mixed_components": StudioSettingStringVectorCodec.encodeForEditor(components),
                "filament_mixed_sublayer_ratios": StudioSettingStringVectorCodec.encodeForEditor(ratios),
                "filament_mixed_gradient": gradient.joined(separator: ","),
                "filament_mixed_gradient_range": StudioSettingStringVectorCodec.encodeForEditor(ranges),
                "filament_mixed_gradient_curve": StudioSettingStringVectorCodec.encodeForEditor(curves),
                "filament_mixed_gradient_per_part": perPart.joined(separator: ",")]
    }
}

/// What the sheet edits: a new mix, or the mix in an existing slot.
struct StudioMixedFilamentRequest: Identifiable, Equatable {
    /// 0-based slot of the mix being edited; nil adds one.
    let slot: Int?
    let mix: StudioMixedFilament
    var id: String { slot.map { "edit.\($0)" } ?? "add" }
}

/// Add or edit a mixed filament: which filaments, how much of each, and what
/// the result looks like. One screen, sliders and taps only.
struct StudioMixedFilamentSheet: View {
    @ObservedObject var model: StudioModel
    let request: StudioMixedFilamentRequest
    let close: () -> Void
    @State private var mix: StudioMixedFilament
    // The engine can finish a previous slider or palette request after a
    // newer one. Show and save only the color derived from the current inputs.
    private struct BlendInput: Equatable {
        let recipe: StudioMixedFilament
        let palette: [String]
    }
    private var blendInput: BlendInput { .init(recipe: mix, palette: colors) }
    @State private var previewResult: (input: BlendInput, hex: String)?
    private var blended: String? {
        guard let previewResult, previewResult.input == blendInput else { return nil }
        return previewResult.hex
    }
    @State private var saving = false
    @State private var failure: String?
    /// Desktop's "Color Matching": pick one of the project's colors and the closest mix of the others is found.
    @State private var matching = false
    @State private var target: Int?
    struct MatchInput: Equatable {
        let target: Int
        let palette: [String]
        let materials: [String]
        let virtualSlots: Set<Int>
        let nozzleSizes: [String]
    }
    private var matchInput: MatchInput? {
        guard matching, let target else { return nil }
        return MatchInput(target: target, palette: colors, materials: types, virtualSlots: mixedSlots,
                          nozzleSizes: model.selection.severalSizes ? model.selection.alignedNozzleSizes : [])
    }
    @State private var matchResult: (input: MatchInput, value: StudioModel.ColorMatch)?
    private var matched: StudioModel.ColorMatch? {
        guard let matchResult, matchResult.input == matchInput else { return nil }
        return matchResult.value
    }
    @State private var searching = false
    @State private var replaceOnModel = false

    init(model: StudioModel, request: StudioMixedFilamentRequest, close: @escaping () -> Void) {
        self.model = model; self.request = request; self.close = close
        _mix = State(initialValue: request.mix)
    }

    private var mixes: [Int: StudioMixedFilament] { model.mixedFilaments }
    private var mixedSlots: Set<Int> { Set(mixes.keys) }
    private var colors: [String] {
        model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) ?? []
    }
    private var types: [String] {
        model.effectiveSettings["filament_type"].flatMap(StudioSettingStringVectorCodec.decode) ?? []
    }
    /// The project filaments that can go into a mix: the ones that are not mixes.
    private var physical: [Int] { model.selection.filaments.indices.filter { !mixedSlots.contains($0) }.map { $0 + 1 } }
    private var issue: String? { StudioMixedFilaments.issue(mix, types: types, mixedSlots: mixedSlots) }
    private var sublayerOff: Bool { model.effectiveSettings["enable_mixed_color_sublayer"] != "1" }

    var body: some View {
        NavigationStack {
            Form {
                if request.slot == nil {
                    Section {
                        Picker("How", selection: $matching) {
                            Text("Mix by hand").tag(false)
                            Text("Match a color").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("mix.mode")
                    }
                }
                if matching { matchSection }
                Section {
                    preview
                } footer: {
                    Text(mix.gradient ? "The color changes from one filament to the other over the height of the print."
                         : "The printer alternates the filaments in thin layers, so the part looks like the mixed color.")
                }
                Section {
                    ForEach(mix.components.indices, id: \.self) { index in component(index) }
                    if mix.components.count < StudioMixedFilament.maximumComponents, physical.count > mix.components.count, !mix.gradient {
                        Button("Add a third filament", systemImage: "plus") { addComponent() }
                            .accessibilityIdentifier("mix.component.add")
                    }
                } header: { StudioFormHeader("Filaments") } footer: {
                    if let issue { Text(issue).foregroundStyle(StudioColor.dangerText).accessibilityIdentifier("mix.issue") }
                }
                if mix.components.count == 2 {
                    Section {
                        Toggle("Gradient over the height", isOn: $mix.gradient)
                            .accessibilityIdentifier("mix.gradient")
                        if mix.gradient {
                            Picker("Direction", selection: $mix.reversed) {
                                Text("\(mix.components[0]) at the bottom").tag(false)
                                Text("\(mix.components[1]) at the bottom").tag(true)
                            }
                            .accessibilityIdentifier("mix.gradient.direction")
                            Toggle("Each part gets its own gradient", isOn: $mix.perPart)
                                .accessibilityIdentifier("mix.gradient.perPart")
                        }
                    } footer: {
                        if mix.gradient && sublayerOff {
                            Text("Saving turns on Mixed color sublayer (Process › Quality), which a gradient needs.")
                        }
                    }
                }
            }
            .studioFormRow().studioFormSheet()
            .navigationTitle(request.slot == nil ? "Mixed Filament" : "Edit Mixed Filament")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: close).accessibilityIdentifier("mix.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.slot == nil ? "Add" : "Save") { save() }
                        .disabled(issue != nil || saving || blended == nil || (matching && (matched == nil || searching)))
                        .accessibilityIdentifier("mix.save")
                }
            }
            .alert("The mix couldn't be saved", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failure ?? "") }
        }
        .task(id: blendInput) { await refreshColor() }
        .onChange(of: matching) { _, on in
            guard on, target == nil else { return }
            // The last listed color: most often the one there is no spool for.
            target = physical.last
        }
        .task(id: matchInput) { await runMatch() }
        .onChange(of: mix.components) { _, components in
            if components.count != 2 && mix.gradient { mix.gradient = false }
        }
    }

    @ViewBuilder private var matchSection: some View {
        Section {
            filamentPicker()
            if let target, matched != nil {
                Toggle("Print filament \(target)'s parts with this mix", isOn: $replaceOnModel)
                    .accessibilityIdentifier("mix.match.replace")
            }
        } header: { StudioFormHeader("Color to match") } footer: {
            if !searching, target != nil, matched == nil {
                Text(physical.count < 3 ? "Matching needs this color and at least two other filaments."
                     : "No mix of the other filaments comes close to this color.")
                    .accessibilityIdentifier("mix.match.none")
            }
        }
    }

    private func runMatch() async {
        guard !Task.isCancelled else { return }
        matchResult = nil
        searching = false
        guard let input = matchInput else { return }
        searching = true
        let result = await model.colorMatch(target: input.target)
        guard !Task.isCancelled, matchInput == input else { return }
        searching = false
        guard let matched = result else { return }
        matchResult = (input, matched)
        mix.gradient = false
        mix.components = matched.components
        mix.shares = matched.shares
    }

    private var preview: some View {
        HStack(spacing: StudioSpace.x16) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(swatch)
                .frame(width: 72, height: 72)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 1))
                .accessibilityLabel("Mixed color").accessibilityValue(blended ?? "")
                .accessibilityIdentifier("mix.preview")
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                Text(mix.title).studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                    .accessibilityIdentifier("mix.title")
                Text(mix.gradient ? "Gradient" : "Mixed color").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
            }
            if matching, let target {
                Spacer(minLength: StudioSpace.x8)
                VStack(spacing: StudioSpace.x4) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(color(of: target))
                        .frame(width: 44, height: 44)
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 1))
                    Text("Target").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                }
                .accessibilityElement(children: .ignore).accessibilityLabel("Target color, filament \(target)")
                .accessibilityIdentifier("mix.match.preview")
            }
        }
        .padding(.vertical, StudioSpace.x4)
    }

    /// The blended color; for a gradient, from one component's color to the other's.
    private var swatch: AnyShapeStyle {
        if mix.gradient, mix.components.count == 2 {
            let order = mix.reversed ? mix.components : mix.components.reversed()
            let ends = order.map { color(of: $0) }
            return AnyShapeStyle(LinearGradient(colors: ends, startPoint: .top, endPoint: .bottom))
        }
        return AnyShapeStyle(blended.flatMap(Self.color) ?? StudioColor.raised)
    }

    private func color(of filament: Int) -> Color {
        colors.indices.contains(filament - 1) ? (Self.color(colors[filament - 1]) ?? StudioColor.raised) : StudioColor.raised
    }

    /// The mixing sheet displays the opaque RGB channels, including for RGBA project colors.
    private static func displayHex(_ hex: String) -> String? {
        let expanded = hex.hasPrefix("#") && hex.count == 4 ? hex.dropFirst().map { "\($0)\($0)" }.joined() : hex
        return StudioPrinterSync.normalizedColor(expanded).map { String($0.prefix(7)) }
    }

    static func color(_ hex: String) -> Color? {
        displayHex(hex).flatMap { StudioMaterialColors.Value(hex: $0)?.color }
    }

    private func name(of filament: Int) -> String {
        guard model.selection.filaments.indices.contains(filament - 1) else { return "Filament \(filament)" }
        let preset = model.selection.filaments[filament - 1]
        return model.catalog.filaments.first { $0.name == preset }?.displayName ?? preset
    }

    /// A nil component picks the match target, which may be any physical filament.
    private func filamentPicker(component index: Int? = nil) -> some View {
        let selected = index.map { mix.components[$0] } ?? target
        let identifier = index.map { "mix.component.\($0 + 1)" } ?? "mix.match.target"
        let title = index.map { "Filament \($0 + 1) of the mix" } ?? "Color to match"
        let palette = colors
        var actions: [String: () -> Void] = [:]
        let entries = physical.map { candidate -> StudioNativeMenuButton.Entry in
            let id = "\(identifier).filament.\(candidate)"
            let hex = palette.indices.contains(candidate - 1) ? Self.displayHex(palette[candidate - 1]) : nil
            actions[id] = {
                if let index {
                    guard mix.components.indices.contains(index) else { return }
                    mix.components[index] = candidate
                } else {
                    if target != candidate {
                        replaceOnModel = false
                        target = candidate
                    }
                }
            }
            return .action(.init(id: id, title: "Filament \(candidate) · " + name(of: candidate),
                                 selected: candidate == selected,
                                 enabled: index == nil || candidate == selected || !mix.components.contains(candidate),
                                 swatchHex: hex ?? "#808080"))
        }
        return StudioNativeMenuLabel(entries: entries, actions: actions, title: title,
                                     value: selected.map { "Filament \($0), " + name(of: $0) } ?? "None",
                                     identifier: identifier) {
            HStack(spacing: StudioSpace.x8) {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(selected.map { color(of: $0) } ?? StudioColor.raised)
                    .frame(width: 24, height: 24)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 1))
                Text(selected.map { "Filament \($0) · " + name(of: $0) } ?? "Choose a color")
                    .foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                if index == nil {
                    Spacer(minLength: StudioSpace.x8)
                    if searching { ProgressView().controlSize(.small) }
                }
                StudioSymbol("chevron.up.chevron.down", size: 11, color: StudioColor.textTertiary)
            }
            .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
        }
    }

    @ViewBuilder private func component(_ index: Int) -> some View {
        let filament = mix.components[index]
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack(spacing: StudioSpace.x12) {
                filamentPicker(component: index)
                Spacer(minLength: StudioSpace.x8)
                if !mix.gradient {
                    Text("\(mix.shares.indices.contains(index) ? mix.shares[index] : 0)%").monospacedDigit()
                        .foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("mix.share.value.\(index + 1)")
                }
                if mix.components.count > 2 {
                    Button { removeComponent(index) } label: {
                        StudioSymbol("minus.circle", size: 18, color: StudioColor.textSecondary)
                            .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove filament \(filament) from the mix")
                    .accessibilityIdentifier("mix.component.remove.\(index + 1)")
                }
            }
            if !mix.gradient, mix.shares.indices.contains(index) {
                Slider(value: Binding(get: { Double(mix.shares[index]) },
                                      set: { mix.shares = StudioMixedFilaments.setting(mix.shares, at: index, to: Int($0.rounded())) }),
                       in: Double(StudioMixedFilament.minimumShare)...Double(100 - (mix.components.count - 1) * StudioMixedFilament.minimumShare),
                       step: 5)
                    .tint(color(of: filament))
                    .accessibilityLabel("Share of filament \(filament)")
                    .accessibilityValue("\(mix.shares[index]) percent")
                    .accessibilityIdentifier("mix.share.\(index + 1)")
            }
        }
    }

    private func addComponent() {
        guard let next = physical.first(where: { !mix.components.contains($0) }) else { return }
        mix.components.append(next)
        mix.shares = StudioMixedFilaments.even(mix.components.count)
    }

    private func removeComponent(_ index: Int) {
        guard mix.components.count > 2, mix.components.indices.contains(index) else { return }
        mix.components.remove(at: index)
        mix.shares = StudioMixedFilaments.even(mix.components.count)
    }

    private func refreshColor() async {
        guard !Task.isCancelled else { return }
        let input = blendInput
        previewResult = nil
        guard issue == nil else { return }
        let hex = input.recipe.components.compactMap { input.palette.indices.contains($0 - 1) ? input.palette[$0 - 1] : nil }
        guard hex.count == input.recipe.components.count,
              let result = await model.blendedColor(hex, shares: input.recipe.shares),
              !Task.isCancelled, input == blendInput else { return }
        previewResult = (input, result)
    }

    private func save() {
        guard issue == nil, let blended, !saving, !matching || (matched != nil && !searching) else { return }
        let recipe = mix
        let replacing = matching && replaceOnModel ? target : nil
        saving = true
        Task {
            defer { saving = false }
            if await model.saveMixedFilament(recipe, color: blended, at: request.slot,
                                             replacing: replacing) { close() }
            else { failure = model.error ?? "Try again." }
        }
    }
}
