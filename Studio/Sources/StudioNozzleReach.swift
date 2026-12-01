import Foundation

/// What Bambu's nozzle-range check refused, with the engine's own numbers
/// (`report.gcode_check.reach` of a failed slice), in plate millimetres.
///
/// The check draws one box around everything printed for a part with one filament: the part and
/// its raft, brim and supports. A box that touches a strip its nozzle cannot reach fails the
/// slice (owner's project, 13 Nov 2026: a panel 4 mm inside the right nozzle's reach whose brim
/// crossed the line). The engine's sentence alone does not say what crossed, by how much, or
/// what to do; this does.
struct StudioNozzleReachFailure: Equatable {
    struct Item: Equatable {
        /// One-based logical extruder: 1 is the left nozzle on a two-nozzle printer.
        let extruder: Int
        let filament: Int
        /// The part, when the engine could name one. A brim or skirt belongs to no single part.
        let objectID: String?
        let instanceID: String?
        let name: String?
        let min: SIMD2<Double>
        let max: SIMD2<Double>
    }
    let plate: Int
    /// The engine's sentence this belongs to; the advice shows only while that is the error.
    let message: String
    let items: [Item]

    init(plate: Int, message: String, items: [Item]) { self.plate = plate; self.message = message; self.items = items }

    /// Nil unless the reply carries at least one well-formed box.
    init?(plate: Int, message: String, reply: [String: Any]) {
        guard let report = reply["report"] as? [String: Any], let check = report["gcode_check"] as? [String: Any],
              let raw = check["reach"] as? [[String: Any]] else { return nil }
        func pair(_ value: Any?) -> SIMD2<Double>? {
            guard let numbers = value as? [NSNumber], numbers.count == 2 else { return nil }
            let point = SIMD2(numbers[0].doubleValue, numbers[1].doubleValue)
            return point.x.isFinite && point.y.isFinite ? point : nil
        }
        let items = raw.compactMap { entry -> Item? in
            guard let extruder = (entry["extruder"] as? NSNumber)?.intValue, extruder >= 1,
                  let filament = (entry["filament"] as? NSNumber)?.intValue,
                  let low = pair(entry["min"]), let high = pair(entry["max"]), low.x <= high.x, low.y <= high.y else { return nil }
            return Item(extruder: extruder, filament: filament, objectID: entry["object_id"] as? String,
                        instanceID: entry["instance_id"] as? String, name: (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                        min: low, max: high)
        }
        guard !items.isEmpty else { return nil }
        self.init(plate: plate, message: message, items: items)
    }
}

/// The plain explanation and, when there is room on the plate, the one move that clears it.
struct StudioNozzleReachAdvice: Equatable {
    struct Target: Hashable { let objectID: String; let instanceID: String }
    let text: String
    /// Plate millimetres to move by. Nil when no single move clears every refusal.
    let shift: SIMD2<Double>?
    /// "Move 7 mm right". Nil with `shift`.
    let button: String?
    /// The parts to move. Nil means every part on the plate (a brim or skirt is not one part's).
    let targets: Set<Target>?

    /// Clearance kept between what is printed and the line, so the next slice does not sit on it.
    static let margin = 1.0

    static func nozzleName(_ extruder: Int, count: Int) -> String {
        if count == 2 { return extruder == 1 ? "left nozzle" : "right nozzle" }
        return count > 1 ? "nozzle \(extruder)" : "nozzle"
    }

    private static func millimetres(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }

    /// Nil when the refusal is not about a nozzle's own strips (then the engine's sentence stands).
    static func make(_ failure: StudioNozzleReachFailure, profile: StudioToolReachability.Profile) -> StudioNozzleReachAdvice? {
        var wanted = SIMD2<Double>(0, 0)            // the largest move asked for, per axis
        var conflict = false
        var sentences: [String] = []
        var targets: Set<Target>? = []
        var checked: [(item: StudioNozzleReachFailure.Item, area: StudioToolReachability.Rect)] = []
        for item in failure.items {
            guard profile.areas.indices.contains(item.extruder - 1) else { return nil }
            let area = profile.areas[item.extruder - 1], bed = profile.bed
            let nozzle = nozzleName(item.extruder, count: profile.areas.count)
            // Positive: how far the printed box is over that side's line.
            let over = (left: area.min.x - item.min.x, right: item.max.x - area.max.x,
                        front: area.min.y - item.min.y, back: item.max.y - area.max.y)
            let sides: [(over: Double, strip: Double, name: String, axis: Int, sign: Double)] = [
                (over.left, area.min.x - bed.min.x, "left", 0, 1), (over.right, bed.max.x - area.max.x, "right", 0, -1),
                (over.front, area.min.y - bed.min.y, "front", 1, 1), (over.back, bed.max.y - area.max.y, "back", 1, -1)]
            let crossed = sides.filter { $0.over > 1e-6 && $0.strip > 1e-6 }
            guard !crossed.isEmpty else { continue }
            checked.append((item, area))
            for side in crossed {
                let who = item.name.map { "\u{201C}\($0)\u{201D}, with its raft, brim and supports," }
                    ?? "What is printed here with filament \(item.filament) (a raft, brim and supports count)"
                sentences.append("The \(nozzle) can't print in the \(side.name) \(millimetres(side.strip)) mm of the plate. "
                                 + "\(who) reaches \(millimetres(side.over)) mm into it.")
                let move = side.sign * (side.over + margin).rounded(.up)
                if wanted[side.axis] != 0, (wanted[side.axis] > 0) != (move > 0) { conflict = true }
                if abs(move) > abs(wanted[side.axis]) { wanted[side.axis] = move }
            }
            if let object = item.objectID, let instance = item.instanceID { targets?.insert(Target(objectID: object, instanceID: instance)) }
            else { targets = nil }
        }
        guard !sentences.isEmpty else { return nil }
        // The move must clear every refused box without pushing any of them over the other side.
        let fits = !conflict && checked.allSatisfy { entry in
            entry.item.min.x + wanted.x >= entry.area.min.x - 1e-6 && entry.item.max.x + wanted.x <= entry.area.max.x + 1e-6 &&
                entry.item.min.y + wanted.y >= entry.area.min.y - 1e-6 && entry.item.max.y + wanted.y <= entry.area.max.y + 1e-6
        }
        var unique: [String] = []
        for sentence in sentences where !unique.contains(sentence) { unique.append(sentence) }
        guard fits, wanted != .zero else {
            return .init(text: unique.joined(separator: " ") + " There is no room to move it clear on this plate: print it from the other nozzle, or turn it.",
                         shift: nil, button: nil, targets: nil)
        }
        var moves: [String] = []
        if wanted.x != 0 { moves.append("\(millimetres(abs(wanted.x))) mm " + (wanted.x > 0 ? "right" : "left")) }
        if wanted.y != 0 { moves.append("\(millimetres(abs(wanted.y))) mm " + (wanted.y > 0 ? "back" : "forward")) }
        return .init(text: unique.joined(separator: " "), shift: wanted, button: "Move " + moves.joined(separator: " and "), targets: targets)
    }
}
