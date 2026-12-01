import Foundation

/// Pure projection of scoped settings. The caller supplies the current live
/// object and target overrides after checking target identity and generation.
enum StudioScopedSettingsValues {
    enum Problem: Error, Equatable { case missingValue(String), malformedVector(String), staleVector(String) }
    struct Resolution {
        let inherited: [String: String]
        let effective: [String: String]
        let overrideKeys: Set<String>
    }

    private static func components(_ value: String, key: String) throws -> [String] {
        let parts = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw Problem.malformedVector(key)
        }
        return parts
    }

    private static func overlay(_ lower: [String: String], _ upper: [String: String],
                                definitions: [String: StudioSettingDefinition]) throws -> [String: String] {
        var result = lower
        for (key, value) in upper {
            guard let definition = definitions[key], definition.nullable,
                  definition.indexedElementDefinition(at: 0) != nil else {
                result[key] = value; continue
            }
            guard let inherited = result[key] else { throw Problem.missingValue(key) }
            let base = try components(inherited, key: key), overrides = try components(value, key: key)
            guard base.count == overrides.count else { throw Problem.malformedVector(key) }
            result[key] = zip(base, overrides).map { base, value in
                value.trimmingCharacters(in: .whitespacesAndNewlines) == "nil" ? base : value
            }.joined(separator: ",")
        }
        return result
    }

    /// For an object, pass its overrides as `own` and an empty `object`.
    /// For a part/range, pass object overrides as `object` and its own as `own`.
    static func resolve(global: [String: String], object: [String: String], own: [String: String],
                        definitions: [StudioSettingDefinition]) throws -> Resolution {
        let index = Dictionary(definitions.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let inherited = try overlay(global, object, definitions: index)
        let effective = try overlay(inherited, own, definitions: index)
        return Resolution(inherited: inherited, effective: effective, overrideKeys: Set(own.keys))
    }

    /// Only valid, immutable draft submissions may be passed here. Indexed
    /// edits must be captured with that same submission, before any await.
    /// Nonnullable vectors necessarily store the complete effective vector.
    static func serialize(resolved: [String: String], inherited: [String: String], own: [String: String],
                          changedValues: [String: String], indexedEdits: [String: [Int: String]],
                          definitions: [StudioSettingDefinition]) throws -> [String: String] {
        let index = Dictionary(definitions.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var result = changedValues
        for (key, edits) in indexedEdits where !edits.isEmpty {
            guard let definition = index[key], definition.indexedElementDefinition(at: 0) != nil,
                  let submitted = changedValues[key], let current = resolved[key], let inheritedValue = inherited[key] else {
                throw Problem.missingValue(key)
            }
            let requested = try components(submitted, key: key), currentParts = try components(current, key: key)
            let inheritedParts = try components(inheritedValue, key: key)
            guard requested.count == currentParts.count, requested.count == inheritedParts.count,
                  edits.keys.allSatisfy({ requested.indices.contains($0) }) else { throw Problem.malformedVector(key) }
            for position in requested.indices where edits[position] == nil {
                guard requested[position] == currentParts[position] else { throw Problem.staleVector(key) }
            }
            if definition.nullable {
                var sparse = try own[key].map { try components($0, key: key) } ?? Array(repeating: "nil", count: requested.count)
                guard sparse.count == requested.count else { throw Problem.malformedVector(key) }
                for position in edits.keys { sparse[position] = requested[position] }
                result[key] = sparse.joined(separator: ",")
            } else {
                guard !requested.contains("nil") else { throw Problem.malformedVector(key) }
                result[key] = requested.joined(separator: ",")
            }
        }
        return result
    }
}
