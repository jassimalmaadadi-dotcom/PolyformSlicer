import SwiftUI

/// The effective (already multiplied) table comes from the final Print
/// config for this plate. A V0 assignment is indexed by filament, V1 by
/// logical group. Both have a separate material history per physical tool.
struct StudioFlushReview {
    let filaments: Int
    let sides: Int
    let volumes: [Double]
    let groups: [Int]?

    init?(_ fields: [String: Any]) {
        guard let count = fields["filaments"] as? Int, (1...32).contains(count),
              let sides = fields["sides"] as? Int, (1...2).contains(sides),
              let values = fields["effective_mm3"] as? [NSNumber], values.count == count * count * sides,
              values.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite && $0.doubleValue >= 0 })
        else { return nil }
        filaments = count
        self.sides = sides
        volumes = values.map(\.doubleValue)
        if let raw = fields["groups"] {
            guard let ids = raw as? [NSNumber], ids.count <= 1_000_000,
                  ids.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && (0...255).contains($0.doubleValue) &&
                      $0.doubleValue.rounded() == $0.doubleValue }) else { return nil }
            groups = ids.map(\.intValue)
        } else { groups = nil }
    }

    func mappedPeak(routing: StudioCompletedRouting, mapping: [Int], replacementTarget: Int?) -> Double? {
        guard sides == 2, let sequence = routing.filamentSequence, !sequence.isEmpty,
              !routing.dynamic || groups?.count == sequence.count,
              replacementTarget.map({ (0x10...0x1f).contains($0) }) ?? true else { return nil }
        var requirements: [Int: Int] = [:]
        for material in routing.materials {
            for nozzle in material.nozzles {
                let key = routing.dynamic ? nozzle.group : material.id - 1
                guard requirements[key] == nil || requirements[key] == nozzle.extruder else { return nil }
                requirements[key] = nozzle.extruder
            }
        }
        var last: [Int: Int] = [:], peak = 0.0
        for (i, filament) in sequence.enumerated() {
            let key = routing.dynamic ? groups?[i] : filament
            guard filament < filaments, let key, mapping.indices.contains(key) else { return nil }
            let raw = mapping[key]
            guard raw == 0 || raw == 1 || (0x10...0x1f).contains(raw) else { return nil }
            let physical = StudioPrintHotendChoice.wirePosition(raw, replacementTarget: replacementTarget)
            let side = physical == 1 ? 0 : 1
            guard requirements[key] == side + 1 else { return nil }
            if let previous = last[physical], previous != filament {
                peak = max(peak, volumes[(side * filaments + previous) * filaments + filament])
            }
            last[physical] = filament
        }
        return peak
    }

    /// Older receipts have no effective table. A large configured transition
    /// needs a fresh slice, while an ordinary legacy job keeps its normal path.
    static func legacyMayNeedLargeFlush(_ settings: [String: String], filaments: Int) -> Bool {
        guard let raw = settings["flush_volumes_matrix"], !raw.isEmpty else { return false }
        func numbers(_ text: String) -> [Float]? {
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            let result = parts.compactMap { Float($0.trimmingCharacters(in: .whitespaces)) }
            return result.count == parts.count && result.allSatisfy { $0.isFinite && $0 >= 0 } ? result : nil
        }
        guard let values = numbers(raw), (1...32).contains(filaments) else { return true }
        let fast = settings["prime_volume_mode"] == "Fast"
        let key = fast ? "flush_multiplier_fast" : "flush_multiplier"
        guard let multipliers = numbers(settings[key] ?? (fast ? "1.2" : "1")), !multipliers.isEmpty else { return true }
        let cells = filaments * filaments
        return values.enumerated().contains { i, value in
            value * multipliers[min(i / cells, multipliers.count - 1)] > 1000
        }
    }
}

/// The same authenticated, live report must supply the model and firmware
/// capability. A saved printer or a similarly named profile is insufficient.
struct StudioFlushCapability {
    let binding: StudioH2CObservationBinding?
    let supported: Bool?

