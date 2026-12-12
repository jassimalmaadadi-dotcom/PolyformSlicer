import SwiftUI

// MARK: - Board layout

/// The Device screen as a board of live tiles (owner's pick, 13 Nov 2026, after three rounds of
/// whole-screen drawings): no tabs and no side panel. Every part of the printer is one tile that
/// keeps its place whatever the printer is doing: camera and print on top, temperature, air and
/// move in the middle, filament and hotends below. The controls inside the tiles are the stage's
/// own (the same rules, requests and identifiers); only the arrangement is new.
///
/// Wide windows at regular text sizes only. Smaller windows and large text keep the stage and
/// page layouts. Each tile's type ends at the tile (studioErased): a single type for the whole
/// board would be deep enough to overflow the iPad's main-thread stack (build 124.9).
extension StudioDeviceView {
    static var boardRequested: Bool { StudioDeviceLayoutPreference.usesBoard() }

    /// The board is drawn for a 13-inch iPad in landscape; it gives way below this size.
    static func boardFits(_ size: CGSize) -> Bool { size.width >= 1180 && size.height >= 800 }

    func stableBoardSize(_ current: CGSize) -> CGSize {
        // The floating keypad's native one-point input host can perturb the proposed
        // height. Keep the measured board for that focus change and follow real resizes.
        guard let held = boardTemperatureViewport, held.width == current.width,
              abs(held.height - current.height) <= 2 else { return current }
        return held
    }

    private static let boardGap: CGFloat = 16
    private static let boardInset: CGFloat = 24
    private static let boardRadius: CGFloat = 28

