import XCTest
@testable import Studio

/// Mixed filaments (Bambu Studio 2.9.1): a project filament made of two or three of
/// the project's own filaments. The settings are the engine's; these check how the
/// app reads and writes them.
final class StudioMixedFilamentTests: XCTestCase {
    typealias M = StudioMixedFilaments

    func testOutstandingMatchExpiresWhenProjectInputsChange() {
        typealias Input = StudioMixedFilamentSheet.MatchInput
        func input(_ color: String = "#FF0000", _ material: String = "PLA", _ virtual: Set<Int> = [], _ size: String = "0.4") -> Input {
            .init(target: 3, palette: [color, "#0000FF", "#800080"], materials: [material, "PLA", "PLA"],
                  virtualSlots: virtual, nozzleSizes: [size, "0.4", "0.4"])
        }
        let pending = input()
        XCTAssertEqual(pending, input())
        XCTAssertNotEqual(pending, input("#00FF00"))
        XCTAssertNotEqual(pending, input("#FF0000", "PETG"))
        XCTAssertNotEqual(pending, input("#FF0000", "PLA", [0]))
        XCTAssertNotEqual(pending, input("#FF0000", "PLA", [], "0.6"))
    }

    func testAProjectsMixesAreReadFromTheEnginesSettings() {
        // As the 2.9.1 engine reports them (Mac host, 13 Nov 2026).
        let settings = ["filament_is_mixed": "0,0,1,1", "filament_mixed_components": ";;1,2;2,1",
                        "filament_mixed_sublayer_ratios": ";;0.7000,0.3000;0.5000,0.5000",
                        "filament_mixed_gradient": "0,0,0,1", "filament_mixed_gradient_range": ";;;0.1000,0.9000",
                        "filament_mixed_gradient_per_part": "0,0,0,1"]
        let mixes = M.parse(settings, count: 4)
        XCTAssertEqual(Set(mixes.keys), [2, 3])
        XCTAssertEqual(mixes[2], StudioMixedFilament(components: [1, 2], shares: [70, 30]))
        XCTAssertEqual(mixes[3], StudioMixedFilament(components: [2, 1], shares: [50, 50], gradient: true, reversed: true, perPart: true))
        XCTAssertEqual(mixes[2]?.title, "1 + 2 · 70/30"); XCTAssertEqual(mixes[2]?.compactTitle, "1+2 · 70/30")
        XCTAssertEqual(mixes[3]?.title, "1 → 2", "A reversed gradient starts as its second filament")
        XCTAssertTrue(M.parse(["filament_is_mixed": "0,0"], count: 2).isEmpty)
        XCTAssertTrue(M.parse([:], count: 3).isEmpty)
        // Shorter lists than the project has filaments (an older file): the rest are ordinary filaments.
        XCTAssertEqual(Set(M.parse(["filament_is_mixed": "0,1", "filament_mixed_components": ";1,3"], count: 4).keys), [1])
        // Shares that can't be read fall back to an even mix instead of a broken one.
        XCTAssertEqual(M.parse(["filament_is_mixed": "0,0,1", "filament_mixed_components": ";;1,2",
                                "filament_mixed_sublayer_ratios": ";;oops"], count: 3)[2]?.shares, [50, 50])
    }

