import SwiftUI

// MARK: - The iPhone's Printer tab

/// The Device screen on an iPhone (owner's drawings, 15 Nov 2026): the printer's name, its
/// connection and the ⋯ menu on top, then the pinned camera and swipeable printer cards.
/// Every control inside is the iPad's own (the same stores, rules, confirmations and commands);
/// only the arrangement is new. Each section ends its type at the card (studioErased), so the
/// screen stays shallow for the main thread's stack (the 124.9 rule).
extension StudioDeviceView {
    func phoneLayout(connection: StudioPrinterConnectionAction.Presentation, noticeCodes: [String]) -> AnyView {
        VStack(spacing: 0) {
            phoneHeader(connection, alertCount: StudioPhonePrinterIssue.count(
                noticeCount: noticeCodes.count, printError: device.snapshot?.printError,
                dictionary: StudioHMSDictionary.forPrinter(serial: device.endpoint?.serial,
                                                           model: device.snapshot?.printerModel, product: device.snapshot?.productName),
                isCurrent: device.statusIsFresh))
            if !nothingSetUp { phonePinnedCamera.padding(.bottom, StudioSpace.x4) }
            phonePrinterCards
        }
        .background(StudioPhonePaper.background)
        .sheet(item: $phoneIssuePage) { page in
            StudioPhonePrinterIssueSheet(device: device, page: page, isSelected: isWorkspaceActive, open: openFromBanner)
        }
        // Back on the Printer tab: the camera the owner left on plays again (leaving stopped it).
        .onAppear { cameraAutoPlayedSource = nil; autoPlayCameraIfWanted() }
        .studioErased()
    }

    private var phonePinnedCamera: some View {
        phoneCameraCard.fixedSize(horizontal: false, vertical: true).padding(.horizontal, 14)
    }

    @ViewBuilder private var phonePrinterCards: some View {
        if nothingSetUp {
            StudioPhonePrinterCardScroll(content: phoneSetUp, inset: 20)
        } else if let snapshot = device.displaySnapshot {
            StudioPhonePrinterDeck { page in
                switch page {
                case .print: phonePrintCard(snapshot)
                case .controls: phoneControlsCard(snapshot)
                case .filament: phoneFilamentCard(snapshot)
                }
            }
        } else {
            StudioPhonePrinterCardScroll(content: phoneWaitingCard, inset: 20)
        }
    }

    // MARK: Header

