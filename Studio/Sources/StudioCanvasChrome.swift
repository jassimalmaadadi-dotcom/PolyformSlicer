import SwiftUI
import UIKit

/// Floating canvas panels use the system glass, like Apple's own iPad apps.
struct StudioGlassPanel: ViewModifier {
    var radius: CGFloat = 18
    /// Diagnostics: STUDIO_DIAGNOSTIC_PLAIN_PANELS=1 swaps the glass for a plain
    /// panel, for measuring what the glass costs while the preview animates.
    static let disabledForDiagnostics: Bool = {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        return ProcessInfo.processInfo.environment["STUDIO_DIAGNOSTIC_PLAIN_PANELS"] == "1"
        #else
        return false
        #endif
    }()
    func body(content: Content) -> some View {
        if Self.disabledForDiagnostics {
            content.background(StudioColor.surface, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
    }
}

extension View {
}

/// Desktop "Color Scheme" choices (GCodeRenderer EViewType), in desktop's order.
enum StudioPreviewScheme: String, CaseIterable, Identifiable {
    case summary = "Summary", lineType = "Line Type", layerHeight = "Layer Height", lineWidth = "Line Width", speed = "Speed"
    case fanSpeed = "Fan Speed", auxFanSpeed = "AUX Fan Speed", temperature = "Temperature", flow = "Flow", filament = "Filament"
    case layerTime = "Layer Time", object = "Object"
    static func defaultForUsedTools(_ tools: [Int]) -> StudioPreviewScheme {
        Set(tools.filter { $0 >= 0 }).count > 1 ? .filament : .lineType
    }
    var id: String { rawValue }
    var colorMode: StudioPreviewColorMode {
        switch self {
        case .summary, .filament: return .material
        case .lineType: return .feature
        case .object: return .object
        case .layerHeight: return .height
        case .lineWidth: return .width
        case .speed: return .speed
        case .fanSpeed: return .fan
        case .auxFanSpeed: return .auxFan
        case .temperature: return .temperature
        case .flow: return .flow
        case .layerTime: return .layerTime
        }
    }
    /// The plain name shown in the "Colour by" menu.
    var title: String {
        switch self {
        case .summary: return "Summary"
        case .lineType: return "Line type"
        case .object: return "Object"
        case .layerHeight: return "Layer height"
        case .lineWidth: return "Line width"
        case .speed: return "Speed"
        case .fanSpeed: return "Fan speed"
        case .auxFanSpeed: return "AUX fan speed"
        case .temperature: return "Temperature"
        case .flow: return "Flow"
        case .filament: return "Filament"
        case .layerTime: return "Layer time"
        }
    }
    /// Desktop's legend title for a range scheme ("Speed (mm/s)"), nil otherwise.
    var rangeTitle: String? {
        switch self {
        case .layerHeight: return "Layer height (mm)"
        case .lineWidth: return "Line width (mm)"
        case .speed: return "Speed (mm/s)"
        case .fanSpeed: return "Fan speed (%)"
        case .auxFanSpeed: return "AUX fan speed (%)"
        case .temperature: return "Temperature (°C)"
        case .flow: return "Volumetric flow rate (mm³/s)"
        case .layerTime: return "Layer time (s)"
        default: return nil
        }
    }
    /// Desktop's value format for the legend (two decimals for mm, whole numbers otherwise).
    func format(_ value: Float) -> String {
        let places = self == .layerHeight || self == .lineWidth || self == .flow ? 2 : self == .layerTime ? 1 : 0
        return Double(value).formatted(.number.precision(.fractionLength(places)))
    }

    /// Desktop's tool position box (SequentialView::Marker): X, Y and Z, then
    /// the current move's value in this scheme. Line type and Filament show
    /// the position only; Speed and Layer time also for travel.
    func toolPosition(_ row: [Double]) -> (position: String, value: String?) {
        func number(_ value: Double, _ places: Int) -> String { String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), value) }
        guard row.count >= 12 else { return ("", nil) }
        let position = "X \(number(row[3], 3))   Y \(number(row[4], 3))   Z \(number(row[5], 3))"
        let extrusion = Int(row[9]) == 10
        func column(_ index: Int) -> Double? { index < row.count ? row[index] : nil }
        let value: String?
        switch self {
        case .summary, .lineType, .filament, .object: value = nil
        case .layerHeight: value = extrusion ? "Height \(number(row[11], 2))" : nil
        case .lineWidth: value = extrusion ? "Width \(number(row[10], 2))" : nil
        case .speed: value = column(12).map { "Speed \(number($0, 0))" }
        case .flow: value = extrusion ? column(15).map { "Flow \(number($0, 2))" } : nil
        case .fanSpeed: value = extrusion ? column(13).map { "Fan speed \(number($0, 0))" } : nil
        case .auxFanSpeed: value = extrusion ? column(17).map { "AUX fan speed \(number($0, 0))" } : nil
        case .temperature: value = extrusion ? column(14).map { "Temperature \(number($0, 0))" } : nil
        case .layerTime: value = column(16).map { "Layer time \(number($0, 1))" }
        }
        return (position, value)
    }

    /// Desktop's Color Scheme list for this slice: AUX fan speed only where
    /// the printer has a side fan (not the P1P, A1 or A1 mini) and the
    /// preview carries it.
    static func available(in preview: SlicePreview?, printerModel: String?) -> [StudioPreviewScheme] {
        let sideFan = !["Bambu Lab P1P", "Bambu Lab A1", "Bambu Lab A1 mini"].contains(printerModel ?? "")
        let carried = preview?.ranges[.auxFan] != nil
        return allCases.filter {
            if $0 == .object { return (preview?.moveInfo?.labels.count ?? 0) > 1 }
            return $0 != .auxFanSpeed || (sideFan && carried)
        }
    }
}

/// Desktop's Preview options (BaseRenderer Options_Colors), by move type.
enum StudioPreviewMarker: Int, CaseIterable, Identifiable {
    case wipe = 9, retract = 1, unretract = 2, seam = 3, toolChange = 4, colorChange = 5, pause = 6, customGcode = 7
    var id: Int { rawValue }
    /// Desktop's words.
    var title: String {
        switch self {
        case .wipe: return "Wipe"
        case .retract: return "Retract"
        case .unretract: return "Unretract"
        case .seam: return "Seams"
        case .toolChange: return "Filament changes"
        case .colorChange: return "Color changes"
        case .pause: return "Pauses"
        case .customGcode: return "Custom G-codes"
        }
    }
    var rgba: SIMD4<Float> {
        switch self {
        case .wipe: return SIMD4(1, 1, 0, 1)
        case .retract: return SIMD4(0.803, 0.135, 0.839, 1)
        case .unretract: return SIMD4(0.287, 0.679, 0.810, 1)
        case .seam: return SIMD4(0.9, 0.9, 0.9, 1)
        case .toolChange: return SIMD4(0.758, 0.744, 0.389, 1)
        case .colorChange: return SIMD4(0.856, 0.582, 0.546, 1)
        case .pause: return SIMD4(0.322, 0.942, 0.512, 1)
        case .customGcode: return SIMD4(0.886, 0.825, 0.262, 1)
        }
    }
    var color: Color { Color(red: Double(rgba.x), green: Double(rgba.y), blue: Double(rgba.z)) }

    /// The options a slice has something for: wipes among its moves, the rest among its markers.
    static func present(in preview: SlicePreview?) -> [StudioPreviewMarker] {
        guard let types = preview?.optionTypes else { return [] }
        return allCases.filter { types.contains($0.rawValue) }
    }
}

/// Desktop's range colours (BaseRenderer::Range_Colors), lowest value first.
enum StudioPreviewRangeColors {
    private static let hex = [0xFF00FF, 0xFF55A9, 0xFE8778, 0xFFB847, 0xFFD925, 0xFFFF00, 0xD8FF00, 0xADFF04, 0x76FF01, 0x00FF00]
    /// RGB 0–1 (the toolpath export's palette).
    static let rgb: [SIMD3<Float>] = hex.map { SIMD3(Float(($0 >> 16) & 0xFF) / 255, Float(($0 >> 8) & 0xFF) / 255, Float($0 & 0xFF) / 255) }
    static let colors: [Color] = rgb.map { Color(red: Double($0.x), green: Double($0.y), blue: Double($0.z)) }

    /// Desktop's legend rows: the ten colours with their values, highest first.
    static func rows(_ range: ClosedRange<Float>) -> [(color: Color, value: Float)] {
        let span = range.upperBound - range.lowerBound
        guard span > 0.000_001 else { return [(colors[0], range.lowerBound)] }
        return colors.indices.reversed().map { (colors[$0], range.lowerBound + span * Float($0) / Float(colors.count - 1)) }
    }
}

// MARK: - Preview state and presentation (redesign spec 2.4)

/// What the Preview shows besides the layer: hidden line types and filaments,
/// one-layer mode and the move slider. The shell keeps one of these and
/// passes it to the viewport.
struct StudioPreviewViewState: Equatable {
    /// Hidden line types (ExtrusionRole values).
    var hiddenRoles: Set<Int> = []
    /// Hidden filaments (0-based slots); they apply in the Filament scheme only.
    var hiddenTools: Set<Int> = []
    var oneLayer = false
    /// Desktop's lower thumb: the lowest layer drawn (0 = from the first).
    var lowerLayer = 0
    /// Desktop's "Show shells in preview": the plate's models, see-through.
    var showShells = false
    /// Seams start visible. Other markers stay off; an explicit toggle remains local State.
    var shownMarkers: Set<Int> = [StudioPreviewMarker.seam.rawValue]
    /// The share of the top layer's moves drawn; nil = the whole layer.
    var moveFraction: Double?
    /// Shared so manual keyboard stepping can stop the move slider's playback.
    var movesPlaying = false
    /// The slice row under the tool marker while the move slider is in use.
    var currentMove: Int?
    var currentMoveData: StudioPreviewCurrentMove?

    mutating func toggleRole(_ role: Int) {
        if hiddenRoles.contains(role) { hiddenRoles.remove(role) } else { hiddenRoles.insert(role) }
    }

    mutating func toggleTool(_ slot: Int) {
        if hiddenTools.contains(slot) { hiddenTools.remove(slot) } else { hiddenTools.insert(slot) }
    }

    /// The viewport's `lowestLayer`: the shown layer when One layer is on,
    /// else the lower thumb's layer (never above the shown one).
    func lowestLayer(at layer: Int) -> Int? { oneLayer ? layer : lowerLayer > 0 ? min(lowerLayer, layer) : nil }

    /// Equal apart from the move slider's position, Play and the current move.
    func sameExceptMoves(_ other: Self) -> Bool {
        hiddenRoles == other.hiddenRoles && hiddenTools == other.hiddenTools && oneLayer == other.oneLayer &&
            lowerLayer == other.lowerLayer && showShells == other.showShells && shownMarkers == other.shownMarkers
    }

    /// The viewport's `hiddenTools`. Filament rows hide only while the
    /// Filament scheme shows them, so nothing stays hidden out of sight.
    func drawnHiddenTools(_ scheme: StudioPreviewScheme) -> Set<Int> { scheme == .filament ? hiddenTools : [] }
}

/// Pure text and number rules of the Preview controls (StudioPreviewPresentationTests).
enum StudioPreviewPresentation {
    private static let posix = Locale(identifier: "en_US_POSIX")

    /// A layer height for speech: "2.4", "0.2", "12.48".
    static func spokenHeight(_ millimetres: Double) -> String {
        guard millimetres.isFinite else { return "0" }
        return millimetres.formatted(.number.precision(.fractionLength(1...2)).locale(posix).grouping(.never))
    }

    /// The badge's height: "2.40 mm".
    static func heightText(_ millimetres: Double) -> String {
        String(format: "%.2f mm", locale: posix, millimetres.isFinite ? millimetres : 0)
    }

    /// The layer slider's value: "Layer 12 of 240, 2.4 millimetres" (`layer` is 0-based).
    static func layerValue(layer: Int, heights: [Double], spoken: (Double) -> String = StudioPreviewPresentation.spokenHeight) -> String {
        let count = max(heights.count, 1)
        let index = min(max(layer, 0), count - 1)
        let height = heights.indices.contains(index) ? heights[index] : 0
        return "Layer \(index + 1) of \(count), \(spoken(height)) millimeters"
    }

    /// Go to layer: a typed 1-based number to a 0-based layer, kept inside the slice.
    static func layerIndex(forTyped number: Double, count: Int) -> Int {
        guard count > 0 else { return 0 }
        guard number.isFinite else { return count - 1 }
        let rounded = number.rounded()
        // Clamp before conversion: pasted finite values can exceed Int's range.
        if rounded <= 1 { return 0 }
        if rounded >= Double(count) { return count - 1 }
        return Int(rounded) - 1
    }

    /// One layer up or down (or ten with Shift), kept inside the slice.
    static func stepped(_ layer: Int, by delta: Int, count: Int) -> Int {
        min(max(layer + delta, 0), max(count - 1, 0))
    }

    /// The move slider's value.
    static func movesValue(_ fraction: Double?) -> String {
        guard let fraction else { return "Whole layer" }
        return "\(Int((min(max(fraction, 0), 1) * 100).rounded())) percent of the layer's moves"
    }

    /// Normal play: about 60 steps a second over 3 seconds. Reduce Motion: 10 % jumps once a second.
    static func playInterval(reduceMotion: Bool) -> Duration { reduceMotion ? .seconds(1) : .milliseconds(16) }

    /// The next fraction while playing; nil when the layer is complete.
    static func nextPlayFraction(_ current: Double?, reduceMotion: Bool) -> Double? {
        let value = current ?? 0
        guard value < 1 else { return nil }
        return min(1, value + (reduceMotion ? 0.1 : 1.0 / 180))
    }

    /// Bare engine codes read as words; the timelapse note is spelled out. Duplicates go.
    static func displayWarnings(_ warnings: [String]) -> [String] {
        var seen = Set<String>()
        return warnings.filter { seen.insert($0).inserted }.map { warning in
            if warning == "not_support_traditional_timelapse" {
                return "If you use timelapse for this print, traditional mode may leave surface marks. Choose Smooth mode."
            }
            if !warning.contains(" "), warning.contains("_"), warning.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                let words = warning.replacingOccurrences(of: "_", with: " ").lowercased()
                return words.prefix(1).uppercased() + words.dropFirst() + "."
            }
            return warning
        }
    }
}

