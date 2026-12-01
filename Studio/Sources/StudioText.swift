import SwiftUI
import UIKit
import CoreText

/// Desktop's Text tool: raised or engraved letters on an object, made by the
/// engine from an iOS font (spec: desktop GLGizmoEmboss, simplified for iPad:
/// flat on the top, standing on the front, or where you tap). `volumeID`
/// edits an existing text part.
struct StudioTextRequest: Identifiable, Equatable {
    let id = UUID()
    let objectID: String
    var volumeID: String? = nil
}

/// An SVG set up in its sheet, waiting for a tap on an object (its private
/// copy stays until then).
struct StudioPendingSVG: Equatable {
    let request: StudioSVGRequest
    let width: Double
    let depth: Double
    let style: StudioTextStyle
    let rotation: Double
}

/// Text set up in the sheet, waiting for a tap on an object.
struct StudioPendingText: Equatable {
    let text: String
    let font: StudioTextFont
    let size: Double
    let depth: Double
    let style: StudioTextStyle
    let rotation: Double
    let charGap: Double
}

/// A tapped surface point (world mm) and its outward normal. Plain arrays:
/// over-aligned SIMD3<Double> values crossing awaits upset the task allocator.
struct StudioSurfacePoint: Equatable, Sendable {
    var position: [Double]
    var normal: [Double]

    init(position: SIMD3<Double>, normal: SIMD3<Double>) {
        self.position = [position.x, position.y, position.z]
        self.normal = [normal.x, normal.y, normal.z]
    }

    init(position: [Double], normal: [Double]) {
        self.position = position; self.normal = normal
    }
}

/// Where new text goes.
enum StudioTextPlace: String, CaseIterable, Identifiable {
    case top, front, surface
    var id: String { rawValue }
    var title: String {
        switch self {
        case .top: return "On top"
        case .front: return "On the front"
        case .surface: return "Where I tap"
        }
    }
}

