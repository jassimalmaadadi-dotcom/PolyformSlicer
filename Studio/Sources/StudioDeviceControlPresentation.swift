import SwiftUI

/// View state and drafts only. All observation authority and durable request
/// handling remain with the injected Store/provider; these views never refresh
/// on appearance, create observations, or call a client directly.
enum StudioDeviceControlPresentation {
    typealias M = StudioDeviceControlModels

    static func explanation(_ error: Error) -> String {
        switch error as? M.Issue {
        case .busy: return "Wait for the current request to finish."
        case .unresolvedRequest: return "The previous request is unconfirmed. Check its status before another action."
        case .staleObservation: return "Printer details have expired. Refresh before continuing."
        case .changedContext, .invalidBinding: return "The printer or hardware changed. Close this review and check the selected printer."
        case .homingRequired: return "This axis has not been confirmed homed. Review Home first."
        case .notIdle: return "Movement is available only while the printer is idle."
        case .upgrading: return "Controls are unavailable during a firmware update."
        case .missingEvidence: return "Complete current printer details are required."
        case .invalidEdit: return "Use a whole-number temperature within this AMS range and 1–24 hours."
        case .invalidState: return "The reported state does not allow this action."
        default: return "This control is not available from the current connection."
        }
    }
    static func motionTitle(_ action: M.Motion) -> String {
        switch action {
        case .home: return "Home toolhead and bed"
        case .jog(let axis, let amount):
            return "\(axis == .z ? "Bed" : "Toolhead") \(axis.rawValue.uppercased()) \(amount > 0 ? "+" : "")\(amount) mm"
        }
    }
    static func motionIssue(_ action: M.Motion, snapshot: M.MotionSnapshot?, readiness: M.Readiness, now: TimeInterval) -> String? {
        guard let snapshot else { return "Fresh, verified movement details are not available from this connection." }
        do {
            var editor = M.MotionEditor(binding: snapshot.observation.binding)
            try editor.select(action); try editor.review(latest: snapshot, readiness: readiness, now: now)
            return nil
        } catch { return explanation(error) }
    }

    struct MotionInteraction {
        private(set) var submitting = false
        private(set) var homeEditor: M.MotionEditor?
        private(set) var homePrinterName: String?

        /// A labelled jog tap is the explicit confirmation. Capture the displayed
        /// target first; a newer observation must never silently retarget it.
        mutating func jog(axis: M.Axis, millimeters: Int, displayed: M.MotionSnapshot,
                          latest: M.MotionSnapshot?, readiness: M.Readiness, now: TimeInterval) throws -> M.ReviewedAction {
            guard !submitting else { throw M.Issue.busy }
            guard let latest else { throw M.Issue.missingEvidence }
            var editor = M.MotionEditor(binding: displayed.observation.binding)
            try editor.select(.jog(axis: axis, millimeters: millimeters))
            try editor.review(latest: displayed, readiness: readiness, now: now)
            let review = try editor.consume(latest: latest, readiness: readiness, now: now, confirmed: true)
            submitting = true
            return review
        }
        mutating func reviewHome(printerName: String, displayed: M.MotionSnapshot, latest: M.MotionSnapshot?,
                                 readiness: M.Readiness, now: TimeInterval) throws {
            guard !submitting else { throw M.Issue.busy }
            guard let latest else { throw M.Issue.missingEvidence }
            var editor = M.MotionEditor(binding: displayed.observation.binding)
            try editor.select(.home); try editor.review(latest: displayed, readiness: readiness, now: now)
            try editor.review?.validate(latest: latest, readiness: readiness, now: now)
            homeEditor = editor; homePrinterName = printerName
        }
        mutating func confirmHome(latest: M.MotionSnapshot?, readiness: M.Readiness, now: TimeInterval) throws -> M.ReviewedAction {
            guard !submitting else { throw M.Issue.busy }
            guard let latest, var editor = homeEditor else { throw M.Issue.missingEvidence }
            let result = try editor.consume(latest: latest, readiness: readiness, now: now, confirmed: true)
            homeEditor = editor; submitting = true
            return result
        }
        mutating func submissionFinished() { submitting = false }
        mutating func cancelHome() {
            guard homeEditor?.phase != .consumed else { return }
            homeEditor?.dismiss(); homeEditor = nil; homePrinterName = nil
        }
    }