struct StudioPreviewWarningTarget: Equatable {
    let members: [StudioPlate.Member]
    let heights: [ClosedRange<Double>]

    static func decode(_ warning: String, conflict: [String: Any]?, layerHeights: [Double],
                       membersNamed: (String) -> [StudioPlate.Member]) -> Self? {
        func uniqueMember(_ name: String) -> StudioPlate.Member? {
            let matches = membersNamed(name)
            return matches.count == 1 ? matches.first : nil
        }

        if let conflict, conflict["message"] as? String == warning {
            let names = [conflict["object_1"] as? String, conflict["object_2"] as? String].compactMap { $0 }
            let members = names.count == 2 && names[0] != names[1]
                ? names.filter { $0 != "WipeTower" }.compactMap(uniqueMember) : []
            let z = (conflict["height"] as? NSNumber)?.doubleValue
            let layer = (conflict["layer"] as? NSNumber)?.intValue ?? 0
            if let z, z.isFinite, let first = layerHeights.first, let last = layerHeights.last,
               z >= first - 0.001, z <= last + 0.001 { return .init(members: members, heights: [z...z]) }
            if layer > 0, layerHeights.indices.contains(layer - 1) {
                let height = layerHeights[layer - 1]
                return .init(members: members, heights: [height...height])
            }
            return members.isEmpty ? nil : .init(members: members, heights: [])
        }
        if let warning = warning.firstMatch(of: /^It seems object (.+) has (floating regions|floating cantilever|large overhangs)\. Please re-orient the object or enable support generation\.$/),
           let member = uniqueMember(String(warning.1)) {
            return .init(members: [member], heights: [])
        }

        // The pinned core emits these ranges in groups, followed by each
        // object's name. Do not infer locations from any other warning text.
        let lines = warning.split(whereSeparator: \.isNewline)
        guard lines.last == "Maybe parts of the object at these height are too thin, or the object has faulty mesh" else { return nil }
        var ranges: [ClosedRange<Double>] = []
        var group: [ClosedRange<Double>] = []
        var members: [StudioPlate.Member] = []
        for line in lines.dropLast() {
            if let match = line.firstMatch(of: /^Object can't be printed for empty layer between ([0-9.]+) and ([0-9.]+)\.$/),
               let lower = Double(match.1), let upper = Double(match.2), lower.isFinite, upper.isFinite, lower <= upper {
                group.append(lower...upper)
            } else if line.hasPrefix("Object: "), !group.isEmpty {
                if let member = uniqueMember(String(line.dropFirst("Object: ".count))), !members.contains(member) {
                    members.append(member)
                }
                ranges.append(contentsOf: group)
                group.removeAll()
            } else { return nil }
        }
        guard group.isEmpty, !ranges.isEmpty else { return nil }
        return .init(members: members, heights: ranges)
    }

    func layerRanges(in layers: [Double]) -> [ClosedRange<Int>] {
        guard let first = layers.first, let last = layers.last else { return [] }
        return heights.compactMap { range in
            guard range.upperBound >= 0, range.lowerBound <= last + 0.001 else { return nil }
            if range.lowerBound == range.upperBound {
                guard range.lowerBound >= first - 0.001,
                      let index = layers.indices.min(by: { abs(layers[$0] - range.lowerBound) < abs(layers[$1] - range.lowerBound) }) else { return nil }
                return index...index
            }
            guard range.upperBound >= first - 0.001 else { return nil }
            let lower = layers.lastIndex { $0 <= range.lowerBound + 0.001 } ?? 0
            let upper = layers.firstIndex { $0 >= range.upperBound - 0.001 } ?? (layers.count - 1)
            return min(lower, upper)...max(lower, upper)
        }
    }
}

struct StudioPreviewWarningSelection: Equatable {
    let id = UUID()
    let previewID: UUID
    let message: String
    let target: StudioPreviewWarningTarget
    let layerRanges: [ClosedRange<Int>]
}

/// Keep warnings in their own bottom-right canvas region. Native editors
/// supply measured screen rectangles; no keyboard size or position is guessed.
enum StudioPreviewWarningLayout {
    static func frame(size: CGSize, legendWidth: CGFloat, rightReserve: CGFloat,
                      bottomReserve: CGFloat, desiredHeight: CGFloat,
                      minimumHeight: CGFloat, avoiding: [CGRect]) -> CGRect {
        guard [size.width, size.height, legendWidth, rightReserve, bottomReserve,
               desiredHeight, minimumHeight].allSatisfy(\.isFinite),
              size.width > 0, size.height > 0, minimumHeight > 0 else { return .null }
        let edge = StudioCanvasInsets.edge, gap = StudioCanvasInsets.gap
        let area = CGRect(x: edge, y: edge,
                          width: max(1, size.width - edge - rightReserve),
                          height: max(1, size.height - edge - bottomReserve))
        var free = [area]
        for obstacle in avoiding where !obstacle.isNull && !obstacle.isEmpty && !obstacle.isInfinite
            && [obstacle.minX, obstacle.minY, obstacle.width, obstacle.height].allSatisfy(\.isFinite) {
            let blocked = obstacle.insetBy(dx: -gap, dy: -gap)
            // Overlapping maximal candidates preserve a free side strip across
            // multiple editor rectangles; disjoint tiles cannot recombine it.
            free = free.flatMap { rect -> [CGRect] in
                let hit = rect.intersection(blocked)
                guard !hit.isNull && !hit.isEmpty else { return [rect] }
                return [CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: hit.minY - rect.minY),
                        CGRect(x: rect.minX, y: hit.maxY, width: rect.width, height: rect.maxY - hit.maxY),
                        CGRect(x: rect.minX, y: rect.minY, width: hit.minX - rect.minX, height: rect.height),
                        CGRect(x: hit.maxX, y: rect.minY, width: rect.maxX - hit.maxX, height: rect.height)]
                    .filter { $0.width > 0 && $0.height > 0 }
            }
        }
        let minimumWidth = min(260, area.width)
        let candidates = free.filter { $0.width >= minimumWidth && $0.height >= min(minimumHeight, area.height) }
        let wantedHeight = min(320, max(minimumHeight, desiredHeight))
        let preferredWidth = min(400, max(minimumWidth, area.maxX - legendWidth - edge - gap))
        func card(in rect: CGRect) -> CGRect {
            let width = min(preferredWidth, rect.width), height = min(wantedHeight, rect.height)
            return CGRect(x: rect.maxX - width, y: rect.maxY - height, width: width, height: height)
        }
        // Prefer full readable height, then the nearest bottom-right free region.
        let chosen = candidates.min { a, b in
            func cost(_ rect: CGRect) -> CGFloat {
                let value = card(in: rect)
                return (wantedHeight - value.height) * 4 + area.maxY - value.maxY + area.maxX - value.maxX
            }
            return cost(a) < cost(b)
        }
        // The supported landscape workspace has room for a readable region.
        // A fully covered canvas has no safe placement; callers must not draw
        // through an editor. Focused UI qualification fails that named gate.
        return chosen.map(card) ?? .null
    }
}

// MARK: - Preview overlay

/// UI tests keep their own choices, while ordinary launches remember the user's choice.
enum StudioPreviewPreferences {
    static func key(_ base: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        environment["STUDIO_UI_TEST_SESSION"].map { base + "." + $0 } ?? base
    }
    // Built once: views that store these keys are created on every layer
    // step, and reading the process environment copies all of it.
    static let gcodeKey = key("preview.gcodeWindow.docked.v1")
    static let foldedKey = key("preview.legend.summary.folded.v1")
}

/// Everything over the Preview canvas (mockup Preview.dc.html): the legend
/// column top left, the layer slider on the right edge, One layer / Fit /
/// View bottom left, the move slider at the bottom, and the Slice plate card
/// when the plate has no current slice.
/// The preview's current layer (see `StudioModel.layerIndex`).
@MainActor final class StudioPreviewLayerSelection: ObservableObject {
    @Published private(set) var index = 0
    /// A drag's newest changes by key ("layer", "lower"), held while the 3D
    /// view has not yet started drawing the last published change.
    private var held: [(key: String, change: () -> Bool)] = []
    private var awaitingRender = false
    private var release: Task<Void, Never>?

    func set(_ value: Int) { if index != value { index = value } }

    /// A layer from a slider drag (see `pace`).
    func scrub(_ value: Int) {
        pace("layer") { [weak self] in
            guard let self, index != value else { return false }
            index = value
            return true
        }
    }

    /// A change from a slider drag. Touches arrive about 120 times a second
    /// and each published change redraws every reader of it, while the 3D view
    /// draws far fewer frames: so a drag publishes its newest change when the
    /// 3D view starts drawing the previous one (the slider shows the finger's
    /// layers at once). `change` returns whether it changed anything; the last
    /// change of each key is always applied.
    func pace(_ key: String, _ change: @escaping () -> Bool) {
        held.removeAll { $0.key == key }
        held.append((key, change))
        if !awaitingRender { applyHeld() }
    }

    /// The drag ended: its last changes are published now.
    func endScrub() {
        release?.cancel(); release = nil; awaitingRender = false
        let changes = held; held = []
        for item in changes { _ = item.change() }
    }

    /// The 3D view started drawing a frame.
    func renderStarted() {
        guard awaitingRender else { return }
        awaitingRender = false
        applyHeld()
    }

    private func applyHeld() {
        let changes = held; held = []
        var changed = false
        for item in changes { if item.change() { changed = true } }
        guard changed else { return }
        awaitingRender = true
        // A change that starts no frame (hidden, unchanged or failed preview)
        // must not hold the drag back.
        release?.cancel()
        release = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            self?.renderStarted()
        }
    }
}

/// Re-renders `content` when the preview layer changes, without the
/// workspace around it. Type-erased so the canvas keeps simple generic types.
struct StudioPreviewLayerReader: View {
    @ObservedObject var selection: StudioPreviewLayerSelection
    let content: () -> AnyView

    var body: some View { content() }
}

/// Preview's view state (hidden line types, One layer, the lower thumb, the
/// move slider and its current move). Only the overlay and the viewport
/// observe it: Play and the move slider change it up to 60 times a second,
/// and as the workspace's own State each change redrew the whole window.
@MainActor final class StudioPreviewStateStore: ObservableObject {
    /// Fires for every change except the move slider's position and current
    /// move, which Play changes up to 60 times a second: the overlay's legend
    /// and buttons observe this; only the move controls follow every step.
    let chrome = StudioPreviewStateSignal()
    @Published var state = StudioPreviewViewState() {
        willSet { if !newValue.sameExceptMoves(state) { chrome.objectWillChange.send() } }
    }
}

/// `StudioModel.working`, published to the views that read it.
@MainActor final class StudioWorkingState: ObservableObject {
    @Published var working = false
}

/// Re-renders `content` when the model starts or finishes an action.
struct StudioWorkingReader: View {
    @ObservedObject var state: StudioWorkingState
    let content: () -> AnyView

    var body: some View { content() }
}

/// See `StudioPreviewStateStore.chrome`.
@MainActor final class StudioPreviewStateSignal: ObservableObject {}

/// Re-renders `content` when the preview layer or the preview state changes
/// (the viewport, and the overlay's move controls).
struct StudioPreviewViewportReader: View {
    @ObservedObject var selection: StudioPreviewLayerSelection
    @ObservedObject var state: StudioPreviewStateStore
    let content: () -> AnyView

    var body: some View { content() }
}

struct StudioPreviewOverlay: View {
    @ObservedObject var model: StudioModel
    /// Not observed here: a layer step redraws only the readers below (the
    /// layer slider, the move slider's layer time, the G-code line), not the
    /// legend and the rest of the overlay (see StudioModel.layerIndex).
    let layerSelection: StudioPreviewLayerSelection
    @ObservedObject var detail: StudioPreviewDetail
    @Binding var scheme: StudioPreviewScheme
    @Binding var showTravel: Bool
    /// Read here; the overlay redraws for `chrome`, the move controls for
    /// every move step (see StudioPreviewStateStore).
    let stateStore: StudioPreviewStateStore
    @ObservedObject var chrome: StudioPreviewStateSignal
    private var state: StudioPreviewViewState {
        get { stateStore.state }
        nonmutating set { stateStore.state = newValue }
    }
    private var stateBinding: Binding<StudioPreviewViewState> {
        let store = stateStore
        return Binding(get: { store.state }, set: { store.state = $0 })
    }
    @Binding var navigationMode: StudioNavigationMode
    let tools: [Int]
    let roles: [Int]
    let colors: StudioMaterialColors
    let materialName: (Int) -> String
    let featureName: (Int) -> String
    let camera: (StudioCameraAction) -> Void
    var editFilamentPrice: (Int) -> Void = { _ in }
    /// Results and the editable settings occupy the same left-hand space.
    var showsResults = true
    var editSettings: (() -> Void)? = nil
    var occlusionChanged: (UIEdgeInsets) -> Void = { _ in }
    var stepMoves: (Int) -> Void = { _ in }
    var warningSelection: StudioPreviewWarningSelection?
    var framedWarning: UUID?
    var focusWarning: (String, UUID) -> Void = { _, _ in }
    @AppStorage(StudioPreviewPreferences.gcodeKey) private var gcodeWindow = false
    @StateObject private var gcodeLines = StudioGcodeLines()
    /// Decoded once per slice; Play redraws about 60 times a second.
    @State private var statistics: StudioSliceStatistics?
    @Environment(\.dynamicTypeSize) private var previewTypeSize
    @ScaledMetric(relativeTo: .body) private var legendWidth: CGFloat = 360
    @State private var resultsHeaderHeight: CGFloat = 68
    @State private var detailChipHeight: CGFloat = StudioSize.minimumTarget
    @State private var warningsOpen = true
    @State private var warningHeight: CGFloat = 216
    @State private var warningDesiredHeight: CGFloat = 216
    @State private var warningHeaderHeight: CGFloat = StudioSize.minimumTarget
    @State private var bottomControlsHeight: CGFloat = StudioCanvasInsets.bottomBarHeight
    @State private var viewControlsHeight: CGFloat = StudioCanvasInsets.bottomBarHeight
    @State private var viewControlsWidth: CGFloat = 280
    @State private var layerEditorBounds: [CGRect] = []
    /// Counts layer steps while full layer detail is on: the shown preview
    /// then depends on the layer, so the whole overlay redraws with it.
    @State private var detailLayerSteps = 0
    @State private var previousLayerHeights: [Double] = []

