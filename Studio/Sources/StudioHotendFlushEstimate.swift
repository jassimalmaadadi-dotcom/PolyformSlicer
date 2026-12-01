import Foundation

/// Pinned DevMappingNozzle::GetFlushWeight, using the exact completed material
/// sequence, per-logical-side matrix and physical-nozzle history. It excludes
/// first-use/residual material, exactly as the desktop's empty recorder does.
enum StudioHotendFlushEstimate {
    struct Change: Equatable {
        let recommendedGrams: Double
        let selectedGrams: Double
        var differenceGrams: Double { selectedGrams - recommendedGrams }
        var text: String {
            let delta = differenceGrams
            let change = abs(delta) < 0.005 ? "unchanged" : String(format: "%+.2f g", delta)
            return String(format: "Estimated flushing: %.2f g (%@).", selectedGrams, change)
        }
    }
    static func compare(sequence: [Int], recommended: [Int], selected: [Int], filaments: Int,
                        settings: [String: String], replacementTarget: Int?) -> Change? {
        guard (1...32).contains(filaments), !sequence.isEmpty, sequence.count <= 1_000_000,
              replacementTarget.map({ (0x10...0x1f).contains($0) }) ?? true else { return nil }
        func numbers(_ key: String) -> [Float]? {
            guard let value = settings[key] else { return nil }
            let parts = value.split(separator: ",", omittingEmptySubsequences: false)
            let values = parts.compactMap { Float($0.trimmingCharacters(in: .whitespaces)) }
            return values.count == parts.count && values.allSatisfy({ $0.isFinite && $0 >= 0 }) ? values : nil
        }
        guard let diameters = numbers("nozzle_diameter"), diameters.count == 2,
              let matrix = numbers("flush_volumes_matrix"), matrix.count == filaments * filaments * 2,
              let mode = settings["prime_volume_mode"], ["Default", "Saving", "Fast"].contains(mode),
              let multiplier = numbers(mode == "Fast" ? "flush_multiplier_fast" : "flush_multiplier"),
              multiplier.count == 2 else { return nil }
        func weight(_ mapping: [Int]) -> Double? {
            var last: [Int: Int] = [:], volume: Float = 0
            for filament in sequence {
                guard (0..<filaments).contains(filament), mapping.indices.contains(filament) else { return nil }
                let raw = mapping[filament]
                guard raw == 0 || raw == 1 || (0x10...0x1f).contains(raw) else { return nil }
                let physical = StudioPrintHotendChoice.wirePosition(raw, replacementTarget: replacementTarget)
                let logicalSide = physical == 1 ? 0 : 1
                if let previous = last[physical], previous != filament {
                    volume += matrix[logicalSide * filaments * filaments + previous * filaments + filament] * multiplier[logicalSide]
                }
                last[physical] = filament
            }
            let grams = volume * 1.26 * 0.001
            return grams.isFinite ? Double(grams) : nil
        }
        guard let before = weight(recommended), let after = weight(selected) else { return nil }
        return Change(recommendedGrams: before, selectedGrams: after)
    }
}