/// Readable, printable iOS fonts. The engine reads a font file, so each is
/// rebuilt from its tables (no font files ship with Studio).
enum StudioTextFont: String, CaseIterable, Identifiable, Sendable {
    case helvetica = "HelveticaNeue-Bold"
    case avenir = "AvenirNext-Heavy"
    case rounded = "ArialRoundedMTBold"
    case futura = "Futura-Bold"
    case georgia = "Georgia-Bold"
    case courier = "CourierNewPS-BoldMT"
    case marker = "MarkerFelt-Wide"
    case menlo = "Menlo-Bold"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .helvetica: return "Helvetica Neue Bold"
        case .avenir: return "Avenir Next Heavy"
        case .rounded: return "Arial Rounded Bold"
        case .futura: return "Futura Bold"
        case .georgia: return "Georgia Bold"
        case .courier: return "Courier New Bold"
        case .marker: return "Marker Felt"
        case .menlo: return "Menlo Bold"
        }
    }

    /// The font as an OpenType/TrueType file: its tables behind a fresh
    /// directory. Nil when iOS doesn't have it or won't share its tables.
    func fileData() -> Data? {
        let font = CTFontCreateWithName(rawValue as CFString, 12, nil)
        guard CTFontCopyPostScriptName(font) as String == rawValue,
              let tags = CTFontCopyAvailableTables(font, CTFontTableOptions(rawValue: 0)) else { return nil }
        var tables: [(tag: UInt32, data: Data)] = []
        for index in 0..<CFArrayGetCount(tags) {
            let tag = CTFontTableTag(truncatingIfNeeded: UInt(bitPattern: CFArrayGetValueAtIndex(tags, index)))
            if let table = CTFontCopyTable(font, tag, CTFontTableOptions(rawValue: 0)) { tables.append((tag, table as Data)) }
        }
        guard tables.contains(where: { $0.tag == 0x636D6170 }) else { return nil } // 'cmap'
        tables.sort { $0.tag < $1.tag }
        var out = Data()
        func u32(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { out.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { withUnsafeBytes(of: value.bigEndian) { out.append(contentsOf: $0) } }
        let count = tables.count
        var selector = 0
        while (1 << (selector + 1)) <= count { selector += 1 }
        let range = (1 << selector) * 16
        u32(tables.contains { $0.tag == 0x43464620 } ? 0x4F54544F : 0x00010000) // 'CFF ' → 'OTTO'
        u16(UInt16(count)); u16(UInt16(range)); u16(UInt16(selector)); u16(UInt16(count * 16 - range))
        var offset = 12 + count * 16
        for table in tables {
            u32(table.tag); u32(Self.checksum(table.data)); u32(UInt32(offset)); u32(UInt32(table.data.count))
            offset += (table.data.count + 3) & ~3
        }
        for table in tables {
            out.append(table.data)
            out.append(contentsOf: [UInt8](repeating: 0, count: (4 - table.data.count % 4) % 4))
        }
        return out
    }

    static func checksum(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0
        var word: UInt32 = 0
        for (index, byte) in data.enumerated() {
            word = (word << 8) | UInt32(byte)
            if index % 4 == 3 { sum &+= word; word = 0 }
        }
        let rest = data.count % 4
        if rest != 0 { sum &+= word << UInt32(8 * (4 - rest)) }
        return sum
    }
}

/// Raised (a part), engraved (a negative part) or a modifier, as desktop's text types.
enum StudioTextStyle: String, CaseIterable, Identifiable, Sendable {
    case raised = "part", engraved = "negative", modifier
    var id: String { rawValue }
    var title: String {
        switch self {
        case .raised: return "Raised"
        case .engraved: return "Engraved"
        case .modifier: return "Modifier"
        }
    }
}

/// Add text…: what it says, the font, how big, turned and spaced, and
/// where; or Edit text… for a text part (it stays where it is).
struct StudioTextSheet: View {
    @ObservedObject var model: StudioModel
    let objectID: String
    var volumeID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Empty, with a "Type your text" placeholder, so the row reads as a field.
    @State private var text = ""
    @State private var textFocused = false
    @ScaledMetric(relativeTo: .subheadline) private var textBodySize: CGFloat = StudioFont.body.size
    @State private var font: StudioTextFont? = .helvetica
    @State private var unavailableFont: String?
    @State private var size = "10"
    @State private var depth = "1.5"
    @State private var rotation = "0"
    @State private var spacing = "0"
    @State private var style = StudioTextStyle.raised
    @State private var place = StudioTextPlace.top
    @State private var problem: String?
    @State private var adding = false

    private var editing: StudioVolume? {
        guard let volumeID else { return nil }
        return model.objects.first { $0.id == objectID }?.volumes.first { $0.id == volumeID }
    }

    var body: some View {
        NavigationStack {
            Form {
                Group { textSections }
                    .studioFormRow()
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            .studioFormSheet()
            .safeAreaInset(edge: .top, spacing: 0) {
                if let problem {
                    StudioSheetValidationNotice(message: problem, identifier: "text.problem")
                }
            }
            .listSectionSpacing(12)
            .disabled(adding)
            .navigationTitle(volumeID != nil ? "Edit text" : "Add text").navigationBarTitleDisplayMode(.inline)
            .onAppear(perform: load)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.buttonStyle(.studioQuiet).disabled(adding)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    // The sheet's one primary: a green capsule, never weighted like Cancel.
                    Button(volumeID != nil ? "Save" : place == .surface ? "Place" : "Add") { add() }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .disabled(adding || font == nil || text.trimmingCharacters(in: .whitespaces).isEmpty)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("text.add")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .frame(idealWidth: 560, idealHeight: dynamicTypeSize.isAccessibilitySize ? 760 : 700)
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
        .interactiveDismissDisabled(adding)
    }

    @ViewBuilder private var textSections: some View {
        // The key choice first: raised letters, engraved ones or a modifier.
        Section {
            StudioTextStylePicker(selection: $style, identifier: "text.style")
        } footer: {
            if volumeID != nil { footer("The letters are made again where they are.") }
        }
        Section {
            StudioTextField(text: $text, title: "Text", identifier: "text.value",
                            contextIdentity: "text.object=\(String(reflecting: objectID));volume=\(String(reflecting: volumeID))",
                            placeholderOverride: "Type your text", bodyDisplaySize: textBodySize,
                            isFocused: $textFocused)
                .frame(minHeight: StudioSize.minimumTarget)
            StudioTextFontPicker(selection: $font)
            if font == nil, let unavailableFont {
                Text("This text uses \(unavailableFont), which isn’t available on this iPad. Choose a replacement font to edit it, or Cancel to keep it unchanged.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("text.unavailableFont")
            }
        }
        Section {
            number("Height", text: $size, id: "text.size")
            number("Depth", text: $depth, id: "text.depth")
            number("Letter spacing", text: $spacing, id: "text.spacing")
            number("Rotation", text: $rotation, unit: "°", id: "text.rotation")
        } header: {
            StudioFormHeader("Size")
        }
        if volumeID == nil {
            Section {
                StudioSegmented("Place", selection: $place,
                                options: StudioTextPlace.allCases.map { (value: $0, label: $0.title) },
                                identifierPrefix: "text.place")
                    .accessibilityIdentifier("text.place")
            } header: {
                StudioFormHeader("Place")
            } footer: {
                footer(place == .surface ? "After Place, tap the object where the text goes. It faces out from that spot."
                       : "Move, turn or resize it afterwards from its row in Objects.")
            }
        }
    }

    private func number(_ label: String, text: Binding<String>, unit: String = "mm", id: String) -> some View {
        StudioSheetNumberRow(label: label, text: text, unit: unit, identifier: id)
    }

    private func footer(_ text: String) -> some View { StudioSheetFooter(text) }

    /// Edit text… starts from the part's own text info.
    private func load() {
        guard let volume = editing, let info = volume.text else { return }
        text = info.text
        font = StudioTextFont(rawValue: info.font)
        unavailableFont = font == nil ? info.font : nil
        size = StudioPlacementFormat.text(info.size)
        depth = StudioPlacementFormat.text(info.depth)
        rotation = StudioPlacementFormat.text(info.rotation)
        spacing = StudioPlacementFormat.text(info.charGap)
        style = volume.kind == .negative ? .engraved : volume.kind == .modifier ? .modifier : .raised
    }

    private func add() {
        guard let font, !adding else { return }
        guard let height = StudioPlacementFormat.number(size), (1...300).contains(height),
              let deep = StudioPlacementFormat.number(depth), (0.1...50).contains(deep),
              let turn = StudioPlacementFormat.number(rotation), (-360...360).contains(turn),
              let gap = StudioPlacementFormat.number(spacing), (-50...50).contains(gap) else {
            problem = "Height: 1 to 300 mm. Depth: 0.1 to 50 mm. Letter spacing: −50 to 50 mm. Rotation: −360 to 360°."
            return
        }
        guard let object = model.objects.first(where: { $0.id == objectID }) else { dismiss(); return }
        if let volume = editing {
            adding = true
            Task {
                let saved = await model.editText(volume, of: object, text: text, font: font, size: height, depth: deep, style: style,
                                                 rotation: turn, charGap: gap)
                adding = false
                if saved { dismiss() } else { problem = model.error ?? "The text couldn't be changed." }
            }
            return
        }
        if place == .surface {
            model.cancelPendingPlacement()
            model.pendingText = StudioPendingText(text: text, font: font, size: height, depth: deep, style: style, rotation: turn, charGap: gap)
            dismiss()
            return
        }
        adding = true
        Task {
            let added = await model.addText(text, font: font, size: height, depth: deep, style: style,
                                            placement: place.rawValue, rotation: turn, charGap: gap, to: object)
            adding = false
            if added { dismiss() } else { problem = model.error ?? "The text couldn't be added." }
        }
    }
}

/// Render font samples as ordinary SwiftUI content. Native menu titles do
/// not preserve the per-option custom fonts on the observed iPad menu path.
private struct StudioTextFontPicker: View {
    @Binding var selection: StudioTextFont?
    @State private var presented = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button {
            // Move focus out of the editing field before presenting the chooser;
            // the existing local text bindings retain their contents.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                            to: nil, from: nil, for: nil)
            presented = true
        } label: {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        fieldTitle
                        HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x8) {
                            fieldValue
                            Spacer(minLength: 0)
                            fieldChevron
                        }
                    }
                } else {
                    HStack(spacing: StudioSpace.x8) {
                        fieldTitle
                        Spacer(minLength: StudioSpace.x12)
                        fieldValue
                        fieldChevron
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.field))
        .accessibilityLabel("Font")
        .accessibilityValue(selection?.title ?? "Choose a replacement…")
        .accessibilityIdentifier("text.font")
        .popover(isPresented: $presented) {
            VStack(spacing: 0) {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: StudioSpace.x8) {
                            Text("Font").studioFont(.sectionTitle)
                            HStack { Spacer(minLength: 0); cancelButton }
                        }
                    } else {
                        HStack(spacing: StudioSpace.x12) {
                            Text("Font").studioFont(.sectionTitle)
                            Spacer(minLength: 0)
                            cancelButton
                        }
                    }
                }
                .padding(StudioSpace.x12)
                Divider().overlay(StudioColor.divider)
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(StudioTextFont.allCases) { option in
                                Button {
                                    selection = option
                                    presented = false
                                } label: {
                                    HStack(alignment: .center, spacing: StudioSpace.x12) {
                                        VStack(alignment: .leading, spacing: StudioSpace.x4) {
                                            Text(option.title).studioFont(.body)
                                            Text("Aa Bb 123")
                                                .font(.custom(option.rawValue, size: 22, relativeTo: .body))
                                                .accessibilityHidden(true)
                                        }
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        if selection == option {
                                            StudioSymbol("checkmark", size: 16, relativeTo: .body,
                                                         weight: .semibold, color: StudioColor.accent)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .foregroundStyle(StudioColor.textPrimary)
                                    .padding(StudioSpace.x12)
                                    .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow), radius: StudioRadius.field))
                                .accessibilityLabel(option.title)
                                .accessibilityAddTraits(selection == option ? .isSelected : [])
                                .accessibilityIdentifier("text.font.option." + option.rawValue)
                                .id(option.id)
                            }
                        }
                    }
                    .accessibilityIdentifier("text.font.options")
                    .onAppear {
                        if let selection { reader.scrollTo(selection.id, anchor: .center) }
                    }
                }
            }
            .frame(minWidth: 280, idealWidth: 360, maxWidth: 440,
                   idealHeight: 520, maxHeight: 600)
            .background(StudioColor.surface)
            .presentationBackground(StudioColor.surface)
            .presentationCompactAdaptation(.sheet)
        }
    }

    private var fieldTitle: some View {
        Text("Font").studioFont(.body)
            .foregroundStyle(isEnabled ? StudioColor.textPrimary : StudioColor.textDisabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var fieldValue: some View {
        Text(selection?.title ?? "Choose a replacement…")
            .studioFont(.value)
            .foregroundStyle(isEnabled ? StudioColor.textValue : StudioColor.textDisabled)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
    }

    private var fieldChevron: some View {
        StudioSymbol("chevron.up.chevron.down", size: 11, relativeTo: .caption, weight: .semibold,
                     color: isEnabled ? StudioColor.textTertiary : StudioColor.textDisabled)
    }

    private var cancelButton: some View {
        Button("Cancel") { presented = false }
            .buttonStyle(.studioQuiet)
            .accessibilityIdentifier("text.font.cancel")
    }

}

/// A chosen SVG, copied privately, waiting for its size and place.
struct StudioSVGRequest: Identifiable, Equatable {
    let id = UUID()
    let objectID: String
    let file: URL
    let name: String
}

/// Owns only the private SVG copy created by prepareSVG. Closing a sheet
/// must not remove the input while its queued engine operation still uses it.
/// Surface placement explicitly takes over ownership through pendingSVG.
@MainActor final class StudioSVGSourceLifetime: ObservableObject {
    private let file: URL
    private let remove: (URL) -> Void
    private var inUse = false, closed = false, transferred = false, removed = false

    init(file: URL, remove: @escaping (URL) -> Void = { try? FileManager.default.removeItem(at: $0.deletingLastPathComponent()) }) {
        self.file = file; self.remove = remove
    }
    func beginUse() -> Bool {
        guard !inUse, !closed, !transferred, !removed else { return false }
        inUse = true; return true
    }
    func finishUse() { inUse = false; removeIfFinished() }
    func close() { closed = true; removeIfFinished() }
    func transferToPlacement() -> Bool {
        guard !inUse, !closed, !transferred, !removed else { return false }
        transferred = true; return true
    }
    private func removeIfFinished() {
        guard closed, !inUse, !transferred, !removed else { return }
        removed = true; remove(file)
    }
}

/// Add SVG: its width, depth, style and place (desktop's SVG tool, simplified).
@MainActor struct StudioSVGSheet: View {
    @ObservedObject var model: StudioModel
    let request: StudioSVGRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var width = "20"
    @State private var depth = "1.5"
    @State private var rotation = "0"
    @State private var style = StudioTextStyle.raised
    @State private var place = StudioTextPlace.top
    @State private var problem: String?
    @State private var adding = false
    @StateObject private var sourceLifetime: StudioSVGSourceLifetime

    init(model: StudioModel, request: StudioSVGRequest) {
        self.model = model; self.request = request
        _sourceLifetime = StateObject(wrappedValue: StudioSVGSourceLifetime(file: request.file))
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        LabeledContent("File", value: request.name)
                            .foregroundStyle(StudioColor.textPrimary)
                    }
                    Section {
                        field("Width", text: $width, id: "svg.width")
                        field("Depth", text: $depth, id: "svg.depth")
                        field("Rotation", text: $rotation, unit: "°", id: "svg.rotation")
                    } header: {
                        StudioFormHeader("Size")
                    }
                    Section {
                        // The app's light-pill segments (svg.style.part …, svg.place.top …).
                        StudioTextStylePicker(selection: $style, identifier: "svg.style")
                    } header: {
                        StudioFormHeader("Style")
                    }
                    Section {
                        StudioSegmented("Place", selection: $place,
                                        options: StudioTextPlace.allCases.map { (value: $0, label: $0.title) },
                                        identifierPrefix: "svg.place")
                            .accessibilityIdentifier("svg.place")
                    } header: {
                        StudioFormHeader("Place")
                    } footer: {
                        StudioSheetFooter(place == .surface ? "After Place, tap the object where the drawing goes. It faces out from that spot."
                                          : "Filled shapes are used; convert strokes to paths first.")
                    }
                }
                .studioFormRow()
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            .studioFormSheet()
            .safeAreaInset(edge: .top, spacing: 0) {
                if let problem {
                    StudioSheetValidationNotice(message: problem, identifier: "svg.problem")
                }
            }
            .listSectionSpacing(12)
            .disabled(adding)
            .navigationTitle("Add SVG").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.buttonStyle(.studioQuiet).disabled(adding)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    Button(place == .surface ? "Place" : "Add") { add() }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .disabled(adding).keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("svg.add")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .frame(idealWidth: 560, idealHeight: dynamicTypeSize.isAccessibilitySize ? 760 : 660)
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
        .interactiveDismissDisabled(adding)
        .onDisappear { sourceLifetime.close() }
    }

    private func field(_ label: String, text: Binding<String>, unit: String = "mm", id: String) -> some View {
        StudioSheetNumberRow(label: label, text: text, unit: unit, identifier: id)
    }

    private func add() {
        guard let wide = StudioPlacementFormat.number(width), (1...300).contains(wide),
              let deep = StudioPlacementFormat.number(depth), (0.1...50).contains(deep),
              let turn = StudioPlacementFormat.number(rotation), (-360...360).contains(turn) else {
            problem = "Width: 1 to 300 mm. Depth: 0.1 to 50 mm. Rotation: −360 to 360°."
            return
        }
        guard let object = model.objects.first(where: { $0.id == request.objectID }) else { dismiss(); return }
        if place == .surface {
            guard sourceLifetime.transferToPlacement() else { return }
            model.cancelPendingPlacement()
            model.pendingSVG = StudioPendingSVG(request: request, width: wide, depth: deep, style: style, rotation: turn)
            dismiss()
            return
        }
        guard sourceLifetime.beginUse() else { return }
        adding = true
        Task { [sourceLifetime] in
            defer { adding = false; sourceLifetime.finishUse() }
            let added = await model.addSVG(request, to: object, width: wide, depth: deep, style: style, placement: place.rawValue,
                                           rotation: turn)
            if added { dismiss() } else { problem = model.error ?? "The SVG couldn't be added." }
        }
    }
}