    /// One inset for every piece over the canvas, as in Prepare (fix 6).
    private static let edge: CGFloat = StudioCanvasInsets.edge
    private static let gap: CGFloat = StudioCanvasInsets.gap
    /// The layer slider's column on the right edge.
    private static let sliderColumn: CGFloat = 96
    /// Room the bottom bars take: the 52 pt baseline, its inset and a gap.
    private static let bottomReserve: CGFloat = edge + StudioCanvasInsets.bottomBarHeight + gap
    /// Top of the right column: clear of the print-sending chip at the top right.
    private static let columnTop: CGFloat = edge + StudioCanvasInsets.topCapsuleHeight + gap

    var body: some View {
        let _ = detailLayerSteps
        GeometryReader { geometry in
            let width = showsResults ? min(legendWidth, 380) : 0
            let preview = model.summary != nil ? detail.display(overview: model.preview, layer: model.layerIndex) : nil
            let warnings = preview == nil ? [] : StudioPreviewPresentation.displayWarnings(model.warnings)
            let warningOwner = model.previewWarningOwner
            let global = geometry.frame(in: .global)
            let editors = layerEditorBounds.map { $0.offsetBy(dx: -global.minX, dy: -global.minY) }
            let warningFrame = warnings.isEmpty ? CGRect.null : StudioPreviewWarningLayout.frame(
                size: geometry.size, legendWidth: width,
                rightReserve: Self.edge + Self.sliderColumn + Self.gap,
                bottomReserve: Self.edge + max(bottomControlsHeight, viewControlsHeight) + Self.gap,
                desiredHeight: warningsOpen ? warningDesiredHeight : warningHeaderHeight + 4,
                minimumHeight: warningHeaderHeight + (warningsOpen ? 64 : 4), avoiding: editors)
            let warningCrossesLegend = !warningFrame.isNull && warningFrame.minX < width + Self.edge + Self.gap
            let column = max(1, min(geometry.size.height - Self.edge - Self.bottomReserve,
                                   warningCrossesLegend ? warningFrame.minY - Self.edge - Self.gap : .infinity))
            ZStack {
                if let preview {
                    if showsResults {
                        legendColumn(width: width, maxHeight: column)
                            .padding(.leading, Self.edge).padding(.top, Self.edge)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    if preview.layerHeights.count > 1 {
                        // Pacing needs the streamed renderer's frame starts; a
                        // resident preview keeps up with every step.
                        let heights = preview.layerHeights, markers = model.layerMarkerActions(), paced = preview.stream != nil
                        let target = warningSelection?.target
                        StudioPreviewLayerReader(selection: layerSelection) {
                            AnyView(StudioLayerSlider(layer: $model.layerIndex, lower: stateBinding.lowerLayer, heights: heights,
                                                      markerActions: markers,
                                                      editorBoundsChanged: { layerEditorBounds = $0 }, scrub: paced ? layerSelection : nil,
                                                      warningRanges: warningSelection?.layerRanges ?? [],
                                                      warningHeights: target?.heights ?? []))
                        }
                            .padding(.top, rightColumnTop).padding(.bottom, Self.bottomReserve).padding(.trailing, Self.edge)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    }
                    if StudioPreviewDetailPresentation.showsChip(overview: model.preview, detailEnabled: detail.enabled) {
                        StudioPreviewDetailChip(detail: detail)
                            .frame(maxWidth: min(420, max(180, geometry.size.width - width - 2 * Self.edge - Self.gap)))
                            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { detailChipHeight = $0 }
                            .padding(.top, Self.edge).padding(.trailing, Self.edge)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    }
                } else {
                    StudioPreviewSliceCard(model: model)
                        .frame(maxWidth: 460)
                        .padding(Self.edge)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
                bottomStack(preview: preview)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { bottomControlsHeight = $0 }
                    // Right of the legend and left of the layer slider, so neither is covered.
                    .padding(.leading, preview == nil ? Self.edge : max(width, viewControlsWidth) + Self.edge + Self.gap)
                    .padding(.trailing, preview == nil ? Self.edge : Self.edge + Self.sliderColumn + Self.gap)
                    .padding(.bottom, Self.edge)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                viewButtons
                    .onGeometryChange(for: CGSize.self) { $0.size } action: {
                        viewControlsHeight = ceil($0.height)
                        viewControlsWidth = ceil($0.width)
                    }
                    .padding(.leading, Self.edge).padding(.bottom, Self.edge)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                if !warnings.isEmpty, !warningFrame.isNull {
                    StudioSliceWarnings(warnings: warnings, open: $warningsOpen, maxHeight: warningFrame.height,
                                        headerHeightChanged: { warningHeaderHeight = $0 },
                                        desiredHeightChanged: { warningDesiredHeight = min(320, $0) },
                                        targets: model.previewWarningTargets, targetsAvailable: warningOwner != nil,
                                        selection: warningSelection, framedWarning: framedWarning) { message in
                        if let warningOwner { focusWarning(message, warningOwner) }
                    }
                        .frame(width: warningFrame.width)
                        .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { warningHeight = $0 }
                        .position(x: warningFrame.midX, y: warningFrame.maxY - warningHeight / 2)
                        .zIndex(20)
                }
            }
            .onChange(of: reservedInsets(width: width, preview: preview, warningFrame: warningFrame, size: geometry.size), initial: true) { _, insets in
                occlusionChanged(insets)
            }
        }
        .background {
            StudioPreviewViewportReader(selection: layerSelection, state: stateStore) {
                AnyView(Color.clear.onChange(of: layerSelection.index) { _, _ in
                    // Unchanged writes still redraw every reader, once per slider step.
                    if state.moveFraction != nil { state.moveFraction = nil }
                    if state.currentMoveData != nil { state.currentMoveData = nil }
                    if detail.enabled { detailLayerSteps &+= 1 }
                }
                .onChange(of: stateStore.state.moveFraction) { _, _ in
                    if model.preview?.stream != nil { state.currentMoveData = nil; state.currentMove = nil }
                })
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
        .onChange(of: detail.display(overview: model.preview, layer: model.layerIndex)?.id) { _, _ in
            state.moveFraction = nil; state.currentMove = nil; state.currentMoveData = nil
        }
        .onChange(of: model.preview?.id, initial: true) { previous, _ in
            let heights = model.preview?.layerHeights ?? []
            if previous != nil, previous == model.liveSlicePreviousPreviewID,
               previousLayerHeights.indices.contains(state.lowerLayer), state.lowerLayer > 0 {
                let z = previousLayerHeights[state.lowerLayer]
                let nearest = heights.indices.min(by: { abs(heights[$0] - z) < abs(heights[$1] - z) }) ?? 0
                state.lowerLayer = min(nearest, model.layerIndex)
            } else {
                state.lowerLayer = 0
            }
            state.moveFraction = nil
            previousLayerHeights = heights
        }
        .task(id: gcodeWindow ? model.previewGcodeFile : nil) { await gcodeLines.load(gcodeWindow ? model.previewGcodeFile : nil) }
        .onChange(of: model.summary?.statisticsJSON, initial: true) { _, json in statistics = StudioSliceStatistics(json: json) }
    }

    /// Bottom centre, stacked so nothing overlaps: desktop's tool position
    /// (while the move slider is in use), the plate bar (several plates), and
    /// the move slider on the 52 pt baseline.
    private func bottomStack(preview: SlicePreview?) -> some View {
        let times = statistics, store = stateStore
        // The move controls follow every move step (Play: up to 60 a second)
        // without redrawing the legend and the rest of the overlay.
        return StudioPreviewViewportReader(selection: layerSelection, state: stateStore) { AnyView(
        VStack(spacing: StudioSpace.x8) {
            if preview != nil, store.state.moveFraction != nil, let move = store.state.currentMoveData {
                StudioToolPosition(text: scheme.toolPosition(move.row),
                                   tool: StudioPreviewMoveInfo.toolLabel(move.row, info: preview?.moveInfo))
            }
            if model.plateLayout.count > 1 {
                StudioPlatePreviewBar(model: model)
            }
            if preview != nil {
                StudioMoveSlider(fraction: stateBinding.moveFraction,
                                 layerTime: times?.layerTime(at: layerSelection.index), playing: stateBinding.movesPlaying)
                    .background {
                        // Match the layer slider's global shortcuts. Toolbar
                        // focus must not prevent stepping the rendered moves.
                        ZStack {
                            Button("") { stepMoves(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                            Button("") { stepMoves(1) }.keyboardShortcut(.rightArrow, modifiers: [])
                            Button("") { stepMoves(-10) }.keyboardShortcut(.leftArrow, modifiers: .shift)
                            Button("") { stepMoves(10) }.keyboardShortcut(.rightArrow, modifiers: .shift)
                        }
                        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
                    }
            }
        }) }
    }

    private var rightColumnTop: CGFloat {
        StudioPreviewDetailPresentation.showsChip(overview: model.preview, detailEnabled: detail.enabled)
            ? Self.edge + detailChipHeight + Self.gap : Self.columnTop
    }

    private func reservedInsets(width: CGFloat, preview: SlicePreview?, warningFrame: CGRect, size: CGSize) -> UIEdgeInsets {
        guard preview != nil else { return .zero }
        let chip = StudioPreviewDetailPresentation.showsChip(overview: model.preview, detailEnabled: detail.enabled)
        return UIEdgeInsets(top: chip ? rightColumnTop : Self.edge,
                            left: showsResults ? width + Self.edge + Self.gap : Self.edge,
                            // Keep room for the position row even while the whole layer
                            // is shown; stepping moves must not change the camera fit.
                            bottom: max(Self.bottomReserve + (model.plateLayout.count > 1 ? 60 : 0) + 64,
                                        warningFrame.isNull ? 0 : size.height - warningFrame.minY + Self.gap),
                            right: Self.edge + Self.sliderColumn + Self.gap)
    }

    private func legendColumn(width: CGFloat, maxHeight: CGFloat) -> some View {
        let displayed = detail.display(overview: model.preview, layer: model.layerIndex)
        let gcodeShown = gcodeWindow ? displayed : nil
        let gcodeReserve = gcodeShown == nil ? 0 : min(220, maxHeight * 0.35)
        let detailReserve = detail.enabled ? min(240, maxHeight * 0.30) : 0
        let gaps = (gcodeShown == nil ? 0 : StudioSpace.x8) + (detail.enabled ? StudioSpace.x8 : 0)
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                    resultsTitle
                    // Use the real available width for each action. Avoid
                    // instantiating duplicate clipped buttons for measurement.
                    let actions = previewTypeSize >= .xxLarge
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
                        : AnyLayout(HStackLayout(spacing: StudioSpace.x12))
                    actions {
                        editSettingsButton
                        savePlateButton
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
                .frame(maxWidth: .infinity, alignment: .leading)
                // On its own chrome, like every other piece over the canvas: the
                // canvas is dark in both appearances, so bare text on it was
                // dark on dark in the light appearance.
                .studioChrome(radius: StudioRadius.panel)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { resultsHeaderHeight = $0 }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("preview.results.header")
                StudioPreviewLegend(model: model, scheme: $scheme, showTravel: $showTravel, state: stateBinding,
                                    tools: Array(Set(tools).union(displayed?.extrusionTools ?? [])).sorted(),
                                    roles: Array(Set(roles).union(displayed?.extrusionRoles ?? [])).sorted(), colors: colors,
                                    materialName: materialName, featureName: featureName,
                                    maxHeight: max(1, maxHeight - resultsHeaderHeight - StudioSpace.x8 - gcodeReserve - detailReserve - gaps),
                                    displayedPreview: displayed, editFilamentPrice: editFilamentPrice)
                if detail.enabled {
                    StudioPreviewCappedScroll(maxHeight: detailReserve) {
                        StudioPreviewDetailControl(detail: detail, layer: model.layerIndex)
                    }
                }
                if let gcodeShown {
                    let store = stateStore
                    StudioPreviewCappedScroll(maxHeight: gcodeReserve) {
                        StudioPreviewViewportReader(selection: layerSelection, state: stateStore) {
                            // The current move's line, else the layer's first.
                            AnyView(StudioGcodeWindow(lines: gcodeLines, line: store.state.currentMoveData.flatMap { $0.row.count > 18 ? Int($0.row[18]) : nil }
                                ?? gcodeShown.firstGcodeLines[layerSelection.index] ?? 1))
                        }
                    }
                }
        }
        .frame(width: width, alignment: .leading)
        .frame(maxHeight: maxHeight, alignment: .top)
    }

    private var resultsTitle: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text("Print preview").studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
            Text(model.gcodeViewer == nil ? model.activePlate.displayName : "G-code file")
                .studioFont(.footnote).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
        }
    }

    /// A shortcut to the same guarded package export as Export > Sliced plate.
    /// Never offer to package the project while looking at a standalone file.
    @ViewBuilder private var savePlateButton: some View {
        if model.gcodeViewer == nil, model.canExportGcode, model.slicedPlate == model.plateLayout.active {
            Button {
                Task { await model.prepareSlicedPackageExport() }
            } label: {
                Label("Save for USB", systemImage: "externaldrive")
                    .studioFont(.footnote, weight: .semibold)
                    .foregroundStyle(StudioColor.accentText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
                    .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("preview.results.saveUSB")
            .accessibilityHint("Saves this sliced plate as a 3MF file on your iPad or a connected drive. No pairing required.")
            .disabled(!model.canExportSlicedPackage)
        }
    }

    @ViewBuilder private var editSettingsButton: some View {
        if let editSettings {
            Button(action: editSettings) {
                Label("Edit settings", systemImage: "slider.horizontal.3")
                    .studioFont(.footnote, weight: .semibold)
                    .foregroundStyle(StudioColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 2)
                    .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("preview.results.edit")
            .disabled(model.busy)
        }
    }

    /// One layer, Fit and the View menu (decision 2 keeps View) in one 52 pt
    /// chrome capsule on the bottom bars' baseline (fix 13). One layer on is a
    /// neutral selected pill, not green.
    private var viewButtons: some View {
        HStack(spacing: StudioSpace.x2) {
            let on = state.oneLayer
            Button { state.oneLayer.toggle() } label: {
                Text("One layer")
                    .studioFont(.rowLabel, weight: on ? .semibold : nil)
                    .foregroundStyle(model.preview == nil || detail.enabled ? StudioColor.textDisabled : StudioColor.textPrimary)
                    .padding(.horizontal, StudioSpace.x16)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .contentShape(Capsule())
            }
            .buttonStyle(StudioPressStyle(fill: on ? .selectedRow : .clear, capsule: true))
            .keyboardShortcut("l", modifiers: [])
            .disabled(model.preview == nil || detail.enabled)
            .accessibilityLabel("One layer")
            .accessibilityValue(on ? "On" : "Off")
            .accessibilityHint("Shows only the current layer")
            .accessibilityAddTraits(on ? .isSelected : [])
            .accessibilityIdentifier("preview.oneLayer")
            .help("Show one layer only (L)")
            StudioBarDivider()
            Button { camera(.fit) } label: {
                Text("Fit")
                    .studioFont(.rowLabel)
                    .foregroundStyle(StudioColor.textPrimary)
                    .padding(.horizontal, StudioSpace.x16)
                    .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                    .contentShape(Capsule())
            }
            .buttonStyle(StudioPressStyle(fill: .clear, capsule: true))
            .accessibilityLabel("Fit view to model")
            .accessibilityIdentifier("camera.fit")
            .help("Fit view to model")
            StudioBarDivider()
            Menu {
                Button("Isometric", systemImage: "cube") { camera(.isometric) }
                Button("Top", systemImage: "square") { camera(.top) }
                Button("Front", systemImage: "rectangle") { camera(.front) }
                Button("Underside", systemImage: "cube") { camera(.underside) }
                Divider()
                Button("Zoom in", systemImage: "plus.magnifyingglass") { camera(.zoomIn) }
                Button("Zoom out", systemImage: "minus.magnifyingglass") { camera(.zoomOut) }
                Divider()
                Picker("Drag to", selection: $navigationMode) {
                    Text("Orbit view").tag(StudioNavigationMode.orbit)
                    Text("Pan view").tag(StudioNavigationMode.pan)
                }
            } label: {
                HStack(spacing: StudioSpace.x8) {
                    Text("View")
                    Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                        .foregroundStyle(StudioColor.textSecondary)
                }
                .studioFont(.rowLabel)
                .foregroundStyle(StudioColor.textPrimary)
                .padding(.horizontal, StudioSpace.x16)
                .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(StudioPressStyle(fill: .clear, capsule: true))
            .accessibilityLabel("Camera and navigation")
            .accessibilityIdentifier("camera.menu")
        }
        .padding(StudioSpace.x4)
        .frame(minHeight: StudioCanvasInsets.bottomBarHeight)
        .studioChrome()
    }
}

// MARK: - Legend

/// Four summary facts and the colour picker stay visible. Unfolding reveals
/// the matching colour key, filament use, estimates and detail.
struct StudioPreviewLegend: View {
    @ObservedObject var model: StudioModel
    @Binding var scheme: StudioPreviewScheme
    @Binding var showTravel: Bool
    @Binding var state: StudioPreviewViewState
    let tools: [Int]
    let roles: [Int]
    let colors: StudioMaterialColors
    let materialName: (Int) -> String
    let featureName: (Int) -> String
    let maxHeight: CGFloat
    var displayedPreview: SlicePreview? = nil
    var editFilamentPrice: (Int) -> Void = { _ in }
    private var visiblePreview: SlicePreview? { displayedPreview ?? model.preview }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var decoded = DecodedStatistics()
    @State private var timeMode: StudioSliceStatistics.TimeMode = .normal
    @State private var detailsOpen = false
    @State private var moreRolesOpen = false
    /// The four-fact summary is the default; tests isolate the remembered choice.
    @AppStorage(StudioPreviewPreferences.foldedKey) private var collapsed = true
    @State private var openSections: Set<StatsSection> = [.time, .filament]
    @ScaledMetric(relativeTo: .subheadline) private var timeWidth: CGFloat = 70
    @ScaledMetric(relativeTo: .subheadline) private var percentWidth: CGFloat = 54
    /// The eye column: a 44 pt wide target at the row's end.
    @ScaledMetric(relativeTo: .subheadline) private var showWidth: CGFloat = 44

    fileprivate enum StatsSection: String { case time, filament }

    private struct StatMetric: Identifiable {
        let title: String
        let value: String
        let id: String
        init(_ title: String, _ value: String, _ id: String) { self.title = title; self.value = value; self.id = id }
    }

    /// The decoded statistics of the summary they came from, so the body
    /// does not decode the report's JSON on every layer change.
    fileprivate struct DecodedStatistics {
        var source: Data?
        var value: StudioSliceStatistics?
    }

    private static let travelColor = Color(red: 0.55, green: 0.65, blue: 0.75, opacity: 0.28)
    /// Compact read-only legend rows; accessibility sizes keep 44 pt rows.
    /// Rows you tap (the whole row is the button) are always 44 pt (`legendRowFace`).
    private static let rowHeight: CGFloat = 32
    private var rowHeight: CGFloat { stacked ? StudioSize.minimumTarget : Self.rowHeight }

    /// Accessibility sizes stack each row's numbers under its name.
    private var stacked: Bool { dynamicTypeSize.isAccessibilitySize }

    var body: some View {
        StudioPreviewCappedScroll(maxHeight: maxHeight) {
            VStack(alignment: .leading, spacing: 0) {
                totals
                header
                if !collapsed {
                    divider
                    content
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: StudioRadius.panel, style: .continuous))
        .studioPanel(radius: StudioRadius.panel)
        .onChange(of: model.summary?.statisticsJSON, initial: true) { _, json in
            decoded = DecodedStatistics(source: json, value: StudioSliceStatistics(json: json))
            if decoded.value?.offersSilentMode != true { timeMode = .normal }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preview.result")
    }

    private var header: some View {
        HStack(spacing: StudioSpace.x8) {
            Text("Color by")
                .studioFont(.rowLabel)
                .foregroundStyle(StudioColor.textMuted)
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
            StudioMenuField(title: "Color by", value: scheme.title, identifier: "preview.scheme") {
                Picker("Color by", selection: $scheme) {
                    ForEach(StudioPreviewScheme.available(in: visiblePreview, printerModel: model.effectiveSettings["printer_model"])) {
                        Text($0.title).tag($0)
                    }
                }
            }
            Button {
                withAnimation(.easeOut(duration: 0.2)) { collapsed.toggle() }
            } label: {
                StudioSymbol(collapsed ? "chevron.right" : "chevron.down", size: 13, relativeTo: .caption, weight: .semibold, color: StudioColor.textMuted)
                    .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: .clear), radius: StudioRadius.control))
            .accessibilityLabel(collapsed ? "Show legend" : "Hide legend")
            .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            .accessibilityIdentifier(collapsed ? "preview.legend.summary" : "preview.legend.fold")
            .padding(.leading, -StudioSpace.x8)
        }
        .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x12)
    }

    // MARK: Content

    private var statistics: StudioSliceStatistics? {
        let json = model.summary?.statisticsJSON
        return decoded.source == json ? decoded.value : StudioSliceStatistics(json: json)
    }

    private var activeMode: StudioSliceStatistics.TimeMode {
        statistics?.offersSilentMode == true ? timeMode : .normal
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if scheme == .object, let info = visiblePreview?.moveInfo {
                objectRows(info)
                divider
            }
            if let title = scheme.rangeTitle {
                rangeRows(title: title)
                divider
                roleTable
                filamentRows(toggles: false)
            } else if scheme == .filament {
                filamentRows(toggles: true)
                divider
                roleTable
            } else {
                roleTable
                divider
                filamentRows(toggles: false)
            }
            divider
            unfoldedSummary
            details
        }
    }

    private var divider: some View { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }

    // MARK: Range schemes

    /// Desktop's range legend: the title, then each colour with its value,
    /// highest first (one row when every move has the same value).
    private func rangeRows(title: String) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text(title).studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
            if let range = visiblePreview?.ranges[scheme.colorMode] {
                ForEach(Array(StudioPreviewRangeColors.rows(range).enumerated()), id: \.offset) { _, row in
                    HStack(spacing: StudioSpace.x8) {
                        Capsule().fill(row.color).frame(width: 18, height: 12)
                        Text(scheme.format(row.value)).studioFont(.footnote, monospacedDigits: true)
                            .foregroundStyle(StudioColor.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            } else {
                Text("This slice has no values to show. Slice again.").studioFont(.footnote).foregroundStyle(StudioColor.textMuted)
            }
        }
        .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preview.range")
    }

    // MARK: Line types

    private struct RoleRow: Identifiable {
        let role: Int
        let name: String
        let time: String
        let percent: String
        var id: Int { role }
    }

    private var roleRows: [RoleRow] {
        if let statistics, !statistics.roles.isEmpty {
            return statistics.roles.map { role in
                RoleRow(role: role.role, name: role.name.isEmpty ? featureName(role.role) : role.name,
                        time: statistics.timeText(of: role, mode: activeMode),
                        percent: statistics.percentText(of: role, mode: activeMode))
            }
        }
        return roles.map { RoleRow(role: $0, name: featureName($0), time: "", percent: "") }
    }

    private static let commonRoles: Set<Int> = [1, 2, 4, 5, 7, 8, 10, 14, 15, 18]

    private var roleTable: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !stacked {
                HStack(spacing: 0) {
                    Text("Line type").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Time").frame(width: timeWidth, alignment: .trailing)
                    Text("%").frame(width: percentWidth, alignment: .trailing)
                    Text("Show").frame(width: showWidth, alignment: .trailing)
                }
                .studioFont(.caption)
                .foregroundStyle(StudioColor.textMuted)
                .lineLimit(1)
                .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
                .accessibilityHidden(true)
            }
            ForEach(roleRows.filter { Self.commonRoles.contains($0.role) }) { row in
                roleButton(row)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("stats.feature.\(row.role)")
            }
            travelRow
            Button { moreRolesOpen.toggle() } label: {
                HStack {
                    Text("More line types").studioFont(.rowLabel)
                    Spacer()
                    StudioSymbol(moreRolesOpen ? "chevron.down" : "chevron.right", size: 13, relativeTo: .caption,
                                 color: StudioColor.textMuted)
                }
                .foregroundStyle(StudioColor.textPrimary)
                .padding(.horizontal, StudioSpace.x12)
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(StudioPressStyle(fill: .clear, radius: 0))
            .accessibilityLabel("More line types and markers")
            .accessibilityValue(moreRolesOpen ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("preview.legend.more")
            // Keep each child identity separate: a DisclosureGroup-level identifier
            // propagates to its descendants on iPadOS, masking marker controls.
            if moreRolesOpen {
                ForEach(roleRows.filter { !Self.commonRoles.contains($0.role) }) { row in roleButton(row) }
                ForEach(StudioPreviewMarker.present(in: visiblePreview)) { option in markerRow(option) }
                shellsRow
            }
        }
        .padding(.bottom, StudioSpace.x4)
    }

    /// Desktop's Preview options (Wipe, Retract, Unretract, Seams, Filament
    /// changes): a swatch, the name and an eye like every other row; off at
    /// first, except seams, which start visible.
    private func markerRow(_ option: StudioPreviewMarker) -> some View {
        let shown = state.shownMarkers.contains(option.rawValue)
        let mark = Group {
            if option == .wipe {
                swatch(option.color.opacity(0.85), size: 16)
            } else {
                Circle().fill(option.color)
                    .overlay(Circle().strokeBorder(StudioColor.swatchEdge, lineWidth: 0.75))
                    .frame(width: 12, height: 12).frame(width: 16).accessibilityHidden(true)
            }
        }
        return toggleRow(swatch: mark.opacity(shown ? 1 : 0.25), name: option.title, shown: shown,
                         identifier: "preview.option.\(option.rawValue)",
                         hint: shown ? "Hides these markers" : "Shows these markers") {
            if shown { state.shownMarkers.remove(option.rawValue) } else { state.shownMarkers.insert(option.rawValue) }
        }
        .accessibilityAddTraits(shown ? .isSelected : [])
    }

    /// A legend row whose eye shows or hides something other than a line type
    /// (Travel, the markers, Shells): the same face and value as the line types.
    private func toggleRow<Swatch: View>(swatch: Swatch, name: String, time: String = "", percent: String = "",
                                         shown: Bool, identifier: String, hint: String,
                                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            legendRowFace(swatch: swatch, name: name, time: time, percent: percent, hidden: !shown)
        }
        .buttonStyle(StudioPressStyle(fill: .clear, radius: 0))
        .accessibilityLabel(([name] + [time, percent].filter { !$0.isEmpty }).joined(separator: ", "))
        .accessibilityValue(shown ? "shown" : "hidden")
        .accessibilityHint(hint)
        .accessibilityIdentifier(identifier)
    }

    private func roleButton(_ row: RoleRow) -> some View {
        let hidden = state.hiddenRoles.contains(row.role)
        let details = [row.time, row.percent].filter { !$0.isEmpty }
        return Button { state.toggleRole(row.role) } label: {
            legendRowFace(swatch: roleMark(row.role).opacity(hidden ? 0.25 : 1),
                          name: row.name, time: row.time, percent: row.percent, hidden: hidden)
        }
        .buttonStyle(StudioPressStyle(fill: .clear, radius: 0))
        .accessibilityLabel(([row.name] + details).joined(separator: ", "))
        .accessibilityValue(hidden ? "hidden" : "shown")
        .accessibilityHint(hidden ? "Shows these lines" : "Hides these lines")
        .accessibilityIdentifier("preview.legend.role.\(row.role)")
    }

    /// Swatch · name · time · % · eye (stacked at accessibility sizes).
    private func legendRowFace<Swatch: View>(swatch: Swatch, name: String, time: String, percent: String,
                                             hidden: Bool, multilineDetails: Bool = false) -> some View {
        let text = hidden ? StudioColor.textMuted : StudioColor.textPrimary
        let eye = StudioSymbol(hidden ? "eye.slash" : "eye", size: 16, relativeTo: .subheadline,
                               color: hidden ? StudioColor.iconOff : StudioColor.textSecondary)
        return Group {
            if stacked || multilineDetails {
                HStack(alignment: .top, spacing: StudioSpace.x12) {
                    swatch.padding(.top, 4)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).studioFont(.rowLabel).foregroundStyle(text)
                            .fixedSize(horizontal: false, vertical: true)
                        if !time.isEmpty || !percent.isEmpty {
                            Text([time, percent].filter { !$0.isEmpty }.joined(separator: " · "))
                                .studioFont(.footnote).monospacedDigit().foregroundStyle(StudioColor.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                    eye
                }
                .padding(.vertical, StudioSpace.x8)
            } else {
                HStack(spacing: 0) {
                    swatch.padding(.trailing, StudioSpace.x12)
                    Text(name).studioFont(.rowLabel).foregroundStyle(text)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Text(time).frame(width: timeWidth, alignment: .trailing)
                    Text(percent).frame(width: percentWidth, alignment: .trailing)
                    eye.frame(width: showWidth, alignment: .trailing)
                }
                .studioFont(.rowLabel)
                .monospacedDigit()
                .foregroundStyle(text)
                .lineLimit(1)
            }
        }
        .padding(.horizontal, StudioSpace.x12)
        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// Desktop's Show shells in preview: the models over the toolpaths, see-through.
    private var shellsRow: some View {
        let shown = state.showShells
        let icon = Image(systemName: "cube.transparent").font(.system(size: 13)).frame(width: 16)
            .foregroundStyle(shown ? StudioColor.textPrimary : StudioColor.textMuted).accessibilityHidden(true)
        return toggleRow(swatch: icon, name: "Shells", shown: shown, identifier: "preview.shells",
                         hint: "Shows the models see-through over their toolpaths") { state.showShells.toggle() }
    }

    /// Travel (`preview.travel`) is off by default, as on the desktop.
    private var travelRow: some View {
        let time = statistics?.travelTimeText(activeMode) ?? ""
        let percent = statistics?.travelPercentText(activeMode) ?? ""
        return toggleRow(swatch: swatch(Self.travelColor, size: 16).opacity(showTravel ? 1 : 0.25), name: "Travel",
                         time: time, percent: percent, shown: showTravel, identifier: "preview.travel",
                         hint: showTravel ? "Hides travel moves" : "Shows travel moves") { showTravel.toggle() }
    }

    /// A line type's mark matches the render (fix 13): its colour chip only
    /// while the toolpaths are coloured by line type; otherwise (Summary draws
    /// filament colours, ranges draw their scale) a neutral bullet.
    @ViewBuilder private func roleMark(_ role: Int) -> some View {
        if scheme == .lineType {
            swatch(StudioViewportPalette.feature(role), size: 16)
        } else {
            Circle().fill(StudioColor.textTertiary).frame(width: 6, height: 6)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
        }
    }

    private func swatch(_ color: Color, size: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: StudioRadius.chip * size / StudioSize.swatchLarge, style: .continuous)
            .fill(color).frame(width: size, height: size)
            .overlay(RoundedRectangle(cornerRadius: StudioRadius.chip * size / StudioSize.swatchLarge, style: .continuous)
                .strokeBorder(StudioColor.swatchEdge, lineWidth: 0.5))
            .accessibilityHidden(true)
    }

    private func objectRows(_ info: StudioPreviewMoveInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(info.labels, id: \.self) { label in
                objectRow(info, label: label)
            }
            objectRow(info, label: nil)
        }
        .padding(.horizontal, StudioSpace.x12)
        .padding(.vertical, StudioSpace.x8)
    }

    private func objectRow(_ info: StudioPreviewMoveInfo, label: Int?) -> some View {
        let color = info.rgb(label: label)
        return HStack(spacing: StudioSpace.x12) {
            swatch(Color(red: Double(color.x), green: Double(color.y), blue: Double(color.z)), size: 16)
            Text(label.map { "Object ID \($0)" } ?? "Unlabelled paths")
                .studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
        }
        .frame(minHeight: rowHeight)
    }

    // MARK: Filaments

    private struct ToolRow: Identifiable {
        let number: Int
        let slot: Int
        let name: String
        let usage: String
        let value: StudioMaterialColors.Value
        var id: Int { number }
    }

    private func extrusionTime(_ slot: Int) -> String? {
        guard let row = visiblePreview?.moveInfo?.filament(slot) else { return nil }
        let seconds = activeMode == .silent ? row.silent_extrusion_s : row.extrusion_s
        return StudioSliceStatistics.extrusionTimeText(seconds)
    }

    private var toolRows: [ToolRow] {
        if let statistics, !statistics.filaments.isEmpty {
            return statistics.filaments.map { filament in
                let usage = statistics.headline(filament)
                let value = colors.value(at: filament.slot)
                return ToolRow(number: filament.index, slot: filament.slot, name: materialName(filament.slot),
                               usage: usage.lengthText + " · " + usage.weightText, value: value)
            }
        }
        return tools.map { ToolRow(number: $0 + 1, slot: $0, name: materialName($0), usage: "", value: colors.value(at: $0)) }
    }

    private func filamentRows(toggles: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(toolRows) { row in
                let time = extrusionTime(row.slot)
                let details = [row.usage, time ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
                Group {
                    if toggles {
                        let hidden = state.hiddenTools.contains(row.slot)
                        Button { state.toggleTool(row.slot) } label: {
                            legendRowFace(swatch: filamentMark(row)
                                              .opacity(hidden ? 0.25 : 1),
                                          name: row.name, time: details, percent: "", hidden: hidden, multilineDetails: true)
                        }
                        .buttonStyle(StudioPressStyle(fill: .clear, radius: 0))
                        .accessibilityLabel("Filament \(row.number), \(row.name)" + (details.isEmpty ? "" : ", " + details))
                        .accessibilityValue(hidden ? "hidden" : "shown")
                        .accessibilityHint(hidden ? "Shows this filament's lines" : "Hides this filament's lines")
                        .accessibilityIdentifier("preview.legend.tool.\(row.number)")
                    } else {
                        HStack(spacing: StudioSpace.x12) {
                            filamentMark(row)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.name).studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                                    .lineLimit(stacked ? nil : 1)
                                if let time {
                                    Text(time).studioFont(.footnote).monospacedDigit().foregroundStyle(StudioColor.textSecondary)
                                }
                                if stacked && !row.usage.isEmpty {
                                    Text(row.usage).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if !row.usage.isEmpty && !stacked {
                                Text(row.usage).studioFont(.rowLabel).monospacedDigit()
                                    .foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                            }
                        }
                        .padding(.horizontal, StudioSpace.x12)
                        .frame(minHeight: rowHeight)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Filament \(row.number), \(row.name)")
                        .accessibilityValue(details)
                    }
                }
                .accessibilityIdentifier("stats.filament.\(row.number)")
            }
        }
        .padding(.vertical, StudioSpace.x8)
    }

    // MARK: Totals and details

    private var missingPrices: [Int] {
        StudioSliceStatistics.missingPriceSlots(statistics: statistics, tools: tools,
                                               serializedPrices: model.effectiveSettings["filament_cost"],
                                               canEditPrices: model.gcodeViewer == nil)
    }

    private var costLabel: String {
        statistics?.reportedCost == nil ? "Estimated cost" : "Cost (currency not set)"
    }

    private var costText: String {
        if model.gcodeViewer != nil, statistics?.reportedCost == nil { return "Unavailable" }
        return StudioSliceStatistics.approximateCostText(statistics?.reportedCost, missingPriceSlots: missingPrices)
    }

    private var totals: some View {
        let time = statistics.map { StudioSliceStatistics.shortTime($0.estimate(activeMode).total) }
            ?? model.summary.map { StudioSliceStatistics.shortTime(Float($0.estimatedSeconds)) } ?? "—"
        let items = [StatMetric("Time", time, "stats.summary.time"),
                     StatMetric("Filament", statistics?.totals.used.weightText ?? "—", "stats.summary.filament"),
                     StatMetric("Layers", model.summary.map { String($0.layers) } ?? "—", "stats.summary.layers"),
                     StatMetric(costLabel, costText, "stats.summary.cost")]
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: stacked ? 1 : 2),
                         alignment: .leading, spacing: StudioSpace.x12) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 1)
                    if item.id == "stats.summary.cost", let slot = missingPrices.first {
                        Button { editFilamentPrice(slot) } label: {
                            HStack(spacing: StudioSpace.x4) {
                                Text("Add price")
                                Image(systemName: "chevron.right").imageScale(.small)
                            }
                        }
                            .studioFont(.statValue)
                            .frame(minHeight: StudioSize.minimumTarget, alignment: .topLeading)
                            .accessibilityHint("Edit the price of filament \(slot + 1), \(materialName(slot))")
                            .accessibilityIdentifier("preview.cost.addPrice")
                    } else {
                        Text(item.value).studioFont(.statValue).foregroundStyle(StudioColor.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: item.id == "stats.summary.cost" && !missingPrices.isEmpty ? .contain : .combine)
                .accessibilityIdentifier(item.id)
            }
        }
        .padding(StudioSpace.x12)
    }

    private var unfoldedSummary: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            if let stats = statistics {
                if stats.totals.flushed.grams > 0 {
                    statRow("Flushed", stats.totals.flushed.weightText, id: "stats.summary.flushed")
                }
                if stats.totals.tower.grams > 0 {
                    statRow("Prime tower", stats.totals.tower.weightText, id: "stats.summary.tower")
                }
                TimelineView(.everyMinute) { context in
                    let finish = context.date.addingTimeInterval(Double(stats.estimate(activeMode).total))
                    statRow("Finish if started now", finish.formatted(date: .omitted, time: .shortened), id: "stats.summary.finish")
                }
                if stats.offersSilentMode {
                    StudioSegmented("Time estimate", selection: $timeMode,
                                    options: StudioSliceStatistics.TimeMode.allCases.map { (value: $0, label: $0.title) },
                                    identifierPrefix: "stats.time.mode")
                }
                ForEach(missingPrices, id: \.self) { slot in
                    Button { editFilamentPrice(slot) } label: {
                        HStack(spacing: StudioSpace.x4) {
                            Text("Add price · Filament \(slot + 1)")
                            Image(systemName: "chevron.right").imageScale(.small)
                        }
                    }
                        .frame(minHeight: StudioSize.minimumTarget)
                        .accessibilityIdentifier("preview.cost.addPrice.\(slot)")
                }
            }
        }
        .studioFont(.footnote)
        .padding(StudioSpace.x12)
    }

