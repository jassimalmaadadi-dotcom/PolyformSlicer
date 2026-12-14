import SwiftUI
import UniformTypeIdentifiers

/// Opening Add printer starts nearby discovery. A configured Companion can also
/// supply its printer after pairing. Returning owners see their current connection
/// first, with the manual address, setup file and reset in printer details.
struct StudioConnectionPage: View {
    enum Tab: String, CaseIterable, Identifiable {
        case automatic = "Automatic", manual = "Manual"
        var id: String { rawValue }
    }

    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    @State private var tab: Tab
    @State private var confirmsReset = false
    @State private var resetting = false
    @State private var resetMessage: String?
    /// Bumped by a reset so both tabs start again from what is saved (nothing).
    @State private var resetCount = 0
    private let auditState: String?
    private let hasFirstSetupDismissal: Bool
    @Environment(\.studioPrinterFleet) private var fleet
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isPresented) private var isPresented
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var confirmsRemove = false
    /// Keep the selected setup path when returning from manual entry.
    @State private var way: StudioConnectionWay?
    /// A draft endpoint is assigned before the printer checks the code.
    /// Keep the same form through a rejection so the owner can correct it.
    @State private var addingPrinterID: UUID?
    /// A further printer: on this Wi-Fi only, entered by hand. Pairing with the
    /// Mac, the setup file and Reset connection belong to the first printer.
    private var further: StudioPrinterFleet.Member? {
        guard let fleet, let member = fleet.members.first(where: { $0.store === device }), !member.first else { return nil }
        return member
    }

    init(device: StudioDeviceStore, controller: StudioControllerStore, start: Tab? = nil, hasFirstSetupDismissal: Bool = false, startWithComputer: Bool = false) {
        self.device = device; self.controller = controller; auditState = nil
        self.hasFirstSetupDismissal = hasFirstSetupDismissal
        _tab = State(initialValue: start ?? .automatic)
        _way = State(initialValue: startWithComputer ? .homeAndAway : nil)
    }

    #if targetEnvironment(simulator)
    /// Presentation-only fixture ("remote-saved", "remote-recovery", "remote-pairing"):
    /// memory-only stores, nothing saved, no connection started.
    init(auditState: String, device: StudioDeviceStore, controller: StudioControllerStore) {
        self.device = device; self.controller = controller; self.auditState = auditState
        hasFirstSetupDismissal = false
        _tab = State(initialValue: .automatic)
    }
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: StudioSpace.x16) {
                if let further {
                    if device.endpoint == nil || addingPrinterID == further.id {
                        // A new printer: found on this Wi-Fi, then one code.
                        StudioConnectionAddPrinter(device: device, controller: controller,
                                                   isListed: { fleet?.holds(serial: $0, besides: further.id) == true })
                            .onAppear { addingPrinterID = further.id }
                            .onReceive(device.$phase) { phase in
                                // One read can deliver both subscription and interruption.
                                // Observe each phase even if SwiftUI renders only the last.
                                if [.awaitingStatus, .connected, .stale].contains(phase) { addingPrinterID = nil }
                            }
                    } else {
                        if let primary = fleet?.members.first, let companion = fleet?.firstController {
                            NavigationLink {
                                StudioConnectionPage(device: primary.store, controller: companion, startWithComputer: true)
                            } label: {
                                StudioNonLocalPairingLabel(title: companion.configuration == nil ? "Set up away access" : "Away from home",
                                    detail: primary.store.endpoint.map { "Manage Companion for " + $0.displayName + " and your other printers." }
                                        ?? "Manage Companion for your printers.")
                            }
                            .buttonStyle(StudioConnectionWideButton())
                            .accessibilityIdentifier("setup.pairMac")
                        }
                        StudioConnectionManual(device: device, controller: controller, openAutomatic: {}, further: true,
                                               isListed: { fleet?.holds(serial: $0, besides: further.id) == true })
                        Button("Remove this printer") {
                            if let reason = fleet?.removalBlock(for: further.id) { resetMessage = reason }
                            else { confirmsRemove = true }
                        }
                            .studioFont(.body).foregroundStyle(StudioColor.dangerText)
                            .frame(maxWidth: .infinity).frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                            .accessibilityIdentifier("connection.remove")
                    }
                } else {
                let simpleStart = device.endpoint == nil && controller.configuration == nil
                    && tab == .automatic && way == nil && auditState == nil
                if StudioPhoneLaunch.isPhone && device.endpoint == nil && !simpleStart && controller.configuration != nil { setupPicker }
                Group {
                    switch tab {
                    case .automatic:
                        StudioConnectionAutomatic(device: device, controller: controller, auditState: auditState,
                                                  way: $way, openManual: { tab = .manual }, continueAfterManual: way == .homeAndAway && device.endpoint != nil, hasFirstSetupDismissal: hasFirstSetupDismissal)
                    case .manual:
                        if device.endpoint != nil && !device.setupRecoveryRequired && !controller.setupRecoveryRequired {
                            Button {
                                way = .homeAndAway
                                tab = .automatic
                            } label: {
                                if controller.configuration == nil { StudioNonLocalPairingLabel() }
                                else { StudioNonLocalPairingLabel(title: "Away from home", detail: "Manage your computer connection.") }
                            }
                            .buttonStyle(StudioConnectionWideButton())
                            .accessibilityIdentifier("setup.pairMac")
                        }
                        StudioConnectionManual(device: device, controller: controller, openAutomatic: { tab = .automatic })
                    }
                }
                .id(resetCount)
                if simpleStart {
                    Button("Enter printer details manually") { tab = .manual }
                        .studioFont(.body).foregroundStyle(StudioColor.accentText)
                        .frame(minHeight: StudioSize.minimumTarget)
                        .accessibilityIdentifier("connection.manualFallback")
                }
                // Keep forgetting separate from Disconnect. Recovery must still be
                // possible if an incomplete setup prevents opening printer details.
                if (tab == .manual || device.endpoint == nil || device.setupRecoveryRequired || controller.setupRecoveryRequired),
                   StudioConnectionReset.isOffered(device: device, controller: controller) || auditState == "remote-saved" {
                    Button(resetting ? "Resetting…" : "Reset connection") { confirmsReset = true }
                        .studioFont(.body).foregroundStyle(StudioColor.dangerText)
                        .frame(maxWidth: .infinity).frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                        .accessibilityIdentifier("connection.reset")
                }
                }
            }
            .padding(.horizontal, StudioSpace.x32).padding(.top, StudioSpace.x8).padding(.bottom, StudioSpace.x24)
            .frame(maxWidth: 720).frame(maxWidth: .infinity)
            .modifier(StudioConnectionPhoneViewport())
            .disabled(resetting)
        }
        .accessibilityIdentifier("connection.scroll")
        .scrollDismissesKeyboard(.interactively)
        .background(StudioColor.window)
        .studioNotice(resetMessage, tone: .failure, identifier: "connection.reset.message") { resetMessage = nil }
        // The page's own thin bar: a message never moves the page.
        .studioNoticeBar(presented: StudioPhoneLaunch.isPhone ? isPresented : true)
        .navigationTitle("Connection").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Reset connection?", isPresented: $confirmsReset, titleVisibility: .visible) {
            Button("Reset connection", role: .destructive) { reset() }
        } message: {
            Text("This " + StudioDeviceWord.name + " forgets the printer and your computer, and you set it up again. Projects and print history stay.")
        }
        .confirmationDialog("Remove this printer?", isPresented: $confirmsRemove, titleVisibility: .visible) {
            Button("Remove printer", role: .destructive) {
                guard let fleet, let further else { return }
                guard fleet.recoveryPrinter != nil else {
                    resetMessage = "Print history is unavailable. Reopen Slicer and try again."
                    return
                }
                guard fleet.remove(further.id) else {
                    resetMessage = fleet.removalBlock(for: further.id) ?? device.message ?? "Couldn’t remove this printer. Check your saved printer list."
                    return
                }
                dismiss()
            }
        } message: {
            Text("This " + StudioDeviceWord.name + " forgets this printer and its access code. Your other printers, projects and print history stay.")
        }
    }

    @ViewBuilder private var setupPicker: some View {
        if StudioPhoneLaunch.isPhone && dynamicTypeSize.isAccessibilitySize {
            Picker("Setup", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu).labelsHidden().font(.body)
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget, alignment: .leading)
            .accessibilityIdentifier("connection.tab")
        } else {
            Picker("Setup", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).frame(maxWidth: 340).frame(maxWidth: .infinity)
            .accessibilityIdentifier("connection.tab")
        }
    }

    private func reset() {
        guard !resetting, !StudioConnectionSetup.isUITestSession else { return }
        resetting = true
        resetMessage = nil
        Task {
            defer { resetting = false }
            do {
                try await StudioConnectionReset.performAfterClosingCamera(device: device, controller: controller)
                tab = .automatic; way = nil; resetCount += 1
            } catch StudioSetupError.busy {
                resetMessage = StudioConnectionReset.busyMessage(device: device, controller: controller)
            } catch StudioSetupError.recoveryUnreadable {
                resetMessage = StudioSetupError.recoveryUnreadable.localizedDescription
            } catch let failure as StudioConnectionReset.Failure {
                resetMessage = failure.localizedDescription
            } catch {
                resetMessage = "Couldn’t finish resetting this connection. Reopen Connection and try again."
            }
        }
    }
}

private struct StudioNonLocalPairingLabel: View {
    var title = "Set up away access"
    var detail = "Optional. Pair Companion here, then keep your Mac or Windows PC running on the printer’s network."

    var body: some View {
        HStack(spacing: StudioSpace.x12) {
            Image(systemName: "desktopcomputer").accessibilityHidden(true)
            VStack(alignment: .leading, spacing: StudioSpace.x4) {
                Text(title).font(.headline)
                Text(detail).font(.footnote).fontWeight(.regular)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: StudioSpace.x8)
            Image(systemName: "chevron.right").font(.footnote).accessibilityHidden(true)
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, StudioSpace.x16)
        .padding(.vertical, StudioSpace.x8)
    }
}

/// Includes the page's existing padding in the phone's actual scroll viewport.
/// A diagram's intrinsic width must not widen the heading or the whole page.
private struct StudioConnectionPhoneViewport: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if StudioPhoneLaunch.isPhone { content.containerRelativeFrame(.horizontal) }
        else { content }
    }
}

/// The Connection page in a sheet of its own: Device, first setup and the camera's setup.
struct StudioConnectionSheet: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    var start: StudioConnectionPage.Tab? = nil
    @Environment(\.dismiss) private var dismiss
    /// Decided when the sheet opens: a first setup can be left for later.
    @State private var firstSetup: Bool

    init(device: StudioDeviceStore, controller: StudioControllerStore, start: StudioConnectionPage.Tab? = nil) {
        self.device = device; self.controller = controller; self.start = start
        _firstSetup = State(initialValue: device.endpoint == nil)
    }

    var body: some View {
        NavigationStack {
            StudioConnectionPage(device: device, controller: controller, start: start, hasFirstSetupDismissal: firstSetup)
                .toolbar {
                    ToolbarItem(placement: firstSetup ? .cancellationAction : .confirmationAction) {
                        Button(firstSetup && !device.savedAccessCodeAvailable ? "Not now" : "Done") { dismiss() }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier(firstSetup ? "setup.close" : "connection.page.done")
                    }
                }
        }
        .frame(idealWidth: 720, idealHeight: 760)
        .presentationSizing(.form.fitted(horizontal: true, vertical: true))
        .presentationBackground(StudioColor.window)
        .tint(StudioPalette.accentForeground)
    }
}