    init(binding: StudioH2CObservationBinding?, serial: String?, session: UUID, fresh: Bool,
         prepared: String?, reported: String?, fun2: String?) {
        guard fresh, let binding, binding.deviceKey == serial, binding.transportSessionID == session,
              let prepared, !prepared.isEmpty, prepared == reported else {
            self.binding = nil
            supported = nil
            return
        }
        self.binding = binding
        supported = fun2.flatMap { StudioFlagBits.hex($0, bit: 41) }
    }

    @MainActor static func current(model: StudioModel, device: StudioDeviceStore) -> Self {
        let selected = model.catalog.printers.first { $0.name == model.selection.printer }?.printerModel
        let fresh = device.printFullReceipt.map { full in
            let now = device.printReviewBoundary()
            return (0...30).contains(now.receivedUptime - full.receivedUptime) &&
                   (0...30).contains(now.receivedAt.timeIntervalSince(full.receivedAt))
        } ?? false
        return Self(binding: device.observedPrinterSyncInventory?.binding,
                    serial: device.localPrinterStatusForDisplay?.serialSHA256, session: device.activitySessionID,
                    fresh: fresh && device.statusIsFresh && !model.usesOfflinePrinter,
                    prepared: selected, reported: device.projectPrinterModel,
                    fun2: device.printReviewSnapshot?.reportTree["fun2"]?.text)
    }

    func allowsLargeManual(for original: StudioH2CObservationBinding?) -> Bool {
        supported == true && original != nil && original == binding
    }

    // Desktop checks the effective, used volume at 1,000 mm³. A file with a
    // larger dormant cell must not be changed or prevent an unrelated print.
    static let unverified = "The flushing volume for this hotend assignment couldn’t be verified. Slice the plate again."
    static let needsRefresh = "Refresh the printer to verify support for large flushing volumes."

    func sendProblem(routing: StudioCompletedRouting, usesMapping: Bool, mapping: [Int]?, replacementTarget: Int?,
                     legacySettings: [String: String], filaments: Int) -> String? {
        guard let review = routing.flushReview else {
            if routing.materials.count > 1 && StudioFlushReview.legacyMayNeedLargeFlush(legacySettings, filaments: filaments) {
                return Self.unverified
            }
            if let peak = routing.peakFlushMM3, peak > 1000 {
                return usesMapping ? Self.unverified : sendProblem(peak: peak)
            }
            return nil
        }
        guard review.volumes.contains(where: { $0 > 1000 }) else { return nil }
        if usesMapping {
            guard let mapping,
                  let peak = review.mappedPeak(routing: routing, mapping: mapping, replacementTarget: replacementTarget)
            else { return Self.unverified }
            return sendProblem(peak: peak)
        }
        guard let peak = routing.peakFlushMM3 else { return Self.unverified }
        return sendProblem(peak: peak)
    }

    func sendProblem(peak: Double) -> String? {
        guard peak > 1000 else { return nil }
        if peak > 2000 { return "This plate needs more than 2,000 mm³ for a filament change. Reduce the flushing volume and slice again." }
        if supported == false { return "This printer’s firmware doesn’t support large flushing volumes. Reduce them in Prepare and slice again." }
        if supported == nil { return Self.needsRefresh }
        return nil
    }
}

/// The project's flushing-volume table (desktop "Flushing volumes" dialog):
/// mm³ purged when changing from one filament to another, per nozzle, with a
/// multiplier, and the volumes Bambu's calculator suggests from the colours.
struct StudioFlushMatrix: Equatable {
    var nozzleLabels: [String]
    var filaments: Int
    var colors: [String]
    var types: [String]
    /// One F×F table per nozzle, row = from, column = to.
    var matrices: [[Double]]
    var multipliers: [Double]
    var suggested: [[Double]]
    let maximum: Double
    let manualMaximum: Double
    let multiplierKey: String
    private let original: [[Double]]
    private let originalMultipliers: [Double]