    @ViewBuilder private func filamentMark(_ row: ToolRow) -> some View {
        if scheme == .filament || scheme == .summary {
            // Prepare's numbered chip: two spools of the same name and colour stay apart.
            StudioFilamentChip(number: row.number, color: row.value, size: 22, materialName: row.name)
                .accessibilityHidden(true)
        } else {
            Text(String(row.number)).studioFont(.caption).foregroundStyle(StudioColor.textSecondary).frame(width: 22)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            Button { withAnimation(.snappy) { detailsOpen.toggle() } } label: {
                HStack(spacing: StudioSpace.x8) {
                    StudioSymbol("chevron.right", size: 12, relativeTo: .caption, weight: .semibold, color: StudioColor.textMuted)
                        .rotationEffect(.degrees(detailsOpen ? 90 : 0))
                    Text("Print breakdown").studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, StudioSpace.x12)
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(StudioPressStyle(fill: .clear, radius: 0))
            .accessibilityLabel("Print breakdown")
            .accessibilityValue(detailsOpen ? "Expanded" : "Collapsed")
            .accessibilityHint("Time estimate, filament table, cost and grouping")
            .accessibilityIdentifier("preview.details")
            if detailsOpen {
                VStack(alignment: .leading, spacing: StudioSpace.x12) {
                    if let statistics {
                        timeSection(statistics)
                        filamentSection(statistics)
                    }
                    if let routing = model.completedRouting { grouping(routing) }
                    StudioAllPlatesSummary(model: model)
                    if model.preview?.sampled == true {
                        Text("The overview is simplified. Turn on full layer detail to inspect every move. The print keeps full detail.")
                            .studioFont(.caption).foregroundStyle(StudioColor.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, StudioSpace.x12).padding(.bottom, StudioSpace.x12)
            }
        }
    }

    private func isOpen(_ section: StatsSection) -> Bool { openSections.contains(section) }

    private func sectionHeader(_ section: StatsSection, title: String, value: String) -> some View {
        let open = isOpen(section)
        let state = open ? "Expanded" : "Collapsed"
        return Button {
            withAnimation(.snappy) { if open { openSections.remove(section) } else { openSections.insert(section) } }
        } label: {
            HStack(spacing: StudioSpace.x8) {
                StudioSymbol("chevron.right", size: 12, relativeTo: .caption, weight: .semibold, color: StudioColor.textMuted)
                    .rotationEffect(.degrees(open ? 90 : 0))
                Text(title).studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary).lineLimit(2)
                Spacer(minLength: StudioSpace.x8)
                Text(value).studioFont(.value).foregroundStyle(StudioColor.textValue).lineLimit(1)
            }
            .frame(minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.field))
        .accessibilityLabel(title)
        .accessibilityValue(value.isEmpty ? state : "\(value), \(state)")
        .accessibilityIdentifier("stats.section.\(section.rawValue)")
    }

    private func statRow(_ title: String, _ value: String, id: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x8) {
            Text(title).foregroundStyle(StudioColor.textMuted).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: StudioSpace.x8)
            Text(value).monospacedDigit().foregroundStyle(StudioColor.textPrimary).lineLimit(1)
        }
        .studioFont(.footnote)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    /// The desktop "Total Estimation" block.
    @ViewBuilder
    private func timeSection(_ stats: StudioSliceStatistics) -> some View {
        let mode = activeMode
        let estimate = stats.estimate(mode)
        if stats.times.normal.total > 0 {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                sectionHeader(.time, title: stats.estimationTitle(lineType: scheme == .lineType, mode: mode),
                              value: StudioSliceStatistics.shortTime(estimate.total))
                if isOpen(.time) {
                    statRow("Total filament", stats.totals.used.lengthText + "  " + stats.totals.used.weightText,
                            id: "stats.time.total-filament")
                    statRow("Model filament", stats.totals.modelFilament.lengthText + "  " + stats.totals.modelFilament.weightText,
                            id: "stats.time.model-filament")
                    statRow(costLabel, costText, id: "stats.time.cost")
                    if let prepare = stats.prepareText(mode) {
                        statRow(stats.prepareTitle, prepare, id: "stats.time.prepare")
                    }
                    statRow("Model printing time", StudioSliceStatistics.shortTime(estimate.modelPrinting), id: "stats.time.model")
                    statRow("Total time", StudioSliceStatistics.shortTime(estimate.total), id: "stats.time.total")
                    if let range = stats.layerTimeRange {
                        statRow("Layer time", StudioSliceStatistics.shortTime(range.lowerBound) + " – "
                                + StudioSliceStatistics.shortTime(range.upperBound), id: "stats.time.layer")
                    }
                }
            }
        }
    }

