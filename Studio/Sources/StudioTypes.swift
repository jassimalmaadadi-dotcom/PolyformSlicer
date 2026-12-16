import Foundation
import CoreFoundation
import SwiftUI
import UniformTypeIdentifiers
import simd

enum StudioWorkspace: String, CaseIterable { case prepare = "Prepare", preview = "Preview", device = "Device" }

struct SceneMesh: Identifiable, Sendable {
    /// Instance, part and the core's display key: the same id always means
    /// the same world-space triangles, so unchanged parts keep their buffers.
    let id: String
    let objectID: String
    let instanceID: String
    let vertices: [Float]
    /// Material slot (0-based). Follows the part's filament without re-sending geometry.
    var colorIndex: Int
    var volumeType: Int = 0
    var volumeID: String = ""
    var isDisplayProxy = false
}
struct SlicePreview: Sendable {
    struct Resident: Sendable {
        let segments: StudioPreviewRows, markers: StudioPreviewRows
        let draw: StudioPreparedPreviewDraw?
    }
    enum Storage: Sendable {
        case resident(Resident)
        case chunks(StudioPreviewStreamSource)
    }
    var id = UUID()
    /// Original source-row prefix for a bounded exact layer part.
    var sourceRowBase = 0
    let storage: Storage
    let layerHeights: [Double]
    let sampled: Bool
    let detailArchive: URL?
    let detailRevision: UInt64?
    let ranges: [StudioPreviewColorMode: ClosedRange<Float>]
    let optionTypes: Set<Int>
    let extrusionTools: [Int]
    let extrusionRoles: [Int]
    let firstGcodeLines: [Int: Int]
    let moveInfo: StudioPreviewMoveInfo?

    // Resident-only projections are optional: a disk preview never pretends
    // that an empty array is its complete geometry.
    var resident: Resident? { if case .resident(let value) = storage { return value }; return nil }
    var stream: StudioPreviewStreamSource? { if case .chunks(let value) = storage { return value }; return nil }
    var segments: StudioPreviewRows? { resident?.segments }
    var markers: StudioPreviewRows? { resident?.markers }
    var preparedDraw: StudioPreparedPreviewDraw? { resident?.draw }
    var isPrepared: Bool { stream != nil || preparedDraw != nil }
    var sourceSegmentCount: Int { stream?.index.sourceSegments ?? resident?.segments.count ?? 0 }
    var drawSegmentCount: Int { stream?.index.drawSegments ?? preparedDraw?.segments.count ?? 0 }
    var printedBounds: StudioPreparedPreviewDraw.PrintedBounds? {
        if let bounds = stream?.index.printedBounds, bounds.minimum.count == 3, bounds.maximum.count == 3 {
            return .init(minimum: SIMD3(bounds.minimum[0], bounds.minimum[1], bounds.minimum[2]),
                         maximum: SIMD3(bounds.maximum[0], bounds.maximum[1], bounds.maximum[2]))
        }
        return preparedDraw?.printedBounds
    }
    init(stream: StudioPreviewStreamSource) {
        moveInfo = stream.index.moveInfo
        storage = .chunks(stream); layerHeights = stream.index.layerHeights; sampled = false
        detailArchive = stream.artifact.sourceArchive; detailRevision = stream.index.revision
        ranges = Dictionary(uniqueKeysWithValues: stream.index.metadata.ranges.compactMap {
            guard let mode = StudioPreviewColorMode(rawValue: $0.mode) else { return nil }
            return (mode, $0.low...$0.high)
        })
        optionTypes = Set(stream.index.metadata.optionTypes)
        extrusionTools = stream.index.metadata.extrusionTools; extrusionRoles = stream.index.metadata.extrusionRoles
        firstGcodeLines = Dictionary(uniqueKeysWithValues: stream.index.metadata.firstGcodeLines.map { ($0.layer, $0.line) })
    }
    init(layerHeights: [Double], segments: [[Double]], sampled: Bool, markers: [[Double]] = [], detailArchive: URL? = nil, detailRevision: UInt64? = nil, rangesOverride: [StudioPreviewColorMode: ClosedRange<Float>]? = nil) {
        self.init(layerHeights: layerHeights, segments: StudioPreviewRows(segments), sampled: sampled,
                  markers: StudioPreviewRows(markers), detailArchive: detailArchive, detailRevision: detailRevision, rangesOverride: rangesOverride)
    }
    init(layerHeights: [Double], segments: StudioPreviewRows, sampled: Bool, markers: StudioPreviewRows = StudioPreviewRows([]), detailArchive: URL? = nil, detailRevision: UInt64? = nil, rangesOverride: [StudioPreviewColorMode: ClosedRange<Float>]? = nil, moveInfo: StudioPreviewMoveInfo? = nil) {
        self.moveInfo = moveInfo
        self.layerHeights = layerHeights; self.sampled = sampled
        self.detailArchive = detailArchive; self.detailRevision = detailRevision
        let draw = StudioPreparedPreviewDraw.prepare(segments: segments, markers: markers,
            metadataMode: rangesOverride == nil ? .complete : .exceptRanges, moveInfo: moveInfo)
        storage = .resident(Resident(segments: segments, markers: markers, draw: Task.isCancelled ? nil : draw))
        ranges = rangesOverride ?? draw?.previewMetadata?.ranges ?? [:]
        optionTypes = draw?.previewMetadata?.optionTypes ?? []; extrusionTools = draw?.previewMetadata?.extrusionTools ?? []
        extrusionRoles = draw?.previewMetadata?.extrusionRoles ?? []; firstGcodeLines = draw?.previewMetadata?.firstGcodeLines ?? [:]
    }
}
/// A G-code file shown in Preview (desktop's preview-only G-code).
struct StudioGcodeViewer: Equatable {
    let name: String
    let layers: Int
    let estimatedSeconds: Double
    var filamentColors: [String] = []
    var filamentNames: [String] = []

    var materialColors: StudioMaterialColors { StudioMaterialColors(hexValues: filamentColors) }
    func materialName(at index: Int) -> String {
        guard filamentNames.indices.contains(index), !filamentNames[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Material \(index + 1)"
        }
        return filamentNames[index]
    }
}

struct SliceSummary {
    let estimatedSeconds: Double
    let layers: Int
    let toolCount: Int
    /// The slice report's "statistics" object (core SliceStatistics), as JSON.
    var statisticsJSON: Data? = nil
}
enum StudioFilamentMappingMode: String, CaseIterable, Identifiable {
    case automatic = "Auto For Flush", convenience = "Auto For Match", quality = "Auto For Quality"
    case custom = "Manual", customNozzles = "Nozzle Manual"
    var id: String { rawValue }
    var isAutomatic: Bool { self == .automatic || self == .convenience || self == .quality }
    var title: String {
        switch self {
        case .automatic: return "Filament-Saving Mode"
        case .convenience: return "Convenience Mode"
        case .quality: return "Quality Mode"
        case .custom: return "Custom"
        case .customNozzles: return "Custom nozzles"
        }
    }
}
struct StudioRoutingState: Equatable {
    var editable = true
    var globalRequiresRepair = false
    var global: [String: String] = [:]
    var effective: [String: String] = [:]
    var plateOverrides: [String: String] = [:]
    var issue: String?
    /// The core holds the printer's loaded filaments (Convenience Mode).
    var machineContext = false
    init() {}
    init(_ value: [String: Any]) {
        machineContext = value["machine_context"] as? Bool ?? false
        editable = value["editable"] as? Bool ?? false
        globalRequiresRepair = value["global_requires_repair"] as? Bool ?? false
        global = value["global"] as? [String: String] ?? [:]
        effective = value["effective_config"] as? [String: String] ?? [:]
        plateOverrides = value["plate_overrides"] as? [String: String] ?? [:]
        issue = value["issue"] as? String
    }
}
struct StudioCompletedRouting {
    struct Nozzle: Equatable { let extruder: Int; let flow: Int; let group: Int }
    struct Material: Identifiable { let id: Int; let nozzles: [Nozzle] }
    let mode: StudioFilamentMappingMode
    let dynamic: Bool
    let manualVerified: Bool
    let differsFromSeeds: Bool
    let materials: [Material]
    /// Exact processor sequence, independent of display sampling and path order.
    let filamentSequence: [Int]?
    /// Actual inter-material changes on a shared logical nozzle only.
    let peakFlushMM3: Double?
    let flushReview: StudioFlushReview?
    init(_ value: [String: Any]) throws {
        guard let mode = (value["mode"] as? String).flatMap(StudioFilamentMappingMode.init(rawValue:)),
              let rows = value["completed"] as? [[String: Any]], !rows.isEmpty,
              (value["checked_extrusion_moves"] as? Int ?? 0) > 0 else {
            throw StudioProblem.message("The slice came back without its nozzle choices. Slice again.")
        }
        self.mode = mode; dynamic = value["dynamic"] as? Bool ?? false
        if let raw = value["peak_flush_mm3"], !(raw is NSNull) {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0 else {
                throw StudioProblem.message("The slice has an invalid flushing volume. Slice again.")
            }
            peakFlushMM3 = number.doubleValue
        } else { peakFlushMM3 = nil }
        if let raw = value["flush_review"], !(raw is NSNull) {
            guard let fields = raw as? [String: Any], let review = StudioFlushReview(fields) else {
                throw StudioProblem.message("The slice has incomplete flushing settings. Slice again.")
            }
            flushReview = review
        } else { flushReview = nil }
        manualVerified = value["manual_assignments_verified"] as? Bool ?? false
        differsFromSeeds = value["differs_from_authoring_seeds"] as? Bool ?? false
        if let rawSequence = value["filament_sequence"] {
            guard let values = rawSequence as? [NSNumber], values.count <= 1_000_000,
                  values.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() &&
                      $0.doubleValue.isFinite && $0.doubleValue >= 0 && $0.doubleValue < 32 &&
                      $0.doubleValue.rounded() == $0.doubleValue }) else {
                throw StudioProblem.message("The slice came back with its filaments out of order. Slice again.")
            }
            filamentSequence = values.map(\.intValue)
        } else { filamentSequence = nil }
        materials = try rows.map { row in
            guard let id = row["material"] as? Int, id > 0,
                  let nozzles = row["nozzles"] as? [[String: Any]], !nozzles.isEmpty else {
                throw StudioProblem.message("The slice came back without every filament's nozzle. Slice again.")
            }
            return Material(id: id, nozzles: try nozzles.map { nozzle in
                guard let extruder = nozzle["logical_extruder"] as? Int, extruder > 0,
                      let flow = nozzle["volume_type"] as? Int, StudioNozzleFlow.labels[flow] != nil,
                      let group = nozzle["nozzle_group"] as? Int, group >= 0 else {
                    throw StudioProblem.message("The slice used a nozzle Polyform Slicer doesn't know. Slice again.")
                }
                return Nozzle(extruder: extruder, flow: flow, group: group)
            })
        }
        if !mode.isAutomatic && !manualVerified { throw StudioProblem.message("The slicer didn't confirm the custom nozzle choices. Slice again.") }
    }
}
/// One "Other layers" row of Bambu's plate settings: layers begin...end
/// (End = Int32.max - 1, as PlateSettingsDialog stores it) print filaments
/// in `order` (1-based project filament numbers).
struct StudioPlateLayerRange: Equatable, Identifiable {
    static let endLayer = Int(Int32.max) - 1
    var id = UUID()
    var begin: Int
    var end: Int
    var order: [Int]
    var isOpenEnded: Bool { end >= Self.endLayer }
    var commandValue: [String: Any] { ["begin": begin, "end": isOpenEnded ? "end" : end as Any, "order": order] }
    static func == (a: Self, b: Self) -> Bool { a.begin == b.begin && a.end == b.end && a.order == b.order }
}

