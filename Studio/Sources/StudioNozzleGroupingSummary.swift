import Combine
import SwiftUI

/// The Prepare sidebar's H2C grouping row (calm spec, under the filament
/// rows): "Grouping  Left ●●● · Right ●●●  Mode ›", the swatches each nozzle
/// prints and the grouping mode. Tapping it opens the grouping editor. Shown
/// only for two-nozzle printers. Nozzle sizes live in the Printer tiles.
/// Before an automatic mode's slice the sides aren't known, so the row says
/// so rather than showing swatches the slice may contradict.
///
/// It also keeps Convenience Mode's printer context current: while the
/// project uses Convenience, the printer's loaded filaments are handed to the
/// slicer (read from Device; nothing is ever sent to the printer).
struct StudioNozzleGroupingSummary: View {
    @ObservedObject var model: StudioModel
    /// Not observed: printer reports arrive several times a second while the
    /// settings column scrolls. `hotends` republishes only when they change.
    let device: StudioDeviceStore
    @StateObject private var hotends = StudioNozzleGroupingHotendSignal()
    @State private var editing = false
    @State private var reviewingUSB = false

    private var context: StudioNozzleGrouping.Context {
        StudioNozzleGroupingEditor.context(model: model, hotends: hotends.value)
    }

    /// After a slice, an automatic mode's real sides (the slice's routing).
    private var slicedSides: [Int]? {
        guard model.selection.filamentMapMode.isAutomatic, let routing = model.completedRouting else { return nil }
        var sides = Array(repeating: 0, count: model.selection.filaments.count)
        for material in routing.materials where sides.indices.contains(material.id - 1) {
            sides[material.id - 1] = material.nozzles.first?.extruder ?? 0
        }
        return sides
    }

    var body: some View {
        // Once per evaluation: the context reads printer inventory and scans the catalog.
        let context = self.context
        Group {
            if context.nozzleCount == 2 {
                summary(context)
                    .padding(.horizontal, StudioSpace.sidebarInset)
                if StudioNozzleGrouping.supportsX2DUSBAMS(context) {
                    let setup = StudioNozzleGrouping.X2DUSBAMS(serialized: context.settings["extruder_ams_count"])
                    Button { reviewingUSB = true } label: {
                        VStack(alignment: .leading, spacing: StudioSpace.x2) {
                            Text("AMS for USB printing").studioFont(.body)
                            Text(setup.summary).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, StudioSpace.sidebarInset)
                    .accessibilityIdentifier("grouping.usbAMS.review")
                    .disabled(!model.initialized)
                }
            }
        }
        .sheet(isPresented: $editing) {
            StudioNozzleGroupingEditor(model: model, device: device)
        }
        .sheet(isPresented: $reviewingUSB) {
            StudioNozzleGroupingEditor(model: model, device: device, showUSBFirst: true)
        }
        .onAppear { hotends.bind(device: device, model: model) }
        .onChange(of: ObjectIdentifier(device)) { _, _ in hotends.bind(device: device, model: model) }
        .task(id: model.initialized) { await applyUITestFixtureIfRequested() }
    }

    private func summary(_ context: StudioNozzleGrouping.Context) -> some View {
        let sides = slicedSides
        let filaments = StudioNozzleGrouping.filaments(context, actualSides: sides)
        let printerModel = context.printer?.printerModel
        let mode = model.selection.filamentMapMode
        let pending = mode.isAutomatic && sides == nil
        // Built once for both layouts below.
        let left = side(StudioNozzleGrouping.left, filaments: filaments, printerModel: printerModel)
        let right = side(StudioNozzleGrouping.right, filaments: filaments, printerModel: printerModel)
        // One calm row, no card (spec: "Grouping  Left ●●● · Right ●●● · Auto ›");
        // when that doesn't fit (many filaments, large text) the sides stack.
        // One plain row. Each filament's row above already says its nozzle;
        // a second set of colored squares here read as the printer's contents
        // (owner, 11 Nov 2026).
        _ = (left, right)
        return Button { editing = true } label: {
            HStack(spacing: StudioSpace.x8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Nozzle grouping").studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                    if pending { pendingText } else {
                        // Which filament numbers print on which nozzle, in words: no second set of colored squares.
                        Text(Self.sidesText(filaments, printerModel: printerModel)).studioFont(.caption)
                            .foregroundStyle(StudioColor.textSecondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: StudioSpace.x4)
                Text(StudioNozzleGrouping.modeTitle(mode)).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    .lineLimit(1).layoutPriority(1)
                StudioSymbol("chevron.right", size: 11, relativeTo: .caption, weight: .semibold, color: StudioColor.textTertiary)
            }
            .padding(.vertical, StudioSpace.x8)
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: StudioButtonFill(normal: .clear, pressed: StudioColor.selectedRow),
                                      radius: StudioRadius.field))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Filament grouping, " + StudioNozzleGrouping.modeTitle(mode))
        .accessibilityValue(pending ? Self.pendingTitle : spokenSummary(filaments, printerModel: printerModel))
        .accessibilityHint("Opens the grouping editor")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("grouping.summary")
        .disabled(!model.initialized)
    }