    /// The desktop Filament table: per filament Model / Support / Flushed /
    /// Tower (only the columns in use) and Total, change times and cost.
    private func filamentSection(_ stats: StudioSliceStatistics) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            sectionHeader(.filament, title: "Filament", value: stats.totals.used.weightText)
            if isOpen(.filament) {
                ForEach(stats.filaments) { filament in
                    VStack(alignment: .leading, spacing: 2) {
                        usageRow("Filament \(filament.index), " + materialName(filament.slot),
                                 usage: stats.headline(filament), id: "stats.filament.table.\(filament.index)", strong: false)
                        breakdownRows(stats.breakdown(filament), id: "stats.filament.\(filament.index)")
                    }
                }
                if stats.filaments.count > 1 {
                    usageRow("Total", usage: stats.totalHeadline, id: "stats.filament.total", strong: true)
                    breakdownRows(stats.breakdown(nil), id: "stats.filament.total")
                }
                statRow("Filament changes", "\(stats.filamentChanges)", id: "stats.filament.changes")
                statRow(costLabel, costText, id: "stats.filament.cost")
            }
        }
    }

    private func usageRow(_ title: String, usage: StudioSliceStatistics.Usage, id: String, strong: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x8) {
            Text(title).studioFont(.footnote, weight: strong ? .semibold : nil).foregroundStyle(StudioColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: StudioSpace.x4)
            Text(usage.lengthText + "  " + usage.weightText).studioFont(.footnote).monospacedDigit()
                .foregroundStyle(StudioColor.textPrimary).lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(usage.lengthText + ", " + usage.weightText)
        .accessibilityIdentifier(id)
    }

    private func breakdownRows(_ rows: [StudioSliceStatistics.Line], id: String) -> some View {
        ForEach(rows) { row in
            HStack(alignment: .firstTextBaseline, spacing: StudioSpace.x8) {
                Text(row.title).padding(.leading, StudioSpace.rowIndent)
                Spacer(minLength: StudioSpace.x4)
                Text(row.usage.lengthText + "  " + row.usage.weightText).monospacedDigit().lineLimit(1)
            }
            .studioFont(.caption)
            .foregroundStyle(StudioColor.textMuted)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.title)
            .accessibilityValue(row.usage.lengthText + ", " + row.usage.weightText)
            .accessibilityIdentifier(id + "." + row.title.lowercased())
        }
    }

    private func grouping(_ routing: StudioCompletedRouting) -> some View {
        let sides = Set(routing.materials.flatMap { $0.nozzles.map(\.extruder) }).sorted()
        return VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack {
                Text("Filament grouping").studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                Spacer()
                Text(routing.mode.title).studioFont(.caption).foregroundStyle(StudioColor.textMuted)
            }
            HStack(alignment: .top, spacing: StudioSpace.x8) {
                ForEach(sides.isEmpty ? [1, 2] : sides, id: \.self) { side in
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        Text(model.selection.nozzleConfiguration.count == 2 ? (side == 1 ? "Left nozzle" : "Right nozzle") : "Nozzle \(side)")
                            .studioFont(.caption).foregroundStyle(StudioColor.textMuted)
                        HStack(spacing: StudioSpace.x4) {
                            ForEach(routing.materials.filter { $0.nozzles.contains { $0.extruder == side } }) { material in
                                StudioFilamentChip(number: material.id, color: colors.value(at: material.id - 1), size: 24)
                            }
                        }
                        .frame(minHeight: 24)
                    }
                    .padding(StudioSpace.x8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile))
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preview.completed-routing")
    }
}