/// A plate's own overrides; nil means "Same as global" / "Auto", exactly the
/// keys Bambu writes to the plate's 3MF metadata.
struct StudioPlateSettings: Equatable {
    var bedType: String?
    var printSequence: String?
    var spiralMode: Bool?
    var firstLayerOrder: [Int]?
    var otherLayers: [StudioPlateLayerRange]?

    init() {}
    init(_ value: [String: Any]) {
        bedType = value["curr_bed_type"] as? String
        printSequence = value["print_sequence"] as? String
        spiralMode = value["spiral_mode"] as? Bool
        firstLayerOrder = (value["first_layer_print_sequence"] as? [NSNumber])?.map(\.intValue)
        otherLayers = (value["other_layers_print_sequence"] as? [[String: Any]])?.compactMap { row in
            guard let begin = (row["begin"] as? NSNumber)?.intValue, let end = (row["end"] as? NSNumber)?.intValue,
                  let order = (row["order"] as? [NSNumber])?.map(\.intValue) else { return nil }
            return StudioPlateLayerRange(begin: begin, end: end, order: order)
        }
    }
    /// The engine's plate_settings request: every key, NSNull for "same as global".
    var commandValue: [String: Any] {
        ["curr_bed_type": bedType ?? NSNull() as Any,
         "print_sequence": printSequence ?? NSNull() as Any,
         "spiral_mode": spiralMode.map { $0 as Any } ?? NSNull(),
         "first_layer_print_sequence": firstLayerOrder.map { $0 as Any } ?? NSNull(),
         "other_layers_print_sequence": otherLayers.map { $0.map(\.commandValue) as Any } ?? NSNull()]
    }
    var isEmpty: Bool { self == StudioPlateSettings() }
}

/// One plate of Bambu's plate grid, from the engine snapshot's plate_view.
struct StudioPlate: Identifiable, Equatable {
    struct Member: Equatable { let objectID: String; let instanceID: String }
    /// 0-based; the printer and UI call it plate `number`.
    let index: Int
    let name: String
    let displayName: String
    let locked: Bool
    /// World position of the plate's bed origin, millimeters.
    let origin: SIMD2<Double>
    let size: SIMD2<Double>
    let members: [Member]
    let objectCount: Int
    let settings: StudioPlateSettings
    let hasOverrides: Bool
    let effectiveBedType: String
    let effectivePrintSequence: String
    let sequentialCloneSpacing: Double?
    let effectiveSpiral: Bool
    var id: Int { index }
    var number: Int { index + 1 }
    var isEmpty: Bool { members.isEmpty }

    init(index: Int, name: String = "", locked: Bool = false, origin: SIMD2<Double> = .zero, size: SIMD2<Double> = SIMD2(256, 256),
         members: [Member] = [], objectCount: Int = 0, settings: StudioPlateSettings = StudioPlateSettings(), hasOverrides: Bool = false,
         effectiveBedType: String = "", effectivePrintSequence: String = "by layer", effectiveSpiral: Bool = false, sequentialCloneSpacing: Double? = nil) {
        self.index = index; self.name = name; self.displayName = name.isEmpty ? "Plate \(index + 1)" : name
        self.locked = locked; self.origin = origin; self.size = size; self.members = members; self.objectCount = objectCount
        self.settings = settings; self.hasOverrides = hasOverrides; self.effectiveBedType = effectiveBedType
        self.sequentialCloneSpacing = sequentialCloneSpacing
        self.effectivePrintSequence = effectivePrintSequence; self.effectiveSpiral = effectiveSpiral
    }

    init?(_ value: [String: Any]) {
        guard let index = (value["index"] as? NSNumber)?.intValue, index >= 0 else { return nil }
        func pair(_ key: String, _ fallback: SIMD2<Double>) -> SIMD2<Double> {
            let numbers = (value[key] as? [NSNumber])?.map(\.doubleValue) ?? []
            return numbers.count == 2 && numbers.allSatisfy(\.isFinite) ? SIMD2(numbers[0], numbers[1]) : fallback
        }
        let members = (value["instances"] as? [[String: Any]] ?? []).compactMap { item -> Member? in
            guard let object = item["object_id"] as? String, let instance = item["instance_id"] as? String else { return nil }
            return Member(objectID: object, instanceID: instance)
        }
        let effective = value["effective"] as? [String: Any] ?? [:]
        self.init(index: index, name: value["name"] as? String ?? "", locked: value["locked"] as? Bool ?? false,
                  origin: pair("origin_mm", .zero), size: pair("size_mm", SIMD2(256, 256)), members: members,
                  objectCount: (value["object_count"] as? NSNumber)?.intValue ?? Set(members.map(\.objectID)).count,
                  settings: StudioPlateSettings(value["settings"] as? [String: Any] ?? [:]),
                  hasOverrides: value["has_overrides"] as? Bool ?? false,
                  effectiveBedType: effective["curr_bed_type"] as? String ?? "",
                  effectivePrintSequence: effective["print_sequence"] as? String ?? "by layer",
                  effectiveSpiral: effective["spiral_mode"] as? Bool ?? false,
                  sequentialCloneSpacing: (effective["clone_spacing_mm"] as? NSNumber)?.doubleValue)
    }

    func contains(objectID: String) -> Bool { members.contains { $0.objectID == objectID } }
}

/// Bambu's plate list (PartPlateList): at most 36 plates in a grid of
/// ceil(sqrt(n)) columns, one of them active (the slicing/import context).
struct StudioPlateLayout: Equatable {
    static let maximumPlates = 36
    var active = 0
    var plates: [StudioPlate] = [StudioPlate(index: 0)]
    var columns = 1
    var globalBedType = ""
    var globalPrintSequence = "by layer"
    var globalSpiral = false

    init() {}
    init(_ value: [String: Any]) {
        let parsed = (value["plates"] as? [[String: Any]] ?? []).compactMap(StudioPlate.init)
        plates = parsed.isEmpty ? [StudioPlate(index: 0)] : parsed
        active = min(max(0, (value["active"] as? NSNumber)?.intValue ?? 0), plates.count - 1)
        columns = max(1, ((value["grid"] as? [String: Any])?["cols"] as? NSNumber)?.intValue ?? 1)
        let global = value["global"] as? [String: Any] ?? [:]
        globalBedType = global["curr_bed_type"] as? String ?? ""
        globalPrintSequence = global["print_sequence"] as? String ?? "by layer"
        globalSpiral = global["spiral_mode"] as? Bool ?? false
    }

    var activePlate: StudioPlate { plates.indices.contains(active) ? plates[active] : plates[0] }
    var count: Int { plates.count }
    var canAdd: Bool { plates.count < Self.maximumPlates }
    var canDelete: Bool { plates.count > 1 }
    func plate(containing objectID: String) -> StudioPlate? { plates.first { $0.contains(objectID: objectID) } }
    /// The plate holding this exact instance (objects can span plates).
    func plate(containing objectID: String, instanceID: String) -> StudioPlate? {
        plates.first { $0.members.contains { $0.objectID == objectID && $0.instanceID == instanceID } }
    }
    func plate(_ index: Int) -> StudioPlate? { plates.indices.contains(index) ? plates[index] : nil }
    var nonEmptyPlates: [StudioPlate] { plates.filter { !$0.isEmpty } }
}

/// Engine-owned estimate for Prepare. Preview uses the sliced paths instead.
/// The local front-left corner is the rotation pivot, as on desktop.
struct StudioPreparePrimeTower: Equatable {
    let plate: Int
    let origin: SIMD2<Float>
    let position: SIMD3<Float>
    let size: SIMD3<Float>
    let rotationDegrees: Float
    let filaments: [Int]
    let checkedClearance: Float?
    let checkedClearancePolygons: [[SIMD2<Float>]]

    init?(_ value: [String: Any]) {
        func number(_ raw: Any?) -> Double? {
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue.isFinite, abs(n.doubleValue) <= 1_000_000 else { return nil }
            return n.doubleValue
        }
        func vector(_ key: String, _ count: Int) -> [Float]? {
            guard let raw = value[key] as? [Any], raw.count == count else { return nil }
            let parsed = raw.compactMap(number)
            return parsed.count == count ? parsed.map(Float.init) : nil
        }
        guard value["visible"] as? Bool == true, value["estimated"] as? Bool == true,
              let index = number(value["plate"]), index.rounded() == index, (0..<36).contains(index),
              let origin = vector("plate_origin_mm", 2), let position = vector("position_mm", 3),
              let size = vector("size_mm", 3), size.allSatisfy({ $0 > 0 }),
              let angle = number(value["rotation_degrees"]),
              let rawFilaments = value["filaments"] as? [Any], !rawFilaments.isEmpty, rawFilaments.count <= 32 else { return nil }
        let slots = rawFilaments.compactMap(number)
        guard slots.count == rawFilaments.count,
              slots.allSatisfy({ $0.rounded() == $0 && (1...32).contains($0) }) else { return nil }
        plate = Int(index); self.origin = SIMD2(origin[0], origin[1])
        self.position = SIMD3(position[0], position[1], position[2])
        self.size = SIMD3(size[0], size[1], size[2]); rotationDegrees = Float(angle)
        filaments = slots.map(Int.init)
        let amount = number(value["checked_clearance_mm"]).flatMap { $0 >= 0 ? Float($0) : nil }
        let polygons = (value["checked_clearance_polygons_mm"] as? [[[Any]]])?.compactMap { polygon -> [SIMD2<Float>]? in
            guard (3...128).contains(polygon.count) else { return nil }
            let points = polygon.compactMap { point -> SIMD2<Float>? in
                guard point.count == 2, let x = number(point[0]), let y = number(point[1]) else { return nil }
                return SIMD2(Float(x), Float(y))
            }
            return points.count == polygon.count ? points : nil
        } ?? []
        if let amount, let raw = value["checked_clearance_polygons_mm"] as? [[[Any]]],
           !raw.isEmpty, raw.count == polygons.count, raw.count <= 16 {
            checkedClearance = amount; checkedClearancePolygons = polygons
        } else {
            checkedClearance = nil; checkedClearancePolygons = []
        }
    }

    func world(_ local: SIMD3<Float>) -> SIMD3<Float> {
        let angle = rotationDegrees * .pi / 180, c = cos(angle), s = sin(angle)
        return SIMD3(origin.x + position.x + c * local.x - s * local.y,
                     origin.y + position.y + s * local.x + c * local.y, position.z + local.z)
    }