    /// "Left 4 · Right 1, 2, 3"
    nonisolated static func sidesText(_ filaments: [StudioNozzleGrouping.Filament], printerModel: String?) -> String {
        [StudioNozzleGrouping.left, StudioNozzleGrouping.right].map { side in
            let numbers = filaments.filter { $0.side == side }.map { String($0.number) }
            return StudioNozzleGrouping.sideTitle(side, printerModel: printerModel) + " " + (numbers.isEmpty ? "none" : numbers.joined(separator: ", "))
        }.joined(separator: " · ")
    }

    private var groupingLabel: some View {
        Text("Grouping").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
    }

    private static let pendingTitle = "Decided when you slice"

    private var pendingText: some View {
        // Wraps rather than squeezing the mode name off the row at large text.
        Text(Self.pendingTitle).studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "Left ●●●": the side and up to `shownChips` 16 pt swatches, then "+N".
    private func side(_ side: Int, filaments: [StudioNozzleGrouping.Filament], printerModel: String?) -> some View {
        let members = filaments.filter { $0.side == side }
        let title = StudioNozzleGrouping.sideTitle(side, printerModel: printerModel)
        return HStack(spacing: StudioSpace.x8) {
            Text(title).studioFont(.footnote).foregroundStyle(StudioColor.textValue)
            if members.isEmpty {
                Text("None").studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
            } else {
                HStack(spacing: 3) {
                    ForEach(members.prefix(Self.shownChips)) { filament in
                        StudioFilamentChip(number: filament.number,
                                           color: StudioMaterialColors.Value(hex: filament.color) ?? StudioMaterialColors.unavailable,
                                           size: StudioSize.swatchSmall, materialName: filament.type)
                    }
                    if members.count > Self.shownChips {
                        Text("+\(members.count - Self.shownChips)").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    }
                }
            }
        }
        .fixedSize()
    }

    private static let shownChips = 6

    private func spokenSummary(_ filaments: [StudioNozzleGrouping.Filament], printerModel: String?) -> String {
        [StudioNozzleGrouping.left, StudioNozzleGrouping.right].map { side in
            let numbers = filaments.filter { $0.side == side }.map { String($0.number) }
            let title = StudioNozzleGrouping.sideTitle(side, printerModel: printerModel)
            return title + " nozzle: " + (numbers.isEmpty ? "none" : "filament" + (numbers.count == 1 ? " " : "s ") + numbers.joined(separator: ", "))
        }.joined(separator: ". ")
    }

    // MARK: - UI test fixture

    /// STUDIO_UI_TEST_GROUPING_FIXTURE=1: three filaments (PLA left, PETG and
    /// TPU right) in Custom grouping, so the editor has something to move.
    private func applyUITestFixtureIfRequested() async {
        guard model.initialized, !Self.fixtureApplied,
              ProcessInfo.processInfo.environment["STUDIO_UI_TEST_GROUPING_FIXTURE"] == "1" else { return }
        Self.fixtureApplied = true
        while model.busy { try? await Task.sleep(for: .milliseconds(200)) }
        var fixture = model.selection
        fixture.filaments = ["Generic PLA @BBL H2C 0.4 nozzle", "Generic PETG @BBL H2C 0.4 nozzle", "Generic TPU @BBL H2C 0.4 nozzle"]
        fixture.filamentMap = [1, 2, 2]
        fixture.filamentVolumeMap = [0, 0, 0]
        fixture.filamentMapMode = .custom
        // Profile changes retain project-wide nozzle-group identities. Seed
        // the existing three-material setup first, then author groups using
        // the routing-only path, matching StudioModelTests' manual-group fixture.
        guard await model.selectProfiles(fixture) else { return }
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil,
           StudioDeviceUIFixture.activeName == "dropdown-stream",
           ProcessInfo.processInfo.environment["STUDIO_UI_TEST_DROPDOWN_GROUPS"] == "1" {
            var grouped = model.selection
            grouped.filamentMapMode = .customNozzles
            grouped.filamentNozzleMap = [1, 2, 2]
            guard await model.selectProfiles(grouped, expectedRevision: model.profileRevision) else { return }
        }
        #endif
    }
    @MainActor private static var fixtureApplied = false
}

/// The printer-reported hotends the grouping row shows, read once per main
/// turn after a device change and published only when they differ. Skipped
/// entirely while the project's printer has one nozzle.
@MainActor final class StudioNozzleGroupingHotendSignal: ObservableObject {
    @Published private(set) var value = StudioNozzleGroupingEditor.ReportedHotends()
    private var watches: [AnyCancellable] = []
    private weak var device: StudioDeviceStore?
    private weak var model: StudioModel?
    private var scheduled = false

    func bind(device: StudioDeviceStore, model: StudioModel) {
        guard self.device !== device || self.model !== model else { return }
        self.device = device; self.model = model
        watches = [device.objectWillChange.sink { [weak self] _ in self?.schedule() },
                   model.$catalog.sink { [weak self] _ in self?.schedule() },
                   model.$selection.sink { [weak self] _ in self?.schedule() }]
        refresh()
    }

    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            scheduled = false
            refresh()
        }
    }

    func refresh() {
        guard let device, let model else { return }
        let twoNozzles = StudioNozzleGrouping.Context(selection: model.selection, settings: [:], catalog: model.catalog).nozzleCount == 2
        let next = twoNozzles ? StudioNozzleGroupingEditor.reportedHotends(device: device) : .init()
        if next != value { value = next }
    }
}