/// Short dock cards keep their natural height. Once capped, their entire
/// contents scroll together, including the summary and colour picker.
private struct StudioPreviewCappedScroll<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { contentHeight = $0 }
        }
        .scrollIndicators(.automatic)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(max(1, maxHeight), contentHeight > 0 ? contentHeight : max(1, maxHeight)))
    }
}

// MARK: - Warnings

/// Independent Preview warning card. Its full messages scroll within a bounded body.
struct StudioSliceWarnings: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let warnings: [String]
    @Binding var open: Bool
    var maxHeight: CGFloat = 240
    var headerHeightChanged: (CGFloat) -> Void = { _ in }
    var desiredHeightChanged: (CGFloat) -> Void = { _ in }
    var targets: [String: StudioPreviewWarningTarget] = [:]
    var targetsAvailable = false
    var selection: StudioPreviewWarningSelection?
    var framedWarning: UUID?
    var focus: (String) -> Void = { _ in }
    @State private var contentHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = StudioSize.minimumTarget

    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            Button {
                if reduceMotion { open.toggle() }
                else { withAnimation(.snappy) { open.toggle() } }
            } label: {
                HStack(spacing: StudioSpace.x8) {
                    StudioSymbol("exclamationmark.triangle.fill", size: 16, relativeTo: .subheadline,
                                 color: StudioColor.warning)
                    Text(warnings.count == 1 ? "1 warning" : "\(warnings.count) warnings")
                        .studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                    Spacer(minLength: StudioSpace.x8)
                    StudioSymbol(open ? "chevron.up" : "chevron.down", size: 12, relativeTo: .caption, weight: .semibold,
                                 color: StudioColor.textMuted)
                }
                .padding(.horizontal, StudioSpace.x12)
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(StudioPressStyle(fill: .clear, radius: StudioRadius.panel))
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("preview.warnings.toggle")
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: {
                headerHeight = $0; headerHeightChanged($0); desiredHeightChanged($0 + contentHeight + 24)
            }
            if open {
                StudioPreviewCappedScroll(maxHeight: max(1, maxHeight - headerHeight - 24)) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(warnings.enumerated()), id: \.offset) { index, warning in
                            if index > 0 {
                                Rectangle().fill(StudioColor.textTertiary.opacity(0.45))
                                    .frame(height: 1)
                                    .padding(.vertical, StudioSpace.x12)
                                    .accessibilityHidden(true)
                            }
                            HStack(alignment: .center, spacing: StudioSpace.x8) {
                                Text(warning).studioFont(.footnote).foregroundStyle(StudioColor.textPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .accessibilityIdentifier("preview.warning.\(index)")
                                if let target = targets[warning] {
                                    let selected = selection?.message == warning
                                    StudioWarningViewfinder(label: target.members.isEmpty ? "Show affected layers" : "Show affected model",
                                        identifier: "preview.warning.focus.\(index)", selected: selected,
                                        framed: selected && framedWarning == selection?.id ? framedWarning : nil) { focus(warning) }
                                        .disabled(!targetsAvailable)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: {
                        contentHeight = $0; desiredHeightChanged(headerHeight + $0 + 24)
                    }
                }
                .accessibilityIdentifier("preview.warnings.content")
                .padding(.horizontal, StudioSpace.x12).padding(.bottom, StudioSpace.x12)
            }
        }
        .padding(.vertical, StudioSpace.x2)
        .studioPanel(radius: StudioRadius.panel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preview.warnings")
    }
}

private struct StudioWarningViewfinder: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let label: String
    let identifier: String
    let selected: Bool
    let framed: UUID?
    let action: () -> Void
    @State private var pulse = 0

    var body: some View {
        Button(action: action) {
            Image(systemName: "viewfinder")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(selected ? StudioColor.warning : StudioColor.textSecondary)
                .symbolEffect(.pulse, options: .nonRepeating, value: pulse)
                .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onChange(of: framed) { _, new in if new != nil, !reduceMotion { pulse &+= 1 } }
    }
}

// MARK: - Project import notes

/// What opening the project changed or left out (`StudioImportNote`), under
/// Prepare's toolbar: a calm note, not a warning. One line; Details lists the
/// notes and exactly which settings they mean; ✕ puts it away for this
/// project (Project menu › Project notes brings it back).
/// Identifiers: `project.notes`, `.headline`, `.details`, `.dismiss`, `.content`,
/// `project.note.N` and `project.note.N.setting.M`.
struct StudioImportNotesCard: View {
    let notes: [StudioImportNote]
    /// Opened from the project menu: details show at once.
    let startsOpen: Bool
    /// A setting's plain name (`StudioModel.settingTitle`).
    let title: (String) -> String
    let dismiss: () -> Void
    @State private var open: Bool

    /// The details scroll past this height; the canvas stays in view.
    private static let maxDetailHeight: CGFloat = 300

    init(notes: [StudioImportNote], startsOpen: Bool = false, title: @escaping (String) -> String,
         dismiss: @escaping () -> Void) {
        self.notes = notes
        self.startsOpen = startsOpen
        self.title = title
        self.dismiss = dismiss
        _open = State(initialValue: startsOpen)
    }

    /// Details add something beyond the headline: more notes, or settings.
    private var hasDetails: Bool { notes.count > 1 || notes.contains { !$0.settings.isEmpty } }

    var body: some View {
        let headline = StudioImportNote.headline(notes)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: StudioSpace.x4) {
                HStack(spacing: StudioSpace.x8) {
                    StudioSymbol("info.circle", size: 16, relativeTo: .subheadline, color: StudioColor.textSecondary)
                    Text(headline)
                        .studioFont(.rowLabel)
                        .foregroundStyle(StudioColor.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, StudioSpace.x8)
                .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(notes.count == 1 ? "Project note: " + headline : headline)
                .accessibilityIdentifier("project.notes.headline")
                if hasDetails {
                    StudioNoticeTextButton(open ? "Hide" : "Details", identifier: "project.notes.details") {
                        withAnimation(.snappy) { open.toggle() }
                    }
                    .accessibilityLabel(open ? "Hide details" : "Show details")
                    .accessibilityValue(open ? "Expanded" : "Collapsed")
                }
                StudioIconButton("Dismiss project notes", symbol: "xmark", tint: StudioColor.textTertiary,
                                 identifier: "project.notes.dismiss", action: dismiss)
            }
            .padding(.leading, StudioSpace.x16)
            .padding(.trailing, StudioSpace.x2)
            if open && hasDetails {
                StudioPreviewCappedScroll(maxHeight: Self.maxDetailHeight) { details }
                    .accessibilityIdentifier("project.notes.content")
                    .padding(.horizontal, StudioSpace.x16)
                    .padding(.bottom, StudioSpace.x12)
            }
        }
        .studioChrome(radius: StudioRadius.panel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("project.notes")
        .onChange(of: startsOpen) { _, requested in if requested { open = true } }
    }

    /// Each note (its own message when there are several), why settings are
    /// listed, then the settings by name with what happened to each.
    private var details: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            ForEach(Array(notes.enumerated()), id: \.offset) { index, note in
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    if notes.count > 1 {
                        Text(note.message)
                            .studioFont(.footnote, weight: .semibold)
                            .foregroundStyle(StudioColor.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("project.note.\(index)")
                    }
                    if let explanation = note.explanation {
                        Text(explanation)
                            .studioFont(.footnote)
                            .foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    let rows = note.rows(title: title)
                    ForEach(Array(rows.enumerated()), id: \.element.id) { position, row in
                        settingRow(row, identifier: "project.note.\(index).setting.\(position)")
                    }
                }
            }
        }
        .padding(.top, StudioSpace.x4)
    }

    /// "Layer height", then "Left out · layer_height". VoiceOver reads the
    /// name and what happened, not the key.
    private func settingRow(_ row: StudioImportNote.Row, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x2) {
            Text(row.name)
                .studioFont(.footnote)
                .foregroundStyle(StudioColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: StudioSpace.x8) { detailText(row); keyText(row) }
                VStack(alignment: .leading, spacing: StudioSpace.x2) { detailText(row); keyText(row) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.name + ", " + row.detail)
        .accessibilityIdentifier(identifier)
    }

    private func detailText(_ row: StudioImportNote.Row) -> some View {
        Text(row.detail).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func keyText(_ row: StudioImportNote.Row) -> some View {
        Text(row.key).studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
            .lineLimit(1).truncationMode(.middle)
    }
}

// MARK: - Unsliced plate

/// Preview without a current slice: a Slice plate button, and the live
/// percent while slicing (backlog §3 "Preview is a dead end").
struct StudioPreviewSliceCard: View {
    @ObservedObject var model: StudioModel

    var body: some View {
        let loading = model.loadingPlatePreview != nil
        let completed = model.canLoadCompletedPlatePreview
        // The last slice of this plate failed or was stopped: say so, and why.
        let problem = loading || model.slicing || completed ? nil : model.activeSliceProblem
        let failed = problem?.reason != nil
        // The project error bar owns failure details and actions, including moving into nozzle reach.
        let unsliced: (title: String, detail: String?) = problem == nil ? ("Not sliced", "Slice it to see its layers.")
            : (failed ? ("Slicing failed", nil) : ("Slicing stopped", "Slice it again to see its layers."))
        let detail = loading ? "Opening completed toolpaths…" : (completed ? "Load its completed toolpaths again." : unsliced.detail)
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            HStack(spacing: StudioSpace.x12) {
                if failed {
                    StudioSymbol("exclamationmark.triangle.fill", size: 22, relativeTo: .body, color: StudioColor.dangerText)
                } else {
                    StudioSymbol("square.stack.3d.up", size: 22, relativeTo: .body, color: StudioColor.textMuted)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(loading ? "Loading this plate…" : (model.slicing ? "Slicing this plate…" : (completed ? "Preview unavailable" : unsliced.title)))
                        .studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                    // While slicing, the stage line under the bar says what is happening.
                    if (!model.slicing || loading), let detail {
                        Text(detail)
                            .studioFont(.footnote).foregroundStyle(StudioColor.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            if loading {
                HStack(spacing: StudioSpace.x12) {
                    ProgressView().tint(StudioColor.accent)
                    Text("Loading preview").studioFont(.footnote)
                }
                .accessibilityIdentifier("preview.load.progress")
            } else if model.slicing {
                StudioActivityProgressReader(progress: model.activityProgress) { fraction, line in
                    let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
                    VStack(alignment: .leading, spacing: StudioSpace.x8) {
                        HStack(spacing: StudioSpace.x12) {
                            ProgressView(value: min(max(fraction, 0), 1)).tint(StudioColor.accent)
                            Text("\(percent) %")
                                .studioFont(.value).foregroundStyle(StudioColor.textValue)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Slicing")
                        .accessibilityValue("\(percent) percent")
                        .accessibilityIdentifier("preview.slice.progress")
                        Text(line ?? model.status).studioFont(.footnote).foregroundStyle(StudioColor.textMuted)
                            .lineLimit(1)
                            .accessibilityIdentifier("preview.slice.stage")
                    }
                }
            } else {
                let reason = completed || model.canSlice ? nil : (model.sliceBlockedByDraft ?? "Add an object first")
                // The card's one primary: a full-width green capsule (grey while it can't run).
                Button(completed ? "Load preview" : (problem == nil ? "Slice plate" : "Slice again")) {
                    Task {
                        if completed { await model.showSlicedPlate(model.plateLayout.active) }
                        else { await model.slice() }
                    }
                }
                    .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: true))
                    .accessibilityIdentifier(completed ? "preview.reload" : "preview.slice")
                    .studioDisabledReason(reason)
            }
        }
        .padding(StudioSpace.x16)
        .studioPanel(radius: StudioRadius.panel)
    }
}

// MARK: - Layer slider

/// The Preview right column's one button look (fix 13): a chrome circle of
/// 44 pt (the + and − steps, the marker flag), or with a `radius` a rounded
/// chrome tile that hugs its label (the layer badge). Pressed shows `raised`.
struct StudioCanvasChromeButtonStyle: ButtonStyle {
    var radius: CGFloat? = nil

    func makeBody(configuration: Configuration) -> some View {
        let shape = radius.map { AnyShape(RoundedRectangle(cornerRadius: $0, style: .continuous)) }
            ?? AnyShape(Circle())
        configuration.label
            .frame(width: radius == nil ? StudioSize.capsuleButton : nil, height: radius == nil ? StudioSize.capsuleButton : nil)
            .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
            .background { if configuration.isPressed { shape.fill(StudioColor.raised) } }
            .studioChrome(radius: radius ?? StudioSize.capsuleButton / 2)
            .contentShape(shape)
            .contentShape(.hoverEffect, shape)
            .hoverEffect(.highlight)
    }
}

/// The desktop's vertical layer slider on the right edge of Preview: the
/// layer badge (tap: Go to layer), + and − steps, and the track. The arrow
/// keys step a layer (Shift: ten), and a two-finger scroll over it steps too.
/// The slider's height texts, formatted once per height: number formatting
/// ran several times on every slider step, and layer heights repeat.
@MainActor enum StudioLayerHeightTexts {
    private static var made: [UInt64: (badge: String, spoken: String)] = [:]

    static func badge(_ millimetres: Double) -> String { texts(millimetres).badge }
    private static var numbers: [Int: String] = [:]
    /// A layer number as Text interpolation shows it ("1,234" in English).
    static func number(_ value: Int) -> String {
        if let text = numbers[value] { return text }
        if numbers.count >= 4096 { numbers.removeAll(keepingCapacity: true) }
        let text = value.formatted()
        numbers[value] = text
        return text
    }
    static func spoken(_ millimetres: Double) -> String { texts(millimetres).spoken }

    private static func texts(_ millimetres: Double) -> (badge: String, spoken: String) {
        if let texts = made[millimetres.bitPattern] { return texts }
        if made.count >= 4096 { made.removeAll(keepingCapacity: true) }
        let texts = (badge: StudioPreviewPresentation.heightText(millimetres),
                     spoken: StudioPreviewPresentation.spokenHeight(millimetres))
        made[millimetres.bitPattern] = texts
        return texts
    }
}

struct StudioLayerSlider: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var layer: Int
    /// Desktop's lower thumb (0 = from the first layer).
    @Binding var lower: Int
    let heights: [Double]
    /// Pause / filament change / G-code markers (nil: none offered).
    var markerActions: StudioLayerMarkerActions? = nil
    var editorBoundsChanged: ([CGRect]) -> Void = { _ in }
    /// Drags hand their layers to the preview's selection, which publishes
    /// them as the 3D view takes them (nil: each step sets `layer`).
    var scrub: StudioPreviewLayerSelection? = nil
    var warningRanges: [ClosedRange<Int>] = []
    var warningHeights: [ClosedRange<Double>] = []
    @State private var goToOpen = false
    @State private var keypadBounds: CGRect?
    @State private var goToBounds = CGRect.zero

    private var count: Int { max(heights.count, 1) }
    private var last: Int { count - 1 }
    private var height: Double { heights.indices.contains(layer) ? heights[layer] : 0 }

    private func step(_ delta: Int) { layer = StudioPreviewPresentation.stepped(layer, by: delta, count: count) }

    /// Track fractions of the marked layers.
    private var markerTicks: [CGFloat] {
        guard let markerActions, last > 0 else { return [] }
        return markerActions.markers.compactMap { StudioLayerMarker.layer(for: $0.z, in: heights) }
            .map { CGFloat($0) / CGFloat(last) }
    }

    var body: some View {
        VStack(spacing: StudioSpace.x8) {
            badge
            if let markerActions { StudioLayerMarkerButton(height: height, actions: markerActions) }
            StudioLayerStepButton(glyph: "+", label: "Next layer", identifier: "preview.layer.up", enabled: layer < last,
                                  count: count) { step(1) }.equatable()
            StudioLayerTrack(layer: $layer, lower: $lower, heights: heights, markerTicks: markerTicks,
                             warningRanges: warningRanges, warningHeights: warningHeights, scrub: scrub, step: step)
            StudioLayerStepButton(glyph: "−", label: "Previous layer", identifier: "preview.layer.down", enabled: layer > 0,
                                  count: count) { step(-1) }.equatable()
            lowerLabel
        }
        .frame(width: 96)
        .onChange(of: editorBounds, initial: true) { _, bounds in editorBoundsChanged(bounds) }
        .onDisappear { editorBoundsChanged([]) }
        .background { StudioLayerKeyboardSteps(count: count, step: step).equatable() }
    }

    private var editorBounds: [CGRect] {
        guard goToOpen else { return [] }
        return ([goToBounds] + (keypadBounds.map { [$0] } ?? [])).filter { !$0.isEmpty && !$0.isNull && !$0.isInfinite }
    }

    private var badge: some View {
        Button { goToOpen = true } label: {
            VStack(spacing: 1) {
                Text(verbatim: StudioLayerHeightTexts.number(layer + 1)).studioFont(.rowLabel, weight: .semibold, monospacedDigits: true)
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 0) {
                        Text(StudioLayerHeightTexts.badge(height).replacingOccurrences(of: " mm", with: ""))
                            .lineLimit(1).minimumScaleFactor(0.5)
                        Text("mm")
                    }
                    .studioFont(.badge, weight: .medium)
                    .multilineTextAlignment(.center)
                } else {
                    Text(StudioLayerHeightTexts.badge(height)).studioFont(.badge, weight: .medium)
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            .foregroundStyle(StudioColor.textPrimary)
            .padding(.horizontal, StudioSpace.x12).padding(.vertical, StudioSpace.x8)
            .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
        }
        // A neutral chrome badge: the layer is information, not the primary action.
        .buttonStyle(StudioCanvasChromeButtonStyle(radius: StudioRadius.tile))
        .accessibilityLabel("Layer \(layer + 1), \(StudioLayerHeightTexts.spoken(height)) millimeters")
        .accessibilityHint("Go to a layer")
        .accessibilityIdentifier("preview.layer.badge")
        .help("Go to layer")
        .popover(isPresented: $goToOpen, arrowEdge: .trailing) { goToLayer }
    }

    private var goToLayer: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Text("Go to layer").studioFont(.sectionTitle, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
            // Opens focused with the number selected: type a layer, then Return.
            StudioLayerNumberField(layer: $layer, count: count, containerBounds: goToBounds,
                                   keypadFrameChanged: { keypadBounds = $0 })
            Text("Layers 1 to \(count)").studioFont(.footnote).foregroundStyle(StudioColor.textMuted)
            // The typed layer applies at once; Done only closes, so it is neutral.
            Button("Done") { goToOpen = false }
                .buttonStyle(StudioCapsuleButtonStyle(kind: .secondary, fullWidth: true))
                .accessibilityIdentifier("preview.layer.goto.done")
        }
        .padding(StudioSpace.x16)
        .frame(width: 280)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preview.layer.goto.panel")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { goToBounds = $0 }
        .presentationCompactAdaptation(.popover)
    }

    /// The lowest layer shown: "1", or the lower thumb's layer with a way back.
    private var lowerLabel: some View {
        let shown = min(lower, layer)
        return Button { if lower > 0 { lower = 0 } } label: {
            Text(verbatim: StudioLayerHeightTexts.number(shown + 1)).studioFont(.caption, weight: shown > 0 ? .semibold : .regular, monospacedDigits: true)
                .foregroundStyle(shown > 0 ? StudioColor.textPrimary : StudioColor.textSecondary)
                // On chrome like the badge above, so the number reads over anything.
                .padding(.horizontal, StudioSpace.x8).frame(minWidth: 30, minHeight: 24).studioChrome()
                .frame(minWidth: StudioSize.minimumTarget, minHeight: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(shown > 0 ? "Show from layer 1" : "")
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(min(lower, layer)) }, set: { lower = min(max(Int($0.rounded()), 0), layer) }),
                   in: 0...Double(max(last, 1)), step: 1)
                .accessibilityLabel("Lowest layer shown")
                .accessibilityValue("Layer \(shown + 1)")
        }
        .accessibilityIdentifier("preview.layer.lower")
    }
}