    /// Native points are already rotated and plate-local; apply origin once.
    func checkedClearanceWorldPolygons(delta: SIMD2<Float> = .zero) -> [[SIMD3<Float>]] {
        checkedClearancePolygons.map { polygon in
            polygon.map { SIMD3(origin.x + $0.x + delta.x, origin.y + $0.y + delta.y, position.z) }
        }
    }

    /// Ray/rotated-box picking, using the same corner pivot as rendering.
    func rayDistance(origin rayOrigin: SIMD3<Float>, direction: SIMD3<Float>) -> Float? {
        guard rayOrigin.x.isFinite, rayOrigin.y.isFinite, rayOrigin.z.isFinite,
              direction.x.isFinite, direction.y.isFinite, direction.z.isFinite,
              simd_length_squared(direction) > 1e-12 else { return nil }
        let a = -rotationDegrees * .pi / 180, c = cos(a), s = sin(a)
        func turn(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(c * p.x - s * p.y, s * p.x + c * p.y, p.z) }
        let o = turn(rayOrigin - world(.zero)), d = turn(direction)
        var near: Float = 0, far = Float.infinity
        for axis in 0..<3 {
            if abs(d[axis]) < 1e-7 {
                if o[axis] < 0 || o[axis] > size[axis] { return nil }
            } else {
                let first = -o[axis] / d[axis], second = (size[axis] - o[axis]) / d[axis]
                near = max(near, min(first, second)); far = min(far, max(first, second))
                if near > far { return nil }
            }
        }
        return far >= 0 ? near : nil
    }

    /// Desktop's unsliced box is striped along depth in filament order.
    /// Packed position + normal matches the ordinary model mesh pipeline.
    func stripeVertices(_ stripe: Int) -> [Float] {
        guard filaments.indices.contains(stripe) else { return [] }
        let low = Float(stripe) * size.y / Float(filaments.count)
        let high = Float(stripe + 1) * size.y / Float(filaments.count)
        let corners: [SIMD3<Float>] = [
            SIMD3(0, low, 0), SIMD3(size.x, low, 0), SIMD3(size.x, high, 0), SIMD3(0, high, 0),
            SIMD3(0, low, size.z), SIMD3(size.x, low, size.z), SIMD3(size.x, high, size.z), SIMD3(0, high, size.z)
        ].map(world)
        let faces = [[0, 3, 2, 1], [4, 5, 6, 7], [0, 1, 5, 4], [3, 7, 6, 2], [0, 4, 7, 3], [1, 2, 6, 5]]
        var vertices: [Float] = []
        for face in faces {
            let a = corners[face[0]], b = corners[face[1]], c = corners[face[2]]
            let normal = simd_normalize(simd_cross(b - a, c - a))
            for index in [0, 1, 2, 0, 2, 3] {
                let point = corners[face[index]]
                vertices += [point.x, point.y, point.z, normal.x, normal.y, normal.z]
            }
        }
        return vertices
    }
}

struct StudioInstance: Identifiable, Equatable, Sendable {
    let id: String
    let offset: [Double]
    let rotation: [Double]
    let scale: [Double]
    var printable = true
    /// ±1 per object axis (the engine keeps it across transforms).
    var mirror: [Double] = [1, 1, 1]
    /// The instance's exact 3 × 3 linear matrix, row-major (rotation · scale · mirror).
    var linear: [Double]? = nil
    /// The engine's exact world bounds of this instance, mm.
    var boundsMin: [Double]? = nil
    var boundsMax: [Double]? = nil
}
/// The five kinds of volume in an object (desktop ModelVolumeType 0–4;
/// docs/specs/modifiers-and-per-object-settings.md).
enum StudioVolumeKind: Int, CaseIterable, Identifiable, Sendable {
    case part = 0, negative, modifier, blocker, enforcer

    var id: Int { rawValue }
    /// The engine's wire name.
    var wire: String {
        switch self {
        case .part: return "part"
        case .negative: return "negative"
        case .modifier: return "modifier"
        case .blocker: return "support_blocker"
        case .enforcer: return "support_enforcer"
        }
    }
    var title: String {
        switch self {
        case .part: return "Part"
        case .negative: return "Negative part"
        case .modifier: return "Modifier"
        case .blocker: return "Support blocker"
        case .enforcer: return "Support enforcer"
        }
    }
    /// Desktop's menu words ("Add part", "Add modifier", …).
    var addTitle: String { "Add " + title.lowercased() }
    /// Plain words under the menu item (spec 2.1).
    var subtitle: String {
        switch self {
        case .part: return "Prints as part of the object"
        case .negative: return "Cuts a hole"
        case .modifier: return "Changes settings inside it"
        case .blocker: return "No supports inside it"
        case .enforcer: return "Supports inside it"
        }
    }
    var symbol: String {
        switch self {
        case .part: return "cube.fill"
        case .negative: return "cube.transparent"
        case .modifier: return "slider.horizontal.3"
        case .blocker: return "nosign"
        case .enforcer: return "plus.diamond"
        }
    }
    /// Only parts and modifiers have settings and a filament (desktop).
    var hasSettings: Bool { self == .part || self == .modifier }
}

/// The shapes desktop adds as parts (GUI_Factories.cpp, bundled-file shapes left out).
enum StudioVolumeShape: String, CaseIterable, Identifiable, Sendable {
    case cube, cylinder, hexPrism = "hex_prism", sphere, cone
    var id: String { rawValue }
    var title: String {
        switch self {
        case .cube: return "Cube"
        case .cylinder: return "Cylinder"
        case .hexPrism: return "Hexagonal prism"
        case .sphere: return "Sphere"
        case .cone: return "Cone"
        }
    }
    var symbol: String {
        switch self {
        case .cube: return "cube"
        case .cylinder: return "cylinder"
        case .hexPrism: return "hexagon"
        case .sphere: return "circle"
        case .cone: return "cone"
        }
    }
}

/// One volume of an object: a part, hole, modifier, blocker or enforcer,
/// placed in object coordinates.
struct StudioVolume: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var kind: StudioVolumeKind
    /// 1-based; 0 follows the object (a modifier's "Default").
    var filament: Int
    var offset: [Double]
    var rotation: [Double]
    var scale: [Double]
    /// Its size in the object (after its own scale), mm.
    var size: [Double]
    /// Its own settings (keys other than `extruder`).
    var ownSettings: [String: String]
    /// The full mesh's triangles (Simplify shows them).
    var triangleCount = 0
    /// nil means the snapshot did not establish whether this part is painted.
    var materialPainted: Bool? = nil
    /// Desktop's text info for letters made by Add text (editable).
    var text: StudioTextInfo?
    /// Desktop's SVG shape for a part made by Add SVG (editable).
    var svg: StudioSVGInfo?
    /// Desktop's unit conversion: "inch" or "meter" when converted, else "".
    var units = ""
    /// Desktop's object-list warning: what is wrong with this part's mesh (nil: nothing).
    var meshIssues: StudioMeshIssues?

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, let kind = StudioVolumeKind(rawValue: (json["type"] as? NSNumber)?.intValue ?? -1) else { return nil }
        func vector(_ key: String, _ fallback: [Double]) -> [Double] {
            let values = (json[key] as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue } ?? []
            return values.count == 3 ? values : fallback
        }
        self.id = id
        name = json["name"] as? String ?? ""
        self.kind = kind
        filament = (json["extruder"] as? NSNumber)?.intValue ?? 0
        offset = vector("offset_mm", [0, 0, 0])
        rotation = vector("rotation_degrees", [0, 0, 0])
        scale = vector("scale", [1, 1, 1])
        if let bounds = json["local_bounds"] as? [String: Any],
           let low = (bounds["min"] as? [Any])?.compactMap({ ($0 as? NSNumber)?.doubleValue }), low.count == 3,
           let high = (bounds["max"] as? [Any])?.compactMap({ ($0 as? NSNumber)?.doubleValue }), high.count == 3 {
            size = zip(high, low).map { $0 - $1 }
        } else { size = [0, 0, 0] }
        ownSettings = StudioObject.ownSettingValues(from: json["config"] as? [String: Any] ?? [:])
        triangleCount = (json["triangle_count"] as? NSNumber)?.intValue ?? 0
        materialPainted = json["material_painted"] as? Bool
        text = (json["text"] as? [String: Any]).flatMap(StudioTextInfo.init(json:))
        svg = (json["svg"] as? [String: Any]).flatMap(StudioSVGInfo.init(json:))
        units = json["units"] as? String ?? ""
        meshIssues = (json["mesh_issues"] as? [String: Any]).flatMap(StudioMeshIssues.init(json:))
    }
}

/// What the engine found wrong with a mesh (desktop ObjectList::get_mesh_errors_info):
/// errors that are still there, and how many it repaired by itself on import.
struct StudioMeshIssues: Equatable, Sendable {
    var openEdges = 0
    var nonManifoldEdges = 0
    var nonManifoldVertices = 0
    var reversedFaces = false
    /// Errors the import already repaired (information only).
    var repaired = 0

    init(openEdges: Int = 0, nonManifoldEdges: Int = 0, nonManifoldVertices: Int = 0, reversedFaces: Bool = false, repaired: Int = 0) {
        self.openEdges = openEdges; self.nonManifoldEdges = nonManifoldEdges; self.nonManifoldVertices = nonManifoldVertices
        self.reversedFaces = reversedFaces; self.repaired = repaired
    }

    init?(json: [String: Any]) {
        func count(_ key: String) -> Int { max(0, (json[key] as? NSNumber)?.intValue ?? 0) }
        openEdges = count("open_edges"); nonManifoldEdges = count("non_manifold_edges")
        nonManifoldVertices = count("non_manifold_vertices"); repaired = count("repaired")
        reversedFaces = json["reversed_faces"] as? Bool ?? false
        if !hasErrors && repaired == 0 { return nil }
    }

    /// Something is still wrong: the model may slice with holes or missing walls.
    var hasErrors: Bool { openEdges > 0 || nonManifoldEdges > 0 || nonManifoldVertices > 0 || reversedFaces }

    static func + (a: StudioMeshIssues, b: StudioMeshIssues) -> StudioMeshIssues {
        StudioMeshIssues(openEdges: a.openEdges + b.openEdges, nonManifoldEdges: a.nonManifoldEdges + b.nonManifoldEdges,
                         nonManifoldVertices: a.nonManifoldVertices + b.nonManifoldVertices,
                         reversedFaces: a.reversedFaces || b.reversedFaces, repaired: a.repaired + b.repaired)
    }