    private func phoneHeader(_ connection: StudioPrinterConnectionAction.Presentation, alertCount: Int) -> AnyView {
        ViewThatFits(in: .horizontal) {
            if !dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: StudioSpace.x8) {
                    phonePrinterHeading(compact: true)
                    if !nothingSetUp { phoneIndicators(connection, alertCount: alertCount) }
                    Spacer(minLength: StudioSpace.x4)
                    moreMenu
                }
            }
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                HStack(spacing: StudioSpace.x8) {
                    phonePrinterHeading(compact: false)
                    Spacer(minLength: StudioSpace.x4)
                    moreMenu
                }
                if !nothingSetUp { phoneIndicators(connection, alertCount: alertCount) }
            }
            .padding(.bottom, StudioSpace.x4)
        }
        .padding(.leading, StudioSpace.x20).padding(.trailing, StudioSpace.x12)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? StudioSpace.x8 : 0)
        .frame(minHeight: 56)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.printerBar")
        .studioErased()
    }

    private func phonePrinterHeading(compact: Bool) -> some View {
        HStack(spacing: StudioSpace.x8) {
            Button { showsPrinterDetails = true } label: {
                HStack(spacing: StudioSpace.x8) {
                    if !dynamicTypeSize.isAccessibilitySize {
                        Image("PolyformPrinterMark").resizable().scaledToFit()
                            .frame(width: 23, height: 26)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .accessibilityHidden(true)
                    }
                    Text(printerName).studioPhoneFont(22, relativeTo: .title, weight: .bold)
                        .foregroundStyle(StudioColor.textPrimary)
                        .lineLimit(compact ? 1 : 2)
                        .fixedSize(horizontal: compact, vertical: true)
                }
                .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(printerName).accessibilityHint("Opens printer details")
            .accessibilityIdentifier("device.details.open")
            if let fleet { StudioPrinterArrow(fleet: fleet) }
        }
        .studioErased()
    }

    private func phoneIndicators(_ connection: StudioPrinterConnectionAction.Presentation, alertCount: Int) -> some View {
        HStack(spacing: StudioSpace.x8) {
            phoneConnectionChip(connection)
            StudioPhonePrinterAlertButton(count: alertCount) { phoneIssuePage = .alerts }
        }
        .studioErased()
    }

    private func phoneConnectionChip(_ connection: StudioPrinterConnectionAction.Presentation) -> some View {
        // A transport can still be connected for a moment after the job
        // report expires. Never keep its green route badge beside stale data.
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if connection.level == .connected, device.displaySnapshot?.state != nil,
               StudioPhoneJobStatus.read(device, controller).source == .unavailable {
                connectionStatus(.init(connected: false, recovering: true, mismatched: false,
                                       summary: "Connecting…", detail: nil, level: .connecting))
            } else {
                connectionStatus(connection)
            }
        }
            .padding(.horizontal, StudioSpace.x12)
            .background {
                Capsule().fill(StudioColor.surface)
                    .frame(height: dynamicTypeSize.isAccessibilitySize ? nil : (connection.detail == nil ? 30 : 42))
            }
            .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
    }

    // MARK: Sections

    private func phoneControlsCard(_ snapshot: StudioPrinterSnapshot) -> AnyView {
        StudioPhoneControlDeck(report: StudioPrintControlReport(snapshot), current: device.statusIsFresh) { section in
            let tab: StudioDeviceControlsTab = switch section {
            case .temperatures: .temperature
            case .fanLight: .fans
            default: .motion
            }
            return phoneControl(tab, snapshot: snapshot)
        }
        .studioErased()
    }

    private func phoneFilamentCard(_ snapshot: StudioPrinterSnapshot) -> AnyView {
        StudioPhoneCard(section: .filament, title: "Filament") {
            StudioDeviceFilamentPanel(device: device, snapshot: snapshot, canSyncToProject: false, syncToProject: {},
                                      openSheet: { filamentSheet = $0 }, divider: false, phone: true,
                                      openDryingAssistant: { openFromBanner(.showAssistant) })
                .studioErased()
        }.studioErased()
    }

    /// The board's rule: a report that is not current, or a printer reached only through the
    /// Mac, never offers a control; the section then shows what it knows, dimmed.
    private func phoneControl(_ tab: StudioDeviceControlsTab, snapshot: StudioPrinterSnapshot) -> AnyView {
        if !device.statusIsFresh || !device.canSendControlCommands {
            return StudioPrintControlPanel(device: device, snapshot: snapshot, readOnly: true, displayOnly: true,
                                           tab: tab, phone: true).studioErased()
        }
        return StudioPrintControlPanel(device: device, snapshot: snapshot, tab: tab, phone: true).studioErased()
    }

    // MARK: Camera

    private var phoneCameraCard: AnyView {
        StudioPhoneCameraCard(companion: controller.camera, direct: lanCamera, waiting: cameraReadiness == .waitingForPrinter,
                              available: cameraRoute != .unavailable,
                              usesDirect: cameraRoute == .direct,
                              isAway: isAwayCamera,
                              picture: camera(divider: false)
                                .environment(\.studioCameraOwnTile, true)
                                .environment(\.studioPhoneCameraInline, true)
                                .environment(\.studioCameraCornerRadius, 0)
                                .studioErased())
            .studioErased()
    }

    // MARK: Print and Status

    private func phonePrintCard(_ snapshot: StudioPrinterSnapshot) -> AnyView {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let status = StudioPhoneJobStatus.read(device, controller)
            let active = status.source == .telemetry && StudioDevicePresentation.isActiveJob(snapshot) && !confirmedStoppedTask
            StudioPhoneCard(section: .print, title: StudioPhoneSection.print.title(printing: active)) {
                if status.source != .telemetry {
                    // Never mix a retained progress bar, controls or thumbnail
                    // with another route’s status or an expired report.
                    phoneReportedStatus(status)
                } else if active {
                    phoneJob(snapshot, status: status)
                } else {
                    phoneIdle(snapshot, status: status)
                }
            }
        }
        .studioErased()
    }

    private func phoneJob(_ snapshot: StudioPrinterSnapshot, status: StudioPhoneJobStatus) -> some View {
        let current = status.source == .telemetry
        let pictureJob = printPictureJob(snapshot)
        let paused = snapshot.state == "PAUSE"
        var details: [String] = []
        if let date = device.displayLastReportDate {
            details.append("Updated " + date.formatted(date: .omitted, time: .standard))
        }
        if let plate = device.skipObjectsContext?.plate, plate > 0 { details.append("Plate \(plate)") }
        if let extruder = StudioPrintControlReport(snapshot).currentExtruderID,
           let slot = snapshot.loadedSlot(extruderID: extruder), let tray = snapshot.tray(for: slot) {
            details.append(StudioDeviceFilamentPresentation.slotBrandedName(tray, names: filamentNames)
                           ?? StudioDevicePresentation.materialName(tray))
        }
        let time = current && !paused ? StudioPhoneJobFacts.timeLeft(snapshot.remainingMinutes) : nil
        let finish = paused || !current ? nil : StudioDevicePresentation.finishTime(snapshot, reportedAt: device.lastStatusDate, isCurrent: current)
        let speed = StudioPrintControlPanel(device: device, snapshot: snapshot,
                                            readOnly: !device.canSendControlCommands || !device.statusIsFresh,
                                            phone: true, speedMenuOnly: true).studioErased()
        let reportedTitle = StudioDevicePresentation.jobDisplayTitle(snapshot, isCurrent: current)
        let hasReportTitle = reportedTitle != "Print name not reported"
        return StudioPhoneJob(title: hasReportTitle ? reportedTitle : "Current print",
                              state: status.title,
                              detail: details.joined(separator: " · "),
                              progress: snapshot.progress, isCurrent: current, paused: paused,
                              time: time, finish: finish, layer: StudioPhoneJobFacts.layer(snapshot),
                              image: printPictures.image(for: pictureJob),
                              controls: VStack(alignment: .leading, spacing: StudioSpace.x8) {
                                  jobControls(snapshot, phoneSpeed: speed)
                              }.studioErased())
            .task(id: printPictureTaskID(pictureJob)) { await loadPrintPicture(pictureJob) }
    }

    private func phoneReportedStatus(_ status: StudioPhoneJobStatus) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack(spacing: StudioSpace.x8) {
                if status.source == .unavailable {
                    Image(systemName: device.phase == .failed ? "wifi.exclamationmark" : "clock")
                        .foregroundStyle(StudioColor.textSecondary).accessibilityHidden(true)
                }
                Text(status.title).studioFont(.sectionTitle)
                    .accessibilityIdentifier("phone.job.status")
            }
            if status.source == .companion {
                Text("Reported by Companion").studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                if let date = controller.status?.printer?.observed_at { reportTime(date) }
            } else if status.source == .unavailable {
                if let date = device.displayLastReportDate { reportTime(date) }
                if device.phase == .failed {
                    Text("Check the printer’s network and access code. You can edit the saved connection here.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if [.connecting, .authenticating, .awaitingStatus, .reconnecting].contains(device.phase) {
                    Text("Waiting for a current report from the printer.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
                if device.displaySnapshot.map(StudioDevicePresentation.isActiveJob) == true {
                    Text("Stop is unavailable until the printer confirms the current job. Check the printer’s screen.")
                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("device.job.controlsUnavailable")
                }
                if device.phase == .connected || device.phase == .stale {
                    Button { device.refreshInventoryForSync() } label: {
                        Label("Refresh status", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                    }
                    .buttonStyle(.studioSecondary)
                    .accessibilityIdentifier("phone.job.refresh")
                } else if device.phase == .failed {
                    Button { device.showsConnection = true } label: {
                        Label("Check connection", systemImage: "network")
                            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                    }
                    .buttonStyle(.studioSecondary)
                    .accessibilityIdentifier("phone.job.reviewConnection")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reportTime(_ date: Date) -> some View {
        Text("Last report " + date.formatted(date: .abbreviated, time: .standard))
            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
            .accessibilityIdentifier("phone.job.lastReport")
    }

    private func phoneIdle(_ snapshot: StudioPrinterSnapshot, status: StudioPhoneJobStatus) -> some View {
        let idle = StudioDevicePresentation.idle(snapshot, isCurrent: reportContext.isCurrent, stopped: confirmedStoppedTask)
        let title = confirmedStoppedTask && status.source == .telemetry ? "Stopped" : status.title
        let line: String = {
            if let last = idle?.lastPrint { return "Last print: " + last.name + " · " + last.result.lowercased() }
            return status.source == .telemetry ? idle?.subtitle ?? "" : ""
        }()
        let lineIsHidden = line.isEmpty
        let ready = title == "Idle"
        return StudioPhoneIdle(title: title, line: line, lineIsHidden: lineIsHidden,
                               ready: ready, attention: snapshot.state == "FAILED" || confirmedStoppedTask,
                               openFiles: openFiles)
    }

    /// Before the first report: neutral placeholders retain the ordinary Status card's space.
    private var phoneWaitingCard: AnyView {
        StudioPhoneCard(section: .print, title: "Status") {
            TimelineView(.periodic(from: .now, by: 5)) { _ in
                phoneReportedStatus(.read(device, controller))
            }
            // Contain, rather than rename, the recovery button and status.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("device.firstReport.waiting").studioErased()
        }
        .studioErased()
    }

    // MARK: First setup

    /// Nothing set up yet: one sentence and one button. The button opens the setup sheet,
    /// with its two boxes (at home, or at home and away).
    private var phoneSetUp: AnyView {
        VStack(spacing: StudioSpace.x16) {
            StudioPrinterGlyph(size: 56, color: StudioColor.textTertiary)
            VStack(spacing: StudioSpace.x8) {
                Text("Set up your printer").studioPhoneFont(22, relativeTo: .title2, weight: .semibold).foregroundStyle(StudioColor.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text("See print progress, watch the camera and check filament. Start on the same network as your printer.")
                    .studioFont(.body).foregroundStyle(StudioColor.textSecondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button { device.showsConnection = true } label: {
                Text("Set up").studioPhoneFont(17, relativeTo: .body, weight: .semibold).foregroundStyle(StudioColor.onAccent)
                    .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? StudioSpace.x8 : 0)
                    .frame(maxWidth: .infinity).frame(minHeight: 50)
                    .background(StudioColor.accentFill, in: Capsule()).contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, StudioSpace.x8)
            .accessibilityIdentifier("phone.setup.start")
        }
        .padding(.horizontal, StudioSpace.x24).padding(.vertical, StudioSpace.x32)
        .frame(maxWidth: .infinity)
        .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioPhoneCard.radius, style: .continuous))
        .studioBoardDepth(radius: StudioPhoneCard.radius)
        .padding(.top, 60)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("phone.setup")
        .studioErased()
    }
}

// MARK: - Pieces

private enum StudioPhonePrinterPage: String, CaseIterable {
    case print, controls, filament

    var title: String {
        switch self {
        case .print: "Status"
        case .controls: "Controls"
        case .filament: "Filament"
        }
    }
}

private struct StudioPhonePrinterDeck: View {
    let content: (StudioPhonePrinterPage) -> AnyView
    @State private var selection: StudioPhonePrinterPage = .print
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let edgeInset: CGFloat = 14
    private let spacing: CGFloat = 6

    var body: some View {
        ScrollViewReader { reader in
            VStack(spacing: 0) {
                // Keep page navigation clear of the transient bottom notice
                // strip. A notice must not reflow the camera or printer cards.
                StudioPhonePrinterTabs(selection: selection) { page in
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                        reader.scrollTo(page, anchor: .center)
                    }
                }
                GeometryReader { geometry in
                    pages(width: max(1, geometry.size.width - 2 * edgeInset),
                          height: max(1, geometry.size.height))
                }
            }
        }
        .padding(.top, StudioSpace.x4)
    }

    private func pages(width: CGFloat, height: CGFloat) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: spacing) {
                ForEach(StudioPhonePrinterPage.allCases, id: \.self) { page in
                    card(page, width: width, height: height)
                        .id(page)
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, edgeInset, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne, anchor: .center))
        .onScrollTargetVisibilityChange(idType: StudioPhonePrinterPage.self, threshold: 0.6) { visible in
            if let page = visible.first { selection = page }
        }
        .scrollIndicators(.hidden, axes: .horizontal)
        .clipped()
        .accessibilityIdentifier("phone.printer.deck")
    }

    private func card(_ page: StudioPhonePrinterPage, width: CGFloat, height: CGFloat) -> some View {
        StudioPhonePrinterCardScroll(content: content(page), inset: 10,
                                    identifier: "phone.printer.pageScroll." + page.rawValue,
                                    maximumHeight: height)
            .frame(width: width, height: height, alignment: .top)
            .accessibilityHidden(page != selection)
    }
}

private struct StudioPhonePrinterTabs: View {
    let selection: StudioPhonePrinterPage
    let open: (StudioPhonePrinterPage) -> Void

    var body: some View {
        HStack(spacing: StudioSpace.x4) {
            ForEach(StudioPhonePrinterPage.allCases, id: \.self) { page in
                let selected = page == selection
                Button { open(page) } label: {
                    ViewThatFits(in: .horizontal) {
                        Label(page.title, systemImage: page.symbol)
                            .font(.subheadline.weight(.semibold)).fixedSize()
                        Text(page.title).font(.subheadline.weight(.semibold)).fixedSize()
                        Image(systemName: page.symbol).font(.title3)
                    }
                    .foregroundStyle(selected ? StudioColor.onAccent : StudioColor.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
                    .background(selected ? StudioColor.accentFill : Color.clear, in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Keep the label, selection trait and identifier on the native
                // button. A second accessibility group steals its identity.
                .accessibilityLabel(page.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("phone.printer.page." + page.rawValue)
            }
        }
        .padding(.horizontal, StudioSpace.x4)
        .background(StudioColor.surface, in: Capsule())
        .padding(.horizontal, 14)
        .padding(.bottom, StudioSpace.x4)
    }
}

private extension StudioPhonePrinterPage {
    var symbol: String {
        switch self {
        case .print: "chart.bar.fill"
        case .controls: "slider.horizontal.3"
        case .filament: "circle.circle"
        }
    }
}

private struct StudioPhonePrinterCardScroll: View {
    let content: AnyView
    let inset: CGFloat
    var identifier = "phone.printer"
    var maximumHeight: CGFloat?
    @State private var contentHeight: CGFloat?

    @ViewBuilder var body: some View {
        if let maximumHeight {
            let shape = RoundedRectangle(cornerRadius: StudioPhoneCard.radius, style: .continuous)
            // Match short content, then hold the rounded frame still while tall content scrolls.
            scrollView
                .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                .frame(height: min(maximumHeight, contentHeight ?? maximumHeight))
                .background(StudioColor.surface.opacity(0.55), in: shape)
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(StudioColor.fieldBorder, lineWidth: 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        } else {
            scrollView
        }
    }

    private var scrollView: some View {
        ScrollViewReader { reader in
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, inset)
                    .padding(.bottom, maximumHeight == nil ? StudioSpace.x16 : StudioSpace.x12)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                        if maximumHeight != nil, height > 0 { contentHeight = height }
                    }
            }
            .scrollDismissesKeyboard(.immediately)
            .accessibilityIdentifier(identifier)
            .environment(\.phoneDryingScrollProxy, reader)
        }
    }
}

/// The approved phone sizes at Large, scaled using the matching system text style.
/// This modifier is used only by phone views; the iPad's typography stays unchanged.
private struct StudioPhoneFontModifier: ViewModifier {
    @ScaledMetric private var size: CGFloat
    let weight: Font.Weight

    init(size: CGFloat, relativeTo style: Font.TextStyle, weight: Font.Weight) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight))
    }
}

extension View {
    func studioPhoneFont(_ size: CGFloat, relativeTo style: Font.TextStyle = .body,
                         weight: Font.Weight = .regular) -> some View {
        modifier(StudioPhoneFontModifier(size: size, relativeTo: style, weight: weight))
    }
}

/// The words of a running print, as the drawings have them.
enum StudioPhoneJobFacts {
    /// "1 h 12 min", "38 min".
    static func timeLeft(_ minutes: Double?) -> String? {
        guard let parts = StudioBoardPresentation.timeParts(minutes) else { return nil }
        return parts.hours > 0 ? "\(parts.hours) h \(parts.minutes) min" : "\(parts.minutes) min"
    }

    /// "Layer 142 / 220".
    static func layer(_ snapshot: StudioPrinterSnapshot) -> String? {
        guard let layer = snapshot.currentLayer, layer > 0 else { return snapshot.totalLayers.flatMap { $0 > 0 ? "\($0) layers" : nil } }
        return "Layer \(layer)" + (snapshot.totalLayers.map { " / \($0)" } ?? "")
    }
}

/// A card with an always-visible heading and body.
struct StudioPhoneCard: View {
    static let radius: CGFloat = 17
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let section: StudioPhoneSection
    let title: String
    let content: AnyView

    init<Content: View>(section: StudioPhoneSection, title: String, @ViewBuilder content: () -> Content) {
        self.section = section
        self.title = title
        self.content = AnyView(content())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).studioPhoneFont(16, relativeTo: .headline, weight: .semibold)
                .foregroundStyle(StudioColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? StudioSpace.x12 : 0)
                .frame(minHeight: 40)
                .accessibilityValue("Open")
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("phone.section." + section.rawValue)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("phone.card." + section.rawValue)
    }
}

