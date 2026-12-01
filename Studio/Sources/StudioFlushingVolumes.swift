import SwiftUI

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
    var maximum: Double

    init?(json: [String: Any]) {
        guard let filaments = (json["filaments"] as? NSNumber)?.intValue, filaments >= 2 else { return nil }
        func numbers(_ value: Any?) -> [Double] { (value as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.doubleValue } }
        let matrices = (json["matrices"] as? [Any] ?? []).map(numbers)
        guard !matrices.isEmpty, matrices.allSatisfy({ $0.count == filaments * filaments }) else { return nil }
        self.filaments = filaments
        self.matrices = matrices
        nozzleLabels = json["nozzle_labels"] as? [String] ?? matrices.indices.map { "Nozzle \($0 + 1)" }
        colors = json["colors"] as? [String] ?? []
        types = json["types"] as? [String] ?? []
        multipliers = numbers(json["multipliers"])
        if multipliers.count < matrices.count { multipliers += Array(repeating: 1, count: matrices.count - multipliers.count) }
        suggested = (json["auto"] as? [Any] ?? []).map(numbers)
        maximum = (json["max_volume"] as? NSNumber)?.doubleValue ?? 900
    }

    /// The settings the table writes back (one "settings" edit = one undo step).
    var settingValues: [String: String] {
        func text(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...2)).grouping(.never)) }
        return ["flush_volumes_matrix": matrices.flatMap { $0 }.map(text).joined(separator: ","),
                "flush_multiplier": multipliers.map(text).joined(separator: ",")]
    }

    /// Diagonal 0, values clamped to 0…maximum ÷ multiplier, as desktop does on OK.
    mutating func normalise() {
        for nozzle in matrices.indices {
            let multiplier = multipliers.indices.contains(nozzle) ? multipliers[nozzle] : 1
            let limit = multiplier > 0 ? maximum / multiplier : .greatestFiniteMagnitude
            for from in 0..<filaments {
                for to in 0..<filaments {
                    let index = from * filaments + to
                    matrices[nozzle][index] = from == to ? 0 : min(max(0, matrices[nozzle][index].rounded()), limit)
                }
            }
        }
    }
}

struct StudioFlushingVolumesSheet: View {
    @ObservedObject var model: StudioModel
    let close: () -> Void
    @State private var table: StudioFlushMatrix?
    @State private var loading = true
    @State private var nozzle = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var columnWidth: CGFloat = 64
    @ScaledMetric(relativeTo: .subheadline) private var multiplierWidth: CGFloat = 80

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
                        table.normalise()
                        let values = table.settingValues
                        close()
                        Task { await model.updateSettings(values) }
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
            table = await model.flushMatrix()
            loading = false
        }
    }

    private func content(_ table: StudioFlushMatrix) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: StudioSpace.x16) {
                Text("Volume purged (mm³) when changing from one filament to another.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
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
                    Text("Multiplier").studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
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
                    Button("Auto-calculate", systemImage: "wand.and.stars") { autoCalculate() }
                        .buttonStyle(.studioSecondary)
                        .disabled(!table.suggested.indices.contains(nozzle))
                        .accessibilityIdentifier("flush.auto")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text("Purged volume = table value × multiplier. Values range 0–\(Int(table.maximum)) mm³.")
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

    private func autoCalculate() {
        guard let suggested = table?.suggested, suggested.indices.contains(nozzle) else { return }
        table?.matrices[nozzle] = suggested[nozzle]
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
                .accessibilityValue("\(Int(value)) cubic millimeters")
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