/// Edit SVG…: the part's drawing at a new width, depth or style, in place
/// (desktop's SVG tool on an existing part).
struct StudioSVGEditSheet: View {
    @ObservedObject var model: StudioModel
    let objectID: String
    let volumeID: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var width = "20"
    @State private var depth = "1.5"
    @State private var style = StudioTextStyle.raised
    @State private var problem: String?
    @State private var saving = false

    private var volume: StudioVolume? { model.objects.first { $0.id == objectID }?.volumes.first { $0.id == volumeID } }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        LabeledContent("Drawing", value: volume?.svg?.name ?? volume?.name ?? "SVG")
                            .foregroundStyle(StudioColor.textPrimary)
                    }
                    Section {
                        row("Width", text: $width, id: "svg.edit.width")
                        row("Depth", text: $depth, id: "svg.edit.depth")
                    } header: {
                        StudioFormHeader("Size")
                    }
                    Section {
                        StudioSegmented("Style", selection: $style,
                                        options: StudioTextStyle.allCases.map { (value: $0, label: $0.title) },
                                        identifierPrefix: "svg.edit.style")
                            .accessibilityIdentifier("svg.edit.style")
                    } footer: {
                        StudioSheetFooter("The drawing is made again where it is.")
                    }
                }
                .studioFormRow()
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            .studioFormSheet()
            .safeAreaInset(edge: .top, spacing: 0) {
                if let problem {
                    StudioSheetValidationNotice(message: problem, identifier: "svg.edit.problem")
                }
            }
            .listSectionSpacing(12)
            .disabled(saving)
            .navigationTitle("Edit SVG").navigationBarTitleDisplayMode(.inline)
            .onAppear {
                guard let volume, let info = volume.svg else { return }
                width = StudioPlacementFormat.text(info.width)
                depth = StudioPlacementFormat.text(info.depth)
                style = volume.kind == .negative ? .engraved : volume.kind == .modifier ? .modifier : .raised
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.buttonStyle(.studioQuiet).disabled(saving)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .disabled(saving).keyboardShortcut(.defaultAction).accessibilityIdentifier("svg.edit.save")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .frame(idealWidth: 520, idealHeight: dynamicTypeSize.isAccessibilitySize ? 760 : 460)
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
        .interactiveDismissDisabled(saving)
    }

    private func row(_ label: String, text: Binding<String>, id: String) -> some View {
        StudioSheetNumberRow(label: label, text: text, unit: "mm", identifier: id, keyboard: .decimalPad)
    }

    private func save() {
        guard let wide = StudioPlacementFormat.number(width), (1...300).contains(wide),
              let deep = StudioPlacementFormat.number(depth), (0.1...50).contains(deep) else {
            problem = "Width: 1 to 300 mm. Depth: 0.1 to 50 mm."
            return
        }
        guard let volume, let object = model.objects.first(where: { $0.id == objectID }) else { dismiss(); return }
        saving = true
        Task {
            let saved = await model.editSVG(volume, of: object, width: wide, depth: deep, style: style)
            saving = false
            if saved { dismiss() } else { problem = model.error ?? "The SVG couldn't be changed." }
        }
    }
}