/// Adding another printer, as few steps as it can be (owner, 13 Nov 2026: "so easy
/// my mom can do it"): Studio finds the printers on this Wi-Fi, you tap yours and
/// type the code its screen shows. The three details by hand stay one tap away.
struct StudioConnectionAddPrinter: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    let isListed: (String) -> Bool
    @StateObject private var finder = StudioPrinterFinder()
    @State private var chosen: StudioPrinterFinder.Found?
    @State private var accessCode = ""
    @State private var byHand = false
    @State private var attempted = false
    @State private var message: String?
    @FocusState private var codeFocused: Bool

    private var printers: [StudioPrinterFinder.Found] { finder.found.filter { !isListed($0.serial) } }
    private var codeReady: Bool { accessCode.trimmingCharacters(in: .whitespaces).count == 8 }

    var body: some View {
        if byHand {
            StudioConnectionManual(device: device, controller: controller, openAutomatic: {}, further: true, adding: true, isListed: isListed)
            Button("Find printers on this Wi-Fi") { byHand = false; finder.start() }
                .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                .frame(maxWidth: .infinity).frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                .accessibilityIdentifier("printers.add.find")
                .disabled(device.isBusy)
        } else {
            found
        }
    }

    private var found: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            StudioConnectionHeading(title: "Add a printer",
                                    detail: "Tap your printer, then type the code shown on its screen.")
            StudioConnectionCard {
                ForEach(Array(printers.enumerated()), id: \.element.id) { index, printer in
                    if index > 0 { StudioConnectionDivider() }
                    row(printer)
                }
                searchState
            }
            .disabled(device.isBusy)
            if chosen != nil { codeEntry.disabled(device.isBusy) }
            if device.isBusy {
                StudioCancelPrinterAddition(device: device, cancelled: clearAttempt)
            } else {
                Button("Enter the details by hand") { clearAttempt(); finder.stop(); byHand = true }
                    .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    .frame(maxWidth: .infinity).frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                    .accessibilityIdentifier("printers.add.byHand")
            }
        }
        .studioNotice(notice, tone: .failure, identifier: "printers.add.message", action: noticeAction,
                      dismiss: message != nil ? { message = nil } : nil)
        .onAppear { finder.start() }
        .onDisappear { finder.stop(); accessCode = "" }
        // One printer found: it is the one.
        .onChange(of: printers) { _, list in
            if chosen == nil, !finder.searching, list.count == 1 { choose(list[0]) }
            if let chosen, !list.contains(chosen) { self.chosen = nil; accessCode = ""; clearAttempt() }
        }
        .onChange(of: finder.searching) { _, searching in
            if !searching, chosen == nil, printers.count == 1 { choose(printers[0]) }
        }
    }

    private var notice: String? { message ?? (attempted ? device.message : nil) }
    private var noticeAction: StudioNoticeHost.Action? {
        guard let notice, StudioLocalNetworkSettings.isPermissionMessage(notice) else { return nil }
        return .init(title: "Open Settings", identifier: "printers.add.openSettings") { StudioLocalNetworkSettings.open() }
    }

    private func row(_ printer: StudioPrinterFinder.Found) -> some View {
        let ending = String(printer.serial.suffix(4))
        let picked = chosen == printer
        return Button { choose(printer) } label: {
            HStack(spacing: 14) {
                Image(systemName: "printer").font(.system(size: 20)).foregroundStyle(StudioColor.textSecondary)
                    .frame(width: 28).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Bambu printer").font(.system(.body, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
                    Text("Serial number ends in " + ending).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
                Spacer(minLength: StudioSpace.x8)
                if picked {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(StudioColor.accentText)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 18).frame(minHeight: 62).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Bambu printer, serial number ends in " + ending)
        .accessibilityAddTraits(picked ? .isSelected : [])
        .accessibilityIdentifier("printers.add.found." + ending)
    }

    @ViewBuilder private var searchState: some View {
        if finder.searching {
            if !printers.isEmpty { StudioConnectionDivider() }
            HStack(spacing: 12) {
                StudioPrinterSearchSymbol(found: !printers.isEmpty)
                Text("Looking for printers on this Wi-Fi…").studioFont(.body).foregroundStyle(StudioColor.textSecondary)
            }
            .padding(.horizontal, 18).frame(minHeight: 62)
            .accessibilityElement(children: .combine).accessibilityIdentifier("printers.add.searching")
        } else if printers.isEmpty {
            StudioPrinterFinderEmpty(finder: finder, identifier: "printers.add")
        }
    }

    private var codeEntry: some View {
        StudioPrinterCodeEntry(code: $accessCode, focused: $codeFocused, busy: device.isBusy,
                               actionTitle: "Add printer", identifier: "printers.add", submit: connect)
            .onChange(of: accessCode) { _, _ in if !device.isBusy { clearAttempt() } }
    }

    private func clearAttempt() { attempted = false; message = nil }

    private func choose(_ printer: StudioPrinterFinder.Found) {
        if chosen != printer { accessCode = "" }
        chosen = printer; clearAttempt()
        codeFocused = true
    }

    private func connect() {
        guard !device.isBusy, codeReady, let chosen else { return }
        message = StudioConnectionSetup.submitPrinter(device: device, controller: controller, name: "",
            host: chosen.host, serial: chosen.serial, accessCode: accessCode.trimmingCharacters(in: .whitespaces), isListed: isListed)
        attempted = message == nil
        if attempted { codeFocused = false }
    }
}

/// Keep this action usable while the code, target and submit controls are locked.
private struct StudioCancelPrinterAddition: View {
    let device: StudioDeviceStore
    let cancelled: () -> Void

    var body: some View {
        Button("Cancel connection") {
            if StudioConnectionSetup.cancelPrinterDraft(device: device) { cancelled() }
        }
        .buttonStyle(StudioConnectionWideButton())
        .accessibilityHint("Stop trying to add this printer so you can check the details and try again.")
        .accessibilityIdentifier("printers.add.cancel")
    }
}

/// What the printer search says when it found nothing: no Wi-Fi, iOS keeping Studio off
/// the local network (with the way to Settings), or simply no printer. Studio looks again by
/// itself when it comes back from Settings.
private struct StudioPrinterFinderEmpty: View {
    @ObservedObject var finder: StudioPrinterFinder
    let identifier: String
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(finder.unavailable ? "Connect this " + StudioDeviceWord.name + " to your Wi-Fi first."
                 : finder.blocked ? "Polyform Slicer needs to see your Wi-Fi." : "No new printer found.")
                .font(.system(.body, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
            Text(finder.blocked ? "In Settings, turn on Local Network for Polyform Slicer. Polyform Slicer looks again when you come back."
                 : finder.unavailable ? "Join the printer’s local network, then look again."
                 : "Check that the printer is awake. Guest Wi-Fi can isolate devices. Automatic discovery checks nearby addresses only. Use Manual with the IP address on the printer if it’s missing here.")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .accessibilityElement(children: .combine).accessibilityIdentifier(identifier + ".none")
        .onChange(of: scenePhase) { _, phase in
            // Back from Settings (Device may have read the Settings mark first): look again.
            if phase == .active, finder.blocked { finder.start() }
        }
        Rectangle().fill(StudioColor.divider).frame(height: 0.5)
        if finder.blocked {
            Button("Open Settings") { StudioLocalNetworkSettings.open() }
                .font(.system(.body, weight: .medium)).foregroundStyle(StudioColor.accentText)
                .padding(.horizontal, 18).frame(minHeight: 52)
                .accessibilityIdentifier(identifier + ".openSettings")
        } else {
            Button("Look again") { finder.start() }
                .font(.system(.body, weight: .medium)).foregroundStyle(StudioColor.accentText)
                .padding(.horizontal, 18).frame(minHeight: 52)
                .accessibilityIdentifier(identifier + ".again")
        }
    }
}

// MARK: Local setup and optional Companion access

/// How the iPad reaches the printer: straight over the home Wi-Fi, or also through the Mac at
/// home when away. Both use the same direct line at home (one route, owner's rule 11 Nov 2026).
enum StudioConnectionWay: String, CaseIterable, Identifiable {
    case home, homeAndAway
    var id: String { rawValue }
    var needs: String {
        self == .home ? "8-character access code from the printer"
            : "6-digit code from Companion. A new Companion needs your printer’s code first."
    }
}

/// The picture in a box: the iPad, the printer and (for away) the Mac, joined by the line between them.
/// Small separate views (not one nested builder) keep the compiler's work small.
private struct StudioConnectionWayDiagram: View {
    let way: StudioConnectionWay
    var body: some View {
        Group {
            if way == .home { StudioWayHomeOnly() } else { StudioWayHomeAndAway() }
        }
        .accessibilityHidden(true)
    }
}

private struct StudioWayHomeOnly: View {
    var body: some View {
        StudioWayHomeBox(first: StudioPhoneLaunch.isPhone ? "iphone" : "ipad.landscape", firstName: StudioDeviceWord.name).padding(.horizontal, 18)
    }
}

private struct StudioWayHomeAndAway: View {
    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 6) {
                StudioWayNode(symbol: StudioPhoneLaunch.isPhone ? "iphone" : "ipad.landscape", name: StudioDeviceWord.name)
                Text("Away").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
            }
            .padding(.leading, 14)
            StudioWayLink(symbol: "globe", dashed: true)
            StudioWayHomeBox(first: "desktopcomputer", firstName: "Computer").padding(.trailing, 14)
        }
    }
}

/// The home: a soft box with the first device, the Wi-Fi line and the printer.
private struct StudioWayHomeBox: View {
    let first: String, firstName: String
    var body: some View {
        HStack(spacing: 0) {
            StudioWayNode(symbol: first, name: firstName)
            StudioWayLink(symbol: "wifi", dashed: false)
            StudioWayNode(symbol: "printer.fill", name: "Printer")
        }
        .padding(.horizontal, 10).padding(.top, 22).padding(.bottom, 10)
        .overlay(alignment: .topLeading) {
            Label("Same network", systemImage: "wifi").studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
                .padding(.leading, 10).padding(.top, 4)
        }
        .background(StudioColor.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 0.5))
    }
}

private struct StudioWayNode: View {
    let symbol: String, name: String
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 20, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
                .frame(width: 46, height: 46).background(StudioColor.raised, in: Circle())
            Text(name).studioFont(.caption).foregroundStyle(StudioColor.textSecondary)
        }
        .fixedSize()
    }
}

private struct StudioWayLink: View {
    let symbol: String, dashed: Bool
    var body: some View {
        ZStack {
            StudioWayLine().stroke(StudioColor.accentText.opacity(0.75),
                                   style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: dashed ? [4, 5] : []))
                .frame(height: 2)
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(StudioColor.accentText)
                .frame(width: 24, height: 24).background(StudioColor.surface, in: Circle())
                .overlay(Circle().strokeBorder(StudioColor.accentText.opacity(0.5), lineWidth: 1))
        }
        .frame(minWidth: 34, maxWidth: .infinity).padding(.bottom, 22)
    }
}

private struct StudioWayLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path(); path.move(to: CGPoint(x: rect.minX, y: rect.midY)); path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)); return path
    }
}

// MARK: Shared pieces

/// Where the printer keeps what setup needs, as Bambu's own guide names it for each
/// family (wiki "How to enable LAN Mode": H, X and P2S under Settings › LAN Only,
/// P1 under Settings › WLAN, A on the third Settings page).
enum StudioPrinterSetupHelp {
    static let location = "Open LAN Only in the printer’s Settings. On P1, look under WLAN. On A1 and A1 mini, check the third Settings page."
    static let mode = "LAN Only disconnects Bambu cloud services. Enable Developer Mode if your firmware requires it for local control."
    static let findCode = "\(location) \(mode) Use the eight-character access code on the printer."
    static let findDetails = "\(location) \(mode) Read the printer’s IP address and eight-character access code there."
}

/// The steps both tabs take on the stores. They change nothing by themselves
/// that the earlier pages did not: the same transaction saves, the same check reconnects.
@MainActor enum StudioConnectionSetup {
    /// UI tests use synthetic stores and never touch the production Keychain or network.
    static var isUITestSession: Bool { ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] != nil }

    /// Cancel only the draft's transport and its backoff timer. A delayed
    /// tap after subscription must not disconnect an accepted printer.
    static func cancelPrinterDraft(device: StudioDeviceStore) -> Bool {
        // An accepted printer may already be reconnecting. Disconnecting it
        // would turn off automatic reconnect in the saved roster.
        guard [.connecting, .authenticating, .reconnecting].contains(device.phase),
              (try? device.savedFleetEndpoint() == nil) == true else { return false }
        device.disconnect()
        return true
    }

    /// Return the immediate refusal to the form. A nil result means the
    /// connection started, not that the printer has accepted the code.
    static func submitPrinter(device: StudioDeviceStore, controller: StudioControllerStore, name: String,
                              host: String, serial: String, accessCode: String, isListed: (String) -> Bool) -> String? {
        guard !isListed(serial) else { return "That printer is already in your list." }
        guard StudioPrinterConnectionAction.connectEditedPrinter(device: device, controller: controller, name: name,
            host: host, serial: serial, accessCode: accessCode, remember: true) else {
            return device.message ?? "Couldn’t connect. Check the printer’s LAN settings and try again."
        }
        return nil
    }

    /// Opening the check may ask existing sessions for reports. Never start
    /// a session, replay an operation, or undo an owner's manual disconnect.
    static func refreshReports(device: StudioDeviceStore, controller: StudioControllerStore) async {
        guard !Task.isCancelled, !device.setupRecoveryRequired, !controller.setupRecoveryRequired,
              controller.printerIdentityMatchesMonitoring != false else { return }
        if device.phase == .connected || device.phase == .stale {
            device.refreshInventoryForSync()
        }
        if controller.phase == .connected {
            _ = await controller.refreshPrintStatus()
        }
    }

    /// Only offer a draft for the exact printer that was selected when search
    /// began. A serial suffix is a display aid, never an identity check.
    static func recoveredHost(for target: StudioPrinterEndpoint, current: StudioPrinterEndpoint?,
                              found: [StudioPrinterFinder.Found]) -> String? {
        let matches = found.filter { $0.serial == target.serial }
        guard current == target, matches.count == 1, let host = matches.first?.host,
              StudioLANConnection.isLocalAddress(host) else { return nil }
        return host
    }

    /// Reconnects what is saved. The words to show afterwards, if any.
    static func check(device: StudioDeviceStore, controller: StudioControllerStore, userInitiated: Bool) async -> String? {
        do {
            switch try await StudioConnectionSettingsActions.check(device: device, controller: controller, userInitiated: userInitiated) {
            case .started: return nil
            case .needsPrinterSetup: return "Add your printer’s details to finish setup."
            case .needsAttention:
                return device.message ?? controller.message ??
                    "Polyform Slicer couldn’t reach your computer. Make sure Polyform Slicer Companion is running."
            }
        } catch { return error.localizedDescription }
    }
}

/// The six digits of a pairing code, whatever keyboard or script they come from.
enum StudioPairingCodeEntry {
    static func normalized(_ text: String) -> String {
        String(text.compactMap { character -> String? in
            guard character.isNumber, let digit = character.wholeNumberValue, (0...9).contains(digit) else { return nil }
            return String(digit)
        }.joined().prefix(6))
    }
    static func isComplete(_ code: String) -> Bool { code.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) } }

    static func keyboardDigits(_ text: String) -> String? {
        let digits = text.filter { !$0.isWhitespace }
        guard digits.count <= 6, digits.allSatisfy({ $0.isNumber && (0...9).contains($0.wholeNumberValue ?? -1) }) else { return nil }
        return normalized(digits)
    }
}

/// Read-only evidence. A saved pairing, an idle tunnel, or a computer heartbeat
/// cannot attest to a printer report over an away route.
struct StudioConnectionEvidence: Equatable {
    let direct: String
    let companion: String
    let away: String

    init(livePrinterRoute: StudioActiveRoute?, companionReachable: Bool, matchingReport: Bool,
         companionRemote: Bool, paired: Bool, needsPairing: Bool, mismatched: Bool) {
        direct = livePrinterRoute == .home && !mismatched ? "Live printer report" : "No current report"
        if mismatched || needsPairing {
            companion = mismatched ? "Different printer" : "Pairing needs attention"
            away = "Not verified"
            return
        }
        let viaComputer = livePrinterRoute?.isRemote == true
        let viaController = companionReachable && matchingReport
        if viaComputer || viaController {
            companion = "Live printer report"
        } else if companionReachable {
            companion = "Reachable, waiting for printer"
        } else {
            companion = paired ? "Paired, no current report" : "Not paired"
        }
        if livePrinterRoute == .macRelay {
            away = "Live via Companion relay"
        } else if viaComputer || (viaController && companionRemote) {
            away = "Live via Companion"
        } else {
            away = paired ? "Not verified on this connection" : "Not set up"
        }
    }
}

enum StudioConnectionPresentation {
    /// The one status of a finished setup: connected or not, the same words the Device
    /// screen uses, whatever the route. A setup that was not fully saved is not connected.
    static func headline(blocked: Bool, connection: StudioPrinterConnectionAction.Presentation) -> (title: String, good: Bool) {
        blocked ? ("Not connected", false) : (connection.summary, connection.level == .connected)
    }
    /// What is wrong, in one plain sentence. This page is where the yellow status on the Device
    /// screen leads, so it is the one place that says it. Nil when nothing needs saying.
    static func reason(blocked: Bool, connection: StudioPrinterConnectionAction.Presentation,
                       printerMessage: String?, macMessage: String?, pairAgain: Bool = false) -> String? {
        guard !blocked else { return nil }      // The unfinished setup says its own piece.
        // The Mac needs this iPad to pair again (relay 410, refused token): one plain line (I-6).
        if pairAgain { return StudioMacPairingWords.pairAgain }
        switch connection.level {
        case .connected, .connecting: return nil
        case .attention:
            if connection.mismatched { return StudioMacPairingWords.otherPrinter }
            if connection.detail == .companion {
                return printerMessage ?? "Printer monitoring stopped. Tap Connect to retry it."
            }
            return printerMessage ?? macMessage ?? "Polyform Slicer lost its line to the printer. Tap Connect to try again."
        case .disconnected: return printerMessage ?? macMessage
        }
    }
    /// Pairing with the same Mac also finishes a setup that was not fully saved.
    /// A recovery record that cannot be read needs support, not another pairing.
    static func canPair(needsSupport: Bool) -> Bool { !needsSupport }
    /// The steps show until a setup is saved; after that the page shows its one status.
    static func showsPairingSteps(hasRoute: Bool, needsSupport: Bool) -> Bool {
        canPair(needsSupport: needsSupport) && !hasRoute
    }
}

