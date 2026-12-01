import Foundation

/// Plate-local millimetres and zero-based *logical* extruders, as supplied by
/// the printer profile. Physical device extruder IDs are a different namespace.
/// This is placement guidance; the slicer's polygon and G-code checks remain
/// authoritative. No printer-name dimensions or nozzle offsets are inferred.
struct StudioToolReachability: Equatable, Sendable {
    struct Rect: Equatable, Sendable {
        let min: SIMD2<Double>
        let max: SIMD2<Double>
        var corners: [SIMD2<Double>] { [min, SIMD2(max.x, min.y), max, SIMD2(min.x, max.y)] }

        func intersection(_ other: Rect) -> Rect? {
            let low = SIMD2(Swift.max(min.x, other.min.x), Swift.max(min.y, other.min.y))
            let high = SIMD2(Swift.min(max.x, other.max.x), Swift.min(max.y, other.max.y))
            return low.x < high.x && low.y < high.y ? Rect(min: low, max: high) : nil
        }

        func contains(_ point: SIMD2<Double>) -> Bool {
            point.x.isFinite && point.y.isFinite && point.x >= min.x && point.x <= max.x && point.y >= min.y && point.y <= max.y
        }

        /// Four non-overlapping strips; shared edges have zero area.
        func subtracting(_ allowed: Rect?) -> [Rect] {
            guard let inner = allowed.flatMap(intersection) else { return [self] }
            return [
                Rect(min: min, max: SIMD2(inner.min.x, max.y)),
                Rect(min: SIMD2(inner.max.x, min.y), max: max),
                Rect(min: SIMD2(inner.min.x, min.y), max: SIMD2(inner.max.x, inner.min.y)),
                Rect(min: SIMD2(inner.min.x, inner.max.y), max: SIMD2(inner.max.x, max.y))
            ].filter { $0.max.x > $0.min.x && $0.max.y > $0.min.y }
        }

        /// Only actual axis-aligned rectangles qualify. Taking the bounding
        /// box of a triangle/concave polygon would invent reachable space.
        static func parse(_ text: String) -> Rect? {
            let tokens = text.replacingOccurrences(of: "\"", with: "").split(separator: ",", omittingEmptySubsequences: false)
            guard (4...5).contains(tokens.count) else { return nil }
            var points: [SIMD2<Double>] = []
            for token in tokens {
                let pair = token.split(separator: "x", omittingEmptySubsequences: false)
                guard pair.count == 2, let x = Double(pair[0].trimmingCharacters(in: .whitespaces)),
                      let y = Double(pair[1].trimmingCharacters(in: .whitespaces)), x.isFinite, y.isFinite else { return nil }
                points.append(SIMD2(x, y))
            }
            if points.count == 5 { guard points.first == points.last else { return nil }; points.removeLast() }
            guard let lx = points.map(\.x).min(), let ly = points.map(\.y).min(),
                  let hx = points.map(\.x).max(), let hy = points.map(\.y).max(), lx < hx, ly < hy else { return nil }
            let rect = Rect(min: SIMD2(lx, ly), max: SIMD2(hx, hy))
            guard rect.corners.allSatisfy({ corner in points.filter { $0 == corner }.count == 1 }),
                  points.indices.allSatisfy({ i in
                      let a = points[i], b = points[(i + 1) % points.count]
                      return (a.x == b.x) != (a.y == b.y)
                  }) else { return nil }
            return rect
        }
    }

    struct Profile: Equatable, Sendable {
        let bed: Rect
        let areas: [Rect]
        let heights: [Double?]

        init?(settings: [String: String]) {
            guard let bed = Rect.parse(settings["printable_area"] ?? "") else { return nil }
            let nozzles = (settings["nozzle_diameter"] ?? "").split(separator: ",", omittingEmptySubsequences: false)
            guard nozzles.count > 1, nozzles.count <= 16,
                  nozzles.allSatisfy({ Double($0.trimmingCharacters(in: CharacterSet(charactersIn: " \""))).map { $0.isFinite && $0 > 0 } == true }) else { return nil }
            let groups = (settings["extruder_printable_area"] ?? "").split(omittingEmptySubsequences: false, whereSeparator: { $0 == "#" || $0 == ";" })
            // Never compact invalid groups: that would shift right to left.
            guard groups.count == nozzles.count else { return nil }
            var areas: [Rect] = []
            for group in groups {
                guard let area = Rect.parse(String(group)), let clipped = bed.intersection(area) else { return nil }
                areas.append(clipped)
            }
            self.bed = bed; self.areas = areas
            let rawHeights = (settings["extruder_printable_height"] ?? "").split(separator: ",", omittingEmptySubsequences: false)
            let overall = Double(settings["printable_height"] ?? "").flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            heights = nozzles.indices.map { index in
                guard rawHeights.indices.contains(index), let value = Double(rawHeights[index].trimmingCharacters(in: CharacterSet(charactersIn: " \""))),
                      value.isFinite, value > 0 else { return overall }
                return overall.map { Swift.min($0, value) } ?? value
            }
        }
    }

