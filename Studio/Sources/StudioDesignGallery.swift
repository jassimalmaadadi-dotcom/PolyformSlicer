import SwiftUI

/// Every redesign component in every state from spec §1.7, on one scrolling page.
/// Opened with the launch argument `-StudioDesignGallery YES` (see `StudioApp`).
/// Identifiers follow `gallery.<component>.<state>`. UI tests use it for
/// screenshots, target-size checks and accessibility audits.
struct StudioDesignGallery: View {
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "StudioDesignGallery") }

    @State private var ax3 = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: StudioSpace.x12) {
                Text("Design gallery")
                    .studioFont(.statValue)
                    .foregroundStyle(StudioColor.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: StudioSpace.x8)
                Text("Show at AX3")
                    .studioFont(.rowLabel)
                    .foregroundStyle(StudioColor.textPrimary)
                    .accessibilityHidden(true)
                StudioSwitch("Show at AX3", isOn: $ax3, identifier: "gallery.ax3")
            }
            .padding(.horizontal, StudioSpace.gutter)
            .frame(minHeight: StudioSize.topBar)
            .background(StudioColor.topBar)
            .overlay(alignment: .bottom) { Rectangle().fill(StudioColor.hairline).frame(height: 1) }
            ScrollView {
                StudioGalleryContent()
                    .padding(StudioSpace.gutter)
                    .modifier(StudioGalleryTextSize(ax3: ax3))
            }
            .accessibilityIdentifier("gallery.scroll")
        }
        .background(StudioColor.app.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

private struct StudioGalleryTextSize: ViewModifier {
    let ax3: Bool
    func body(content: Content) -> some View {
        if ax3 { content.dynamicTypeSize(.accessibility3) } else { content }
    }
}

/// One component's section.
private struct GallerySection<Content: View>: View {
    let title: String
    let symbol: String
    let identifier: String
    @ViewBuilder let content: Content

    var body: some View {
        StudioCard(padding: StudioSpace.cardPaddingDevice) {
            StudioSectionHeader(title, symbol: symbol, style: .plain, height: StudioSize.sectionHeader)
        } content: {
            VStack(alignment: .leading, spacing: StudioSpace.x12) { content }
        }
        .accessibilityIdentifier("gallery.section." + identifier)
    }
}

/// A state label beside its sample; stacked at accessibility text sizes.
private struct GallerySample<Content: View>: View {
    let state: String
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: StudioSpace.x8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: StudioSpace.x16))
        layout {
            Text(state)
                .studioFont(.footnote)
                .foregroundStyle(StudioColor.textMuted)
                .frame(minWidth: dynamicTypeSize.isAccessibilitySize ? nil : 150, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            content
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
        }
    }
}

private struct StudioGalleryContent: View {
    // Value fields
    @State private var layerHeight = 0.20
    @State private var nozzle = 220.0
    @State private var wallLoops = 1.0
    // Switches
    @State private var lampOn = true
    @State private var travelOff = false
    @State private var supportOn = true
    @State private var bareOn = true
    // Segmented
    @State private var speed = "Standard"
    @State private var scope = "Global"
    // Tabs
    @State private var processPage = "Quality"
    @State private var devicePage = "Status"
    // Menus
    @State private var preset = "0.20mm Standard @BBL H2C"
    @State private var placement = "Keep"
    @State private var seam = "Aligned"
    // Form sheet
    @State private var uniform = true
    /// The Form sample's height grows with the text, so its rows are never squeezed.
    @ScaledMetric(relativeTo: .subheadline) private var formSampleHeight: CGFloat = 180
    // Workspace
    @State private var workspace = StudioWorkspace.prepare
    // Tiles
    @State private var selectedTile = "Left"
    @State private var selectedSlot = "A1"
    // Confirm and status
    @State private var confirming: String? = nil
    @State private var failureShown = true
    @State private var lastAction = "None yet"

    private let white = StudioMaterialColors.Value(hex: "#F2F2EE")!
    private let black = StudioMaterialColors.Value(hex: "#1C1C1E")!
    private let green = StudioMaterialColors.Value(hex: "#00AE42")!
    private let orange = StudioMaterialColors.Value(hex: "#F07C4A")!

    var body: some View {
        VStack(alignment: .leading, spacing: StudioSpace.x16) {
            Text("Last action: " + lastAction)
                .studioFont(.footnote)
                .foregroundStyle(StudioColor.textMuted)
                .accessibilityIdentifier("gallery.lastAction")
            colours
            typeScale
            sectionHeaders
            valueFields
            menuFields
            menuValues
            switches
            formSheet
            segmented
            underlineTabs
            toolButtons
            cards
            canvasChrome
            splitButtons
            capsuleButtons
            workspaceTabs
            tiles
            filamentChips
            resetButtons
            confirmRows
            inlineStatus
        }
    }