    init?(json: [String: Any]) {
        guard let filaments = (json["filaments"] as? NSNumber)?.intValue, (2...32).contains(filaments) else { return nil }
        func numbers(_ value: Any?) -> [Double] { (value as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.doubleValue } }
        let matrices = (json["matrices"] as? [Any] ?? []).map(numbers)
        guard !matrices.isEmpty, matrices.allSatisfy({ $0.count == filaments * filaments }) else { return nil }
        self.filaments = filaments
        self.matrices = matrices
        multiplierKey = json["multiplier_key"] as? String ?? "flush_multiplier"
        guard ["flush_multiplier", "flush_multiplier_fast"].contains(multiplierKey) else { return nil }
        original = matrices
        nozzleLabels = json["nozzle_labels"] as? [String] ?? matrices.indices.map { "Nozzle \($0 + 1)" }
        colors = json["colors"] as? [String] ?? []
        types = json["types"] as? [String] ?? []
        multipliers = numbers(json["multipliers"])
        if multipliers.count < matrices.count { multipliers += Array(repeating: 1, count: matrices.count - multipliers.count) }
        originalMultipliers = multipliers
        suggested = (json["auto"] as? [Any] ?? []).map(numbers)
        if !suggested.allSatisfy({ $0.count == filaments * filaments }) { suggested = [] }
        maximum = min(900, (json["max_volume"] as? NSNumber)?.doubleValue ?? 900)
        manualMaximum = (json["manual_max_volume"] as? NSNumber)?.doubleValue == 2000 ? 2000 : maximum
    }

    var changed: Bool { original != matrices || multipliers != originalMultipliers }

    func problem(largeManual: Bool) -> String? {
        let limit = largeManual ? manualMaximum : maximum
        for nozzle in matrices.indices {
            let factor = multipliers[nozzle]
            let factorChanged = factor != originalMultipliers[nozzle]
            for (i, value) in matrices[nozzle].enumerated() where factorChanged || value != original[nozzle][i] {
                guard factor.isFinite, factor >= 0, value.isFinite, value >= 0,
                      value * factor <= limit, factor > 0 || value <= limit else {
                    return "Check \(nozzleLabels[nozzle]). After the multiplier, each edited volume must be between 0 and \(Int(limit)) mm³."
                }
            }
        }
        return nil
    }

    mutating func autoCalculate(nozzle: Int) {
        guard suggested.indices.contains(nozzle), matrices.indices.contains(nozzle) else { return }
        let cap = (maximum / max(1, multipliers[nozzle])).rounded(.down)
        matrices[nozzle] = suggested[nozzle].map { min(cap, max(0, $0)) }
    }

    /// The settings the table writes back (one "settings" edit = one undo step).
    var settingValues: [String: String] {
        func text(_ value: Double) -> String {
            let raw = String(value)
            return raw.hasSuffix(".0") ? String(raw.dropLast(2)) : raw
        }
        return ["flush_volumes_matrix": matrices.flatMap { $0 }.map(text).joined(separator: ","),
                multiplierKey: multipliers.map(text).joined(separator: ",")]
    }

    /// Leave previously saved cells intact, including higher-precision values
    /// imported from a project that used a different printer.
    mutating func normalise(largeManual: Bool = false) {
        let ceiling = largeManual ? manualMaximum : maximum
        for nozzle in matrices.indices {
            let multiplier = multipliers.indices.contains(nozzle) ? multipliers[nozzle] : 1
            let limit = multiplier > 0 ? ceiling / multiplier : ceiling
            for from in 0..<filaments {
                for to in 0..<filaments {
                    let index = from * filaments + to
                    if matrices[nozzle][index] == original[nozzle][index] { continue }
                    matrices[nozzle][index] = from == to ? 0 : min(max(0, matrices[nozzle][index].rounded()), limit)
                }
            }
        }
    }
}