    enum Usage: Equatable, Sendable {
        case known(Set<Int>)
        case unresolved

        /// Material IDs and filament_map values are both one-based. An
        /// automatic author's seed is not a completed slice assignment.
        static func resolve(materials: [Int], filamentMap: [Int], toolCount: Int, automatic: Bool) -> Usage {
            guard !automatic, !materials.isEmpty, toolCount > 0 else { return .unresolved }
            var tools = Set<Int>()
            for material in materials {
                guard material > 0, filamentMap.indices.contains(material - 1),
                      (1...toolCount).contains(filamentMap[material - 1]) else { return .unresolved }
                tools.insert(filamentMap[material - 1] - 1)
            }
            return .known(tools)
        }
    }

    let profile: Profile
    let usage: Usage
    let scope: String

    var tools: [Int] {
        if case .known(let tools) = usage, !tools.isEmpty, tools.allSatisfy({ profile.areas.indices.contains($0) }) { return tools.sorted() }
        return Array(profile.areas.indices)
    }
    var hasVerifiedUsage: Bool {
        if case .known(let tools) = usage { return !tools.isEmpty && tools.allSatisfy { profile.areas.indices.contains($0) } }
        return false
    }
    var sharedArea: Rect? {
        guard hasVerifiedUsage else { return nil }
        return tools.reduce(Optional(profile.bed)) { area, tool in area.flatMap { $0.intersection(profile.areas[tool]) } }
    }
    var excludedAreas: [Rect] { hasVerifiedUsage ? profile.bed.subtracting(sharedArea) : [] }
    /// Every strip of the plate that some nozzle cannot reach, whatever is assigned: the plate
    /// shades these when the assignment is automatic (owner, 13 Nov 2026: "this doesnt look likw
    /// its out of bounds"), as Bambu Studio marks its nozzle-only areas.
    var strips: [(tool: Int, rect: Rect)] {
        profile.areas.indices.flatMap { tool in profile.bed.subtracting(profile.areas[tool]).map { (tool, $0) } }
    }
    /// "Left 25 mm: left nozzle only · Right 5 mm: right nozzle only". Two-nozzle printers
    /// with plain side strips only; nil for anything else.
    var stripSummary: String? {
        guard profile.areas.count == 2 else { return nil }
        var parts: [String] = []
        for (tool, rect) in strips.sorted(by: { $0.rect.min.x < $1.rect.min.x }) {
            // A strip one nozzle cannot reach is the other nozzle's alone.
            let only = tool == 0 ? "right nozzle only" : "left nozzle only"
            let width = rect.max.x - rect.min.x, height = rect.max.y - rect.min.y
            let fullHeight = rect.min.y == profile.bed.min.y && rect.max.y == profile.bed.max.y
            guard fullHeight, width > 0, height > 0 else { return nil }
            let side: String
            if rect.min.x == profile.bed.min.x { side = "Left" } else if rect.max.x == profile.bed.max.x { side = "Right" } else { return nil }
            let amount = width == width.rounded() ? String(Int(width)) : String(format: "%.1f", width)
            parts.append("\(side) \(amount) mm: \(only)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    var showsLimits: Bool { profile.areas.contains { $0 != profile.bed } }
    var summary: String {
        // Automatic assignment: say where each nozzle cannot go, in plain words.
        guard hasVerifiedUsage else { return stripSummary ?? "Each nozzle reaches only part of the plate" }
        let name: String
        if tools.count == 1 && profile.areas.count == 2 { name = tools[0] == 0 ? "Left nozzle reach" : "Right nozzle reach" }
        else if tools.count == 1 { name = "Nozzle \(tools[0] + 1) reach" }
        else { name = "Shared reach for \(tools.count == 2 ? "both" : String(tools.count)) nozzles" }
        return "\(name) · \(scope)"
    }
}
