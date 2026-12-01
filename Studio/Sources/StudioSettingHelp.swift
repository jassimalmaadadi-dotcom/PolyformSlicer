import SwiftUI
import UIKit

/// Bambu Studio's own explanations of its settings (the desktop's ParamTooltip
/// cards), bundled as SettingHelp.json by scripts/generate-setting-help.py: a
/// short description, more detail, a note, a tip per dropdown choice, the
/// name of a drawing, and the setting's Bambu Wiki page.
struct StudioSettingHelp: Decodable {
    struct Entry: Decodable, Equatable {
        let description: String
        let details: String
        let note: String
        /// Dropdown choice value → what that choice does.
        let choices: [String: String]
        /// A drawing in the "Help" images (scripts/generate-help-pictures.py).
        let picture: String?
    }

    let settings: [String: Entry]
    let wiki: [String: String]

    static let bundled: StudioSettingHelp? = {
        guard let url = Bundle.main.url(forResource: "SettingHelp", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(StudioSettingHelp.self, from: data)
    }()

    func entry(for key: String) -> Entry? { settings[key] }
    func wikiPage(for key: String) -> URL? { wiki[key].flatMap { URL(string: $0) } }

    /// What the card shows for one setting: the desktop's own card text where
    /// it has one, otherwise the setting's ordinary description.
    struct Content: Equatable {
        var summary: String
        var details: String
        var note: String
        var picture: String?
        /// Choice label, its tip and its pattern picture (when it has one), in menu order.
        var choices: [Choice]
        var wiki: URL?
        struct Choice: Equatable, Identifiable {
            let value: String, label: String, tip: String
            var id: String { value }
        }
    }

    func content(for item: StudioSettingDefinition) -> Content {
        let entry = entry(for: item.key)
        let summary = [entry?.description, item.description].compactMap { $0 }.first { !$0.isEmpty } ?? "Applies to the whole project."
        let tips = item.enumChoices.compactMap { choice -> Content.Choice? in
            guard let tip = entry?.choices[choice.value], !tip.isEmpty else { return nil }
            return .init(value: choice.value, label: choice.label, tip: tip)
        }
        return Content(summary: summary, details: entry?.details ?? "", note: entry?.note ?? "",
                       picture: entry?.picture, choices: tips, wiki: wikiPage(for: item.key))
    }
}

/// "About this setting": Bambu Studio's explanation, its drawing where it has
/// one, a tip per dropdown choice, the allowed range and a link to the Wiki.
struct StudioSettingHelpCard: View {
    let item: StudioSettingDefinition
    /// Why the setting can't be edited here, when it can't.
    let readOnlyReason: String?
    var help: StudioSettingHelp? = StudioSettingHelp.bundled
    @Environment(\.openURL) private var openURL

    private var content: StudioSettingHelp.Content {
        help?.content(for: item) ?? .init(summary: item.description.isEmpty ? "Applies to the whole project." : item.description,
                                          details: "", note: "", picture: nil, choices: [], wiki: nil)
    }

    /// The card's measured height at its fixed width. A popover asks for an
    /// ideal size before the text has wrapped, so the height is measured.
    @State private var height: CGFloat = 280
    private static let width: CGFloat = 360
    private static let tallest: CGFloat = 640

    var body: some View {
        // Short cards are exactly as tall as their text; a long one scrolls.
        ScrollView {
            card
                .frame(width: Self.width, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: Self.width, height: min(max(height, 120), Self.tallest))
        .accessibilityIdentifier("settings.help")
    }

    private var card: some View {
        let content = content
        return VStack(alignment: .leading, spacing: StudioSpace.x12) {
            Text(item.title).studioFont(.sectionTitle).foregroundStyle(StudioColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
            if let picture = content.picture.map({ "Help/" + $0 }), UIImage(named: picture) != nil {
                Image(picture).resizable().scaledToFit()
                    .frame(maxWidth: .infinity)
                    .padding(StudioSpace.x8)
                    .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
                    .accessibilityLabel("Drawing of " + item.title)
                    .accessibilityIdentifier("settings.help.picture")
            }
            Text(content.summary).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            if !content.details.isEmpty {
                Text(content.details).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !content.note.isEmpty {
                Label { Text("Note: " + content.note).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "info.circle") }
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
            }
            if !content.choices.isEmpty {
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    ForEach(content.choices) { choice in
                        HStack(alignment: .top, spacing: StudioSpace.x8) {
                            if let picture = StudioChoicePictures.asset(for: choice.value) {
                                Image(picture).resizable().scaledToFit().frame(width: 24, height: 24).accessibilityHidden(true)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(choice.label).studioFont(.rowLabel, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                                Text(choice.tip).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(StudioSpace.x12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
                .accessibilityIdentifier("settings.help.choices")
            }
            if let readOnlyReason {
                Label(readOnlyReason, systemImage: "lock").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
            }
            if let minimum = item.minimum, let maximum = item.maximum {
                Text("Range: \(minimum.formatted())–\(maximum.formatted()) \(item.unit)")
                    .studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            }
            if let wiki = content.wiki {
                Button { openURL(wiki) } label: {
                    Label("Open the Bambu Wiki page", systemImage: "arrow.up.right.square")
                        .studioFont(.footnote, weight: .semibold)
                        .frame(minHeight: StudioSize.minimumTarget)
                }
                .foregroundStyle(StudioColor.accentText)
                .accessibilityHint("Opens wiki.bambulab.com in your browser")
                .accessibilityIdentifier("settings.help.wiki")
            }
        }
        .padding(StudioSpace.x24)
    }
}