private struct StudioConnectionCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 0.5))
    }
}

private struct StudioConnectionDivider: View {
    var body: some View { Rectangle().fill(StudioColor.divider).frame(height: 0.5) }
}

/// Keep the submission action within reach when the software keyboard is open.
/// Changing focus never submits a code or replaces an existing pairing.
private struct StudioPrinterCodeEntry: View {
    @Binding var code: String
    @FocusState.Binding var focused: Bool
    let busy: Bool
    let actionTitle: String
    let identifier: String
    let submit: () -> Void
    @ScaledMetric(relativeTo: .body) private var codeCharacterWidth: CGFloat = 11
    @State private var rowWidth: CGFloat = 0
    private var count: Int { code.trimmingCharacters(in: .whitespaces).count }

    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x8) {
            HStack {
                Text("Printer access code").font(.headline).foregroundStyle(StudioColor.textPrimary)
                Spacer(minLength: 4)
                Text("\(count) / 8").monospacedDigit().font(.footnote)
                    .foregroundStyle(count > 8 ? StudioColor.dangerText : StudioColor.textSecondary)
                    .accessibilityLabel("\(count) of 8 characters entered")
                    .accessibilityIdentifier(identifier + ".count")
            }
            // The keyboard scrolls the focused field into view. Keep its
            // single action on that row whenever all eight characters and
            // the button fit, including on iPad at accessibility sizes.
            let inline = rowWidth >= codeCharacterWidth * CGFloat(8 + actionTitle.count) + 24 + 28 + 10
            let layout = inline
                ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 8))
            layout {
                TextField("8 characters", text: $code)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.asciiCapable)
                    .font(.system(.body, design: .monospaced))
                    .focused($focused).submitLabel(.go).onSubmit(submit)
                    .padding(.horizontal, 12).frame(minHeight: 50)
                    .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: 13))
                    .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(
                        focused ? StudioColor.accentIcon : StudioColor.panelBorder, lineWidth: focused ? 2 : 1))
                    .accessibilityLabel("8-character printer access code").accessibilityIdentifier(identifier + ".code")
                Button(action: submit) {
                    HStack(spacing: 6) {
                        if busy { ProgressView() }
                        Text(busy ? "Connecting…" : actionTitle).fixedSize(horizontal: false, vertical: true)
                    }.padding(.horizontal, 14)
                }
                .buttonStyle(StudioConnectionWideButton(primary: true))
                .fixedSize(horizontal: inline && !busy, vertical: true)
                .disabled(busy || count != 8)
                .keyboardShortcut(.defaultAction).accessibilityIdentifier(identifier + ".connect")
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
            if count > 8 || count == 6 {
                Text(count > 8 ? "Use exactly 8 characters from the printer." : "Use the printer’s 8 characters here. The 6-digit code is for Companion.")
                    .font(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(identifier + ".lengthHint")
            }
            Text(StudioPrinterSetupHelp.findCode)
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier + ".help")
        }
    }
}

private struct StudioConnectionHeading: View {
    let title: String, detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(.title2, weight: .semibold)).foregroundStyle(StudioColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(detail).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct StudioConnectionWideButton: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(.body, weight: primary ? .semibold : .medium))
            .foregroundStyle(!enabled ? StudioColor.textDisabled : primary ? StudioColor.onAccent : StudioColor.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(!enabled ? StudioColor.control : primary
                        ? (configuration.isPressed ? StudioColor.accentFillPressed : StudioColor.accentFill)
                        : (configuration.isPressed ? StudioColor.control : StudioColor.raised),
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
    }
}

// MARK: Automatic

