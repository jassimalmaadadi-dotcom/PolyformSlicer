import Foundation

/// A preview reload is not a new colour choice. Keep a document's selection
/// until its single/multiple-material category changes. Imported G-code has
/// its own choice so closing the viewer restores the project's selection.
struct StudioPreviewSchemeChoice {
    enum Source: Hashable {
        case project(UUID)
        case gcode(UUID)
    }

    private struct Choice {
        var scheme: StudioPreviewScheme
        var multipleMaterials: Bool
    }
    private var choices: [Source: Choice] = [:]
    private var activeSource: Source?

    mutating func selection(source: Source, usedTools: [Int]?, current: StudioPreviewScheme,
                            available: [StudioPreviewScheme] = StudioPreviewScheme.allCases) -> StudioPreviewScheme {
        // Invalidation temporarily clears the preview. Neither its absent
        // materials nor absent ranges should reset a user's selection.
        guard let usedTools else { return current }
        if let activeSource, var previous = choices[activeSource] {
            previous.scheme = current
            choices[activeSource] = previous
        }
        let multiple = Set(usedTools.filter { $0 >= 0 }).count > 1
        var scheme = StudioPreviewScheme.defaultForUsedTools(usedTools)
        if let previous = choices[source], previous.multipleMaterials == multiple {
            scheme = previous.scheme
        }
        if !available.contains(scheme) { scheme = .lineType }
        choices[source] = Choice(scheme: scheme, multipleMaterials: multiple)
        activeSource = source
        return scheme
    }
}
