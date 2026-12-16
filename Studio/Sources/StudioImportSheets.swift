import SwiftUI

/// An import's question (StudioModel.importQuestion): Import STEP or
/// Colours. Answering or closing it any way answers once; Cancel leaves the
/// project as it was.
struct StudioImportQuestionSheet: View {
    @ObservedObject var model: StudioModel
    let question: StudioImportQuestion

    var body: some View {
        Group {
            switch question.kind {
            case .step:
                StudioSTEPImportSheet(file: question.file) { model.answerImport($0, to: question.id) }
            case .colors(let palette):
                StudioColorsImportSheet(model: model, file: question.file, palette: palette) { model.answerImport($0, to: question.id) }
            case .plate(let plates):
                StudioSinglePlateImportSheet(file: question.file, plates: plates) { model.answerImport($0, to: question.id) }
            case .recoverGeometry(let append):
                NavigationStack {
                    Form {
                        Section {
                            Text(question.file).studioFont(.rowLabel)
                            Text("The project settings couldn’t be read. You can try importing just the geometry using your current print settings.")
                            Text("Only solid model parts can be recovered onto one plate. Files with modifiers or negative parts can’t be recovered this way. Paint, saved settings and previews will be discarded. Check the parts and slice again.")
                            if !append {
                                Text("The recovered model will open as a new project. Your original file will stay unchanged.")
                            }
                            Button("Import geometry only") { model.answerImport(.geometryOnly, to: question.id) }
                                .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 44))
                                .accessibilityIdentifier("import.geometry.confirm")
                        }
                        .studioFormRow()
                    }
                    .studioFormSheet()
                    .navigationTitle("Recover 3MF").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { model.answerImport(.cancel, to: question.id) }
                                .buttonStyle(.studioQuiet)
                                .accessibilityIdentifier("import.geometry.cancel")
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
                }
                .presentationDetents([.large])
                .presentationBackground(StudioColor.surface)
            }
        }
        // Neutral tint: green is only each sheet's Import button.
        .tint(StudioColor.textPrimary)
        // Cancel is a button; a swipe can't leave the import waiting.
        .interactiveDismissDisabled()
        .onAppear { model.importQuestionAppeared(question.id) }
        .onDisappear { model.answerImport(.cancel, to: question.id) }
    }
}

private struct StudioSinglePlateImportSheet: View {
    let file: String
    let plates: [StudioImportPlate]
    let answer: (StudioImportAnswer) -> Void
    @State private var selection: Int?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(file).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                    Text("This project is too large to open all at once. Choose a plate to edit or slice. Save your changes as a new project.")
                        .studioFont(.body).foregroundStyle(StudioColor.textValue)
                }
                Section {
                    ForEach(plates) { plate in
                        Button {
                            selection = plate.id
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Plate \(plate.id)").studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                                    if !plate.name.isEmpty {
                                        Text(plate.name).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                                    }
                                }
                                Spacer()
                                if !plate.available {
                                    Text("Unavailable").studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
                                } else if selection == plate.id {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(StudioColor.accent)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!plate.available)
                        .accessibilityAddTraits(selection == plate.id ? .isSelected : [])
                        .accessibilityIdentifier("import.plate.\(plate.id)")
                    }
                }
                .studioFormRow()
            }
            .studioFormSheet()
            .navigationTitle("Open one plate").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { answer(.cancel) }
                        .buttonStyle(.studioQuiet)
                        .accessibilityIdentifier("import.plate.cancel")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    Button("Open plate") {
                        if let plate = plates.first(where: { $0.id == selection && $0.available }) { answer(.plate(plate)) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                    .disabled(selection == nil)
                    .accessibilityIdentifier("import.plate.open")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .toolbarBackground(StudioColor.surface, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .presentationDetents([.large])
        .presentationBackground(StudioColor.surface)
    }
}

/// Desktop's StepMeshDialog, simplified: how finely the STEP's curves
/// become triangles, and whether its bodies become separate objects. The
/// last choice is remembered.
struct StudioSTEPImportSheet: View {
    let file: String
    let answer: (StudioImportAnswer) -> Void
    @State private var options = StudioSTEPOptions.remembered()

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        LabeledContent("File") {
                            Text(file).studioFont(.body).foregroundStyle(StudioColor.textValue)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Section {
                        StudioSegmented("Detail", selection: $options.detail,
                                        options: StudioSTEPOptions.Detail.allCases.map { (value: $0, label: $0.title) },
                                        identifierPrefix: "import.step.detail")
                    } header: {
                        StudioFormHeader("Detail")
                    } footer: {
                        StudioImportFootnote("Finer detail gives smoother curves and more triangles, and takes longer.")
                    }
                    Section {
                        Toggle("Split into separate objects", isOn: $options.split)
                            .studioFont(.rowLabel)
                            .tint(StudioColor.accent)
                            .accessibilityIdentifier("import.step.split")
                    } footer: {
                        StudioImportFootnote(options.split ? "Each shape becomes its own object; joined solids become parts." : "Separate bodies become parts of one object.")
                    }
                }
                .studioFormRow()
            }
            .studioFormSheet()
            .navigationTitle("Import STEP").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { answer(.cancel) }
                        .buttonStyle(.studioQuiet)
                        .accessibilityIdentifier("import.step.cancel")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    // The sheet's one primary action.
                    Button("Import") { answer(.step(options)) }.keyboardShortcut(.defaultAction)
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .accessibilityIdentifier("import.step.import")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .toolbarBackground(StudioColor.surface, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(StudioColor.surface)
    }
}

