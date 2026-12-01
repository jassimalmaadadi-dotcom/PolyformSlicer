import Foundation

/// The keys on which two settings snapshots differ, as "key: left → right".
/// A failed whole-dictionary comparison prints hundreds of settings and hides
/// the one that moved; asserting on this difference names it.
func studioSettingsDifference(_ left: [String: String], _ right: [String: String]) -> [String] {
    Set(left.keys).union(right.keys).sorted().compactMap { key in
        let a = left[key], b = right[key]
        return a == b ? nil : "\(key): \(a ?? "absent") → \(b ?? "absent")"
    }
}