    func boardLayout(size: CGSize, tabs: [StudioUnderlineTabs<String>.Tab],
                     connection: StudioPrinterConnectionAction.Presentation, noticeCodes: [String]) -> some View {
        let gap = Self.boardGap
        let width = size.width - 2 * Self.boardInset
        let column = (width - 11 * gap) / 12
        func span(_ count: CGFloat) -> CGFloat { count * column + (count - 1) * gap }
        // Keep the jog pad, bed rail and step selectors within the tile's 24 pt insets.
        let moveWidth = max(span(3), 150 + 56 + 50 + 2 * StudioSpace.x8 + 48)
        let airWidth = width - span(4) - moveWidth - 2 * gap
        // Header, three rows and the gaps between them; the rows share the height 369 : 250 : 193.
        let rows = size.height - 4 - 48 - 3 * gap - 6
        let unit = rows / 812
        return VStack(spacing: gap) {
            boardHeader(connection: connection)
            if deviceTab != "Status" {
                boardPage(tabs: tabs, noticeCodes: noticeCodes)
            } else if let snapshot = device.displaySnapshot {
                HStack(spacing: gap) {
                    boardCameraTile.frame(width: span(6))
                    boardPrintTile(snapshot, noticeCodes: noticeCodes)
                }
                .frame(height: 369 * unit)
                HStack(spacing: gap) {
                    boardControlTile(.temperature, snapshot: snapshot, temperatureViewport: size).frame(width: span(4))
                    boardControlTile(.fans, snapshot: snapshot).frame(width: airWidth)
                    boardControlTile(.motion, snapshot: snapshot).frame(width: moveWidth)
                }
                .frame(height: 250 * unit)
                HStack(spacing: gap) {
                    boardFilamentTile(snapshot).frame(width: span(8))
                    boardHotendsTile(snapshot)
                }
                .frame(height: 193 * unit)
            } else {
                // No report yet (just opened, or reconnecting after a restart): the same tiles, empty.
                HStack(spacing: gap) {
                    boardCameraTile.frame(width: span(6))
                    boardWaitingPrintTile(connection)
                }
                .frame(height: 369 * unit)
                HStack(spacing: gap) {
                    boardEmptyTile("Temperature", identifier: "device.board.temperature", art: .temperature).frame(width: span(4))
                    boardEmptyTile("Air", identifier: "device.board.air", art: .air).frame(width: airWidth)
                    boardEmptyTile("Move", identifier: "device.board.move", art: .move).frame(width: moveWidth)
                }
                .frame(height: 250 * unit)
                HStack(spacing: gap) {
                    boardEmptyTile("Filament", identifier: "device.board.filament", art: .filament).frame(width: span(8))
                    boardEmptyTile("Hotends", identifier: "device.board.hotends", art: .hotends)
                }
                .frame(height: 193 * unit)
            }
        }
        .padding(.horizontal, Self.boardInset).padding(.top, 4).padding(.bottom, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.board")
        .studioErased()
    }

    // MARK: Before the first report

    /// A tile whose part of the printer has not been reported yet: its name, in its place, and a
    /// quiet picture of what will fill it (no numbers: nothing is known yet).
    private func boardEmptyTile(_ title: String, identifier: String, art: StudioBoardRestingArt.Kind) -> AnyView {
        StudioBoardTile {
            VStack(alignment: .leading, spacing: 0) {
                StudioBoardCaption(title)
                StudioBoardRestingArt(kind: art).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
            .accessibilityElement(children: .combine)
            .accessibilityValue("Waiting for the printer")
            .accessibilityIdentifier(identifier)
            .studioErased()
    }

    /// The print tile before the first report. Its large line says what the chip says (the same
    /// word, never the session's inner state), and a printer that is not answering gets the one
    /// way back beside it.
    private func boardWaitingPrintTile(_ connection: StudioPrinterConnectionAction.Presentation) -> AnyView {
        let waiting = connection.level == .connecting || connection.level == .connected
        let title = waiting ? "Connecting…" : connection.summary
        return StudioBoardTile(padding: EdgeInsets(top: 22, leading: 26, bottom: 22, trailing: 22)) {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 72, weight: .light)).foregroundStyle(StudioColor.textTertiary)
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityLabel(waiting ? "Waiting for the printer's first report." : title)
                    .accessibilityIdentifier("device.firstReport.waiting")
                Spacer(minLength: StudioSpace.x12)
                if !waiting {
                    Button {
                        if connection.level == .attention { device.showsConnection = true } else { reconnect() }
                    } label: {
                        HStack(spacing: StudioSpace.x8) {
                            StudioSymbol(connection.level == .attention ? "wifi.exclamationmark" : "arrow.clockwise", size: 16,
                                         color: StudioColor.textPrimary)
                            Text(connection.level == .attention ? "Connection" : "Reconnect")
                                .font(.system(size: 16, weight: .semibold)).foregroundStyle(StudioColor.textPrimary)
                        }
                        .padding(.horizontal, StudioSpace.x24).frame(height: 52)
                        .background(StudioColor.control, in: Capsule()).contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(connectingSavedPrinter)
                    .accessibilityIdentifier("device.board.reconnect")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.job.card")
        .studioErased()
    }

    // MARK: Header

    private func boardHeader(connection: StudioPrinterConnectionAction.Presentation) -> AnyView {
        HStack(spacing: StudioSpace.x12) {
            Button { showsPrinterDetails = true } label: {
                HStack(spacing: StudioSpace.x8) {
                    Text(printerName).font(.system(size: 30, weight: .bold)).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                    StudioSymbol("chevron.down", size: 14, color: StudioColor.textTertiary)
                }
                .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(printerName).accessibilityHint("Opens printer details")
            .accessibilityIdentifier("device.details.open")
            if !nothingSetUp { connectionStatus(connection).padding(.leading, StudioSpace.x4) }
            statusLine
            Spacer(minLength: StudioSpace.x8)
            boardLink("Files", symbol: "folder", identifier: "device.board.files") { deviceTab = "Storage" }
            boardLink("Calibration", symbol: "scope", identifier: "device.calibration.open") { showsCalibration = true }
            boardLink("Print options", symbol: "slider.horizontal.3", identifier: "device.printOptions.open") { showsPrintOptions = true }
            moreMenu
        }
        .frame(height: 48)
        .padding(.leading, StudioSpace.x4)
        .studioErased()
    }

    private func boardLink(_ title: String, symbol: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: StudioSpace.x8) {
                StudioSymbol(symbol, size: 15, color: StudioColor.textPrimary)
                Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
            }
            .padding(.horizontal, StudioSpace.x16).frame(height: 40)
            .background(StudioColor.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(StudioColor.panelBorder, lineWidth: 0.5))
            .frame(minHeight: StudioSize.minimumTarget).contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    // MARK: Pages behind the board (Files, Hotends, Firmware, Assistant)

    private func boardPage(tabs: [StudioUnderlineTabs<String>.Tab], noticeCodes: [String]) -> AnyView {
        VStack(spacing: 0) {
            HStack(spacing: StudioSpace.x12) {
                Button { deviceTab = "Status" } label: {
                    HStack(spacing: StudioSpace.x4) {
                        StudioSymbol("chevron.left", size: 14, color: StudioColor.textPrimary)
                        Text("Board").font(.system(size: 15, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
                    }
                    .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to the board")
                .accessibilityIdentifier("device.board.back")
                // "Board" is the way back, so the pages' own Status tab is left out here.
                pageTabs(tabs.filter { $0.value != "Status" })
                Spacer(minLength: 0)
            }
            .padding(.horizontal, StudioSpace.x20)
            // On the bottom edge, so the tabs' own baseline is the line under the row (not a second one above it).
            .frame(height: StudioSize.topBar, alignment: .bottom)
            Rectangle().fill(StudioColor.divider).frame(height: 0.5).accessibilityHidden(true)
            ScrollView {
                VStack(alignment: .leading, spacing: StudioSpace.gutter) {
                    page(sideBySide: true, monitorWidth: 0, emptyHeight: 0, noticeCodes: noticeCodes, chrome: false)
                }
                .padding(StudioSpace.gutter)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("device.workspace")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioColor.surface)
        .clipShape(RoundedRectangle(cornerRadius: Self.boardRadius, style: .continuous))
        .studioBoardDepth(radius: Self.boardRadius)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.board.page")
        .studioErased()
    }

    // MARK: Camera

    private var boardCameraTile: AnyView {
        camera(divider: false)
            .environment(\.studioCameraOwnTile, true)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(StudioColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: Self.boardRadius, style: .continuous))
            .studioBoardDepth(radius: Self.boardRadius)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("device.camera.hero")
            .studioErased()
    }

    // MARK: Controls (the stage's panel, one tile each)

    private func boardControlTile(_ tab: StudioDeviceControlsTab, snapshot: StudioPrinterSnapshot,
                                  temperatureViewport: CGSize? = nil) -> AnyView {
        StudioBoardTile { boardControl(tab, snapshot: snapshot, temperatureViewport: temperatureViewport) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("device.board." + (tab == .temperature ? "temperature" : tab == .fans ? "air" : "move"))
            .studioErased()
    }

    /// A report that is not current never offers a control; neither does a printer reached only
    /// through the Mac. The tile then shows what it knows, dimmed.
    @ViewBuilder private func boardControl(_ tab: StudioDeviceControlsTab, snapshot: StudioPrinterSnapshot,
                                           temperatureViewport: CGSize?) -> some View {
        if tab == .temperature {
            StudioPrintControlPanel(device: device, snapshot: snapshot, readOnly: !device.canSendControlCommands, divider: false,
                                    tab: .temperature, compactTemperatures: true, stage: true, board: true,
                                    boardTemperatureEditing: { editing in
                                        boardTemperatureViewport = editing ? temperatureViewport : nil
                                    })
        } else if tab == .fans, !Self.boardHasAir(snapshot) {
            VStack(alignment: .leading, spacing: StudioSpace.x8) {
                StudioBoardCaption("Air")
                Text("This printer reports no fans to set.").font(.system(size: 14)).foregroundStyle(StudioColor.textTertiary)
            }
        } else if !device.statusIsFresh || !device.canSendControlCommands {
            StudioPrintControlPanel(device: device, snapshot: snapshot, readOnly: true, displayOnly: true, divider: false,
                                    tab: tab, stage: true, board: true, fansPart: .air)
        } else {
            StudioPrintControlPanel(device: device, snapshot: snapshot, divider: false, tab: tab, stage: true, board: true, fansPart: .air)
        }
    }

    private static func boardHasAir(_ snapshot: StudioPrinterSnapshot) -> Bool {
        let report = StudioPrintControlReport(snapshot)
        return report.fdmMode && (!report.fans.isEmpty || report.airDuct != nil)
    }

    // MARK: Filament

    private func boardFilamentTile(_ snapshot: StudioPrinterSnapshot) -> AnyView {
        StudioBoardTile(padding: EdgeInsets(top: 20, leading: 24, bottom: 12, trailing: 24)) {
            StudioDeviceFilamentPanel(device: device, snapshot: snapshot, canSyncToProject: canSyncToProject && device.statusIsFresh,
                                      syncToProject: syncToProject, openSheet: { filamentSheet = $0 }, divider: false, stage: true, board: true)
                .disabled(!device.statusIsFresh)
        }
        .studioErased()
    }

    // MARK: Hotends

    private func boardHotendsTile(_ snapshot: StudioPrinterSnapshot) -> AnyView {
        let slots = StudioBoardPresentation.hotendSlots(snapshot)
        return StudioBoardTile(padding: EdgeInsets(top: 20, leading: 24, bottom: 20, trailing: 24)) {
            Button { deviceTab = "Hotends" } label: {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: StudioSpace.x8) {
                        StudioBoardCaption("Hotends")
                        Spacer(minLength: StudioSpace.x8)
                        if hotendRackNeedsReview {
                            Text("Needs review").font(.system(size: 13, weight: .medium)).foregroundStyle(StudioColor.warning).lineLimit(1)
                                .accessibilityIdentifier("device.hotends.review")
                        }
                        StudioSymbol("chevron.right", size: 11, color: StudioColor.textTertiary)
                    }
                    .frame(height: 20)
                    Spacer(minLength: StudioSpace.x8)
                    if slots.isEmpty {
                        Text("Not reported by this printer").font(.system(size: 14)).foregroundStyle(StudioColor.textTertiary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        HStack(spacing: 6) {
                            ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                                // A little air between the toolhead and the rack.
                                if index > 0, slots[index - 1].onToolhead, !slot.onToolhead { Color.clear.frame(width: 4) }
                                StudioBoardHotendSlot(slot: slot)
                            }
                            if slots.count < 4 { Spacer(minLength: 0) }
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!snapshot.nozzlesReported || device.snapshot == nil)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Hotends").accessibilityHint("Opens the hotends page")
            .accessibilityIdentifier("device.board.hotends")
        }
        .studioErased()
    }

    // MARK: The print

    private var boardError: String? {
        guard device.statusIsFresh, let snapshot = device.snapshot else { return nil }
        return StudioPrinterErrorPresentation(printError: snapshot.printError, dictionary: StudioHMSDictionary.forPrinter(
            serial: device.endpoint?.serial, model: snapshot.printerModel, product: snapshot.productName))?.message
    }

    /// One job on one printer, for the steps it was seen going through.
    private func boardJobKey(_ snapshot: StudioPrinterSnapshot) -> String {
        guard StudioDevicePresentation.isActiveJob(snapshot) else { return "" }
        return [snapshot.jobName, snapshot.gcodeFile, snapshot.reportTree["task_id"]?.scalarText,
                snapshot.reportTree["subtask_id"]?.scalarText].map { $0 ?? "" }.joined(separator: "|")
    }

    private func boardPrintTile(_ snapshot: StudioPrinterSnapshot, noticeCodes: [String]) -> AnyView {
        let active = StudioDevicePresentation.isActiveJob(snapshot) && !confirmedStoppedTask
        let job = boardJobKey(snapshot)
        let status = StudioBoardPresentation.status(snapshot, stopped: confirmedStoppedTask, error: boardError,
                                                    noticeCount: noticeCodes.count, rackNeedsReview: hotendRackNeedsReview,
                                                    remembered: boardSteps.job == job ? boardSteps.names : [], names: filamentNames)
        let names = StudioBoardPresentation.stepNames(snapshot)
        return StudioBoardTile(padding: EdgeInsets(top: 22, leading: 26, bottom: 22, trailing: 22)) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: StudioSpace.x16) {
                    Group {
                        if active { boardJobLead(snapshot, paused: status?.tone == .warning && StudioDevicePresentation.activityIsPause(snapshot)) }
                        else { boardIdleLead(snapshot) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    if let status {
                        StudioBoardStatusBlock(status: status, isCurrent: reportContext.isCurrent, plainState: reportContext.jobState(snapshot),
                                               headlineIdentifier: active ? "device.job.state" : "device.status.headline",
                                               action: status.hasAction ? { boardOpenProblem(noticeCodes) } : nil)
                            .frame(width: 286)
                            .popover(isPresented: $boardShowsProblem, arrowEdge: .trailing) {
                                ScrollView {
                                    StudioPrinterErrorBanner(device: device, filamentCardShown: true, assistantShown: false,
                                                             open: { boardShowsProblem = false; openFromBanner($0) })
                                        .padding(StudioSpace.x16)
                                }
                                .frame(width: 440).frame(maxHeight: 420)
                                .presentationCompactAdaptation(.popover)
                            }
                    }
                }
                .frame(maxHeight: .infinity)
                if active {
                    boardProgress(snapshot, warning: status?.tone == .warning)
                        .padding(.top, StudioSpace.x12)
                    HStack(alignment: .center, spacing: StudioSpace.x12) {
                        VStack(alignment: .leading, spacing: StudioSpace.x4) { jobControls(snapshot) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if device.canSendControlCommands, reportContext.isCurrent, StudioPrintControlReport(snapshot).isPrinting {
                            StudioPrintControlPanel(device: device, snapshot: snapshot, divider: false, tab: .fans, board: true,
                                                    speedMenuOnly: true)
                        }
                    }
                    .padding(.top, StudioSpace.x16)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.job.card")
        // The printer stops listing a job's steps once it prints; the board keeps the ones it saw.
        .onChange(of: names, initial: true) { _, names in
            if !names.isEmpty { boardSteps = (job, names) }
        }
        .onChange(of: job) { _, job in
            if boardSteps.job != job { boardSteps = ("", []) }
        }
        .studioErased()
    }

    private func boardOpenProblem(_ noticeCodes: [String]) {
        if boardError != nil { boardShowsProblem = true }
        else if !noticeCodes.isEmpty { deviceTab = "Assistant" }
        else if hotendRackNeedsReview { deviceTab = device.snapshot?.nozzlesReported == true ? "Hotends" : "Status" }
    }

    /// The print's name, where it is, and the time left as the large thin numerals.
    private func boardJobLead(_ snapshot: StudioPrinterSnapshot, paused: Bool) -> some View {
        let current = reportContext.isCurrent
        let time = StudioBoardPresentation.timeParts(snapshot.remainingMinutes)
        let finish = StudioDevicePresentation.finishTime(snapshot, reportedAt: device.lastStatusDate, isCurrent: current)
        let ink = current && !paused ? StudioColor.textPrimary : StudioColor.textTertiary
        return VStack(alignment: .leading, spacing: 0) {
            Text(StudioDevicePresentation.jobDisplayTitle(snapshot, isCurrent: current))
                .font(.system(size: 22, weight: .semibold)).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("device.job.title")
            Text(StudioBoardPresentation.layerLine(snapshot) ?? " ").font(.system(size: 15)).monospacedDigit()
                .foregroundStyle(StudioColor.textSecondary).lineLimit(1).padding(.top, 2)
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.3), value: snapshot.currentLayer)
                .accessibilityIdentifier("device.job.layer")
            Spacer(minLength: StudioSpace.x8)
            Group {
                if let time {
                    let digits = Font.system(size: 84, weight: .thin)
                    let units = Font.system(size: 30, weight: .light)
                    let minutes = Text("\(time.minutes)").font(digits)
                    let minuteUnit = Text("m").font(units).foregroundColor(StudioColor.textSecondary)
                    if time.hours > 0 {
                        let hours = Text("\(time.hours)").font(digits)
                        let hourUnit = Text("h ").font(units).foregroundColor(StudioColor.textSecondary)
                        Text("\(hours)\(hourUnit)\(minutes)\(minuteUnit)")
                    } else {
                        Text("\(minutes)\(minuteUnit)")
                    }
                } else {
                    Text("–").font(.system(size: 84, weight: .thin))
                }
            }
            .monospacedDigit().foregroundStyle(ink).lineLimit(1).minimumScaleFactor(0.7)
            // The minutes roll down; they do not blink from one number to the next.
            .contentTransition(.numericText(countsDown: true))
            .animation(.easeOut(duration: 0.35), value: snapshot.remainingMinutes)
            .accessibilityLabel("Time left")
            .accessibilityValue(reportContext.remainingTime(snapshot) ?? "Not reported")
            .accessibilityIdentifier("device.job.remaining")
            Text(paused ? "left once it resumes" : (["left", finish].compactMap { $0 }.joined(separator: " · ")))
                .font(.system(size: 15)).monospacedDigit().foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                .opacity(time == nil ? 0 : 1)
                .accessibilityIdentifier("device.job.finish")
            Spacer(minLength: 0)
        }
    }

    /// Nothing is printing: what the printer is, and the last print by name.
    @ViewBuilder private func boardIdleLead(_ snapshot: StudioPrinterSnapshot) -> some View {
        let idle = StudioDevicePresentation.idle(snapshot, isCurrent: reportContext.isCurrent, stopped: confirmedStoppedTask)
        VStack(alignment: .leading, spacing: 0) {
            Text(idle?.title ?? StudioDevicePresentation.idleHeading(snapshot, isCurrent: reportContext.isCurrent, stopped: confirmedStoppedTask))
                .font(.system(size: 72, weight: .light)).foregroundStyle(StudioColor.textPrimary)
                .lineLimit(1).minimumScaleFactor(0.5)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("device.job.state")
            Text(idle?.subtitle ?? " ").font(.system(size: 15)).foregroundStyle(StudioColor.textSecondary).lineLimit(1)
                .accessibilityIdentifier("device.job.idle")
            Spacer(minLength: StudioSpace.x12)
            if let last = idle?.lastPrint {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Last print").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(StudioColor.textSecondary)
                    Text(last.name).font(.system(size: 17, weight: .medium)).foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                    Text(last.result).font(.system(size: 14.5)).foregroundStyle(StudioColor.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("device.idle.lastPrint")
            }
            Button { deviceTab = "Storage" } label: {
                HStack(spacing: StudioSpace.x8) {
                    StudioSymbol("folder", size: 16, color: StudioColor.textPrimary)
                    Text("Files on the printer").font(.system(size: 16, weight: .semibold)).foregroundStyle(StudioColor.textPrimary)
                }
                .padding(.horizontal, StudioSpace.x24).frame(height: 52)
                .background(StudioColor.control, in: Capsule()).contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, StudioSpace.x16)
            .accessibilityHint("Opens the printer's files")
            .accessibilityIdentifier("device.idle.files")
        }
    }

    private func boardProgressTint(_ warning: Bool) -> Color {
        !reportContext.isCurrent ? StudioColor.textMuted : warning ? StudioColor.warning : StudioColor.accent
    }

    private func boardProgress(_ snapshot: StudioPrinterSnapshot, warning: Bool) -> some View {
        let progress = min(100, max(0, snapshot.progress ?? 0))
        return HStack(spacing: StudioSpace.x12) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(StudioColor.control)
                    // A little lighter where it began, full colour at its head: the bar reads as moving.
                    Capsule().fill(LinearGradient(colors: [boardProgressTint(warning).opacity(0.62), boardProgressTint(warning)],
                                                  startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(progress > 0 ? 8 : 0, geometry.size.width * progress / 100))
                        // The bar grows; it does not jump a step with each report.
                        .animation(.easeOut(duration: 0.6), value: progress)
                }
            }
            .frame(height: 8)
            .accessibilityHidden(true)
            Text(snapshot.progress.map { StudioDevicePresentation.number($0) + "%" } ?? "–")
                .font(.system(size: 15, weight: .semibold)).monospacedDigit().foregroundStyle(StudioColor.textPrimary)
                .frame(minWidth: 40, alignment: .trailing)
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.3), value: snapshot.progress)
                .accessibilityLabel(reportContext.progressTitle)
                .accessibilityValue(snapshot.progress.map { StudioDevicePresentation.number($0) + " percent" } ?? "Not reported")
                .accessibilityIdentifier("device.job.progress")
        }
    }
}

// MARK: - Pieces

/// One tile of the board: a rounded surface with its own margins.
struct StudioBoardTile<Content: View>: View {
    var padding = EdgeInsets(top: 20, leading: 24, bottom: 22, trailing: 24)
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .studioBoardDepth(radius: 28)
    }
}

/// How a board surface sits on the ground. In Light it floats: a close contact shadow and a wide
/// soft one, with only a whisper of an edge. In Dark shadows do not read, so the hairline edge
/// does the work. One place, so every tile, the camera and the pages behind the board match.
private struct StudioBoardDepth: ViewModifier {
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let dark = scheme == .dark
        content
            .overlay(shape.strokeBorder(StudioColor.panelBorder.opacity(dark || contrast == .increased ? 1 : 0.55), lineWidth: 0.5))
            .shadow(color: .black.opacity(dark ? 0 : 0.05), radius: 1.5, y: 1)
            .shadow(color: .black.opacity(dark ? 0.22 : 0.07), radius: 22, y: 10)
    }
}

extension View {
    func studioBoardDepth(radius: CGFloat) -> some View { modifier(StudioBoardDepth(radius: radius)) }
}

/// The block beside the hours: what the printer is doing now, the steps it reported (or what is
/// known about the print), and a problem when there is one. One size in every state.
struct StudioBoardStatusBlock: View {
    let status: StudioBoardPresentation.Status
    let isCurrent: Bool
    /// "Printing", "Paused"…: spoken with the headline, and what screen tests read.
    let plainState: String
    /// With nothing printing the tile's own title is the job state; the block then names itself.
    var headlineIdentifier = "device.job.state"
    let action: (() -> Void)?

    private var warning: Bool { status.tone == .warning }
    private var rowless: Bool { status.steps.isEmpty && status.facts.isEmpty }
    private var lead: Color { warning ? StudioColor.warning : (isCurrent ? StudioColor.accent : StudioColor.textMuted) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: StudioSpace.x8) {
                Circle().fill(lead).frame(width: 10, height: 10)
                    .background(Circle().fill(lead.opacity(0.22)).frame(width: 18, height: 18))
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
                Text(status.headline).font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(StudioColor.textPrimary).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityValue(plainState)
                    .accessibilityIdentifier(headlineIdentifier)
                Spacer(minLength: StudioSpace.x4)
                if let action {
                    Button(action: action) {
                        HStack(spacing: 2) {
                            Text("What to do").font(.system(size: 13.5, weight: .semibold))
                            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(StudioColor.textPrimary)
                        .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(height: 22)
                    .accessibilityIdentifier("device.status.action")
                }
            }
            .frame(height: 22)
            Text(status.detail ?? " ").font(.system(size: 13.5)).foregroundStyle(StudioColor.textSecondary)
                .lineLimit(1).padding(.leading, 26).frame(height: 22, alignment: .bottomLeading)
                .accessibilityIdentifier("device.job.activity")
            if !rowless {
            Rectangle().fill(StudioColor.divider).frame(height: 1).padding(.top, StudioSpace.x8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(status.steps.enumerated()), id: \.offset) { _, step in row(step) }
                ForEach(Array(status.facts.enumerated()), id: \.offset) { _, fact in
                    HStack(spacing: StudioSpace.x8) {
                        Text(fact.label).foregroundStyle(StudioColor.textSecondary)
                        Spacer(minLength: StudioSpace.x8)
                        Text(fact.value).fontWeight(.medium).foregroundStyle(StudioColor.textPrimary)
                            .contentTransition(.numericText())
                            .animation(.easeOut(duration: 0.3), value: fact.value)
                    }
                    .font(.system(size: 14)).monospacedDigit().lineLimit(1).frame(height: 24)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.top, StudioSpace.x8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("device.job.steps")
            Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 18).padding(.top, 15).padding(.bottom, rowless ? 15 : StudioSpace.x8)
        // With nothing printing the block is only its two lines; during a job it is the full column.
        .frame(maxHeight: rowless ? nil : .infinity, alignment: .top)
        .background(warning ? StudioColor.warning.opacity(0.13) : StudioColor.surfaceHeader,
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("device.status")
    }

    private func row(_ step: StudioBoardPresentation.Step) -> some View {
        HStack(spacing: StudioSpace.x8) {
            Group {
                switch step.status {
                case .done:
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(StudioColor.textTertiary)
                case .current:
                    if step.paused {
                        Image(systemName: "pause.fill").font(.system(size: 10)).foregroundStyle(StudioColor.warning)
                    } else {
                        Circle().fill(StudioColor.textPrimary).frame(width: 8, height: 8)
                    }
                case .upcoming:
                    Circle().strokeBorder(StudioColor.textTertiary, lineWidth: 1.5).frame(width: 8, height: 8)
                }
            }
            .frame(width: 18, height: 18)
            Text(step.name).font(.system(size: 14, weight: step.status == .current ? .semibold : .regular))
                .foregroundStyle(step.status == .current ? StudioColor.textPrimary
                                 : step.status == .done ? StudioColor.textSecondary : StudioColor.textTertiary)
                .lineLimit(1)
        }
        .frame(height: 22)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(step.name)
        .accessibilityValue(step.status == .done ? "Done" : step.status == .current ? (step.paused ? "Paused" : "In progress") : "Not started")
    }
}

/// One hotend as a rack slot: its place, a small drawing, its size and flow. The one on the
/// toolhead is dark.
struct StudioBoardHotendSlot: View {
    let slot: StudioBoardPresentation.HotendSlot

    var body: some View {
        let ink = slot.onToolhead ? StudioColor.surface : StudioColor.textPrimary
        let quiet = slot.onToolhead ? StudioColor.surface.opacity(0.65) : StudioColor.textSecondary
        VStack(spacing: 0) {
            Text(slot.label).font(.system(size: 12, weight: .semibold)).foregroundStyle(quiet)
            StudioBoardHotendShape().fill(slot.onToolhead ? StudioColor.surface : StudioColor.textTertiary)
                .frame(width: 20, height: 33).padding(.top, 6)
            Text(slot.size).font(.system(size: 14, weight: .semibold)).monospacedDigit().foregroundStyle(ink).padding(.top, 5)
            Text(slot.flow.isEmpty ? " " : slot.flow).font(.system(size: 11.5)).foregroundStyle(quiet)
        }
        .lineLimit(1)
        .padding(.vertical, StudioSpace.x8)
        .frame(maxWidth: 56, maxHeight: .infinity)
        // The hotend on the toolhead: a graphite block with a little light on its upper edge,
        // not a flat black slab.
        .background(slot.onToolhead
                        ? AnyShapeStyle(LinearGradient(colors: [StudioColor.textPrimary.opacity(0.82), StudioColor.textPrimary],
                                                       startPoint: .top, endPoint: .bottom))
                        : AnyShapeStyle(StudioColor.surfaceHeader),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(slot.spoken)
        .accessibilityIdentifier("device.hotend." + slot.label)
    }
}

/// Heat sink, heater block and nozzle, in a 24 x 40 box.
struct StudioBoardHotendShape: Shape {
    func path(in rect: CGRect) -> Path {
        let x = rect.width / 24, y = rect.height / 40
        func box(_ bx: CGFloat, _ by: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: rect.minX + bx * x, y: rect.minY + by * y, width: w * x, height: h * y), cornerRadius: r * x)
        }
        var path = box(7, 1.5, 10, 13, 2.8)
        path.addPath(box(10.4, 14, 3.2, 4, 0))
        path.addPath(box(3.5, 17, 17, 9.5, 2.8))
        var tip = Path()
        tip.move(to: CGPoint(x: rect.minX + 8.4 * x, y: rect.minY + 26.4 * y))
        tip.addLine(to: CGPoint(x: rect.minX + 15.6 * x, y: rect.minY + 26.4 * y))
        tip.addLine(to: CGPoint(x: rect.minX + 13.2 * x, y: rect.minY + 35.6 * y))
        tip.addLine(to: CGPoint(x: rect.minX + 10.8 * x, y: rect.minY + 35.6 * y))
        tip.closeSubpath()
        path.addPath(tip)
        return path
    }
}

/// The picture an empty board tile shows before the printer's first report: the shape of what
/// the tile holds, in the quietest ink, never a value. Decorative only.
struct StudioBoardRestingArt: View {
    enum Kind { case temperature, air, move, filament, hotends }
    let kind: Kind

    var body: some View {
        Group {
            switch kind {
            case .temperature: symbol("thermometer.medium")
            case .air: symbol("fan")
            case .move: symbol("dpad")
            case .filament:
                HStack(spacing: 22) {
                    ForEach(0..<4, id: \.self) { _ in ring.frame(width: 46, height: 46) }
                }
            case .hotends:
                HStack(spacing: 14) {
                    ForEach(0..<2, id: \.self) { _ in
                        VStack(spacing: 0) {
                            Capsule().fill(StudioColor.control.opacity(0.6)).frame(width: 24, height: 15)
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(StudioColor.textTertiary.opacity(0.3)).frame(width: 6, height: 20)
                        }
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 34, weight: .light))
            .foregroundStyle(StudioColor.textTertiary.opacity(0.55))
    }

    private var ring: some View {
        Circle().strokeBorder(StudioColor.fieldBorder, style: StrokeStyle(lineWidth: 1.5, dash: [3, 5]))
    }
}

