import SwiftUI

/// Matches the pinned ConfigOption serializers. Unknown structures stay in the
/// explicit text editor; neither opening nor cancelling rewrites an option.
enum StudioStructuredSetting {
    static let scalarTypes = ["floats": "float", "ints": "int", "percents": "percent",
                              "floats_or_percents": "float_or_percent", "bools": "bool", "enums": "enum"]
    static func rows(_ raw: String, type: String) -> [[String]]? {
        func split(_ value: String, _ separator: Character) -> [String] {
            value.split(separator: separator, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        if scalarTypes[type] != nil { return raw.isEmpty ? [] : split(raw, ",").map { [$0] } }
        if type == "points" {
            let rows = raw.isEmpty ? [] : split(raw, ",").map { split($0, "x") }
            return rows.allSatisfy { $0.count == 2 } ? rows : nil
        }
        if type == "point" || type == "point3" {
            let row = split(raw, raw.contains("x") ? "x" : ",")
            return row.count == (type == "point" ? 2 : 3) ? [row] : nil
        }
        return nil
    }
    static func encode(_ rows: [[String]], type: String) -> String {
        rows.map { $0.joined(separator: type == "points" ? "x" : ",") }.joined(separator: ",")
    }
    static func issue(_ raw: String, definition: StudioSettingDefinition) -> String? {
        guard let rows = rows(raw, type: definition.type) else { return "Check the number of coordinates." }
        let type = scalarTypes[definition.type] ?? "float"
        for (index, row) in rows.enumerated() {
            for value in row {
                if definition.nullable && value == "nil" { continue }
                if type == "bool" {
                    if !["0", "1"].contains(value) { return "Choose On or Off for value \(index + 1)." }
                } else if type == "enum" {
                    if !definition.enumChoices.isEmpty && !definition.enumChoices.contains(where: { $0.value == value }) {
                        return "Choose a value for entry \(index + 1)."
                    }
                } else {
                    guard let number = StudioSettingsDraft.numericValue(value, type: type) else { return "Enter a finite \(type == "int" ? "whole number" : "number") for entry \(index + 1)." }
                    if let min = definition.minimum, number < min { return "Entry \(index + 1) must be at least \(min.formatted())." }
                    if let max = definition.maximum, number > max { return "Entry \(index + 1) must be no greater than \(max.formatted())." }
                }
            }
        }
        if ["bed_shape", "printable_area"].contains(definition.key) && rows.count < 3 { return "A bed outline needs at least three points." }
        return nil
    }
}

struct StudioStructuredSettingFields: View {
    let item: StudioSettingDefinition
    @Binding var raw: String
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var numericFieldWidth: CGFloat = 128
    private var rows: [[String]] { StudioStructuredSetting.rows(raw, type: item.type) ?? [] }
    private var isPoint: Bool { ["point", "point3", "points"].contains(item.type) }
    private var usesNumericFields: Bool {
        !(item.type == "bools" && !item.nullable) && !(item.type == "enums" && !item.enumChoices.isEmpty)
    }
    private func cell(_ row: Int, _ column: Int) -> Binding<String> {
        Binding(get: { rows.indices.contains(row) ? rows[row][column] : "" }, set: { value in
            var next = rows
            guard next.indices.contains(row), next[row].indices.contains(column) else { return }
            // A decimal comma in one field must never become another vector entry.
            next[row][column] = value.replacingOccurrences(of: ",", with: ".")
            raw = StudioStructuredSetting.encode(next, type: item.type)
        })
    }
    var body: some View {
        Section {
            if let issue = StudioStructuredSetting.issue(raw, definition: item) {
                Text(issue).foregroundStyle(StudioColor.dangerText).accessibilityIdentifier("settings.structured.error")
            } else if item.type == "points", rows.count > 1 {
                pointDiagram.frame(height: 160).accessibilityLabel("Point outline preview")
            }
            ForEach(rows.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    Text((isPoint ? "Point " : item.perMaterial ? "Filament " : "Value ") + String(index + 1))
                        .font(.subheadline.weight(.medium)).foregroundStyle(StudioColor.textSecondary)
                    if usesNumericFields {
                        // Coordinate columns wrap when their compact controls no
                        // longer fit. Accessibility sizes use one full-width row.
                        let columns = typeSize.isAccessibilitySize || rows[index].count == 1
                            ? [GridItem(.flexible(minimum: 0), alignment: .trailing)]
                            : [GridItem(.adaptive(minimum: numericFieldWidth + (isPoint ? 32 : 0)),
                                        spacing: StudioSpace.x16, alignment: .trailing)]
                        let compactWidth = CGFloat(rows[index].count) * (numericFieldWidth + (isPoint ? 32 : 0))
                            + CGFloat(max(0, rows[index].count - 1)) * StudioSpace.x16
                        LazyVGrid(columns: columns, alignment: .trailing, spacing: StudioSpace.x8) {
                            ForEach(rows[index].indices, id: \.self) { column in
                                field(index, column)
                            }
                        }
                        .frame(maxWidth: typeSize.isAccessibilitySize || rows[index].count == 1 ? .infinity : compactWidth)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    } else {
                        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
                        layout {
                            ForEach(rows[index].indices, id: \.self) { column in
                                field(index, column)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            if rows.isEmpty { Text("No entries").foregroundStyle(StudioColor.textSecondary) }
            if item.type == "points" {
                let actions = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
                    : AnyLayout(HStackLayout(spacing: StudioSpace.x12))
                actions {
                    Button("Add point", systemImage: "plus") {
                        raw = StudioStructuredSetting.encode(rows + [["0", "0"]], type: item.type)
                    }.buttonStyle(.studioSecondary).disabled(rows.count >= 256)
                    if !typeSize.isAccessibilitySize { Spacer(minLength: StudioSpace.x8) }
                    Button("Remove last point", systemImage: "minus") {
                        raw = StudioStructuredSetting.encode(Array(rows.dropLast()), type: item.type)
                    }.buttonStyle(.studioSecondary)
                        .disabled(rows.isEmpty || (["bed_shape", "printable_area"].contains(item.key) && rows.count <= 3))
                }
            }
        } header: { StudioFormHeader(isPoint ? "Coordinates" : "Values") }
    }
    @ViewBuilder private func field(_ row: Int, _ column: Int) -> some View {
        let title = isPoint ? ["X", "Y", "Z"][column] : item.title
        let value = cell(row, column)
        if item.type == "bools", !item.nullable {
            Toggle(title, isOn: Binding(get: { value.wrappedValue == "1" }, set: { value.wrappedValue = $0 ? "1" : "0" }))
        } else if item.type == "enums", !item.enumChoices.isEmpty {
            Picker(title, selection: value) {
                ForEach(item.enumChoices, id: \.value) { Text($0.label).tag($0.value) }
            }
        } else {
            HStack(spacing: StudioSpace.x8) {
                if isPoint {
                    Text(title).studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize()
                }
                Spacer(minLength: 0)
                HStack(spacing: StudioSpace.x4) {
                    TextField(title, text: value).textFieldStyle(.plain)
                        .studioFont(.value).foregroundStyle(StudioColor.textValue)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numbersAndPunctuation).autocorrectionDisabled().textInputAutocapitalization(.never)
                        .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                        .accessibilityLabel("\(title), entry \(row + 1)")
                        .accessibilityIdentifier("settings.structured.\(row).\(column)")
                    if !item.unit.isEmpty {
                        Text(item.unit).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, StudioSpace.x12)
                .frame(maxWidth: numericFieldWidth, minHeight: StudioSize.minimumTarget)
                .background(StudioColor.control, in: RoundedRectangle(cornerRadius: StudioRadius.field))
                .overlay {
                    RoundedRectangle(cornerRadius: StudioRadius.field)
                        .strokeBorder(StudioColor.fieldBorder, lineWidth: 0.5)
                }
            }
        }
    }
    private var pointDiagram: some View {
        Canvas { context, size in
            let points = rows.compactMap { row -> CGPoint? in
                guard let x = Double(row[0]), let y = Double(row[1]), x.isFinite, y.isFinite else { return nil }
                return CGPoint(x: x, y: y)
            }
            guard points.count == rows.count, let first = points.first else { return }
            let minX = points.map(\.x).min()!, maxX = points.map(\.x).max()!
            let minY = points.map(\.y).min()!, maxY = points.map(\.y).max()!
            let scale = min((size.width - 32) / max(1, maxX-minX), (size.height - 32) / max(1, maxY-minY))
            let origin = CGPoint(x: (size.width - (maxX-minX)*scale) / 2, y: (size.height + (maxY-minY)*scale) / 2)
            func map(_ p: CGPoint) -> CGPoint { CGPoint(x: origin.x + (p.x-minX)*scale, y: origin.y - (p.y-minY)*scale) }
            var path = Path(); path.move(to: map(first)); points.dropFirst().forEach { path.addLine(to: map($0)) }; path.closeSubpath()
            context.fill(path, with: .color(StudioColor.accentSurface))
            context.stroke(path, with: .color(StudioColor.accentText), lineWidth: 2)
            for (i, point) in points.enumerated() {
                context.draw(Text("\(i+1)").font(.caption.bold()).foregroundColor(StudioColor.textPrimary), at: map(point))
            }
        }
    }
}