/// Desktop's TextureImportDialog on one page: each colour the file has,
/// with the filament that prints it (the closest project filament, or a new
/// one in that colour). "One colour" imports the shape alone.
struct StudioColorsImportSheet: View {
    @ObservedObject var model: StudioModel
    let file: String
    let palette: [String]
    let answer: (StudioImportAnswer) -> Void
    @State private var choices: [StudioImportColorChoice] = []

    /// The project's filaments: preset name and colour ("#RRGGBB"), in order.
    private var filaments: [(name: String, color: String)] {
        let colors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) ?? []
        return model.selection.filaments.enumerated().map { index, name in
            (name.components(separatedBy: " @").first ?? name, colors.indices.contains(index) ? colors[index] : "")
        }
    }
    private var newFilaments: Int { choices.filter { $0 == .new }.count }
    private var tooMany: Bool { model.selection.filaments.count + newFilaments > 32 }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        ForEach(Array(palette.enumerated()), id: \.offset) { index, color in row(index, color: color) }
                    } header: {
                        StudioFormHeader("\(palette.count) colors in \u{201C}\(file)\u{201D}")
                    } footer: {
                        if tooMany {
                            Text("This project can have up to 32 filaments.").studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                                .accessibilityIdentifier("import.colors.problem")
                        } else {
                            StudioImportFootnote(newFilaments == 0 ? "Each color prints with the filament chosen for it."
                                     : "Each color prints with the filament chosen for it. \(newFilaments) new \(newFilaments == 1 ? "filament is" : "filaments are") added in \(newFilaments == 1 ? "its color" : "their colors").")
                        }
                    }
                    Section {
                        Button("Import in one color") { answer(.oneColor) }
                            .studioFont(.rowLabel)
                            .foregroundStyle(StudioColor.textPrimary)
                            .frame(minHeight: StudioSize.minimumTarget)
                            .accessibilityIdentifier("import.colors.oneColor")
                    } footer: {
                        StudioImportFootnote("Imports the shape only, on one filament.")
                    }
                }
                .studioFormRow()
            }
            .studioFormSheet()
            .navigationTitle("Colors").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { answer(.cancel) }
                        .buttonStyle(.studioQuiet)
                        .accessibilityIdentifier("import.colors.cancel")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    // The sheet's one primary action.
                    Button("Import") { answer(.colors(choices)) }.keyboardShortcut(.defaultAction)
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .disabled(tooMany || choices.count != palette.count)
                        .accessibilityIdentifier("import.colors.import")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .toolbarBackground(StudioColor.surface, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(StudioColor.surface)
        .onAppear {
            guard choices.count != palette.count else { return }
            choices = StudioImportColorMatch.suggest(colors: palette, filaments: filaments.map(\.color))
        }
    }

    private func row(_ index: Int, color: String) -> some View {
        let choice = choices.indices.contains(index) ? choices[index] : .new
        let shown: String
        let title: String
        let number: Int?
        switch choice {
        case .filament(let filament) where filaments.indices.contains(filament - 1):
            shown = filaments[filament - 1].color; title = "Filament \(filament)"; number = filament
        default:
            shown = color; title = "New filament"; number = nil
        }
        return HStack(spacing: StudioSpace.x12) {
            // The file's colour: a plain chip (no number; it isn't a project filament yet).
            importChip(color, number: nil, size: StudioSize.swatchLarge)
            Text("Color \(index + 1)").studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
            Spacer(minLength: StudioSpace.x12)
            Menu {
                // Each filament with its colour, so spools of the same preset can be told apart.
                Picker("Filament", selection: Binding(get: { choice }, set: { choose($0, at: index) })) {
                    ForEach(Array(filaments.enumerated()), id: \.offset) { offset, filament in
                        Label { Text("\(offset + 1)  \(filament.name)") } icon: { swatch(filament.color) }
                            .tag(StudioImportColorChoice.filament(offset + 1))
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Picker("New", selection: Binding(get: { choice }, set: { choose($0, at: index) })) {
                    Label { Text("New filament") } icon: { swatch(color) }
                        .tag(StudioImportColorChoice.new)
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: StudioSpace.x8) {
                    importChip(shown, number: number, size: StudioSize.swatchMedium)
                    Text(title).studioFont(.value).foregroundStyle(StudioColor.textValue)
                    StudioSymbol("chevron.up.chevron.down", size: 11, relativeTo: .caption, weight: .semibold,
                                 color: StudioColor.textTertiary)
                }
                .frame(minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Color \(index + 1)")
            .accessibilityValue(title)
            .accessibilityIdentifier("import.colors.row.\(index)")
        }
        .frame(minHeight: StudioSize.minimumTarget)
    }

    /// The shared filament chip for a "#RRGGBB" / "RRGGBBAA" colour; grey when unreadable.
    private func importChip(_ hex: String, number: Int?, size: CGFloat) -> some View {
        let value = SlotColor.normalized(hex).flatMap { StudioMaterialColors.Value(hex: "#" + $0) }
            ?? StudioMaterialColors.Value(hex: "#808080")!
        return StudioFilamentChip(number: number ?? 0, color: value, size: size, showsNumber: number != nil)
            .accessibilityHidden(true)
    }

    /// A colour square for a menu item (menus draw only images, not views):
    /// the filament chip's shape (radius scaled from 7 at 26 pt) and 0.5 pt edge.
    private func swatch(_ hex: String) -> Image {
        let color = SlotColor.color(SlotColor.normalized(hex))
        let side: CGFloat = StudioSize.swatchSmall
        let radius = StudioRadius.swatch * side / StudioSize.swatchLarge
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side + 2, height: side + 2))
        let image = renderer.image { _ in
            let rect = CGRect(x: 1, y: 1, width: side, height: side)
            UIColor(color).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: radius).fill()
            UIColor.white.withAlphaComponent(0.14).setStroke()
            let edge = UIBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), cornerRadius: radius)
            edge.lineWidth = 0.5
            edge.stroke()
        }
        return Image(uiImage: image.withRenderingMode(.alwaysOriginal))
    }

    private func choose(_ choice: StudioImportColorChoice, at index: Int) {
        guard choices.indices.contains(index) else { return }
        choices[index] = choice
    }
}

/// A Form footer in the calm style: 13 pt, tertiary.
private struct StudioImportFootnote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
    }
}
