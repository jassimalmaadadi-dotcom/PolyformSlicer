import XCTest
@testable import Studio

final class StudioProfileRecoveryPresentationTests: XCTestCase {
    func testProcessMatchNoticeIdentifiesOnlyChangedSlotsWithExactPresetNames() {
        var previous = ProfileCatalogState()
        previous.filaments = [
            StudioPreset(name: "PLA-old", alias: "PLA", compatible: true),
            StudioPreset(name: "PETG-exact", alias: "PETG", compatible: true)
        ]
        var choices = ProfileCatalogState()
        choices.filaments = [
            StudioPreset(name: "PLA-new", alias: "PLA", compatible: true),
            StudioPreset(name: "PETG-exact", alias: "PETG", compatible: true),
            StudioPreset(name: "PETG-alias", alias: "PETG", compatible: true)
        ]
        let original = ["PLA-old", "PETG-exact", "PLA-old"]
        let matched = StudioProfileChoice.materials(original, previous: previous, choices: choices)
        let notice = StudioProfileMaterialChange.between(original, and: matched)
        XCTAssertEqual(notice.map(\.index), [0, 2], "Repeated project slots remain distinct; the exact compatible sibling is omitted")
        XCTAssertEqual(notice.map(\.previous), ["PLA-old", "PLA-old"])
        XCTAssertEqual(notice.map(\.replacement), ["PLA-new", "PLA-new"])
        XCTAssertEqual(matched[1], original[1])
        XCTAssertTrue(StudioProfileMaterialChange.between(matched, and: matched).isEmpty,
                      "A process choice without dependent identity changes has no replacement notice")
        XCTAssertEqual(original, ["PLA-old", "PETG-exact", "PLA-old"],
                       "Constructing the pending review does not mutate the baseline selection")
    }

    func testChainedProcessMatchesKeepOriginalPendingIdentityUntilItIsRestored() {
        func catalog(_ material: String) -> ProfileCatalogState {
            var catalog = ProfileCatalogState()
            catalog.filaments = [StudioPreset(name: material, alias: "PLA", compatible: true),
                                 StudioPreset(name: "PETG-exact", alias: "PETG", compatible: true)]
            return catalog
        }
        let original = ["PLA-original", "PETG-exact"]
        let first = StudioProfileChoice.materials(original, previous: catalog("PLA-original"), choices: catalog("PLA-first"))
        let initialNotice = StudioProfileMaterialChange.between(original, and: first)
        let retained = StudioProfileChoice.materials(first, previous: catalog("PLA-first"), choices: catalog("PLA-first"))
        let retainedNotice = StudioProfileMaterialChange.between(first, and: retained, retaining: initialNotice)
        XCTAssertEqual(retainedNotice, initialNotice,
                       "A second process that keeps the replacement must not hide the uncommitted identity change")

        let next = StudioProfileChoice.materials(retained, previous: catalog("PLA-first"), choices: catalog("PLA-next"))
        let nextNotice = StudioProfileMaterialChange.between(retained, and: next, retaining: retainedNotice)
        XCTAssertEqual(nextNotice, [StudioProfileMaterialChange(index: 0, previous: "PLA-original", replacement: "PLA-next")],
                       "Chained automatic matches show the original project identity and latest pending replacement")
        XCTAssertEqual(next[1], original[1], "The compatible sibling keeps its exact identity and has no notice")

        let restored = StudioProfileChoice.materials(next, previous: catalog("PLA-next"), choices: catalog("PLA-original"))
        XCTAssertTrue(StudioProfileMaterialChange.between(next, and: restored, retaining: nextNotice).isEmpty,
                      "Returning to the original preset removes the pending replacement notice")
        XCTAssertEqual(original, ["PLA-original", "PETG-exact"], "The pending chain never mutates the baseline")
    }
}