struct StudioConnectionAutomatic: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    let auditState: String?
    /// nil shows discovery. Choosing a nearby printer starts direct setup.
    @Binding var way: StudioConnectionWay?
    @State private var showsNetworkHelp = false
    @State private var showsCheck = false
    let openManual: () -> Void
    var continueAfterManual = false
    var hasFirstSetupDismissal = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @StateObject private var discovery = StudioComputerDiscovery()
    @State private var route: StudioRemoteAccess?
    @State private var selected: StudioDiscoveredComputer?
    /// The owner tapped Change: no Mac is picked for them after that.
    @State private var choosesMac = false
    @State private var code = ""
    @State private var pairing = false
    @State private var manualCodeEntry = true
    @State private var showsCodeField = false
    @FocusState private var codeFieldFocused: Bool
    @State private var enteredByScan = false
    @State private var scanToken = UUID()
    @State private var scanRequest: StudioPairingScanRequest?
    @State private var acceptedScan: (token: UUID, payload: StudioPairingScanPayload)?
    /// Paired while Studio was busy with the printer: saved on the next try.
    @State private var waitingSetup: StudioSetupBundle?
    @State private var applying = false
    @State private var connectionCheckID: UUID?
    @State private var message: String?
    @State private var operation: Task<Void, Never>?
    @State private var generation = UUID()
    @FocusState private var keypadFocused: Bool
    /// First setup finds printers too: tap yours and type its code; a Mac is the other choice.
    @StateObject private var finder = StudioPrinterFinder()
    @State private var chosenPrinter: StudioPrinterFinder.Found?
    @State private var accessCode = ""
    @State private var connectingPrinter = false
    /// A printer set up without a Mac, and its owner asked to pair one (for away from home).
    @State private var pairsMac = false
    @FocusState private var codeFocused: Bool
    /// The Mac needs this iPad to pair again (I-6).
    @ObservedObject private var pairAgain = StudioPairAgain.shared
    /// The two questions after the Mac has proved its code (I-3).
    @StateObject private var dialogs = StudioPairingDialogGate()
    /// I-2's "Pair it instead": a Mac that is set up gives this iPad its printer.
    @State private var macShortcut = false
    @State private var choseDifferentPrinter = false
    /// "At home and away" on first setup: the Mac's steps follow once the printer is connected.
    @State private var awayAfterPrinter = false
    /// The words of a v3 save that was refused (they replace the general failure line).
    @State private var saveMessage: String?
    /// 20 s of looking with nothing found: the detail says what to do on the Mac.
    @State private var searchSlow = false
    @State private var searchWatch: Task<Void, Never>?
    /// The Mac whose code just failed, followed across its next code by its hint.
    @State private var failedHint: String?
    @State private var vanishedHint: String?
    @State private var vanishWatch: Task<Void, Never>?
    /// A setup waiting for "Connect" was for a Mac the person chose instead of the old one.
    @State private var waitingAllowsNewMac = false
    /// Screen tests only: the printer counts as proved without a connection (kept across the tabs).
    @State private var fixturePrinterProven = StudioConnectionAutomatic.fixtureProven
    nonisolated(unsafe) private static var fixtureProven = false

    private var needsSupport: Bool { device.setupRecoveryNeedsSupport || controller.setupRecoveryNeedsSupport }
    /// First setup shows the connection choices and finds a local printer until Companion takes over.
    private var findsFirst: Bool {
        device.endpoint == nil && route == nil && !blocked && !needsSupport && waitingSetup == nil && !macShortcut &&
            !fixturePrinterProven && !pairing
    }
    private var hasMatchingComputer: Bool {
        guard let route, let config = controller.configuration, let printer = device.endpoint else { return false }
        do {
            try route.validate(controller: config)
            try route.validate(printerHost: printer.host, serial: printer.serial)
            return true
        } catch { return false }
    }

    /// Changing the local address cannot authorize a new destination on a
    /// previously paired computer. Keep its identity and opt in to updating it.
    private var pairedAddressChanged: Bool {
        guard let route, let configuration = controller.configuration, let printer = device.endpoint,
              route.printerHost != printer.host,
              (try? route.validate(controller: configuration)) != nil else { return false }
        return route.printerSerialSHA256 == StudioControllerConfiguration.sha256(Data(printer.serial.utf8))
    }

    private var showsDirectStatus: Bool {
        device.endpoint != nil && !hasMatchingComputer && !blocked && !pairsMac && !macShortcut && waitingSetup == nil
    }
    private var showsSteps: Bool {
        StudioConnectionPresentation.showsPairingSteps(hasRoute: route != nil, needsSupport: needsSupport) ||
            (pairsMac && StudioConnectionPresentation.canPair(needsSupport: needsSupport))
    }
    /// This iPad pairs a Mac again (or a Mac that is set up): the Mac shows a code after one click.
    private var pairsAgain: Bool { macShortcut || controller.configuration != nil || route != nil || pairAgain.reason != nil }
    private var usesComputerPrinter: Bool {
        selected?.version == 3 && selected?.isReady == true &&
            (macShortcut || (pairsMac && device.endpoint != nil && !device.canHandOffPrinter && !fixturePrinterProven))
    }
    private var codeEnabled: Bool {
        StudioMacPairingRules.codeEnabled(selected: selected, printerProven: device.canHandOffPrinter || fixturePrinterProven,
                                          shortcut: usesComputerPrinter)
    }
    private var usesScanEntry: Bool { selected?.version == 3 && !manualCodeEntry }
    private var scanReady: Bool {
        selected?.version == 3 && codeEnabled && !pairing && !applying && !blocked && !needsSupport &&
            waitingSetup == nil && dialogs.stage == .idle
    }
    private var liveScanSessions: [String] { discovery.computers.filter { $0.version == 3 }.map(\.id) }
    private var pairAgainShown: Bool { pairAgain.reason != nil }
    private var showsStatus: Bool { route != nil && !showsSteps }
    private var blocked: Bool { device.setupRecoveryRequired || controller.setupRecoveryRequired }
    private var recoveryError: StudioSetupError { needsSupport ? .recoveryUnreadable : .recoveryRequired }
    private var setupNotice: StudioMacPairingNotice {
        .resolve(message: message, printerMessage: connectingPrinter ? device.message : nil,
                 discoveryMessage: discovery.message, permissionDenied: discovery.permissionDenied,
                 availability: discovery.localAvailability, macStep: !findsFirst)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            if showsStatus || showsDirectStatus { status } else if findsFirst { find } else { setup }
            #if targetEnvironment(simulator)
            if let fixture = StudioPhoneReceivedSetupFixture.current, fixture.owns(device: device, controller: controller) {
                Text(fixture.saved ? fixture.savedDescription : "Received setup has not been saved.")
                    .studioFont(.footnote)
                    .accessibilityIdentifier(fixture.saved ? "phone.received.setup.saved" : "phone.received.setup.unsaved")
            }
            #endif
        }
        .studioNotice(showsStatus || showsDirectStatus ? nil : setupNotice.text,
                      tone: .failure, identifier: "pairing.message",
                      action: setupNotice.opensSettings
                          ? .init(title: "Open Settings", identifier: "pairing.openSettings") { StudioLocalNetworkSettings.open() } : nil) { message = nil }
        .studioNotice(showsStatus || showsDirectStatus ? message : nil, tone: .failure, identifier: "remote.message") { message = nil }
        .task { load() }
        .sheet(item: $scanRequest, onDismiss: scanDismissed) { request in
            StudioPairingScannerSheet(selectedSession: request.sessionID,
                admit: { raw in
                    StudioPairingScanAdmission.decode(raw, selectedSession: selected?.id, liveV3Sessions: liveScanSessions,
                        ready: scanReady && scanToken == request.id && scanRequest?.id == request.id)
                }, accepted: { payload in
                    guard scanToken == request.id, scanRequest?.id == request.id else { return }
                    acceptedScan = (request.id, payload); scanRequest = nil
                }, cancel: { invalidateScan() }, manual: { showManualCode() })
        }
        .onChange(of: selected?.id) { _, _ in invalidateScan() }
        .onChange(of: scanReady) { _, ready in
            if !ready, scanRequest != nil || acceptedScan != nil { invalidateScan() }
        }
        .onDisappear {
            cancelPairing(); discovery.stop(); finder.stop(); accessCode = ""
            searchWatch?.cancel(); vanishWatch?.cancel()
        }
        .onChange(of: discovery.computers) { _, computers in computersChanged(computers) }
        #if targetEnvironment(simulator)
        .onChange(of: code.count) { _, count in discovery.loseFixtureSession(after: count) }
        #endif
        // One printer found: it is the one.
        .onChange(of: finder.searching) { _, searching in
            if !searching, findsFirst, way != nil, !choseDifferentPrinter, chosenPrinter == nil, finder.found.count == 1 { pick(finder.found[0]) }
        }
        // "At home and away": once the printer answers with its code, the Mac's steps follow (I-2).
        .onChange(of: device.phase) { _, phase in
            if awayAfterPrinter, phase == .connected, route == nil, !pairsMac { awayAfterPrinter = false; openMacSteps() }
        }
        .alert(dialogs.current?.title ?? "", isPresented: Binding(get: { dialogs.current != nil }, set: { _ in }),
               presenting: dialogs.current) { dialog in
            Button(dialog.confirm) { dialogs.answer(true) }.accessibilityIdentifier("pairing.dialog.confirm")
            Button("Cancel", role: .cancel) { dialogs.answer(false) }.accessibilityIdentifier("pairing.dialog.cancel")
        } message: { dialog in
            Text(dialog.message)
        }
    }

    // MARK: Find (nothing set up yet)

    @ViewBuilder private var find: some View {
        if way == nil { choices } else { homeFind }
    }

    @ViewBuilder private var choices: some View {
        let ready = StudioMacPairingRules.offersShortcut(discovery.computers)
        StudioConnectionHeading(title: "Nearby printers",
            detail: "Join your printer’s network and allow Local Network access. No computer needed.")
        nearbyPrinters
        Button {
            showsNetworkHelp.toggle()
        } label: {
            HStack(spacing: StudioSpace.x8) {
                Label("Same network help", systemImage: "questionmark.circle")
                Spacer(minLength: 4)
                Image(systemName: showsNetworkHelp ? "chevron.up" : "chevron.down").font(.footnote)
            }
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
        }
        .foregroundStyle(StudioColor.accentText)
        .accessibilityValue(showsNetworkHelp ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("setup.way.home")
        if showsNetworkHelp {
            Text(StudioPrinterSetupHelp.findCode)
                .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("setup.network.help")
            if !StudioPhoneLaunch.isPhone && !dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: StudioSpace.x8) {
                    StudioConnectionWayDiagram(way: .home)
                    StudioConnectionWayDiagram(way: .homeAndAway)
                }
            }
        }
        Button { chooseAway() } label: {
            StudioNonLocalPairingLabel(
                title: ready ? "Use a printer from Companion" : "Away from home",
                detail: ready
                    ? "Companion found on this network. Use its 6-digit code instead of the printer code."
                    : "Optional. Connect your printer first, then pair Companion on a Mac or Windows PC on this network.")
        }
        .buttonStyle(StudioConnectionWideButton())
        .accessibilityIdentifier("setup.way.homeAndAway")
        if !StudioPhoneLaunch.isPhone {
            Label("Prepare, slice and save to USB without adding a printer.", systemImage: "externaldrive")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("setup.usb")
        }
        if !ready { StudioCompanionDownloadLink() }
    }

    private var nearbyPrinters: some View {
        StudioConnectionCard {
            ForEach(Array(finder.found.enumerated()), id: \.element.id) { index, printer in
                if index > 0 { StudioConnectionDivider() }
                printerRow(printer)
            }
            if finder.searching {
                if !finder.found.isEmpty { StudioConnectionDivider() }
                HStack(spacing: 12) {
                    StudioPrinterSearchSymbol(found: !finder.found.isEmpty)
                    Text("Looking for printers on this Wi-Fi…").studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                }
                .padding(.horizontal, 18).frame(minHeight: 62)
                .accessibilityElement(children: .combine).accessibilityIdentifier("setup.find.searching")
            } else if finder.found.isEmpty {
                StudioPrinterFinderEmpty(finder: finder, identifier: "setup.find")
            }
        }
    }

    @ViewBuilder private var homeFind: some View {
        StudioConnectionHeading(title: way == .homeAndAway ? "1 of 2 · Connect your printer" : "Connect your printer",
            detail: way == .homeAndAway
                ? "Use the 8-character code on your printer now. Next, pair Companion on this same network."
                : "Use the 8-character access code on the printer’s screen.")
        nearbyPrinters
        if chosenPrinter != nil { printerCode }
        let actions = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: StudioSpace.x8)) : AnyLayout(HStackLayout(spacing: StudioSpace.x24))
        actions {
            Button("Back") { way = nil; chosenPrinter = nil; accessCode = ""; codeFocused = false; message = nil }
                .foregroundStyle(StudioColor.textSecondary)
                .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                .accessibilityIdentifier("setup.way.back")
            Button("Enter manually", action: openManual).fontWeight(.semibold).foregroundStyle(StudioColor.accentText)
                .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                .accessibilityIdentifier("setup.local")
        }
        .studioFont(.body).frame(maxWidth: .infinity).frame(minHeight: StudioSize.minimumTarget)
        // A second iPad: the Mac already holds the printer and its code (I-2 shortcut). Last, so
        // nothing above it moves when a Mac that is set up appears.
        if way == .homeAndAway, StudioMacPairingRules.offersShortcut(discovery.computers) {
            HStack(spacing: 4) {
                Text(StudioMacPairingWords.shortcut).foregroundStyle(StudioColor.textSecondary)
                Button(StudioMacPairingWords.shortcutAction) { takeShortcut() }
                    .fontWeight(.semibold).foregroundStyle(StudioColor.accentText)
                    .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                    .accessibilityIdentifier("setup.pairInstead")
            }
            .studioFont(.body).frame(maxWidth: .infinity).frame(minHeight: StudioSize.minimumTarget)
        }
    }

    private func chooseAway() {
        message = nil; chosenPrinter = nil; accessCode = ""
        way = .homeAndAway; choseDifferentPrinter = false
        // Only an explicit Companion choice may use the configured-printer shortcut.
        choosesMac = false; awayAfterPrinter = false
        if shouldUseConfiguredCompanion { takeShortcut(); return }
        if !finder.searching && finder.found.isEmpty { finder.start() }
        else if !finder.searching, finder.found.count == 1 { pick(finder.found[0]) }
        if discovery.computers.isEmpty { discovery.start() }
    }

    // A configured Companion supplies its printer after the six-digit pairing succeeds.
    // Keep a printer code that the person has already started entering.
    private var shouldUseConfiguredCompanion: Bool {
        way == .homeAndAway && findsFirst && !choseDifferentPrinter && !connectingPrinter &&
            accessCode.isEmpty && StudioMacPairingRules.offersShortcut(discovery.computers)
    }

    /// I-2's shortcut: no printer goes to the Mac; the Mac that is set up sends its own.
    private func takeShortcut() {
        finder.stop(); chosenPrinter = nil; accessCode = ""; codeFocused = false
        macShortcut = true; choosesMac = false; message = nil
        let ready = discovery.computers.filter { $0.version >= 3 && $0.isReady }
        if let pick = StudioMacPairingRules.automaticPick(ready, pairedPin: controller.configuration?.certificateSHA256) { choose(pick) }
        watchSearch()
    }

    /// I-3: the Mac's three steps, for this iPad's printer.
    private func openMacSteps() {
        pairsMac = true; choosesMac = false; message = nil
        if discovery.computers.isEmpty { discovery.start() }
        else if selected == nil, let pick = StudioMacPairingRules.automaticPick(discovery.computers,
                                                                              pairedPin: controller.configuration?.certificateSHA256) { choose(pick) }
        watchSearch()
    }

    private func startMacSearch() { message = nil; discovery.start(); watchSearch() }

    /// After 20 s with nothing found the searching step says what to do on the Mac.
    private func watchSearch() {
        searchWatch?.cancel(); searchSlow = false
        searchWatch = Task { @MainActor in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            if discovery.computers.isEmpty { searchSlow = true }
        }
    }

    private func printerRow(_ printer: StudioPrinterFinder.Found) -> some View {
        let ending = String(printer.serial.suffix(4)), picked = chosenPrinter == printer
        return Button {
            if way == nil { way = .home }
            pick(printer)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "printer").font(.system(size: 20)).foregroundStyle(StudioColor.textSecondary)
                    .frame(width: 28).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Bambu printer").font(.system(.body, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
                    Text("Serial number ends in " + ending).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
                Spacer(minLength: StudioSpace.x8)
                Image(systemName: picked ? "checkmark.circle.fill" : "chevron.right")
                    .font(picked ? .title3 : .footnote).foregroundStyle(StudioColor.accentText)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 18).padding(.vertical, StudioSpace.x8).frame(minHeight: 62).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Bambu printer, serial number ends in " + ending)
        .accessibilityHint(StudioConnectionWay.home.needs)
        .accessibilityAddTraits(picked ? .isSelected : [])
        .accessibilityIdentifier("setup.find.printer." + ending)
    }

    private var printerCode: some View {
        StudioPrinterCodeEntry(code: $accessCode, focused: $codeFocused, busy: device.isBusy,
                               actionTitle: "Connect", identifier: "setup.find", submit: connectPrinter)
            .onChange(of: accessCode) { _, _ in if !connectingPrinter { message = nil } }
    }

    private func pick(_ printer: StudioPrinterFinder.Found) {
        if chosenPrinter != printer { accessCode = "" }
        chosenPrinter = printer; message = nil; codeFocused = true
    }

    private func connectPrinter() {
        guard !device.isBusy, let chosenPrinter, accessCode.trimmingCharacters(in: .whitespaces).count == 8 else { return }
        message = nil
        #if targetEnvironment(simulator)
        let fixture = StudioPhoneReceivedSetupFixture.current
        let verifiesDiscoveredPrinter = fixture?.owns(device: device, controller: controller) == true
            && StudioPhoneReceivedSetupFixture.verifiesDiscoveredPrinter
        if way == .homeAndAway, !verifiesDiscoveredPrinter,
           ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil {
            // Screen tests never connect: the printer counts as proved and the Mac's steps follow.
            fixturePrinterProven = true; Self.fixtureProven = true
            codeFocused = false; accessCode = ""; finder.stop(); openMacSteps(); return
        }
        #endif
        guard device.endpoint == nil || (device.endpoint?.serial == chosenPrinter.serial && device.endpoint?.host == chosenPrinter.host) else {
            message = "The selected printer changed. Check the printer details and try again."
            return
        }
        if StudioPrinterConnectionAction.connectEditedPrinter(device: device, controller: controller, name: device.endpoint?.name ?? "",
            host: chosenPrinter.host, serial: chosenPrinter.serial,
            accessCode: accessCode.trimmingCharacters(in: .whitespaces), remember: true) {
            connectingPrinter = true; codeFocused = false; accessCode = ""; finder.stop()
            if way == .homeAndAway { awayAfterPrinter = true } else { discovery.stop() }
        } else {
            message = device.message
        }
    }

    // MARK: Set up

    private var canReturnToSavedPrinter: Bool {
        pairsMac && device.endpoint != nil && !hasFirstSetupDismissal
    }

    @ViewBuilder private var setup: some View {
        if canReturnToSavedPrinter {
            Button(action: leaveMacSteps) { Label("Back to connection", systemImage: "chevron.backward") }
                .foregroundStyle(StudioColor.accentText)
                .frame(minHeight: StudioSize.minimumTarget)
                .accessibilityIdentifier("pairing.back")
        }
        if macShortcut || !StudioPhoneLaunch.isPhone {
            Label(macShortcut ? "Companion will share its saved printer" : awayAfterPrinter || fixturePrinterProven ? "2 of 2 · Away from home" : "Away from home", systemImage: "desktopcomputer")
                .studioFont(.body, weight: .medium).foregroundStyle(StudioColor.accentText)
                .accessibilityIdentifier("pairing.companionGuide")
        }
        StudioConnectionHeading(title: StudioMacPairingWords.title,
            detail: pairsMac || pairsAgain ? StudioMacPairingWords.againDetail : StudioMacPairingWords.firstDetail)
        StudioCompanionDownloadLink()
        if blocked {
            Text(recoveryError.localizedDescription).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("setup.recovery")
        }
        if showsSteps {
            StudioConnectionCard {
                macStep
                StudioConnectionDivider()
                codeStep
                StudioConnectionDivider()
                finishStep
            }
        }
        if pairsMac || macShortcut || device.endpoint == nil && route == nil {
            if !canReturnToSavedPrinter, let title = StudioMacPairingRules.inlineBackTitle(pairsMac: pairsMac, shortcut: macShortcut,
                                                               hasFirstSetupDismissal: hasFirstSetupDismissal) {
                Button(title) { leaveMacSteps() }
                .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                .frame(maxWidth: .infinity).frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                .accessibilityIdentifier("pairing.back")
            }
        } else {
            HStack(spacing: 4) {
                Text("No computer? Use").foregroundStyle(StudioColor.textSecondary)
                Button("Manual", action: openManual).fontWeight(.semibold).foregroundStyle(StudioColor.accentText)
                    .accessibilityIdentifier("setup.local")
            }
            .studioFont(.body).frame(maxWidth: .infinity).frame(minHeight: StudioSize.minimumTarget)
        }
    }

    /// "Not now" keeps the home connection; "Back" from the shortcut returns to the printer.
    private func leaveMacSteps() {
        cancelPairing(); choosesMac = false; selected = nil; keypadFocused = false
        if device.endpoint != nil {
            searchWatch?.cancel(); vanishWatch?.cancel(); vanishedHint = nil
            discovery.stop()
        }
        if macShortcut {
            macShortcut = false; choseDifferentPrinter = true; way = nil
            finder.start()
            return
        }
        pairsMac = false; awayAfterPrinter = false; fixturePrinterProven = false; Self.fixtureProven = false; way = nil
    }

    private enum Badge { case done, now(Int), later(Int) }

    private func step<Content: View, Trailing: View>(_ badge: Badge, @ViewBuilder content: () -> Content,
                                                     @ViewBuilder trailing: () -> Trailing = { EmptyView() }) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Group {
                switch badge {
                case .done:
                    Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(StudioColor.onAccent)
                        .frame(width: 30, height: 30).background(StudioColor.accentFill, in: Circle())
                case .now(let number):
                    Text("\(number)").font(.system(size: 14, weight: .semibold)).foregroundStyle(StudioColor.window)
                        .frame(width: 30, height: 30).background(StudioColor.textPrimary, in: Circle())
                case .later(let number):
                    Text("\(number)").font(.system(size: 14, weight: .semibold)).foregroundStyle(StudioColor.textSecondary)
                        .frame(width: 30, height: 30).background(StudioColor.control, in: Circle())
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) { content() }.padding(.top, 5)
            Spacer(minLength: StudioSpace.x8)
            trailing().padding(.top, 5)
        }
        .padding(.horizontal, 18).padding(.vertical, 13)
    }

    private func stepTitle(_ text: String) -> some View {
        Text(text).font(.system(.body, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }
    private func stepDetail(_ text: String) -> some View {
        Text(text).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    private var macSearchPaused: Bool {
        discovery.permissionDenied || discovery.localAvailability == .denied || discovery.localAvailability == .unavailable
    }

    @ViewBuilder private var macStep: some View {
        if let selected {
            step(.done) {
                stepTitle(selected.name); stepDetail(StudioMacPairingWords.found)
            } trailing: {
                Button("Change") { choosesMac = true; choose(nil) }.studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    .disabled(pairing).accessibilityIdentifier("pairing.chooseAgain")
            }
        } else if discovery.computers.isEmpty {
            step(.now(1)) {
                HStack(spacing: StudioSpace.x8) {
                    stepTitle(macSearchPaused ? "Search paused" : StudioMacPairingWords.searching)
                    if !macSearchPaused { ProgressView().controlSize(.small) }
                }
                .accessibilityElement(children: .combine).accessibilityIdentifier("pairing.searching")
                stepDetail(macSearchPaused
                    ? (discovery.localAvailability == .unavailable && !discovery.permissionDenied
                       ? "Join the same network as your computer, then search again." : "Allow Local Network access in Settings.")
                    : (searchSlow ? StudioMacPairingWords.searchingSlowDetail : StudioMacPairingWords.searchingDetail))
                    .accessibilityIdentifier("pairing.searching.detail")
            } trailing: {
                Button("Search again") { startMacSearch() }.studioFont(.body)
                    .foregroundStyle(StudioColor.textSecondary).accessibilityIdentifier("pairing.searchAgain")
            }
        } else {
            step(.now(1)) {
                stepTitle(StudioMacPairingWords.choose)
                ForEach(macShortcut ? discovery.computers.filter { $0.version >= 3 && $0.isReady } : discovery.computers) { computer in
                    Button { choose(computer) } label: {
                        HStack(spacing: StudioSpace.x12) {
                            Image(systemName: "desktopcomputer").foregroundStyle(StudioColor.textSecondary)
                            Text(computer.name).foregroundStyle(StudioColor.textPrimary)
                            Spacer(minLength: StudioSpace.x8)
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(StudioColor.textTertiary)
                        }
                        .padding(.horizontal, 14).frame(minHeight: 48)
                        .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).padding(.top, 6).accessibilityIdentifier("pairing.computer.\(computer.id)")
                }
            }
        }
    }

    private var codeStep: some View {
        let enabled = codeEnabled, scan = usesScanEntry
        return step(dialogs.stage == .settingUp ? .done : enabled ? .now(2) : .later(2)) {
            stepTitle(scan ? "Scan the code" : StudioPhoneLaunch.isPhone ? StudioMacPairingWords.codeTitle : "Enter the 6-digit Companion code")
            if selected != nil && !enabled {
                stepDetail(StudioMacPairingWords.printerFirst).accessibilityIdentifier("pairing.printerFirst")
                if let endpoint = device.endpoint, !StudioPairingV3.validSerial(endpoint.serial) {
                    stepDetail("This printer’s serial format supports a local connection only.")
                } else if blocked {
                    stepDetail("Finish the connection check above before entering the six-digit code from Companion.")
                } else {
                    stepDetail("The six-digit keypad opens after this device verifies the printer’s eight-character LAN access code. On Windows, you can also use Find a printer in Companion, then show a new pairing code.")
                    Button("Set up printer on this device") {
                        way = .homeAndAway
                        openManual()
                    }
                    .foregroundStyle(StudioColor.accentText)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .disabled(applying || device.isBusy)
                    .accessibilityIdentifier("pairing.setupPrinter")
                }
                if let endpoint = device.endpoint, StudioPairingV3.validSerial(endpoint.serial), device.savedAccessCodeAvailable && !blocked {
                    Button("Reconnect to saved printer") { checkConnection() }
                        .frame(minHeight: StudioSize.minimumTarget)
                        .disabled(applying || device.isBusy)
                        .accessibilityIdentifier("pairing.reconnectPrinter")
                }
            } else if selected != nil && dialogs.stage != .settingUp {
                if pairing {
                    if !scan { codeBoxes.padding(.top, 10) }
                    HStack(spacing: StudioSpace.x8) { ProgressView().controlSize(.small); Text(scan ? "Pairing with your computer…" : "Checking the code…") }
                        .studioFont(.body).foregroundStyle(StudioColor.textSecondary).padding(.top, 12)
                        .accessibilityIdentifier("pairing.checking")
                } else if scan {
                    StudioPairingScanActions(scan: openScanner, manual: showManualCode).padding(.top, 10).studioErased()
                } else {
                    if showsCodeField {
                        TextField("Six-digit Companion code", text: Binding(get: { code }, set: { editPairingCode($0) }))
                            .keyboardType(.numberPad).textFieldStyle(.roundedBorder)
                            .focused($codeFieldFocused).onAppear { codeFieldFocused = true }
                            .accessibilityLabel("Six-digit Companion code")
                            .accessibilityHint("The sixth digit submits the code to the selected computer.")
                            .accessibilityIdentifier("pairing.codeField")
                        Button("Use the number buttons") { showsCodeField = false; keypadFocused = true }
                            .frame(minHeight: StudioSize.minimumTarget)
                    } else {
                        codeBoxes.padding(.top, 10).onTapGesture { showsCodeField = true }
                        Button("Type the six-digit code") { showsCodeField = true }
                            .frame(minHeight: StudioSize.minimumTarget)
                            .accessibilityIdentifier("pairing.typeCode")
                        keypad.padding(.top, 12)
                    }
                    if selected?.version == 3 {
                        Button("Scan a QR code instead", action: openScanner)
                            .foregroundStyle(StudioColor.accentText)
                            .frame(minHeight: StudioSize.minimumTarget)
                            .disabled(!scanReady)
                            .accessibilityIdentifier("pairing.scan.open")
                    }
                }
            }
        }
        .opacity(selected != nil || dialogs.stage == .settingUp ? 1 : 0.5)
        .focusable(enabled && !pairing && !scan && !showsCodeField).focused($keypadFocused).focusEffectDisabled()
        .onKeyPress { press in
            guard !usesScanEntry && !showsCodeField else { return .ignored }
            if press.key == .delete { removeDigit(); return .handled }
            guard let digit = press.characters.first?.wholeNumberValue, press.characters.count == 1 else { return .ignored }
            enter(digit); return .handled
        }
    }

    private func openScanner() {
        guard scanReady, let selected, liveScanSessions.filter({ $0 == selected.id }).count == 1 else { return }
        invalidateScan(); code = ""; enteredByScan = false; keypadFocused = false
        manualCodeEntry = false
        let request = StudioPairingScanRequest(id: UUID(), sessionID: selected.id)
        scanToken = request.id; scanRequest = request; message = nil
    }

    private func showManualCode() {
        invalidateScan(); code = ""; enteredByScan = false; manualCodeEntry = true; keypadFocused = true
    }

    private func invalidateScan() {
        scanToken = UUID(); scanRequest = nil; acceptedScan = nil
    }

    private func scanDismissed() {
        guard let accepted = acceptedScan else { invalidateScan(); return }
        acceptedScan = nil
        let admitted = StudioPairingScanAdmission.decode(accepted.payload.encoded, selectedSession: selected?.id,
            liveV3Sessions: liveScanSessions, ready: scanReady && scanToken == accepted.token)
        scanToken = UUID() // consume once; no late frame or dismissal can reuse this scan
        guard case let .success(payload) = admitted else {
            code = ""; message = StudioMacPairingWords.scanExpired; return
        }
        code = payload.code; enteredByScan = true
        pair() // Existing printer proof, PAKE, offer dialogs and transaction are unchanged.
    }

    private var codeBoxes: some View {
        Group {
            if StudioPhoneLaunch.isPhone {
                StudioPhonePairingCodeIndicators(code: code, pairing: pairing).studioErased()
            } else {
            HStack(spacing: 9) {
                ForEach(0..<6, id: \.self) { index in
                    let digits = Array(code)
                    Text(index < digits.count ? String(digits[index]) : " ")
                        .font(.system(size: 26, weight: .medium)).monospacedDigit().foregroundStyle(StudioColor.textPrimary)
                        .frame(width: 48, height: 54)
                        .background(StudioColor.window, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(index == digits.count && !pairing ? StudioColor.accentText : StudioColor.fieldBorder,
                                          lineWidth: index == digits.count && !pairing ? 1.5 : 1))
                        .padding(.leading, index == 3 ? 8 : 0)
                }
            }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pairing code").accessibilityValue("\(code.count) of 6 digits entered")
        .accessibilityIdentifier("pairing.code")
    }

    @ViewBuilder private var keypad: some View {
        if StudioPhoneLaunch.isPhone {
            StudioPhonePairingKeypad(canDelete: !code.isEmpty, enter: enter, remove: removeDigit).studioErased()
        } else {
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(0..<3, id: \.self) { row in
                    GridRow { ForEach(1...3, id: \.self) { column in key(row * 3 + column) } }
                }
                GridRow {
                    Color.clear.frame(width: 110, height: 44)
                    key(0)
                    Button("Delete") { removeDigit() }.studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                        .frame(width: 110, height: 44).contentShape(Rectangle())
                        .disabled(code.isEmpty).accessibilityIdentifier("pairing.key.delete")
                }
            }
        }
    }

    private func key(_ digit: Int) -> some View {
        Button { enter(digit) } label: {
            Text("\(digit)").font(.system(size: 21, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
                .frame(width: 110, height: 44)
                .background(StudioColor.control, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain).accessibilityIdentifier("pairing.key.\(digit)")
    }

    private var finishStep: some View {
        let active = waitingSetup != nil || dialogs.stage == .settingUp
        return step(active ? .now(3) : .later(3)) {
            stepTitle(StudioMacPairingWords.finishTitle)
            if let waitingSetup {
                stepDetail("\(waitingSetup.printer.displayName), ending in \(waitingSetup.printer.serialSuffix), is ready to save.")
                Button("Connect") {
                    let usage = StudioConnectionSetup.isUITestSession ? nil : StudioPairingUsage()
                    let accepted = save(waitingSetup, allowNewMac: waitingAllowsNewMac)
                    usage?.finish(accepted)
                }.buttonStyle(.studioPrimary).disabled(applying)
                    .padding(.top, 8).accessibilityIdentifier("setup.connect")
            } else if dialogs.stage == .settingUp {
                HStack(spacing: StudioSpace.x8) {
                    ProgressView().controlSize(.small)
                    Text(StudioMacPairingWords.finishing)
                }
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .accessibilityElement(children: .combine).accessibilityIdentifier("pairing.settingUp")
            } else {
                stepDetail(StudioMacPairingWords.finishDetail)
            }
        }
        .opacity(active ? 1 : 0.5)
    }

    // MARK: Set up, done

    @ViewBuilder private var status: some View {
        let connection = StudioPrinterConnectionAction.presentation(device: device, controller: controller)
        let headline = StudioConnectionPresentation.headline(blocked: blocked, connection: connection)
        let iffy = !blocked && connection.level == .attention
        HStack(spacing: 18) {
            Image(systemName: headline.good ? "checkmark" : iffy ? "exclamationmark" : "xmark")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(headline.good ? StudioColor.onAccent : iffy ? StudioColor.window : StudioColor.textSecondary)
                .frame(width: 58, height: 58)
                .background(headline.good ? StudioColor.accentFill : iffy ? StudioColor.modified : StudioColor.control, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline.title).font(.system(.title2, weight: .semibold)).foregroundStyle(StudioColor.textPrimary)
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("connection.headline")
                Text(device.endpoint?.displayName ?? "Your printer").studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                if !blocked, let detail = connection.detail {
                    Text(detail.explanation).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        .accessibilityIdentifier("connection.route")
                }
            }
        }
        .padding(.vertical, StudioSpace.x8)
        if blocked {
            Text(recoveryError.localizedDescription).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("setup.recovery")
        }
        if let reason = StudioConnectionPresentation.reason(blocked: blocked, connection: connection,
                                                            printerMessage: device.message, macMessage: controller.message,
                                                            pairAgain: pairAgainShown) {
            Text(reason).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("connection.reason")
        }
        if !blocked && device.savedAccessCodeAvailable {
            Label("Printer code saved on this " + StudioDeviceWord.name, systemImage: "lock")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .accessibilityIdentifier("connection.savedCode")
        }
        if (hasMatchingComputer || pairedAddressChanged) && route?.requiresPairingUpgrade != true && !blocked {
            Label("Companion pairing saved", systemImage: "desktopcomputer")
                .studioFont(.body).accessibilityIdentifier("connection.computerPaired")
        }
        if !blocked && !headline.good && (showsDirectStatus || !pairAgainShown && !connection.mismatched && route?.requiresPairingUpgrade != true) {
            if device.phase == .failed, !device.savedAccessCodeAvailable, chosenPrinter != nil, showsDirectStatus {
                // A first attempt creates an in-memory endpoint even when the code
                // fails. Keep its exact target and only ask for the code again.
                printerCode
            } else if !device.savedAccessCodeAvailable && controller.configuration == nil && connection.level == .disconnected {
                Button("Enter printer code", action: openManual)
                    .buttonStyle(StudioConnectionWideButton(primary: true))
                    .accessibilityIdentifier("connection.enterCode")
            } else {
                Button(applying || connection.level == .connecting ? "Connecting…" : connection.level == .attention ? "Connect" : "Reconnect") {
                    checkConnection()
                }
                .buttonStyle(StudioConnectionWideButton(primary: true))
                .disabled(applying || connection.level == .connecting)
                .accessibilityIdentifier("remote.check")
            }
        }
        if showsDirectStatus && (device.savedAccessCodeAvailable || !connectingPrinter) {
            Button(action: openMacSteps) {
                if pairedAddressChanged {
                    StudioNonLocalPairingLabel(title: "Update Companion address",
                        detail: "The printer’s address changed. Use a code from the same computer to update away access without resetting your pairing.")
                } else {
                    StudioNonLocalPairingLabel()
                }
            }
                .buttonStyle(StudioConnectionWideButton())
                .accessibilityIdentifier("setup.pairMac")
        } else if !blocked && (route?.requiresPairingUpgrade == true || pairAgainShown || connection.mismatched) {
            Button("Pair computer again", action: openMacSteps)
                .buttonStyle(StudioConnectionWideButton(primary: true))
                .accessibilityIdentifier("connection.pairMac")
        }
        if !blocked {
            connectionCheck
            if !StudioPhoneLaunch.isPhone || device.endpoint != nil {
                Button("Edit printer details", action: openManual)
                    .frame(minHeight: StudioSize.minimumTarget)
                    .accessibilityHint("Change the address or code, import a setup file or reset this connection.")
                    .accessibilityIdentifier("connection.editPrinter")
            }
        }
        if !blocked && StudioPrinterConnectionAction.hasConnection(device: device, controller: controller) {
            Button("Disconnect") {
                if connectionCheckID != nil {
                    connectionCheckID = nil
                    applying = false
                }
                message = nil
                StudioPrinterConnectionAction.disconnect(device: device, controller: controller)
            }
            .buttonStyle(StudioConnectionWideButton())
            .disabled(applying && connectionCheckID == nil)
            .accessibilityIdentifier("device.disconnect")
            Text("Disconnect pauses automatic reconnection. Your saved printer and pairing stay on this device.")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("connection.disconnectHelp")
        }
    }

    /// Ask the existing sessions for fresh reports without switching connections.
    /// Re-evaluate time-based controller freshness while this panel is open.
    @ViewBuilder private var connectionCheck: some View {
        Button { showsCheck.toggle() } label: {
            HStack {
                Label("Check connection", systemImage: "checkmark.circle")
                Spacer(minLength: 4)
                Image(systemName: showsCheck ? "chevron.up" : "chevron.down").font(.footnote)
            }
            .frame(maxWidth: .infinity, minHeight: StudioSize.minimumTarget)
            .contentShape(Rectangle())
        }
        .foregroundStyle(StudioColor.accentText)
        .accessibilityValue(showsCheck ? "Expanded" : "Collapsed")
        .accessibilityHint("Shows current printer and Companion reports without changing the connection.")
        .accessibilityIdentifier("connection.check")
        if showsCheck {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let evidence = StudioConnectionEvidence(
                    livePrinterRoute: device.statusIsFresh ? device.activeRoute : nil,
                    companionReachable: controller.transportIsFresh,
                    matchingReport: controller.statusIsFresh && controller.printerIdentityMatchesMonitoring == true,
                    companionRemote: controller.connectionUsesRemoteAccess, paired: hasMatchingComputer || pairedAddressChanged,
                    needsPairing: pairAgainShown || pairedAddressChanged || route?.requiresPairingUpgrade == true,
                    mismatched: controller.printerIdentityMatchesMonitoring == false)
                StudioConnectionCard {
                    evidenceRow("Direct to printer", evidence.direct, id: "direct")
                    StudioConnectionDivider()
                    evidenceRow("Companion", evidence.companion, id: "companion")
                    StudioConnectionDivider()
                    evidenceRow("Away access", evidence.away, id: "away")
                }
            }
            .task { await StudioConnectionSetup.refreshReports(device: device, controller: controller) }
            Text("This checks status only. To verify away access, leave Companion running at home and open Slicer on another network.")
                .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func evidenceRow(_ title: String, _ value: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: StudioSpace.x4) {
            Text(title).font(.headline).foregroundStyle(StudioColor.textPrimary)
            Text(value).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(StudioSpace.x12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title).accessibilityValue(value)
        .accessibilityIdentifier("connection.check." + id)
    }

    // MARK: Actions

    private func load() {
        #if targetEnvironment(simulator)
        if let fixture = StudioPhoneReceivedSetupFixture.current, fixture.owns(device: device, controller: controller),
           fixture.saved || StudioPhoneReceivedSetupFixture.startsWithReceivedSetup {
            if fixture.saved {
                waitingSetup = nil; route = fixture.setup.remote
            } else {
                waitingSetup = fixture.setup; way = .homeAndAway
                discovery.start(); selected = discovery.computers.first
            }
            return
        }
        if let auditState {
            applyAudit(auditState); return
        }
        #endif
        if !StudioConnectionSetup.isUITestSession {
            do { route = try StudioRemoteAccessKeychain.read() }
            catch { message = "Your saved setup couldn’t be opened. Unlock the " + StudioDeviceWord.name + " and try again." }
        }
        if continueAfterManual && !hasMatchingComputer && !blocked { openMacSteps() }
        else if showsSteps && (device.endpoint == nil || pairsMac) { startMacSearch() }
        if findsFirst { finder.start() }
    }

    #if targetEnvironment(simulator)
    private func applyAudit(_ state: String) {
        guard ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil else { return }
        if state == "remote-pairing" { way = .homeAndAway; fixturePrinterProven = true; openMacSteps(); return }
        route = StudioRemoteAccess(schemaVersion: 3, proxyHost: "offline.example.invalid", proxyPort: 443,
            username: "synthetic-audit-client", secret: String(repeating: "a", count: 64),
            controllerAddress: "https://127.0.0.1:9443", controllerCertificateSHA256: String(repeating: "b", count: 64),
            printerHost: "127.0.0.2", printerSerialSHA256: StudioControllerConfiguration.sha256(Data("STUDIOTEST0001".utf8)))
    }
    #endif

    private func computersChanged(_ computers: [StudioDiscoveredComputer]) {
        if !computers.isEmpty { searchSlow = false }
        guard device.endpoint == nil || pairsMac || macShortcut else { return }
        if shouldUseConfiguredCompanion { takeShortcut(); return }
        // The Mac that went away shows its next code: follow it by its hint.
        if selected == nil, !pairing, let hint = vanishedHint,
           !StudioMacPairingRules.hasLookalikes(computers), computers.filter({ $0.macHint == hint }).count == 1,
           let next = computers.first(where: { $0.macHint == hint }) {
            vanishWatch?.cancel(); vanishedHint = nil
            choose(next)
            if failedHint == hint { message = StudioMacPairingWords.newCode }
            return
        }
        // A computer can finish its own printer setup while this screen is open.
        // Refresh the selected record and invalidate digits/scans from its previous state.
        if let selected, !pairing, let current = computers.first(where: { $0.id == selected.id }), current != selected {
            choose(computers.filter { $0.id == selected.id }.count == 1 ? current : nil)
            return
        }
        if let selected, !pairing, !computers.contains(where: { $0.id == selected.id }) {
            let failed = failedHint != nil && failedHint == selected.macHint
            if let next = StudioMacPairingRules.successor(of: selected, in: computers) {
                let typed = !code.isEmpty
                choose(next)
                if failed || typed { message = StudioMacPairingWords.newCode }
            } else if let hint = selected.macHint {
                choose(nil); watchVanished(hint)
            } else {
                choose(nil); message = StudioMacPairingWords.gone
            }
        } else if selected == nil, !choosesMac, !findsFirst, waitingSetup == nil,
                  let pick = StudioMacPairingRules.automaticPick(macShortcut ? computers.filter { $0.version >= 3 && $0.isReady } : computers,
                                                                 pairedPin: controller.configuration?.certificateSHA256) {
            choose(pick)
        }
    }

    /// A Mac with a hint went away: wait a moment for its next code before saying anything.
    private func watchVanished(_ hint: String) {
        vanishedHint = hint; vanishWatch?.cancel()
        vanishWatch = Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, vanishedHint == hint else { return }
            vanishedHint = nil
            if selected == nil { message = failedHint == hint ? StudioMacPairingWords.paused : StudioMacPairingWords.gone }
        }
    }

    private func choose(_ computer: StudioDiscoveredComputer?) {
        let scanning = scanRequest != nil || acceptedScan != nil
        invalidateScan(); manualCodeEntry = true; enteredByScan = false
        selected = computer; code = ""; showsCodeField = false; message = scanning ? StudioMacPairingWords.scanExpired : nil
        keypadFocused = computer != nil
    }

    private func editPairingCode(_ text: String) {
        guard selected != nil, codeEnabled, !pairing, dialogs.stage == .idle,
              let digits = StudioPairingCodeEntry.keyboardDigits(text) else { return }
        enteredByScan = false; code = digits; message = nil
        if StudioPairingCodeEntry.isComplete(code) {
            codeFieldFocused = false; showsCodeField = false
            pair()
        }
    }

    private func enter(_ digit: Int) {
        guard selected != nil, codeEnabled, !pairing, dialogs.stage != .settingUp, code.count < 6, (0...9).contains(digit) else { return }
        enteredByScan = false
        code = StudioPairingCodeEntry.normalized(code + String(digit)); message = nil
        if StudioPairingCodeEntry.isComplete(code) { pair() }
    }
    private func removeDigit() {
        guard !pairing, !code.isEmpty else { return }
        code.removeLast()
    }

    private func cancelPairing() {
        invalidateScan(); enteredByScan = false
        generation = UUID(); operation?.cancel(); operation = nil; pairing = false; code = ""
        dialogs.reset()
    }

    private func pair() {
        guard let selected, !pairing, codeEnabled, StudioPairingCodeEntry.isComplete(code) else { return }
        let token = generation, entered = code
        pairing = true; message = nil
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil {
            fixturePair(selected); return // Synthetic presentation never opens a pairing connection.
        }
        #endif
        // The advert's version picks the flow; the authenticated offer confirms v3 (design §2.7).
        if selected.version >= 3 { pairV3(selected, code: entered, token: token) } else { pairV2(selected, code: entered, token: token) }
    }

    /// A Mac on the old protocol (the owner's 1.0.5): it sends its printer; nothing goes to it.
    private func pairV2(_ selected: StudioDiscoveredComputer, code entered: String, token: UUID) {
        let usage = StudioPairingUsage()
        operation = Task { @MainActor in
            defer { if generation == token { pairing = false; operation = nil; code = "" } }
            do {
                var data = try await StudioPairingClient.receive(endpoint: selected.endpoint, sessionID: selected.id, code: entered)
                defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
                try Task.checkCancellation()
                guard generation == token else { return }
                let setup = try StudioSetupBundle.decode(data)
                if let printer = device.endpoint, printer.serial != setup.printer.serial {
                    usage.finish(false)
                    message = StudioMacPairingWords.oldMacOtherPrinter; return
                }
                try setup.validateDestination(printer: device.endpoint, controller: controller.configuration)
                usage.finish(save(setup))
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                if (error as? StudioPairingError) != .cancelled { usage.finish(false) }
                if !discovery.computers.contains(where: { $0.id == selected.id }) {
                    choose(nil)
                    message = StudioMacPairingWords.gone
                } else if let pairingError = error as? StudioPairingError {
                    message = StudioMacPairingWords.line(for: pairingError)
                } else {
                    message = error.localizedDescription
                }
            }
        }
    }

    /// A v3 Mac (design §2): the code is proved both ways, the dialogs come next, then this
    /// iPad's printer goes to the Mac sealed and the Mac's setup comes back.
    private func pairV3(_ computer: StudioDiscoveredComputer, code entered: String, token: UUID) {
        let scanned = enteredByScan
        let printer: StudioPrinterHandoff?
        saveMessage = nil
        if usesComputerPrinter { printer = nil }
        else if let handoff = device.handoffPrinter() { printer = handoff }
        else { pairing = false; code = ""; message = StudioMacPairingWords.printerFirst; return }
        let ownSerial = printer?.serialSHA256, pin = controller.configuration?.certificateSHA256, name = computer.name
        // A configured computer can prove the same saved printer even when the local session is offline.
        let expectedSerial = printer == nil ? device.endpoint.map { StudioControllerConfiguration.sha256(Data($0.serial.utf8)) } : nil
        let gate = dialogs, run = dialogs.begin()
        let usage = StudioPairingUsage()
        operation = Task { @MainActor in
            defer { if generation == token { pairing = false; operation = nil; code = ""; if gate.stage == .checking { gate.stage = .idle } } }
            do {
                _ = try await StudioPairingClient.pairV3(endpoint: computer.endpoint, sessionID: computer.id, code: entered, printer: printer,
                    decide: { offer in
                        if let expectedSerial, expectedSerial != offer.printerSerialSHA256 {
                            await MainActor.run { saveMessage = StudioSetupError.differentPrinter.localizedDescription }
                            return .cancel(timedOut: false)
                        }
                        return await gate.decide(StudioMacPairingRules.dialogs(for: offer, ownSerialSHA256: ownSerial, pairedPin: pin, macName: name),
                                          switchesPrinter: StudioMacPairingRules.switchesPrinter(offer: offer, ownSerialSHA256: ownSerial))
                    },
                    progress: { progress in
                        guard progress == .handedOff else { return }
                        Task { @MainActor in gate.settingUp(run: run) }
                    },
                    accept: { data in
                        try await acceptV3(StudioSetupBundle.decode(data), printer: printer, allowNewMac: gate.confirmedNewMac, token: token)
                        await usage.finish(true)
                    })
                guard generation == token else { return }
                StudioPairingVersionMemory.rememberV3(); failedHint = nil; dialogs.stage = .idle
            } catch {
                gate.reset()
                guard generation == token, !Task.isCancelled else { return }
                dialogs.stage = .idle
                let failure = error as? StudioPairingV3Failure ?? .invalidResponse
                // A deliberate decline/cancel leaves the attempt without an error.
                // Rejecting an unexpected printer is a validation failure.
                if failure != .cancelled && (failure != .declined(timedOut: false) || saveMessage != nil) {
                    usage.finish(false)
                }
                if failure == .wrongCode { failedHint = computer.macHint }
                if failure == .unavailable, !discovery.computers.contains(where: { $0.id == computer.id }) {
                    // The Mac moved on to a new code (or went away): followed by its hint.
                    if let next = StudioMacPairingRules.successor(of: computer, in: discovery.computers) {
                        choose(next); message = scanned ? StudioMacPairingWords.scanExpired : StudioMacPairingWords.newCode
                    } else { choose(nil); message = StudioMacPairingWords.gone }
                    return
                }
                if let saveMessage { message = saveMessage; self.saveMessage = nil; return }
                message = StudioMacPairingWords.line(for: failure, scanned: scanned)
            }
        }
    }

    /// The Mac's setup bundle: exactly the printer handed over, then saved as any setup is.
    private func acceptV3(_ setup: StudioSetupBundle, printer: StudioPrinterHandoff?, allowNewMac: Bool, token: UUID) throws {
        guard generation == token else { throw StudioPairingV3Failure.cancelled }
        try setup.validateHandoff(printer)
        do { try setup.validateDestination(printer: device.endpoint, controller: controller.configuration, allowNewMac: allowNewMac) }
        catch { saveMessage = error.localizedDescription; throw error }
        guard save(setup, allowNewMac: allowNewMac) else {
            saveMessage = message
            throw StudioPairingV3Failure.setupRefused
        }
    }

    #if targetEnvironment(simulator)
    /// Screen tests: what a pairing shows, without a connection. STUDIO_UI_TEST_PAIRING_V3 picks
    /// the outcome for a v3 Mac: "switch", "new-mac", "setting-up" or "failed:<reason>".
    private func fixturePair(_ computer: StudioDiscoveredComputer) {
        let outcome = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_PAIRING_V3"] ?? ""
        guard computer.version >= 3, !outcome.isEmpty else {
            pairing = false; code = ""; failedHint = computer.macHint
            message = StudioMacPairingWords.wrongCode
            return
        }
        let token = generation
        _ = dialogs.begin()
        operation = Task { @MainActor in
            defer { if generation == token { pairing = false; operation = nil; code = "" } }
            try? await Task.sleep(for: .milliseconds(400))
            guard generation == token else { return }
            if outcome == "switch" || outcome == "new-mac" {
                let dialog: StudioPairingDialog = outcome == "switch" ? .switchPrinter : .newMac(name: computer.name)
                let decision = await dialogs.decide([dialog], switchesPrinter: outcome == "switch")
                guard generation == token else { return }
                if case .cancel(let timedOut) = decision {
                    dialogs.stage = .idle; message = timedOut ? StudioMacPairingWords.dialogClosed : nil; return
                }
                dialogs.stage = .settingUp
            } else if outcome == "saved", let fixture = StudioPhoneReceivedSetupFixture.current,
                      fixture.owns(device: device, controller: controller) {
                dialogs.stage = .idle
                if code != "381042" {
                    failedHint = computer.macHint; message = StudioMacPairingWords.wrongCode; return
                }
                let handoff = device.handoffPrinter()
                guard usesComputerPrinter || handoff != nil else { message = StudioMacPairingWords.printerFirst; return }
                do { try acceptV3(fixture.setup, printer: usesComputerPrinter ? nil : handoff, allowNewMac: false, token: token) }
                catch { message = error.localizedDescription }
            } else if outcome == "setting-up" {
                dialogs.stage = .settingUp
            } else if outcome.hasPrefix("failed:"), let reason = StudioPairingFailedReason(rawValue: String(outcome.dropFirst(7))) {
                dialogs.stage = .settingUp
                try? await Task.sleep(for: .milliseconds(600))
                guard generation == token else { return }
                dialogs.stage = .idle; message = StudioMacPairingWords.line(for: reason)
            } else {
                dialogs.stage = .idle; message = StudioMacPairingWords.wrongCode
            }
        }
    }
    #endif

    /// Saves what the Mac handed over and connects. No confirmation in between:
    /// the owner chose this Mac and typed its code.
    @discardableResult private func save(_ setup: StudioSetupBundle, allowNewMac: Bool = false) -> Bool {
        #if targetEnvironment(simulator)
        let receivedFixture = StudioPhoneReceivedSetupFixture.current.flatMap {
            $0.owns(device: device, controller: controller) ? $0 : nil
        }
        guard !StudioConnectionSetup.isUITestSession || receivedFixture != nil else { return false }
        #else
        guard !StudioConnectionSetup.isUITestSession else { return false }
        #endif
        do {
            #if targetEnvironment(simulator)
            if let receivedFixture {
                try StudioSetupTransaction.save(setup, device: device, controller: controller,
                    routeStore: receivedFixture.routes, recordStore: receivedFixture.records, allowNewMac: allowNewMac)
            } else { try StudioSetupTransaction.save(setup, device: device, controller: controller, allowNewMac: allowNewMac) }
            #else
            try StudioSetupTransaction.save(setup, device: device, controller: controller, allowNewMac: allowNewMac)
            #endif
            waitingSetup = nil; waitingAllowsNewMac = false; route = setup.remote; selected = nil; message = nil
            pairsMac = false; macShortcut = false; awayAfterPrinter = false
            discovery.stop(); checkConnection(userInitiated: false)
            return true
        } catch {
            // Keep the setup for an explicit retry. The computer receives no success receipt for a failed save.
            waitingSetup = setup; waitingAllowsNewMac = allowNewMac; message = error.localizedDescription
            return false
        }
    }

    private func checkConnection(userInitiated: Bool = true) {
        guard !applying, !StudioConnectionSetup.isUITestSession else { return }
        guard !blocked else { message = recoveryError.localizedDescription; return }
        let checkID = UUID()
        connectionCheckID = checkID
        applying = true
        message = nil
        Task {
            let result = await StudioConnectionSetup.check(device: device, controller: controller, userInitiated: userInitiated)
            guard connectionCheckID == checkID else { return }
            connectionCheckID = nil
            applying = false
            message = result
        }
    }
}

// MARK: Manual

struct StudioConnectionManual: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject var controller: StudioControllerStore
    let openAutomatic: () -> Void
    /// A further printer: no Mac, no setup file.
    var further = false
    var adding = false
    /// Whether the list already has the printer with this serial number.
    var isListed: (String) -> Bool = { _ in false }
    private enum Field: Hashable { case host, code, serial }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var focused: Field?
    @State private var host = ""
    @State private var serial = ""
    @State private var accessCode = ""
    @State private var attempted = false
    @State private var importing = false
    @State private var applying = false
    @State private var message: String?
    /// First setup without a Mac: the printers on this Wi-Fi, so only the code is typed
    /// (owner, 13 Nov 2026: "so easy my mom can do it").
    @StateObject private var finder = StudioPrinterFinder()
    private var findsPrinters: Bool { !further && device.endpoint == nil }
    @State private var lookingFor: StudioPrinterEndpoint?

    /// No credentials go into discovery. The owner must review and submit a
    /// changed address through the existing idle, identity and TLS checks.
    @ViewBuilder private func addressRecovery(_ printer: StudioPrinterEndpoint) -> some View {
        let matchesDraft = serial.trimmingCharacters(in: .whitespacesAndNewlines) == printer.serial
        Button {
            focused = nil
            lookingFor = printer
            finder.start()
        } label: {
            Label(finder.searching ? "Finding printer…" : "Find this printer’s address", systemImage: "magnifyingglass")
                .frame(minHeight: StudioSize.minimumTarget)
        }
        .disabled(finder.searching || !matchesDraft || device.isBusy)
        .accessibilityIdentifier("connection.findAddress")
        if let target = lookingFor, matchesDraft, target == printer, !finder.searching {
            if let result = StudioConnectionSetup.recoveredHost(for: target, current: device.endpoint, found: finder.found) {
                if result == host {
                    Text("Found at the address below.").studioFont(.footnote)
                        .accessibilityIdentifier("connection.addressCurrent")
                } else {
                    Button("Use " + result + " for printer ending in " + printer.serialSuffix) {
                        guard device.endpoint == target, serial.trimmingCharacters(in: .whitespacesAndNewlines) == target.serial else { return }
                        host = result
                    }
                    .buttonStyle(StudioConnectionWideButton())
                    .accessibilityIdentifier("connection.useAddress")
                }
            } else if finder.blocked {
                StudioConnectionCard { StudioPrinterFinderEmpty(finder: finder, identifier: "connection.address") }
            } else {
                Text("Couldn’t find this printer. Join its network, then search again or enter the address from its screen.")
                    .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                    .accessibilityIdentifier("connection.addressMissing")
            }
        }
    }

    /// Tapping a found printer fills in its address and serial number.
    @ViewBuilder private var foundPrinters: some View {
        if findsPrinters, finder.blocked, finder.found.isEmpty, !finder.searching {
            StudioConnectionCard { StudioPrinterFinderEmpty(finder: finder, identifier: "setup.local") }
        } else if findsPrinters, !finder.found.isEmpty || finder.searching {
            StudioConnectionCard {
                ForEach(Array(finder.found.enumerated()), id: \.element.id) { index, printer in
                    if index > 0 { StudioConnectionDivider() }
                    foundRow(printer)
                }
                if finder.searching {
                    if !finder.found.isEmpty { StudioConnectionDivider() }
                    HStack(spacing: 12) {
                        StudioPrinterSearchSymbol(found: !finder.found.isEmpty)
                        Text("Looking for printers on this Wi-Fi…").studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    }
                    .padding(.horizontal, 18).frame(minHeight: 62)
                    .accessibilityElement(children: .combine).accessibilityIdentifier("setup.local.searching")
                }
            }
        }
    }

    private func foundRow(_ printer: StudioPrinterFinder.Found) -> some View {
        let ending = String(printer.serial.suffix(4))
        let picked = serial.trimmingCharacters(in: .whitespaces) == printer.serial && host == printer.host
        return Button { use(printer) } label: {
            HStack(spacing: 14) {
                Image(systemName: "printer").font(.system(size: 20)).foregroundStyle(StudioColor.textSecondary)
                    .frame(width: 28).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Bambu printer").font(.system(.body, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
                    Text("Serial number ends in " + ending).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                }
                Spacer(minLength: StudioSpace.x8)
                if picked {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(StudioColor.accentText)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 18).frame(minHeight: 62).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Bambu printer, serial number ends in " + ending)
        .accessibilityAddTraits(picked ? .isSelected : [])
        .accessibilityIdentifier("setup.local.found." + ending)
    }

    private func use(_ printer: StudioPrinterFinder.Found) {
        if !serial.isEmpty && serial != printer.serial { accessCode = "" }
        host = printer.host; serial = printer.serial; message = nil
        focused = .code
    }

    // Only user edits invalidate a refusal. Clearing the draft code after
    // submitting must not hide an asynchronous rejection from the printer.
    private func draft(_ field: Binding<String>) -> Binding<String> {
        guard adding else { return field }
        return Binding(get: { field.wrappedValue }, set: { value in
            field.wrappedValue = value
            message = nil; attempted = false
        })
    }

    private var notice: String? { message ?? (!adding || attempted ? device.message : nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            StudioConnectionHeading(title: adding ? "Add a printer" : "Enter your printer’s details",
                                    detail: further ? "For another printer on this Wi-Fi."
                                        : findsPrinters && !finder.found.isEmpty ? "Tap your printer, then type the code shown on its screen."
                                        : "For a printer on this Wi-Fi, without a computer.")
            foundPrinters
            if !adding, let printer = device.endpoint, !device.setupRecoveryRequired, !controller.setupRecoveryRequired {
                addressRecovery(printer)
            }
            StudioConnectionCard {
                field("IP address", hint: host.isEmpty || hostLooksValid ? nil : "Use the form 192.168.1.20", hintID: "device.hint.network") {
                    TextField("192.168.1.20", text: draft($host)).keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityLabel("IP address").accessibilityIdentifier("device.host")
                        .focused($focused, equals: .host).submitLabel(.next).onSubmit { focused = hasSavedCode && !replacesSavedCode ? .serial : .code }
                }
                StudioConnectionDivider()
                if hasSavedCode && !replacesSavedCode {
                    field("Printer access code", hint: nil, hintID: "device.saved-code.hint") {
                        HStack {
                            Label("Saved", systemImage: "checkmark.circle").foregroundStyle(StudioColor.textSecondary)
                                .accessibilityIdentifier("device.saved-code")
                            Spacer()
                            Button("Change") { replacesSavedCode = true; focused = .code }
                                .accessibilityIdentifier("device.change-code")
                        }
                    }
                } else {
                    field("Access code", hint: hasSavedCode && accessCode.isEmpty ? "Saved securely on this " + StudioDeviceWord.name : nil, hintID: "device.saved-code") {
                        SecureField(hasSavedCode ? "Leave blank to use the saved code" : "8 characters", text: draft($accessCode))
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.asciiCapable)
                            .accessibilityLabel("LAN access code").accessibilityIdentifier("device.access-code")
                            .focused($focused, equals: .code).submitLabel(.next).onSubmit { focused = .serial }
                    }
                }
                StudioConnectionDivider()
                field("Serial number", hint: serial.isEmpty || serialLooksValid ? nil : "Letters and numbers only", hintID: "device.hint.number") {
                    TextField("Enter exactly as shown on the printer", text: draft($serial)).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().accessibilityLabel("Serial number").accessibilityIdentifier("device.serial")
                        .focused($focused, equals: .serial).submitLabel(.go).onSubmit { connect() }
                }
            }
            .disabled(adding && device.isBusy)
            VStack(alignment: .leading, spacing: 4) {
                Text("On the printer’s screen").font(.system(.subheadline, weight: .semibold)).foregroundStyle(StudioColor.textPrimary)
                Text(StudioPrinterSetupHelp.findDetails)
                    .accessibilityIdentifier("setup.local.help.step.1")
                Text("Settings › Device: the serial number.").accessibilityIdentifier("setup.local.help.step.2")
            }
            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(StudioColor.panelBorder, lineWidth: 1))

            HStack(spacing: StudioSpace.x12) {
                if adding && device.isBusy {
                    StudioCancelPrinterAddition(device: device) { message = nil; attempted = false }
                } else if !adding && StudioPrinterConnectionAction.hasConnection(device: device, controller: controller) {
                    Button("Disconnect") {
                        StudioPrinterConnectionAction.disconnect(device: device, controller: controller); attempted = false
                    }
                    .buttonStyle(StudioConnectionWideButton()).accessibilityIdentifier("device.disconnect")
                }
                Button(action: connect) {
                    HStack(spacing: StudioSpace.x8) {
                        if device.isBusy { ProgressView().tint(StudioColor.textDisabled) }
                        Text(device.isBusy ? "Connecting…" : StudioDevicePresentation.connectionAction(
                            endpoint: device.endpoint, name: device.endpoint?.name ?? "", host: host, serial: serial,
                            accessCodeChanged: !accessCode.isEmpty))
                    }
                }
                .buttonStyle(StudioConnectionWideButton(primary: true))
                .disabled(device.isBusy || host.isEmpty || serial.isEmpty)
                .keyboardShortcut(.defaultAction).accessibilityIdentifier("device.connect")
            }
            if device.endpoint != nil || attempted { progress }
            if !further {
            VStack(spacing: 2) {
                Button("Use a setup file from Polyform Slicer Companion…") { importing = true }
                    .foregroundStyle(StudioColor.textSecondary).frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                    .disabled(applying).accessibilityIdentifier("remote.importPairing")
                if !StudioPhoneLaunch.isPhone || device.endpoint != nil {
                    Button("Back to connection", action: openAutomatic)
                        .frame(minHeight: StudioSize.minimumTarget).accessibilityIdentifier("setup.automatic")
                } else {
                HStack(spacing: 4) {
                    Text("To find printers or pair Companion, choose").foregroundStyle(StudioColor.textSecondary)
                    Button("Automatic", action: openAutomatic).fontWeight(.semibold).foregroundStyle(StudioColor.accentText)
                        .frame(minHeight: StudioSize.minimumTarget).contentShape(Rectangle())
                        .accessibilityIdentifier("setup.automatic")
                }
                .frame(minHeight: StudioSize.minimumTarget)
                }
            }
            .studioFont(.body).frame(maxWidth: .infinity)
            }
        }
        .studioNotice(notice, tone: .failure, identifier: "device.form.message",
                      action: notice.map(StudioLocalNetworkSettings.isPermissionMessage) == true
                          ? .init(title: "Open Settings", identifier: "device.form.openSettings") { StudioLocalNetworkSettings.open() } : nil,
                      dismiss: message != nil ? { message = nil } : nil)
        .onAppear {
            host = device.endpoint?.host ?? ""; serial = device.endpoint?.serial ?? ""
            if findsPrinters { finder.start() }
        }
        .onChange(of: device.phase) { _, phase in
            if phase == .connected, attempted, !further { openAutomatic() }
        }
        .onDisappear { accessCode = ""; finder.stop() }
        // The only printer found, and nothing typed yet: it is the one.
        .onChange(of: finder.searching) { _, searching in
            if !searching, findsPrinters, finder.found.count == 1, host.isEmpty, serial.isEmpty { use(finder.found[0]) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .data]) { result in
            switch result {
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { message = "The setup file couldn’t be opened. Try choosing it again." }
            case .success(let url): importSetup(url)
            }
        }
    }

    // MARK: Fields

    private var hostLooksValid: Bool {
        let parts = host.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
    }
    private var serialLooksValid: Bool {
        let value = serial.trimmingCharacters(in: .whitespaces)
        return value.count >= 8 && value.allSatisfy { $0.isLetter || $0.isNumber }
    }
    @State private var replacesSavedCode = false

    private var hasSavedCode: Bool {
        device.savedAccessCodeAvailable && serial.trimmingCharacters(in: .whitespacesAndNewlines) == device.endpoint?.serial
    }

    private func field<Content: View>(_ title: String, hint: String?, hintID: String, @ViewBuilder content: () -> Content) -> some View {
        let label = Text(title).font(.system(.body, weight: .medium)).foregroundStyle(StudioColor.textPrimary).accessibilityHidden(true)
        let value = VStack(alignment: .leading, spacing: 3) {
            content().font(.body)
            if let hint {
                Text(hint).studioFont(.caption).foregroundStyle(StudioColor.textSecondary).accessibilityIdentifier(hintID)
            }
        }
        // At the largest text sizes a label beside its field leaves the field no room.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 14))
        return layout {
            if dynamicTypeSize.isAccessibilitySize { label } else { label.frame(width: 136, alignment: .leading) }
            value
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18).padding(.vertical, 12).frame(minHeight: 62)
    }

    /// Connected or not: the same words as everywhere else.
    private var progress: some View {
        let connection = StudioPrinterConnectionAction.presentation(device: device, controller: controller)
        return HStack(spacing: 8) {
            StudioStatusDot(connection: connection.level)
            Text(connection.summary).accessibilityIdentifier("device.form.phase")
            if let detail = connection.detail {
                Text(detail.explanation).accessibilityIdentifier("connection.route")
            }
        }
        .studioFont(.body).foregroundStyle(StudioColor.textSecondary).padding(.leading, 4)
    }

    // MARK: Actions

    private func connect() {
        guard !device.isBusy else { return }
        // The printer's own name is kept; the code is always remembered (Forget this printer removes it).
        message = StudioConnectionSetup.submitPrinter(device: device, controller: controller,
            name: device.endpoint?.name ?? "", host: host, serial: serial, accessCode: accessCode, isListed: isListed)
        attempted = message == nil
        if attempted { accessCode = ""; focused = nil }
    }

    /// A setup file exported by Companion, for networks where the Mac cannot be found.
    private func importSetup(_ url: URL) {
        let startedAt = Date()
        var pairingUsage: StudioPairingUsage?
        var legacyRouteOnly = false
        message = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= StudioSetupBundle.maximumBytes else {
                throw StudioSetupError.invalidFile
            }
            let data = try Data(contentsOf: url)
            guard !StudioConnectionSetup.isUITestSession else { return }
            if let setup = try? StudioSetupBundle.decode(data) {
                pairingUsage = StudioPairingUsage(startedAt: startedAt)
                try StudioSetupTransaction.save(setup, device: device, controller: controller)
                pairingUsage?.finish(true)
                finishImport()
            } else {
                let legacy = try StudioRemoteAccess.decode(data)
                legacyRouteOnly = true
                guard let printer = device.endpoint, let configuration = controller.configuration else { throw StudioSetupError.invalidFile }
                try legacy.validate(controller: configuration)
                try legacy.validate(printerHost: printer.host, serial: printer.serial)
                let intent = try StudioConnectionSettingsActions.changeRoute(device: device, controller: controller) {
                    try StudioRemoteAccessKeychain.save(legacy)
                }
                applying = true
                Task {
                    defer { applying = false }
                    await StudioConnectionSettingsActions.resume(intent, device: device, controller: controller)
                    openAutomatic()
                }
            }
        } catch {
            if !legacyRouteOnly && !StudioConnectionSetup.isUITestSession {
                (pairingUsage ?? StudioPairingUsage(startedAt: startedAt)).finish(false)
            }
            message = (error as? StudioSetupError)?.localizedDescription ?? StudioSetupError.invalidFile.localizedDescription
        }
    }

    private func finishImport() {
        applying = true
        Task {
            defer { applying = false }
            message = await StudioConnectionSetup.check(device: device, controller: controller, userInitiated: false)
            if message == nil { openAutomatic() }
        }
    }
}

/// Separate from the pairing generation: choosing a different Mac invalidates camera callbacks too.
private struct StudioPairingScanRequest: Identifiable {
    let id: UUID
    let sessionID: String
}

/// Phone-only presentation; the parent's code admission and editing actions remain authoritative.
private struct StudioPhonePairingCodeIndicators: View {
    let code: String
    let pairing: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title2) private var pointSize: CGFloat = 26

    var body: some View {
        let columns = dynamicTypeSize.isAccessibilitySize ? 3 : 6
        VStack(spacing: 8) {
            ForEach(0..<(6 / columns), id: \.self) { row in
                HStack(spacing: 6) {
                    ForEach(0..<columns, id: \.self) { column in cell(row * columns + column) }
                }
            }
        }
        .frame(maxWidth: .infinity).studioErased()
    }

    private func cell(_ index: Int) -> some View {
        let digits = Array(code)
        return Text(index < digits.count ? String(digits[index]) : " ")
            .font(.system(size: pointSize, weight: .medium)).monospacedDigit()
            .foregroundStyle(StudioColor.textPrimary).padding(.vertical, 8)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 54)
            .background(StudioColor.window, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(index == digits.count && !pairing ? StudioColor.accentText : StudioColor.fieldBorder,
                              lineWidth: index == digits.count && !pairing ? 1.5 : 1))
            .studioErased()
    }
}