    /// "12 open edges, 3 non-manifold edges": the errors still there, in desktop's words.
    var errorWords: String {
        func plural(_ count: Int, _ one: String, _ many: String) -> String? { count > 0 ? "\(count.formatted()) \(count == 1 ? one : many)" : nil }
        return [plural(openEdges, "open edge", "open edges"), plural(nonManifoldEdges, "non-manifold edge", "non-manifold edges"),
                plural(nonManifoldVertices, "non-manifold vertex", "non-manifold vertices"),
                reversedFaces ? "reversed faces" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}

/// One of desktop's brim ears: a disc on the plate (world mm) that prints
/// with the brim to hold a corner down.
struct StudioBrimEar: Equatable, Sendable {
    let position: SIMD2<Double>
    let radius: Double
}

/// Desktop's Height range modifier: settings for the object between two
/// heights (mm above its bottom), e.g. a finer layer height or more infill.
struct StudioLayerRange: Identifiable, Equatable, Sendable {
    let from: Double
    let to: Double
    /// Its own settings (keys other than `extruder`).
    var ownSettings: [String: String]
    var id: String { Self.id(from: from, to: to) }
    static func id(from: Double, to: Double) -> String { "\(from)-\(to)" }
    var title: String {
        func mm(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...2))) }
        return "\(mm(from))–\(mm(to)) mm"
    }

    init(from: Double, to: Double, ownSettings: [String: String] = [:]) {
        self.from = from; self.to = to; self.ownSettings = ownSettings
    }

    init?(json: [String: Any]) {
        guard let values = (json["range"] as? [Any])?.compactMap({ ($0 as? NSNumber)?.doubleValue }), values.count == 2 else { return nil }
        self.init(from: values[0], to: values[1], ownSettings: StudioObject.ownSettingValues(from: json["config"] as? [String: Any] ?? [:]))
    }
}

struct StudioObject: Identifiable, Equatable {
    let id: String
    let name: String
    let instances: [StudioInstance]
    let dimensions: [Double]
    /// Lowest point of the object in world Z (0 when it rests on the plate).
    var bottom: Double = 0
    /// Whole-object filament (1-based), as the desktop object list shows it.
    var filament = 1
    /// Distinct filaments its parts print with (painted parts may add more).
    var partFilaments: [Int] = []
    var printable = true
    var adaptiveLayers = false
    var partCount = 1
    /// Every volume, in desktop's order (parts, holes, modifiers, blockers, enforcers).
    var volumes: [StudioVolume] = []
    /// Height range modifiers, lowest first.
    var layerRanges: [StudioLayerRange] = []
    /// Brim ears on the plate under the first copy.
    var brimEars: [StudioBrimEar] = []
    /// The object's own settings (desktop object list "Settings"): serialized
    /// values that replace Global for this object. Never holds `extruder`,
    /// which is the object's filament (`filament`).
    var ownSettings: [String: String] = [:]
    /// A half (or connector holder) of a cut, linked to the others: desktop
    /// refuses structural edits until Invalidate cut info.
    var cutLinked = false
    /// The mesh errors of all its parts together (nil: none, and nothing was repaired on import).
    var meshIssues: StudioMeshIssues? {
        volumes.compactMap(\.meshIssues).reduce(StudioMeshIssues?.none) { total, next in total.map { $0 + next } ?? next }
    }
    /// A mesh error is still there: the object list marks it and offers Repair.
    var hasMeshErrors: Bool { volumes.contains { $0.meshIssues?.hasErrors == true } }
    var hasOwnSettings: Bool { !ownSettings.isEmpty }
    /// The modifiers spec's name for the same values.
    var overrides: [String: String] { ownSettings }

    /// The snapshot object's `config` without the filament key.
    static func ownSettingValues(from config: [String: Any]) -> [String: String] {
        var settings: [String: String] = [:]
        for (key, value) in config where key != "extruder" {
            if let text = value as? String { settings[key] = text }
            else if let number = value as? NSNumber { settings[key] = number.stringValue }
        }
        return settings
    }
}

/// Applied values that differ from the current presets: desktop's orange
/// "modified" labels and reset arrows. From the core's `preset_diff`
/// (also called `preset_modified`), which compares the project with its
/// current presets composed fresh. Identity, topology, colour and placement
/// keys are never reported.
struct StudioPresetDifference: Equatable {
    struct Entry: Equatable {
        let key: String
        /// The project's value (a filament entry: that filament's element).
        let value: String
        /// The preset's value (a filament entry: that filament's element).
        let presetValue: String
        /// The whole serialized option that resets only this entry, for `settings`.
        let resetValue: String
    }
    /// One preset: process, printer, or one project filament.
    struct Scope: Equatable {
        var preset = ""
        var entries: [Entry] = []
        var keys: [String] { entries.map(\.key) }
        var isEmpty: Bool { entries.isEmpty }
        func contains(_ key: String) -> Bool { entries.contains { $0.key == key } }
        func entry(_ key: String) -> Entry? { entries.first { $0.key == key } }
    }
    var process = Scope()
    var printer = Scope()
    /// One scope per project filament, in filament order (index 0 = filament 1).
    var filaments: [Scope] = []
    /// The whole option that restores every reported difference of a key.
    var resetValues: [String: String] = [:]
    /// The document revision the difference describes.
    var revision: UInt64?

    var isEmpty: Bool { process.isEmpty && printer.isEmpty && filaments.allSatisfy(\.isEmpty) }
    var count: Int { process.entries.count + printer.entries.count + filaments.reduce(0) { $0 + $1.entries.count } }
    /// Every modified key in any scope.
    var modifiedKeys: Set<String> {
        Set(process.keys + printer.keys + filaments.flatMap(\.keys))
    }