/// The camera's card: it follows both cameras (the printer's own and the Mac's) for its line.
private struct StudioPhoneCameraCard: View {
    @ObservedObject var companion: StudioCameraStore
    @ObservedObject var direct: StudioLANCameraPlayer
    let waiting: Bool
    let available: Bool
    let usesDirect: Bool
    let isAway: Bool
    let picture: AnyView

    private var state: StudioPhoneSummaries.Camera {
        let refreshing = usesDirect ? direct.capturingAwayStill : companion.capturingAwayStill
        if available && !(isAway && refreshing) {
            if usesDirect && StudioLANCameraRecoveryText.note(direct.recovery) != nil { return .waiting }
            if usesDirect ? direct.phase == .live : companion.phase == .live { return .live }
            if usesDirect ? direct.phase == .unavailable : companion.phase == .unavailable {
                return usesDirect && direct.message == StudioLANCameraFailureText.unsupportedVideo ? .unsupported : .failed
            }
            if usesDirect ? direct.phase == .connecting : companion.phase == .connecting { return .connecting }
        }
        if waiting { return .waiting }
        return available ? .off : .unavailable
    }

    var body: some View {
        let outline = RoundedRectangle(cornerRadius: StudioPhoneCard.radius, style: .continuous)
        picture
            .overlayPreferenceValue(StudioPhoneCameraHasSetupHeading.self) { hasHeading in
                if !hasHeading {
                    ZStack(alignment: .bottomLeading) {
                        Color.clear
                        Text("Camera")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.black.opacity(0.66), in: Capsule())
                            .padding(8)
                            .allowsHitTesting(false)
                            .accessibilityLabel("Camera")
                            .accessibilityValue("Open")
                            .accessibilityHint(StudioPhoneSummaries.camera(state).spoken)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("phone.section.camera")
                    }
                    .allowsHitTesting(false)
                }
            }
            .background(.black, in: outline)
            .clipShape(outline)
            .contentShape(outline)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("phone.card.camera")
    }
}