    struct DryingMaterial: Equatable, Identifiable {
        let id: String
        let name: String
        let filamentType: String
    }
    struct DryingSource: Equatable {
        let unit: M.DryingUnit
        let snapshot: M.DryingSnapshot?
        let catalogGeneration: UInt64?
        let materials: [DryingMaterial]
        let reportedMaterialID: String?
        let reportedMaterialName: String?
        let reportedRotation: Bool?
    }
    struct DryingDraft: Equatable {
        var materialID: String?
        var temperature: String
        var hours: String
        var rotateSpools: Bool?

        init(source: DryingSource) {
            materialID = source.reportedMaterialID
            temperature = source.snapshot?.reportedSettings.map { String($0.temperatureC) } ?? ""
            hours = source.snapshot?.reportedSettings.map { String($0.hours) } ?? ""
            rotateSpools = source.reportedRotation
        }
        init(materialID: String?, temperature: String, hours: String, rotateSpools: Bool?) {
            self.materialID = materialID; self.temperature = temperature; self.hours = hours; self.rotateSpools = rotateSpools
        }
        func settings(for unit: M.DryingUnit) throws -> M.DryingSettings {
            let settings = try M.DryingSettings.parse(temperature: temperature, hours: hours)
            try settings.validate(for: unit.kind)
            return settings
        }
    }
    /// Only a complete material/firmware reviewer may supply this value. In
    /// particular, the legacy dryStart intent and merged LAN values cannot create
    /// material/rotation qualification. This packet authorizes UI review only.
    struct DryingPreparation {
        let snapshot: M.DryingSnapshot
        let catalogGeneration: UInt64
        let material: DryingMaterial
        let settings: M.DryingSettings
        let rotateSpools: Bool

        func validate(draft: DryingDraft, original: DryingSource, current: DryingSource,
                      latest: M.DryingSnapshot?, readiness: M.Readiness, now: TimeInterval) throws {
            guard let latest, let originalSnapshot = original.snapshot,
                  original.unit == current.unit, latest.unit == original.unit, snapshot.unit == original.unit,
                  originalSnapshot.observation.binding == snapshot.observation.binding,
                  original.catalogGeneration == current.catalogGeneration, current.catalogGeneration == catalogGeneration,
                  original.materials == current.materials, current.materials.contains(material),
                  draft.materialID == material.id, draft.rotateSpools == rotateSpools,
                  try draft.settings(for: original.unit) == settings else { throw M.Issue.changedContext }
            var editor = M.DryingEditor(snapshot: snapshot, initialDraft: settings)
            try editor.review(start: true, latest: snapshot, readiness: readiness, now: now)
            guard let review = editor.review else { throw M.Issue.missingEvidence }
            try review.validate(latest: latest, readiness: readiness, now: now)
        }
    }
    static func dryingState(_ state: M.DryingState?) -> String {
        switch state {
        case .off: return "Off"
        case .checking: return "Checking"
        case .drying: return "Drying"
        case .cooling: return "Cooling"
        case .stopping: return "Stopping"
        case .error: return "Error reported"
        case .heaterOutOfControl: return "Heater error reported"
        case .factoryTesting: return "Factory testing"
        case nil: return "Not reported"
        }
    }
    static let dryingUnavailable = "Drying settings cannot be reviewed from this connection yet. Use the printer or Bambu Studio to change them."
}