    init() {}
    init(_ value: [String: Any]) {
        func scope(_ value: Any?) -> Scope {
            let value = value as? [String: Any] ?? [:]
            let entries = (value["keys"] as? [[String: Any]] ?? []).compactMap { row -> Entry? in
                guard let key = row["key"] as? String, let current = row["value"] as? String,
                      let preset = row["preset_value"] as? String else { return nil }
                return Entry(key: key, value: current, presetValue: preset, resetValue: row["reset_value"] as? String ?? preset)
            }
            return Scope(preset: value["preset"] as? String ?? "", entries: entries)
        }
        process = scope(value["process"])
        printer = scope(value["printer"])
        let rows = value["filaments"] as? [[String: Any]] ?? []
        filaments = rows.enumerated()
            .map { offset, row in ((row["index"] as? NSNumber)?.intValue ?? offset, scope(row)) }
            .sorted { $0.0 < $1.0 }.map { $0.1 }
        resetValues = (value["reset_values"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
        if let number = value["revision"] as? NSNumber, number.int64Value >= 0 { revision = number.uint64Value }
    }

    /// Whether `key` differs from its preset. `filament` (0-based) asks about
    /// one filament's value; nil asks about any scope.
    func isModified(_ key: String, filament: Int? = nil) -> Bool { entry(key, filament: filament) != nil }

    /// The difference for `key`: a process or printer entry, or the entry of
    /// `filament` (nil: the first modified filament).
    func entry(_ key: String, filament: Int? = nil) -> Entry? {
        if let entry = process.entry(key) ?? printer.entry(key) { return entry }
        if let filament { return filaments.indices.contains(filament) ? filaments[filament].entry(key) : nil }
        return filaments.lazy.compactMap { $0.entry(key) }.first
    }

    func presetValue(for key: String, filament: Int? = nil) -> String? { entry(key, filament: filament)?.presetValue }

    /// The `settings` values that put `keys` back to their preset values.
    /// `filament` limits filament keys to that filament; nil resets them on
    /// every filament. Keys without a difference are left out.
    func resetSettings(for keys: [String], filament: Int? = nil) -> [String: String] {
        var values: [String: String] = [:]
        for key in keys {
            let isFilamentKey = process.entry(key) == nil && printer.entry(key) == nil
            if isFilamentKey, let filament {
                if filaments.indices.contains(filament), let entry = filaments[filament].entry(key) { values[key] = entry.resetValue }
            } else if let value = resetValues[key] {
                values[key] = value
            }
        }
        return values
    }
}
struct StudioNozzleFlow: Equatable, Identifiable {
    let value: Int
    let label: String
    let variant: String
    var id: Int { value }
    // These are the pinned NozzleVolumeType values (2 is Hybrid: a mix, never one nozzle's type).
    static let labels = [0: "Standard", 1: "High Flow", 3: "TPU High Flow", 4: "TPU285", 5: "E3D High Flow"]
    static func label(_ value: Int) -> String { labels[value] ?? "Unknown flow (\(value))" }
}
struct StudioNozzleCapability: Equatable, Identifiable {
    let logicalExtruder: Int
    let maximumCount: Int
    let defaultVolumeType: Int
    let flows: [StudioNozzleFlow]
    /// The nozzles a fresh setup starts with. A printer with a hotend rack may ship a mix
    /// (H3C: eight Standard and one TPU285); nil means "all of the default type".
    var defaultMix: [StudioNozzleCount]? = nil
    var id: Int { logicalExtruder }

    var defaultConfiguration: [StudioNozzleCount] {
        if let defaultMix, defaultMix.contains(where: { $0.count > 0 }) { return defaultMix }
        return [StudioNozzleCount(volumeType: defaultVolumeType, count: maximumCount)]
    }
    /// The flow mode of the default nozzles: their one type, or 2 (mixed).
    var defaultMode: Int {
        let active = defaultConfiguration.filter { $0.count > 0 }
        return active.count > 1 ? 2 : (active.first?.volumeType ?? defaultVolumeType)
    }
}
struct StudioNozzleCount: Equatable {
    var volumeType: Int
    var count: Int
    /// Several nozzle sizes on one plate (H3C): this run of hotends' own size ("0.2"). nil: the
    /// printer preset's size, as on every other printer.
    var diameter: String? = nil
    var commandValue: [String: Any] {
        var value: [String: Any] = ["volume_type": volumeType, "count": count]
        if let diameter { value["diameter"] = diameter }
        return value
    }
    /// One entry per (size, flow): the identity duplicate checks use.
    var kind: String { (diameter ?? "") + "#" + String(volumeType) }
}

/// Settings the engine sets for each nozzle size when several sizes print on one plate
/// (PrintConfig.cpp is_multi_nozzle_auto_option, 2.9.1); desktop shows them as "Auto".
enum StudioSeveralSizesAuto {
    static let keys: Set<String> = [
        "retraction_length", "min_layer_height", "max_layer_height", "ironing_inset", "wall_loops",
        "top_shell_layers", "bottom_shell_layers", "top_shell_thickness", "bottom_shell_thickness",
        "top_color_penetration_layers", "bottom_color_penetration_layers", "support_top_z_distance",
        "support_bottom_z_distance", "prime_tower_feedrate_factor", "prime_tower_line_width", "prime_tower_ramming_line_width",
    ]
}

/// A printer with a hotend rack that can print several nozzle sizes on one plate (2.9.1, H3C):
/// its sizes, the preset the mode uses, and which size and flow pairs Bambu makes.
struct StudioSeveralSizes: Equatable {
    let sizes: [String]
    let anchor: String
    let made: [StudioNozzleCount]

    init?(_ value: Any?) {
        guard let row = value as? [String: Any], let sizes = row["sizes"] as? [String], !sizes.isEmpty,
              let anchor = row["anchor"] as? String else { return nil }
        self.sizes = sizes.sorted { (Double($0) ?? 0) < (Double($1) ?? 0) }
        self.anchor = anchor
        made = (row["made"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let size = entry["diameter"] as? String, let type = entry["volume_type"] as? Int else { return nil }
            return StudioNozzleCount(volumeType: type, count: 1, diameter: size)
        }
    }
    init(sizes: [String], anchor: String, made: [StudioNozzleCount]) { self.sizes = sizes; self.anchor = anchor; self.made = made }

    func flows(at size: String) -> [Int] { made.filter { $0.diameter == size }.map(\.volumeType) }
}
struct StudioPreset: Identifiable {
    var id: String { name }
    let name: String
    let alias: String
    let compatible: Bool
    var nozzleCount: Int = 1
    var system: Bool? = nil
    var vendor = ""
    var filamentVendor = ""
    var filamentType = ""
    var filamentID = ""
    var settingID = ""
    var inherits = ""
    var printerModel = ""
    var printerVariant = ""
    var defaultProcess = ""
    var defaultFilaments: [String] = []
    var nozzleDiameters: [Double] = []
    var nozzleCapabilities: [StudioNozzleCapability] = []
    var filamentExtruderVariants: [String] = []
    var mappingModes: [String] = []
    /// Printer presets with a hotend rack (H3C): several nozzle sizes on one plate.
    var severalSizes: StudioSeveralSizes? = nil
    /// Filament presets, listed for a rack printer: the nozzle sizes this filament has presets for.
    var nozzleSizes: [String] = []
    /// Filament presets only: the serialized device-side options (temperature
    /// range, default colours, AMS drying values), keyed by option name.
    var device: [String: String] = [:]
    /// Printer presets only: logical extruder index -> physical extruder id (H2C [1, 0]).
    var physicalExtruderMap: [Int] = []
    /// Bambu's, the owner's (Files › Studio › Presets) or one saved in the open project.
    var origin: StudioPresetOrigin = .system
    /// A root has no parent: a system preset, or a user preset made as a new
    /// filament or printer. The AMS matches spool IDs against roots only.
    var isRoot = false
    /// User presets that inherit from this one.
    var usedBy = 0
    /// User presets: the file, relative to the presets folder.
    var file = ""

    /// Prepare uses the upstream alias when available; identity is always `name`.
    var displayName: String { alias.isEmpty ? name : alias }
    /// Desktop's preset list groups (PresetComboBoxes): user, project, system.
    var originTitle: String { origin.title }
    var printerGroupID: String {
        system == true && !printerModel.isEmpty ? "model:" + printerModel : "preset:" + name
    }
    var printerGroupTitle: String {
        system == true && !printerModel.isEmpty ? printerModel : displayName
    }
    var nozzleLabel: String {
        if let diameter = Double(printerVariant), diameter.isFinite, diameter > 0 { return printerVariant + " mm nozzle" }
        if !nozzleDiameters.isEmpty, nozzleDiameters.allSatisfy({ $0.isFinite && $0 > 0 }) {
            return nozzleDiameters.map { String(format: "%g", $0) }.joined(separator: " / ") + " mm nozzle"
        }
        return printerVariant.isEmpty ? displayName : printerVariant
    }
}
struct ProfileCatalogState {
    var printers: [StudioPreset] = []
    var processes: [StudioPreset] = []
    var filaments: [StudioPreset] = []
    init() {}
    init(_ value: [String: Any]) {
        func presets(_ key: String) -> [StudioPreset] {
            (value[key] as? [[String: Any]] ?? []).compactMap { row in
                guard let name = row["name"] as? String, !name.isEmpty else { return nil }
                let diameters = row["nozzle_diameters"] as? [Double] ?? []
                return StudioPreset(name: name, alias: row["alias"] as? String ?? "", compatible: row["compatible"] as? Bool ?? true,
                                    nozzleCount: max(1, diameters.count), system: row["system"] as? Bool,
                                    vendor: row["vendor"] as? String ?? "",
                                    filamentVendor: row["filament_vendor"] as? String ?? "", filamentType: row["filament_type"] as? String ?? "",
                                    filamentID: row["filament_id"] as? String ?? "", settingID: row["setting_id"] as? String ?? "",
                                    inherits: row["inherits"] as? String ?? "",
                                    printerModel: row["printer_model"] as? String ?? "",
                                    printerVariant: row["printer_variant"] as? String ?? "",
                                    defaultProcess: row["default_print_profile"] as? String ?? "",
                                    defaultFilaments: row["default_filaments"] as? [String] ?? [], nozzleDiameters: diameters,
                                    nozzleCapabilities: (row["nozzle_capabilities"] as? [[String: Any]] ?? []).compactMap { entry in
                                        guard let logical = entry["logical_extruder"] as? Int,
                                              let maximum = entry["maximum_count"] as? Int,
                                              let defaultFlow = entry["default_volume_type"] as? Int else { return nil }
                                        let flows = (entry["flow_types"] as? [[String: Any]] ?? []).compactMap { flow -> StudioNozzleFlow? in
                                            guard let value = flow["value"] as? Int, let label = flow["label"] as? String,
                                                  let variant = flow["variant"] as? String else { return nil }
                                            return StudioNozzleFlow(value: value, label: label, variant: variant)
                                        }
                                        let mix = (entry["default_configuration"] as? [[String: Any]])?.compactMap { row -> StudioNozzleCount? in
                                            guard let type = row["volume_type"] as? Int, let count = row["count"] as? Int else { return nil }
                                            return StudioNozzleCount(volumeType: type, count: count)
                                        }
                                        return StudioNozzleCapability(logicalExtruder: logical, maximumCount: maximum,
                                                                      defaultVolumeType: defaultFlow, flows: flows, defaultMix: mix)
                                    }, filamentExtruderVariants: row["filament_extruder_variants"] as? [String] ?? [],
                                    mappingModes: row["filament_mapping_modes"] as? [String] ?? [],
                                    severalSizes: StudioSeveralSizes(row["several_sizes"]),
                                    nozzleSizes: row["nozzle_sizes"] as? [String] ?? [],
                                    device: row["device"] as? [String: String] ?? [:],
                                    physicalExtruderMap: row["physical_extruder_map"] as? [Int] ?? [],
                                    origin: StudioPresetOrigin(row["origin"] as? String, system: row["system"] as? Bool),
                                    isRoot: row["root"] as? Bool ?? false, usedBy: row["used_by"] as? Int ?? 0,
                                    file: row["file"] as? String ?? "")
            }
        }
        printers = presets("printers"); processes = presets("processes"); filaments = presets("filaments")
        problems = StudioPresetProblem.list(value["problems"])
    }
    /// User preset files that didn't load.
    var problems: [StudioPresetProblem] = []
}

enum StudioPresetOrigin: String, CaseIterable, Sendable {
    case user, project, system, other

    init(_ wire: String?, system: Bool?) {
        switch wire {
        case "user": self = .user
        case "project": self = .project
        case "system": self = .system
        case nil: self = system == false ? .user : system == true ? .system : .other
        default: self = .other
        }
    }

    /// Desktop's names, in desktop's order.
    var title: String {
        switch self {
        case .user: return "User presets"
        case .project: return "Project presets"
        case .system: return "System presets"
        case .other: return "Presets"
        }
    }
}

/// A file in the presets folder that didn't load, and why (shown in the
/// preset browser; the file itself is left as it was).
struct StudioPresetProblem: Equatable, Identifiable, Sendable {
    var id: String { file }
    let file: String
    let type: String
    let reason: String

    static func list(_ value: Any?) -> [StudioPresetProblem] {
        (value as? [[String: Any]] ?? []).compactMap { row in
            guard let file = row["file"] as? String, let reason = row["reason"] as? String else { return nil }
            return StudioPresetProblem(file: file, type: row["type"] as? String ?? "", reason: reason)
        }
    }
}

enum StudioProfileChoice {
    /// The saved group is process, one entry per filament, then machine.
    /// A parent supplies choices for the existing profile only when its
    /// hardware identity agrees with the saved machine.
    static func declaredPrinterParent(in config: [String: String], printers: [StudioPreset]) -> String? {
        guard let raw = config["inherits_group"], let filamentTypes = config["filament_type"],
              let model = config["printer_model"], !model.isEmpty,
              let variant = config["printer_variant"], !variant.isEmpty,
              let diameters = config["nozzle_diameter"] else { return nil }
        let groups = ProfileSelection.parseSerializedStrings(raw, preservingEmptySlots: true)
        let materials = ProfileSelection.parseSerializedStrings(filamentTypes, preservingEmptySlots: true)
        let diameterFields = diameters.split(separator: ",", omittingEmptySubsequences: false)
        let sizes = diameterFields.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard !materials.isEmpty, materials.allSatisfy({ !$0.isEmpty }),
              groups.count == materials.count + 2, let parent = groups.last, !parent.isEmpty,
              !sizes.isEmpty, sizes.count == diameterFields.count,
              sizes.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let matches = printers.filter {
            $0.name == parent && $0.origin == .system && $0.printerModel == model &&
            $0.printerVariant == variant && $0.nozzleDiameters == sizes
        }
        return matches.count == 1 ? parent : nil
    }

    /// Prefer the exact compatible ID. A unique upstream alias can carry a preset
    /// across a machine change; ambiguous aliases never select an arbitrary item.
    static func compatibleIdentity(_ name: String, previous: [StudioPreset], choices: [StudioPreset]) -> String? {
        if choices.contains(where: { $0.name == name && $0.compatible }) { return name }
        guard let alias = previous.first(where: { $0.name == name })?.alias, !alias.isEmpty else { return nil }
        let matches = choices.filter { $0.compatible && $0.alias == alias }
        return matches.count == 1 ? matches[0].name : nil
    }

    static func process(for printer: String, current: String, previous: ProfileCatalogState, choices: ProfileCatalogState) -> String {
        if let retained = compatibleIdentity(current, previous: previous.processes, choices: choices.processes) { return retained }
        let preferred = choices.printers.first(where: { $0.name == printer })?.defaultProcess ?? ""
        return choices.processes.contains(where: { $0.name == preferred && $0.compatible }) ? preferred : ""
    }

    static func materials(_ names: [String], previous: ProfileCatalogState, choices: ProfileCatalogState) -> [String] {
        names.map { compatibleIdentity($0, previous: previous.filaments, choices: choices.filaments) ?? $0 }
    }

    /// Leaving several nozzle sizes: hotends keep their flows, counted per flow at the preset's size.
    static func oneSize(_ selection: ProfileSelection) -> ProfileSelection {
        var updated = selection
        updated.severalSizes = false
        updated.filamentNozzleSizes = []
        updated.nozzleConfiguration = selection.nozzleConfiguration.map { runs in
            var counts: [Int: Int] = [:]
            for run in runs where run.count > 0 { counts[run.volumeType, default: 0] += run.count }
            return counts.keys.sorted().map { StudioNozzleCount(volumeType: $0, count: counts[$0]!) }
        }
        return updated
    }

    static func defaultNozzles(for printer: StudioPreset) -> [[StudioNozzleCount]] {
        printer.nozzleCapabilities.map(\.defaultConfiguration)
    }
    static func defaultNozzleModes(for printer: StudioPreset) -> [Int] { printer.nozzleCapabilities.map(\.defaultMode) }

    /// A foreign project's extruder numbers are not physical H2C tool identities.
    /// Keep material indices (including paint), and let the new printer group
    /// them automatically. Same-model custom assignments remain untouched.
    static func adaptingRoutes(_ selection: ProfileSelection, previousPrinter: StudioPreset?,
                               printer: StudioPreset, choices: ProfileCatalogState) -> ProfileSelection {
        guard let previousPrinter, previousPrinter.printerModel != printer.printerModel else { return selection }
        var updated = selection
        updated.filamentMapMode = .automatic
        updated.filamentNozzleMap = [1]
        updated.filamentMap = selection.filaments.indices.map { index in
            let old = selection.filamentMap.indices.contains(index) ? selection.filamentMap[index] : 1
            return (1...max(1, printer.nozzleCount)).contains(old) ? old : 1
        }
        updated.filamentVolumeMap = selection.filaments.indices.map { index in
            let material = choices.filaments.first { $0.name == selection.filaments[index] && $0.compatible }
            let oldSide = updated.filamentMap[index] - 1
            let sides = [oldSide] + printer.nozzleCapabilities.indices.filter { $0 != oldSide }
            for side in sides where selection.nozzleConfiguration.indices.contains(side) {
                if let flow = printer.nozzleCapabilities[side].flows.first(where: { flow in
                    selection.nozzleConfiguration[side].contains { $0.volumeType == flow.value && $0.count > 0 } &&
                    material?.filamentExtruderVariants.contains(flow.variant) == true
                }) {
                    updated.filamentMap[index] = side + 1
                    return flow.value
                }
            }
            // Keep an incompatible material visible for the existing validator;
            // never replace it with an unrelated material merely to apply.
            return selection.filamentVolumeMap.indices.contains(index) ? selection.filamentVolumeMap[index] : 0
        }
        return updated
    }

    static func nozzleIssue(_ selection: ProfileSelection, printer: StudioPreset?) -> String? {
        guard let printer, printer.nozzleCapabilities.count == printer.nozzleCount else {
            return "Nozzle capabilities are unavailable for this printer."
        }
        guard selection.nozzleConfiguration.count == printer.nozzleCount,
              selection.nozzleVolumeTypes.count == printer.nozzleCount else {
            return "Review the configured nozzles for this printer."
        }
        var totalNozzles = 0
        for (index, entries) in selection.nozzleConfiguration.enumerated() {
            let capability = printer.nozzleCapabilities[index]
            let mode = selection.nozzleVolumeTypes[index]
            // Several sizes keep the rack's slot order, so one size and flow may come back later in it.
            guard !entries.isEmpty, selection.severalSizes || Set(entries.map(\.kind)).count == entries.count,
                  (mode == 2 || capability.flows.contains { $0.value == mode }),
                  entries.allSatisfy({ entry in entry.count >= 0 && entry.count <= capability.maximumCount &&
                      StudioNozzleFlow.labels[entry.volumeType] != nil &&
                      (entry.count == 0 || ((mode == 2 || mode == entry.volumeType) && capability.flows.contains { $0.value == entry.volumeType })) }),
                  entries.reduce(0, { $0 + $1.count }) <= capability.maximumCount else {
                return "Review flow types and nozzle counts for nozzle \(index + 1)."
            }
            let total = entries.reduce(0) { $0 + $1.count }
            if mode == 2 && total == 0 { return "A mixed-flow nozzle needs at least one configured nozzle." }
            totalNozzles += total
        }
        if totalNozzles == 0 { return "Configure at least one nozzle before applying." }
        return ProfileSelection.routingStructureIssue(modes: selection.nozzleVolumeTypes, counts: selection.nozzleConfiguration)
    }

    static func materialIssue(_ selection: ProfileSelection, index: Int, choices: ProfileCatalogState) -> String? {
        guard selection.filaments.indices.contains(index),
              selection.filamentMap.count == selection.filaments.count,
              selection.filamentVolumeMap.count == selection.filaments.count else {
            return "Every filament needs a nozzle and flow assignment."
        }
        let logicalExtruder = selection.filamentMap[index]
        guard logicalExtruder >= 1 else { return "Choose an available nozzle for filament \(index + 1)." }
        let extruder = logicalExtruder - 1
        guard let printer = choices.printers.first(where: { $0.name == selection.printer }),
              printer.nozzleCapabilities.indices.contains(extruder),
              selection.nozzleConfiguration.indices.contains(extruder) else {
            return "Choose an available nozzle for filament \(index + 1)."
        }
        if selection.filamentMapMode.isAutomatic {
            guard let material = choices.filaments.first(where: { $0.name == selection.filaments[index] && $0.compatible }) else {
                return "Choose a compatible preset for filament \(index + 1)."
            }
            let hasCandidate = printer.nozzleCapabilities.enumerated().contains { extruder, capability in
                selection.nozzleConfiguration.indices.contains(extruder) && capability.flows.contains { flow in
                    selection.nozzleConfiguration[extruder].contains { $0.volumeType == flow.value && $0.count > 0 } &&
                    material.filamentExtruderVariants.contains(flow.variant)
                }
            }
            return hasCandidate ? nil : "Filament \(index + 1) has no compatible configured nozzle for automatic grouping."
        }
        let volume = selection.filamentVolumeMap[index]
        guard selection.nozzleConfiguration[extruder].contains(where: { $0.volumeType == volume && $0.count > 0 }),
              let flow = printer.nozzleCapabilities[extruder].flows.first(where: { $0.value == volume }) else {
            return "Choose a configured flow type for filament \(index + 1)."
        }
        guard let material = choices.filaments.first(where: { $0.name == selection.filaments[index] && $0.compatible }),
              material.filamentExtruderVariants.contains(flow.variant) else {
            return "Filament \(index + 1) needs a compatible preset with a \(flow.label) variant."
        }
        return nil
    }
}
struct ProfileSelection: Equatable {
    var printer = "Bambu Lab H2C 0.4 nozzle"
    var process = "0.20mm Standard @BBL H2C"
    var filaments = ["Generic PLA @BBL H2C 0.4 nozzle"]
    var filamentMap = [1]
    var filamentVolumeMap = [0]
    var filamentMapMode: StudioFilamentMappingMode = .automatic
    var filamentNozzleMap = [1]
    var nozzleVolumeTypes = [0, 0]
    var nozzleConfiguration = [[StudioNozzleCount(volumeType: 0, count: 1)], [StudioNozzleCount(volumeType: 0, count: 6)]]
    var bedType = "Textured PEI Plate"
    var commandValue: [String: Any] {
        var value: [String: Any] = ["printer": printer, "process": process, "filaments": filaments, "filament_map": filamentMap,
         "filament_volume_map": filamentVolumeMap, "nozzle_configuration": nozzleConfiguration.map { $0.map(\.commandValue) },
         "filament_map_mode": filamentMapMode.rawValue, "filament_nozzle_map": filamentNozzleMap,
         "nozzle_volume_types": nozzleVolumeTypes,
         "overrides": ["curr_bed_type": bedType]]
        if severalSizes {
            value["multi_nozzle_diameter_mode"] = true
            value["filament_nozzle_diameters"] = alignedNozzleSizes
        }
        return value
    }

    /// Several nozzle sizes on one plate (desktop's "Multi-diameter mode", H3C): each hotend run
    /// carries its size and each filament prints with one size.
    var severalSizes = false
    /// Per filament, its nozzle size ("0.2"), in several-sizes mode.
    var filamentNozzleSizes: [String] = []
    /// One size per filament: a filament added without one takes the one before it.
    var alignedNozzleSizes: [String] {
        filaments.indices.map { index in
            filamentNozzleSizes.indices.contains(index) ? filamentNozzleSizes[index]
                : (filamentNozzleSizes.last ?? nozzleConfiguration.first?.first?.diameter ?? "0.4")
        }
    }
    /// The sizes the hotends are set to, smallest first.
    var hotendSizes: [String] {
        Array(Set(nozzleConfiguration.flatMap { $0.filter { $0.count > 0 }.compactMap(\.diameter) }))
            .sorted { (Double($0) ?? 0) < (Double($1) ?? 0) }
    }

    func hasSameProfileInputs(as other: ProfileSelection) -> Bool {
        printer == other.printer && process == other.process && filaments == other.filaments &&
        nozzleVolumeTypes == other.nozzleVolumeTypes && nozzleConfiguration == other.nozzleConfiguration && bedType == other.bedType &&
        severalSizes == other.severalSizes && (!severalSizes || alignedNozzleSizes == other.alignedNozzleSizes)
    }
    func hasSameRouting(as other: ProfileSelection) -> Bool {
        filamentMapMode == other.filamentMapMode && filamentMap == other.filamentMap &&
        filamentVolumeMap == other.filamentVolumeMap && filamentNozzleMap == other.filamentNozzleMap
    }

    /// Imported configurations stay exact. Missing or malformed mapping data
    /// becomes an explicit load error instead of acquiring a default assignment.
    mutating func readMappings(from settings: [String: String]) throws {
        func integers(_ key: String) throws -> [Int] {
            guard let text = settings[key], !text.isEmpty else { throw StudioProblem.message("Missing \(key) in print setup.") }
            return try text.split(separator: ",", omittingEmptySubsequences: false).map { value in
                guard let number = Int(value.trimmingCharacters(in: .whitespaces)) else {
                    throw StudioProblem.message("Invalid \(key) in print setup.")
                }
                return number
            }
        }
        let extruders = try integers("filament_map")
        let flows = try integers("filament_volume_map")
        guard let mappingMode = StudioFilamentMappingMode(rawValue: settings["filament_map_mode"] ?? "Auto For Flush") else {
            throw StudioProblem.message("The print setup has a filament grouping Polyform Slicer doesn't know.")
        }
        let nozzleMap = settings["filament_nozzle_map"] == nil ? [1] :
            (settings["filament_nozzle_map"]!.isEmpty ? [] : try integers("filament_nozzle_map"))
        if mappingMode == .customNozzles && (nozzleMap.count != filaments.count || nozzleMap.contains(where: { $0 < 0 })) {
            throw StudioProblem.message("Custom nozzles need a nozzle chosen for every filament.")
        }
        guard extruders.count == filaments.count, flows.count == filaments.count else {
            throw StudioProblem.message("Some filaments have no nozzle or hotend type yet.")
        }
        guard let modesText = settings["nozzle_volume_type"], !modesText.isEmpty else {
            throw StudioProblem.message("The print setup has no hotend types.")
        }
        let modes = try modesText.split(separator: ",", omittingEmptySubsequences: false).map { text in
            let label = text.trimmingCharacters(in: .whitespaces)
            if label == "Hybrid" { return 2 }
            guard let mode = StudioNozzleFlow.labels.first(where: { $0.value == label })?.key else {
                throw StudioProblem.message("The print setup has a nozzle mode Polyform Slicer doesn't know.")
            }
            return mode
        }
        guard extruders.allSatisfy({ $0 >= 1 && $0 <= modes.count }), flows.allSatisfy({ StudioNozzleFlow.labels[$0] != nil }) else {
            throw StudioProblem.message("A filament is set to a nozzle or hotend type this printer doesn't have.")
        }
        severalSizes = settings["multi_nozzle_diameter_mode"] == "1"
        filamentNozzleSizes = severalSizes ? Self.parseSerializedStrings(settings["filament_diameter_map"] ?? "") : []
        if severalSizes {
            // Each hotend's own size: the per-slot keys, in slot order, kept as runs.
            let perExtruder = try integers("extruder_nozzle_count")
            let sizes = (settings["extruder_nozzle_diameter"] ?? "").split(separator: ",").map { Self.sizeText(String($0)) }
            let types = try (settings["extruder_nozzle_volume_type"] ?? "").split(separator: ",").map { text -> Int in
                guard let type = StudioNozzleFlow.labels.first(where: { $0.value == text.trimmingCharacters(in: .whitespaces) })?.key else {
                    throw StudioProblem.message("The print setup has a hotend type Polyform Slicer doesn't know.")
                }
                return type
            }
            guard perExtruder.count == modes.count, sizes.count == types.count, perExtruder.reduce(0, +) == sizes.count,
                  filamentNozzleSizes.count == filaments.count else {
                throw StudioProblem.message("Some hotends have no size yet.")
            }
            var offset = 0
            let runs: [[StudioNozzleCount]] = perExtruder.map { count in
                var extruder: [StudioNozzleCount] = []
                for slot in offset..<(offset + count) {
                    if let last = extruder.last, last.diameter == sizes[slot], last.volumeType == types[slot] { extruder[extruder.count - 1].count += 1 }
                    else { extruder.append(StudioNozzleCount(volumeType: types[slot], count: 1, diameter: sizes[slot])) }
                }
                offset += count
                return extruder
            }
            filamentNozzleSizes = filamentNozzleSizes.map(Self.sizeText)
            try Self.validateResolvedRouting(settings: settings, extruders: extruders, flows: flows, modes: modes, counts: runs, grouping: mappingMode, nozzleMap: nozzleMap)
            filamentMap = extruders; filamentVolumeMap = flows; nozzleVolumeTypes = modes; nozzleConfiguration = runs
            filamentMapMode = mappingMode; filamentNozzleMap = nozzleMap
            return
        }
        let stats = settings["extruder_nozzle_stats"] ?? ""
        // Upstream legacy projects have no stats: each concrete extruder mode
        // denotes one implicit nozzle. Preserve flow; never invent Hybrid data.
        if stats.isEmpty {
            guard !modes.contains(2) else { throw StudioProblem.message("Choose how many of each hotend type the printer has.") }
            let implicit = modes.map { [StudioNozzleCount(volumeType: $0, count: 1)] }
            try Self.validateResolvedRouting(settings: settings, extruders: extruders, flows: flows, modes: modes, counts: implicit, grouping: mappingMode, nozzleMap: nozzleMap)
            filamentMap = extruders; filamentVolumeMap = flows; nozzleVolumeTypes = modes
            filamentMapMode = mappingMode; filamentNozzleMap = nozzleMap
            nozzleConfiguration = implicit
            return
        }
        let counts: [[StudioNozzleCount]] = try Self.parseSerializedStrings(stats).map { row in
            try row.split(separator: "|", omittingEmptySubsequences: false).map { entry in
                let pieces = entry.split(separator: "#", omittingEmptySubsequences: false)
                guard pieces.count == 2, !pieces[1].isEmpty, pieces[1].allSatisfy({ $0 >= "0" && $0 <= "9" }),
                      let count = Int(pieces[1]), count >= 0,
                      let volume = StudioNozzleFlow.labels.first(where: { $0.value == String(pieces[0]) })?.key else {
                    throw StudioProblem.message("The print setup has a hotend type or count Polyform Slicer doesn't know. Review it before applying presets.")
                }
                return StudioNozzleCount(volumeType: volume, count: count)
            }.sorted { $0.volumeType < $1.volumeType }
        }
        guard counts.count == modes.count, counts.allSatisfy({ Set($0.map(\.volumeType)).count == $0.count }) else {
            throw StudioProblem.message("The hotend counts are incomplete or listed twice.")
        }
        if let issue = Self.routingStructureIssue(modes: modes, counts: counts) { throw StudioProblem.message(issue) }
        try Self.validateResolvedRouting(settings: settings, extruders: extruders, flows: flows, modes: modes, counts: counts, grouping: mappingMode, nozzleMap: nozzleMap)
        if settings["extruder_max_nozzle_count"] != nil {
            let limits = try integers("extruder_max_nozzle_count")
            guard limits.count == counts.count else { throw StudioProblem.message("The printer's nozzle details are incomplete.") }
            for index in counts.indices {
                var total = 0
                for entry in counts[index] {
                    let sum = total.addingReportingOverflow(entry.count)
                    guard !sum.overflow, sum.partialValue <= limits[index] else {
                        throw StudioProblem.message("There are more hotends than this printer holds.")
                    }
                    total = sum.partialValue
                }
            }
        }
        filamentMap = extruders; filamentVolumeMap = flows; nozzleVolumeTypes = modes; nozzleConfiguration = counts
        filamentMapMode = mappingMode; filamentNozzleMap = nozzleMap
    }

    private static func validateResolvedRouting(settings: [String: String], extruders: [Int], flows: [Int], modes: [Int], counts: [[StudioNozzleCount]], grouping: StudioFilamentMappingMode, nozzleMap: [Int]) throws {
        for index in extruders.indices where !grouping.isAutomatic {
            guard counts[extruders[index] - 1].contains(where: { $0.volumeType == flows[index] && $0.count > 0 }) else {
                throw StudioProblem.message("Filament \(index + 1) has no nozzle with its hotend type. Review the filaments before slicing.")
            }
        }
        if grouping == .customNozzles {
            var identities: [Int: [Int]] = [:]
            var groups: [String: Set<Int>] = [:]
            for index in nozzleMap.indices {
                let route = [extruders[index], flows[index]]
                if let existing = identities[nozzleMap[index]], existing != route {
                    throw StudioProblem.message("One custom nozzle can't use two nozzle sides or two hotend types.")
                }
                identities[nozzleMap[index]] = route
                groups["\(route[0]),\(route[1])", default: []].insert(nozzleMap[index])
            }
            for index in nozzleMap.indices {
                let count = counts[extruders[index] - 1].first { $0.volumeType == flows[index] }?.count ?? 0
                if (groups["\(extruders[index]),\(flows[index])"]?.count ?? 0) > count {
                    throw StudioProblem.message("Custom nozzles use more nozzles than the setup has.")
                }
            }
        }
        // Core effective settings carry these tables, including legacy defaults.
        // Minimal mapping fragments used by import tooling may omit all tables.
        let identityKeys = ["extruder_type", "filament_extruder_variant", "filament_self_index", "printer_extruder_id", "printer_extruder_variant", "print_extruder_id", "print_extruder_variant"]
        guard identityKeys.contains(where: { settings[$0] != nil }) else { return }
        guard identityKeys.allSatisfy({ settings[$0] != nil }) else { throw StudioProblem.message("The print setup's hotend types are incomplete.") }
        let types = settings["extruder_type"]!.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard types.count == modes.count, types.allSatisfy({ $0 == "Direct Drive" || $0 == "Bowden" }) else {
            throw StudioProblem.message("The print setup names a nozzle type Polyform Slicer doesn't know.")
        }
        func variant(_ extruder: Int, _ flow: Int) -> String { types[extruder] + " " + StudioNozzleFlow.label(flow) }
        let materialVariants = parseSerializedStrings(settings["filament_extruder_variant"]!)
        let materialIDs = settings["filament_self_index"]!.split(separator: ",", omittingEmptySubsequences: false).map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard materialIDs.count == flows.count, materialIDs.indices.allSatisfy({ materialIDs[$0] == $0 + 1 }) else {
            throw StudioProblem.message("The print setup's filaments and hotend types are out of order.")
        }
        guard materialVariants.count == flows.count, flows.indices.allSatisfy({ material in
            if !grouping.isAutomatic { return materialVariants[material] == variant(extruders[material] - 1, flows[material]) }
            return counts.indices.contains { extruder in
                counts[extruder].contains { $0.count > 0 && materialVariants[material] == variant(extruder, $0.volumeType) }
            }
        }) else {
            throw StudioProblem.message("A filament doesn't match its nozzle's hotend type. Review the filaments and nozzles.")
        }
        let positiveFlows = counts.reduce(0) { $0 + $1.filter { $0.count > 0 }.count }
        for scope in ["printer", "print"] {
            let variants = parseSerializedStrings(settings[scope + "_extruder_variant"]!)
            let tokens = settings[scope + "_extruder_id"]!.split(separator: ",", omittingEmptySubsequences: false)
            let ids = tokens.compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard ids.count == tokens.count, ids.count == variants.count, ids.allSatisfy({ $0 >= 1 && $0 <= modes.count }),
                  Set(ids.indices.map { "\(ids[$0])\u{1f}\(variants[$0])" }).count == ids.count else {
                throw StudioProblem.message("The print setup lists a nozzle type twice, or one Polyform Slicer doesn't know.")
            }
            for extruder in modes.indices {
                let needed = positiveFlows > modes.count || modes[extruder] == 2 ? counts[extruder].filter { $0.count > 0 }.map(\.volumeType) : [modes[extruder]]
                for flow in needed {
                    guard ids.indices.contains(where: { ids[$0] == extruder + 1 && variants[$0] == variant(extruder, flow) }) else {
                        throw StudioProblem.message("The printer or process has no settings for one of the hotend types. Review the print setup.")
                    }
                }
            }
        }
    }

    static func routingStructureIssue(modes: [Int], counts: [[StudioNozzleCount]]) -> String? {
        guard modes.count == counts.count else { return "Review the nozzle flow modes and counts." }
        var activeFlows: [Int] = []
        for index in modes.indices {
            let active = counts[index].filter { $0.count > 0 }
            if modes[index] != 2 && active.contains(where: { $0.volumeType != modes[index] }) {
                return "Configured nozzle counts disagree with the nozzle flow mode."
            }
            if modes[index] == 2 && active.isEmpty { return "A mixed-flow nozzle needs at least one configured nozzle." }
            activeFlows.append(active.count)
        }
        let total = activeFlows.reduce(0, +)
        if total == 0 { return "Configure at least one nozzle before slicing." }
        if modes.contains(2), total <= modes.count {
            let emitted = modes.indices.reduce(0) { $0 + (modes[$1] == 2 ? activeFlows[$1] : 1) }
            if emitted != total {
                return "An inactive nozzle with mixed flow cannot be resolved safely by this core. Review the nozzle configuration."
            }
        }
        return nil
    }

    /// "0.40" or " 0.4" as the engine spells a nozzle size: "0.4".
    static func sizeText(_ text: String) -> String {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value > 0 else { return text.trimmingCharacters(in: .whitespaces) }
        return String(format: "%g", (value * 100).rounded() / 100)
    }

    static func parseSerializedStrings(_ text: String, preservingEmptySlots: Bool = false) -> [String] {
        var values: [String] = [], current = "", quoted = false, escaped = false
        for character in text {
            if escaped { current.append(character); escaped = false }
            else if character == "\\" { escaped = true }
            else if character == "\"" { quoted.toggle() }
            else if character == ";" && !quoted { values.append(current); current = "" }
            else { current.append(character) }
        }
        if preservingEmptySlots {
            guard !text.isEmpty, !quoted, !escaped else { return [] }
            values.append(current)
            return values
        }
        if !current.isEmpty { values.append(current) }
        return values.filter { !$0.isEmpty }
    }
}

extension UTType {
    /// Project copies are 3MF files (an imported type: Studio doesn't own 3MF).
    static let studioProject = UTType(importedAs: "com.bambulab.3mf", conformingTo: .data)
    static let studioGcode = UTType(exportedAs: "org.polyform.studio.gcode", conformingTo: .plainText)
}

struct StudioFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    /// A folder too: the toolpath export's OBJ and its .mtl.
    static var writableContentTypes: [UTType] { [.data, .studioProject, .studioGcode, .folder] }
    private let bytes: Data?
    /// A finished file Studio exports by copying it, never loading it whole.
    let url: URL?
    /// The bytes (read from `url` on demand).
    var data: Data { bytes ?? url.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) } ?? Data() }
    init(data: Data) { bytes = data; url = nil }
    init(url: URL) { bytes = nil; self.url = url }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        bytes = data; url = nil
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        if bytes == nil, let url { return try FileWrapper(url: url, options: .immediate) }
        return FileWrapper(regularFileWithContents: data)
    }
}
struct StudioExport {
    let document: StudioFileDocument
    let type: UTType
    let name: String
}