/// The slider's + and − buttons. Equatable on what they show: each published
/// layer rebuilds the slider, and a button redraws only when it is enabled or
/// disabled (its action reads the layer when tapped).
private struct StudioLayerStepButton: View, Equatable {
    let glyph: String, label: String, identifier: String, enabled: Bool, count: Int
    let action: () -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.glyph == b.glyph && a.label == b.label && a.identifier == b.identifier && a.enabled == b.enabled && a.count == b.count
    }

    var body: some View {
        Button(action: action) {
            Text(glyph)
                .studioFont(.tileValue, weight: .regular)
                .foregroundStyle(enabled ? StudioColor.textPrimary : StudioColor.textDisabled)
        }
        // The right column's one look: a 44 pt chrome circle.
        .buttonStyle(StudioCanvasChromeButtonStyle())
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
        .help(label + (glyph == "+" ? " (↑, ⇧↑ for ten)" : " (↓, ⇧↓ for ten)"))
    }
}

/// Arrows step one layer, Shift-arrows ten; invisible, keyboard only. These
/// stay enabled (a disabled step button would drop its shortcut until
/// relaunch). Rebuilt only for another layer count; `step` reads the layer.
private struct StudioLayerKeyboardSteps: View, Equatable {
    let count: Int
    let step: (Int) -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool { a.count == b.count }

    var body: some View {
        ZStack {
            Button("") { step(1) }.keyboardShortcut(.upArrow, modifiers: [])
            Button("") { step(-1) }.keyboardShortcut(.downArrow, modifiers: [])
            Button("") { step(10) }.keyboardShortcut(.upArrow, modifiers: .shift)
            Button("") { step(-10) }.keyboardShortcut(.downArrow, modifiers: .shift)
        }
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// The layer slider's rail and thumbs. It owns the drag, so a touch redraws
/// only these shapes: the finger's layers show here at once and reach the rest
/// of Preview through `scrub` as the 3D view takes them (each published layer
/// redraws the slider, the move slider and the viewport).
private struct StudioLayerTrack: View {
    @Binding var layer: Int
    @Binding var lower: Int
    let heights: [Double]
    let markerTicks: [CGFloat]
    let warningRanges: [ClosedRange<Int>]
    let warningHeights: [ClosedRange<Double>]
    let scrub: StudioPreviewLayerSelection?
    let step: (Int) -> Void
    /// Which thumb the current drag moves.
    @State private var draggingLower: Bool?
    /// The finger's layers during a drag, shown before they are published.
    @State private var dragLayer: Int?
    @State private var dragLower: Int?
    /// True while a drag lasts; resets on end and on cancel.
    @GestureState private var dragging = false

    private var last: Int { max(heights.count, 1) - 1 }
    // The finger's values count only while the drag lasts: a drag that began
    // and ended between two updates cannot leave a stale thumb behind.
    private var shown: Int { dragging ? dragLayer ?? layer : layer }
    private var shownLower: Int { min(dragging ? dragLower ?? lower : lower, shown) }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size.height
            let fraction = last > 0 ? CGFloat(shown) / CGFloat(last) : 0
            let lowFraction = last > 0 ? CGFloat(shownLower) / CGFloat(last) : 0
            // A slim neutral slider (fix 13): a 4 pt grey rail, the shown range in
            // white, and two matching white thumbs like the system slider's.
            ZStack(alignment: .bottom) {
                // A slim strip of chrome behind the rail, so the slider reads over the plate, a
                // print or the bare ground alike (it used to vanish over a dark plate in Light).
                Color.clear.frame(width: 30, height: size).studioChrome()
                    .allowsHitTesting(false).accessibilityHidden(true)
                Capsule().fill(StudioColor.control).frame(width: 4).padding(.vertical, 10)
                Capsule().fill(StudioColor.textPrimary).frame(width: 4, height: max(4, (size - 26) * (fraction - lowFraction) + 13))
                    .offset(y: -(size - 26) * lowFraction)
                ForEach(Array(warningRanges.enumerated()), id: \.offset) { _, range in
                    let span = max(0, size - 26) / CGFloat(max(last, 1))
                    Capsule().fill(StudioColor.warning)
                        .frame(width: 4, height: CGFloat(range.upperBound - range.lowerBound) * span + 6)
                        .offset(x: -12, y: -10 - CGFloat(range.lowerBound) * span)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                // One tick per layer marker (desktop draws a tick line per code).
                ForEach(markerTicks, id: \.self) { tick in
                    Capsule().fill(StudioColor.warning).frame(width: 16, height: 3)
                        .offset(y: -(size - 26) * tick - 11.5)
                        .accessibilityHidden(true)
                }
                // Desktop's lower thumb, at the lowest layer shown: the same disc, a size smaller.
                // White knobs with a soft shadow, like the system slider's and the move slider below;
                // the dark range between them says what is shown.
                Circle().fill(Color.white).frame(width: 18, height: 18)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.28), radius: 3, y: 1)
                    .offset(y: -(size - 26) * lowFraction - 4)
                    .accessibilityHidden(true)
                Circle().fill(Color.white).frame(width: 24, height: 24)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.28), radius: 4, y: 1)
                    .offset(y: -(size - 26) * fraction - 1)
            }
            .frame(width: geometry.size.width, height: size)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).updating($dragging) { _, active, _ in active = true }.onChanged { value in
                guard last > 0 else { return }
                let span = max(1, size - 26)
                if draggingLower == nil {
                    // A touch on the lower thumb moves it; anywhere else moves the shown layer.
                    let lowerY = size - 13 - span * lowFraction, upperY = size - 13 - span * fraction
                    let nearLower = abs(value.startLocation.y - lowerY) < 22
                    draggingLower = nearLower && abs(value.startLocation.y - lowerY) < abs(value.startLocation.y - upperY)
                }
                let position = 1 - min(max(0, (value.location.y - 13) / span), 1)
                let next = Int((position * CGFloat(last)).rounded())
                let currentLower = dragging ? dragLower ?? lower : lower
                if draggingLower == true {
                    let bounded = min(next, shown)
                    if bounded != currentLower { setLower(bounded) }
                } else if next != shown {
                    setLayer(next)
                    if currentLower > next { setLower(next) }
                }
            }.onEnded { _ in finishDrag() })
            .overlay { StudioScrollStepper { step($0) } }
        }
        .frame(width: 44)
        .frame(minHeight: 80)
        // A cancelled drag has no onEnded: the gesture state's reset ends it.
        .onChange(of: dragging) { _, active in if !active { finishDrag() } }
        // A native slider for VoiceOver, Switch Control and UI tests; one layer per adjustment.
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(shown) }, set: { layer = min(max(Int($0.rounded()), 0), last) }),
                   in: 0...Double(max(last, 1)), step: 1)
                .accessibilityLabel("Preview layer")
                .accessibilityValue(StudioPreviewPresentation.layerValue(layer: shown, heights: heights) { StudioLayerHeightTexts.spoken($0) })
                .accessibilityHint(warningAccessibilityHint)
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: step(1)
                    case .decrement: step(-1)
                    @unknown default: break
                    }
                }
        }
        .accessibilityIdentifier("preview.layer")
    }

    private var warningAccessibilityHint: String {
        guard !warningRanges.isEmpty else { return "" }
        let spans = warningHeights.map { range in
            let lower = StudioLayerHeightTexts.spoken(range.lowerBound)
            return range.lowerBound == range.upperBound ? lower : lower + " to " + StudioLayerHeightTexts.spoken(range.upperBound)
        }
        return "Warning at " + spans.joined(separator: ", ") + " millimeters"
    }

    /// Ended or cancelled: the drag's last layers are published.
    private func finishDrag() {
        draggingLower = nil
        if dragLayer != nil || dragLower != nil { scrub?.endScrub(); dragLayer = nil; dragLower = nil }
    }

    private func setLayer(_ value: Int) {
        guard let scrub else { layer = value; return }
        dragLayer = value
        scrub.scrub(value)
    }

    private func setLower(_ value: Int) {
        guard let scrub else { lower = value; return }
        dragLower = value
        let binding = $lower
        scrub.pace("lower") {
            guard binding.wrappedValue != value else { return false }
            binding.wrappedValue = value
            return true
        }
    }
}