private struct StudioPhonePairingKeypad: View {
    let canDelete: Bool
    let enter: (Int) -> Void
    let remove: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var pointSize: CGFloat = 21

    var body: some View {
        VStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: 8) {
                    ForEach(1...3, id: \.self) { column in key(row * 3 + column) }
                }
            }
            HStack(spacing: 8) {
                Color.clear.frame(minWidth: StudioSize.minimumTarget, maxWidth: .infinity, minHeight: StudioSize.minimumTarget + 1)
                    .accessibilityHidden(true)
                key(0)
                deleteButton
            }
        }
        .frame(maxWidth: .infinity).studioErased()
    }

    private var deleteButton: some View {
        Button(action: remove) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: "delete.left").resizable().scaledToFit().frame(width: 28, height: 28)
                } else { Text("Delete").studioFont(.body) }
            }
            .foregroundStyle(StudioColor.textSecondary).padding(.vertical, 8)
            .frame(minWidth: StudioSize.minimumTarget, maxWidth: .infinity, minHeight: StudioSize.minimumTarget + 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!canDelete)
        .accessibilityLabel("Delete").accessibilityIdentifier("pairing.key.delete").studioErased()
    }

    private func key(_ digit: Int) -> some View {
        Button { enter(digit) } label: {
            Text("\(digit)").font(.system(size: pointSize, weight: .medium)).foregroundStyle(StudioColor.textPrimary)
                .padding(.vertical, 8)
                .frame(minWidth: StudioSize.minimumTarget, maxWidth: .infinity, minHeight: StudioSize.minimumTarget + 1)
                .background(StudioColor.control, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain).accessibilityIdentifier("pairing.key.\(digit)").studioErased()
    }
}