/// Engine replies in a person's words: no internal names, a capital first letter, and the
/// developer phrases a person can actually reach said plainly (night of 14 Nov 2026, scenarios).
enum StudioEngineMessage {
    private static let prefixes = ["ProfileCatalog: ", "DocumentSession: ", "Engine: ", "StudioCore: "]
    private static let phrases: [(String, String)] = [
        ("filament is incompatible with selected printer/process: ", "This filament doesn't fit the chosen printer or process: "),
        ("process is incompatible with selected printer: ", "This process doesn't fit the chosen printer: "),
        ("automatic grouping has no configured nozzle with an exact material variant: ", "No hotend in the nozzle setup can print "),
        ("filament_volume_map has no configured nozzle with an exact material variant", "A filament is set to a hotend type the nozzle setup doesn't have"),
        ("total configured nozzle count exceeds logical extruder capacity", "There are more hotends than the printer holds"),
        ("configured nozzle count exceeds printer bounds", "There are more hotends than the printer holds"),
        ("duplicate nozzle flow configuration", "The nozzle setup lists the same hotend type twice"),
        ("nozzle flow is not supported by logical extruder ", "This hotend type doesn't fit nozzle "),
        ("unknown effective option override: ", "Polyform Slicer doesn't know this setting: "),
        ("missing bundled preset: ", "This preset isn't on this iPad: "),
        ("material count exceeds the core assignment limit", "There are too many filaments"),
        ("at least one ordered filament selection is required", "A project needs at least one filament"),
        ("Studio couldn't match the saved settings to its slicer version.", "This version of Polyform Slicer couldn't open the project's saved settings. Your original 3MF is unchanged."),
        ("External post-processing is unsupported", "This project uses a post-processing script. Remove it from the print settings before slicing on this device."),
    ]

