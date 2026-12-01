import SwiftUI

/// The thin bar at the bottom edge (owner, 12 Nov 2026: "command fails and status notifications
/// and failures should appear in a thin bar at the bottom" and "i dont want frames and panels to
/// rearrange for error or notices").
///
/// A view reports a notice with `.studioNotice(…)`. The modifier adds nothing to the layout, and
/// the bar floats over the bottom edge of its host (`.studioNoticeBar()`), so no panel moves when
/// a notice comes or goes. A failure comes before anything else; otherwise the newest shows.
@MainActor final class StudioNoticeHost: ObservableObject {
    struct Notice: Identifiable, Equatable {
        let id: String
        var text: String
        var tone: StudioInlineStatus.Tone
        var dismissIdentifier: String?
        var actionTitle: String?
        var actionIdentifier: String?
        /// The longer text behind "Details" (an engine's own sentence, a full message).
        var detail: String? = nil
        var order: Int
    }
    struct Action {
        let title: String
        let identifier: String
        let run: () -> Void
    }

    @Published private(set) var notices: [Notice] = []
    private var dismissals: [String: () -> Void] = [:]
    private var actions: [String: () -> Void] = [:]
    private var counter = 0
    /// Whether this host sits inside a sheet. A sheet's views report only to a sheet's own bar:
    /// the window's bar would be hidden behind the sheet.
    let presented: Bool

    init(presented: Bool = false) { self.presented = presented }

    func show(id: String, text: String, tone: StudioInlineStatus.Tone, dismiss: (() -> Void)?,
              dismissIdentifier: String? = nil, action: Action? = nil, detail: String? = nil) {
        dismissals[id] = dismiss; actions[id] = action?.run
        let dismissID = dismiss == nil ? nil : (dismissIdentifier ?? id + ".dismiss")
        if let index = notices.firstIndex(where: { $0.id == id }) {
            var updated = notices[index]
            let changedWords = updated.text != text || updated.tone != tone
            updated.text = text; updated.tone = tone; updated.dismissIdentifier = dismissID
            updated.actionTitle = action?.title; updated.actionIdentifier = action?.identifier
            updated.detail = detail
            // New words are news: they come to the front.
            if changedWords { counter += 1; updated.order = counter }
            if updated != notices[index] { notices[index] = updated }
        } else {
            counter += 1
            notices.append(.init(id: id, text: text, tone: tone, dismissIdentifier: dismissID,
                                 actionTitle: action?.title, actionIdentifier: action?.identifier, detail: detail, order: counter))
        }
    }

    func hide(id: String) {
        dismissals[id] = nil; actions[id] = nil
        if notices.contains(where: { $0.id == id }) { notices.removeAll { $0.id == id } }
    }

    /// The close button: the reporting view clears its own state, and the notice goes at once.
    func dismiss(_ id: String) {
        let clear = dismissals[id]
        hide(id: id); clear?()
    }

    func act(_ id: String) { actions[id]?() }

    static func current(_ notices: [Notice]) -> Notice? {
        notices.max { ($0.tone == .failure ? 1 : 0, $0.order) < ($1.tone == .failure ? 1 : 0, $1.order) }
    }
}

private struct StudioNoticeHostKey: EnvironmentKey {
    static let defaultValue: StudioNoticeHost? = nil
}
extension EnvironmentValues {
    var studioNoticeHost: StudioNoticeHost? {
        get { self[StudioNoticeHostKey.self] }
        set { self[StudioNoticeHostKey.self] = newValue }
    }
}

/// The bar itself: one or two lines, never taller, over the bottom edge.
struct StudioNoticeBar: View {
    @ObservedObject var host: StudioNoticeHost

    var body: some View {
        let current = StudioNoticeHost.current(host.notices)
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                if let notice = current {
                    // Where the screen keeps a margin for the Home indicator, the bar uses part of
                    // it: it then ends below the controls that float over the bottom of a canvas.
                    StudioNoticeStrip(notice: notice, more: host.notices.count - 1,
                                      lowered: StudioPhoneLaunch.isPhone ? 0 : min(12, max(0, geometry.safeAreaInsets.bottom - 8)),
                                      dismiss: { host.dismiss(notice.id) }, act: { host.act(notice.id) })
                        // The phone's floating tab bar occupies the margin below this host.
                        // Leave room for the strip's full touch targets above that bar.
                        .padding(.bottom, StudioPhoneLaunch.isPhone && !host.presented ? 8 : 0)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottom)
            .animation(.easeOut(duration: 0.18), value: current?.id)
        }
    }
}