#if targetEnvironment(simulator)
/// One explicit offline screen fixture: the real phone composition must admit the real transaction.
/// It never installs authority, starts a connection, or uses Keychain/file persistence.
@MainActor final class StudioPhoneReceivedSetupFixture {
    private(set) static var current: StudioPhoneReceivedSetupFixture?
    let session: UUID
    let setup: StudioSetupBundle
    let routes = Routes()
    let records = StudioConnectionRecoveryMemory()
    private let marker = StudioSetupMemoryRecovery()
    private let printerCredentials = StudioPrinterMemoryCredentials()
    private let endpoints = StudioPrinterMemoryEndpoint()
    private let controllerCredentials = StudioControllerMemoryCredentials()
    private let ledger = StudioControllerMemoryPersistence()
    private let modelHistory: StudioModelRestrictionHistory
    private var transportRequests = 0
    private var controllerRequests = 0

    lazy var device = StudioDeviceStore(credentials: printerCredentials, endpoints: endpoints, makeTransport: { [weak self] in
        self?.transportRequests += 1
        if Self.verifiesDiscoveredPrinter, let setup = self?.setup { return StudioDeviceFixtureTransport(pairingSetup: setup) }
        if Self.beginsWithLocalPrinter { return StudioDeviceFixtureTransport(name: "phase3-idle") }
        return StudioUnavailableAutomaticTransport()
    }, setupRecovery: marker, modelHistory: modelHistory)
    lazy var controller = StudioControllerStore(credentials: controllerCredentials, persistence: ledger,
        modelHistory: modelHistory, makeClient: { [weak self] _, _ in
            self?.controllerRequests += 1
            throw StudioControllerError.unavailable
        }, setupRecovery: marker)