/// Nearby label and bounded numeric editor, with the unit outside the editable
/// value. Narrow windows and accessibility text use a vertical arrangement.
struct StudioSheetNumberRow: View {
    let label: String
    @Binding var text: String
    let unit: String
    let identifier: String
    var keyboard: UIKeyboardType = .numbersAndPunctuation
    var accessibilityName: String? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var labelWidth: CGFloat = 144
    @ScaledMetric(relativeTo: .subheadline) private var valueWidth: CGFloat = 112

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: StudioSpace.x12) {
                        rowLabel.frame(width: labelWidth, alignment: .leading)
                        editor
                        Spacer(minLength: 0)
                    }
                    stacked
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
    }

    private var rowLabel: some View {
        Text(label).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(identifier + ".label")
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            rowLabel
            editor
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var editor: some View {
        HStack(spacing: StudioSpace.x8) {
            TextField(label, text: $text)
                .keyboardType(keyboard)
                .multilineTextAlignment(.trailing)
                .studioFont(.value)
                .foregroundStyle(StudioColor.textValue)
                .tint(StudioColor.textPrimary)
                .frame(width: min(valueWidth, 220))
                .frame(minHeight: StudioSize.minimumTarget)
                .padding(.horizontal, StudioSpace.x12)
                .background(StudioColor.control, in: RoundedRectangle(cornerRadius: StudioRadius.field))
                .accessibilityLabel(accessibilityName ?? label)
                .accessibilityIdentifier(identifier)
            Text(unit).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                .fixedSize()
        }
    }
}