struct StudioNoticeStrip: View {
    let notice: StudioNoticeHost.Notice
    let more: Int
    /// Points the bar reaches into the bottom safe area (the window's bar only).
    var lowered: CGFloat = 0
    let dismiss: () -> Void
    let act: () -> Void
    @State private var showsDetail = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var tint: Color {
        switch notice.tone {
        case .failure: return StudioColor.dangerText
        case .success: return StudioColor.successText
        case .working, .info: return StudioColor.textSecondary
        }
    }
    private var symbol: String {
        switch notice.tone {
        case .failure: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .working, .info: return "info.circle"
        }
    }

    var body: some View {
        Group {
            if StudioPhoneLaunch.isPhone && dynamicTypeSize.isAccessibilitySize && notice.actionTitle != nil {
                StudioPhoneAccessibleNoticeContent(notice: notice, more: more, tint: tint, symbol: symbol,
                    message: AnyView(label), details: AnyView(detailsButton), dismiss: dismiss, act: act).studioErased()
            } else { standardContent.studioErased() }
        }
        .padding(.leading, StudioSpace.x16).padding(.trailing, StudioSpace.x8).padding(.vertical, 1)
        .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
        .background(StudioColor.raised.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(StudioColor.panelBorder).frame(height: 0.5) }
        .padding(.bottom, -lowered)
        .accessibilityElement(children: .contain)
    }

    private var standardContent: some View {
        HStack(spacing: StudioSpace.x8) {
            if notice.tone == .working { ProgressView().controlSize(.mini).tint(StudioColor.textSecondary) }
            else { Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint).accessibilityHidden(true) }
            if dynamicTypeSize.isAccessibilitySize {
                label.lineLimit(3).multilineTextAlignment(.leading)
                Spacer(minLength: StudioSpace.x8)
                if notice.detail != nil { detailsButton }
            } else {
                // One line, always: the bar stays thin. A message that does not fit ends in "…" and
                // gets "Details", which shows all of it.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: StudioSpace.x12) {
                        label.lineLimit(1).fixedSize()
                        if notice.detail != nil { detailsButton }
                        Spacer(minLength: StudioSpace.x8)
                    }
                    HStack(spacing: StudioSpace.x12) {
                        label.lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                        detailsButton
                    }
                }
            }
            if more > 0 {
                Text("+\(more)").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                    .accessibilityLabel("\(more) more")
            }
            if let title = notice.actionTitle {
                Button(title, action: act).studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.accentText)
                    .frame(minWidth: StudioPhoneLaunch.isPhone ? 44 : nil,
                           minHeight: StudioPhoneLaunch.isPhone ? 44 : 28).contentShape(Rectangle())
                    .padding(.vertical, StudioPhoneLaunch.isPhone ? -8 : 0)
                    .accessibilityIdentifier(notice.actionIdentifier ?? notice.id + ".action")
            }
            if let identifier = notice.dismissIdentifier {
                // A full 44 pt target that reaches above and below the thin bar without making it taller.
                Button(action: dismiss) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(StudioColor.textSecondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.vertical, -8)
                .accessibilityLabel("Dismiss").accessibilityIdentifier(identifier)
            }
        }
    }

    private var label: some View {
        Text(notice.text).studioFont(.footnote).foregroundStyle(StudioColor.textPrimary)
            .accessibilityLabel((notice.tone == .failure ? "Error: " : "") + notice.text)
            .accessibilityIdentifier(notice.id)
    }

    /// The whole message (and the engine's own words, when there are any) in a popover.
    private var detailsButton: some View {
        Button("Details") { showsDetail = true }
            .studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.textSecondary)
            .frame(minWidth: StudioPhoneLaunch.isPhone ? 44 : nil,
                   minHeight: StudioPhoneLaunch.isPhone ? 44 : 28).contentShape(Rectangle())
            .padding(.vertical, StudioPhoneLaunch.isPhone ? -8 : 0)
            .accessibilityIdentifier(notice.id + ".details")
            .popover(isPresented: $showsDetail, arrowEdge: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: StudioSpace.x12) {
                        Text(notice.text).studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                        if let detail = notice.detail, !detail.isEmpty {
                            Text(detail).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        }
                    }
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(StudioSpace.x20)
                }
                .frame(width: StudioPhoneLaunch.isPhone ? nil : 420).frame(maxHeight: 320)
                .presentationCompactAdaptation(StudioPhoneLaunch.isPhone ? .sheet : .popover)
            }
    }
}