    static var beginsWithLocalPrinter: Bool {
        ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SAVED_LOCAL_UPGRADE"] == "1"
    }

    static var verifiesDiscoveredPrinter: Bool {
        StudioDeviceUIFixture.activeName == "first-local-setup"
    }

    static var startsWithReceivedSetup: Bool {
        StudioPhoneLaunch.isPhone && ProcessInfo.processInfo.environment["STUDIO_UI_TEST_PHONE_RECEIVED_SETUP"] == "1"
    }

    private static var guidedCompanion: Bool {
        ProcessInfo.processInfo.environment["STUDIO_UI_TEST_GUIDED_COMPANION"] == "1"
    }

    static func makeIfRequested(session: UUID?, modelHistory: StudioModelRestrictionHistory) -> StudioPhoneReceivedSetupFixture? {
        let environment = ProcessInfo.processInfo.environment
        guard let session, environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) == session,
              startsWithReceivedSetup || beginsWithLocalPrinter || guidedCompanion else { return nil }
        if let current, current.session == session { return current }
        do {
            let fixture = try StudioPhoneReceivedSetupFixture(session: session, modelHistory: modelHistory)
            current = fixture; return fixture
        } catch { preconditionFailure("The offline received-setup fixture could not be created") }
    }

    private init(session: UUID, modelHistory: StudioModelRestrictionHistory) throws {
        self.session = session; self.modelHistory = modelHistory
        setup = try StudioSetupBundle.decode(JSONSerialization.data(withJSONObject: Self.payload()))
        if Self.beginsWithLocalPrinter {
            let printer = setup.printer
            try endpoints.saveSetup(printer, reconnect: false)
            try printerCredentials.save(setup.accessCode, serial: printer.serial)
            try printerCredentials.saveEndpoint(printer, serial: printer.serial)
            _ = device.connect(name: printer.name, host: printer.host, serial: printer.serial,
                               accessCode: setup.accessCode, remember: true)
        }
    }

    func owns(device: StudioDeviceStore, controller: StudioControllerStore) -> Bool {
        self.device === device && self.controller === controller
    }

    var savedDescription: String {
        transportRequests == 0 ? "Setup saved in memory; no transport started." : "Setup saved in memory after a simulated printer connection."
    }

    var saved: Bool {
        do {
            let storedPrinter = try endpoints.read(), storedController = try ledger.read()
            let storedCode = try printerCredentials.read(serial: setup.printer.serial)
            let storedToken = try controllerCredentials.read(account: setup.controller.configuration.credentialAccount)
            let storedRecord = try records.read(), expectedRecord = try StudioConnectionRecoveryRecord(setup: setup)
            return device.endpoint == setup.printer && controller.configuration == setup.controller.configuration &&
                storedPrinter == setup.printer && storedController.configuration == setup.controller.configuration &&
                storedCode == setup.accessCode && storedToken == setup.controller.token && routes.value == setup.remote &&
                storedRecord == expectedRecord && marker.marker == nil &&
                transportRequests == (Self.beginsWithLocalPrinter || Self.verifiesDiscoveredPrinter ? 1 : 0) && controllerRequests == 0
        } catch { return false }
    }

    @MainActor final class Routes: StudioSetupRoutePersistence {
        var value: StudioRemoteAccess?
        func read() throws -> StudioRemoteAccess? { value }
        func save(_ value: StudioRemoteAccess) throws { self.value = value }
        func remove() throws { value = nil }
    }

    private static func payload() throws -> [String: Any] {
        let cert = Data(base64Encoded: "MIIDBTCCAe2gAwIBAgIJAPYeWqrx3ZNVMA0GCSqGSIb3DQEBCwUAMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDAeFw0yNjEwMTMwODE5NDBaFw0yNjEwMjAwODE5NDBaMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAK8f44XgAqSm0cxNBBd4eSwh2mUY1w2xT34zYVLnuf4yk7gbpoHKHa4O8LcTtuUag9Nc7AKVEeIbea753SOss6dku/pEGSvKdc7rhBedRYtbz13a9EcI3GtZcB4Rg1h/0w4/+gT4c0bHxlOVNmsvxeG5O1G3tBiyUlHI1TqV87SMHDWkTekhJJ3YlZa7N+ynVp3wouzdAZWxY6+iFTREyj9RCbez9evYcE5qaY6MEwbG/uKh3BR2U1wmACQyQf1H9aAmiowEGvzAwxGf/+aziOrxZ0Uiv+QczrfN0fG/W+KFWhBJmabUcczt+GNqmaqUM4K6fko6uOFjgWEtPWuJax0CAwEAAaNOMEwwGgYDVR0RBBMwEYIPY29udHJvbGxlci50ZXN0MBMGA1UdJQQMMAoGCCsGAQUFBwMBMAsGA1UdDwQEAwIFoDAMBgNVHRMBAf8EAjAAMA0GCSqGSIb3DQEBCwUAA4IBAQB0QtSsAXX2qLGHair7NIBLkqKvU6/GZZmcs4y1nnlfIdc71blpZaoDGqVKjCXGJszU+oBnRSmX+LT9tNuw3VAKv7rlnaKkH7b9EWTit4gxeTS0S+UOCpWt8rUjjajUFMHNBTXJLBQjKt34YNrwhpjEQet54ibs48FzqWZmMNqpVz2ufEEHj/KIaPKcqyU814g0u7PSCo434R0Vdb1YnF3kXFeNVuSYIbXDoityqTfIrixfOFcNBv6ubMlKZD2JyPUskgL/TN2sOkcE6rccqDPNyawbdGmHwFw7spe/1cGn9tqaJgQxrx6Cl6YJaVnAPlLRvuEINQ0EGLrXQiUpc709")!
        let pin = StudioControllerConfiguration.sha256(cert)
        let host: String, serial: String
        if verifiesDiscoveredPrinter {
            guard let printer = StudioPrinterFinder.testFixture?.first else { throw StudioSetupError.invalidFile }
            host = printer.host; serial = printer.serial
        } else {
            host = "192.168.1.11"; serial = "31BTEST000001"
        }
        let certificate = "-----BEGIN CERTIFICATE-----\n" + cert.base64EncodedString() + "\n-----END CERTIFICATE-----"
        var remote: [String: Any] = ["schema_version": 2, "proxy_host": "studio.example.com", "proxy_port": 443,
                                     "username": "synthetic-client-0001", "secret": String(repeating: "a", count: 64),
                                     "controller_address": "https://192.168.1.10:9443", "controller_certificate_sha256": pin,
                                     "printer_host": host,
                                     "printer_serial_sha256": StudioControllerConfiguration.sha256(Data(serial.utf8))]
        // Current Mac and Windows Companions issue v3 routes even when they supply
        // the printer themselves. The standalone received-file fixture exercises v2.
        if guidedCompanion || beginsWithLocalPrinter || verifiesDiscoveredPrinter {
            remote["schema_version"] = 3
            remote["relay_username"] = "synthetic-relay-0001"
            remote["relay_secret"] = String(repeating: "b", count: 64)
            remote["gateway_certificate_pem"] = certificate
        }
        return ["schema_version": 1, "kind": "studio_setup",
                "printer": ["name": "Workshop H2C", "host": host, "serial": serial, "access_code": "12345678"],
                "controller": ["schema_version": 1, "address": "https://192.168.1.10:9443",
                               "certificate_pem": certificate,
                               "certificate_sha256": pin, "token": "synthetic-controller-token"],
                "remote": remote]
    }
}
#endif
