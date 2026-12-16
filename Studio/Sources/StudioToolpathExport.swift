import Foundation
import simd

/// Desktop's File › Export › Export toolpaths as OBJ (LegacyRenderer::
/// export_toolpaths_to_obj): what Preview shows now — its layers, the move
/// slider, hidden line types and filaments, and the colour scheme — for the
/// engine's `export_toolpaths`, which writes the full-detail toolpaths from
/// the G-code (Preview itself may be simplified) as an OBJ and its .mtl.
struct StudioToolpathExportRequest: Equatable {
    /// Preview's 0-based layers, lowest and top.
    var firstLayer: Int
    var lastLayer: Int
    /// The top layer stops at this G-code line (the move slider); 0 = the whole layer.
    var lastLine: Int
    var hiddenRoles: [Int]
    var hiddenTools: [Int]
    /// "material", "feature", "object" or "range".
    var mode: String
    /// A range scheme's value (engine names), nil otherwise.
    var value: String?
    var range: [Double]
    /// RGB 0–1. Filament: one per slot then the unknown-slot colour; line
    /// type: by role; a range: desktop's ten range colours, lowest first.
    var palette: [[Double]]
    var objectLabels: [Int] = []

    var options: [String: Any] {
        var color: [String: Any] = ["mode": mode, "palette": palette, "range": range]
        if let value { color["value"] = value }
        if mode == "object" { color["object_labels"] = objectLabels }
        return ["first_layer": firstLayer, "last_layer": lastLayer, "last_line": lastLine,
                "hidden_roles": hiddenRoles, "hidden_tools": hiddenTools, "color": color]
    }

    /// The engine's name for a range scheme's value.
    static func valueName(_ mode: StudioPreviewColorMode) -> String? {
        switch mode {
        case .material, .feature, .object: return nil
        case .height: return "height"
        case .width: return "width"
        case .speed: return "speed"
        case .fan: return "fan"
        case .temperature: return "temperature"
        case .flow: return "flow"
        case .layerTime: return "layer_time"
        case .auxFan: return "aux_fan"
        }
    }

    static func resolve(colorMode: StudioPreviewColorMode, materialPalette: [SIMD4<Float>], preview: SlicePreview, layer: Int,
                        lowestLayer: Int?, hiddenRoles: Set<Int>, hiddenTools: Set<Int>, moveFraction: Double?) async throws -> Self {
        let move = try await preview.currentMove(top: layer, lowest: lowestLayer, fraction: moveFraction)
        try Task.checkCancellation()
        return Self(colorMode: colorMode, materialPalette: materialPalette, preview: preview, layer: layer,
            lowestLayer: lowestLayer, hiddenRoles: hiddenRoles, hiddenTools: hiddenTools, moveFraction: moveFraction,
            currentMoveRow: move?.sourceRow, resolvedMove: move?.row)
    }

    /// `layer` is Preview's top layer, `lowestLayer` the viewport's lowest
    /// (lower thumb or One layer), `currentMoveRow` the slice row under the
    /// tool marker while the move slider is in use.
    init(colorMode: StudioPreviewColorMode, materialPalette: [SIMD4<Float>], preview: SlicePreview, layer: Int,
         lowestLayer: Int?, hiddenRoles: Set<Int>, hiddenTools: Set<Int>, moveFraction: Double?, currentMoveRow: Int?, resolvedMove: [Double]? = nil) {
        let top = max(0, min(layer, max(preview.layerHeights.count - 1, 0)))
        firstLayer = max(0, min(lowestLayer ?? 0, top))
        lastLayer = top
        lastLine = 0
        if moveFraction != nil {
            let row = resolvedMove ?? currentMoveRow.flatMap { index in
                preview.segments.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            }
            if let row, row.count >= 19, row[18].isFinite, row[18] >= 1 {
                lastLine = Int(row[18])
            } else {
                // No selected-layer move is visible. A negative/empty range is
                // deliberate: native export reports no paths, never a full layer.
                lastLayer = top - 1
            }
        }
        self.hiddenRoles = hiddenRoles.sorted()
        self.hiddenTools = hiddenTools.sorted()
        func rgb(_ value: SIMD4<Float>) -> [Double] { [Double(value.x), Double(value.y), Double(value.z)] }
        switch colorMode {
        case .material:
            mode = "material"; value = nil; range = [0, 0]
            palette = (materialPalette.isEmpty ? [StudioMaterialColors.unavailable.renderRGBA] : materialPalette).map(rgb)
        case .object:
            mode = "object"; value = nil; range = [0, 0]
            objectLabels = preview.moveInfo?.labels ?? []
            if let info = preview.moveInfo {
                let colors = objectLabels.map { info.rgb(label: $0) } + [info.rgb(label: nil)]
                palette = colors.map { [Double($0.x), Double($0.y), Double($0.z)] }
            } else {
                palette = [rgb(StudioMaterialColors.unavailable.renderRGBA)]
            }
        case .feature:
            mode = "feature"; value = nil; range = [0, 0]
            palette = StudioViewportPalette.featurePalette.map(rgb)
        default:
            mode = "range"; value = Self.valueName(colorMode)
            let bounds = preview.ranges[colorMode] ?? 0...0
            range = [Double(bounds.lowerBound), Double(bounds.upperBound)]
            palette = StudioPreviewRangeColors.rgb.map { [Double($0.x), Double($0.y), Double($0.z)] }
        }
    }
}