struct StudioDeviceMotionPanel: View {
    private typealias P = StudioDeviceControlPresentation
    private typealias M = StudioDeviceControlModels
    let printerName: String
    let snapshot: StudioDeviceControlModels.MotionSnapshot?
    let readiness: StudioDeviceControlModels.Readiness
    let outcome: String?
    let unavailableReason: String?
    let latestSnapshot: @MainActor () -> StudioDeviceControlModels.MotionSnapshot?
    let submit: @MainActor (StudioDeviceControlModels.ReviewedAction) async -> Void
    let refresh: @MainActor () async -> Void
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .footnote) private var stepPickerWidth: CGFloat = 180
    @Environment(\.scenePhase) private var scenePhase
    @State private var interaction = P.MotionInteraction()
    @State private var showsHome = false
    @State private var message: String?
    @State private var jogStep = 1

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 12) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) { movementTitle; stepPicker }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack { movementTitle; Spacer(minLength: 8); stepPicker }
                        VStack(alignment: .leading, spacing: 8) { movementTitle; stepPicker }
                    }
                }
                if dynamicTypeSize.isAccessibilitySize {
                    toolhead; bed
                } else {
                    HStack(alignment: .center, spacing: 18) { toolhead; bed }
                        .frame(maxWidth: .infinity)
                }
                if let text = message ?? motionBlocker {
                    Text(text).font(.caption).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("device.motion.availability")
                } else {
                    Text("Each tap moves once by \(jogStep) mm. Keep the movement area clear.")
                        .font(.caption).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if interaction.submitting { ProgressView("Sending movement request…").font(.caption) }
                if let outcome { Text(outcome).font(.caption).accessibilityIdentifier("device.motion.outcome") }
                Button("Refresh movement status", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .font(.caption).buttonStyle(.borderless).frame(minHeight: 44)
                    .disabled(interaction.submitting || readiness == .busy)
                    .accessibilityIdentifier("device.motion.refresh")
            }
            // Inside the calm Control section: no card of its own.
        }.tint(StudioColor.textPrimary)
            .sheet(isPresented: $showsHome, onDismiss: { interaction.cancelHome() }) { homeReview }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active, interaction.homeEditor?.phase != .consumed {
                    interaction.cancelHome(); showsHome = false
                }
            }
    }
    private var movementTitle: some View {
        Label("Movement", systemImage: "move.3d").studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
            .accessibilityIdentifier("device.motion.title")
    }
    private var stepPicker: some View {
        StudioSegmented("Step", selection: $jogStep, options: [(1, "1 mm"), (10, "10 mm")],
                        identifierPrefix: "device.motion.step")
            .frame(maxWidth: stepPickerWidth, alignment: .leading)
    }
    private var motionBlocker: String? {
        if readiness != .ready {
            switch readiness {
            case .busy: return P.explanation(M.Issue.busy)
            case .unresolvedRequest: return P.explanation(M.Issue.unresolvedRequest)
            default: return unavailableReason ?? P.explanation(M.Issue.unavailable)
            }
        }
        if let unavailableReason { return unavailableReason }
        if snapshot == nil { return P.motionIssue(.home, snapshot: nil, readiness: readiness, now: uptime()) }
        return P.motionIssue(.home, snapshot: snapshot, readiness: readiness, now: uptime())
    }
    /// The selected distance changes only the displayed command; the interaction still freezes it on tap.
    private var toolhead: some View {
        ZStack {
            Circle().fill(StudioColor.raised)
            Circle().strokeBorder(StudioColor.panelBorder, lineWidth: 1)
            Circle().fill(StudioColor.surface).frame(width: 100, height: 100)
            VStack { jog(.y, sign: 1, mm: jogStep); Spacer(); jog(.y, sign: -1, mm: jogStep) }.padding(.vertical, 8)
            HStack { jog(.x, sign: -1, mm: jogStep); Spacer(); jog(.x, sign: 1, mm: jogStep) }.padding(.horizontal, 8)
            Button { beginHome() } label: {
                Image(systemName: "house.fill").font(.system(size: 22)).foregroundStyle(StudioColor.textPrimary)
                    .frame(width: 48, height: 48).contentShape(Circle())
            }.buttonStyle(.plain)
                .disabled(interaction.submitting || P.motionIssue(.home, snapshot: snapshot, readiness: readiness, now: uptime()) != nil)
                .opacity(interaction.submitting || P.motionIssue(.home, snapshot: snapshot, readiness: readiness, now: uptime()) != nil ? 0.45 : 1)
                .accessibilityLabel("Review Home toolhead and bed").accessibilityIdentifier("device.motion.home")
        }
        .frame(width: 220, height: 220)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Toolhead X and Y")
    }
    private var bed: some View {
        VStack(spacing: 8) {
            jog(.z, sign: -1, mm: jogStep)
            jog(.z, sign: 1, mm: jogStep)
        }
    }
    private func jog(_ axis: M.Axis, sign: Int, mm: Int) -> some View {
        let action = M.Motion.jog(axis: axis, millimeters: sign * mm)
        let blocked = interaction.submitting || P.motionIssue(action, snapshot: snapshot, readiness: readiness, now: uptime()) != nil
        return Button { sendJog(axis, sign: sign, mm: mm) } label: {
            Group {
                if axis == .z {
                    // Bambu wording: Z− raises the bed, Z+ lowers it.
                    Text(sign < 0 ? "Bed ↑" : "Bed ↓")
                        .frame(minWidth: 92, minHeight: 48)
                        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.control, style: .continuous))
                } else {
                    Text(axis == .x ? (sign > 0 ? "→" : "←") : (sign > 0 ? "↑" : "↓"))
                        .frame(width: 48, height: 48)
                }
            }
            .studioFont(.rowLabel, weight: .semibold)
            .foregroundStyle(StudioColor.textPrimary)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .disabled(blocked).opacity(blocked ? 0.45 : 1)
            .accessibilityLabel(P.motionTitle(action))
            .accessibilityIdentifier("device.motion.\(axis.rawValue).\(sign > 0 ? "plus" : "minus")" + (mm == 10 ? ".10" : ""))
    }
    private func sendJog(_ axis: M.Axis, sign: Int, mm: Int) {
        guard let snapshot else { return }
        do {
            let review = try interaction.jog(axis: axis, millimeters: sign * mm, displayed: snapshot,
                latest: latestSnapshot(), readiness: readiness, now: uptime())
            message = nil
            Task { await submit(review); interaction.submissionFinished() }
        } catch { message = P.explanation(error) }
    }
    private func beginHome() {
        guard let snapshot else { return }
        do {
            try interaction.reviewHome(printerName: printerName, displayed: snapshot, latest: latestSnapshot(), readiness: readiness, now: uptime())
            message = nil; showsHome = true
        } catch { message = P.explanation(error) }
    }
    private var homeReview: some View {
        NavigationStack {
            Form { Group {
                Section {
                    Text(interaction.homePrinterName ?? printerName).font(.headline)
                    Text("Home toolhead and bed").font(.title3.weight(.semibold))
                    Text("The printer will move to find its home position. Keep the toolhead and bed area clear.")
                }
                if let message { Text(message).foregroundStyle(StudioColor.warning) }
                if let outcome { Text(outcome).accessibilityIdentifier("device.motion.home.outcome") }
                Section {
                    Button("Home toolhead and bed") {
                        do {
                            let review = try interaction.confirmHome(latest: latestSnapshot(), readiness: readiness, now: uptime())
                            message = nil
                            Task { await submit(review); interaction.submissionFinished() }
                        } catch { message = P.explanation(error) }
                    }.buttonStyle(StudioCapsuleButtonStyle(kind: .primary, fullWidth: true))
                        .disabled(interaction.submitting || readiness != .ready || interaction.homeEditor?.phase != .reviewing)
                        .accessibilityIdentifier("device.motion.home.confirm")
                    if interaction.submitting { ProgressView("Sending Home request…") }
                }
            }.studioFormRow() }
            .studioFormSheet()
            .navigationTitle("Home printer").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showsHome = false }.keyboardShortcut(.cancelAction).accessibilityIdentifier("device.motion.home.close")
                } }
        }.tint(StudioColor.textPrimary)
    }
}