/// Use the same native focus/selection handling as the settings fields. A
/// SwiftUI TextSelection in this popover could be overwritten by the focusing
/// tap, turning a replacement such as 25 -> 5 into an appended number.
private struct StudioLayerNumberField: View {
    @Binding var layer: Int
    let count: Int
    let containerBounds: CGRect
    var keypadFrameChanged: (CGRect?) -> Void = { _ in }
    @State private var draft = ""
    @State private var focused = false

    var body: some View {
        StudioValueField(title: "Layer", unit: "", identifier: "preview.layer.goto",
            canDecrement: layer > 0, canIncrement: layer < count - 1,
            onDecrement: { step(-1) }, onIncrement: { step(1) }, accessibilityValue: String(layer + 1)) {
            StudioNumericField(text: $draft, title: "Layer", identifier: "preview.layer.goto.field",
                integer: true, containerBounds: containerBounds,
                isFocused: $focused, onStep: step, floatingKeypadFrameChanged: keypadFrameChanged)
        }
        .onAppear { draft = String(layer + 1) }
        .task {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            focused = true
        }
        .onChange(of: focused) { _, value in if !value { commit() } }
        .onChange(of: layer) { _, value in draft = String(value + 1) }
        .onDisappear { commit() }
    }

    private func commit() {
        if let value = Double(draft.trimmingCharacters(in: .whitespacesAndNewlines)), value.isFinite {
            layer = StudioPreviewPresentation.layerIndex(forTyped: value, count: count)
        }
        draft = String(layer + 1)
    }

    private func step(_ amount: Double) {
        commit()
        layer = StudioPreviewPresentation.layerIndex(forTyped: Double(layer + 1) + amount, count: count)
        draft = String(layer + 1)
    }
}

/// Two-finger trackpad or mouse-wheel scrolling over the layer track steps
/// layers. Touches pass through to the SwiftUI drag underneath.
private struct StudioScrollStepper: UIViewRepresentable {
    let step: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PassthroughView {
        let view = PassthroughView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        let recognizer = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.scrolled(_:)))
        recognizer.allowedScrollTypesMask = .all
        recognizer.allowedTouchTypes = []
        view.addGestureRecognizer(recognizer)
        return view
    }

    func updateUIView(_ view: PassthroughView, context: Context) { context.coordinator.step = step }

    final class PassthroughView: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            event?.type == .touches ? nil : super.hitTest(point, with: event)
        }
    }

    @MainActor final class Coordinator: NSObject {
        var step: (Int) -> Void = { _ in }
        private var last: CGFloat = 0
        private var pending: CGFloat = 0
        /// Points of scroll per layer.
        private let pitch: CGFloat = 14

        @objc func scrolled(_ recognizer: UIPanGestureRecognizer) {
            let y = recognizer.translation(in: recognizer.view).y
            switch recognizer.state {
            case .began: last = y; pending = 0
            case .changed:
                pending += y - last
                last = y
                let steps = Int(pending / pitch)
                if steps != 0 {
                    pending -= CGFloat(steps) * pitch
                    // Scrolling up (content moves up) goes up the print.
                    step(-steps)
                }
            default: pending = 0
            }
        }
    }
}

// MARK: - Move slider

/// Desktop's G-code window: the G-code file's lines by number, read through
/// an index of line ends built once per file (off the main thread).
@MainActor final class StudioGcodeLines: ObservableObject {
    private var url: URL?, source: StudioGcodePageSource?
    private var generation = UUID(), pageGeneration = UUID()
    private var text: [Int: String] = [:]
    private(set) var count = 0
    private(set) var issue: String?
    var identity: UUID { source?.id ?? generation }
    var indexResidentBytes: Int { source?.indexResidentBytes ?? 0 }
    var cachedLineCount: Int { text.count }
    func load(_ file: URL?) async {
        guard file != url || (file != nil && source == nil) else { return }
        objectWillChange.send()
        url = file; source = nil; text = [:]; count = 0; issue = nil; generation = UUID(); pageGeneration = UUID()
        let owner = generation
        guard let file else { return }
        do {
            let built = try await StudioGcodePageSource.open(file)
            try Task.checkCancellation()
            guard generation == owner, url == file else { return }
            objectWillChange.send(); source = built; count = built.count
            await loadPage(1)
        } catch is CancellationError {} catch {
            if generation == owner { objectWillChange.send(); issue = error.localizedDescription }
        }
    }
    func loadPage(_ line: Int,
                  readPage: @Sendable (StudioGcodePageSource, Int) async throws -> StudioGcodePageSource.Page = {
                      try $0.page(around: $1)
                  }) async {
        guard !Task.isCancelled, let source else { return }
        // Even a cache hit supersedes a pending read: A → B → cached A must
        // not allow B's later completion to replace A's visible text.
        pageGeneration = UUID(); let pageOwner = pageGeneration, owner = generation
        let first = max(1, min(line - 5, count - 10)), last = min(first + 10, count)
        if first <= last, (first...last).allSatisfy({ text[$0] != nil }) { return }
        do {
            let page = try await readPage(source, line)
            try Task.checkCancellation()
            guard generation == owner, pageGeneration == pageOwner else { return }
            objectWillChange.send(); text = page.lines; issue = nil
        } catch is CancellationError {} catch {
            if generation == owner, pageGeneration == pageOwner { objectWillChange.send(); issue = error.localizedDescription }
        }
    }
    func line(_ number: Int) -> String? { text[number] }
}

/// The lines around the current move, the current one marked, as desktop's
/// G-code window (command, then its comment dimmed).
struct StudioGcodeWindow: View {
    @ObservedObject var lines: StudioGcodeLines
    let line: Int
    static let shown = 11

    var body: some View {
        let first = max(1, min(line - Self.shown / 2, lines.count - Self.shown + 1))
        let numbers = Array(first..<min(first + Self.shown, lines.count + 1))
        VStack(alignment: .leading, spacing: 0) {
            if let issue = lines.issue { Text(issue).foregroundStyle(StudioColor.warning) }
            else if lines.count == 0 { Text("Loading G-code…").foregroundStyle(StudioColor.textSecondary) }
            ForEach(numbers, id: \.self) { number in
                let text = lines.line(number) ?? ""
                let split = text.firstIndex(of: ";")
                HStack(spacing: StudioSpace.x8) {
                    // Desktop's line numbers have no thousands separator.
                    Text(verbatim: String(number)).foregroundStyle(StudioColor.textMuted).frame(width: 64, alignment: .trailing)
                    Text("\(Text(split.map { String(text[..<$0]) } ?? text).foregroundColor(StudioColor.textPrimary))\(Text(split.map { String(text[$0...]) } ?? "").foregroundColor(StudioColor.textMuted))")
                        .lineLimit(1)
                }
                .padding(.vertical, 2).padding(.horizontal, StudioSpace.x8)
                .background(number == line ? StudioColor.selectedRow : Color.clear,
                            in: RoundedRectangle(cornerRadius: StudioRadius.chip, style: .continuous))
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(StudioSpace.x8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioPanel(radius: StudioRadius.tile)
        .accessibilityElement(children: .ignore)
        .task(id: "\(lines.identity)/\(line)") { await lines.loadPage(line) }
        .accessibilityLabel(lines.issue ?? ("G-code line \(line): " + (lines.line(line) ?? "Loading…")))
        .accessibilityIdentifier("preview.gcodeWindow")
    }
}

/// Desktop's tool position box over the move slider.
struct StudioToolPosition: View {
    let text: (position: String, value: String?)
    let tool: String

    var body: some View {
        VStack(spacing: 2) {
            Text(tool)
            HStack(spacing: StudioSpace.x8) {
                Text(text.position)
                if let value = text.value { Text(value).foregroundStyle(StudioColor.textSecondary) }
            }
        }
        .studioFont(.footnote, monospacedDigits: true)
        .foregroundStyle(StudioColor.textValue)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, StudioSpace.x16).padding(.vertical, StudioSpace.x8)
        .frame(minHeight: StudioSize.minimumTarget)
        .studioChrome()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Tool position, " + tool + ", " + text.position + (text.value.map { ", " + $0 } ?? ""))
        .accessibilityIdentifier("preview.toolPosition")
    }
}

/// The bottom move slider: Play steps through the moves of the shown layer.
/// "Layer time" shows only when the statistics have one for this layer.
struct StudioMoveSlider: View {
    @Binding var fraction: Double?
    let layerTime: Float?
    @Binding var playing: Bool
    @AppStorage(StudioPreviewPreferences.gcodeKey) private var gcodeWindow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: StudioSpace.x8) {
            // Neutral controls (fix 13): green stays for the primary action only.
            Button { togglePlay() } label: {
                StudioSymbol(playing ? "pause.fill" : "play.fill", size: 18, relativeTo: .body, color: StudioColor.textPrimary)
                    .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                    .contentShape(Circle())
            }
            .buttonStyle(StudioPressStyle(fill: .control, capsule: true))
            .studioIconButton(playing ? "Pause" : "Play this layer", symbol: playing ? "pause.fill" : "play.fill")
            .accessibilityIdentifier("preview.moves.play")
            Button { gcodeWindow.toggle() } label: {
                StudioSymbol("doc.plaintext", size: 17, relativeTo: .body, color: gcodeWindow ? StudioColor.textPrimary : StudioColor.textSecondary)
                    .frame(width: StudioSize.minimumTarget, height: StudioSize.minimumTarget)
                    .contentShape(Circle())
            }
            .buttonStyle(StudioPressStyle(fill: gcodeWindow ? .selectedRow : .clear, capsule: true))
            .studioIconButton(gcodeWindow ? "Hide G-code" : "Show G-code", symbol: "doc.plaintext")
            .accessibilityValue(gcodeWindow ? "On" : "Off")
            .accessibilityIdentifier("preview.moves.gcode")
            Slider(value: Binding(get: { fraction ?? 1 },
                                  set: { playing = false; fraction = $0 >= 1 ? nil : max(0, $0) }),
                   in: 0...1)
                // The system slider's own slim track, filled in white.
                .tint(StudioColor.textPrimary)
                .frame(minHeight: StudioSize.minimumTarget)
                .accessibilityLabel("Moves in this layer")
                .accessibilityValue(StudioPreviewPresentation.movesValue(fraction))
                .accessibilityIdentifier("preview.moves")
            // From xxLarge text the slider needs the room; the legend still shows layer times.
            if let layerTime, layerTime > 0, dynamicTypeSize < .xxLarge {
                Text("Layer time " + StudioSliceStatistics.shortTime(layerTime))
                    .studioFont(.footnote, monospacedDigits: true).foregroundStyle(StudioColor.textTertiary)
                    .lineLimit(1).fixedSize()
                    .accessibilityIdentifier("preview.moves.layerTime")
            }
        }
        .padding(.leading, StudioSpace.x4).padding(.trailing, StudioSpace.x16)
        .frame(height: StudioCanvasInsets.bottomBarHeight)
        .frame(maxWidth: .infinity)
        .studioChrome()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preview.moves.panel")
        .task(id: playing) {
            guard playing else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: StudioPreviewPresentation.playInterval(reduceMotion: reduceMotion))
                guard !Task.isCancelled, playing else { return }
                if let next = StudioPreviewPresentation.nextPlayFraction(fraction, reduceMotion: reduceMotion) {
                    fraction = next
                } else {
                    playing = false
                    fraction = nil
                    return
                }
            }
        }
        .onChange(of: fraction) { _, value in if value == nil && playing { playing = false } }
        .onDisappear { playing = false }
    }

    private func togglePlay() {
        if playing { playing = false; return }
        if fraction == nil || (fraction ?? 0) >= 1 { fraction = 0 }
        playing = true
    }
}