private enum StudioPhonePaper {
    static let background = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.092, green: 0.094, blue: 0.086, alpha: 1)
            : UIColor(red: 0.973, green: 0.965, blue: 0.945, alpha: 1)
    })
}

private struct StudioPhoneControlDeck: View {
    let report: StudioPrintControlReport
    let current: Bool
    let panel: (StudioPhoneSection) -> AnyView
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(StudioPhoneSection.jogStepKey) private var step = 10
    @AppStorage(StudioPhoneSection.storageKey(.temperatures) + ".deck") private var selection: String?

    private var selected: StudioPhoneSection {
        let tabs: [StudioPhoneSection] = [.temperatures, .fanLight, .move]
        let preferred = tabs.first { $0.rawValue == selection }
            ?? tabs.first { !StudioPhoneSection.isFolded($0) }
            ?? .temperatures
        return preferred == .move && report.motionLocked ? .temperatures : preferred
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Controls").studioPhoneFont(17, relativeTo: .headline, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                choice(.temperatures, "Temperatures", "thermometer.medium",
                       StudioPhoneSummaries.temperatures(report, isCurrent: current))
                choice(.fanLight, "Fans", "fanblades", StudioPhoneSummaries.fanLight(report))
                choice(.move, "Move", "arrow.up.and.down.and.arrow.left.and.right",
                       StudioPhoneSummaries.move(report, step: step))
            }
            panel(selected)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("phone.card." + selected.rawValue)
        }
        .padding(.top, StudioSpace.x12)
    }

    private func choice(_ section: StudioPhoneSection, _ title: String, _ icon: String,
                        _ summary: StudioPhoneSummary) -> some View {
        let locked = section == .move && report.motionLocked
        let open = selected == section
        return Button {
            selection = section.rawValue
        } label: {
            HStack(spacing: 5) {
                Image(systemName: locked ? "lock" : icon)
                    .font(.body.weight(.medium))
                Text(title).font(.subheadline.weight(.semibold))
                    .minimumScaleFactor(0.8)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            }
            .padding(.horizontal, 3)
            .frame(minHeight: StudioSize.minimumTarget + 1)
            .frame(maxWidth: .infinity)
            .foregroundStyle(open ? StudioColor.accentText : StudioColor.textSecondary)
            .background(open ? StudioColor.accentSurface : Color.clear,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(locked)
        .accessibilityLabel(title)
        .accessibilityValue(locked ? "After print" : open ? "Open" : summary.spoken)
        .accessibilityAddTraits(open ? .isSelected : [])
        .accessibilityIdentifier("phone.section." + section.rawValue)
    }
}

/// A print that is running: its name, where it is, the percentage, the bar, the time and the layer,
/// then Pause, Stop and print speed with their existing rules and confirmations.
private struct StudioPhoneJob: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .largeTitle) private var progressSize: CGFloat = 30
    @ScaledMetric(relativeTo: .body) private var percentSize: CGFloat = 15
    let title: String
    let state: String
    let detail: String
    let progress: Double?
    let isCurrent: Bool
    let paused: Bool
    let time: String?
    let finish: String?
    let layer: String?
    let image: UIImage?
    let controls: AnyView

    var body: some View {
        let fraction = min(1, max(0, (progress ?? 0) / 100))
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: StudioSpace.x12) {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit().frame(width: 48, height: 48)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(.title, design: .serif))
                        .foregroundStyle(StudioColor.textPrimary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("device.job.title")
                    Text(state).studioPhoneFont(14, relativeTo: .footnote, weight: .semibold)
                        .foregroundStyle(isCurrent ? StudioColor.textPrimary : StudioColor.textSecondary)
                        .accessibilityIdentifier("phone.job.status")
                    if !detail.isEmpty { Text(detail).studioPhoneFont(13.5, relativeTo: .footnote)
                        .foregroundStyle(StudioColor.textSecondary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("device.job.detail") }
                }
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: StudioSpace.x8)
                    progressValue
                }
            }
            if dynamicTypeSize.isAccessibilitySize { progressValue.padding(.top, StudioSpace.x8) }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(StudioColor.control)
                    Capsule().fill(paused ? StudioColor.warning : (isCurrent ? StudioColor.accent : StudioColor.textMuted))
                        .frame(width: max(fraction > 0 ? 6 : 0, geometry.size.width * fraction))
                        .animation(.easeOut(duration: 0.6), value: fraction)
                }
            }
            .frame(height: 4)
            .padding(.top, 14)
            .accessibilityHidden(true)
            let factsLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x4))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: StudioSpace.x8))
            factsLayout {
                Group {
                    if let time {
                        Text("\(Text(time).fontWeight(.semibold).foregroundColor(StudioColor.textPrimary))\(Text(paused ? "" : " left"))\(Text(finish.map { " · " + $0 } ?? ""))")
                    } else {
                        Text(" ")
                    }
                }
                .accessibilityIdentifier("device.job.remaining")
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: StudioSpace.x8) }
                Text(layer ?? "")
                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
                    .accessibilityIdentifier("device.job.layer")
            }
            .studioPhoneFont(13.5, relativeTo: .footnote).monospacedDigit().foregroundStyle(StudioColor.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 9)
            controls.padding(.top, 14)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.job.card")
    }

    private var progressValue: some View {
        Group {
            if let progress {
                Text("\(Text(StudioDevicePresentation.number(progress)).font(.system(size: progressSize, weight: .light)))\(Text("%").font(.system(size: percentSize)).foregroundColor(StudioColor.textSecondary))")
            } else {
                Text("–").font(.system(size: progressSize, weight: .light))
            }
        }
        .monospacedDigit().foregroundStyle(isCurrent ? StudioColor.textPrimary : StudioColor.textSecondary)
        .fixedSize()
        .contentTransition(.numericText())
        .animation(.easeOut(duration: 0.3), value: progress)
        .accessibilityLabel(isCurrent ? "Progress" : "Last reported progress")
        .accessibilityValue(progress.map { StudioDevicePresentation.number($0) + " percent" } ?? "Not reported")
        .accessibilityIdentifier("device.job.progress")
        .studioErased()
    }
}