    func testMixesAreWrittenInTheEnginesOwnForms() {
        let mixes = [2: StudioMixedFilament(components: [1, 2], shares: [70, 30]),
                     3: StudioMixedFilament(components: [2, 1], shares: [50, 50], gradient: true, reversed: false, perPart: true)]
        let settings = M.settings(mixes, count: 4)
        XCTAssertEqual(Set(settings.keys), Set(M.keys))
        XCTAssertEqual(settings["filament_is_mixed"], "0,0,1,1")
        XCTAssertEqual(settings["filament_mixed_components"], "\"\";\"\";\"1,2\";\"2,1\"")
        XCTAssertEqual(settings["filament_mixed_sublayer_ratios"], "\"\";\"\";\"0.7000,0.3000\";\"0.5000,0.5000\"")
        XCTAssertEqual(settings["filament_mixed_gradient"], "0,0,0,1")
        XCTAssertEqual(settings["filament_mixed_gradient_range"], "\"\";\"\";\"\";\"0.9000,0.1000\"")
        XCTAssertEqual(settings["filament_mixed_gradient_per_part"], "0,0,0,1")
        // What is written reads back as the same mixes.
        XCTAssertEqual(M.parse(settings, count: 4), mixes)
        // No mixes: every list is still as long as the project's filaments.
        XCTAssertEqual(M.settings([:], count: 2)["filament_is_mixed"], "0,0")
        XCTAssertEqual(M.settings([:], count: 2)["filament_mixed_components"], "\"\";\"\"")
    }

    /// A project from Bambu Studio with two mixes, the second with a custom gradient curve and
    /// thirds that whole percents can't hold. Editing the first here must leave the second's text
    /// alone, or it would slice differently (desktop edits only the one slot too).
    func testEditingOneMixKeepsTheOthersExactly() {
        let curve = "0:0.9:nan:nan|0.4:0.75:nan:nan|1:0.1:nan:nan"
        let desktop = ["filament_is_mixed": "0,0,0,1,1", "filament_mixed_components": "\"\";\"\";\"\";\"1,2\";\"1,2,3\"",
                       "filament_mixed_sublayer_ratios": "\"\";\"\";\"\";\"0.5000,0.5000\";\"0.3333,0.3333,0.3334\"",
                       "filament_mixed_gradient": "0,0,0,1,0",
                       "filament_mixed_gradient_range": "\"\";\"\";\"\";\"0.8500,0.1500\";\"\"",
                       "filament_mixed_gradient_curve": "\"\";\"\";\"\";\"\(curve)\";\"\"",
                       "filament_mixed_gradient_per_part": "0,0,0,0,0"]
        let before = M.parse(desktop, count: 5)
        let decode = { (text: String?) in text.flatMap(StudioSettingStringVectorCodec.decode) ?? [] }
        // Edit the three-filament mix (slot 4): slot 3 keeps its curve, range and ratios.
        var edited = before[4]!; edited.shares = [50, 25, 25]
        let after = M.writing(edited, at: 4, count: 5, into: desktop, previous: before[4])
        XCTAssertEqual(decode(after["filament_mixed_gradient_curve"])[3], curve)
        XCTAssertEqual(decode(after["filament_mixed_gradient_range"])[3], "0.8500,0.1500")
        XCTAssertEqual(decode(after["filament_mixed_sublayer_ratios"])[3], "0.5000,0.5000")
        XCTAssertEqual(decode(after["filament_mixed_sublayer_ratios"])[4], "0.5000,0.2500,0.2500")
        XCTAssertEqual(after["filament_mixed_gradient"], "0,0,0,1,0")
        XCTAssertEqual(after["filament_is_mixed"], "0,0,0,1,1")
        // Editing the gradient itself in the same direction keeps its curve; reversing drops it
        // (a curve would override the new direction).
        var shares = before[3]!; shares.shares = [60, 40]
        XCTAssertEqual(decode(M.writing(shares, at: 3, count: 5, into: desktop, previous: before[3])["filament_mixed_gradient_curve"])[3], curve)
        var reversed = before[3]!; reversed.reversed.toggle()
        XCTAssertEqual(decode(M.writing(reversed, at: 3, count: 5, into: desktop, previous: before[3])["filament_mixed_gradient_curve"])[3], "")
        // Adding a mix appends one slot and keeps every existing one.
        let added = M.writing(StudioMixedFilament(components: [2, 3], shares: [50, 50]), at: 5, count: 6, into: desktop, previous: nil)
        XCTAssertEqual(decode(added["filament_mixed_gradient_curve"]), ["", "", "", curve, "", ""])
        XCTAssertEqual(decode(added["filament_mixed_components"]), ["", "", "", "1,2", "1,2,3", "2,3"])
        XCTAssertEqual(added["filament_is_mixed"], "0,0,0,1,1,1")
        XCTAssertEqual(M.parse(added, count: 6)[3], before[3])
        XCTAssertEqual(M.parse(added, count: 6)[4], before[4])
    }