    private func did(_ text: String) { lastAction = text }

    // MARK: Tokens

    private var colours: some View {
        GallerySection(title: "Colors", symbol: "paintpalette", identifier: "colours") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: StudioSpace.tileGap, alignment: .leading)],
                      alignment: .leading, spacing: StudioSpace.tileGap) {
                ForEach(StudioColor.Token.allCases, id: \.self) { token in
                    HStack(spacing: StudioSpace.x8) {
                        RoundedRectangle(cornerRadius: StudioRadius.chip, style: .continuous)
                            .fill(StudioColor.color(token))
                            .frame(width: 28, height: 28)
                            .overlay(RoundedRectangle(cornerRadius: StudioRadius.chip, style: .continuous)
                                .strokeBorder(StudioColor.fieldBorder, lineWidth: 1))
                            .accessibilityHidden(true)
                        Text(token.rawValue)
                            .studioFont(.footnote)
                            .foregroundStyle(StudioColor.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var typeScale: some View {
        GallerySection(title: "Type", symbol: "textformat.size", identifier: "type") {
            ForEach(StudioFont.allCases, id: \.self) { token in
                GallerySample(state: "\(token) · \(token.size.formatted()) pt") {
                    Text(token.usesMonospacedDigits ? "220 °C · 45 %" : "Layer height")
                        .studioFont(token)
                        .foregroundStyle(StudioColor.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: 1.8.1

    private var sectionHeaders: some View {
        GallerySection(title: "Section header", symbol: "rectangle.topthird.inset.filled", identifier: "sectionHeader") {
            GallerySample(state: "plain") {
                StudioSectionHeader("Printer", symbol: "printer", style: .plain) {
                    StudioIconButton("Printer settings", symbol: "gearshape", identifier: "gallery.sectionHeader.plain.settings") {
                        did("Printer settings")
                    }
                }
                .frame(maxWidth: 420)
            }
            GallerySample(state: "band") {
                StudioSectionHeader("Project Filaments", symbol: "circle.grid.2x1", style: .band) {
                    StudioIconButton("Add filament", symbol: "plus", identifier: "gallery.sectionHeader.band.add") { did("Add filament") }
                }
                .frame(maxWidth: 420)
            }
            GallerySample(state: "band, 52 pt") {
                StudioSectionHeader("Process", symbol: "square.stack.3d.up", style: .band, height: StudioSize.processHeader)
                    .frame(maxWidth: 420)
            }
            GallerySample(state: "group") {
                StudioSectionHeader("Layer height", symbol: "rectangle.split.1x2", style: .group)
                    .frame(maxWidth: 420)
            }
        }
    }

    // MARK: 1.8.2

    private var valueFields: some View {
        GallerySection(title: "Value field", symbol: "plusminus", identifier: "valueField") {
            GallerySample(state: "normal") {
                StudioValueField(title: "Layer height", value: $layerHeight, step: 0.04, range: 0.08...0.32,
                                 digits: 2, unit: "mm", identifier: "gallery.valueField.normal")
            }
            GallerySample(state: "focused") {
                StudioValueField(title: "Nozzle temperature", unit: "°C", identifier: "gallery.valueField.focused",
                                 canDecrement: true, canIncrement: true,
                                 onDecrement: { nozzle -= 5 }, onIncrement: { nozzle += 5 },
                                 accessibilityValue: "\(Int(nozzle)) degrees Celsius", focused: true) {
                    Text("\(Int(nozzle))")
                }
            }
            GallerySample(state: "error") {
                StudioValueField(title: "Wall loops", unit: "", identifier: "gallery.valueField.error",
                                 canDecrement: true, canIncrement: true,
                                 onDecrement: { did("Wall loops −") }, onIncrement: { did("Wall loops +") },
                                 accessibilityValue: "1.5", error: "Enter a whole number.") {
                    Text("1.5")
                }
            }
            GallerySample(state: "at minimum") {
                StudioValueField(title: "Wall count", value: $wallLoops, step: 1, range: 1...10,
                                 digits: 0, unit: "", identifier: "gallery.valueField.minimum")
            }
            GallerySample(state: "disabled") {
                StudioValueField(title: "Bed temperature", value: .constant(55), step: 5, range: 0...110,
                                 digits: 0, unit: "°C", identifier: "gallery.valueField.disabled")
                    .disabled(true)
            }
            GallerySample(state: "modified row") {
                HStack(spacing: StudioSpace.rowGap) {
                    Text("Layer height").studioFont(.rowLabel).studioModified(true)
                    StudioResetButton(.value(title: "Layer height"), identifier: "gallery.valueField.modified.reset") {
                        layerHeight = 0.20
                    }
                    StudioValueField(title: "Layer height (changed)", value: $layerHeight, step: 0.04, range: 0.08...0.32,
                                     digits: 2, unit: "mm", identifier: "gallery.valueField.modified")
                }
            }
        }
    }

    // MARK: 1.8.3

    private var menuFields: some View {
        GallerySection(title: "Menu field", symbol: "chevron.down.square", identifier: "menuField") {
            GallerySample(state: "normal (44)") {
                StudioMenuField(title: "Process preset", value: preset, identifier: "gallery.menuField.normal") {
                    Button("0.20mm Standard @BBL H2C") { preset = "0.20mm Standard @BBL H2C" }
                    Button("0.12mm Fine @BBL H2C") { preset = "0.12mm Fine @BBL H2C" }
                }
                .frame(maxWidth: 360)
            }
            GallerySample(state: "setting row (40)") {
                StudioMenuField(title: "Seam position", value: "Aligned", height: StudioSize.menuFieldRow,
                                minWidth: StudioSize.menuFieldRowMinWidth, identifier: "gallery.menuField.row") {
                    Button("Aligned") { did("Aligned") }
                    Button("Nearest") { did("Nearest") }
                }
                .fixedSize()
            }
            GallerySample(state: "modified") {
                StudioMenuField(title: "Sparse infill pattern", value: "Gyroid", height: StudioSize.menuFieldRow,
                                minWidth: StudioSize.menuFieldRowMinWidth, modified: true, identifier: "gallery.menuField.modified") {
                    Button("Grid") { did("Grid") }
                    Button("Gyroid") { did("Gyroid") }
                }
                .fixedSize()
            }
            GallerySample(state: "leading and detail") {
                StudioMenuField(title: "Filament 1", value: "Bambu PLA Basic", detail: "A1 · R",
                                identifier: "gallery.menuField.detail") {
                    StudioFilamentChip(number: 1, color: white, size: 26, materialName: "PLA")
                } items: {
                    Button("Bambu PLA Basic") { did("PLA") }
                    Button("Bambu PETG HF") { did("PETG") }
                }
                .frame(maxWidth: 360)
            }
            GallerySample(state: "disabled") {
                StudioMenuField(title: "Plate type", value: "Textured PEI", identifier: "gallery.menuField.disabled",
                                reason: "Connect a printer to change the plate") {
                    Button("Textured PEI") {}
                }
                .frame(maxWidth: 360)
            }
        }
    }

    // MARK: 1.8.3.1

    private var menuValues: some View {
        GallerySection(title: "Menu value row", symbol: "chevron.up.chevron.down", identifier: "menuValue") {
            GallerySample(state: "selection") {
                StudioMenuValue("Place on cut", selection: $placement,
                                options: [("Keep", "Keep"), ("Flat", "Flat on cut"), ("Upside down", "Upside down")],
                                identifier: "gallery.menuValue.picker")
                    .frame(maxWidth: 400)
            }
            GallerySample(state: "menu content, modified") {
                StudioMenuValueRow("Seam position", value: seam, modified: true, identifier: "gallery.menuValue.menu") {
                    Button("Aligned") { seam = "Aligned" }
                    Button("Nearest") { seam = "Nearest" }
                    Button("Back") { seam = "Back" }
                }
                .frame(maxWidth: 400)
            }
            GallerySample(state: "disabled") {
                StudioMenuValueRow("Plate type", value: "Textured PEI", identifier: "gallery.menuValue.disabled",
                                   reason: "Connect a printer to change the plate") {
                    Button("Textured PEI") {}
                }
                .frame(maxWidth: 400)
            }
        }
    }

    // MARK: 1.9 Form sheet

    private var formSheet: some View {
        GallerySection(title: "Form sheet", symbol: "list.bullet.rectangle", identifier: "formSheet") {
            GallerySample(state: "studioForm") {
                StudioForm {
                    Section {
                        LabeledContent("Width", value: "20.00 mm")
                        Toggle("Uniform scale", isOn: $uniform).tint(StudioColor.accent)
                    } header: {
                        StudioFormHeader("Size")
                    }
                }
                .frame(maxWidth: 420, minHeight: formSampleHeight, maxHeight: formSampleHeight)
                .clipShape(RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            }
        }
    }

    // MARK: Canvas chrome and tool modes

    private var canvasChrome: some View {
        GallerySection(title: "Canvas chrome", symbol: "capsule", identifier: "chrome") {
            GallerySample(state: "studioChrome") {
                HStack(spacing: StudioSpace.x4) {
                    StudioIconButton("Fit", symbol: "viewfinder", identifier: "gallery.chrome.fit") { did("Fit") }
                    StudioBarDivider()
                    StudioIconButton("View", symbol: "cube", identifier: "gallery.chrome.view") { did("View") }
                }
                .padding(.horizontal, StudioSpace.x4)
                .frame(minHeight: StudioCanvasInsets.bottomBarHeight)
                .studioChrome()
                .padding(StudioSpace.x16)
                .background(StudioColor.window, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            }
            GallerySample(state: "mode capsule") {
                StudioModeCapsule(identifier: "gallery.modeCapsule", done: { did("Done") }) {
                    StudioModeLabel("Height", value: "2.5 mm")
                    Button("Perform cut") { did("Perform cut") }
                        .buttonStyle(.studioPrimary)
                        .accessibilityIdentifier("gallery.modeCapsule.perform")
                }
                .padding(StudioSpace.x16)
                .background(StudioColor.window, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            }
        }
    }

    // MARK: 1.7.1

    private var capsuleButtons: some View {
        GallerySection(title: "Capsule buttons", symbol: "capsule.portrait", identifier: "buttons") {
            GallerySample(state: "primary") {
                StudioPrimaryButton("Import model", symbol: "square.and.arrow.down", identifier: "gallery.button.primary") {
                    did("Import model")
                }
            }
            GallerySample(state: "primary, disabled") {
                StudioPrimaryButton("Perform cut", identifier: "gallery.button.disabled", reason: "Place the cut plane first") {
                    did("Perform cut")
                }
            }
            GallerySample(state: "secondary") {
                Button("Cancel") { did("Cancel") }
                    .buttonStyle(.studioSecondary)
                    .accessibilityIdentifier("gallery.button.secondary")
            }
            GallerySample(state: "destructive") {
                Button("Delete plate") { did("Delete plate") }
                    .buttonStyle(.studioDestructive)
                    .accessibilityIdentifier("gallery.button.destructive")
            }
            GallerySample(state: "quiet") {
                Button("How to connect") { did("How to connect") }
                    .buttonStyle(.studioQuiet)
                    .accessibilityIdentifier("gallery.button.quiet")
            }
            GallerySample(state: "pressed") {
                Button("Print") { did("Print") }
                    .buttonStyle(.studioPrimary)
                    .environment(\.studioForcedPressed, true)
                    .accessibilityIdentifier("gallery.button.pressed")
            }
        }
    }

    // MARK: 1.8.4

    private var switches: some View {
        GallerySection(title: "Switch", symbol: "switch.2", identifier: "switch") {
            GallerySample(state: "on") {
                StudioSwitchRow("Lamp", isOn: $lampOn, identifier: "gallery.switch.on").frame(maxWidth: 360)
            }
            GallerySample(state: "off") {
                StudioSwitchRow("Show travel moves", isOn: $travelOff, identifier: "gallery.switch.off").frame(maxWidth: 360)
            }
            GallerySample(state: "modified") {
                StudioSwitchRow("Enable support", isOn: $supportOn, identifier: "gallery.switch.modified", modified: true,
                                onReset: { supportOn = false }, help: "Print supports under overhangs")
                    .frame(maxWidth: 360)
            }
            GallerySample(state: "disabled") {
                StudioSwitchRow("Chamber fan", isOn: .constant(false), identifier: "gallery.switch.disabled",
                                reason: "The printer is offline")
                    .frame(maxWidth: 360)
            }
            GallerySample(state: "bare") {
                StudioSwitch("Advanced", isOn: $bareOn, identifier: "gallery.switch.bare")
            }
        }
    }

    // MARK: 1.8.5

    private var segmented: some View {
        GallerySection(title: "Segmented and pill", symbol: "rectangle.split.3x1", identifier: "segmented") {
            GallerySample(state: "light") {
                StudioSegmented("Print speed", selection: $speed,
                                options: [("Silent", "Silent"), ("Standard", "Standard"), ("Sport", "Sport"), ("Ludicrous", "Ludicrous")],
                                identifierPrefix: "gallery.segmented.light",
                                isEnabled: { $0 != "Ludicrous" },
                                reason: { $0 == "Ludicrous" ? "Not available while the door is open" : nil })
                    .frame(maxWidth: 480)
            }
            GallerySample(state: "pill") {
                StudioPillToggle("Settings scope", selection: $scope, options: [("Global", "Global"), ("Objects", "Objects")],
                                 style: .pill, identifierPrefix: "gallery.segmented.pill")
            }
        }
    }

    // MARK: 1.8.6

    private var underlineTabs: some View {
        GallerySection(title: "Underline tabs", symbol: "underline", identifier: "underlineTabs") {
            GallerySample(state: "sidebar, modified") {
                StudioUnderlineTabs("Process pages", selection: $processPage, tabs: [
                    .init(value: "Quality", title: "Quality", identifier: "gallery.underlineTabs.quality"),
                    .init(value: "Strength", title: "Strength", identifier: "gallery.underlineTabs.strength"),
                    .init(value: "Speed", title: "Speed", modified: true, identifier: "gallery.underlineTabs.speed"),
                    .init(value: "Support", title: "Support", identifier: "gallery.underlineTabs.support"),
                    .init(value: "Others", title: "Others", identifier: "gallery.underlineTabs.others"),
                ])
                .frame(maxWidth: 420)
            }
            GallerySample(state: "device, badge") {
                StudioUnderlineTabs("Device pages", selection: $devicePage, tabs: [
                    .init(value: "Status", title: "Status", identifier: "gallery.underlineTabs.status"),
                    .init(value: "Storage", title: "Storage", identifier: "gallery.underlineTabs.storage"),
                    .init(value: "Firmware", title: "Firmware", identifier: "gallery.underlineTabs.firmware"),
                    .init(value: "Assistant", title: "Assistant", badge: 2, identifier: "gallery.underlineTabs.assistant"),
                ], height: StudioSize.underlineTabDevice)
                .frame(maxWidth: 560)
            }
        }
    }

    // MARK: 1.8.7

    private var toolButtons: some View {
        GallerySection(title: "Tool and icon buttons", symbol: "hammer", identifier: "toolButton") {
            GallerySample(state: "labelled") {
                HStack(spacing: StudioSpace.toolGap) {
                    StudioToolButton("Orient", symbol: "cube.transparent", shortcut: "F", identifier: "gallery.toolButton.normal") {
                        did("Orient")
                    }
                    StudioToolButton("Move", symbol: "arrow.up.and.down.and.arrow.left.and.right", shortcut: "M", active: true,
                                     identifier: "gallery.toolButton.active") { did("Move") }
                    StudioToolButton("Cut", symbol: "scissors", reason: "Select an object first",
                                     identifier: "gallery.toolButton.disabled") { did("Cut") }
                    StudioToolButton("Rotate", symbol: "arrow.clockwise", identifier: "gallery.toolButton.pressed") { did("Rotate") }
                        .environment(\.studioForcedPressed, true)
                    StudioToolButton("Scale", symbol: "arrow.up.left.and.arrow.down.right", identifier: "gallery.toolButton.focused") {
                        did("Scale")
                    }
                    .environment(\.studioForcedFocus, true)
                    StudioToolMenu("Add", symbol: "plus.square", identifier: "gallery.toolButton.menu") {
                        Button("Add model…") { did("Add model") }
                        Button("Add shape") { did("Add shape") }
                    }
                }
                .padding(StudioSpace.x4)
                .background(StudioColor.surface, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            }
            GallerySample(state: "icon and plate edge") {
                HStack(spacing: StudioSpace.x8) {
                    StudioToolButton("Fit", symbol: "viewfinder", size: .icon, identifier: "gallery.toolButton.icon") { did("Fit") }
                    StudioToolButton("Arrange plate", symbol: "square.grid.2x2", size: .plateEdge, shortcut: "A",
                                     identifier: "gallery.toolButton.plateEdge") { did("Arrange plate") }
                    StudioToolButton("Lock plate", symbol: "lock", size: .plateEdge, active: true,
                                     identifier: "gallery.toolButton.plateEdge.active") { did("Lock plate") }
                }
            }
            GallerySample(state: "icon button") {
                HStack(spacing: StudioSpace.x8) {
                    StudioIconButton("Undo", symbol: "arrow.uturn.backward", shortcut: "⌘Z", identifier: "gallery.iconButton.normal") {
                        did("Undo")
                    }
                    StudioIconButton("Redo", symbol: "arrow.uturn.forward", shortcut: "⇧⌘Z", reason: "Nothing to redo",
                                     identifier: "gallery.iconButton.disabled") { did("Redo") }
                    StudioIconButton("Delete", symbol: "trash", tint: StudioColor.dangerText, identifier: "gallery.iconButton.tinted") {
                        did("Delete")
                    }
                    StudioIconButton("Sidebar", symbol: "sidebar.left", identifier: "gallery.iconButton.pressed") { did("Sidebar") }
                        .environment(\.studioForcedPressed, true)
                }
            }
        }
    }

    // MARK: 1.8.8

    private var cards: some View {
        GallerySection(title: "Card and panel", symbol: "rectangle.on.rectangle", identifier: "card") {
            GallerySample(state: "card with header") {
                StudioCard {
                    Text("Control").studioFont(.bodyStrong).foregroundStyle(StudioColor.textPrimary)
                } content: {
                    Text("Device card content").studioFont(.rowLabel).foregroundStyle(StudioColor.textSecondary)
                }
                .frame(maxWidth: 360)
            }
            GallerySample(state: "nozzle panel") {
                StudioCard(padding: StudioSpace.cardPaddingSidebar, radius: StudioRadius.tile, fill: StudioColor.surfaceHeader,
                           bordered: false) {
                    Text("Left · 0.4 mm · Standard").studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary)
                }
                .frame(maxWidth: 360)
            }
            GallerySample(state: "floating panel") {
                Text("Legend panel over the canvas")
                    .studioFont(.rowLabel)
                    .foregroundStyle(StudioColor.textPrimary)
                    .padding(StudioSpace.x12)
                    .studioPanel()
                    .padding(StudioSpace.x12)
                    .background(StudioColor.canvas, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
            }
        }
    }

    // MARK: 1.8.9

    private var splitButtons: some View {
        GallerySection(title: "Split button", symbol: "rectangle.split.2x1", identifier: "splitButton") {
            GallerySample(state: "primary") {
                StudioSplitButton("Slice plate", prominence: .primary, identifier: "gallery.splitButton.primary",
                                  action: { did("Slice plate") }) {
                    Button("Slice all plates") { did("Slice all") }
                }
            }
            GallerySample(state: "neutral") {
                StudioSplitButton("Sliced", prominence: .neutral, identifier: "gallery.splitButton.neutral",
                                  action: { did("Sliced") }) {
                    Button("Export G-code") { did("Export") }
                }
            }
            GallerySample(state: "disabled") {
                StudioSplitButton("Print plate", prominence: .primary, state: .disabled(reason: "Slice the plate first"),
                                  identifier: "gallery.splitButton.disabled", action: { did("Print plate") }) {
                    Button("Print all plates") {}
                }
            }
            GallerySample(state: "pressed") {
                StudioSplitButton("Print plate", prominence: .primary, identifier: "gallery.splitButton.pressed",
                                  action: { did("Print plate") }) {
                    Button("Send to printer") {}
                }
                .environment(\.studioForcedPressed, true)
            }
            GallerySample(state: "progress") {
                StudioSplitButton("Slice plate", prominence: .primary,
                                  state: .progress(fraction: 0.45, label: "Slicing", cancel: { did("Cancel slicing") }),
                                  identifier: "gallery.splitButton.progress", action: {}) { EmptyView() }
            }
            GallerySample(state: "progress, unknown") {
                StudioSplitButton("Slice plate", prominence: .primary,
                                  state: .progress(fraction: nil, label: "Slicing", cancel: { did("Cancel slicing") }),
                                  identifier: "gallery.splitButton.indeterminate", action: {}) { EmptyView() }
            }
        }
    }

    // MARK: 1.8.10

    private var workspaceTabs: some View {
        GallerySection(title: "Workspace tabs", symbol: "menubar.rectangle", identifier: "workspaceTabBar") {
            GallerySample(state: "online") {
                StudioWorkspaceTabBar(selection: workspace, tabs: galleryTabs(.online), select: { workspace = $0 },
                                      identifierPrefix: "gallery.workspaceTabBar.online")
                    .background(StudioColor.topBar)
            }
            GallerySample(state: "attention") {
                StudioWorkspaceTabBar(selection: .device, tabs: galleryTabs(.attention), select: { did("Workspace \($0.rawValue)") },
                                      identifierPrefix: "gallery.workspaceTabBar.attention")
                    .background(StudioColor.topBar)
            }
            GallerySample(state: "offline, blocked") {
                StudioWorkspaceTabBar(selection: .prepare, tabs: galleryTabs(.offline), select: { _ in },
                                      reason: "Finish slicing first", identifierPrefix: "gallery.workspaceTabBar.blocked")
                    .background(StudioColor.topBar)
            }
            GallerySample(state: "status dots") {
                HStack(spacing: StudioSpace.x16) {
                    ForEach([("online", StudioStatusDot.State.online), ("offline", .offline), ("attention", .attention)], id: \.0) { item in
                        HStack(spacing: StudioSpace.x8) {
                            StudioStatusDot(item.1)
                            Text(item.0).studioFont(.footnote).foregroundStyle(StudioColor.textPrimary)
                        }
                    }
                }
            }
        }
    }

    private func galleryTabs(_ status: StudioStatusDot.State) -> [StudioWorkspaceTabBar.Tab] {
        [.init(workspace: .prepare, symbol: "cube"),
         .init(workspace: .preview, symbol: "square.stack.3d.up"),
         .init(workspace: .device, symbol: "display", status: status)]
    }

    // MARK: 1.8.11

    private var tiles: some View {
        GallerySection(title: "Tile", symbol: "square.grid.2x2", identifier: "tile") {
            GallerySample(state: "temperature") {
                HStack(spacing: StudioSpace.tileGap) {
                    ForEach(["Left", "Bed"], id: \.self) { name in
                        StudioTile(selected: selectedTile == name, height: StudioSize.temperatureTile,
                                   identifier: "gallery.tile." + (selectedTile == name ? "selected" : "normal"),
                                   action: { selectedTile = name }) {
                            temperatureFace(name, value: name == "Left" ? "220°" : "55°")
                        }
                        .accessibilityLabel(name == "Left" ? "Left nozzle" : "Bed")
                        .accessibilityValue(name == "Left" ? "220 degrees, target 220" : "55 degrees, target 55")
                        .frame(width: 150)
                    }
                    StudioTile(height: StudioSize.temperatureTile, identifier: "gallery.tile.disabled",
                               reason: "The printer is offline", action: { did("Chamber") }) {
                        temperatureFace("Chamber", value: "—")
                    }
                    .accessibilityLabel("Chamber")
                    .frame(width: 150)
                    StudioTile(height: StudioSize.temperatureTile, identifier: "gallery.tile.static", action: nil) {
                        temperatureFace("Right", value: "0°")
                    }
                    .frame(width: 150)
                }
            }
            GallerySample(state: "slot") {
                HStack(spacing: StudioSpace.tileGap) {
                    ForEach([("A1", white), ("A2", black)], id: \.0) { slot in
                        StudioTile(selected: selectedSlot == slot.0, height: StudioSize.slotTile,
                                   identifier: "gallery.tile.slot." + slot.0.lowercased(), action: { selectedSlot = slot.0 }) {
                            VStack(spacing: StudioSpace.x4) {
                                StudioFilamentChip(number: slot.0 == "A1" ? 1 : 2, color: slot.1, size: 32, materialName: "PLA")
                                Text(slot.0).studioFont(.rowLabel)
                                Text("PLA").studioFont(.caption).foregroundStyle(StudioColor.textMuted)
                            }
                        }
                        .accessibilityLabel("Slot " + slot.0)
                        .accessibilityValue("PLA")
                        .frame(width: 110)
                    }
                }
            }
        }
    }

    private func temperatureFace(_ name: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).studioFont(.caption).foregroundStyle(StudioColor.textMuted)
            Text(value).studioFont(.tileValue)
            Text("target " + value).studioFont(.caption).foregroundStyle(StudioColor.textMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 1.8.12

    private var filamentChips: some View {
        GallerySection(title: "Filament chip", symbol: "circle.hexagongrid", identifier: "filamentChip") {
            GallerySample(state: "light, dark, colors") {
                HStack(spacing: StudioSpace.x12) {
                    StudioFilamentChip(number: 1, color: white, materialName: "PLA")
                    StudioFilamentChip(number: 2, color: black, materialName: "PETG")
                    StudioFilamentChip(number: 3, color: green, materialName: "PLA")
                    StudioFilamentChip(number: 4, color: orange, materialName: "ABS")
                }
            }
            GallerySample(state: "26 · 20 · 16") {
                HStack(spacing: StudioSpace.x12) {
                    StudioFilamentChip(number: 1, color: green, size: StudioSize.swatchLarge)
                    StudioFilamentChip(number: 1, color: green, size: StudioSize.swatchMedium)
                    StudioFilamentChip(number: 1, color: green, size: StudioSize.swatchSmall)
                    StudioFilamentChip(number: 2, color: white, size: StudioSize.swatchSmall)
                    StudioFilamentChip(number: 3, color: black, size: StudioSize.swatchSmall)
                }
            }
            GallerySample(state: "AMS spools (round)") {
                HStack(spacing: StudioSpace.x12) {
                    SpoolDisc(colors: ["F2F2EEFF"]).frame(width: 26, height: 26)
                    SpoolDisc(colors: ["00AE42FF", "F07C4AFF", "1C1C1EFF"], type: 1).frame(width: 26, height: 26)
                    SpoolDisc(colors: []).frame(width: 26, height: 26)
                }
                .accessibilityHidden(true)
            }
        }
    }

    // MARK: 1.8.13

    private var resetButtons: some View {
        GallerySection(title: "Reset", symbol: "arrow.counterclockwise", identifier: "resetButton") {
            GallerySample(state: "value") {
                StudioResetButton(.value(title: "Layer height"), identifier: "gallery.resetButton.value") { did("Reset layer height") }
            }
            GallerySample(state: "preset") {
                StudioResetButton(.preset, identifier: "gallery.resetButton.preset") { did("Discard preset changes") }
            }
            GallerySample(state: "preset, nothing changed") {
                StudioResetButton(.preset, enabled: false, identifier: "gallery.resetButton.disabled") {}
            }
            GallerySample(state: "modified label (dot)") {
                Text("Wall loops").studioFont(.rowLabel).foregroundStyle(StudioColor.textPrimary).studioModified(true)
            }
            GallerySample(state: "edited preset chip") {
                HStack(spacing: StudioSpace.x8) {
                    Text("0.16mm High Quality").studioFont(.body).foregroundStyle(StudioColor.textPrimary)
                    StudioEditedChip()
                }
            }
        }
    }

    // MARK: 1.8.14

    private var confirmRows: some View {
        GallerySection(title: "Confirm row", symbol: "exclamationmark.bubble", identifier: "confirmRow") {
            GallerySample(state: "destructive") {
                if confirming == "stop" {
                    StudioConfirmRow("Stop this print? It can't be resumed.", cancelTitle: "Keep printing", confirmTitle: "Stop print",
                                     destructive: true, identifier: "gallery.confirmRow.destructive",
                                     cancel: { confirming = nil }, confirm: { confirming = nil; did("Stopped") })
                        .frame(maxWidth: 640)
                } else {
                    askButton("Stop", danger: true, identifier: "gallery.confirmRow.destructive.ask") { confirming = "stop" }
                }
            }
            GallerySample(state: "normal") {
                if confirming == "home" {
                    StudioConfirmRow("Home all axes? The toolhead and bed will move.", cancelTitle: "Cancel", confirmTitle: "Home",
                                     destructive: false, identifier: "gallery.confirmRow.normal",
                                     cancel: { confirming = nil }, confirm: { confirming = nil; did("Homing") })
                        .frame(maxWidth: 640)
                } else {
                    askButton("Home", danger: false, identifier: "gallery.confirmRow.normal.ask") { confirming = "home" }
                }
            }
        }
    }

    private func askButton(_ title: String, danger: Bool, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .studioFont(.body)
                .foregroundStyle(danger ? StudioColor.dangerText : StudioColor.textPrimary)
                .frame(width: 128, height: StudioSize.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressStyle(fill: danger ? StudioButtonFill(normal: StudioColor.dangerSurface, pressed: StudioColor.raised) : .raised,
                                      radius: StudioRadius.control,
                                      border: danger ? StudioColor.dangerBorder : StudioColor.fieldBorder))
        .accessibilityIdentifier(identifier)
    }

    // MARK: 1.8.14 status

    private var inlineStatus: some View {
        GallerySection(title: "Inline status", symbol: "text.bubble", identifier: "inlineStatus") {
            GallerySample(state: "working") {
                StudioInlineStatus("Loading A1… heating the nozzle", tone: .working, identifier: "gallery.inlineStatus.working", dismiss: nil)
            }
            GallerySample(state: "success") {
                StudioInlineStatus("Target set to 220°", tone: .success, identifier: "gallery.inlineStatus.success", dismiss: nil)
            }
            GallerySample(state: "failure") {
                if failureShown {
                    StudioInlineStatus("The printer didn't answer. Try again.", tone: .failure,
                                       identifier: "gallery.inlineStatus.failure", dismiss: { failureShown = false })
                } else {
                    askButton("Show again", danger: false, identifier: "gallery.inlineStatus.failure.restore") { failureShown = true }
                }
            }
            GallerySample(state: "info") {
                StudioInlineStatus("Speed: Standard", tone: .info, identifier: "gallery.inlineStatus.info", dismiss: nil)
            }
        }
    }
}
