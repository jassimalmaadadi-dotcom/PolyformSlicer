import SwiftUI

/// A layer marker on the Preview slider (desktop IMSlider ticks): a pause, a
/// filament change or custom G-code at a layer's height, kept per plate in the
/// project (docs/specs/layer-tools.md §2.A).
struct StudioLayerMarker: Equatable, Identifiable, Sendable {
    enum Kind: String, Sendable { case pause, filamentChange = "filament_change", custom, template, colorChange = "color_change", unknown }

    let z: Double
    let kind: Kind
    /// 1-based, filament changes only.
    let filament: Int?
    let color: String
    let gcode: String

    var id: String { String(format: "%.4f", z) + kind.rawValue }

    init(z: Double, kind: Kind, filament: Int? = nil, color: String = "", gcode: String = "") {
        self.z = z; self.kind = kind; self.filament = filament; self.color = color; self.gcode = gcode
    }

    init?(json: [String: Any]) {
        guard let z = (json["z"] as? NSNumber)?.doubleValue, z.isFinite else { return nil }
        self.z = z
        kind = Kind(rawValue: json["type"] as? String ?? "") ?? .unknown
        filament = (json["filament"] as? NSNumber)?.intValue
        color = json["color"] as? String ?? ""
        gcode = json["gcode"] as? String ?? ""
    }

    /// The short label the slider shows next to its tick.
    var title: String {
        switch kind {
        case .pause: return "Pause"
        case .filamentChange: return filament.map { "Filament \($0)" } ?? "Filament change"
        case .custom: return "G-code"
        case .template: return "Template"
        case .colorChange: return "Color change"
        case .unknown: return "Marker"
        }
    }

    var symbol: String {
        switch kind {
        case .pause: return "pause.circle.fill"
        case .filamentChange, .colorChange: return "paintpalette.fill"
        case .custom, .template: return "chevron.left.forwardslash.chevron.right"
        case .unknown: return "mappin.circle.fill"
        }
    }

    /// The marker's layer: the nearest preview layer height (within half a layer).
    static func layer(for z: Double, in heights: [Double]) -> Int? {
        guard !heights.isEmpty else { return nil }
        var best = 0
        for (index, height) in heights.enumerated() where abs(height - z) < abs(heights[best] - z) { best = index }
        return abs(heights[best] - z) < 1e-3 ? best : nil
    }

    /// Parses a snapshot's "custom_gcode" array into markers per plate (0-based).
    static func plates(from json: Any?) -> [Int: [StudioLayerMarker]] {
        var result: [Int: [StudioLayerMarker]] = [:]
        for plate in json as? [[String: Any]] ?? [] {
            guard let index = (plate["plate"] as? NSNumber)?.intValue else { continue }
            let items = (plate["items"] as? [[String: Any]] ?? []).compactMap(StudioLayerMarker.init(json:))
            if !items.isEmpty { result[index] = items }
        }
        return result
    }
}

/// What the slider can do with markers; nil hides the marker controls.
struct StudioLayerMarkerActions {
    var markers: [StudioLayerMarker]
    var filamentCount: Int
    var add: (StudioLayerMarker.Kind, _ z: Double, _ filament: Int, _ gcode: String) -> Void
    var delete: (_ z: Double) -> Void
}

/// The slider's marker button: the flag opens Add pause / Change filament /
/// Add custom G-code; on a marked layer it shows that marker and offers
/// Change filament / Edit / Delete (desktop IMSlider add and edit menus).
struct StudioLayerMarkerButton: View {
    let height: Double
    let actions: StudioLayerMarkerActions
    @State private var editing: StudioLayerMarker?
    @State private var addingGcode = false
    @State private var gcodeText = ""

    private var marker: StudioLayerMarker? { actions.markers.first { abs($0.z - height) < 1e-3 } }

    var body: some View {
        Menu {
            if let marker {
                if marker.kind == .filamentChange && actions.filamentCount > 1 {
                    filamentMenu("Change filament")
                }
                if marker.kind == .custom {
                    Button("Edit custom G-code…", systemImage: "pencil") { gcodeText = marker.gcode; editing = marker; addingGcode = true }
                }
                Button("Delete " + marker.title, systemImage: "trash", role: .destructive) { actions.delete(marker.z) }
            } else {
                Button("Add pause", systemImage: "pause.circle") { actions.add(.pause, height, 0, "") }
                if actions.filamentCount > 1 { filamentMenu("Change filament") }
                Button("Add custom G-code…", systemImage: "chevron.left.forwardslash.chevron.right") {
                    gcodeText = ""; editing = nil; addingGcode = true
                }
            }
        } label: {
            // A flag, not a second "+": the layer step button below is the "+".
            StudioSymbol(marker?.symbol ?? "flag", size: 18, relativeTo: .body,
                         color: marker == nil ? StudioColor.textSecondary : StudioColor.warning)
        }
        // The right column's one look: a 44 pt chrome circle (StudioCanvasChrome).
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(StudioCanvasChromeButtonStyle())
        .accessibilityLabel(marker.map { "Layer marker: \($0.title)" } ?? "Add a layer marker")
        .accessibilityIdentifier("preview.layer.marker")
        .help(marker.map { $0.title + " at this layer" } ?? "Add a pause, filament change or G-code at this layer")
        .sheet(isPresented: $addingGcode) { gcodeSheet }
    }

    private func filamentMenu(_ title: String) -> some View {
        Menu(title, systemImage: "paintpalette") {
            ForEach(1...max(1, actions.filamentCount), id: \.self) { number in
                Button("Filament \(number)") { actions.add(.filamentChange, height, number, "") }
            }
        }
    }

    private var gcodeSheet: some View {
        NavigationStack {
            TextEditor(text: $gcodeText)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(StudioColor.textPrimary)
                .scrollContentBackground(.hidden)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .padding(StudioSpace.x12)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
                .padding(StudioSpace.x16)
                .accessibilityIdentifier("preview.layer.gcode")
                .navigationTitle("Custom G-code").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { addingGcode = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        // The sheet's one primary: a green capsule, not weighted like Cancel.
                        Button(editing == nil ? "Add" : "Save") {
                            let text = gcodeText
                            addingGcode = false
                            actions.add(.custom, height, 0, text)
                        }
                        .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                        .disabled(gcodeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || gcodeText.utf8.count > 65536)
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                .toolbarBackground(StudioColor.surface, for: .navigationBar)
        }
        .tint(StudioColor.textPrimary)
        .presentationBackground(StudioColor.surface)
        .presentationDetents([.medium])
    }
}
