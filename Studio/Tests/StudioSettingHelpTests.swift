import XCTest
@testable import Studio

/// Bambu Studio's explanations as the app bundles and shows them.
@MainActor final class StudioSettingHelpTests: XCTestCase {
    private func definition(_ key: String, description: String = "", choices: [(String, String)] = []) throws -> StudioSettingDefinition {
        let raw: [String: Any] = [
            "key": key, "type": choices.isEmpty ? "float" : "enum", "label": key, "category": "", "description": description,
            "unit": "", "mode": "simple", "enum_choices": choices.map { ["value": $0.0, "label": $0.1] }, "readonly": false,
            "nullable": false, "multiline": false, "aliases": [String](), "preset_scopes": ["process"], "per_material": false, "full_label": "",
        ]
        return try JSONDecoder().decode(StudioSettingDefinition.self, from: JSONSerialization.data(withJSONObject: raw))
    }

    func testBundledHelpCarriesTheDesktopsCardsPicturesAndWikiPages() throws {
        let help = try XCTUnwrap(StudioSettingHelp.bundled, "SettingHelp.json is not in the app bundle")
        let seam = try XCTUnwrap(help.entry(for: "seam_position"))
        XCTAssertFalse(seam.description.isEmpty)
        XCTAssertEqual(Set(seam.choices.keys), ["nearest", "aligned", "back", "random"])
        XCTAssertEqual(help.wikiPage(for: "layer_height")?.absoluteString, "https://wiki.bambulab.com/en/software/bambu-studio/layer-height")
        XCTAssertGreaterThanOrEqual(help.settings.count, 45)
        // Every drawing a card names is in the image catalog, in both appearances.
        for (key, entry) in help.settings {
            guard let picture = entry.picture else { continue }
            XCTAssertNotNil(UIImage(named: "Help/" + picture), "Missing drawing \(picture) for \(key)")
        }
        // The dropdown pictures too.
        for value in ["grid", "gyroid", "honeycomb", "concentric", "zig-zag", "rectilinear-grid"] {
            XCTAssertNotNil(StudioChoicePictures.asset(for: value), value)
        }
        XCTAssertNil(StudioChoicePictures.asset(for: "not-a-pattern"))
    }

    func testCardUsesTheDesktopsTextAndFallsBackToTheSettingsOwnDescription() throws {
        let help = try XCTUnwrap(StudioSettingHelp.bundled)
        let seam = help.content(for: try definition("seam_position", description: "Plain description",
            choices: [("nearest", "Nearest"), ("aligned", "Aligned"), ("back", "Back"), ("random", "Random")]))
        XCTAssertEqual(seam.summary, help.entry(for: "seam_position")?.description)
        XCTAssertEqual(seam.choices.map(\.label), ["Nearest", "Aligned", "Back", "Random"])
        XCTAssertTrue(seam.choices.allSatisfy { !$0.tip.isEmpty })
        XCTAssertEqual(seam.picture, "seam_position")
        XCTAssertNotNil(seam.wiki)

        let plain = help.content(for: try definition("some_unexplained_setting", description: "Plain description"))
        XCTAssertEqual(plain.summary, "Plain description")
        XCTAssertTrue(plain.details.isEmpty && plain.note.isEmpty && plain.choices.isEmpty)
        XCTAssertNil(plain.picture)
        XCTAssertEqual(help.content(for: try definition("another_unexplained_setting")).summary, "Applies to the whole project.")
    }
}