struct StudioFlushingVolumesSheet: View {
    @ObservedObject var model: StudioModel
    @ObservedObject var device: StudioDeviceStore
    let close: () -> Void
    @State private var table: StudioFlushMatrix?
    @State private var binding: StudioH2CObservationBinding?
    @State private var revision: UInt64 = 0
    @State private var saveProblem: String?
    @State private var loading = true
    @State private var nozzle = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var columnWidth: CGFloat = 64
    @ScaledMetric(relativeTo: .subheadline) private var multiplierWidth: CGFloat = 80
    private var largeManual: Bool {
        StudioFlushCapability.current(model: model, device: device).allowsLargeManual(for: binding)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let table { content(table) }
                else if loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                else {
                    ContentUnavailableView("Needs two filaments", systemImage: "drop",
                                           description: Text("Add a second filament to set flushing volumes."))
                }
            }
            .navigationTitle("Flushing volumes").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close).keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        guard var table else { return close() }
                        guard table.changed else { return close() }
                        let allowed = largeManual
                        if let issue = table.problem(largeManual: allowed) {
                            saveProblem = issue
                            return
                        }
                        table.normalise(largeManual: allowed)
                        let expected = revision, original = binding
                        close()
                        Task { await model.applyFlushMatrix(table, revision: expected, device: device, binding: original) }
                    }
                    .buttonStyle(.studioPrimary)
                    .disabled(table == nil)
                    .accessibilityIdentifier("flush.done")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .background(StudioColor.surface)
        }
        .presentationBackground(StudioColor.surface)
        .tint(StudioColor.textPrimary)
        .task {
            binding = StudioFlushCapability.current(model: model, device: device).binding
            revision = model.documentRevision
            table = await model.flushMatrix()
            loading = false
        }
    }

    private func content(_ table: StudioFlushMatrix) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: StudioSpace.x16) {
                Text("Volume purged (mm³) when changing from one filament to another.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                if let saveProblem, table.problem(largeManual: largeManual) != nil {
                    Text(saveProblem).studioFont(.footnote).foregroundStyle(StudioColor.warning)
                        .accessibilityIdentifier("flush.validation")
                }
                if table.matrices.count > 1 {
                    StudioSegmented("Nozzle", selection: $nozzle,
                                    options: table.nozzleLabels.indices.map { (value: $0, label: table.nozzleLabels[$0]) },
                                    identifierPrefix: "flush.nozzle")
                        .frame(maxWidth: 420)
                        .accessibilityIdentifier("flush.nozzle")
                }
                ScrollView(.horizontal) {
                    grid(table).fixedSize(horizontal: true, vertical: true)
                }
                .accessibilityIdentifier("flush.matrix.scroll")
                let actions = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x12))
                    : AnyLayout(HStackLayout(spacing: StudioSpace.x12))
                actions {
                    Text(table.multiplierKey == "flush_multiplier_fast" ? "Fast multiplier" : "Multiplier")
                        .studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                        .accessibilityIdentifier("flush.multiplier.label")
                    TextField("1", value: multiplierBinding, format: .number.precision(.fractionLength(0...2)))
                        .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                        .studioFont(.value).foregroundStyle(StudioColor.textValue)
                        .frame(width: multiplierWidth)
                        .frame(minHeight: StudioSize.minimumTarget)
                        .padding(.horizontal, StudioSpace.x8)
                        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                        .accessibilityLabel("Multiplier for " + table.nozzleLabels[nozzle])
                        .accessibilityIdentifier("flush.multiplier")
                    if !typeSize.isAccessibilitySize { Spacer() }
                    Button("Auto-calculate", systemImage: "wand.and.stars") { self.table?.autoCalculate(nozzle: nozzle) }
                        .buttonStyle(.studioSecondary)
                        .disabled(!table.suggested.indices.contains(nozzle))
                        .accessibilityIdentifier("flush.auto")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text("Purged volume = table value × multiplier. Auto-calculate allows up to \(Int(table.maximum)) mm³. Manual limit is \(Int(largeManual ? table.manualMaximum : table.maximum)) mm³.")
                    .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            }
            .padding(StudioSpace.x20)
        }
        .accessibilityIdentifier("flush.content.scroll")
    }

    private var multiplierBinding: Binding<Double> {
        Binding(get: { table.map { $0.multipliers.indices.contains(nozzle) ? $0.multipliers[nozzle] : 1 } ?? 1 },
                set: { value in table?.multipliers[nozzle] = min(max(0, value), 3) })
    }

    private func swatch(_ table: StudioFlushMatrix, _ index: Int) -> some View {
        let hex = table.colors.indices.contains(index) ? table.colors[index] : ""
        let color = StudioMaterialColors.Value(hex: hex) ?? StudioMaterialColors(serialized: nil).value(at: 0)
        return StudioFilamentChip(number: index + 1, color: color, size: StudioSize.swatchLarge,
                                  materialName: table.types.indices.contains(index) ? table.types[index] : nil)
            .frame(width: columnWidth)
            .frame(minHeight: StudioSize.minimumTarget)
    }

    private func grid(_ table: StudioFlushMatrix) -> some View {
        Grid(horizontalSpacing: StudioSpace.x8, verticalSpacing: StudioSpace.x8) {
            GridRow {
                VStack(alignment: .leading, spacing: 2) {
                    Text("To →").accessibilityIdentifier("flush.axis.to")
                    Text("From ↓").accessibilityIdentifier("flush.axis.from")
                }
                .studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .lineLimit(1).fixedSize()
                .frame(width: columnWidth, alignment: .leading)
                .frame(minHeight: StudioSize.minimumTarget, alignment: .leading)
                .modifier(StudioFlushFrozenSourceColumn())
                ForEach(0..<table.filaments, id: \.self) { to in
                    swatch(table, to).accessibilityIdentifier("flush.column.\(to + 1)")
                }
            }
            ForEach(0..<table.filaments, id: \.self) { from in
                GridRow {
                    swatch(table, from).accessibilityIdentifier("flush.row.\(from + 1)")
                        .modifier(StudioFlushFrozenSourceColumn())
                    ForEach(0..<table.filaments, id: \.self) { to in cell(table, from: from, to: to) }
                }
            }
        }
    }

    @ViewBuilder private func cell(_ table: StudioFlushMatrix, from: Int, to: Int) -> some View {
        let index = from * table.filaments + to
        if from == to {
            Text("—").foregroundStyle(StudioColor.textDisabled).frame(width: columnWidth)
                .frame(minHeight: StudioSize.minimumTarget)
                .accessibilityHidden(true)
        } else {
            let suggested = table.suggested.indices.contains(nozzle) ? table.suggested[nozzle][index] : nil
            let value = table.matrices[nozzle][index]
            TextField("0", value: Binding(get: { value }, set: { self.table?.matrices[nozzle][index] = $0 }),
                      format: .number.precision(.fractionLength(0)))
                .keyboardType(.numberPad).multilineTextAlignment(.center)
                .studioFont(.value).foregroundStyle(StudioColor.textValue)
                .frame(width: columnWidth)
                .frame(minHeight: StudioSize.minimumTarget)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.field, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    // Differs from the calculator's suggestion: the one orange dot.
                    if let suggested, abs(suggested - value) > 0.5 {
                        StudioModifiedDot().padding(StudioSpace.x4).accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("From filament \(from + 1) to filament \(to + 1)")
                .accessibilityValue("\(value.formatted()) cubic millimeters")
                .accessibilityIdentifier("flush.cell.\(from + 1).\(to + 1)")
        }
    }
}


/// Pin the existing first Grid cell; the Grid still owns shared row heights.
/// Geometry drives only a render effect on this label subtree, never a state
/// update of the matrix or its numeric TextFields.
private struct StudioFlushFrozenSourceColumn: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxHeight: .infinity)
            .background(StudioColor.surface)
            .visualEffect { effect, geometry in
                let x = geometry.frame(in: .scrollView(axis: .horizontal)).minX
                return effect.offset(x: x.isFinite ? -x : 0)
            }
            .zIndex(1)
    }
}