/// Nothing is printing: what the printer is, the last print, and the way to print a file that is
/// already on it.
private struct StudioPhoneIdle: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    let line: String
    let lineIsHidden: Bool
    let ready: Bool
    let attention: Bool
    let openFiles: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: StudioSpace.x12) {
                Image(systemName: attention ? "exclamationmark" : ready ? "checkmark" : "pause")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(attention ? StudioColor.warning : ready ? StudioColor.success : StudioColor.textSecondary)
                    .frame(width: 44, height: 44)
                    .background((attention ? StudioColor.warning : ready ? StudioColor.success : StudioColor.textSecondary).opacity(0.16),
                                in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).studioPhoneFont(19, relativeTo: .headline, weight: .bold)
                        .foregroundStyle(StudioColor.textPrimary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("device.job.state")
                    Text(line).studioPhoneFont(13.5, relativeTo: .footnote)
                        .foregroundStyle(StudioColor.textSecondary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .opacity(lineIsHidden ? 0 : 1)
                        .accessibilityHidden(lineIsHidden)
                        .accessibilityIdentifier("device.job.idle")
                }
            }
            if let openFiles {
                Button(action: openFiles) {
                    Label("Choose a file", systemImage: "folder")
                        .studioPhoneFont(16, relativeTo: .body, weight: .semibold).foregroundStyle(StudioColor.onAccent)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, StudioSpace.x12)
                        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? StudioSpace.x12 : 0)
                        .frame(maxWidth: .infinity).frame(minHeight: 46)
                        .background(StudioColor.accentFill, in: Capsule()).contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the printer's files")
                .accessibilityIdentifier("device.idle.files")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.job.card")
    }
}