    static func plain(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in prefixes where result.hasPrefix(prefix) { result.removeFirst(prefix.count) }
        if result.hasPrefix("Unsupported 3MF package part (not discarded): ") {
            return "This project includes extra data Polyform Slicer can’t preserve yet. The original file is safe."
        }
        for (raw, words) in phrases where result.hasPrefix(raw) { result = words + result.dropFirst(raw.count); break }
        // Bambu's plate check ("Plate 1: Cool Plate does not support filament 2") says what, not what to do.
        if let match = result.firstMatch(of: /^Plate \d+: (.+) does not support filament (\d+)$/) {
            result = "The \(match.1) can't be used with filament \(match.2). Choose another plate type."
        }
        let towerClearance = " fits on the bed but cannot be arranged with the current prime tower. Check the tower position and plate clearance. The layout is unchanged."
        if result.hasSuffix(towerClearance) {
            return String(result.dropLast(towerClearance.count)) + " fits on the plate. Move the prime tower or increase its width to make it shallower, then try Arrange again. Your layout is unchanged."
        }
        let boundaryPrefix = "Following objects are laid over the boundary of plate or exceeds the height limit:\n"
        let boundarySuffix = "\nPlease solve the problem by moving it totally on or off the plate, and confirming that the height is within the build volume."
        if result.hasPrefix(boundaryPrefix), result.hasSuffix(boundarySuffix) {
            let names = result.dropFirst(boundaryPrefix.count).dropLast(boundarySuffix.count)
                .split(separator: "\n").map { "“\($0)”" }
            if !names.isEmpty {
                let subject = names.formatted(.list(type: .and))
                return subject + (names.count == 1 ? " extends" : " extend") +
                    " past the plate edge or height limit. Move the affected objects fully onto the plate and check their height."
            }
        }
        if let match = result.firstMatch(of: /^No printable objects: every object on plate (\d+) is outside the plate\.$/) {
            return "Every object on Plate \(match.1) is off the print bed. Move the objects onto the plate or choose another plate."
        }
        if result == "No printable objects" {
            result = "There are no printable objects. Mark an object as printable, or move it onto the plate."
        }
        if let first = result.first, first.isLowercase { result = first.uppercased() + result.dropFirst() }
        return result
    }