/// A Form section footer at the calm 13 pt in `textTertiary`.
struct StudioSheetFooter: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
    }
}


/// Keep whole style names at large text instead of splitting Engraved across
/// narrow segments. Ordinary text retains the existing three-way control.
private struct StudioTextStylePicker: View {
    @Binding var selection: StudioTextStyle
    let identifier: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: StudioSpace.x4) {
                    ForEach(StudioTextStyle.allCases) { option in
                        let selected = selection == option
                        Button { selection = option } label: {
                            Text(option.title)
                                .studioFont(.footnote, weight: selected ? .semibold : .regular)
                                .foregroundStyle(selected ? StudioColor.segmentSelectedText : StudioColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, StudioSpace.x16)
                                .padding(.vertical, StudioSpace.x8)
                                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                                .background(selected ? StudioColor.segmentSelected : .clear,
                                            in: RoundedRectangle(cornerRadius: StudioRadius.control))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.control))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier(identifier + "." + StudioSegmented<StudioTextStyle>.identifierPart(option))
                    }
                }
                .padding(StudioSpace.x4)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Style")
            } else {
                StudioSegmented("Style", selection: $selection,
                                options: StudioTextStyle.allCases.map { (value: $0, label: $0.title) },
                                identifierPrefix: identifier)
            }
        }
        .accessibilityIdentifier(identifier)
    }
}

/// Validation from a toolbar action stays below that toolbar while the Form
/// scrolls or the keyboard is open. The existing draft and error text are kept.
struct StudioSheetValidationNotice: View {
    let message: String
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(message)
                .studioFont(.footnote)
                .foregroundStyle(StudioColor.dangerText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)
        }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, StudioSpace.x16)
            .padding(.vertical, StudioSpace.x8)
            .background(StudioColor.surface)
            .overlay(alignment: .bottom) {
                Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier + ".container")
    }
}