    func testSharesAlwaysAddUpAndKeepTheirMinimum() {
        XCTAssertEqual(M.even(2), [50, 50]); XCTAssertEqual(M.even(3), [34, 33, 33])
        XCTAssertEqual(M.normalized([7, 3]), [70, 30]); XCTAssertEqual(M.normalized([1, 1, 1]).reduce(0, +), 100)
        XCTAssertEqual(M.setting([50, 50], at: 0, to: 70), [70, 30])
        XCTAssertEqual(M.setting([50, 50], at: 1, to: 95), [10, 90], "The other filament keeps its minimum")
        XCTAssertEqual(M.setting([50, 50], at: 0, to: 0), [10, 90])
        for value in stride(from: 0, through: 100, by: 5) {
            for index in 0..<3 {
                let shares = M.setting([34, 33, 33], at: index, to: value)
                XCTAssertEqual(shares.reduce(0, +), 100, "\(index) → \(value): \(shares)")
                XCTAssertTrue(shares.allSatisfy { $0 >= StudioMixedFilament.minimumShare }, "\(index) → \(value): \(shares)")
            }
        }
        XCTAssertEqual(M.setting([34, 33, 33], at: 0, to: 60)[0], 60)
        XCTAssertEqual(M.setting([60, 20, 20], at: 1, to: 30), [53, 30, 17])
    }

    func testAMixNeedsTwoOrThreeDifferentFilamentsOfOneMaterial() {
        let types = ["PLA", "PLA", "PETG", "PLA"]
        XCTAssertNil(M.issue(.init(components: [1, 2], shares: [70, 30]), types: types, mixedSlots: [3]))
        XCTAssertNil(M.issue(.init(components: [1, 2], shares: [50, 50], gradient: true), types: types, mixedSlots: []))
        XCTAssertEqual(M.issue(.init(components: [1, 3], shares: [50, 50]), types: types, mixedSlots: []),
                       "Only filaments of the same material can be mixed.")
        XCTAssertEqual(M.issue(.init(components: [1, 1], shares: [50, 50]), types: types, mixedSlots: []),
                       "Choose a different filament for each part of the mix.")
        XCTAssertEqual(M.issue(.init(components: [1, 4], shares: [50, 50]), types: types, mixedSlots: [3]),
                       "Choose project filaments that are not mixes themselves.")
        XCTAssertEqual(M.issue(.init(components: [1], shares: [100]), types: types, mixedSlots: []), "Choose two or three filaments to mix.")
        XCTAssertEqual(M.issue(.init(components: [1, 2], shares: [95, 5]), types: types, mixedSlots: []),
                       "Each filament needs at least 10% of the mix.")
        XCTAssertEqual(M.issue(.init(components: [1, 2, 4], shares: [40, 30, 30], gradient: true), types: types, mixedSlots: []),
                       "A gradient needs exactly two filaments.")
        XCTAssertNil(StudioMixedFilament.initial(physicalCount: 1))
        XCTAssertEqual(StudioMixedFilament.initial(physicalCount: 2), .init(components: [1, 2], shares: [50, 50]))
    }

    func testAMixedFilamentIsNeverCountedAsMissingFromThePrinter() {
        typealias P = StudioProjectPrinterPresence
        let states: [P.State] = [.here(slot: "AMS A1"), .missing, .missing]
        XCTAssertEqual(P.summary(P.ignoringMixes(states, mixed: [2])), "1 of this project's 3 filaments is not in the printer.")
        XCTAssertEqual(P.sliceNotice(P.ignoringMixes(states, mixed: [2]), used: [1, 3]), nil, "The mix's own filaments are judged on their rows")
        XCTAssertEqual(P.ignoringMixes(states, mixed: []), states)
    }
}