/// A phone accessibility action gets its own row, leaving each word room at the chosen text size.
private struct StudioPhoneAccessibleNoticeContent: View {
    let notice: StudioNoticeHost.Notice
    let more: Int
    let tint: Color
    let symbol: String
    let message: AnyView
    let details: AnyView
    let dismiss: () -> Void
    let act: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack(alignment: .top, spacing: StudioSpace.x8) {
                if notice.tone == .working { ProgressView().controlSize(.mini).tint(StudioColor.textSecondary) }
                else { Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: StudioSpace.x8) {
                    message.lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    if notice.detail != nil { details }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if more > 0 {
                    Text("+\(more)").studioFont(.caption).foregroundStyle(StudioColor.textTertiary)
                        .accessibilityLabel("\(more) more")
                }
                if let identifier = notice.dismissIdentifier {
                    Button(action: dismiss) {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(StudioColor.textSecondary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss").accessibilityIdentifier(identifier)
                }
            }
            if let title = notice.actionTitle {
                Button(action: act) {
                    Text(title).studioFont(.footnote, weight: .semibold).foregroundStyle(StudioColor.accentText)
                        .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
                        .padding(.vertical, StudioSpace.x8).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier(notice.actionIdentifier ?? notice.id + ".action")
            }
        }
        .studioErased()
    }
}

private struct StudioNoticeBarModifier: ViewModifier {
    @StateObject private var host: StudioNoticeHost
    init(presented: Bool) { _host = StateObject(wrappedValue: StudioNoticeHost(presented: presented)) }
    func body(content: Content) -> some View {
        content
            .environment(\.studioNoticeHost, host)
            .overlay(alignment: .bottom) { StudioNoticeBar(host: host) }
    }
}

private struct StudioNoticeModifier: ViewModifier {
    let text: String?
    let tone: StudioInlineStatus.Tone
    let identifier: String
    let dismissIdentifier: String?
    let action: StudioNoticeHost.Action?
    var detail: String? = nil
    let dismiss: (() -> Void)?
    @Environment(\.studioNoticeHost) private var host
    @Environment(\.isPresented) private var isPresented
    /// Only the view that put a notice up takes it down: two views may share an identifier.
    @State private var shown = false

    private struct Key: Equatable { let text: String?; let tone: StudioInlineStatus.Tone; let action: String?; let detail: String?; let closes: Bool }
    /// The window's bar for the window's views; a sheet's own bar for a sheet's views.
    private var reportsToHost: Bool { host != nil && host?.presented == isPresented }

    func body(content: Content) -> some View {
        content
            // No bar to report to (a sheet without one): the same strip over this view's own
            // bottom edge. Still nothing in the layout.
            .overlay(alignment: .bottom) {
                if !reportsToHost, let text {
                    StudioNoticeStrip(notice: .init(id: identifier, text: text, tone: tone,
                            dismissIdentifier: dismiss == nil ? nil : (dismissIdentifier ?? identifier + ".dismiss"),
                            actionTitle: action?.title, actionIdentifier: action?.identifier, detail: detail, order: 0),
                        more: 0, dismiss: { dismiss?() }, act: { action?.run() })
                }
            }
            .onChange(of: Key(text: text, tone: tone, action: action?.title, detail: detail, closes: dismiss != nil), initial: true) { _, _ in report() }
            .onDisappear { if shown { shown = false; host?.hide(id: identifier) } }
            .task(id: text) {
                // A success line clears itself, as it always has (never while VoiceOver or Switch Control runs).
                guard text != nil, let dismiss, StudioInlineStatus.autoClears(tone, voiceOverRunning: UIAccessibility.isVoiceOverRunning,
                                                                              switchControlRunning: UIAccessibility.isSwitchControlRunning) else { return }
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { dismiss() }
            }
    }

    private func report() {
        guard reportsToHost, let host else { return }
        if let text {
            host.show(id: identifier, text: text, tone: tone, dismiss: dismiss, dismissIdentifier: dismissIdentifier, action: action, detail: detail)
            shown = true
        } else if shown { shown = false; host.hide(id: identifier) }
    }
}

extension View {
    /// Hosts the thin notice bar over this view's bottom edge. `presented`: this view is a sheet's content.
    func studioNoticeBar(presented: Bool = false) -> some View { modifier(StudioNoticeBarModifier(presented: presented)) }

    /// Reports a notice to the bar (nil: no notice). Adds nothing to the layout.
    func studioNotice(_ text: String?, tone: StudioInlineStatus.Tone, identifier: String, dismissIdentifier: String? = nil,
                      action: StudioNoticeHost.Action? = nil, detail: String? = nil, dismiss: (() -> Void)? = nil) -> some View {
        modifier(StudioNoticeModifier(text: text, tone: tone, identifier: identifier, dismissIdentifier: dismissIdentifier,
                                      action: action, detail: detail, dismiss: dismiss))
    }
}