    /// "Plate 2: …" once, even when the engine already named the plate.
    static func onPlate(_ plate: Int, _ message: String) -> String {
        let prefix = "Plate \(plate + 1): "
        return message.hasPrefix(prefix) ? message : prefix + message
    }

    static func toolpathConflict(_ text: String) -> String {
        let confirmation = " Confirm to print anyway."
        let message = text.hasSuffix(confirmation) ? String(text.dropLast(confirmation.count)) : text
        if let match = message.firstMatch(of: /^Conflicts of gcode paths have been found at layer (\d+)\. Please separate the conflicted objects farther \((.+) <-> (.+)\)\.$/) {
            return "Toolpaths for “\(match.2)” and “\(match.3)” cross at layer \(match.1). Move the objects farther apart and slice again."
        }
        if message == "The retained slice has G-code path conflicts; confirm before publishing its package" {
            return "This plate has crossing toolpaths. Check the plate layout and slice again."
        }
        return message
    }

    /// Bambu's two common slice warnings in plain words; any other warning is passed through.
    /// "It seems object X has floating regions. Please re-orient the object or enable support generation."
    /// "Object can't be printed for empty layer between 8 and 12.2.\nObject: X\nMaybe parts of the object…"
    static func sliceWarning(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "Print package unavailable: " + StudioPrintPackageFailurePresentation.paintedSurfaceError {
            return "Preview is ready. Polyform Slicer couldn't make a print file from this painted model."
        }
        let packagePrefix = "Print package unavailable: "
        if trimmed.hasPrefix(packagePrefix),
           StudioPrintPackageFailurePresentation.concernsPlateImage(String(trimmed.dropFirst(packagePrefix.count))) {
            return "You can preview this slice. Polyform Slicer couldn’t create the plate image needed for the print file."
        }
        if let match = trimmed.firstMatch(of: /^It seems object (.+) has (floating regions|floating cantilever|large overhangs)\. Please re-orient the object or enable support generation\.$/) {
            let what: String
            switch match.2 {
            case "floating regions": what = "parts floating in the air"
            case "floating cantilever": what = "a floating ledge"
            default: what = "large overhangs"
            }
            return "\(match.1) has \(what). Rotate it, or turn on supports."
        }
        let ranges = trimmed.matches(of: /Object can't be printed for empty layer between ([0-9.]+) and ([0-9.]+)\./)
        if !ranges.isEmpty, let name = trimmed.firstMatch(of: /(?m)^Object: (.+)$/)?.1 {
            let spans = ranges.map { "\($0.1)–\($0.2) mm" }
            let list = spans.count == 1 ? spans[0] : spans.dropLast().joined(separator: ", ") + " and " + spans.last!
            return "\(name) has nothing to print at \(list). Parts there may be too thin, or the model may be damaged."
        }
        return toolpathConflict(trimmed)
    }
}

/// Errors returned by Files, including cancellation wrapped by a file provider.
enum StudioFilesFailure {
    enum Operation { case read, export }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        var current = error as NSError
        // A provider can wrap a cancellation in a read or write error.
        for _ in 0..<8 {
            if (current.domain == NSCocoaErrorDomain && current.code == NSUserCancelledError) ||
                (current.domain == NSURLErrorDomain && current.code == NSURLErrorCancelled) { return true }
            guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError,
                  underlying !== current else { break }
            current = underlying
        }
        return false
    }

    static func message(_ error: Error, operation: Operation, filename: String? = nil) -> String {
        let issue = error as NSError
        let file = filename.map { "“" + $0 + "”" } ?? "the file"
        if issue.domain == NSCocoaErrorDomain {
            switch issue.code {
            case NSFileReadNoSuchFileError, NSFileNoSuchFileError:
                return "Couldn't find " + file + ". Choose it again in Files."
            case NSFileReadNoPermissionError:
                return "Couldn't read " + file + ". Check its access in Files or choose a local copy."
            case NSFileReadCorruptFileError:
                return "Couldn't read " + file + ". Try a fresh copy."
            case NSFileWriteOutOfSpaceError:
                return "There isn't enough free space to save " + file + ". Free some space and try again."
            case NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError:
                return "Couldn't save " + file + " in that location. Choose another folder in Files."
            default: break
            }
        }
        switch operation {
        case .read: return "Couldn't open " + file + ". Try choosing it again in Files."
        case .export: return "Couldn't save " + file + ". Try another location in Files."
        }
    }
}

enum StudioProblem: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Desktop's TextInfo for a text part: what it says and how it was made.
struct StudioTextInfo: Equatable, Sendable {
    var text: String
    var font: String
    var size: Double
    var depth: Double
    var rotation: Double
    var charGap: Double
    var surface: Bool

    init?(json: [String: Any]) {
        guard let text = json["text"] as? String, !text.isEmpty else { return nil }
        self.text = text
        font = json["font"] as? String ?? ""
        size = (json["size_mm"] as? NSNumber)?.doubleValue ?? 10
        depth = (json["depth_mm"] as? NSNumber)?.doubleValue ?? 1.5
        rotation = (json["rotation_deg"] as? NSNumber)?.doubleValue ?? 0
        charGap = (json["char_gap_mm"] as? NSNumber)?.doubleValue ?? 0
        surface = json["surface"] as? Bool ?? false
    }
}

/// Desktop's EmbossShape for an SVG part: its file name and size.
struct StudioSVGInfo: Equatable, Sendable {
    var name: String
    var width: Double
    var depth: Double

    init?(json: [String: Any]) {
        guard let width = (json["width_mm"] as? NSNumber)?.doubleValue, width > 0 else { return nil }
        name = json["name"] as? String ?? "SVG"
        self.width = width
        depth = (json["depth_mm"] as? NSNumber)?.doubleValue ?? 1.5
    }
}
