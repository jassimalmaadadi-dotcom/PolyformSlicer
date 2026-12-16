import SwiftUI
import Combine
import MetalKit
import simd

enum StudioNavigationMode: String, CaseIterable { case orbit, pan }

/// One sliced plate's exact object-instance members, with world-space models
/// translated back to that plate's preview origin. Object IDs alone also match
/// copies of the same object on other plates.
struct StudioPreviewShells: Equatable {
    private struct Member: Hashable { let object: String, instance: String }
    private let members: Set<Member>
    let offset: SIMD3<Float>
    var isEmpty: Bool { members.isEmpty }
    init(members: [StudioPlate.Member], offset: SIMD3<Float>) {
        self.members = Set(members.map { Member(object: $0.objectID, instance: $0.instanceID) })
        self.offset = offset
    }
    init(plate: StudioPlate) {
        self.init(members: plate.members, offset: SIMD3(Float(-plate.origin.x), Float(-plate.origin.y), 0))
    }
    func contains(objectID: String, instanceID: String) -> Bool {
        members.contains(Member(object: objectID, instance: instanceID))
    }
}
/// How Preview colours the toolpaths: by filament, by line type, or along
/// desktop's colour range for one value (GCodeRenderer EViewType).
enum StudioPreviewColorMode: Int, CaseIterable, Sendable {
    case material, feature, height, width, speed, fan, temperature, flow, layerTime, auxFan, object

    /// The preview row's column for a range scheme (engine segment_schema).
    var column: Int? {
        switch self {
        case .material, .feature, .object: return nil
        case .height: return 11
        case .width: return 10
        case .speed: return 12
        case .fan: return 13
        case .temperature: return 14
        case .flow: return 15
        case .layerTime: return 16
        case .auxFan: return 17
        }
    }

    /// Lowest and highest value of each range scheme over the extrusions.
    static func ranges<S: Sequence>(of segments: S) -> [StudioPreviewColorMode: ClosedRange<Float>] where S.Element == [Double] {
        var accumulator = RangeAccumulator()
        for row in segments { accumulator.include(row) }
        return accumulator.result
    }
    /// Shared exact range rules; preparation can feed the already decoded row.
    struct RangeAccumulator: Sendable {
        private let modes: [StudioPreviewColorMode]
        private var low: [Float], high: [Float], customLow: [Float], customHigh: [Float]
        init() {
            modes = StudioPreviewColorMode.allCases.filter { $0.column != nil }
            low = [Float](repeating: .infinity, count: modes.count)
            high = [Float](repeating: -.infinity, count: modes.count)
            customLow = low; customHigh = high
        }
        mutating func include(_ row: [Double]) {
            guard row.count >= 12 && row[9] >= 10 && row[9] < 11 else { return }
            for (index, mode) in modes.enumerated() {
                guard let column = mode.column, column < row.count else { continue }
                let value = Float(row[column])
                guard value.isFinite else { continue }
                // Pinned Bambu BaseRenderer excludes erCustom (19) startup
                // extrusions from height/width ranges: purge moves can carry
                // extreme dimensions unrelated to the model's layer height.
                // Keep a fallback for standalone custom/calibration G-code.
                if (mode == .height || mode == .width) && row[8] >= 19 && row[8] < 20 {
                    customLow[index] = min(customLow[index], value)
                    customHigh[index] = max(customHigh[index], value)
                    continue
                }
                low[index] = min(low[index], value); high[index] = max(high[index], value)
            }
        }
        /// Adds another accumulator's extremes; min/max, so the order is irrelevant.
        mutating func merge(_ other: Self) {
            for index in low.indices where index < other.low.count {
                low[index] = min(low[index], other.low[index]); high[index] = max(high[index], other.high[index])
                customLow[index] = min(customLow[index], other.customLow[index])
                customHigh[index] = max(customHigh[index], other.customHigh[index])
            }
        }

        var result: [StudioPreviewColorMode: ClosedRange<Float>] {
            var result: [StudioPreviewColorMode: ClosedRange<Float>] = [:]
            for (index, mode) in modes.enumerated() {
                if low[index] <= high[index] { result[mode] = low[index]...high[index] }
                else if customLow[index] <= customHigh[index] { result[mode] = customLow[index]...customHigh[index] }
            }
            return result
        }
    }
}
/// `fit` frames the selected object when there is one (desktop Z), else every
/// object; `fitAll` always frames every object; `activePlate` frames the
/// current plate (after Add plate or a tap on a plate); `toolFrame` eases to
/// the selected object for close work (Paint, Cut), waiting for its geometry
/// to reach the canvas, and never falls back to the plate. It is dropped when
/// nothing is selected at that moment (the tool and its selection arrive
/// together), when the tool is left, or when the camera is moved by hand.
enum StudioCameraAction { case fit, fitAll, activePlate, top, front, underside, isometric, zoomIn, zoomOut, toolFrame }
struct StudioCameraCommand: Identifiable {
    var id: UUID = UUID()
    var action: StudioCameraAction
}

enum StudioViewportPalette {
    fileprivate static let features: [SIMD4<Float>] = [
        SIMD4(0.63, 0.69, 0.76, 1), SIMD4(0.97, 0.69, 0.28, 1),
        SIMD4(0.98, 0.84, 0.40, 1), SIMD4(0.93, 0.40, 0.40, 1),
        SIMD4(0.63, 0.50, 0.88, 1), SIMD4(0.47, 0.69, 0.94, 1),
        SIMD4(0.30, 0.78, 0.72, 1), SIMD4(0.36, 0.62, 0.94, 1),
        SIMD4(0.86, 0.46, 0.78, 1), SIMD4(0.88, 0.71, 0.46, 1),
        SIMD4(0.35, 0.84, 0.51, 1), SIMD4(0.56, 0.90, 0.66, 1),
        SIMD4(0.88, 0.57, 0.34, 1), SIMD4(0.64, 0.67, 0.73, 1),
        SIMD4(0.30, 0.76, 0.46, 1), SIMD4(0.66, 0.91, 0.58, 1),
        SIMD4(0.42, 0.84, 0.73, 1), SIMD4(0.74, 0.92, 0.79, 1),
        SIMD4(0.94, 0.53, 0.29, 1), SIMD4(0.72, 0.73, 0.79, 1),
        SIMD4(0.96, 0.44, 0.65, 1), SIMD4(0.89, 0.89, 0.93, 1)
    ]
    static func feature(_ role: Int) -> Color { color(featureRGBA(role)) }
    /// The line type colours, by role modulo their count (the toolpath export's palette).
    static var featurePalette: [SIMD4<Float>] { features }
    fileprivate static func featureRGBA(_ index: Int) -> SIMD4<Float> { features[abs(index % features.count)] }
    private static func color(_ value: SIMD4<Float>) -> Color {
        Color(red: Double(value.x), green: Double(value.y), blue: Double(value.z))
    }
}

/// One finished drag on the canvas, in the engine's own instance terms.
struct StudioViewportTransform: Equatable, Sendable {
    let objectID: String
    let instanceID: String
    let offset: [Double]
    let rotation: [Double]
    let scale: [Double]
}

/// One build plate of Bambu's plate grid, in world millimetres. The active
/// plate (slicing/import context) is outlined in the accent colour.
/// Pure placement rules for the canvas (unit-tested).
enum StudioViewportPlacement {
    /// Same slack as the selection box colour: a part resting exactly on the edge counts as on the plate.
    static let edgeTolerance: Float = 0.6

    /// True when the footprint lies wholly on one of the plates (origin, size).
    static func isOnAPlate(minimum: SIMD2<Float>, maximum: SIMD2<Float>, plates: [(origin: SIMD2<Float>, size: SIMD2<Float>)]) -> Bool {
        plates.contains { plate in
            minimum.x >= plate.origin.x - edgeTolerance && minimum.y >= plate.origin.y - edgeTolerance &&
                maximum.x <= plate.origin.x + plate.size.x + edgeTolerance && maximum.y <= plate.origin.y + plate.size.y + edgeTolerance
        }
    }

    /// Where handle centres may go: inside the canvas minus the floating
    /// chrome, keeping a 22 pt knob radius clear. Never inverted.
    static func handleArea(size: CGSize, insets: UIEdgeInsets) -> CGRect {
        let radius: CGFloat = 22
        let minX = insets.left + radius, minY = insets.top + radius
        let maxX = max(minX, size.width - insets.right - radius), maxY = max(minY, size.height - insets.bottom - radius)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// The handles show only while the object is on screen: some of its
    /// outline (at least 12 pt each way, or all of a smaller one) inside the
    /// canvas the chrome leaves free. Off screen they would float at the edge.
    static func showsHandles(objectRect: CGRect, size: CGSize, insets: UIEdgeInsets) -> Bool {
        let free = CGRect(x: insets.left, y: insets.top, width: size.width - insets.left - insets.right,
                          height: size.height - insets.top - insets.bottom)
        guard free.width > 0, free.height > 0, objectRect.width.isFinite, objectRect.height.isFinite else { return false }
        let overlap = objectRect.intersection(free)
        guard !overlap.isNull else { return false }
        return overlap.width >= min(objectRect.width, 12) && overlap.height >= min(objectRect.height, 12)
    }
}

/// One screen-sized occupancy grid, independent of object count. Preserve the
/// preferred anchor whenever free; search nearby vertical lanes deterministically.
/// A crowded viewport keeps every name instead of silently hiding overflow tags.
struct StudioObjectLabelLayout {
    let area: CGRect
    private let cell: CGFloat, columns: Int, rows: Int, words: Int
    private let obstacles: [CGRect]
    private var occupied: [UInt64]
    private(set) var candidateChecks = 0

    init(area: CGRect, obstacles: [CGRect]) {
        self.area = area
        cell = max(4, max(area.width,area.height) / 512)
        columns = max(1, Int(ceil(max(0,area.width) / cell)))
        rows = max(1, Int(ceil(max(0,area.height) / cell)))
        words = (columns + 63) / 64
        occupied = [UInt64](repeating: 0,count: rows * words)
        self.obstacles = obstacles
        for obstacle in obstacles { _ = visit(obstacle, reserve: true) }
    }

    mutating func place(center: CGPoint, size: CGSize) -> CGRect {
        let x = area.width >= size.width ? min(max(center.x - size.width / 2,area.minX),area.maxX - size.width)
            : area.midX - size.width / 2
        let y = area.height >= size.height ? min(max(center.y - size.height / 2,area.minY),area.maxY - size.height)
            : area.midY - size.height / 2
        let preferred = CGRect(origin: CGPoint(x: x,y: y),size: size)
        // One cell of slack prevents conservative grid rounding from merging
        // adjacent lanes; the number searched depends only on viewport height.
        let step = (ceil((size.height + 4) / cell) + 1) * cell
        let lanes = Int(ceil(max(0,area.height) / max(step,1)))
        var fallback: CGRect?
        for lane in 0...(lanes * 2) {
            let offset = lane == 0 ? 0 : CGFloat((lane + 1) / 2) * step * (lane % 2 == 1 ? -1 : 1)
            let frame = preferred.offsetBy(dx: 0,dy: offset)
            guard area.contains(frame) else { continue }
            candidateChecks += 1
            if fallback == nil && !obstacles.contains(where: { $0.intersects(frame) }) { fallback = frame }
            let padded = frame.insetBy(dx: -2,dy: -2)
            if !visit(padded,reserve: false) {
                _ = visit(padded,reserve: true)
                return frame
            }
        }
        // More label area than screen area cannot be laid out without overlap.
        // Still preserve every on-screen name and keep the controls clear when possible.
        let frame = fallback ?? preferred
        _ = visit(frame.insetBy(dx: -2,dy: -2),reserve: true)
        return frame
    }

    /// UInt64 rows avoid scanning earlier labels, even for a dense cluster.
    private mutating func visit(_ rect: CGRect, reserve: Bool) -> Bool {
        let clipped = rect.intersection(area)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return false }
        let left = max(0, min(columns - 1,Int(floor((clipped.minX - area.minX) / cell))))
        let right = max(left,min(columns - 1,Int(ceil((clipped.maxX - area.minX) / cell)) - 1))
        let top = max(0,min(rows - 1,Int(floor((clipped.minY - area.minY) / cell))))
        let bottom = max(top,min(rows - 1,Int(ceil((clipped.maxY - area.minY) / cell)) - 1))
        for row in top...bottom {
            for word in (left / 64)...(right / 64) {
                let first = max(left,word * 64) - word * 64, last = min(right,word * 64 + 63) - word * 64
                let mask = (UInt64.max << first) & (UInt64.max >> (63 - last))
                let index = row * words + word
                if reserve { occupied[index] |= mask }
                else if occupied[index] & mask != 0 { return true }
            }
        }
        return false
    }
}

struct StudioViewportPlate: Equatable {
    let index: Int
    let origin: SIMD2<Float>
    let size: SIMD2<Float>
    var active = false
    var locked = false
    /// Profile-derived limits scoped to this plate and current tool usage.
    var toolReach: StudioToolReachability? = nil
}

/// Desktop's rectangle selection: an object joins when the rectangle touches
/// its on-screen box; each object once, in the order found. Tiny drags select nothing.
enum StudioBoxSelection {
    static func objects(in rect: CGRect, screens: [(id: String, rect: CGRect)]) -> [String] {
        guard rect.width >= 6 || rect.height >= 6 else { return [] }
        var ids: [String] = []
        for screen in screens where screen.rect.intersects(rect) && !ids.contains(screen.id) { ids.append(screen.id) }
        return ids
    }
}

/// World coordinates remain millimetres with Z pointing up. Geometry, picking
/// and preview all use the supplied core data, never stand-ins. In Prepare the
/// selected object can be dragged to move it, and its two handles rotate and
/// resize it; the result is applied by the engine as one undoable transform.
struct StudioViewport: UIViewRepresentable {
    var meshes: [SceneMesh]
    var preview: SlicePreview?
    var previewResourceRetirement: StudioPreviewResourceRetirement? = nil
    var layer: Int
    var selectedObjectID: String?
    var selectedInstanceID: String? = nil
    var onSelectInstance: ((String, String) -> Void)? = nil
    var showPreview: Bool
    var bedSize: SIMD2<Float>
    var onSelect: (String) -> Void
    /// Multi-select: every selected object (the primary is `selectedObjectID`).
    var selectedObjectIDs: [String] = []
    /// Cmd- or Shift-click, or any tap in Select multiple: add or remove.
    var onToggleSelect: (String) -> Void = { _ in }
    /// Touch "Select multiple" is on: taps add and remove, empty space keeps the selection.
    var multiSelectMode = false
    /// A drag or arrow keys on a multi-selection: move them all (one undo step).
    var onGroupMove: (SIMD2<Double>) async -> Bool = { _ in false }
    /// Desktop's rectangle selection, in Select multiple: the objects a
    /// one-finger drag from empty space encloses or touches join the selection.
    var onBoxSelect: ([String]) -> Void = { _ in }
    /// The part picked in the object list: a drag on it, or the arrow keys,
    /// move only that part (desktop's part selection), by a world X/Y amount.
    var focusedVolumeID: String? = nil
    var onVolumeMove: (SIMD2<Double>) async -> Bool = { _ in false }
    /// A tap on a part of an object (object id, part id), after the object is selected.
    var onPartPick: (String, String) -> Void = { _, _ in }
    var cameraCommand: StudioCameraCommand? = nil
    var prepareFramingRequest: StudioPrepareFramingRequest? = nil
    var navigationMode: StudioNavigationMode = .orbit
    var previewColorMode: StudioPreviewColorMode = .material
    var showTravel: Bool = false
    /// Desktop's option markers shown in Preview, by move type (StudioPreviewMarker).
    var shownMarkers: Set<Int> = []
    var materialColors = StudioMaterialColors(serialized: nil)
    /// Objects with their instance transforms; editing needs them.
    var objects: [StudioObject] = []
    /// Shows the handles and allows dragging (Prepare).
    var editable = false
    /// An engine operation is running: handles stay, new drags wait.
    var busy = false
    var onTransform: (StudioViewportTransform) async -> Bool = { _ in false }
    var onScaleBounds: ((CGRect?) -> Void)? = nil
    /// The same placement inputs/operation used by the visible Rotate fields.
    var rotationTargets: [StudioViewportRotationTarget] = []
    var rotationSource: StudioViewportRotationSource?
    /// Other controls still queue; a captured ring drag cannot outlive work on its source.
    var rotationSuspended = false
    var onRotate: (StudioViewportRotationCommit) async -> Bool = { _ in false }
    var onDelete: () -> Void = {}
    /// Every plate's bed in world space. Empty: one `bedSize` bed at the origin.
    var plates: [StudioViewportPlate] = []
    var preparePrimeTowers: [StudioPreparePrimeTower] = []
    var selectedPrimeTower: Int?
    var onSelectPrimeTower: (Int) -> Void = { _ in }
    var onMovePrimeTower: (Int, SIMD2<Double>) async -> Bool = { _, _ in false }
    /// The printer's bed (desktop's bed model, logo and grid), from the
    /// environment so every canvas shows the same printer.
    @Environment(\.studioBedLook) var bedLook
    @Environment(\.colorScheme) private var colorScheme
    /// Tapping a plate (its empty bed, or an object on it) in Prepare.
    var onSelectPlate: (Int) -> Void = { _ in }
    /// Preview: line types (ExtrusionRole values) whose extrusion is not drawn.
    var hiddenRoles: Set<Int> = []
    /// Preview: 0-based filament slots whose extrusion is not drawn.
    var hiddenTools: Set<Int> = []
    /// Preview: the lowest layer drawn (0-based); nil draws from layer 1.
    var lowestLayer: Int? = nil
    /// Preview: the share of the top layer's moves drawn, in order; nil draws the whole layer.
    var moveFraction: Double? = nil
    /// Preview: the slice row of the last move drawn while the move slider is
    /// in use (desktop's tool position), nil otherwise.
    var onCurrentMove: ((Int?) -> Void)? = nil
    var onCurrentMoveData: ((StudioPreviewCurrentMove?) -> Void)? = nil
    var onPreviewRetry: (() -> Void)? = nil
    /// The preview started drawing a frame (paces layer drags).
    var onPreviewRenderStarted: (() -> Void)? = nil
    var previewReloading = false
    var previewProjectID = UUID()
    /// Full slice overview, distinct from the currently displayed exact layer.
    var previewFramingSource: SlicePreview? = nil
    var holdsLiveSliceFrame = false
    var liveSlicePreviousPreviewID: UUID?
    var warningSelection: StudioPreviewWarningSelection?
    var warningShells: StudioPreviewShells?
    var onWarningPresented: ((UUID) -> Void)?
    var previewOcclusion: UIEdgeInsets = .zero
    var onMoveFractionChange: ((Double?) -> Void)? = nil
    var previewMoveCommand: StudioPreviewMoveCommand? = nil
    /// The canvas area the floating chrome covers (toolbar and plate strip on
    /// top, object bar and camera block below, plate buttons on the right).
    /// The edit handles and the drag readout stay inside the rest.
    var chromeInsets = StudioViewport.defaultChromeInsets
    /// The object menu for a long press or secondary click: an object id, or
    /// nil for the empty bed. Nil (or a nil menu) shows no menu.
    var contextMenu: ((String?) -> UIMenu?)? = nil
    /// The canvas tool (StudioCanvasMode): which handles show, and in Lay on
    /// face a tap picks a face instead of selecting or dragging.
    var mode: StudioCanvasMode = .select
    /// Lay on face: the selected part's flat faces (world), to snap picks and the highlight to.
    var facePlanes: [StudioFacePlane] = []
    /// Desktop's View › Show Overhang: model parts' faces past the support
    /// threshold angle (degrees) half red, the plate contact light blue.
    var showOverhang = false
    var overhangAngle: Double = 30
    /// Desktop's View › Show Labels: each object's name above it.
    var showLabels = false
    /// Lay on face: a tap on the selected part.
    var onLayOnFace: (StudioFacePick) -> Void = { _ in }
    /// Measure: a tap's world ray (origin, direction); the engine picks the feature.
    var onMeasureRay: (SIMD3<Double>, SIMD3<Double>) -> Void = { _, _ in }
    /// Measure: what to draw over the model, projected each frame.
    var measureMarkers = StudioMeasureMarkers()
    /// Variable layer height: the brush height is drawn round the selected
    /// object. Watched here, so painting doesn't redraw the whole window.
    var layerHeight: StudioLayerHeightSession? = nil
    /// Cut: the plane's outline and the parts' tint follow this session.
    var cut: StudioCutSession? = nil
    /// Preview: ↑/↓ step the layer by one, with Shift by ten (delta in layers).
    var onLayerStep: (Int) -> Void = { _ in }
    /// Shift-Tab while the canvas itself owns keyboard focus. Text fields
    /// retain Tab navigation through the ordinary SwiftUI responder route.
    var onToggleSidebar: (() -> Void)? = nil
    /// ⌘Z / ⇧⌘Z while the canvas has the keyboard (the same as Edit > Undo / Redo,
    /// which UIKit's own undo handling would otherwise take from the canvas).
    var onUndo: (() -> Void)? = nil
    var onRedo: (() -> Void)? = nil
    /// Esc while the canvas has the keyboard: the same as Edit's Esc command
    /// (step back in Measure, leave a tool, deselect), which doesn't reach
    /// the menu once the canvas is first responder.
    var onEscape: (() -> Void)? = nil
    /// Edit › Select All while the canvas has the keyboard.
    var onSelectAll: (() -> Void)? = nil
    /// Paint mode's session: the canvas sends it brush steps and draws its
    /// painted triangles (watched here, so painting doesn't redraw the window).
    var paint: StudioPaintSession? = nil
    /// The Simplify panel's "Show wireframe": this object's triangles drawn over it.
    var wireframeObjectID: String? = nil
    /// Colour paint kept in the project, drawn in the filament colours
    /// outside paint mode; rebuilt when the token or a painted object moves.
    var colourPaint: [StudioColourPaint] = []
    var colourPaintToken: String = ""
    /// Brim ears: a tap on the plate (world mm) adds or removes an ear.
    var onBrimTap: ((SIMD2<Double>) -> Void)? = nil
    /// Preview: the sliced plate's models drawn see-through (desktop's shells):
    /// which object-instances, and the shift from their world place to the preview's.
    var previewShells: StudioPreviewShells? = nil
    /// Text waiting for its place: the next tap on an object gives the
    /// object, the surface point and its outward normal.
    var onPlaceText: ((String, SIMD3<Double>, SIMD3<Double>) -> Void)? = nil

    static let defaultChromeInsets = UIEdgeInsets(top: 132, left: 16, bottom: 84, right: 76)
    /// A finger anywhere inside the selection's outline grabs it only while the
    /// outline is this small on screen; a bigger one needs a hit on the part.
    static let boxGrabLimit: CGFloat = 120

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> StudioViewportHost {
        let host = StudioViewportHost()
        context.coordinator.install(in: host)
        return host
    }
    func updateUIView(_ host: StudioViewportHost, context: Context) {
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        let started = CACurrentMediaTime()
        defer { StudioSettingsScrollDiagnostics.recordViewportUpdate(seconds: CACurrentMediaTime() - started) }
        #endif
        let ground = StudioContrast.components(StudioColor.resolved(.canvas, increasedContrast: false, light: colorScheme == .light))
        host.backgroundColor = StudioColor.uiColor(.canvas)
        host.metalView?.clearColor = MTLClearColor(red: ground.red, green: ground.green, blue: ground.blue, alpha: 1)
        context.coordinator.update(self)
        host.metalView?.setNeedsDisplay()
    }
    static func dismantleUIView(_ uiView: StudioViewportHost, coordinator: Coordinator) {
        coordinator.currentMoveDelivery.invalidate()
        coordinator.beginPreviewResourceSuspension()
        if let owner = coordinator.previewRetirementOwner { owner.unregister(coordinator) }
        else { Task { @MainActor in try? await coordinator.finishPreviewResourceSuspension() } }
        uiView.metalView?.delegate = nil
        coordinator.host = nil
    }

    final class Coordinator: NSObject, MTKViewDelegate, UIGestureRecognizerDelegate, UIPointerInteractionDelegate,
                             UIContextMenuInteractionDelegate, StudioPreviewResourceParticipant {
        fileprivate weak var host: StudioViewportHost?
        fileprivate weak var previewRetirementOwner: StudioPreviewResourceRetirement?
        private let fallbackPreviewRetirement = StudioPreviewResourceRetirement()
        private var previewResourcesSuspended = false
        private var holdsLiveSliceFrame = false
        private var waitingForLiveSliceFrame = false
        private var pendingPreviewAfterRetirement: SlicePreview?
        private var retiringPreviewSources: [UUID: StudioPreviewStreamSource] = [:]
        func beginPreviewResourceSuspension() {
            previewResourcesSuspended = true
            cancelCameraTransition()
            previewMotionSettle?.cancel(); previewMotionSettle = nil
            if let source = streamSource { retiringPreviewSources[source.identity] = source }
            streamPresentation?.cancel()
        }
        func finishPreviewResourceSuspension() async throws {
            let sources = retiringPreviewSources
            await streamPresentation?.renderer.suspendAndRelease()
            for (id, source) in sources {
                await source.discardPreloadedResident()
                retiringPreviewSources[id] = nil
            }
            // A separate queue presents stream frames; retire those reads too.
            for queue in [queue, presentQueue].compactMap({ $0 }) {
                guard let command = queue.makeCommandBuffer() else { throw StudioProblem.message("The previous preview could not release its graphics memory. Try slicing again.") }
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    command.addCompletedHandler { _ in done.resume() }; command.commit()
                }
            }
            previewBuffer = nil; markerBuffer = nil
            colorTarget = nil; depthTarget = nil
        }
        func resumePreviewResources() {
            guard previewResourcesSuspended else { return }
            previewResourcesSuspended = false
            streamPresentation?.renderer.resumeAfterRetirement()
            // Rebuild the bounded legacy draw buffer if the same valid source remains.
            previewSource = StudioPreviewRows([]); markerSource = StudioPreviewRows([])
            if let preview = pendingPreviewAfterRetirement {
                pendingPreviewAfterRetirement = nil
                updatePreview(preview)
            }
            requestDraw()
        }

        // Direct manipulation (Prepare).
        private enum DragKind { case move, rotate, scale }
        private struct Manipulation {
            let kind: DragKind
            let objectID: String
            let instanceID: String
            let instance: StudioInstance
            let dimensions: [Double]
            let bounds: Bounds
            var grab = SIMD3<Float>(0, 0, 0)
            var lastAngle: Float = 0
            var screenCenter = CGPoint.zero
            var startDistance: Float = 1
            var delta = SIMD2<Float>(0, 0)
            var unsnappedAngle: Float = 0
            var angle: Float = 0
            var rotationAxis = 2
            var rotationTargets: [StudioViewportRotationTarget] = []
            var rotationMeshIDs: Set<String> = []
            var rotationSource: StudioViewportRotationSource?
            var rotationPlans: [StudioViewportRotationPlan] = []
            var rotationUsesPlane = false
            var rotationStart = CGPoint.zero
            var rotationTangent = CGVector(dx: 1, dy: 0)
            var pixelsPerRadian: CGFloat = 100
            var factor: Float = 1
            /// A part dragged on its own; nil moves the whole instance.
            var volumeID: String? = nil
        }
        private struct PendingCommit {
            let token: UUID
            let objectID: String
            let instanceID: String
            let matrix: simd_float4x4
            var rotationMatrices: [String: simd_float4x4] = [:]
            var rotationBoxes: [String: Bounds] = [:]
            let bounds: Bounds
            let meshIDs: Set<String>
            var volumeID: String? = nil
        }
        private struct Target {
            let kind: DragKind; let objectID: String; let instanceID: String; let point: SIMD3<Float>
            /// The part that moves on its own; nil moves the object.
            var volumeID: String? = nil
            /// The part under the finger, for desktop's pick rules.
            var touchedVolume: String? = nil
            var rotationAxis = 2
        }
        private var objectsByID: [String: StudioObject] = [:]
        /// Every selected object; more than one means group editing.
        private var group: Set<String> = []
        private var toggleHandler: (String) -> Void = { _ in }
        private var multiSelectMode = false
        private var groupMoveHandler: (SIMD2<Double>) async -> Bool = { _ in false }
        private var rotationTargets: [StudioViewportRotationTarget] = []
        private var rotationHandler: (StudioViewportRotationCommit) async -> Bool = { _ in false }
        private var rotationSource: StudioViewportRotationSource?
        private var rotationSuspended = false
        /// The focused part and what moves it.
        private var focusedVolume: String?
        private var wireframeObject: String?
        private var volumeMoveHandler: (SIMD2<Double>) async -> Bool = { _ in false }
        private var partPickHandler: (String, String) -> Void = { _, _ in }
        /// The objects moving with the live drag (a group), empty for one object.
        private var liveGroup: Set<String> = []
        private var isGroup: Bool { group.count > 1 }
        private var editable = false
        private var busy = false
        private var transformHandler: (StudioViewportTransform) async -> Bool = { _ in false }
        private var deleteHandler: () -> Void = {}
        private var manipulation: Manipulation?
        private var pendingCommit: PendingCommit?
        private var candidate: Target?
        private var pointerDrag = false
        private weak var manipulator: UIPanGestureRecognizer?
        private var objectBounds: [String: Bounds] = [:]
        private var instanceBounds: [String: Bounds] = [:]
        /// The selected object's outlined box on screen; a finger anywhere inside it grabs the object.
        private var selectionScreenRect: CGRect?
        private var chromeInsets = StudioViewport.defaultChromeInsets
        private var contextMenuProvider: ((String?) -> UIMenu?)?
        private var mode: StudioCanvasMode = .select
        private var facePlanes: [StudioFacePlane] = []
        private var layOnFaceHandler: (StudioFacePick) -> Void = { _ in }
        private var layerStepHandler: (Int) -> Void = { _ in }
        /// Lay on face: the plane under the pointer or last tap, drawn highlighted.
        private var highlightPlane: StudioFacePlane?
        /// The 1 pt anchor the context menu lifts instead of the whole canvas.
        private var contextAnchor: UIView?
        /// Arrow nudges pressed while the engine was busy, applied once it is free.
        private var queuedNudge = SIMD2<Double>(0, 0)
        private let scaleKnob = StudioViewportKnob(symbol: "arrow.up.left.and.arrow.down.right", label: "Resize", compact: true)
        /// Measure markers: picked points, edges, circles and the measured span.
        private let measureLayer = CAShapeLayer()
        private let measureSpanLayer = CAShapeLayer()
        private var measureMarkers = StudioMeasureMarkers()
        private var measureRayHandler: (SIMD3<Double>, SIMD3<Double>) -> Void = { _, _ in }
        private weak var layerHeight: StudioLayerHeightSession?
        private var layerHeightWatch: AnyCancellable?
        private var layerHeightCursor: Double?
        private var layerProfileWatch: AnyCancellable?
        private var layerProfile: StudioLayerHeightProfile?
        private var layerTintCache: (profile: StudioLayerHeightProfile, values: [Float])?
        private weak var cutSession: StudioCutSession?
        private var cutWatch: AnyCancellable?
        private var paintOverlay = StudioPaintOverlay()
        private var paintBuffers: [(buffer: MTLBuffer, count: Int, color: SIMD4<Float>)] = []
        private var paintSectionWatch: AnyCancellable?
        private var paintSectionBuffer: MTLBuffer?
        private var paintSectionCount = 0
        private var paintBedOutlineBuffer: MTLBuffer?
        private var paintBedOutlineCount = 0
        private var brimTapHandler: ((SIMD2<Double>) -> Void)?
        private var placeTextHandler: ((String, SIMD3<Double>, SIMD3<Double>) -> Void)?
        private var previewShells: StudioPreviewShells?
        private var warningShells: StudioPreviewShells?
        private var warningSelectionID: UUID?
        private var pendingWarningFrame: UUID?
        private var warningPresented: ((UUID) -> Void)?
        private var colourPaint: [StudioColourPaint] = []
        private var colourPaintKey = ""
        private var colourPaintBuffers: [(objectID: String, instanceID: String, buffer: MTLBuffer, count: Int, state: Int)] = []
        /// Cut: pieces moved to the other side, drawn in that side's colour.
        private var cutPieceBuffers: [(buffer: MTLBuffer, count: Int, above: Bool)] = []
        private var cutPiecesDrawn: (key: StudioCutSessionKey, sides: [Bool])?
        private weak var paintSession: StudioPaintSession?
        private var paintWatch: AnyCancellable?
        /// Brush size and overhang changes redraw the ring and the highlight.
        private var paintRedraw: AnyCancellable?
        private var paintWithFingers: Bool { paintSession?.fingersPaint ?? false }
        private weak var painter: UIPanGestureRecognizer?
        private weak var objectTapper: UITapGestureRecognizer?
        private weak var orbiter: UIPanGestureRecognizer?
        private weak var boxSelector: UIPanGestureRecognizer?
        /// Cut: a one-finger drag on a connector moves it (desktop's Move connector).
        private weak var jointDragger: UIPanGestureRecognizer?
        private var draggedJoint: Int?
        /// Cut: the cut face and the connectors, in desktop's colours.
        private let cutFaceLayer = CAShapeLayer()
        private let cutJointLayers: [StudioCutOverlay.Mark: CAShapeLayer] = [.plug: CAShapeLayer(), .dowel: CAShapeLayer(),
                                                                              .selected: CAShapeLayer(), .invalid: CAShapeLayer()]
        private var boxSelectHandler: ([String]) -> Void = { _ in }
        private let boxLayer = CAShapeLayer()
        private var lastPaintPoint: CGPoint?
        /// The painting touch is a finger (not the Pencil).
        private var painterIsFinger = false
        /// A finger stroke's start, held back until it is clearly one finger
        /// painting (120 ms or 10 pt), so a pinch or two-finger turn leaves no stray paint.
        private var heldFingerStroke: (start: CGPoint, time: CFTimeInterval)?
        private let rotateKnob = StudioViewportKnob(symbol: "arrow.trianglehead.clockwise.rotate.90", label: "Spin Z", compact: true)
        private let rotationKnobs = [
            StudioViewportKnob(symbol: "x.circle.fill", label: "Rotate X", compact: true, color: .systemRed),
            StudioViewportKnob(symbol: "y.circle.fill", label: "Rotate Y", compact: true, color: .systemGreen),
            StudioViewportKnob(symbol: "z.circle.fill", label: "Rotate Z", compact: true, color: .systemBlue)]
        private let rotationRings = (0..<3).map { _ in CAShapeLayer() }
        private var rotationPaths: [[CGPoint]] = [[], [], []]
        private var rotationHandleAngles: [Float] = [0, 0, 0]
        private var rotationCenter = SIMD3<Float>.zero
        private var rotationRadius: Float = 1
        private let hud = StudioViewportHUD()
        /// Cut: desktop's plane grabber ("Drag to move the cut plane"), at the plane's centre.
        private let cutKnob = StudioViewportKnob(symbol: "arrow.up.and.down", label: "Move cut plane")
        /// A plane drag: where the plane started and the screen pixels per mm along its normal.
        private var planeDrag: (center: SIMD3<Double>, normal: SIMD3<Double>, perMillimetre: CGVector)?
        /// Cut by line: the line being drawn, from where the finger went down.
        private let cutLineLayer = CAShapeLayer()
        private var cutLineStart: CGPoint?
        private var device: MTLDevice?
        private var queue: MTLCommandQueue?
        private var presentQueue: MTLCommandQueue?
        private var meshPipeline: MTLRenderPipelineState?
        private var linePipeline: MTLRenderPipelineState?
        private var previewPipeline: MTLRenderPipelineState?
        private var opaquePreviewPipeline: MTLRenderPipelineState?
        private var listedOpaquePreviewPipeline: MTLRenderPipelineState?
        private var macroLightingPipelines: StudioPreviewMacroLighting.Pipelines?
        private var depthState: MTLDepthStencilState?
        private var lineDepthState: MTLDepthStencilState?
        /// The selection: its solid draw marks the stencil (1), and its
        /// silhouette (`outlinePipeline`) draws only where nothing is marked yet.
        private var selectedDepthState: MTLDepthStencilState?
        private var haloDepthState: MTLDepthStencilState?
        private var outlinePipeline: MTLRenderPipelineState?
        /// 4× MSAA where the GPU has it. The canvas owns its multisampled colour
        /// and depth-stencil targets (memoryless on device), resolved into the drawable.
        private var sampleCount = 1
        private var colorTarget: MTLTexture?
        private var depthTarget: MTLTexture?
        /// Drawn over everything (the paint brush ring).
        private var overlayDepthState: MTLDepthStencilState?
        /// Paint mode: where the brush would land under the hovering Pencil
        /// or the painting tip, and the ray it came along.
        private var brushRing: (center: SIMD3<Float>, direction: SIMD3<Float>)?
        private var meshCache: [String: CachedMesh] = [:]
        private var meshOrder: [String] = []
        /// Desktop's bed (StudioBed.swift): the bed model under each plate (or
        /// a flat bed), the unselected plates' fills, the exclude areas and the
        /// selected plate's logo; the grid in thin and bold lines.
        private var plateBuffer: MTLBuffer?
        private var plateVertexCount = 0
        private var bedLook = StudioBedLook()
        private var bedPalette = StudioBedLook.palette(light: false)
        /// Light appearance: selection marks use the accent green instead of near-white.
        private var lightCanvas = false
        static let lightSelection = SIMD4<Float>(0.0, 0.60, 0.26, 0.95)
        private var bedIsModel = false
        private var plateFillBuffer: MTLBuffer?
        private var plateFillCount = 0
        private var excludeBuffer: MTLBuffer?
        private var excludeCount = 0
        /// The exclude areas' diagonal hatch, drawn with the thin grid lines.
        private var excludeHatchBuffer: MTLBuffer?
        private var excludeHatchCount = 0
        private var logoBuffer: MTLBuffer?
        private var logoTexture: MTLTexture?
        private var logoTextureURL: URL?
        private var thinGridBuffer: MTLBuffer?
        private var thinGridCount = 0
        private var boldGridBuffer: MTLBuffer?
        private var boldGridCount = 0
        private var thickPipeline: MTLRenderPipelineState?
        private var texturePipeline: MTLRenderPipelineState?
        private var plates: [StudioViewportPlate] = []
        private var primeTowers: [StudioPreparePrimeTower] = []
        private var primeTowerBuffers: [(buffer: MTLBuffer, count: Int, filament: Int, plate: Int)] = []
        private var primeTowerLabels: [UILabel] = []
        private let towerClearanceOutline = CAShapeLayer()
        private var selectedPrimeTower: Int?
        private var selectPrimeTower: (Int) -> Void = { _ in }
        private var movePrimeTower: (Int, SIMD2<Double>) async -> Bool = { _, _ in false }
        private weak var towerDragger: UIPanGestureRecognizer?
        private var towerDrag: (plate: Int, grab: SIMD3<Float>, delta: SIMD2<Float>)?
        private var selectPlate: (Int) -> Void = { _ in }
        private var plateLabels: [UILabel] = []
        private var gridBuffer: MTLBuffer?
        private var gridCount = 0
        private var streamSource: StudioPreviewStreamSource?
        fileprivate var streamPresentation: StudioPreviewStreamPresentation?
        private var streamMoveHandler: ((StudioPreviewCurrentMove?) -> Void)?
        private var streamRetry: (() -> Void)?
        private var streamStarted: (() -> Void)?
        private var streamReloading = false
        private var previewProjectID = UUID()
        /// Retains this exact frame until its command completes. GPU callbacks
        /// carry the lease and return to the main actor before reading it.
        @MainActor private final class PreviewPresentationLease {
            let presentation: StudioPreviewStreamPresentation
            let frame: StudioPreviewStreamRenderer.Frame?
            let retry: () -> Bool

            init(_ presentation: StudioPreviewStreamPresentation, frame: StudioPreviewStreamRenderer.Frame?,
                 retry: @escaping () -> Bool) {
                self.presentation = presentation
                self.frame = frame
                self.retry = retry
            }
        }
        private var streamPresenting = false, streamNeedsPresent = false
        /// While the camera moves, large previews render at reduced resolution
        /// (every path still drawn) and the image is scaled to the screen; a
        /// full-quality frame follows once it rests (StudioPreviewMotion).
        private var previewMotionUntil: CFTimeInterval = 0
        private var previewMotionLastInput: CFTimeInterval = 0
        /// Camera gestures whose fingers are still down: their frames stay
        /// moving through a pause, and the full-quality frame follows the lift.
        /// (A full-quality frame started mid-gesture cannot be abandoned: the
        /// next move waited 0.2-0.3 s behind it.)
        private var heldCameraGestures = Set<ObjectIdentifier>()
        private weak var lastPresentedPreviewTexture: MTLTexture?
        private var previewMotionSettle: Task<Void, Never>?
        private var previewUpscalePipeline: MTLRenderPipelineState?
        private var previewBuffer: MTLBuffer?
        private var materialColorBuffer: MTLBuffer?
        private var materialColors = StudioMaterialColors(serialized: nil)
        private var materialRenderPalette: [SIMD4<Float>] = []
        private var beadVertexBuffer: MTLBuffer?
        private var beadIndexBuffer: MTLBuffer?
        private var beadIndexCount = 0
        private var previewLayers: [Int] = []
        private var previewSourceMoves: [Int?] = []
        private var previewSource = StudioPreviewRows([])
        /// Each range scheme's value range (SlicePreview.ranges).
        private var previewRanges: [StudioPreviewColorMode: ClosedRange<Float>] = [:]
        private var previewFramingID: UUID?
        private var previewPrintedBounds: StudioPreviewFraming.Bounds?
        private var previewOcclusion: UIEdgeInsets = .zero
        private var moveFractionHandler: ((Double?) -> Void)?
        private var lastPreviewMoveCommand: UUID?
        private var sceneBounds = Bounds()
        private var bed = SIMD2<Float>(256, 256)
        private var target = SIMD3<Float>(128, 128, 20)
        private var yaw: Float = -.pi / 3
        private var pitch: Float = .pi / 4
        private var distance: Float = 500
        private var sceneRadius: Float = 200
        private var didFitScene = false
        private var hadGeometry = false
        private var pendingSceneFit = false
        private var lastDrawableSize = CGSize.zero
        // nil means the user has taken control of the camera. Otherwise resize
        // preserves the most recent plate/model fit intent and recomputes it.
        private var resizeFitIncludesPlate: Bool? = true
        private var prepareFitObjectIDs: Set<String>?
        private var prepareFitFirstInstanceOnly = false
        private var lastPrepareFramingRequestID: UUID?
        private var pendingPrepareFramingRequest: StudioPrepareFramingRequest?
        // Freeze this offset after manual navigation, avoiding camera jumps as chrome changes.
        private var prepareProjectionOffset = SIMD2<Float>.zero
        /// Preview has its own framing. Returning to Prepare restores the view
        /// the user left, including whether they had taken manual control.
        private struct PrepareCameraSnapshot {
            let objectIDs: Set<String>
            let target: SIMD3<Float>
            let yaw: Float
            let pitch: Float
            let distance: Float
            let sceneRadius: Float
            let projectionOffset: SIMD2<Float>
            let fitIncludesPlate: Bool?
            let fitObjectIDs: Set<String>?
            let fitFirstInstanceOnly: Bool
        }
        private var prepareCameraSnapshot: PrepareCameraSnapshot?
        private var selected: String?
        private var selectedInstanceID: String?
        private var selectInstanceHandler: ((String, String) -> Void)?
        private func selectedCopy(for id: String) -> StudioInstance? {
            guard id == selected, let selectedInstanceID else { return objectsByID[id]?.instances.first }
            return objectsByID[id]?.instances.first { $0.id == selectedInstanceID }
        }
        private var selectedBounds: Bounds? {
            guard let selected, let instance = selectedCopy(for: selected) else { return nil }
            return instanceBounds[selected + "\u{1}" + instance.id]
        }
        private func isSelected(_ objectID: String, _ instanceID: String) -> Bool {
            if isGroup { return group.contains(objectID) }
            return objectID == selected && selectedCopy(for: objectID)?.id == instanceID
        }
        private func select(_ objectID: String, instanceID: String) {
            if let selectInstanceHandler { selectInstanceHandler(objectID, instanceID) }
            else { selectObjectHandler(objectID) }
            selected = objectID; selectedInstanceID = instanceID
        }
        private var displayingPreview = false
        private var currentLayer = 0
        private var colorMode: StudioPreviewColorMode = .material
        private var navigation: StudioNavigationMode = .orbit
        private var displayTravel = false
        private var shownMarkers: Set<Int> = []
        private var showOverhang = false
        private var overhangAngle: Double = 30
        /// Show Labels: one label per object copy, and where it sits (its top centre, world).
        private var objectLabels: [String: UILabel] = [:]
        private var objectLabelOrder: [String] = []
        private var labelAnchors: [String: SIMD3<Float>] = [:]
        private var markerBuffer: MTLBuffer?
        private var markerLayers: [Int] = []
        private var markerSourceMoves: [Int?] = []
        private var markerSource = StudioPreviewRows([])
        private var markerPipeline: MTLRenderPipelineState?
        private var hiddenMask = SIMD4<UInt32>(repeating: 0)
        private var lowestLayer: Int?
        private var moveFraction: Double?
        /// Each drawn segment's slice row and end point, in draw order.
        private var previewSourceRows: [Int] = []
        private var previewEnds: [SIMD3<Float>] = []
        fileprivate let currentMoveDelivery = StudioPreviewMoveDelivery()
        private var displayedPreviewID: UUID?
        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
        private let previewRenderDiagnostics = StudioPreviewRenderDiagnostics()
        private var diagnosticPreviewSourceGeneration: UInt64 = 0
        #endif
        /// Desktop's tool marker (SequentialView::Marker): a translucent arrow.
        private var toolMarkerBuffer: MTLBuffer?
        private var toolMarkerCount = 0
        private var lastCommand: UUID?
        /// A `toolFrame` that arrived before the selected object's geometry did: framed once it lands.
        private var pendingToolFrame = false
        private var selectObjectHandler: (String) -> Void = { _ in }
        private var hasFatalError = false
        private let residentCommandCompletion = StudioPreviewCommandCompletion()
        private var previewFailureShown = false
        private var residentCommandOwner: StudioPreviewCommandOwner {
            .init(project: previewProjectID, view: .init(source: displayedPreviewID, layer: currentLayer,
                lowestLayer: lowestLayer, fraction: moveFraction, visible: displayingPreview))
        }
        private var allocationFailed = false
        private var attemptedMeshIDs: Set<String> = []
        private var attemptedPreviewCount = 0
        private var failedMeshIDs: Set<String> = []
        private var failedPreviewCount = 0
        private let fieldOfView: Float = .pi / 4
        // Camera navigation (see StudioViewportNavigation.swift).
        private weak var scroller: UIPanGestureRecognizer?
        private weak var pincher: UIPinchGestureRecognizer?
        private var pinchFilter: StudioPinchZoomFilter?
        private var pinchFromTrackpad = false
        private var pinchArbiter = StudioPinchScrollArbiter()
        private var pinchAnchor: SIMD3<Float>?
        private var wheelAnchor: (location: CGPoint, point: SIMD3<Float>)?
        private var cameraTransition: StudioCameraTransition?
        private var cameraTransitionStart: CFTimeInterval = 0
        private var cameraLink: CADisplayLink?

        fileprivate func install(in host: StudioViewportHost) {
            self.host = host
            towerClearanceOutline.fillColor = UIColor.clear.cgColor
            towerClearanceOutline.strokeColor = UIColor(StudioColor.accent).cgColor
            towerClearanceOutline.lineWidth = 1.5
            towerClearanceOutline.lineDashPattern = [6, 4]
            towerClearanceOutline.isHidden = true
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
                host.showFailure("3D rendering is unavailable.\nMetal could not be initialized on this device.")
                hasFatalError = true
                return
            }
            self.device = device
            self.queue = queue
            // The preview's present gets its own queue: on the renderer's queue
            // a finished frame's present waited behind the next frame's work.
            self.presentQueue = device.makeCommandQueue()
            let view = MTKView(frame: .zero, device: device)
            view.colorPixelFormat = .bgra8Unorm
            // Depth, stencil and the 4× MSAA colour target are the coordinator's own (renderPass(for:)).
            view.depthStencilPixelFormat = .invalid
            sampleCount = device.supportsTextureSampleCount(4) ? 4 : 1
            view.clearColor = MTLClearColor(red: 0.078, green: 0.082, blue: 0.094, alpha: 1) // calm ground #141518
            view.isOpaque = true
            view.framebufferOnly = true
            view.isPaused = true
            view.enableSetNeedsDisplay = true
            view.preferredFramesPerSecond = 60
            view.delegate = self
            host.install(view)
            host.layer.addSublayer(towerClearanceOutline)
            do {
                // Shaders compile once per device for the whole app; every
                // later viewport (sheet thumbnails, the Mac panel) reuses them.
                let shared = try StudioViewportPipelineCache.shared.pipelines(for: device, sampleCount: sampleCount) {
                    let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
                    return StudioViewportPipelineCache.Pipelines(
                        mesh: try pipeline(library, vertex: "mesh_vertex", fragment: "mesh_fragment"),
                        line: try pipeline(library, vertex: "line_vertex", fragment: "line_fragment"),
                        preview: try pipeline(library, vertex: "preview_vertex", fragment: "preview_fragment"),
                        thick: try pipeline(library, vertex: "thick_vertex", fragment: "line_fragment"),
                        texture: try pipeline(library, vertex: "texture_vertex", fragment: "texture_fragment"),
                        marker: try pipeline(library, vertex: "marker_vertex", fragment: "marker_fragment"),
                        outline: try pipeline(library, vertex: "outline_vertex", fragment: "outline_fragment"),
                        macro: try? StudioPreviewMacroLighting.makePipelines(device: device, baselineSource: Self.shaderSource, samples: sampleCount),
                        opaquePreview: try? pipeline(library, vertex: "preview_vertex", fragment: "preview_fragment", blending: false),
                        listedOpaquePreview: try? pipeline(library, vertex: "preview_vertex_listed", fragment: "preview_fragment", blending: false))
                }
                meshPipeline = shared.mesh; linePipeline = shared.line; previewPipeline = shared.preview
                opaquePreviewPipeline = shared.opaquePreview; listedOpaquePreviewPipeline = shared.listedOpaquePreview
                macroLightingPipelines = shared.macro
                thickPipeline = shared.thick; texturePipeline = shared.texture; markerPipeline = shared.marker
                outlinePipeline = shared.outline
                let depth = MTLDepthStencilDescriptor()
                depth.depthCompareFunction = .lessEqual
                depth.isDepthWriteEnabled = true
                depthState = device.makeDepthStencilState(descriptor: depth)
                // The selection writes 1 where it is drawn (stencil reference 1).
                let mark = MTLStencilDescriptor()
                mark.stencilCompareFunction = .always
                mark.depthStencilPassOperation = .replace
                depth.frontFaceStencil = mark; depth.backFaceStencil = mark
                selectedDepthState = device.makeDepthStencilState(descriptor: depth)
                // Its silhouette: behind nothing nearer, each pixel once, never over the selection (reference 0).
                let halo = MTLStencilDescriptor()
                halo.stencilCompareFunction = .equal
                halo.depthStencilPassOperation = .incrementClamp
                depth.frontFaceStencil = halo; depth.backFaceStencil = halo
                depth.isDepthWriteEnabled = false
                haloDepthState = device.makeDepthStencilState(descriptor: depth)
                depth.frontFaceStencil = nil; depth.backFaceStencil = nil
                lineDepthState = device.makeDepthStencilState(descriptor: depth)
                depth.depthCompareFunction = .always
                overlayDepthState = device.makeDepthStencilState(descriptor: depth)
                guard depthState != nil, lineDepthState != nil else { throw ViewportError.allocation }
                try makeBeadGeometry()
                makePlate()
            } catch {
                hasFatalError = true
                host.showFailure("3D rendering could not start.\n\(error.localizedDescription)")
                return
            }
            // Touch and pointer drags orbit; Shift/Option or a secondary-button
            // drag pans. Trackpad/mouse scroll zooms toward the pointer, as the
            // desktop's mouse wheel does. A one-finger drag on the selected
            // object (any object with a mouse) or on a handle edits it instead.
            let manipulate = UIPanGestureRecognizer(target: self, action: #selector(manipulateObject(_:)))
            manipulate.minimumNumberOfTouches = 1
            manipulate.maximumNumberOfTouches = 1
            manipulate.allowedScrollTypesMask = []
            manipulate.delegate = self
            host.addGestureRecognizer(manipulate)
            manipulator = manipulate
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panCamera(_:)))
            pan.minimumNumberOfTouches = 1
            // Three: while fingers paint, two turn the view and three move it.
            pan.maximumNumberOfTouches = 3
            pan.allowedScrollTypesMask = []
            pan.delegate = self
            host.addGestureRecognizer(pan)
            orbiter = pan
            // Paint mode: Apple Pencil paints (fingers too when chosen).
            let paint = UIPanGestureRecognizer(target: self, action: #selector(paintStroke(_:)))
            paint.minimumNumberOfTouches = 1
            paint.maximumNumberOfTouches = 1
            paint.allowedScrollTypesMask = []
            paint.delegate = self
            host.addGestureRecognizer(paint)
            painter = paint
            // Select multiple: a one-finger drag from empty space draws a selection rectangle.
            let box = UIPanGestureRecognizer(target: self, action: #selector(boxSelect(_:)))
            box.minimumNumberOfTouches = 1
            box.maximumNumberOfTouches = 1
            box.allowedScrollTypesMask = []
            box.delegate = self
            host.addGestureRecognizer(box)
            boxSelector = box
            let joint = UIPanGestureRecognizer(target: self, action: #selector(dragCutJoint(_:)))
            joint.minimumNumberOfTouches = 1
            joint.maximumNumberOfTouches = 1
            joint.allowedScrollTypesMask = []
            joint.delegate = self
            host.addGestureRecognizer(joint)
            jointDragger = joint
            boxLayer.strokeColor = UIColor(StudioColor.accent).cgColor
            boxLayer.fillColor = UIColor(StudioColor.accent).withAlphaComponent(0.12).cgColor
            boxLayer.lineWidth = 1.5
            boxLayer.lineDashPattern = [6, 4]
            boxLayer.isHidden = true
            host.layer.addSublayer(boxLayer)
            cutKnob.accessibilityHint = "Drag to move the cut plane through the object."
            cutLineLayer.strokeColor = UIColor.white.cgColor
            cutLineLayer.lineWidth = 2
            cutLineLayer.lineDashPattern = [8, 5]
            cutLineLayer.isHidden = true
            host.layer.addSublayer(cutLineLayer)
            for (axis, layer) in rotationRings.enumerated() {
                layer.fillColor = nil
                layer.strokeColor = [UIColor.systemRed, .systemGreen, .systemBlue][axis].cgColor
                layer.lineWidth = 2.5; layer.lineCap = .round; layer.isHidden = true
                host.layer.addSublayer(layer)
                rotationKnobs[axis].accessibilityIdentifier = "canvas.knob.rotate." + ["x", "y", "z"][axis]
            }
            for view in ([scaleKnob, rotateKnob, cutKnob, hud] as [UIView]) + rotationKnobs {
                view.isHidden = true
                host.addSubview(view)
            }
            let accent = UIColor(StudioColor.accent).cgColor
            measureLayer.strokeColor = accent; measureLayer.fillColor = accent; measureLayer.lineWidth = 3
            measureLayer.lineCap = .round
            measureSpanLayer.strokeColor = UIColor.white.cgColor; measureSpanLayer.fillColor = nil
            measureSpanLayer.lineWidth = 2; measureSpanLayer.lineDashPattern = [6, 4]
            host.layer.addSublayer(measureLayer)
            host.layer.addSublayer(measureSpanLayer)
            // Desktop's cut colours: the face light and see-through (CUT_PLANE_DEF_COLOR),
            // plugs yellow, dowels dark yellow, selected grey, invalid red.
            cutFaceLayer.fillColor = UIColor(white: 0.9, alpha: 0.22).cgColor
            cutFaceLayer.strokeColor = UIColor(white: 0.95, alpha: 0.75).cgColor
            cutFaceLayer.lineWidth = 1.5
            cutFaceLayer.fillRule = .evenOdd
            host.layer.insertSublayer(cutFaceLayer, below: measureLayer)
            let joints: [(StudioCutOverlay.Mark, UIColor, UIColor, CGFloat)] = [
                (.plug, UIColor(red: 1, green: 1, blue: 0, alpha: 0.9), UIColor(white: 0, alpha: 0.55), 1),
                (.dowel, UIColor(red: 0.5, green: 0.5, blue: 0, alpha: 0.95), UIColor(white: 0, alpha: 0.55), 1),
                (.selected, UIColor(white: 0.5, alpha: 0.95), UIColor.white, 2.5),
                (.invalid, UIColor(red: 1, green: 0.3, blue: 0.3, alpha: 0.9), UIColor.white, 1.5),
            ]
            for (mark, fill, stroke, width) in joints {
                guard let layer = cutJointLayers[mark] else { continue }
                layer.fillColor = fill.cgColor; layer.strokeColor = stroke.cgColor; layer.lineWidth = width
                layer.lineJoin = .round
                host.layer.insertSublayer(layer, below: measureLayer)
            }
            host.addInteraction(UIPointerInteraction(delegate: self))
            host.keyAction = { [weak self] input, modifiers in self?.handleKey(input, modifiers: modifiers) }
            // Trackpad two-finger swipe moves the view (like Freeform and
            // Maps); a mouse wheel's discrete steps zoom toward the pointer.
            let swipe = UIPanGestureRecognizer(target: self, action: #selector(swipeCamera(_:)))
            swipe.allowedScrollTypesMask = .continuous
            swipe.allowedTouchTypes = []
            swipe.delegate = self
            host.addGestureRecognizer(swipe)
            scroller = swipe
            let wheel = UIPanGestureRecognizer(target: self, action: #selector(scrollCamera(_:)))
            wheel.allowedScrollTypesMask = .discrete
            wheel.allowedTouchTypes = []
            wheel.delegate = self
            host.addGestureRecognizer(wheel)
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinchCamera(_:)))
            pinch.delegate = self
            host.addGestureRecognizer(pinch)
            pincher = pinch
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapObject(_:)))
            tap.delegate = self
            objectTapper = tap
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(fitDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            // The first tap selects at once; a second tap also frames what was tapped.
            host.addGestureRecognizer(tap)
            host.addGestureRecognizer(doubleTap)
            let towerPan = UIPanGestureRecognizer(target: self, action: #selector(dragPrimeTower(_:)))
            towerPan.maximumNumberOfTouches = 1; towerPan.delegate = self
            host.addGestureRecognizer(towerPan); towerDragger = towerPan
            host.addInteraction(UIContextMenuInteraction(delegate: self))
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(hoverFace(_:)))
            host.addGestureRecognizer(hover)
            host.canvasElement.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "Fit model") { [weak self] _ in self?.apply(.fitAll); return true },
                UIAccessibilityCustomAction(name: "Zoom in") { [weak self] _ in self?.apply(.zoomIn); return true },
                UIAccessibilityCustomAction(name: "Zoom out") { [weak self] _ in self?.apply(.zoomOut); return true },
                UIAccessibilityCustomAction(name: "View from above") { [weak self] _ in self?.apply(.top); return true }
            ]
        }

        private func pipeline(_ library: MTLLibrary, vertex: String, fragment: String, blending: Bool = true) throws -> MTLRenderPipelineState {
            guard let device else { throw ViewportError.allocation }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.depthAttachmentPixelFormat = .depth32Float_stencil8
            descriptor.stencilAttachmentPixelFormat = .depth32Float_stencil8
            descriptor.rasterSampleCount = sampleCount
            let color = descriptor.colorAttachments[0]!
            color.isBlendingEnabled = blending
            color.sourceRGBBlendFactor = .sourceAlpha
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }

        fileprivate func update(_ input: StudioViewport) {
            let retirement = input.previewResourceRetirement ?? fallbackPreviewRetirement
            if previewRetirementOwner !== retirement {
                previewRetirementOwner?.unregister(self)
                previewRetirementOwner = retirement
                previewRetirementOwner?.register(self)
            }
            selectPrimeTower = input.onSelectPrimeTower; movePrimeTower = input.onMovePrimeTower
            if selectedPrimeTower != input.selectedPrimeTower { selectedPrimeTower = input.selectedPrimeTower; requestDraw() }
            if primeTowers != input.preparePrimeTowers {
                towerDrag = nil
                primeTowers = input.preparePrimeTowers
                primeTowerBuffers = primeTowers.flatMap { tower -> [(buffer: MTLBuffer, count: Int, filament: Int, plate: Int)] in
                    tower.filaments.enumerated().compactMap { index, filament in
                        let vertices = tower.stripeVertices(index)
                        guard let buffer = makeBuffer(vertices) else { return nil }
                        return (buffer, vertices.count / 6, filament - 1, tower.plate)
                    }
                }
                primeTowerLabels.forEach { $0.removeFromSuperview() }
                primeTowerLabels = primeTowers.map { tower in
                    let label = UILabel()
                    if let clearance = tower.checkedClearance {
                        label.text = " Prime tower (estimated size) \n Placement clearance · \(String(format: "%g", clearance)) mm "
                    } else { label.text = " Prime tower (estimated size) " }
                    label.numberOfLines = 2
                    label.font = .systemFont(ofSize: 12, weight: .medium)
                    label.textColor = .white; label.backgroundColor = UIColor.black.withAlphaComponent(0.65)
                    label.layer.cornerRadius = 4; label.clipsToBounds = true; label.sizeToFit()
                    label.accessibilityIdentifier = "prepare.primeTower.\(tower.plate)"
                    label.isUserInteractionEnabled = false; host?.addSubview(label)
                    return label
                }
                requestDraw()
            }
            selectObjectHandler = input.onSelect
            selectInstanceHandler = input.onSelectInstance
            selectPlate = input.onSelectPlate
            let previousSelection = selected
            let previousInstance = selectedInstanceID
            selected = input.selectedObjectID
            selectedInstanceID = input.selectedInstanceID
            let nextGroup = Set(input.selectedObjectIDs)
            if nextGroup != group { group = nextGroup; manipulation = nil; liveGroup = []; requestDraw() }
            toggleHandler = input.onToggleSelect
            multiSelectMode = input.multiSelectMode
            groupMoveHandler = input.onGroupMove
            rotationTargets = input.rotationTargets
            rotationHandler = input.onRotate
            rotationSource = input.rotationSource
            rotationSuspended = input.rotationSuspended
            if let active = manipulation, active.kind == .rotate,
               input.busy || !input.editable || input.showPreview || rotationSuspended || active.rotationSource != rotationSource {
                manipulation = nil; liveGroup = []; requestDraw()
            }
            if let active = manipulation, active.kind == .rotate {
                let current = Dictionary(uniqueKeysWithValues: rotationTargets.map { ($0.key, $0.context.pose) })
                if current.count != active.rotationTargets.count || active.rotationTargets.contains(where: { current[$0.key] != $0.context.pose }) {
                    manipulation = nil; liveGroup = []; requestDraw()
                }
            }
            if previousSelection != selected || previousInstance != selectedInstanceID || (manipulation != nil && mode != input.mode) {
                manipulation = nil; liveGroup = []
            }
            boxSelectHandler = input.onBoxSelect
            if focusedVolume != input.focusedVolumeID { focusedVolume = input.focusedVolumeID; requestDraw() }
            if wireframeObject != input.wireframeObjectID { wireframeObject = input.wireframeObjectID; requestDraw() }
            volumeMoveHandler = input.onVolumeMove
            partPickHandler = input.onPartPick
            if paintSession !== input.paint {
                paintSession = input.paint
                paintWatch = input.paint?.$overlay.removeDuplicates().sink { [weak self] overlay in
                    MainActor.assumeIsolated { self?.paintOverlay = overlay; self?.rebuildPaintBuffers(); self?.requestDraw() }
                }
                paintRedraw = input.paint?.objectWillChange.sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.requestDraw() }
                }
                paintSectionWatch = input.paint?.$sectionGeometry.removeDuplicates().sink { [weak self] geometry in
                    MainActor.assumeIsolated { self?.rebuildPaintSection(geometry); self?.requestDraw() }
                }
                if input.paint == nil { rebuildPaintSection(StudioPaintSectionGeometry()) }
            }
            objectsByID = input.objects.reduce(into: [:]) { $0[$1.id] = $1 }
            syncObjectLabels(input.objects, shown: input.showLabels)
            brimTapHandler = input.onBrimTap
            placeTextHandler = input.onPlaceText
            let shellsChanged = previewShells != input.previewShells
            previewShells = input.previewShells
            if shellsChanged { requestDraw() }
            let warning = input.showPreview && input.warningSelection?.previewID == input.previewFramingSource?.id
                ? input.warningSelection : nil
            let warningChanged = warningSelectionID != warning?.id
            warningSelectionID = warning?.id
            warningShells = warning != nil ? input.warningShells : nil
            warningPresented = input.onWarningPresented
            if warningChanged { pendingWarningFrame = nil }
            // Colour paint follows its objects' instances (baked per instance).
            let paintKey = input.colourPaintToken.isEmpty ? "" : input.colourPaint.reduce(into: input.colourPaintToken) { key, paint in
                for instance in objectsByID[paint.objectID]?.instances ?? [] {
                    key += "|" + instance.id + ":" + (instance.linear ?? []).map { String($0) }.joined(separator: ",")
                        + ";" + instance.offset.map { String($0) }.joined(separator: ",")
                }
            }
            if paintKey != colourPaintKey {
                colourPaintKey = paintKey; colourPaint = input.colourPaint
                rebuildColourPaintBuffers(); requestDraw()
            }
            editable = input.editable && !input.showPreview
            busy = input.busy
            let prepareChromeChanged = chromeInsets != input.chromeInsets
            chromeInsets = input.chromeInsets
            contextMenuProvider = input.contextMenu
            if mode != input.mode { highlightPlane = nil; brushRing = nil; requestDraw() }
            mode = input.mode
            facePlanes = input.facePlanes
            layOnFaceHandler = input.onLayOnFace
            measureRayHandler = input.onMeasureRay
            if measureMarkers != input.measureMarkers { measureMarkers = input.measureMarkers; requestDraw() }
            if cutSession !== input.cut {
                cutSession = input.cut
                // Published values change right after this fires; the draw it asks for comes later.
                cutWatch = input.cut?.objectWillChange.sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.requestDraw() }
                }
            }
            if layerHeight !== input.layerHeight {
                layerHeight = input.layerHeight
                layerHeightCursor = nil
                layerHeightWatch = input.layerHeight?.$cursor.removeDuplicates().sink { [weak self] cursor in
                    MainActor.assumeIsolated { self?.layerHeightCursor = cursor; self?.requestDraw() }
                }
                layerProfileWatch = input.layerHeight?.$profile.removeDuplicates().sink { [weak self] profile in
                    MainActor.assumeIsolated { self?.layerProfile = profile; self?.requestDraw() }
                }
            }
            layerStepHandler = input.onLayerStep
            host?.toggleSidebarAction = input.onToggleSidebar
            moveFractionHandler = input.onMoveFractionChange
            host?.undoAction = input.onUndo
            host?.escapeAction = input.onEscape
            host?.selectAllAction = input.onSelectAll
            host?.redoAction = input.onRedo
            // The canvas takes the keyboard on a canvas tap or after a drag only:
            // taking it on every selection change (a list pick) swallowed the next
            // ⌘ key in UI tests. Object > Delete (⌘⌫) works from anywhere instead.
            _ = previousSelection
            if !busy, queuedNudge != .zero, manipulation == nil, pendingCommit == nil {
                let move = queuedNudge
                queuedNudge = .zero
                nudge(by: move)
            }
            transformHandler = input.onTransform
            scaleBoundsHandler = input.onScaleBounds
            deleteHandler = input.onDelete
            if !editable, manipulation != nil { manipulation = nil }
            let wasPreview = displayingPreview
            if !wasPreview && input.showPreview {
                prepareCameraSnapshot = PrepareCameraSnapshot(objectIDs: Set(meshCache.values.map(\.objectID)),
                    target: target, yaw: yaw, pitch: pitch, distance: distance, sceneRadius: sceneRadius,
                    projectionOffset: prepareProjectionOffset, fitIncludesPlate: resizeFitIncludesPlate,
                    fitObjectIDs: prepareFitObjectIDs, fitFirstInstanceOnly: prepareFitFirstInstanceOnly)
                cancelCameraTransition()
            }
            displayingPreview = input.showPreview
            if wasPreview && !displayingPreview { previewRetirementOwner?.releaseInactiveResources() }
            let framingSource = input.previewFramingSource ?? input.preview
            let overviewChanged = previewFramingID != framingSource?.id
            let liveReplacement = wasPreview && displayingPreview && overviewChanged &&
                input.previewProjectID == previewProjectID && input.liveSlicePreviousPreviewID != nil &&
                input.liveSlicePreviousPreviewID == previewFramingID
            holdsLiveSliceFrame = input.holdsLiveSliceFrame
            if overviewChanged || !displayingPreview {
                waitingForLiveSliceFrame = liveReplacement
            }
            if overviewChanged {
                previewFramingID = framingSource?.id
                if let bounds = framingSource?.printedBounds {
                    previewPrintedBounds = StudioPreviewFraming.Bounds(minimum: bounds.minimum, maximum: bounds.maximum)
                } else { previewPrintedBounds = nil }
            }
            let occlusionChanged = previewOcclusion != input.previewOcclusion
            previewOcclusion = input.previewOcclusion
            if liveReplacement {
                // Keep the current camera through a change in warning/legend
                // insets as well as the new toolpath bounds.
                resizeFitIncludesPlate = nil
            } else if displayingPreview && (!wasPreview || overviewChanged) {
                pendingSceneFit = true
            }
            // Dragging the layer or move sliders steps the same result many
            // times a second: draw those steps in the moving quality too.
            let scrubbing = displayingPreview && wasPreview && !overviewChanged &&
                (currentLayer != max(0, input.layer) || lowestLayer != input.lowestLayer || moveFraction != input.moveFraction)
            currentLayer = max(0, input.layer)
            navigation = input.navigationMode
            colorMode = input.previewColorMode
            displayTravel = input.showTravel
            if shownMarkers != input.shownMarkers { shownMarkers = input.shownMarkers; requestDraw() }
            if showOverhang != input.showOverhang || overhangAngle != input.overhangAngle {
                showOverhang = input.showOverhang; overhangAngle = input.overhangAngle; requestDraw()
            }
            let roleMask = StudioPreviewDraw.mask(input.hiddenRoles), toolMask = StudioPreviewDraw.mask(input.hiddenTools)
            hiddenMask = SIMD4(roleMask.x, roleMask.y, toolMask.x, toolMask.y)
            lowestLayer = input.lowestLayer
            moveFraction = input.moveFraction
            if scrubbing { markPreviewMotion("layer") }
            currentMoveDelivery.begin(owner: StudioPreviewMoveOwner(source: input.preview?.id, layer: currentLayer,
                lowestLayer: lowestLayer, fraction: moveFraction, visible: displayingPreview))
            // The canvas keeps the arrows in Preview too and steps the layer
            // itself: the slider's hidden shortcuts don't reliably get them.
            host?.claimsArrowKeys = true
            host?.previewArrowKeys = displayingPreview
            // Entering Preview takes keyboard focus from Prepare's fields, so the
            // arrow keys reach the layer slider's shortcuts (spec 2.4).
            if displayingPreview && !wasPreview { DispatchQueue.main.async { [weak self] in _ = self?.host?.becomeFirstResponder() } }
            else if wasPreview && !displayingPreview { claimKeyboardFocus() }
            guard !hasFatalError, device != nil else { return }
            // Toolpath-only streaming does not need a second GPU copy of every
            // plate's hidden model. CPU scene geometry remains in the model;
            // returning to Prepare reuploads it without a native re-slice.
            let streamContext = input.showPreview && (input.preview?.stream != nil || input.previewFramingSource?.stream != nil)
            let requiredMeshes = streamContext ? input.meshes.filter {
                $0.volumeType == 0 && (previewShells?.contains(objectID: $0.objectID, instanceID: $0.instanceID) == true ||
                    warningShells?.contains(objectID: $0.objectID, instanceID: $0.instanceID) == true)
            } : input.meshes
            attemptedMeshIDs = Set(requiredMeshes.map(\.id))
            attemptedPreviewCount = input.preview?.sourceSegmentCount ?? 0
            if allocationFailed {
                guard attemptedMeshIDs != failedMeshIDs || attemptedPreviewCount != failedPreviewCount else { return }
                allocationFailed = false
                host?.clearFailure()
            }
            let safeBed = SIMD2<Float>(input.bedSize.x.isFinite && input.bedSize.x > 0 ? input.bedSize.x : 256,
                                      input.bedSize.y.isFinite && input.bedSize.y > 0 ? input.bedSize.y : 256)
            let validPlates = input.plates.filter {
                $0.origin.x.isFinite && $0.origin.y.isFinite && $0.size.x.isFinite && $0.size.y.isFinite && $0.size.x > 0 && $0.size.y > 0
            }
            let resolvedPlates = validPlates.isEmpty ? [StudioViewportPlate(index: 0, origin: .zero, size: safeBed, active: true)] : validPlates
            // Entering or leaving a multi-plate Preview swaps the world plate grid
            // for the sliced plate at the origin: frame the new scene.
            if wasPreview != displayingPreview, plateBuffer != nil, resolvedPlates.map(\.origin) != plates.map(\.origin) { pendingSceneFit = true }
            if input.bedLook != bedLook { bedLook = input.bedLook; plateBuffer = nil }
            let palette = StudioBedLook.palette(light: input.colorScheme == .light)
            if palette != bedPalette { bedPalette = palette; plateBuffer = nil }
            lightCanvas = input.colorScheme == .light
            if safeBed != bed || resolvedPlates != plates || plateBuffer == nil {
                bed = safeBed
                plates = resolvedPlates
                makePlate()
            }
            updateMeshes(requiredMeshes)
            guard !allocationFailed else { return }
            updateMaterialColors(input.materialColors)
            guard !allocationFailed else { return }
            previewProjectID = input.previewProjectID; streamMoveHandler = input.onCurrentMoveData; streamRetry = input.onPreviewRetry; streamStarted = input.onPreviewRenderStarted; streamReloading = input.previewReloading
            updatePreview(input.preview)
            guard !allocationFailed else { return }
            if wasPreview && !displayingPreview { restorePrepareCamera() }
            if let request = input.prepareFramingRequest, request.id != lastPrepareFramingRequestID {
                lastPrepareFramingRequestID = request.id
                pendingPrepareFramingRequest = request
            }
            let hasGeometry = !meshOrder.isEmpty || (displayingPreview && (input.preview?.drawSegmentCount ?? 0) > 0)
            if !displayingPreview, let request = pendingPrepareFramingRequest {
                if request.includesPlate {
                    // A later edit may have added geometry before this update.
                    // Do not let a stale New Project fit override that work.
                    if input.objects.isEmpty {
                        cancelCameraTransition()
                        fit(includePlate: true)
                        didFitScene = true; pendingSceneFit = false
                    }
                    pendingPrepareFramingRequest = nil
                } else if request.objectIDs.isEmpty ||
                    !request.objectIDs.isSubset(of: Set(input.objects.map(\.id))) {
                    // Discard a request whose objects were removed before geometry arrived.
                    pendingPrepareFramingRequest = nil
                } else if request.objectIDs.allSatisfy({ objectBounds[$0]?.valid == true }) {
                    // Explicit Open/Add replaces manual intent; ordinary edits never request this.
                    cancelCameraTransition()
                    fit(includePlate: false, prepareObjectIDs: request.objectIDs)
                    pendingPrepareFramingRequest = nil
                    didFitScene = true; pendingSceneFit = false
                }
            }
            if (!didFitScene && resizeFitIncludesPlate != nil) ||
                (displayingPreview && (pendingSceneFit || (hasGeometry && !hadGeometry))) {
                fit(includePlate: displayingPreview || !hasGeometry)
                didFitScene = true; pendingSceneFit = false
            }
            hadGeometry = hasGeometry
            if !displayingPreview, prepareChromeChanged, resizeFitIncludesPlate == false {
                fit(includePlate: false, prepareObjectIDs: prepareFitObjectIDs, firstInstanceOnly: prepareFitFirstInstanceOnly)
            }
            if displayingPreview, occlusionChanged, let includePlate = resizeFitIncludesPlate {
                fit(includePlate: includePlate)
            }
            if let command = input.cameraCommand, command.id != lastCommand {
                lastCommand = command.id
                apply(command.action)
            }
            if warningChanged, let warning {
                let framedModel = warningShells.map(framePreviewWarning) ?? false
                if framedModel || !warning.layerRanges.isEmpty { pendingWarningFrame = warning.id }
            }
            if displayingPreview, let command = input.previewMoveCommand, command.id != lastPreviewMoveCommand {
                lastPreviewMoveCommand = command.id
                // SwiftUI supplied this request during updateUIView; deliver
                // the resulting binding change after that update finishes.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.displayingPreview else { return }
                    self.stepPreviewMoves(by: command.delta)
                }
            }
            // Paint and Cut's framing waits for the selection and its meshes;
            // leaving the tool (or losing the selection) drops it.
            if pendingToolFrame {
                if (mode != .paint && mode != .cut) || selected == nil || displayingPreview { pendingToolFrame = false }
                else if frameSelectionForTool() { pendingToolFrame = false }
            }
            // Camera/keyboard commands above may have changed the fraction.
            // Deliver only the final state, with its source/layer ownership.
            if streamSource == nil, let handler = input.onCurrentMove {
                currentMoveDelivery.update(owner: StudioPreviewMoveOwner(source: displayedPreviewID, layer: currentLayer,
                    lowestLayer: lowestLayer, fraction: moveFraction, visible: displayingPreview),
                    move: currentMove().map { previewSourceRows[$0] }, deliver: handler)
            } else { currentMoveDelivery.invalidate() }
            host?.canvasElement.accessibilityLabel = displayingPreview ? "3D toolpath preview" : "3D build plate"
            let objects = Set(meshCache.values.map(\.objectID)).count
            host?.canvasElement.accessibilityValue = displayingPreview ? "Layer \(currentLayer + 1)" : "\(objects) \(objects == 1 ? "object" : "objects")\(selected == nil ? "" : ", object selected")\(colourPaintBuffers.isEmpty ? "" : ", with color paint")"
            host?.canvasElement.accessibilityHint = editable
                ? "Tap to select, drag to move. Pinch to zoom."
                : "Drag to orbit, pinch to zoom, or use the camera controls."
            requestDraw()
        }

        private func updateMeshes(_ meshes: [SceneMesh]) {
            guard let device else { return }
            let validIDs = Set(meshes.map(\.id))
            let oldObjects = Set(meshCache.values.map(\.objectID))
            let newObjects = Set(meshes.map(\.objectID))
            if displayingPreview, !newObjects.isEmpty && oldObjects.isDisjoint(with: newObjects) { pendingSceneFit = true }
            var changed = validIDs != Set(meshCache.keys)
            meshCache = meshCache.filter { validIDs.contains($0.key) }
            meshOrder = []
            for mesh in meshes {
                guard mesh.vertices.count >= 18, mesh.vertices.count % 18 == 0 else { continue }
                if var cached = meshCache[mesh.id], cached.objectID == mesh.objectID,
                   cached.instanceID == mesh.instanceID, cached.volumeType == mesh.volumeType,
                   sameStorage(cached.vertices, mesh.vertices) || cached.vertices == mesh.vertices {
                    // Assignment changes affect draw uniforms, not geometry.
                    if cached.colorIndex != mesh.colorIndex {
                        cached.colorIndex = mesh.colorIndex
                        meshCache[mesh.id] = cached
                    }
                    meshOrder.append(mesh.id)
                    continue
                }
                guard mesh.vertices.allSatisfy(\.isFinite) else { continue }
                let buffer = mesh.vertices.withUnsafeBufferPointer { pointer -> MTLBuffer? in
                    guard let base = pointer.baseAddress else { return nil }
                    return device.makeBuffer(bytes: base, length: pointer.count * MemoryLayout<Float>.stride, options: .storageModeShared)
                }
                guard let buffer else { failAllocation(); return }
                buffer.label = "World mesh \(mesh.id)"
                // Pick's chunk boxes; their union is the mesh's bounds.
                let chunks = pickChunks(mesh.vertices)
                var bounds = Bounds()
                for chunk in chunks { bounds.include(chunk) }
                var wireframe: MTLBuffer?
                if mesh.volumeType != 0 {
                    // The sharp edges only (a sphere's facets would be noise);
                    // the see-through fill shows the rest.
                    var color = Self.volumeTint(mesh.volumeType); color.w = 0.85
                    let edges = Self.featureEdges(mesh.vertices).map { LineVertex(position: SIMD4($0, 1), color: color) }
                    if !edges.isEmpty {
                        wireframe = makeBuffer(edges)
                        guard wireframe != nil else { failAllocation(); return }
                    }
                }
                meshCache[mesh.id] = CachedMesh(objectID: mesh.objectID, instanceID: mesh.instanceID, vertices: mesh.vertices,
                                               colorIndex: mesh.colorIndex, volumeType: mesh.volumeType,
                                               buffer: buffer, wireframe: wireframe, bounds: bounds, volumeID: mesh.volumeID,
                                               isDisplayProxy: mesh.isDisplayProxy, chunks: chunks)
                meshOrder.append(mesh.id)
                changed = true
            }
            if let active = manipulation, active.kind == .rotate {
                let current = Set(active.rotationTargets.flatMap { meshIDs($0.objectID, $0.instanceID) })
                if current != active.rotationMeshIDs { manipulation = nil; liveGroup = []; requestDraw() }
            }
            // A finished drag stays drawn in place until the engine's new
            // geometry for that instance arrives.
            if let pending = pendingCommit, meshIDs(pending.objectID, pending.instanceID) != pending.meshIDs {
                pendingCommit = nil
                liveGroup = []
            }
            guard changed else { return }
            sceneBounds = Bounds()
            objectBounds = [:]
            instanceBounds = [:]
            for key in meshOrder {
                guard let mesh = meshCache[key] else { continue }
                sceneBounds.include(mesh.bounds)
                objectBounds[mesh.objectID, default: Bounds()].include(mesh.bounds)
                instanceBounds[mesh.objectID + "\u{1}" + mesh.instanceID, default: Bounds()].include(mesh.bounds)
            }
        }

        private func meshIDs(_ objectID: String, _ instanceID: String) -> Set<String> {
            Set(meshOrder.filter { meshCache[$0]?.objectID == objectID && meshCache[$0]?.instanceID == instanceID })
        }

        private func updateMaterialColors(_ colors: StudioMaterialColors) {
            materialColors = colors
            let palette = colors.renderPalette
            guard materialColorBuffer == nil || materialRenderPalette != palette else { return }
            // Replace this small buffer without mutating a buffer still used by
            // an in-flight draw. Meshes, segment instances and bead geometry stay cached.
            materialColorBuffer = makeBuffer(palette)
            materialRenderPalette = palette
            materialColorBuffer?.label = "Project filament colors and unknown-slot fallback"
            if materialColorBuffer == nil { failAllocation() }
        }

        private func updatePreview(_ preview: SlicePreview?) {
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            if displayedPreviewID != preview?.id { diagnosticPreviewSourceGeneration &+= 1 }
            #endif
            let changedPreview = displayedPreviewID != preview?.id
            displayedPreviewID = preview?.id
            previewRanges = preview?.ranges ?? [:]
            let next = preview?.stream
            if streamSource?.identity != next?.identity {
                streamPresentation?.cancel()
                if streamSource != nil { previewRetirementOwner?.releaseInactiveResources() }
                streamSource = next
            }
            // Keep only the newest immutable input while the old GPU/CPU reads
            // drain; resuming cannot revive a displaced source or stale layer.
            pendingPreviewAfterRetirement = previewResourcesSuspended && displayingPreview ? preview : nil
            if next != nil { depthTarget = nil; colorTarget = nil }
            if next == nil { host?.showPreviewStatus(updating: false, issue: nil) }
            guard displayingPreview, let preview, let resident = preview.resident, let draw = resident.draw else {
                // Cancellation never leaves the previous plate's paths visible
                // under a new preview identity, and never falls back to main-actor work.
                previewBuffer = nil; previewSource = StudioPreviewRows([]); previewLayers = []; previewSourceMoves = []
                previewSourceRows = []; previewEnds = []
                markerBuffer = nil; markerSource = StudioPreviewRows([]); markerLayers = []; markerSourceMoves = []
                return
            }
            guard !previewResourcesSuspended else { return }
            updateMarkers(resident.markers, draw: draw)
            let source = resident.segments
            // Identical source rows can have different object labels.
            guard changedPreview || !StudioPreparedPreviewDraw.reusesSource(previewSource, source) else { return }
            previewSource = source
            previewSourceRows = draw.sourceRows
            previewSourceMoves = draw.sourceMoves
            previewEnds = draw.ends
            previewLayers = draw.layers
            previewBuffer = makeBuffer(draw.segments)
            if !draw.segments.isEmpty && previewBuffer == nil { failAllocation() }
        }

        /// Desktop's option markers as points in their colours, by layer.
        private func updateMarkers(_ markers: StudioPreviewRows, draw: StudioPreparedPreviewDraw) {
            guard !StudioPreparedPreviewDraw.reusesSource(markerSource, markers) else { return }
            markerSource = markers
            markerLayers = draw.markerLayers
            markerSourceMoves = draw.markerMoves
            markerBuffer = makeBuffer(draw.markers)
        }

        /// Desktop's bed (Bed3D and PartPlate, current theme): the printer's bed
        /// model under each plate (a flat bed without one), the unselected
        /// plates' fills, the exclude area, the selected plate's logo, and a
        /// 10 mm grid with every fifth line bold and the plate's outline.
        private func makePlate() {
            let ground = StudioBedLook.groundZ
            let model = bedLook.model.flatMap { StudioBedAssets.shared.model($0) }
            bedIsModel = model != nil
            var beds: [Float] = [], fills: [Float] = [], excludes: [Float] = [], logo: [Float] = []
            var thin: [LineVertex] = [], bold: [LineVertex] = [], axes: [LineVertex] = [], hatch: [LineVertex] = [], reachLines: [LineVertex] = []
            func quad(_ o: SIMD2<Float>, _ size: SIMD2<Float>, z: Float, into out: inout [Float]) {
                let corners = [SIMD2(o.x, o.y), SIMD2(o.x + size.x, o.y), SIMD2(o.x + size.x, o.y + size.y), SIMD2(o.x, o.y + size.y)]
                for index in [0, 1, 2, 0, 2, 3] { out += [corners[index].x, corners[index].y, z, 0, 0, 1] }
            }
            func segment(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ color: SIMD4<Float>) -> [LineVertex] {
                [LineVertex(position: SIMD4(a.x, a.y, ground, 1), color: color), LineVertex(position: SIMD4(b.x, b.y, ground, 1), color: color)]
            }
            let multiple = plates.count > 1
            for plate in plates {
                let o = plate.origin, size = plate.size
                let selected = plate.active || !multiple
                if let model {
                    // Bed3D::update_model_offset: a "bbl-3dp-" model sits at the plate's origin, 0.45 mm down.
                    beds.reserveCapacity(beds.count + model.vertices.count)
                    var index = 0
                    while index + 5 < model.vertices.count {
                        beds += [model.vertices[index] + o.x, model.vertices[index + 1] + o.y, model.vertices[index + 2] + StudioBedLook.modelZ,
                                 model.vertices[index + 3], model.vertices[index + 4], model.vertices[index + 5]]
                        index += 6
                    }
                } else {
                    quad(o, size, z: ground - 0.01, into: &beds)
                }
                if !selected { quad(o, size, z: ground, into: &fills) }
                // The exclude area as a fan (desktop's areas are simple corner cut-outs),
                // dim, with a diagonal hatch rather than desktop's bright tiles.
                let area = bedLook.excludeArea
                if area.count >= 3 {
                    for index in 1..<(area.count - 1) {
                        for point in [area[0], area[index], area[index + 1]] { excludes += [o.x + point.x, o.y + point.y, ground + 0.005, 0, 0, 1] }
                    }
                    for (a, b) in StudioBedLook.hatch(area) { hatch += segment(o + a, o + b, StudioBedLook.excludeHatchColor) }
                }
                if let reach = plate.toolReach, reach.showsLimits {
                    let color = reach.hasVerifiedUsage ? SIMD4<Float>(0.91, 0.59, 0.24, selected ? 0.95 : 0.55) : SIMD4<Float>(0.61, 0.65, 0.69, 0.75)
                    func reachSegment(_ a: SIMD2<Double>, _ b: SIMD2<Double>) {
                        let a = o + SIMD2(Float(a.x), Float(a.y)), b = o + SIMD2(Float(b.x), Float(b.y))
                        reachLines += [LineVertex(position: SIMD4(a.x, a.y, ground + 0.015, 1), color: color),
                                       LineVertex(position: SIMD4(b.x, b.y, ground + 0.015, 1), color: color)]
                    }
                    for tool in reach.tools {
                        let corners = reach.profile.areas[tool].corners
                        for index in corners.indices {
                            let a = corners[index], b = corners[(index + 1) % corners.count], bed = reach.profile.bed
                            // The ordinary grid already draws the outer edge.
                            if (a.x == b.x && (a.x == bed.min.x || a.x == bed.max.x)) ||
                               (a.y == b.y && (a.y == bed.min.y || a.y == bed.max.y)) { continue }
                            reachSegment(a, b)
                        }
                    }
                    // A known assignment shades what it cannot use; an automatic one shades every
                    // strip that one of the nozzles cannot reach, so the limit is on the plate before slicing.
                    for area in reach.hasVerifiedUsage ? reach.excludedAreas : reach.strips.map(\.rect) {
                        let polygon = area.corners.map { SIMD2<Float>(Float($0.x), Float($0.y)) }
                        for (a, b) in StudioBedLook.hatch(polygon, spacing: 4) {
                            reachSegment(SIMD2(Double(a.x), Double(a.y)), SIMD2(Double(b.x), Double(b.y)))
                        }
                    }
                }
                let color = selected ? bedPalette.selectedGrid : bedPalette.grid
                for (count, x) in stride(from: Float(0), through: size.x + 0.001, by: 10).enumerated() {
                    let line = segment(SIMD2(o.x + x, o.y), SIMD2(o.x + x, o.y + size.y), color)
                    if count % 5 == 0 { bold += line } else { thin += line }
                }
                for (count, y) in stride(from: Float(0), through: size.y + 0.001, by: 10).enumerated() {
                    let line = segment(SIMD2(o.x, o.y + y), SIMD2(o.x + size.x, o.y + y), color)
                    if count % 5 == 0 { bold += line } else { thin += line }
                }
                // Desktop adds the bed's outline to the grid.
                let corners = [o, SIMD2(o.x + size.x, o.y), o + size, SIMD2(o.x, o.y + size.y)]
                for index in corners.indices { thin += segment(corners[index], corners[(index + 1) % 4], color) }
                if selected && bedLook.texture != nil {
                    // Desktop stretches the logo over the bed model's footprint, its top at the back.
                    let low = o + (model.map { SIMD2($0.minimum.x, $0.minimum.y) } ?? .zero)
                    let high = o + (model.map { SIMD2($0.maximum.x, $0.maximum.y) } ?? size)
                    let z = ground + 0.01
                    let points: [(SIMD2<Float>, SIMD2<Float>)] = [(low, SIMD2(0, 1)), (SIMD2(high.x, low.y), SIMD2(1, 1)),
                                                                  (high, SIMD2(1, 0)), (SIMD2(low.x, high.y), SIMD2(0, 0))]
                    for index in [0, 1, 2, 0, 2, 3] {
                        logo += [points[index].0.x, points[index].0.y, z, 1, points[index].1.x, points[index].1.y, 0, 0]
                    }
                }
            }
            plateBuffer = makeBuffer(beds); plateVertexCount = beds.count / 6
            plateFillBuffer = makeBuffer(fills); plateFillCount = fills.count / 6
            excludeBuffer = makeBuffer(excludes); excludeCount = excludes.count / 6
            logoBuffer = makeBuffer(logo)
            thinGridBuffer = makeBuffer(thin); thinGridCount = thin.count
            boldGridBuffer = makeBuffer(bold + reachLines); boldGridCount = bold.count + reachLines.count
            excludeHatchBuffer = makeBuffer(hatch); excludeHatchCount = hatch.count
            let first = plates.first?.origin ?? .zero
            let size = plates.first?.size ?? bed
            let axis: Float = min(25, min(size.x, size.y) * 0.15)
            func add(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ color: SIMD4<Float>) {
                axes += [LineVertex(position: SIMD4(a, 1), color: color), LineVertex(position: SIMD4(b, 1), color: color)]
            }
            add(SIMD3(first.x, first.y, 0.15), SIMD3(first.x + axis, first.y, 0.15), SIMD4(0.94, 0.43, 0.41, 1))
            add(SIMD3(first.x, first.y, 0.15), SIMD3(first.x, first.y + axis, 0.15), SIMD4(0.41, 0.85, 0.58, 1))
            add(SIMD3(first.x, first.y, 0), SIMD3(first.x, first.y, axis), SIMD4(0.39, 0.65, 0.98, 1))
            gridBuffer = makeBuffer(axes)
            gridCount = axes.count
            if bedLook.texture != logoTextureURL {
                logoTextureURL = bedLook.texture
                logoTexture = bedLook.texture.flatMap { url in device.flatMap { StudioBedAssets.shared.logo(url, device: $0, queue: queue) } }
            }
            syncPlateLabels()
        }

        /// The bed under everything: bed models (or flat beds), the unselected
        /// plates' fills, exclude areas, then the selected plate's logo.
        private func drawBed(_ encoder: MTLRenderCommandEncoder, uniforms: inout Uniforms) {
            // A virtual build plate should not obscure the part's underside.
            guard eye.z >= 0 else { return }
            let saved = uniforms.baseColor
            // The mesh shader lights a face-up surface at 0.861: divide so the tops show desktop's colours.
            func flat(_ buffer: MTLBuffer?, _ count: Int, _ color: SIMD4<Float>) {
                guard let buffer, count > 0 else { return }
                uniforms.baseColor = SIMD4(color.x / 0.861, color.y / 0.861, color.z / 0.861, 1)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
            }
            flat(plateBuffer, plateVertexCount, bedIsModel ? bedPalette.model : StudioBedLook.customBedColor)
            flat(plateFillBuffer, plateFillCount, bedPalette.unselected)
            flat(excludeBuffer, excludeCount, StudioBedLook.excludeColor)
            if let logoBuffer, let logoTexture, let texturePipeline, let meshPipeline {
                // Drawn without writing depth, so the grid still shows through its clear parts.
                encoder.setRenderPipelineState(texturePipeline)
                encoder.setDepthStencilState(lineDepthState)
                encoder.setVertexBuffer(logoBuffer, offset: 0, index: 0)
                encoder.setFragmentTexture(logoTexture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                encoder.setRenderPipelineState(meshPipeline)
                encoder.setDepthStencilState(depthState)
            }
            uniforms.baseColor = saved
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        }

        /// Desktop's grid: 1 pt lines, every fifth 2 pt.
        private func drawGrid(_ encoder: MTLRenderCommandEncoder, pixelScale: Float) {
            guard let thickPipeline else { return }
            encoder.setRenderPipelineState(thickPipeline)
            for (buffer, count, points) in [(excludeHatchBuffer, excludeHatchCount, Float(1)), (thinGridBuffer, thinGridCount, Float(1)),
                                            (boldGridBuffer, boldGridCount, Float(2))] {
                guard let buffer, count > 1 else { continue }
                var width = points * pixelScale
                encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                encoder.setVertexBytes(&width, length: MemoryLayout<Float>.stride, index: 2)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count / 2)
            }
        }

        /// The union of every plate's bed (x/y), for camera fit and drag limits.
        private var platesBounds: (minimum: SIMD2<Float>, maximum: SIMD2<Float>) {
            var low = SIMD2<Float>(repeating: .infinity), high = SIMD2<Float>(repeating: -.infinity)
            for plate in plates { low = simd_min(low, plate.origin); high = simd_max(high, plate.origin + plate.size) }
            return low.x.isFinite ? (low, high) : (.zero, bed)
        }

        private func plateIndex(at point: SIMD2<Float>) -> Int? {
            plates.first { point.x >= $0.origin.x && point.y >= $0.origin.y &&
                point.x <= $0.origin.x + $0.size.x && point.y <= $0.origin.y + $0.size.y }?.index
        }

        /// Plate numbers beside each bed's front-left corner (multi-plate only).
        private func syncPlateLabels() {
            guard let host else { return }
            let wanted = plates.count > 1 ? plates.count : 0
            while plateLabels.count < wanted {
                let label = UILabel()
                label.font = .systemFont(ofSize: 13, weight: .semibold)
                label.textAlignment = .center
                label.isUserInteractionEnabled = false
                label.isAccessibilityElement = false
                label.layer.cornerRadius = 6
                label.layer.masksToBounds = true
                label.isHidden = true
                host.insertSubview(label, at: min(1, host.subviews.count))
                plateLabels.append(label)
            }
            while plateLabels.count > wanted { plateLabels.removeLast().removeFromSuperview() }
            for (label, plate) in zip(plateLabels, plates) {
                label.text = "\(plate.index + 1)" + (plate.locked ? " 🔒" : "")
                label.textColor = plate.active ? .white : UIColor(white: 0.85, alpha: 1)
                label.backgroundColor = plate.active ? UIColor(red: 0.0, green: 0.62, blue: 0.24, alpha: 0.95) : UIColor(white: 0.18, alpha: 0.85)
                label.sizeToFit()
                label.bounds.size = CGSize(width: max(26, label.bounds.width + 12), height: 22)
            }
        }

        /// Desktop's Show Labels: the name (with the copy's number when there
        /// are several) on a small dark tag above each object.
        private func syncObjectLabels(_ objects: [StudioObject], shown: Bool) {
            guard let host else { return }
            var wanted: [String: (text: String, anchor: SIMD3<Float>)] = [:]
            var order: [String] = []
            if shown {
                for object in objects {
                    for (index, instance) in object.instances.enumerated() {
                        guard let low = instance.boundsMin, let high = instance.boundsMax, low.count == 3, high.count == 3 else { continue }
                        let name = StudioDisplayFormat.objectTitle(object.name) + (object.instances.count > 1 ? " (\(index + 1))" : "")
                        let key = object.id + "\u{1}" + instance.id
                        order.append(key)
                        wanted[key] = (name, SIMD3(Float((low[0] + high[0]) / 2), Float((low[1] + high[1]) / 2), Float(high[2])))
                    }
                }
            }
            var changed = false
            for (key, label) in objectLabels where wanted[key] == nil { label.removeFromSuperview(); objectLabels[key] = nil; changed = true }
            for (key, value) in wanted {
                let label: UILabel
                if let existing = objectLabels[key] { label = existing } else {
                    label = UILabel()
                    label.font = .systemFont(ofSize: 13, weight: .medium)
                    label.textAlignment = .center
                    label.textColor = .white
                    label.backgroundColor = UIColor(white: 0.12, alpha: 0.8)
                    label.isUserInteractionEnabled = false
                    label.isAccessibilityElement = false
                    label.layer.cornerRadius = 6
                    label.layer.masksToBounds = true
                    label.isHidden = true
                    host.insertSubview(label, at: min(1, host.subviews.count))
                    objectLabels[key] = label
                    changed = true
                }
                if label.text != value.text {
                    label.text = value.text
                    label.sizeToFit()
                    label.bounds.size = CGSize(width: min(label.bounds.width + 12, 220), height: 22)
                    changed = true
                }
            }
            if objectLabelOrder != order { objectLabelOrder = order; changed = true }
            let anchors = wanted.mapValues { $0.anchor }
            if anchors != labelAnchors { labelAnchors = anchors; changed = true }
            if changed { requestDraw() }
        }

        private func layoutObjectLabels(mvp: simd_float4x4) {
            guard let host, !objectLabels.isEmpty else { return }
            let size = host.bounds.size
            CATransaction.begin(); CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            // Same usable viewport as the selection handles; stable source
            // object/instance order gives each identity a repeatable priority.
            var insets = chromeInsets; insets.bottom += host.safeAreaInsets.bottom
            let area = StudioPreviewFraming.freeRect(size: size,insets: insets).insetBy(dx: 4,dy: 4)
            guard !displayingPreview, area.width > 0, area.height > 0 else {
                for label in objectLabels.values { label.isHidden = true }
                return
            }
            let knobs = ([scaleKnob, rotateKnob] + rotationKnobs).filter { !$0.isHidden }.map { $0.frame.insetBy(dx: -4, dy: -4) }
            let obstacles = knobs + primeTowerLabels.filter { !$0.isHidden }.map { $0.frame.insetBy(dx: -2,dy: -2) }
            var layout = StudioObjectLabelLayout(area: area,obstacles: obstacles)
            for key in objectLabelOrder {
                guard let label = objectLabels[key] else { continue }
                if !displayingPreview, size.width > 0, let anchor = labelAnchors[key], let point = project(anchor, mvp: mvp, size: size),
                   point.x > -40, point.y > -40, point.x < size.width + 40, point.y < size.height + 40 {
                    let frame = layout.place(center: CGPoint(x: point.x,y: point.y - 16),size: label.bounds.size)
                    label.center = CGPoint(x: frame.midX,y: frame.midY)
                    label.isHidden = false
                } else { label.isHidden = true }
            }
        }

        private func layoutPlateLabels(mvp: simd_float4x4) {
            guard let host, !plateLabels.isEmpty else { return }
            let size = host.bounds.size
            for (label, plate) in zip(plateLabels, plates) {
                // Desktop draws the plate name just in front of the bed's front edge.
                let anchor = SIMD3<Float>(plate.origin.x + 4, plate.origin.y - 6, 0)
                if !displayingPreview, size.width > 0, let point = project(anchor, mvp: mvp, size: size),
                   point.x > -40, point.y > -40, point.x < size.width + 40, point.y < size.height + 40 {
                    label.center = CGPoint(x: point.x + label.bounds.width / 2, y: point.y)
                    label.isHidden = false
                } else { label.isHidden = true }
            }
        }

        private func makeBuffer<T>(_ values: [T]) -> MTLBuffer? {
            guard !values.isEmpty, let device else { return nil }
            return values.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return nil }
                return device.makeBuffer(bytes: base, length: buffer.count * MemoryLayout<T>.stride, options: .storageModeShared)
            }
        }

        private func makeBeadGeometry() throws {
            let geometry = StudioPreviewBeadGeometry.octagonal
            beadVertexBuffer = makeBuffer(geometry.vertices)
            beadIndexBuffer = makeBuffer(geometry.indices)
            beadIndexCount = geometry.indices.count
            guard beadVertexBuffer != nil, beadIndexBuffer != nil else { throw ViewportError.allocation }
            beadVertexBuffer?.label = "Shared eight-facet extrusion bead"
            beadIndexBuffer?.label = "Shared extrusion bead indices"
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            if size != lastDrawableSize, size.width > 0, size.height > 0,
               let includePlate = resizeFitIncludesPlate {
                fit(includePlate: includePlate, aspect: Float(size.width / size.height),
                    viewportSize: CGSize(width: size.width / max(view.contentScaleFactor, 1),
                                         height: size.height / max(view.contentScaleFactor, 1)),
                    prepareObjectIDs: prepareFitObjectIDs, firstInstanceOnly: prepareFitFirstInstanceOnly)
            }
            lastDrawableSize = size
            requestDraw()
        }

        private func previewShellColor(_ item: CachedMesh) -> SIMD4<Float>? {
            guard item.volumeType == 0 else { return nil }
            if warningShells?.contains(objectID: item.objectID, instanceID: item.instanceID) == true {
                return SIMD4(1, 0.63, 0.12, 0.56)
            }
            guard previewShells?.contains(objectID: item.objectID, instanceID: item.instanceID) == true else { return nil }
            var color = materialColors.value(at: item.colorIndex).renderRGBA
            color.w = 0.22
            return color
        }

        private func framePreviewWarning(_ shells: StudioPreviewShells) -> Bool {
            guard displayingPreview, let host else { return false }
            var bounds = Bounds()
            for item in meshCache.values where item.volumeType == 0 && shells.contains(objectID: item.objectID, instanceID: item.instanceID) {
                bounds.include(item.bounds)
            }
            guard bounds.valid, let framing = StudioPreviewFraming.fit(
                bounds: .init(minimum: bounds.minimum + shells.offset, maximum: bounds.maximum + shells.offset),
                size: host.bounds.size, insets: previewOcclusion, fieldOfView: fieldOfView, yaw: yaw, pitch: pitch) else { return false }
            cancelCameraTransition()
            resizeFitIncludesPlate = nil
            target = framing.target
            sceneRadius = framing.radius
            distance = framing.distance
            return true
        }

        private func reportWarningPresented(_ id: UUID?) {
            guard let id, pendingWarningFrame == id else { return }
            pendingWarningFrame = nil
            warningPresented?(id)
        }

        private func reportWarningWhenPresented(_ command: MTLCommandBuffer, id: UUID?) {
            guard let id else { return }
            command.addCompletedHandler { [weak self] result in
                guard result.status == .completed else { return }
                Task { @MainActor [weak self] in self?.reportWarningPresented(id) }
            }
        }

        /// Capture every bed/shell resource and scalar before any suspension.
        /// These closures never read this mutable Coordinator after an await.
        private func frozenStreamScene(uniforms initial: Uniforms, pixelScale: Float) ->
            (StudioPreviewStreamSceneKey, (MTLRenderCommandEncoder) -> Void,
             (StudioPreviewCurrentMove?) -> [StudioPreviewStreamOverlayBatch]) {
            let showBed = eye.z >= 0
            let flats: [(MTLBuffer?, Int, SIMD4<Float>)] = showBed ? [
                (plateBuffer, plateVertexCount, bedIsModel ? bedPalette.model : StudioBedLook.customBedColor),
                (plateFillBuffer, plateFillCount, bedPalette.unselected), (excludeBuffer, excludeCount, StudioBedLook.excludeColor)] : []
            let grids: [(MTLBuffer?, Int, Float)] = [(excludeHatchBuffer, excludeHatchCount, 1),
                (thinGridBuffer, thinGridCount, 1), (boldGridBuffer, boldGridCount, 2)]
            let mesh = meshPipeline, line = linePipeline, thick = thickPipeline, texture = texturePipeline
            let write = depthState, read = lineDepthState
            let logo = showBed ? logoBuffer : nil, image = showBed ? logoTexture : nil
            let axes = gridBuffer, axesCount = gridCount
            let tint = [Float](repeating: 0, count: Self.layerTintSamples + 4)
            var shells: [(MTLBuffer, Int, SIMD4<Float>)] = []
            let offset = warningShells?.offset ?? previewShells?.offset ?? .zero
            for key in meshOrder {
                guard let item = meshCache[key], let color = previewShellColor(item) else { continue }
                shells.append((item.buffer, item.vertices.count / 6, color))
            }
            if moveFraction != nil && toolMarkerBuffer == nil { makeToolMarker() }
            let tool = toolMarkerBuffer, toolCount = toolMarkerCount
            var key = StudioPreviewStreamSceneKey()
            for (buffer, count, color) in flats { key.resources.append(buffer.map { ObjectIdentifier($0) }); key.counts.append(count); key.values += [color.x, color.y, color.z, color.w] }
            for (buffer, count, _) in grids { key.resources.append(buffer.map { ObjectIdentifier($0) }); key.counts.append(count) }
            for resource in [logo.map { $0 as AnyObject }, image.map { $0 as AnyObject }, axes.map { $0 as AnyObject }, mesh.map { $0 as AnyObject }, line.map { $0 as AnyObject }, thick.map { $0 as AnyObject }, texture.map { $0 as AnyObject }, write.map { $0 as AnyObject }, read.map { $0 as AnyObject }] {
                key.resources.append(resource.map { ObjectIdentifier($0) })
            }
            key.counts += [axesCount, toolCount, shells.count]; key.values += [offset.x, offset.y, offset.z, initial.face.x, initial.face.y, initial.face.z, initial.face.w, initial.faceInfo.x, initial.faceInfo.y, initial.faceInfo.z, initial.faceInfo.w]
            for (buffer, count, color) in shells { key.resources.append(ObjectIdentifier(buffer)); key.counts.append(count); key.values += [color.x, color.y, color.z, color.w] }
            key.resources.append(tool.map { ObjectIdentifier($0) })
            let base: (MTLRenderCommandEncoder) -> Void = { encoder in
                guard let mesh, let line else { return }
                var uniforms = initial
                encoder.setCullMode(.none); encoder.setDepthStencilState(write); encoder.setRenderPipelineState(mesh)
                tint.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                for (buffer, count, color) in flats {
                    guard let buffer, count > 0 else { continue }
                    uniforms.baseColor = SIMD4(color.x / 0.861, color.y / 0.861, color.z / 0.861, 1)
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
                }
                if let logo, let image, let texture {
                    encoder.setRenderPipelineState(texture); encoder.setDepthStencilState(read)
                    encoder.setVertexBuffer(logo, offset: 0, index: 0); encoder.setFragmentTexture(image, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                }
                uniforms = initial
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setDepthStencilState(read)
                if let thick {
                    encoder.setRenderPipelineState(thick)
                    for (buffer, count, points) in grids {
                        guard let buffer, count > 1 else { continue }
                        var width = points * pixelScale
                        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                        encoder.setVertexBytes(&width, length: MemoryLayout<Float>.stride, index: 2)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count / 2)
                    }
                }
                encoder.setRenderPipelineState(line)
                if let axes { encoder.setVertexBuffer(axes, offset: 0, index: 0); encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: axesCount) }
            }
            let overlays: (StudioPreviewCurrentMove?) -> [StudioPreviewStreamOverlayBatch] = { move in
                var draws = shells.map { (buffer: $0.0, count: $0.1, color: $0.2, offset: offset) }
                if let move, let tool { draws.append((tool, toolCount, SIMD4(1, 1, 1, 0.5), move.end)) }
                let frozen = draws
                return StudioPreviewStreamOverlayBatch.partition(vertexCounts: frozen.map(\.count)).map { spans in
                    StudioPreviewStreamOverlayBatch(vertexCount: spans.reduce(0) { $0 + $1.vertices.count }) { encoder in
                        guard let mesh else { return }
                        var uniforms = initial
                        encoder.setRenderPipelineState(mesh); encoder.setDepthStencilState(read)
                        tint.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
                        for span in spans {
                            let draw = frozen[span.draw]
                            var shift = matrix_identity_float4x4; shift.columns.3 = SIMD4(draw.offset, 1)
                            uniforms.mvp = initial.mvp * shift; uniforms.baseColor = draw.color
                            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                            encoder.setVertexBuffer(draw.buffer, offset: 0, index: 0)
                            encoder.drawPrimitives(type: .triangle, vertexStart: span.vertices.lowerBound, vertexCount: span.vertices.count)
                        }
                    }
                }
            }
            return (key, base, overlays)
        }

        private func upscalePipeline(device: MTLDevice) -> MTLRenderPipelineState? {
            if let previewUpscalePipeline { return previewUpscalePipeline }
            guard let library = try? device.makeLibrary(source: StudioPreviewMotion.shaderSource, options: nil),
                  let vertex = library.makeFunction(name: "preview_upscale_vertex"),
                  let fragment = library.makeFunction(name: "preview_upscale_fragment") else { return nil }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex; descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            previewUpscalePipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
            return previewUpscalePipeline
        }

        private func drawStream(in view: MTKView, source: StudioPreviewStreamSource) {
            guard let device, let queue, let previewPipeline, let markerPipeline else { return }
            guard view.drawableSize.width.isFinite, view.drawableSize.height.isFinite else { return }
            let width = Int(view.drawableSize.width), height = Int(view.drawableSize.height)
            guard width > 0, height > 0 else { return }
            let now = CACurrentMediaTime()
            let moving = now < previewMotionUntil ||
                (!heldCameraGestures.isEmpty && now < previewMotionLastInput + StudioPreviewMotion.heldLimit)
            let render = StudioPreviewMotion.renderSize(width: width, height: height, moving: moving)
            do {
                if streamPresentation == nil {
                    streamPresentation = StudioPreviewStreamPresentation(renderer: try StudioPreviewStreamRenderer(device: device,
                        queue: queue, samples: sampleCount, pipelines: (previewPipeline, markerPipeline), lighting: macroLightingPipelines,
                        opaquePreview: opaquePreviewPipeline, listedOpaquePreview: listedOpaquePreviewPipeline))
                    streamPresentation?.started = { [weak self] in self?.streamStarted?() }
                }
            } catch { host?.showPreviewStatus(updating: false, issue: error.localizedDescription); return }
            guard let presentation = streamPresentation else { return }
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            presentation.renderer.diagnosticSink = previewRenderDiagnostics
            presentation.renderer.diagnosticSourceGeneration = diagnosticPreviewSourceGeneration
            #endif
            let matrices = cameraMatrices(aspect: Float(width) / Float(height)), scale = Float(width) / max(Float(view.bounds.width), 1)
            var style = StudioPreviewStreamStyle(mvp: matrices.mvp, eye: eye, width: render.width, height: render.height,
                projectionY: matrices.projection.columns.1.y, pixelScale: scale, palette: materialRenderPalette,
                mode: colorMode, range: SIMD2((previewRanges[colorMode] ?? 0...0).lowerBound, (previewRanges[colorMode] ?? 0...0).upperBound),
                hidden: hiddenMask, top: currentLayer, lowest: lowestLayer, fraction: moveFraction, travel: displayTravel, markers: shownMarkers)
            style.clear = SIMD4(view.clearColor.red, view.clearColor.green, view.clearColor.blue, view.clearColor.alpha)
            style.macroLighting = true
            style.moving = moving
            style.shadingScale = Float(render.width) / Float(width)
            let uniforms = Uniforms(mvp: matrices.mvp, viewport: SIMD4(Float(width), Float(height), matrices.projection.columns.1.y, Float(materialColors.slotCount)),
                parameters: SIMD4(Float(colorMode.rawValue), Float(currentLayer), 0, 0), baseColor: SIMD4(0.115, 0.15, 0.19, 1),
                hidden: hiddenMask, eye: SIMD4(eye, 1), face: highlightUniform.plane, faceInfo: highlightUniform.info)
            let scene = frozenStreamScene(uniforms: uniforms, pixelScale: scale)
            let owner = StudioPreviewStreamRenderer.Owner(project: previewProjectID, preview: displayedPreviewID ?? source.identity, revision: source.index.revision)
            presentation.request(source: source, owner: owner, style: style, scene: scene.0, base: scene.1, overlayBatches: scene.2,
                changed: { [weak self, weak view] in
                    guard let self else { return }
                    host?.showPreviewStatus(updating: presentation.updatingContent || streamReloading, issue: streamReloading ? nil : presentation.issue, reducedDetail: presentation.frame?.statistics.reducedDetail == true)
                    view?.setNeedsDisplay()
                }, deliver: { [weak self] move in
                    guard let self, streamSource?.identity == source.identity, displayingPreview, previewProjectID == owner.project,
                          displayedPreviewID == owner.preview, currentLayer == style.top, lowestLayer == style.lowest, moveFraction == style.fraction else { return }
                    streamMoveHandler?(move)
                })
            host?.showPreviewStatus(updating: presentation.updatingContent || streamReloading, issue: streamReloading ? nil : presentation.issue, reducedDetail: presentation.frame?.statistics.reducedDetail == true)
            let canvasValue = presentation.updating && presentation.frame.map({ $0.style.top != currentLayer }) == true
                ? "Showing layer \(presentation.frame!.style.top + 1), updating to layer \(currentLayer + 1)"
                : "Layer \(currentLayer + 1)" + (presentation.updatingContent ? ", updating view" : "")
            if host?.canvasElement.accessibilityValue != canvasValue { host?.canvasElement.accessibilityValue = canvasValue }
            let retry: () -> Bool = { [weak self] in
                guard let self, !hasFatalError, !allocationFailed, streamSource?.identity == source.identity else { return false }
                if let streamRetry { requestDraw(); streamRetry() }
                else { streamPresentation?.cancel(clear: false); requestDraw() }
                return true
            }
            host?.previewRetry = { _ = retry() }
            layoutHandles(box: nil, mvp: matrices.mvp); layoutPlateLabels(mvp: matrices.mvp); layoutObjectLabels(mvp: matrices.mvp)
            layoutMeasure(mvp: matrices.mvp)
            for label in primeTowerLabels { label.isHidden = true }
            towerClearanceOutline.isHidden = true
            // A same-owner resize keeps the prior complete displayed image until
            // a complete frame at the new pixel size is ready; never crop it.
            let frame = presentation.frame
            // The drawable already on screen stays visible through the GPU
            // retirement fence. Present the next complete frame, never a
            // cleared bed while the replacement's first frame is in flight.
            if frame == nil && (holdsLiveSliceFrame || waitingForLiveSliceFrame) { return }
            let presenting = frame.map { StudioPreviewMotion.presentation(frame: ($0.texture.width, $0.texture.height), drawable: (width, height)) } ?? .copy
            StudioPreviewMotionDiagnostics.note("draw")
            if presenting == .wait { StudioPreviewMotionDiagnostics.note("draw_wait_size"); return }
            if streamPresenting { StudioPreviewMotionDiagnostics.note("draw_wait_present"); streamNeedsPresent = true; return }
            if view.framebufferOnly { view.framebufferOnly = false }
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            let acquireStarted = CACurrentMediaTime()
            #endif
            guard let drawable = view.currentDrawable, let command = (presentQueue ?? queue).makeCommandBuffer() else {
                StudioPreviewMotionDiagnostics.note("draw_no_drawable"); return
            }
            guard drawable.texture.width == width, drawable.texture.height == height else {
                StudioPreviewMotionDiagnostics.note("draw_drawable_size"); view.setNeedsDisplay(); return
            }
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            let acquired = CACurrentMediaTime()
            #endif
            if let frame, presenting == .scale {
                guard let pipeline = upscalePipeline(device: device) else { return }
                let pass = MTLRenderPassDescriptor(); pass.colorAttachments[0].texture = drawable.texture
                pass.colorAttachments[0].loadAction = .dontCare; pass.colorAttachments[0].storeAction = .store
                guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
                encoder.setRenderPipelineState(pipeline); encoder.setFragmentTexture(frame.texture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); encoder.endEncoding()
            } else if let frame {
                guard let blit = command.makeBlitCommandEncoder() else { return }
                blit.copy(from: frame.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                    sourceSize: .init(width: width, height: height, depth: 1), to: drawable.texture, destinationSlice: 0,
                    destinationLevel: 0, destinationOrigin: .init(x: 0, y: 0, z: 0))
                blit.endEncoding()
            } else {
                let pass = MTLRenderPassDescriptor(); pass.colorAttachments[0].texture = drawable.texture
                pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].clearColor = view.clearColor; pass.colorAttachments[0].storeAction = .store
                guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }; encoder.endEncoding()
            }
            streamPresenting = true; streamNeedsPresent = false
            if let frame, frame.texture !== lastPresentedPreviewTexture {
                lastPresentedPreviewTexture = frame.texture
                StudioPreviewMotionDiagnostics.presentedNewFrame()
            }
            let warningFrame = !presentation.updating && frame?.style == style ? pendingWarningFrame : nil
            reportWarningWhenPresented(command, id: warningFrame)
            command.present(drawable)
            if frame != nil { waitingForLiveSliceFrame = false }
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            let committed = CACurrentMediaTime(), diagnostics = previewRenderDiagnostics
            let metric = diagnostics.submit(.init(sourceGeneration: diagnosticPreviewSourceGeneration, layer: frame?.style.top ?? currentLayer,
                preview: true, beadInstances: 0, beadTrianglesPerInstance: beadIndexCount / 3, travelInstances: 0, markerInstances: 0,
                drawableSeconds: max(0, acquired - acquireStarted), encodeSeconds: max(0, committed - acquired)), at: committed)
            command.addCompletedHandler { buffer in
                diagnostics.complete(metric, result: .init(completed: buffer.status == .completed,
                    latencySeconds: CACurrentMediaTime() - committed, gpuStart: buffer.gpuStartTime, gpuEnd: buffer.gpuEndTime,
                    errorCode: (buffer.error as NSError?)?.code))
            }
            #endif
            let lease = PreviewPresentationLease(presentation, frame: frame, retry: retry)
            let sourceIdentity = source.identity
            command.addCompletedHandler { [weak self, weak view, lease] completed in
                let succeeded = completed.status == .completed
                Task { @MainActor [weak self, weak view, lease] in
                    guard let self else { return }; streamPresenting = false
                    if !succeeded, !hasFatalError, !allocationFailed, streamSource?.identity == sourceIdentity,
                       host?.showPreviewPresentationFailure(lease.presentation, frame: lease.frame, retry: lease.retry) == true {
                        previewFailureShown = true
                    }
                    if streamNeedsPresent { streamNeedsPresent = false; view?.setNeedsDisplay() }
                }
            }
            command.commit()
        }

        /// This frame's pass: 4× MSAA colour resolved into the drawable (or the
        /// drawable itself), and a depth-stencil target that is never stored.
        private func renderPass(for view: MTKView, drawable: CAMetalDrawable) -> MTLRenderPassDescriptor? {
            guard let device else { return nil }
            let width = drawable.texture.width, height = drawable.texture.height
            guard width > 0, height > 0 else { return nil }
            if depthTarget?.width != width || depthTarget?.height != height {
                func target(_ format: MTLPixelFormat) -> MTLTexture? {
                    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
                    descriptor.textureType = sampleCount > 1 ? .type2DMultisample : .type2D
                    descriptor.sampleCount = sampleCount
                    descriptor.usage = .renderTarget
                    // Tile memory only on the device's GPU (no RAM for the samples);
                    // Simulator has no memoryless targets.
                    #if targetEnvironment(simulator)
                    descriptor.storageMode = .private
                    #else
                    descriptor.storageMode = device.supportsFamily(.apple2) ? .memoryless : .private
                    #endif
                    if let texture = device.makeTexture(descriptor: descriptor) { return texture }
                    descriptor.storageMode = .private
                    return device.makeTexture(descriptor: descriptor)
                }
                depthTarget = target(.depth32Float_stencil8)
                colorTarget = sampleCount > 1 ? target(.bgra8Unorm) : nil
            }
            guard let depthTarget, sampleCount == 1 || colorTarget != nil else { return nil }
            let pass = MTLRenderPassDescriptor()
            let color = pass.colorAttachments[0]!
            color.loadAction = .clear
            color.clearColor = view.clearColor
            if let colorTarget {
                color.texture = colorTarget
                color.resolveTexture = drawable.texture
                color.storeAction = .multisampleResolve
            } else {
                color.texture = drawable.texture
                color.storeAction = .store
            }
            pass.depthAttachment.texture = depthTarget
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.clearDepth = 1
            pass.depthAttachment.storeAction = .dontCare
            pass.stencilAttachment.texture = depthTarget
            pass.stencilAttachment.loadAction = .clear
            pass.stencilAttachment.clearStencil = 0
            pass.stencilAttachment.storeAction = .dontCare
            return pass
        }

        func draw(in view: MTKView) {
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            let started = CACurrentMediaTime()
            defer { StudioSettingsScrollDiagnostics.recordViewportDraw(seconds: CACurrentMediaTime() - started) }
            #endif
            guard !hasFatalError, !allocationFailed, !previewResourcesSuspended else { return }
            if displayingPreview, let streamSource { drawStream(in: view, source: streamSource); return }
            streamPresentation?.cancel(); host?.showPreviewStatus(updating: false, issue: nil)
            if !view.framebufferOnly { view.framebufferOnly = true }
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            let drawableStarted = CACurrentMediaTime()
            #endif
            guard let drawable = view.currentDrawable else { return }
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            let drawableSeconds = CACurrentMediaTime() - drawableStarted
            var diagnosticBeadInstances = 0, diagnosticTravelInstances = 0, diagnosticMarkerInstances = 0
            #endif
            guard let descriptor = renderPass(for: view, drawable: drawable), let queue,
                  let command = queue.makeCommandBuffer(), let encoder = command.makeRenderCommandEncoder(descriptor: descriptor),
                  let meshPipeline, let linePipeline, let previewPipeline else { return }
            let width = max(Float(view.drawableSize.width), 1)
            let height = max(Float(view.drawableSize.height), 1)
            let matrices = cameraMatrices(aspect: width / height)
            let pixelScale = Float(view.drawableSize.width) / max(Float(view.bounds.width), 1)
            var uniforms = Uniforms(mvp: matrices.mvp, viewport: SIMD4(width, height, matrices.projection.columns.1.y, Float(materialColors.slotCount)),
                                    parameters: SIMD4(Float(colorMode.rawValue), Float(currentLayer), 0, 0),
                                    baseColor: SIMD4(0.115, 0.15, 0.19, 1), hidden: hiddenMask, eye: SIMD4(eye, 1),
                                    face: highlightUniform.plane, faceInfo: highlightUniform.info)
            // Paint's Section view cuts the painted object (desktop's ObjectClipper).
            var paintClip = Uniforms.noClip
            if mode == .paint, let paint = paintSession {
                let toward = simd_normalize(eye - target)
                if toward.x.isFinite && toward.y.isFinite && toward.z.isFinite { paint.towardCamera = [Double(toward.x), Double(toward.y), Double(toward.z)] }
                if let plane = paint.sectionPlane, plane.count == 4 { paintClip = SIMD4(Float(plane[0]), Float(plane[1]), Float(plane[2]), Float(plane[3])) }
            }
            let paintedObject = mode == .paint ? paintSession?.objectID : nil
            // Show Overhang: desktop's normal_z = -cos(support_threshold_angle), off while painting.
            let overhangSlope: SIMD4<Float> = showOverhang && !displayingPreview && mode != .paint
                ? SIMD4(1, Float(-cos(overhangAngle * .pi / 180)), 0, 0) : .zero
            encoder.setCullMode(.none)
            encoder.setDepthStencilState(depthState)
            encoder.setRenderPipelineState(meshPipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            layerTint.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
            drawBed(encoder, uniforms: &uniforms)
            if !displayingPreview {
                uniforms.parameters.z = 0; uniforms.parameters.w = 0
                uniforms.clip = Uniforms.noClip; uniforms.slope = .zero
                for tower in primeTowerBuffers {
                    let delta = towerDrag?.plate == tower.plate ? towerDrag!.delta : .zero
                    uniforms.mvp = matrices.mvp * translation(SIMD3(delta.x, delta.y, 0))
                    uniforms.parameters.w = selectedPrimeTower == tower.plate ? 1 : 0
                    uniforms.baseColor = materialColors.value(at: tower.filament).renderRGBA
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(tower.buffer, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: tower.count)
                }
                uniforms.mvp = matrices.mvp; uniforms.parameters.w = 0
            }
            let live = liveTransform()
            let rotationMatrices = liveRotationMatrices
            let offPlate = displayingPreview ? [] : offPlateInstances(except: live)
            let movingPart = livePart
            func place(_ objectID: String, _ instanceID: String, _ volumeID: String? = nil) {
                if let live, (objectID == live.objectID && instanceID == live.instanceID && (movingPart == nil || movingPart == volumeID)) ||
                    liveGroup.contains(objectID) {
                    let delta = rotationMatrices[objectID + "\u{1}" + instanceID] ?? live.matrix
                    uniforms.mvp = matrices.mvp * delta
                    uniforms.liveWorld = delta; uniforms.liveNormal = StudioPrepareRotation.normalMatrix(delta)
                } else {
                    uniforms.mvp = matrices.mvp; uniforms.parameters.z = 0; uniforms.liveWorld = matrix_identity_float4x4; uniforms.liveNormal = matrix_identity_float3x3
                }
            }
            if !displayingPreview {
                var outlined: [CachedMesh] = []
                for key in meshOrder {
                    guard let mesh = meshCache[key], mesh.volumeType == 0 else { continue }
                    uniforms.baseColor = materialColors.value(at: mesh.colorIndex).renderRGBA
                    // w: 1 selected (neutral rim and silhouette), 2 over the plate edge (orange), 3 both.
                    let rim = focusedVolume != nil && isSelected(mesh.objectID, mesh.instanceID) && !isGroup
                        ? mesh.volumeID == focusedVolume : isSelected(mesh.objectID, mesh.instanceID)
                    uniforms.parameters.w = (rim ? 1 : 0) +
                        (offPlate.contains(mesh.objectID + "\u{1}" + mesh.instanceID) ? 2 : 0)
                    uniforms.clip = mesh.objectID == paintedObject && mesh.instanceID == paintSession?.instanceID ? paintClip : Uniforms.noClip
                    uniforms.slope = overhangSlope
                    place(mesh.objectID, mesh.instanceID, mesh.volumeID)
                    if rim { outlined.append(mesh) }
                    // The selection marks the stencil so its silhouette stays outside it.
                    encoder.setDepthStencilState(rim ? selectedDepthState : depthState)
                    encoder.setStencilReferenceValue(rim ? 1 : 0)
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertices.count / 6)
                }
                encoder.setDepthStencilState(depthState)
                encoder.setStencilReferenceValue(0)
                // The selection's silhouette: a thin dark line, then a white one,
                // outside the object, so it reads on any filament colour (white
                // and green included) and on the bed. Each ring is the selection
                // drawn shifted in eight screen directions, only on unmarked pixels.
                // The 1 px dark ring needs only four directions. A very large
                // selection (millions of vertices) skips the silhouette and keeps
                // its rim shading, so orbiting stays smooth.
                let outlinedVertices = outlined.reduce(0) { $0 + $1.vertices.count / 6 }
                // Each step redraws the selection. Large parts get fewer steps, and
                // very large ones none, so a selected model doesn't stall every
                // frame (and the main thread waiting on the GPU).
                if !outlined.isEmpty, outlinedVertices <= 1_500_000, let outlinePipeline, let haloDepthState {
                    encoder.setRenderPipelineState(outlinePipeline)
                    encoder.setDepthStencilState(haloDepthState)
                    let outerSteps = outlinedVertices <= 300_000 ? 8 : 4
                    // A white outer ring vanishes on the light canvas: use the accent green there.
                    let outer = lightCanvas ? Self.lightSelection : SIMD4<Float>(1, 1, 1, 0.95)
                    let rings: [(radius: Float, color: SIMD4<Float>, steps: Int)] = [(1, SIMD4(0, 0, 0, 0.55), 4), (2.5, outer, outerSteps)]
                    for ring in rings {
                        uniforms.baseColor = ring.color
                        for step in 0..<ring.steps {
                            let angle = Float(step) * 2 * .pi / Float(ring.steps)
                            var offset = SIMD2<Float>(cos(angle), sin(angle)) * ring.radius * pixelScale
                            encoder.setVertexBytes(&offset, length: MemoryLayout<SIMD2<Float>>.stride, index: 2)
                            for mesh in outlined {
                                uniforms.clip = mesh.objectID == paintedObject && mesh.instanceID == paintSession?.instanceID ? paintClip : Uniforms.noClip
                                place(mesh.objectID, mesh.instanceID, mesh.volumeID)
                                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                                encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
                                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertices.count / 6)
                            }
                        }
                    }
                    encoder.setRenderPipelineState(meshPipeline)
                    encoder.setDepthStencilState(depthState)
                }
                uniforms.clip = Uniforms.noClip
                uniforms.slope = .zero
            }
            // Colour paint outside paint mode (desktop shows it in the filament
            // colours), a hair in front of the surface. Layer height mode shows
            // its bands instead.
            if !displayingPreview && mode != .paint && mode != .layerHeight && !colourPaintBuffers.isEmpty {
                encoder.setDepthBias(-2, slopeScale: -2, clamp: 0)
                for paint in colourPaintBuffers {
                    uniforms.baseColor = materialColors.value(at: max(0, paint.state - 1)).renderRGBA
                    uniforms.parameters.w = (isSelected(paint.objectID, paint.instanceID) ? 1 : 0) +
                        (offPlate.contains(paint.objectID + "\u{1}" + paint.instanceID) ? 2 : 0)
                    place(paint.objectID, paint.instanceID)
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(paint.buffer, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: paint.count)
                }
                encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
            }
            // Cut: a piece moved to the other side shows that side's colour
            // (desktop's part selection), a hair in front of the surface.
            if !displayingPreview && mode == .cut, let pieces = cutSession?.currentPieces, pieces.moved {
                refreshCutPieceBuffers(pieces)
                uniforms.mvp = matrices.mvp; uniforms.parameters.z = 0; uniforms.liveWorld = matrix_identity_float4x4; uniforms.liveNormal = matrix_identity_float3x3; uniforms.parameters.w = 0
                encoder.setDepthBias(-2, slopeScale: -2, clamp: 0)
                for piece in cutPieceBuffers {
                    uniforms.baseColor = piece.above ? SIMD4(0.45, 0.72, 1.0, 1) : SIMD4(1.0, 0.78, 0.42, 1)
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(piece.buffer, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: piece.count)
                }
                encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
            }
            // Paint mode: the painted triangles, a hair in front of the surface.
            if !displayingPreview && mode == .paint && !paintBuffers.isEmpty {
                uniforms.mvp = matrices.mvp; uniforms.parameters.z = 0; uniforms.liveWorld = matrix_identity_float4x4; uniforms.liveNormal = matrix_identity_float3x3; uniforms.parameters.w = 0
                encoder.setDepthBias(-2, slopeScale: -2, clamp: 0)
                uniforms.clip = paintClip
                for group in paintBuffers {
                    uniforms.baseColor = group.color
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(group.buffer, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: group.count)
                }
                uniforms.clip = Uniforms.noClip
                encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
            }
            if !displayingPreview && mode == .paint, let cap = paintSectionBuffer {
                uniforms.mvp = matrices.mvp; uniforms.parameters.z = 0; uniforms.liveWorld = matrix_identity_float4x4; uniforms.liveNormal = matrix_identity_float3x3; uniforms.parameters.w = 0
                uniforms.clip = Uniforms.noClip; uniforms.slope = .zero
                uniforms.baseColor = SIMD4(0.72, 0.73, 0.76, 1)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setVertexBuffer(cap, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: paintSectionCount)
            }
            // Desktop's wireframe in the paint tools: the painted object's triangles as dark lines.
            if !displayingPreview && mode == .paint, let paint = paintSession, paint.showWireframe, let painted = paint.objectID {
                encoder.setTriangleFillMode(.lines)
                encoder.setDepthBias(-4, slopeScale: -4, clamp: 0)
                uniforms.clip = paintClip
                uniforms.parameters.w = 0
                uniforms.baseColor = SIMD4(0.06, 0.06, 0.07, 1)
                for key in meshOrder {
                    guard let mesh = meshCache[key], mesh.volumeType == 0, mesh.objectID == painted, mesh.instanceID == paint.instanceID else { continue }
                    place(mesh.objectID, mesh.instanceID, mesh.volumeID)
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertices.count / 6)
                }
                encoder.setTriangleFillMode(.fill)
                encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
                uniforms.clip = Uniforms.noClip
            }
            // The same lines for the Simplify panel's "Show wireframe": what an amount leaves of the mesh.
            if !displayingPreview && mode != .paint, let wired = wireframeObject {
                encoder.setTriangleFillMode(.lines)
                encoder.setDepthBias(-4, slopeScale: -4, clamp: 0)
                uniforms.clip = Uniforms.noClip
                uniforms.parameters.w = 0
                uniforms.baseColor = SIMD4(0.06, 0.06, 0.07, 1)
                for key in meshOrder {
                    guard let mesh = meshCache[key], mesh.volumeType == 0, mesh.objectID == wired else { continue }
                    place(mesh.objectID, mesh.instanceID, mesh.volumeID)
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertices.count / 6)
                }
                encoder.setTriangleFillMode(.fill)
                encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
            }
            // Negative parts, modifiers and support blockers/enforcers are
            // see-through in their type's colour, as desktop draws them.
            if !displayingPreview {
                encoder.setDepthStencilState(lineDepthState)
                for key in meshOrder {
                    guard let mesh = meshCache[key], mesh.volumeType != 0 else { continue }
                    uniforms.baseColor = Self.volumeTint(mesh.volumeType)
                    uniforms.baseColor.w = isSelected(mesh.objectID, mesh.instanceID) && mesh.volumeID == focusedVolume ? 0.55 : 0.3
                    uniforms.parameters.w = 0
                    place(mesh.objectID, mesh.instanceID, mesh.volumeID)
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertices.count / 6)
                }
                encoder.setDepthStencilState(depthState)
            }
            uniforms.mvp = matrices.mvp; uniforms.parameters.z = 0; uniforms.liveWorld = matrix_identity_float4x4; uniforms.liveNormal = matrix_identity_float3x3
            encoder.setRenderPipelineState(linePipeline)
            encoder.setDepthStencilState(lineDepthState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            drawGrid(encoder, pixelScale: pixelScale)
            encoder.setRenderPipelineState(linePipeline)
            if !displayingPreview && mode == .paint, let outline = paintBedOutlineBuffer {
                encoder.setVertexBuffer(outline, offset: 0, index: 0)
                encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: paintBedOutlineCount)
            }
            if let gridBuffer {
                encoder.setVertexBuffer(gridBuffer, offset: 0, index: 0)
                encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: gridCount)
            }
            if !displayingPreview {
                for key in meshOrder {
                    guard let mesh = meshCache[key], let wireframe = mesh.wireframe else { continue }
                    place(mesh.objectID, mesh.instanceID, mesh.volumeID)
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setVertexBuffer(wireframe, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: wireframe.length / MemoryLayout<LineVertex>.stride)
                }
                uniforms.mvp = matrices.mvp; uniforms.parameters.z = 0; uniforms.liveWorld = matrix_identity_float4x4; uniforms.liveNormal = matrix_identity_float3x3
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            }
            let box = displayingPreview ? nil : selectionBox(movingPart == nil ? live : nil)
            if let box {
                // Neutral like the silhouette (accent green on the light canvas, where
                // near-white disappears); orange (desktop's) while it is off the plate.
                let onPlate: SIMD4<Float> = lightCanvas ? Self.lightSelection : SIMD4(0.92, 0.93, 0.95, 0.55)
                let color: SIMD4<Float> = box.onPlate ? onPlate : SIMD4(1, 0.62, 0.22, 1)
                // First faintly over everything, then solid where nothing is nearer:
                // a part selected inside another (a bowl in a pumpkin) stays findable.
                let faint = SIMD4<Float>(color.x, color.y, color.z, color.w * 0.35)
                // Never a nil depth state (it breaks the Metal Simulator).
                for case let (state?, tint) in [(overlayDepthState, faint), (lineDepthState, color)] {
                    encoder.setDepthStencilState(state)
                    var lines = Bounds.edges.flatMap { [LineVertex(position: SIMD4(box.corners[$0.0], 1), color: tint),
                                                        LineVertex(position: SIMD4(box.corners[$0.1], 1), color: tint)] }
                    if let thickPipeline {
                        var width = pixelScale
                        encoder.setRenderPipelineState(thickPipeline)
                        encoder.setVertexBytes(&lines, length: lines.count * MemoryLayout<LineVertex>.stride, index: 0)
                        encoder.setVertexBytes(&width, length: MemoryLayout<Float>.stride, index: 2)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: lines.count / 2)
                        encoder.setRenderPipelineState(linePipeline)
                    } else {
                        encoder.setVertexBytes(&lines, length: lines.count * MemoryLayout<LineVertex>.stride, index: 0)
                        encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: lines.count)
                    }
                }
            }
            if !displayingPreview, mode == .paint, let ring = brushRing, let paint = paintSession,
               paint.tool == .circle || paint.tool == .sphere || paint.tool == .height {
                var lines: [LineVertex] = []
                if paint.tool == .height {
                    // Height range: the band's bottom and top edges around the object.
                    if let instance = paint.objectID.flatMap({ objectsByID[$0] })?.instances.first(where: { $0.id == paint.instanceID }),
                       let low = instance.boundsMin, let high = instance.boundsMax, low.count == 3, high.count == 3 {
                        lines = Self.bandLines(minimum: SIMD2(Float(low[0]), Float(low[1])), maximum: SIMD2(Float(high[0]), Float(high[1])),
                                               bottom: ring.center.z, top: ring.center.z + Float(paint.bandHeight))
                    }
                } else {
                    lines = Self.brushRingLines(center: ring.center, direction: ring.direction, radius: Float(paint.size))
                }
                if !lines.isEmpty, lines.count * MemoryLayout<LineVertex>.stride <= 4096 {
                    encoder.setDepthStencilState(overlayDepthState)
                    encoder.setVertexBytes(&lines, length: lines.count * MemoryLayout<LineVertex>.stride, index: 0)
                    encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: lines.count)
                    encoder.setDepthStencilState(lineDepthState)
                }
            }
            if displayingPreview, let previewBuffer, let beadVertexBuffer, let beadIndexBuffer, let materialColorBuffer {
                let range = StudioPreviewDraw.range(layers: previewLayers, top: currentLayer,
                                                    lowest: lowestLayer, moveFraction: moveFraction)
                let first = range.lowerBound, count = range.count
                if count > 0 {
                    encoder.setRenderPipelineState(previewPipeline)
                    encoder.setDepthStencilState(depthState)
                    encoder.setVertexBuffer(previewBuffer, offset: 0, index: 0)
                    encoder.setVertexBuffer(beadVertexBuffer, offset: 0, index: 2)
                    encoder.setVertexBuffer(materialColorBuffer, offset: 0, index: 3)
                    let bounds = previewRanges[colorMode] ?? 0...0
                    var span = SIMD2<Float>(bounds.lowerBound, bounds.upperBound)
                    encoder.setVertexBytes(&span, length: MemoryLayout<SIMD2<Float>>.stride, index: 4)
                    var drawn = SIMD2<UInt32>(UInt32(first), UInt32(first + count))
                    encoder.setVertexBytes(&drawn, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 5)
                    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.drawIndexedPrimitives(type: .triangle, indexCount: beadIndexCount,
                                                  indexType: .uint16, indexBuffer: beadIndexBuffer,
                                                  indexBufferOffset: 0, instanceCount: count, baseVertex: 0, baseInstance: first)
                    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                    diagnosticBeadInstances += count
                    #endif
                    let showWipe = shownMarkers.contains(StudioPreviewMarker.wipe.rawValue)
                    if displayTravel || showWipe {
                        // Travel is translucent and must not write depth over
                        // later extrusion. Reuse the same immutable GPU buffer.
                        // parameters.w: bit 1 travel shown, bit 2 wipes shown.
                        uniforms.parameters.z = 1
                        uniforms.parameters.w = (displayTravel ? 1 : 0) + (showWipe ? 2 : 0)
                        encoder.setDepthStencilState(lineDepthState)
                        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count, baseInstance: first)
                        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                        diagnosticTravelInstances += count
                        #endif
                        uniforms.parameters.w = 0
                    }
                }
                // Desktop's option markers (Retract, Unretract, Seams, Filament changes) on the shown layers.
                let types = shownMarkers.subtracting([StudioPreviewMarker.wipe.rawValue])
                if !types.isEmpty, let markerBuffer, let markerPipeline, !markerLayers.isEmpty {
                    let markerRange = StudioPreviewDraw.markerRange(layers: markerLayers, sourceMoves: markerSourceMoves,
                        segmentLayers: previewLayers, segmentMoves: previewSourceMoves,
                        top: currentLayer, lowest: lowestLayer, moveFraction: moveFraction)
                    let from = markerRange.lowerBound, through = markerRange.upperBound
                    if through > from {
                        var mask = types.reduce(UInt32(0)) { $0 | (1 << UInt32(max(0, min($1, 31)))) }
                        let markerScale = Float(view.drawableSize.width / max(view.bounds.width, 1))
                        var size = 4 * markerScale
                        var markerStyle = StudioPreviewMarkerGeometry.parameters(pixelScale: markerScale)
                        encoder.setRenderPipelineState(markerPipeline)
                        encoder.setDepthStencilState(lineDepthState)
                        encoder.setVertexBuffer(markerBuffer, offset: 0, index: 0)
                        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                        encoder.setVertexBytes(&size, length: MemoryLayout<Float>.stride, index: 2)
                        encoder.setVertexBytes(&mask, length: MemoryLayout<UInt32>.stride, index: 3)
                        encoder.setVertexBytes(&markerStyle, length: MemoryLayout<SIMD4<Float>>.stride, index: 4)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: through - from, baseInstance: from)
                        #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
                        diagnosticMarkerInstances += through - from
                        #endif
                    }
                }
                // Desktop's shells: the plate's models over the toolpaths,
                // see-through, not writing depth.
                if let shells = warningShells ?? previewShells, !shells.isEmpty {
                    encoder.setRenderPipelineState(meshPipeline)
                    encoder.setDepthStencilState(lineDepthState)
                    var shell = uniforms
                    shell.mvp = matrices.mvp * translation(shells.offset)
                    shell.parameters.z = 0; shell.parameters.w = 0
                    for key in meshOrder {
                        guard let mesh = meshCache[key], let color = previewShellColor(mesh) else { continue }
                        shell.baseColor = color
                        encoder.setVertexBytes(&shell, length: MemoryLayout<Uniforms>.stride, index: 1)
                        encoder.setFragmentBytes(&shell, length: MemoryLayout<Uniforms>.stride, index: 1)
                        encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.vertices.count / 6)
                    }
                }
                // Desktop's tool marker: a translucent white arrow on the current
                // move while the move slider is in use.
                if let index = currentMove() {
                    if toolMarkerBuffer == nil { makeToolMarker() }
                    if let toolMarkerBuffer {
                        var marker = uniforms
                        marker.mvp = matrices.mvp * translation(previewEnds[index])
                        marker.baseColor = SIMD4(1, 1, 1, 0.5)
                        marker.parameters.z = 0; marker.parameters.w = 0
                        encoder.setRenderPipelineState(meshPipeline)
                        encoder.setDepthStencilState(lineDepthState)
                        encoder.setVertexBuffer(toolMarkerBuffer, offset: 0, index: 0)
                        encoder.setVertexBytes(&marker, length: MemoryLayout<Uniforms>.stride, index: 1)
                        encoder.setFragmentBytes(&marker, length: MemoryLayout<Uniforms>.stride, index: 1)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: toolMarkerCount)
                    }
                }
            }
            if !displayingPreview, mode == .brimEars {
                // Ears belong on the bed. Screen-space filled circles covered
                // the model and looked like raised blobs when zoomed in.
                encoder.setRenderPipelineState(linePipeline)
                encoder.setDepthStencilState(lineDepthState)
                encoder.setCullMode(.none)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                for ear in selected.flatMap({ objectsByID[$0] })?.brimEars ?? [] {
                    let center = SIMD3<Float>(Float(ear.position.x), Float(ear.position.y), 0.05)
                    let color = SIMD4<Float>(0, 0.72, 0.24, 1)
                    var vertices: [LineVertex] = []
                    for step in 0..<32 {
                        let a = Float(step) / 32 * 2 * .pi, b = Float(step + 1) / 32 * 2 * .pi
                        let radius = Float(ear.radius)
                        vertices += [LineVertex(position: SIMD4(center, 1), color: color),
                            LineVertex(position: SIMD4(center + SIMD3(cos(a) * radius, sin(a) * radius, 0), 1), color: color),
                            LineVertex(position: SIMD4(center + SIMD3(cos(b) * radius, sin(b) * radius, 0), 1), color: color)]
                    }
                    encoder.setVertexBytes(&vertices, length: vertices.count * MemoryLayout<LineVertex>.stride, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
                }
            }
            encoder.endEncoding()
            if displayingPreview, displayedPreviewID != nil, previewBuffer != nil {
                reportWarningWhenPresented(command, id: pendingWarningFrame)
            }
            command.present(drawable)
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            StudioPinchDiagnostics.drew(seconds: CACurrentMediaTime() - started)
            #endif
            if displayingPreview, displayedPreviewID != nil {
                let token = residentCommandCompletion.begin(residentCommandOwner)
                command.addCompletedHandler { [weak self] buffer in
                    let succeeded = buffer.status == .completed
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let report = residentCommandCompletion.shouldReportFailure(token, current: residentCommandOwner, succeeded: succeeded)
                        guard report, streamSource == nil, !hasFatalError, !allocationFailed else { return }
                        previewFailureShown = true
                        host?.showFailure("The graphics processor could not draw this preview. Tap Retry to try this view again.")
                        host?.showPreviewStatus(updating: false, issue: "Try this view again.")
                        host?.previewRetry = { [weak self] in
                            guard let self, previewFailureShown, residentCommandOwner == token.owner else { return }
                            requestDraw()
                        }
                    }
                }
            }
            #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
            let committedAt = CACurrentMediaTime()
            let renderDiagnostics = previewRenderDiagnostics
            let diagnosticToken = renderDiagnostics.submit(.init(sourceGeneration: diagnosticPreviewSourceGeneration,
                layer: currentLayer, preview: displayingPreview, beadInstances: diagnosticBeadInstances,
                beadTrianglesPerInstance: beadIndexCount / 3, travelInstances: diagnosticTravelInstances,
                markerInstances: diagnosticMarkerInstances, drawableSeconds: drawableSeconds,
                encodeSeconds: max(0, committedAt - started - drawableSeconds)), at: committedAt)
            command.addCompletedHandler { buffer in
                renderDiagnostics.complete(diagnosticToken, result: .init(completed: buffer.status == .completed,
                    latencySeconds: CACurrentMediaTime() - committedAt, gpuStart: buffer.gpuStartTime, gpuEnd: buffer.gpuEndTime,
                    errorCode: (buffer.error as NSError?)?.code))
            }
            #endif
            command.commit()
            layoutHandles(box: box, mvp: matrices.mvp)
            layoutPlateLabels(mvp: matrices.mvp)
            if let host {
                CATransaction.begin(); CATransaction.setDisableActions(true)
                towerClearanceOutline.frame = host.bounds
                let outline = UIBezierPath()
                var hasOutline = false
                for tower in primeTowers where !displayingPreview &&
                    (selectedPrimeTower == tower.plate || towerDrag?.plate == tower.plate) {
                    let delta = towerDrag?.plate == tower.plate ? towerDrag!.delta : .zero
                    for polygon in tower.checkedClearanceWorldPolygons(delta: delta) {
                        let points = polygon.compactMap { project($0, mvp: matrices.mvp, size: host.bounds.size) }
                        guard points.count == polygon.count, let first = points.first else { continue }
                        outline.move(to: first)
                        for point in points.dropFirst() { outline.addLine(to: point) }
                        outline.close(); hasOutline = true
                    }
                }
                towerClearanceOutline.path = outline.cgPath
                towerClearanceOutline.isHidden = !hasOutline
                CATransaction.commit()
                for (tower, label) in zip(primeTowers, primeTowerLabels) {
                    let delta = towerDrag?.plate == tower.plate ? towerDrag!.delta : .zero
                    let point = project(tower.world(SIMD3(tower.size.x / 2, tower.size.y / 2, tower.size.z)) + SIMD3(delta.x, delta.y, 0),
                                        mvp: matrices.mvp, size: host.bounds.size)
                    // Only while the tower is selected or dragged: a permanent caption sat over the model.
                    let showing = selectedPrimeTower == tower.plate || towerDrag?.plate == tower.plate
                    if !displayingPreview, showing, let point, host.bounds.inset(by: chromeInsets).contains(point) {
                        label.center = CGPoint(x: point.x, y: point.y - label.bounds.height)
                        label.isHidden = false
                    } else { label.isHidden = true }
                }
            }
            // Tower estimates are laid out first so object names avoid their current frames.
            layoutObjectLabels(mvp: matrices.mvp)
            layoutMeasure(mvp: matrices.mvp)
        }

        /// Projects the Measure markers for this frame (they follow the camera).
        private func layoutMeasure(mvp: simd_float4x4) {
            guard let host else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            let measureMarkers: StudioMeasureMarkers
            switch mode {
            case .measure: measureMarkers = self.measureMarkers
            case .layerHeight:
                measureMarkers = StudioLayerHeightSession.markers(cursor: layerHeightCursor, object: selected.flatMap { objectsByID[$0] })
            case .cut: measureMarkers = cutSession?.markers ?? StudioMeasureMarkers()
            case .brimEars: measureMarkers = StudioMeasureMarkers() // Drawn with scene depth above.
            default: measureMarkers = StudioMeasureMarkers()
            }
            let size = host.bounds.size
            func screen(_ p: SIMD3<Double>) -> CGPoint? { project(SIMD3<Float>(p), mvp: mvp, size: size) }
            layoutCut(mode == .cut && !displayingPreview ? cutSession?.overlay : nil, screen: screen)
            // The plane's grabber, at its centre, while the plane itself is being set.
            if mode == .cut, !displayingPreview, editable, let cutSession, cutSession.objectID != nil, !cutSession.editingConnectors,
               let center = screen(cutSession.plane.center) {
                cutKnob.center = center
                cutKnob.isHidden = false
            } else {
                cutKnob.isHidden = true
            }
            let shown = !measureMarkers.isEmpty && !displayingPreview
            measureLayer.isHidden = !shown; measureSpanLayer.isHidden = !shown
            guard shown else { return }
            let path = UIBezierPath()
            for p in measureMarkers.points { if let c = screen(p) { path.append(UIBezierPath(ovalIn: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10))) } }
            for (a, b) in measureMarkers.segments {
                if let s = screen(a), let e = screen(b) { path.move(to: s); path.addLine(to: e) }
            }
            for circle in measureMarkers.circles {
                // Two axes in the circle's plane, then 48 steps around it.
                let n = simd_normalize(circle.normal)
                let helper = abs(n.z) < 0.9 ? SIMD3<Double>(0, 0, 1) : SIMD3<Double>(1, 0, 0)
                let u = simd_normalize(simd_cross(n, helper)), v = simd_cross(n, u)
                var first = true
                for step in 0...48 {
                    let angle = Double(step) / 48 * 2 * .pi
                    guard let p = screen(circle.center + circle.radius * (cos(angle) * u + sin(angle) * v)) else { first = true; continue }
                    if first { path.move(to: p); first = false } else { path.addLine(to: p) }
                }
            }
            measureLayer.path = path.cgPath
            let span = UIBezierPath()
            if let (a, b) = measureMarkers.span, let s = screen(a), let e = screen(b) { span.move(to: s); span.addLine(to: e) }
            measureSpanLayer.path = span.cgPath
        }


        /// Cut's face and connectors for this frame.
        private func layoutCut(_ overlay: StudioCutOverlay?, screen: (SIMD3<Double>) -> CGPoint?) {
            let overlay = overlay ?? StudioCutOverlay()
            cutFaceLayer.isHidden = overlay.face.isEmpty
            cutJointLayers.values.forEach { $0.isHidden = true }
            func polygon(_ points: [SIMD3<Double>], into path: UIBezierPath) {
                let projected = points.compactMap(screen)
                guard projected.count == points.count, let first = projected.first else { return }
                path.move(to: first)
                projected.dropFirst().forEach { path.addLine(to: $0) }
                path.close()
            }
            let face = UIBezierPath()
            overlay.face.forEach { polygon($0, into: face) }
            cutFaceLayer.path = face.cgPath
            var paths: [StudioCutOverlay.Mark: UIBezierPath] = [:]
            for joint in overlay.joints {
                let path = paths[joint.mark] ?? UIBezierPath()
                polygon(joint.outline, into: path)
                paths[joint.mark] = path
            }
            for (mark, path) in paths {
                cutJointLayers[mark]?.path = path.cgPath
                cutJointLayers[mark]?.isHidden = false
            }
        }

        private var eye: SIMD3<Float> { StudioViewportNavigation.eye(target: target, distance: distance, yaw: yaw, pitch: pitch) }

        /// Instances (objectID + "\u{1}" + instanceID) that are not wholly on any
        /// plate. Desktop keeps them tinted until fixed, selected or not.
        private func offPlateInstances(except live: (objectID: String, instanceID: String, matrix: simd_float4x4,
                                                     bounds: Bounds)?) -> Set<String> {
            guard !plates.isEmpty else { return [] }
            let liveKey = live.map { $0.objectID + "\u{1}" + $0.instanceID }
            var result = Set<String>()
            let rotationBoxes = liveRotationBoxes
            for (key, original) in instanceBounds where (key != liveKey || rotationBoxes[key] != nil) && original.valid {
                let bounds = rotationBoxes[key] ?? original
                if !StudioViewportPlacement.isOnAPlate(minimum: SIMD2(bounds.minimum.x, bounds.minimum.y),
                                                        maximum: SIMD2(bounds.maximum.x, bounds.maximum.y),
                                                        plates: plates.map { ($0.origin, $0.size) }) {
                    result.insert(key)
                }
            }
            return result
        }

        private func cameraMatrices(aspect: Float) -> (mvp: simd_float4x4, projection: simd_float4x4) {
            let eye = self.eye
            let (towardEye, right, up) = StudioViewportNavigation.orbitBasis(yaw: yaw, pitch: pitch)
            let forward = -towardEye
            let view = simd_float4x4(columns: (
                SIMD4(right.x, up.x, -forward.x, 0), SIMD4(right.y, up.y, -forward.y, 0),
                SIMD4(right.z, up.z, -forward.z, 0),
                SIMD4(-simd_dot(right, eye), -simd_dot(up, eye), simd_dot(forward, eye), 1)))
            let near = max(0.02, distance / 1000)
            let far = max(distance + sceneRadius * 8, 1000)
            let sy = 1 / tan(fieldOfView / 2), sx = sy / max(aspect, 0.05)
            let offset = displayingPreview
                ? StudioPreviewFraming.projectionOffset(size: host?.bounds.size ?? .zero, insets: previewOcclusion) : prepareProjectionOffset
            let projection = simd_float4x4(columns: (
                SIMD4(sx, 0, 0, 0), SIMD4(0, sy, 0, 0), SIMD4(offset.x, offset.y, far / (near - far), -1),
                SIMD4(0, 0, near * far / (near - far), 0)))
            return (projection * view, projection)
        }

        /// Called after the return to Prepare has supplied its meshes/plates.
        /// Manual views are restored even when an edit changed object IDs.
        /// Only an explicit Open/Import request may fit newly supplied geometry.
        private func restorePrepareCamera() {
            let saved = prepareCameraSnapshot
            prepareCameraSnapshot = nil
            cancelCameraTransition()
            guard let saved else {
                pendingSceneFit = false
                return
            }
            target = saved.target; yaw = saved.yaw; pitch = saved.pitch
            distance = saved.distance; sceneRadius = saved.sceneRadius
            prepareProjectionOffset = saved.projectionOffset
            resizeFitIncludesPlate = saved.fitIncludesPlate
            prepareFitObjectIDs = saved.fitObjectIDs
            prepareFitFirstInstanceOnly = saved.fitFirstInstanceOnly
            pendingSceneFit = false
            didFitScene = true
            hadGeometry = !meshOrder.isEmpty
            if let includePlate = saved.fitIncludesPlate, saved.objectIDs == Set(meshCache.values.map(\.objectID)) {
                fit(includePlate: includePlate, prepareObjectIDs: saved.fitObjectIDs, firstInstanceOnly: saved.fitFirstInstanceOnly)
            }
        }

        private func fit(includePlate: Bool = true, aspect requestedAspect: Float? = nil, viewportSize: CGSize? = nil,
                         prepareObjectIDs: Set<String>? = nil, firstInstanceOnly: Bool = false) {
            if displayingPreview, let bounds = previewPrintedBounds {
                let size = viewportSize ?? host?.bounds.size ?? CGSize(width: 800, height: 600)
                if let framing = StudioPreviewFraming.fit(bounds: bounds, size: size, insets: previewOcclusion,
                                                          fieldOfView: fieldOfView, aspect: requestedAspect,
                                                          yaw: yaw, pitch: pitch) {
                    resizeFitIncludesPlate = false
                    target = framing.target
                    sceneRadius = framing.radius
                    distance = framing.distance
                    return
                }
            }
            if !displayingPreview, !includePlate {
                var bounds = sceneBounds
                if let prepareObjectIDs {
                    bounds = Bounds()
                    for id in prepareObjectIDs {
                        let first = firstInstanceOnly ? selectedCopy(for: id).map { id + "\u{1}" + $0.id } : nil
                        if let object = first.flatMap({ instanceBounds[$0] }) ?? objectBounds[id] { bounds.include(object) }
                    }
                    if !bounds.valid { bounds = sceneBounds }
                }
                let size = viewportSize ?? host?.bounds.size ?? CGSize(width: 800, height: 600)
                if bounds.valid, let framing = StudioPrepareFraming.fit(minimum: bounds.minimum, maximum: bounds.maximum,
                    size: size, insets: chromeInsets, fieldOfView: fieldOfView, yaw: yaw, pitch: pitch, aspect: requestedAspect) {
                    resizeFitIncludesPlate = false
                    prepareFitObjectIDs = prepareObjectIDs
                    prepareFitFirstInstanceOnly = firstInstanceOnly
                    prepareProjectionOffset = framing.projectionOffset
                    target = framing.target; sceneRadius = framing.radius; distance = framing.distance
                    return
                }
            }
            resizeFitIncludesPlate = includePlate
            if !displayingPreview { prepareProjectionOffset = .zero; prepareFitObjectIDs = nil; prepareFitFirstInstanceOnly = false }
            // Plate framing and Preview's no-toolpath fallback retain their existing behavior.
            var bounds = displayingPreview ? Bounds() : sceneBounds
            if includePlate || !bounds.valid {
                let extent = platesBounds
                bounds.include(SIMD3(extent.minimum, 0))
                bounds.include(SIMD3(extent.maximum, 0))
            }
            target = (bounds.minimum + bounds.maximum) / 2
            sceneRadius = max(simd_length(bounds.maximum - bounds.minimum) / 2, 10)
            let size = host?.bounds.size ?? CGSize(width: 800, height: 600)
            let aspect = requestedAspect ?? max(Float(size.width / max(size.height, 1)), 0.25)
            let halfAngle = min(fieldOfView / 2, atan(tan(fieldOfView / 2) * aspect))
            // Model fit leaves room for the floating camera and layer controls.
            distance = sceneRadius / sin(halfAngle) * (includePlate ? 1.08 : 1.30)
        }

        fileprivate func apply(_ action: StudioCameraAction) {
            cancelCameraTransition()
            switch action {
            case .fit:
                if displayingPreview { fit(includePlate: false) }
                else if !fitSelection() { fit(includePlate: false) }
            case .fitAll: fit(includePlate: false)
            case .activePlate:
                guard let plate = plates.first(where: { $0.active }) ?? plates.first, let host,
                      let framing = StudioViewportNavigation.frame(minimum: SIMD3(plate.origin, 0), maximum: SIMD3(plate.origin + plate.size, 0),
                                                                   fieldOfView: fieldOfView,
                                                                   aspect: Float(host.bounds.width / max(host.bounds.height, 1)),
                                                                   padding: 1.08) else { fit(); break }
                resizeFitIncludesPlate = nil
                prepareProjectionOffset = .zero
                target = framing.target
                distance = zoomLimits.clamp(framing.distance, from: distance)
            case .top: yaw = -.pi / 2; pitch = .pi / 2; fit()
            case .underside: yaw = -.pi / 2; pitch = -.pi / 2; fit()
            case .front: yaw = -.pi / 2; pitch = 0.03; fit()
            case .isometric: yaw = -.pi / 3; pitch = .pi / 4; fit()
            case .zoomIn:
                resizeFitIncludesPlate = nil
                distance = zoomLimits.clamp(distance / 1.25, from: distance)
            case .zoomOut:
                resizeFitIncludesPlate = nil
                distance = zoomLimits.clamp(distance * 1.25, from: distance)
            case .toolFrame:
                pendingToolFrame = !frameSelectionForTool()
            }
            requestDraw()
        }

        /// Paint and Cut: frames the selected instance (the one
        /// painted or cut), filling the view; false until its bounds are known.
        /// Uses the Prepare model fit, which keeps the object inside the free
        /// area beside the tool's own panels (the chrome insets) and refits
        /// when those insets change, e.g. once the Cut card has its width.
        private func frameSelectionForTool() -> Bool {
            guard !displayingPreview, let selected, let host, host.bounds.width > 0, host.bounds.height > 0,
                  selectedBounds?.valid == true else { return false }
            cancelCameraTransition()
            fit(includePlate: false, prepareObjectIDs: [selected], firstInstanceOnly: true)
            requestDraw()
            return true
        }

        /// Frames the selected object (Prepare only); false when nothing is selected.
        private func fitSelection() -> Bool {
            guard !displayingPreview, let selected, selectedBounds?.valid == true else { return false }
            fit(includePlate: false, prepareObjectIDs: [selected], firstInstanceOnly: !isGroup)
            return true
        }

        /// Distance limits for the current scene and plates (see StudioZoomLimits).
        private var zoomLimits: StudioZoomLimits {
            let extent = platesBounds
            return StudioZoomLimits(sceneRadius: sceneRadius, plateRadius: simd_length(extent.maximum - extent.minimum) / 2)
        }

        private func orbit(by change: CGPoint) {
            cancelCameraTransition()
            resizeFitIncludesPlate = nil
            yaw = StudioViewportNavigation.orbitPitch(yaw, by: -Float(change.x) * 0.006)
            pitch = StudioViewportNavigation.orbitPitch(pitch, by: Float(change.y) * 0.005)
            markPreviewMotion("orbit")
            requestDraw()
        }

        /// A camera gesture step: keep the moving quality a little longer, then
        /// draw once more so the full-quality frame replaces the moving one.
        private func markPreviewMotion(_ trigger: String) {
            guard displayingPreview, streamSource != nil else { return }
            StudioPreviewMotionDiagnostics.motion(trigger)
            StudioPreviewMotionDiagnostics.note("input_" + trigger)
            previewMotionLastInput = CACurrentMediaTime()
            previewMotionUntil = previewMotionLastInput + StudioPreviewMotion.hold
            schedulePreviewSettle()
        }

        /// Draws the full-quality frame once the camera rests: `hold` after
        /// the last input, or, with fingers still down, `heldLimit` after it.
        private func schedulePreviewSettle() {
            previewMotionSettle?.cancel()
            previewMotionSettle = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(StudioPreviewMotion.hold * 1000) + 20))
                guard let self, !Task.isCancelled else { return }
                requestDraw()
                guard !heldCameraGestures.isEmpty else { return }
                let wait = previewMotionLastInput + StudioPreviewMotion.heldLimit - CACurrentMediaTime()
                if wait > 0 { try? await Task.sleep(for: .milliseconds(Int(wait * 1000) + 20)) }
                guard !Task.isCancelled else { return }
                requestDraw()
            }
        }

        /// Tracks a camera gesture's fingers (see `heldCameraGestures`).
        private func trackCameraGesture(_ recognizer: UIGestureRecognizer) {
            let id = ObjectIdentifier(recognizer)
            switch recognizer.state {
            case .began, .changed: heldCameraGestures.insert(id)
            default:
                guard heldCameraGestures.remove(id) != nil, heldCameraGestures.isEmpty, displayingPreview else { return }
                // Lifted while moving: the full-quality frame follows `hold` after the lift.
                let now = CACurrentMediaTime()
                guard now < previewMotionLastInput + StudioPreviewMotion.heldLimit else { return }
                previewMotionUntil = now + StudioPreviewMotion.hold
                schedulePreviewSettle()
            }
        }

        @objc private func panCamera(_ recognizer: UIPanGestureRecognizer) {
            trackCameraGesture(recognizer)
            guard let host, !hasFatalError, !allocationFailed else { return }
            let change = recognizer.translation(in: host)
            recognizer.setTranslation(.zero, in: host)
            let fingersPaint = mode == .paint && paintWithFingers && !displayingPreview
            // A second finger on the canvas ends a finger stroke: it is a view gesture.
            if fingersPaint, recognizer.state == .began, recognizer.numberOfTouches >= 2 { cancelFingerStroke() }
            if recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed { restorePainter() }
            guard recognizer.state == .changed else { return }
            // While fingers paint: two fingers turn the view (spec painting §2.4),
            // three move it; the pinch still zooms with them.
            if fingersPaint && recognizer.numberOfTouches == 2 {
                orbit(by: change)
                return
            }
            // Touch: one finger orbits, two fingers move the view (pinch zooms
            // at the same time). Pointer: Shift/Option/secondary-button drag moves it.
            if navigation == .pan || recognizer.numberOfTouches >= 2 || recognizer.modifierFlags.contains(.shift) ||
                recognizer.modifierFlags.contains(.alternate) || recognizer.buttonMask.contains(.secondary) {
                panTarget(by: change, in: host)
            } else {
                orbit(by: change)
            }
        }

        /// Pinch zooms toward the fingers or the pointer. Finger pinches are 1:1
        /// after a small dead zone; trackpad pinches are damped, capped per event
        /// and smoothed (StudioPinchTuning). Once a pinch has left its dead zone
        /// it owns the gesture: trackpad scroll is ignored until both end.
        @objc private func pinchCamera(_ recognizer: UIPinchGestureRecognizer) {
            trackCameraGesture(recognizer)
            guard let host, !hasFatalError, !allocationFailed else { return }
            switch recognizer.state {
            case .began:
                let started = CACurrentMediaTime()
                cancelCameraTransition()
                // A pinch is never paint: drop a finger stroke still held back.
                if mode == .paint && painterIsFinger { cancelFingerStroke() }
                let source: StudioPinchSource = pinchFromTrackpad || recognizer.numberOfTouches == 0 ? .indirect : .direct
                pinchFilter = StudioPinchZoomFilter(source: source)
                pinchArbiter.pinchBegan()
                // Zoom to cursor: the point under the pointer (or finger centre)
                // is chosen once and held under it for the whole gesture.
                pinchAnchor = cursorAnchor(at: recognizer.location(in: host))
                StudioPinchDiagnostics.began(preview: displayingPreview, started: started)
                fallthrough
            case .changed:
                guard var filter = pinchFilter, recognizer.scale.isFinite, recognizer.scale > 0 else { return }
                let wasEngaged = filter.engaged
                let factor = filter.distanceFactor(forCumulativeScale: Double(recognizer.scale))
                pinchFilter = filter
                if filter.engaged && !wasEngaged { pinchArbiter.pinchEngaged() }
                if factor != 1 {
                    StudioPinchDiagnostics.zoomed(scale: Double(recognizer.scale))
                    if let anchor = pinchAnchor { zoom(by: factor, about: anchor) }
                    else { zoom(by: factor, toward: recognizer.location(in: host)) }
                }
            default:
                StudioPinchDiagnostics.ended()
                pinchFilter = nil
                pinchAnchor = nil
                pinchFromTrackpad = false
                pinchArbiter.pinchEnded()
                restorePainter()
            }
        }

        /// Trackpad two-finger swipe: move the view; with Option, orbit. Ignored
        /// while a trackpad pinch that has started zooming is in progress.
        @objc private func swipeCamera(_ recognizer: UIPanGestureRecognizer) {
            trackCameraGesture(recognizer)
            guard let host, !hasFatalError, !allocationFailed else { return }
            switch recognizer.state {
            case .began:
                pinchArbiter.scrollBegan()
                return
            case .changed:
                break
            default:
                pinchArbiter.scrollEnded()
                return
            }
            let change = recognizer.translation(in: host)
            recognizer.setTranslation(.zero, in: host)
            guard pinchArbiter.allowsScroll else { return }
            if recognizer.modifierFlags.contains(.alternate) {
                orbit(by: change)
            } else {
                panTarget(by: change, in: host)
            }
        }

        /// A mouse wheel: zoom toward the pointer (Shift scrolls move the view),
        /// like the desktop's scroll wheel.
        @objc private func scrollCamera(_ recognizer: UIPanGestureRecognizer) {
            guard let host, !hasFatalError, !allocationFailed else { return }
            guard recognizer.state == .changed else {
                if recognizer.state != .began { wheelAnchor = nil }
                return
            }
            let change = recognizer.translation(in: host)
            recognizer.setTranslation(.zero, in: host)
            if recognizer.modifierFlags.contains(.shift) { panTarget(by: change, in: host); return }
            let step = max(-120, min(120, Float(change.y)))
            guard step != 0 else { return }
            // Same anchoring as a pinch; the picked point is reused while the pointer stays put.
            let location = recognizer.location(in: host)
            if wheelAnchor == nil || hypot(location.x - wheelAnchor!.location.x, location.y - wheelAnchor!.location.y) > 2 {
                wheelAnchor = cursorAnchor(at: location).map { (location, $0) }
            }
            if let anchor = wheelAnchor?.point { zoom(by: exp(-step * 0.004), about: anchor) }
        }

        private func panTarget(by change: CGPoint, in host: UIView) {
            cancelCameraTransition()
            resizeFitIncludesPlate = nil
            let (_, right, up) = StudioViewportNavigation.orbitBasis(yaw: yaw, pitch: pitch)
            let scale = 2 * distance * tan(fieldOfView / 2) / max(Float(host.bounds.height), 1)
            target += (-Float(change.x) * right + Float(change.y) * up) * scale
            markPreviewMotion("pan")
            requestDraw()
        }

        /// The world point to keep under `location` while zooming: the part
        /// surface under it (in Preview, where the printed bounds begin),
        /// else the plate plane, else a point on its ray.
        private func cursorAnchor(at location: CGPoint) -> SIMD3<Float>? {
            guard let ray = ray(at: location) else { return nil }
            // Preview zooms toward the toolpath under the fingers, as Prepare does
            // toward the model; the printed box is only the fallback.
            let hit = displayingPreview
                ? streamPresentation?.renderer.surfaceDistance(origin: ray.origin, direction: ray.direction)
                    .map { ray.origin + $0 * simd_normalize(ray.direction) }
                    ?? previewPrintedBounds.flatMap { StudioViewportNavigation.boxEntry(eye: ray.origin, ray: ray.direction, minimum: $0.minimum, maximum: $0.maximum) }
                : pick(at: location)?.point
            return StudioViewportNavigation.cursorAnchor(eye: ray.origin, ray: ray.direction, surfaceHit: hit, distance: distance)
        }

        private func zoom(by factor: Float, toward location: CGPoint) {
            guard let anchor = cursorAnchor(at: location) else { return }
            zoom(by: factor, about: anchor)
        }

        /// Scales the camera about `anchor`, which keeps its spot on screen.
        private func zoom(by factor: Float, about anchor: SIMD3<Float>) {
            guard factor.isFinite, factor > 0 else { return }
            cancelCameraTransition()
            resizeFitIncludesPlate = nil
            let newDistance = zoomLimits.clamp(distance * factor, from: distance)
            let applied = newDistance / distance
            guard applied.isFinite, applied > 0, abs(applied - 1) > 0.000_001 else { return }
            let next = StudioViewportNavigation.zoomed(target: target, distance: distance, about: anchor, factor: applied)
            target = next.target
            distance = next.distance
            markPreviewMotion("zoom")
            requestDraw()
        }

        /// Double-tap an object to frame it (the orbit target moves to it);
        /// double-tap empty space to fit the scene as before. Both animate.
        @objc private func fitDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let host, !hasFatalError, !allocationFailed else { return }
            let point = recognizer.location(in: host)
            if !displayingPreview, knobHit(point) == nil, let hit = pick(at: point),
               let bounds = instanceBounds[hit.objectID + "\u{1}" + hit.instanceID] ?? objectBounds[hit.objectID], bounds.valid,
               let framing = StudioViewportNavigation.frame(minimum: bounds.minimum, maximum: bounds.maximum, fieldOfView: fieldOfView,
                                                            aspect: Float(host.bounds.width / max(host.bounds.height, 1))) {
                resizeFitIncludesPlate = nil
                animateCamera(to: framing.target, distance: zoomLimits.clamp(framing.distance, from: distance))
                return
            }
            cancelCameraTransition()
            let startTarget = target, startDistance = distance
            fit(includePlate: false)
            let endTarget = target, endDistance = distance
            target = startTarget
            distance = startDistance
            animateCamera(to: endTarget, distance: endDistance)
        }

        /// Eases the orbit target and distance to new values (instant with Reduce Motion).
        private func animateCamera(to newTarget: SIMD3<Float>, distance newDistance: Float) {
            cancelCameraTransition()
            guard newDistance.isFinite, newDistance > 0, newTarget.x.isFinite, newTarget.y.isFinite, newTarget.z.isFinite else { return }
            guard !UIAccessibility.isReduceMotionEnabled else {
                target = newTarget
                distance = newDistance
                requestDraw()
                return
            }
            cameraTransition = StudioCameraTransition(fromTarget: target, toTarget: newTarget, fromDistance: distance, toDistance: newDistance)
            cameraTransitionStart = CACurrentMediaTime()
            let link = CADisplayLink(target: self, selector: #selector(stepCameraTransition(_:)))
            link.add(to: .main, forMode: .common)
            cameraLink = link
        }

        @objc private func stepCameraTransition(_ link: CADisplayLink) {
            guard let transition = cameraTransition, !hasFatalError, !allocationFailed else { cancelCameraTransition(); return }
            let state = transition.state(at: CACurrentMediaTime() - cameraTransitionStart)
            target = state.target
            distance = state.distance
            // Eased framing moves like a gesture: fast frames, full quality at rest.
            markPreviewMotion("transition")
            requestDraw()
            if state.finished { cancelCameraTransition() }
        }

        private func cancelCameraTransition() {
            // Moving the view yourself (or another camera command) drops a waiting tool framing.
            pendingToolFrame = false
            cameraLink?.invalidate()
            cameraLink = nil
            cameraTransition = nil
        }
        @objc private func tapObject(_ recognizer: UITapGestureRecognizer) {
            guard let host, host.bounds.width > 0, host.bounds.height > 0 else { return }
            host.becomeFirstResponder()
            guard !displayingPreview else { return }
            let point = recognizer.location(in: host)
            if knobHit(point) != nil { return }
            if editable, mode == .select, !multiSelectMode, let tower = pickPrimeTower(at: point) {
                selectPrimeTower(tower.plate); selectedPrimeTower = tower.plate; requestDraw(); return
            }
            if mode == .measure {
                // Any part of any model: the engine picks on the full mesh.
                if let (origin, direction) = ray(at: point) { measureRayHandler(SIMD3<Double>(origin), SIMD3<Double>(direction)) }
                return
            }
            let hit = pick(at: point)
            // Text waiting for its place goes where the finger touched a solid part.
            if let placeText = placeTextHandler {
                if let solid = pick(at: point, solidOnly: true) {
                    placeText(solid.objectID, SIMD3<Double>(solid.point), SIMD3<Double>(solid.normal))
                }
                return
            }
            if mode == .paint {
                if let (origin, direction) = ray(at: point) {
                    paintSession?.stroke(origin: SIMD3<Double>(origin), direction: SIMD3<Double>(direction), camera: SIMD3<Double>(eye), starts: true)
                }
                return
            }
            // Brim ears: a tap on the plate adds an ear, or removes the one under it.
            if mode == .brimEars {
                if let ground = planePoint(at: point, z: 0) { brimTapHandler?(SIMD2<Double>(Double(ground.x), Double(ground.y))) }
                return
            }
            // Cut while editing connectors: a tap on the cut face places one,
            // a tap on a connector selects it; other objects stay as they are.
            if mode == .cut, let cutSession, cutSession.editingConnectors {
                if let (origin, direction) = ray(at: point),
                   cutSession.tap(origin: SIMD3<Double>(origin), direction: SIMD3<Double>(direction), slop: fingerSlop) {
                    requestDraw()
                }
                return
            }
            // Cut › Face: a tap on the object lays the plane on that face.
            if mode == .cut, let cutSession, cutSession.pickingFace, editable {
                if let hit, !hit.isDisplayProxy, isSelected(hit.objectID, hit.instanceID),
                   cutSession.pickFace(point: SIMD3<Double>(hit.point), normal: SIMD3<Double>(hit.normal)) {
                    requestDraw()
                }
                return
            }
            // Cut while choosing sides: a tap on a piece moves it to the other side.
            if mode == .cut, let cutSession, cutSession.currentPieces?.assignable == true, editable, let (origin, direction) = ray(at: point) {
                let surface = hit.flatMap { !$0.isDisplayProxy && isSelected($0.objectID, $0.instanceID) ? SIMD3<Double>($0.point) : nil }
                if cutSession.tapPiece(origin: SIMD3<Double>(origin), direction: SIMD3<Double>(direction), surface: surface) {
                    requestDraw()
                    return
                }
            }
            if mode == .layerHeight || mode == .cut {
                // Another object switches the tool to it; empty space keeps the tool.
                if let hit, !isSelected(hit.objectID, hit.instanceID) { select(hit.objectID, instanceID: hit.instanceID) }
                return
            }
            if mode == .layOnFace {
                // A tap on the selected part lays it on that face; on another part
                // selects it; on empty space does nothing (Done or Esc leaves).
                guard let hit else { return }
                guard isSelected(hit.objectID, hit.instanceID), editable, !busy else { select(hit.objectID, instanceID: hit.instanceID); return }
                guard !hit.isDisplayProxy else { return }
                let pick = StudioFacePick(objectID: hit.objectID, instanceID: hit.instanceID,
                                          point: SIMD3<Double>(hit.point), normal: SIMD3<Double>(hit.normal))
                highlightPlane = StudioLayOnFacePick.plane(for: pick, in: facePlanes)
                requestDraw()
                layOnFaceHandler(pick)
                return
            }
            let adding = !recognizer.modifierFlags.intersection([.shift, .command]).isEmpty
            if mode == .select && (multiSelectMode || adding) {
                // Add or remove; empty space keeps the selection.
                if let hit { toggleHandler(hit.objectID) }
                return
            }
            var picked = hit
            if !isGroup, let part = focusedVolume, let selected, let through = pick(at: point, objectID: selected, instanceID: selectedInstanceID, volumeID: part) {
                picked = through
            }
            if let picked { select(picked.objectID, instanceID: picked.instanceID) }
            else { selectObjectHandler(""); selected = nil; selectedInstanceID = nil }
            if let picked { partPickHandler(picked.objectID, picked.volumeID) }
            // A tap on a plate's bed (or an object on it) makes that plate current.
            guard plates.count > 1 else { return }
            let ground = hit.map { SIMD2($0.point.x, $0.point.y) } ?? planePoint(at: point, z: 0).map { SIMD2($0.x, $0.y) }
            if let ground, let index = plateIndex(at: ground), plates.first(where: { $0.index == index })?.active != true {
                selectPlate(index)
            }
        }

        // MARK: Picking

        private func pickPrimeTower(at point: CGPoint) -> StudioPreparePrimeTower? {
            // No tower: skip the full mesh ray cast (it ran several times per touch).
            guard !primeTowers.isEmpty, let (origin, direction) = ray(at: point) else { return nil }
            // Only a tower the ray actually hits needs the object occlusion test.
            let hits = primeTowers.compactMap { tower in tower.rayDistance(origin: origin, direction: direction).map { (tower, $0) } }
            guard !hits.isEmpty else { return nil }
            let objectDistance = pick(at: point).map { simd_length($0.point - origin) } ?? .infinity
            return hits.compactMap { tower, distance -> (StudioPreparePrimeTower, Float)? in
                distance < objectDistance ? (tower, distance) : nil
            }.min(by: { $0.1 < $1.1 })?.0
        }

        private func towerDragStarts(_ pan: UIPanGestureRecognizer?) -> Bool {
            guard editable, !busy, !displayingPreview, mode == .select, !multiSelectMode,
                  let host, let pan, pan.numberOfTouches <= 1, pan.allowedScrollTypesMask.isEmpty,
                  !pan.modifierFlags.contains(.shift), !pan.modifierFlags.contains(.alternate), !pan.buttonMask.contains(.secondary) else { return false }
            let point = pan.location(in: host), delta = pan.translation(in: host)
            guard let tower = pickPrimeTower(at: CGPoint(x: point.x - delta.x, y: point.y - delta.y)) else { return false }
            return plates.first(where: { $0.index == tower.plate })?.locked != true
        }

        @objc private func dragPrimeTower(_ pan: UIPanGestureRecognizer) {
            guard let host else { return }
            let point = pan.location(in: host)
            if pan.state == .began {
                let shift = pan.translation(in: host), start = CGPoint(x: point.x - shift.x, y: point.y - shift.y)
                guard let tower = pickPrimeTower(at: start), let grab = planePoint(at: start, z: 0) else { return }
                towerDrag = (tower.plate, grab, .zero); selectedPrimeTower = tower.plate; selectPrimeTower(tower.plate)
                cancelCameraTransition()
            }
            guard var drag = towerDrag else { return }
            if pan.state == .began || pan.state == .changed || pan.state == .ended {
                if let point = planePoint(at: point, z: 0) { drag.delta = SIMD2(point.x - drag.grab.x, point.y - drag.grab.y) }
                towerDrag = drag; requestDraw()
            }
            if pan.state == .ended {
                guard let tower = primeTowers.first(where: { $0.plate == drag.plate }), simd_length(drag.delta) > 0.05 else { towerDrag = nil; requestDraw(); return }
                let at = SIMD2(Double(tower.position.x + drag.delta.x), Double(tower.position.y + drag.delta.y))
                let move = movePrimeTower
                Task { @MainActor [weak self] in
                    _ = await move(drag.plate, at)
                    self?.towerDrag = nil; self?.requestDraw()
                }
            } else if pan.state == .cancelled || pan.state == .failed { towerDrag = nil; requestDraw() }
        }

        private func ray(at point: CGPoint) -> (origin: SIMD3<Float>, direction: SIMD3<Float>)? {
            guard let host, host.bounds.width > 0, host.bounds.height > 0 else { return nil }
            let x = 2 * Float(point.x / host.bounds.width) - 1
            let y = 1 - 2 * Float(point.y / host.bounds.height)
            let inverse = simd_inverse(cameraMatrices(aspect: Float(host.bounds.width / host.bounds.height)).mvp)
            let a = inverse * SIMD4<Float>(x, y, 0, 1), b = inverse * SIMD4<Float>(x, y, 1, 1)
            guard abs(a.w) > 0.000001, abs(b.w) > 0.000001 else { return nil }
            let origin = SIMD3(a.x, a.y, a.z) / a.w
            let end = SIMD3(b.x, b.y, b.z) / b.w
            guard allFinite(origin), allFinite(end), simd_length_squared(end - origin) > 0 else { return nil }
            return (origin, simd_normalize(end - origin))
        }

        /// The nearest object surface under a screen point.
        /// `solidOnly`: skip see-through parts (modifiers, holes, blockers),
        /// as painting does.
        /// The nearest surface under `point`; `objectID`/`volumeID` look through
        /// everything else to that object or part.
        /// Meshes in order, each chunk-culled and on all cores when big
        /// (nearestTriangle): the same hit as a serial scan of every triangle.
        private func pick(at point: CGPoint, solidOnly: Bool = false, objectID: String? = nil, instanceID: String? = nil, volumeID: String? = nil)
            -> (objectID: String, instanceID: String, point: SIMD3<Float>, normal: SIMD3<Float>, volumeID: String, volumeType: Int, isDisplayProxy: Bool)? {
            guard let (origin, direction) = ray(at: point) else { return nil }
            var closest = Float.infinity
            var hit: CachedMesh?
            var normal = SIMD3<Float>(0, 0, 1)
            for key in meshOrder {
                guard let mesh = meshCache[key], !solidOnly || mesh.volumeType == 0,
                      objectID == nil || mesh.objectID == objectID, instanceID == nil || mesh.instanceID == instanceID, volumeID == nil || mesh.volumeID == volumeID,
                      mesh.bounds.intersects(origin: origin, direction: direction, maximum: closest),
                      let nearest = nearestTriangle(mesh.vertices, chunks: mesh.chunks, origin: origin, direction: direction, limit: closest) else { continue }
                let v = mesh.vertices, offset = nearest.offset
                let p0 = SIMD3(v[offset], v[offset + 1], v[offset + 2])
                let p1 = SIMD3(v[offset + 6], v[offset + 7], v[offset + 8])
                let p2 = SIMD3(v[offset + 12], v[offset + 13], v[offset + 14])
                closest = nearest.distance
                hit = mesh
                normal = simd_cross(p1 - p0, p2 - p0)
            }
            guard let hit else { return nil }
            // The triangle's side that faces the camera (mesh winding is not trusted).
            if simd_length_squared(normal) > 0 { normal = simd_normalize(normal) }
            if simd_dot(normal, direction) > 0 { normal = -normal }
            return (hit.objectID, hit.instanceID, origin + direction * closest, normal, hit.volumeID, hit.volumeType, hit.isDisplayProxy)
        }

        /// Where a screen point's ray meets the horizontal plane at `z`.
        private func planePoint(at point: CGPoint, z: Float) -> SIMD3<Float>? {
            guard let (origin, direction) = ray(at: point), abs(direction.z) > 0.0001 else { return nil }
            let t = (z - origin.z) / direction.z
            guard t > 0, t.isFinite else { return nil }
            return origin + direction * t
        }

        private func project(_ point: SIMD3<Float>, mvp: simd_float4x4, size: CGSize) -> CGPoint? {
            let clip = mvp * SIMD4(point, 1)
            guard clip.w > 0.0001 else { return nil }
            let ndc = SIMD2(clip.x, clip.y) / clip.w
            return CGPoint(x: CGFloat(ndc.x * 0.5 + 0.5) * size.width, y: CGFloat(0.5 - ndc.y * 0.5) * size.height)
        }

        // MARK: Rectangle selection

        /// A one-finger touch or pointer drag (no modifier) from empty space,
        /// in Select multiple on the Prepare canvas.
        /// How far (mm, near the view's centre) a fingertip may miss a connector.
        private var fingerSlop: Double {
            guard let host else { return 0 }
            return Double(2 * distance * tan(fieldOfView / 2) / max(Float(host.bounds.height), 1) * 16)
        }

        /// The connector under a one-finger drag's start, while editing them in Cut.
        private func cutJoint(under pan: UIPanGestureRecognizer?) -> Int? {
            guard let pan, let host, mode == .cut, let cutSession, cutSession.editingConnectors, !displayingPreview,
                  pan.numberOfTouches <= 1, !pan.modifierFlags.contains(.shift), !pan.modifierFlags.contains(.alternate),
                  !pan.buttonMask.contains(.secondary) else { return nil }
            let start = CGPoint(x: pan.location(in: host).x - pan.translation(in: host).x,
                                y: pan.location(in: host).y - pan.translation(in: host).y)
            guard let (origin, direction) = ray(at: start) else { return nil }
            return cutSession.jointIndex(origin: SIMD3<Double>(origin), direction: SIMD3<Double>(direction), slop: fingerSlop)
        }

        /// A Cut drag: on a connector while editing them, or on the plane's knob.
        private func cutDragStarts(_ pan: UIPanGestureRecognizer?) -> Bool {
            guard let pan, let host else { return false }
            // Cut by line: the next one-finger drag anywhere draws the line.
            if mode == .cut, cutSession?.drawingLine == true, pan.numberOfTouches <= 1 { return true }
            if cutJoint(under: pan) != nil { return true }
            let start = CGPoint(x: pan.location(in: host).x - pan.translation(in: host).x,
                                y: pan.location(in: host).y - pan.translation(in: host).y)
            return mode == .cut && !cutKnob.isHidden && pan.numberOfTouches <= 1 && cutKnob.frame.insetBy(dx: -12, dy: -12).contains(start)
        }

        /// Desktop's Move connector (it follows the finger over the cut plane),
        /// or the plane's grabber (the plane slides along its normal).
        @objc private func dragCutJoint(_ recognizer: UIPanGestureRecognizer) {
            guard let host, let cutSession else { return }
            let point = recognizer.location(in: host)
            if cutSession.drawingLine || cutLineStart != nil {
                drawCutLine(recognizer, session: cutSession)
                return
            }
            switch recognizer.state {
            case .began:
                if let index = cutJoint(under: recognizer) {
                    draggedJoint = index
                    cutSession.select(index)
                } else {
                    // Pixels per millimetre along the normal, measured on screen at the plane's centre.
                    let plane = cutSession.plane
                    let mvp = cameraMatrices(aspect: Float(host.bounds.width / max(host.bounds.height, 1))).mvp
                    guard let a = project(SIMD3<Float>(plane.center), mvp: mvp, size: host.bounds.size),
                          let b = project(SIMD3<Float>(plane.center + plane.normal), mvp: mvp, size: host.bounds.size),
                          hypot(b.x - a.x, b.y - a.y) > 0.05 else {
                        recognizer.isEnabled = false; recognizer.isEnabled = true; return
                    }
                    planeDrag = (plane.center, plane.normal, CGVector(dx: b.x - a.x, dy: b.y - a.y))
                    cutKnob.isActive = true
                }
                UISelectionFeedbackGenerator().selectionChanged()
                fallthrough
            case .changed:
                if let drag = planeDrag {
                    let moved = recognizer.translation(in: host), per = drag.perMillimetre
                    let millimetres = Double((moved.x * per.dx + moved.y * per.dy) / (per.dx * per.dx + per.dy * per.dy))
                    cutSession.center = drag.center + drag.normal * millimetres
                    let range = cutSession.offsetRange
                    cutSession.offset = min(max(cutSession.offset, range.lowerBound), range.upperBound)
                } else if let index = draggedJoint, let (origin, direction) = ray(at: point) {
                    cutSession.move(index, origin: SIMD3<Double>(origin), direction: SIMD3<Double>(direction))
                }
                requestDraw()
            default:
                draggedJoint = nil
                planeDrag = nil
                cutKnob.isActive = false
            }
        }

        /// Desktop's cut by line: a dashed line follows the finger; letting go
        /// turns the plane to hold it and the view direction.
        private func drawCutLine(_ recognizer: UIPanGestureRecognizer, session: StudioCutSession) {
            guard let host else { return }
            let point = recognizer.location(in: host)
            switch recognizer.state {
            case .began:
                let moved = recognizer.translation(in: host)
                cutLineStart = CGPoint(x: point.x - moved.x, y: point.y - moved.y)
                cutLineLayer.isHidden = false
                fallthrough
            case .changed:
                guard let start = cutLineStart else { return }
                let path = UIBezierPath()
                path.move(to: start); path.addLine(to: point)
                CATransaction.begin(); CATransaction.setDisableActions(true)
                cutLineLayer.path = path.cgPath
                CATransaction.commit()
            case .ended:
                defer { cutLineStart = nil; cutLineLayer.isHidden = true }
                guard let start = cutLineStart, hypot(point.x - start.x, point.y - start.y) > 20,
                      let a = ray(at: start), let b = ray(at: point) else { session.drawingLine = false; return }
                if session.cut(byLineFrom: (SIMD3<Double>(a.0), SIMD3<Double>(a.1)), to: (SIMD3<Double>(b.0), SIMD3<Double>(b.1))) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                requestDraw()
            default:
                cutLineStart = nil
                cutLineLayer.isHidden = true
                session.drawingLine = false
            }
        }

        private func boxSelectStarts(_ pan: UIPanGestureRecognizer?) -> Bool {
            guard let pan, let host, multiSelectMode, editable, !displayingPreview, mode == .select, pan.numberOfTouches <= 1,
                  !pan.modifierFlags.contains(.shift), !pan.modifierFlags.contains(.alternate), !pan.buttonMask.contains(.secondary) else { return false }
            let start = CGPoint(x: pan.location(in: host).x - pan.translation(in: host).x,
                                y: pan.location(in: host).y - pan.translation(in: host).y)
            return pick(at: start) == nil && knobHit(start) == nil
        }

        @objc private func boxSelect(_ recognizer: UIPanGestureRecognizer) {
            guard let host else { return }
            let point = recognizer.location(in: host), moved = recognizer.translation(in: host)
            let start = CGPoint(x: point.x - moved.x, y: point.y - moved.y)
            let rect = CGRect(x: min(start.x, point.x), y: min(start.y, point.y), width: abs(moved.x), height: abs(moved.y))
            switch recognizer.state {
            case .began, .changed:
                CATransaction.begin(); CATransaction.setDisableActions(true)
                boxLayer.path = UIBezierPath(rect: rect).cgPath
                boxLayer.isHidden = false
                CATransaction.commit()
            case .ended:
                boxLayer.isHidden = true
                let mvp = cameraMatrices(aspect: Float(host.bounds.width / max(host.bounds.height, 1))).mvp
                var screens: [(id: String, rect: CGRect)] = []
                for (key, bounds) in instanceBounds where bounds.valid {
                    guard let id = key.split(separator: "\u{1}").first.map(String.init) else { continue }
                    let points = bounds.corners(padding: 0).compactMap { project($0, mvp: mvp, size: host.bounds.size) }
                    guard points.count == 8 else { continue }
                    let xs = points.map(\.x), ys = points.map(\.y)
                    screens.append((id, CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)))
                }
                let picked = StudioBoxSelection.objects(in: rect, screens: screens)
                if !picked.isEmpty { UISelectionFeedbackGenerator().selectionChanged(); boxSelectHandler(picked) }
            default:
                boxLayer.isHidden = true
            }
        }

        // MARK: Direct manipulation

        private func rotationAxisHit(_ point: CGPoint) -> Int? {
            guard let host, StudioPreviewFraming.freeRect(size: host.bounds.size, insets: chromeInsets).contains(point) else { return nil }
            for axis in 0..<3 where !rotationKnobs[axis].isHidden && rotationKnobs[axis].frame.contains(point) { return axis }
            var closest: (axis: Int, distance: CGFloat)?
            for axis in 0..<3 where !rotationRings[axis].isHidden {
                let path = rotationPaths[axis]
                for index in 1..<path.count {
                    let a = path[index - 1], b = path[index]
                    let dx = b.x - a.x, dy = b.y - a.y, length = dx * dx + dy * dy
                    let t = length > 0 ? min(1, max(0, ((point.x - a.x) * dx + (point.y - a.y) * dy) / length)) : 0
                    let distance = hypot(point.x - a.x - t * dx, point.y - a.y - t * dy)
                    if distance <= 12, closest == nil || distance < closest!.distance { closest = (axis, distance) }
                }
            }
            return closest?.axis
        }

        private func knobHit(_ point: CGPoint) -> DragKind? {
            if rotationAxisHit(point) != nil { return .rotate }
            if !scaleKnob.isHidden, scaleKnob.frame.contains(point) { return .scale }
            if !rotateKnob.isHidden, rotateKnob.frame.contains(point) { return .rotate }
            return nil
        }

        /// What a one-finger drag starting at `point` would edit, if anything.
        private func manipulationTarget(at point: CGPoint) -> Target? {
            guard editable, !busy, pendingCommit == nil, mode != .layOnFace, mode != .measure, mode != .layerHeight,
                  mode != .cut, mode != .paint else { return nil }
            if let kind = knobHit(point), let selected, let instance = selectedCopy(for: selected) {
                return Target(kind: kind, objectID: selected, instanceID: instance.id, point: .zero, rotationAxis: rotationAxisHit(point) ?? 2)
            }
            // Desktop's part selection: the picked part moves on its own, even
            // inside a solid part; so does a modifier, hole, blocker or enforcer
            // touched on the selected object (it becomes the picked part).
            if !isGroup, let part = focusedVolume, let selected, let through = pick(at: point, objectID: selected, instanceID: selectedInstanceID, volumeID: part) {
                return Target(kind: .move, objectID: selected, instanceID: through.instanceID, point: through.point, volumeID: part)
            }
            let hit = pick(at: point)
            if let hit, isSelected(hit.objectID, hit.instanceID) || pointerDrag {
                let part = !isGroup && isSelected(hit.objectID, hit.instanceID) && hit.volumeType != 0 ? hit.volumeID : nil
                return Target(kind: .move, objectID: hit.objectID, instanceID: hit.instanceID, point: hit.point, volumeID: part,
                              touchedVolume: hit.volumeID)
            }
            // Small, thin or hollow objects are hard to hit exactly with a
            // finger: anywhere inside the selection's outline grabs it. A big
            // outline (zoomed in, after Fit) needs a hit on the part, so a
            // drag beside it still orbits.
            guard hit == nil, let selected, let rect = selectionScreenRect,
                  rect.width < StudioViewport.boxGrabLimit, rect.height < StudioViewport.boxGrabLimit,
                  rect.insetBy(dx: -6, dy: -6).contains(point),
                  let instance = selectedCopy(for: selected),
                  let bounds = instanceBounds[selected + "\u{1}" + instance.id], bounds.valid,
                  let grab = planePoint(at: point, z: (bounds.minimum.z + bounds.maximum.z) / 2) else { return nil }
            return Target(kind: .move, objectID: selected, instanceID: instance.id, point: grab)
        }

        /// The part being dragged on its own, live or awaiting the engine.
        private var livePart: String? {
            if let m = manipulation { return m.volumeID }
            return pendingCommit?.volumeID
        }

        /// The model matrix of the instance being edited, live or awaiting the engine.
        private func liveTransform() -> (objectID: String, instanceID: String, matrix: simd_float4x4, bounds: Bounds)? {
            if let m = manipulation { return (m.objectID, m.instanceID, matrix(for: m), m.bounds) }
            if let p = pendingCommit { return (p.objectID, p.instanceID, p.matrix, p.bounds) }
            return nil
        }

        private var liveRotationMatrices: [String: simd_float4x4] {
            if let m = manipulation, m.kind == .rotate {
                return Dictionary(uniqueKeysWithValues: m.rotationPlans.map { ($0.target.key, $0.delta) })
            }
            return pendingCommit?.rotationMatrices ?? [:]
        }

        private func rotationBoxes(_ plans: [StudioViewportRotationPlan]) -> [String: Bounds] {
            Dictionary(uniqueKeysWithValues: plans.compactMap { change in
                guard let box = change.target.context.geometry?.worldBox(for: change.plan.pose) else { return nil }
                var bounds = Bounds(); bounds.include(SIMD3<Float>(box.min)); bounds.include(SIMD3<Float>(box.max))
                return (change.target.key, bounds)
            })
        }

        private var liveRotationBoxes: [String: Bounds] {
            if let m = manipulation, m.kind == .rotate { return rotationBoxes(m.rotationPlans) }
            return pendingCommit?.rotationBoxes ?? [:]
        }

        private func matrix(for m: Manipulation) -> simd_float4x4 {
            let offset = SIMD3<Float>((0..<3).map { Float(m.instance.offset.indices.contains($0) ? m.instance.offset[$0] : 0) })
            switch m.kind {
            case .move:
                return translation(SIMD3(m.delta, 0))
            case .rotate:
                return m.rotationPlans.first(where: { $0.target.objectID == m.objectID && $0.target.instanceID == m.instanceID })?.delta
                    ?? matrix_identity_float4x4
            case .scale:
                let pivot = SIMD3<Float>(offset.x, offset.y, m.bounds.minimum.z)
                let scale = simd_float4x4(diagonal: SIMD4(m.factor, m.factor, m.factor, 1))
                return translation(pivot) * scale * translation(-pivot)
            }
        }

        private func translation(_ value: SIMD3<Float>) -> simd_float4x4 {
            simd_float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(value, 1)))
        }

        /// The selected object's box (moved with any live edit) and whether it sits on the plate.
        private func selectionBox(_ live: (objectID: String, instanceID: String, matrix: simd_float4x4, bounds: Bounds)?)
            -> (corners: [SIMD3<Float>], onPlate: Bool)? {
            guard let selected else { return nil }
            var corners: [SIMD3<Float>]
            let rotationBoxes = liveRotationBoxes
            if !rotationBoxes.isEmpty {
                var union = Bounds()
                for box in rotationBoxes.values { union.include(box) }
                guard union.valid else { return nil }
                corners = union.corners(padding: 0.25)
            } else if isGroup {
                var union = Bounds()
                let rotations = liveRotationMatrices
                for id in group {
                    if !rotations.isEmpty, let object = objectsByID[id] {
                        for instance in object.instances {
                            let key = id + "\u{1}" + instance.id
                            if let bounds = instanceBounds[key], bounds.valid {
                                for corner in bounds.corners(padding: 0) {
                                    let moved = (rotations[key] ?? matrix_identity_float4x4) * SIMD4(corner, 1)
                                    union.include(SIMD3(moved.x, moved.y, moved.z))
                                }
                            }
                        }
                    } else if let bounds = objectBounds[id], bounds.valid { union.include(bounds) }
                }
                guard union.valid else { return nil }
                corners = union.corners(padding: 0.25)
                if rotations.isEmpty, let live, !liveGroup.isEmpty {
                    corners = corners.map { point in
                        let moved = live.matrix * SIMD4(point, 1)
                        return SIMD3(moved.x, moved.y, moved.z)
                    }
                }
            } else if let live, live.objectID == selected {
                corners = live.bounds.corners(padding: 0.25).map { point in
                    let moved = live.matrix * SIMD4(point, 1)
                    return SIMD3(moved.x, moved.y, moved.z)
                }
            } else if let bounds = selectedBounds, bounds.valid {
                corners = bounds.corners(padding: 0.25)
            } else { return nil }
            let tolerance: Float = 0.6
            let onPlate = plates.contains { plate in
                corners.allSatisfy { $0.x >= plate.origin.x - tolerance && $0.y >= plate.origin.y - tolerance &&
                    $0.x <= plate.origin.x + plate.size.x + tolerance && $0.y <= plate.origin.y + plate.size.y + tolerance }
            }
            return (corners, onPlate)
        }

        private func rotationPlanePoint(at point: CGPoint, axis: Int, center: SIMD3<Float>) -> SIMD3<Float>? {
            guard let ray = ray(at: point), abs(ray.direction[axis]) > 0.15 else { return nil }
            let distance = (center[axis] - ray.origin[axis]) / ray.direction[axis]
            guard distance.isFinite, distance > 0 else { return nil }
            return ray.origin + distance * ray.direction
        }

        private func layoutRotationRings(visible: Bool, mvp: simd_float4x4, size: CGSize) {
            guard let host else { return }
            let active = manipulation?.kind == .rotate ? manipulation?.rotationAxis : nil
            if let active, mode == .rotate {
                for axis in 0..<3 { rotationKnobs[axis].isActive = axis == active }
                return // A grabbed ring remains anchored throughout the gesture.
            }
            for axis in 0..<3 {
                rotationRings[axis].isHidden = true
                rotationKnobs[axis].isHidden = true
                rotationKnobs[axis].isActive = false
                rotationPaths[axis] = []
            }
            guard visible, let bounds = StudioPrepareRotation.bounds(rotationTargets),
                  rotationTargets.allSatisfy({ $0.context.blocked == nil }) else { return }
            rotationCenter = SIMD3<Float>(bounds.center)
            rotationRadius = max(5, Float(simd_length(bounds.size)) * 0.58 + 3)
            var insets = chromeInsets; insets.bottom += host.safeAreaInsets.bottom
            let free = StudioPreviewFraming.freeRect(size: size, insets: insets)
            let allowed = free.insetBy(dx: 24, dy: 24)
            var anchors: [CGPoint] = []
            for axis in 0..<3 {
                let points = (0...96).compactMap { index in
                    project(StudioPrepareRotation.ringPoint(axis: axis, angle: Float(index) * 2 * .pi / 96,
                        center: rotationCenter, radius: rotationRadius), mvp: mvp, size: size)
                }
                guard points.count == 97 else { continue }
                rotationPaths[axis] = points
                let path = UIBezierPath()
                var continuing = false
                for point in points {
                    if free.contains(point) {
                        if continuing { path.addLine(to: point) } else { path.move(to: point) }
                        continuing = true
                    } else { continuing = false }
                }
                rotationRings[axis].path = path.cgPath
                rotationRings[axis].isHidden = false
                // Keep all three 44pt targets separated, choosing a visible
                // portion of each real projected ring, never a floating rail.
                // Explicit indices avoid confusing a candidate with an anchor.
                let valid = (0..<96).filter { index in
                    allowed.contains(points[index]) && anchors.allSatisfy { anchor in hypot(points[index].x - anchor.x, points[index].y - anchor.y) >= 50 }
                }
                guard let index = valid.max(by: { left, right in
                    func score(_ index: Int) -> CGFloat {
                        let point = points[index]
                        let next = points[(index + 1) % 96]
                        let tangent = hypot(next.x - point.x, next.y - point.y)
                        let separation = anchors.map { hypot(point.x - $0.x, point.y - $0.y) }.min() ?? hypot(point.x - free.midX, point.y - free.midY)
                        return tangent * 8 + separation
                    }
                    return score(left) < score(right)
                }) else { continue }
                let knob = rotationKnobs[axis]
                knob.center = points[index]; knob.isHidden = false
                rotationHandleAngles[axis] = Float(index) * 2 * .pi / 96
                anchors.append(knob.center)
                #if targetEnvironment(simulator)
                if host.exposesPrepareTestGeometry {
                    let next = points[(index + 1) % 96], point = points[index]
                    let length = max(0.001, hypot(next.x - point.x, next.y - point.y))
                    // Read-only direction of the displayed ring for real UI drags.
                    knob.accessibilityValue = "\((next.x - point.x) / length)|\((next.y - point.y) / length)"
                }
                #endif
            }
        }

        /// Keeps the resize and rotate handles beside the selected object.
        private var scaleBoundsHandler: ((CGRect?) -> Void)?
        private var scaleBounds: CGRect?

        private func reportScaleBounds(_ points: [CGPoint]) {
            guard scaleBoundsHandler != nil else { scaleBounds = nil; return }
            let next = points.count == 8 ? points.reduce(CGRect.null) {
                $0.union(CGRect(origin: $1, size: .zero))
            }.integral : nil
            guard scaleBounds != next else { return }
            scaleBounds = next
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scaleBounds == next else { return }
                self.scaleBoundsHandler?(next)
            }
        }

        private func layoutHandles(box: (corners: [SIMD3<Float>], onPlate: Bool)?, mvp: simd_float4x4) {
            guard let host else { return }
            let size = host.bounds.size
            let points = box?.corners.compactMap { project($0, mvp: mvp, size: size) } ?? []
            let visible = editable && !displayingPreview && points.count == 8 && size.width > 0
            reportScaleBounds(visible ? points : [])
            #if targetEnvironment(simulator)
            if host.exposesPrepareTestGeometry {
                // Read the actual rendered camera; this probe never changes it.
                host.prepareCameraTestValue = [resizeFitIncludesPlate == nil ? "manual" : "automatic",
                    selected ?? "", (prepareFitObjectIDs ?? []).sorted().joined(separator: ","),
                    String(yaw), String(pitch)].joined(separator: "|")
            }
            #endif
            CATransaction.begin(); CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            #if targetEnvironment(simulator)
            // Observe the displayed handle during every rendered drag frame;
            // the UI test can inspect the completed gesture without faking it.
            defer {
                if host.exposesPrepareTestGeometry, let kind = manipulation?.kind, kind == .scale || kind == .rotate {
                    let knob = kind == .scale ? scaleKnob : (mode == .rotate ? rotationKnobs[manipulation?.rotationAxis ?? 2] : rotateKnob)
                    host.recordPrepareHandleDrag(center: knob.center, hidden: knob.isHidden)
                }
            }
            #endif
            // Select shows both handles; Rotate and Scale show their own; Move and Lay on face none.
            // A multi-selection moves together; rotate and resize act on one object.
            // A picked part is moved by dragging it; the object's handles step aside.
            let partPicked = focusedVolume != nil && mode == .select
            let draggingHandle = manipulation?.kind == .scale || manipulation?.kind == .rotate
            // Keep both centers and visibility as they were at grab time. The
            // changing model can otherwise choose a different corner or no corner.
            if !draggingHandle {
                // A selected object carries no buttons (owner, 10 Nov 2026): the
                // toolbar and the object bar already resize and rotate. Resize
                // keeps its handle only while the Scale tool is chosen; Rotate
                // has its rings.
                scaleKnob.isHidden = !visible || isGroup || partPicked || mode != .scale
                rotateKnob.isHidden = true
            }
            layoutRotationRings(visible: visible && mode == .rotate, mvp: mvp, size: size)
            hud.isHidden = !(visible && manipulation != nil)
            guard visible else {
                selectionScreenRect = nil
                #if targetEnvironment(simulator)
                if host.exposesPrepareTestGeometry { host.prepareSelectionTestRect = nil }
                #endif
                return
            }
            let minX = points.map(\.x).min()!, maxX = points.map(\.x).max()!
            let minY = points.map(\.y).min()!, maxY = points.map(\.y).max()!
            let screenRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            selectionScreenRect = screenRect
            // The canvas runs under the home indicator: keep the handles above it too.
            var insets = chromeInsets
            insets.bottom += host.safeAreaInsets.bottom
            #if targetEnvironment(simulator)
            if host.exposesPrepareTestGeometry {
                host.prepareSelectionTestRect = screenRect
                host.prepareFreeTestRect = StudioPreviewFraming.freeRect(size: size, insets: insets)
            }
            #endif
            // An object panned or zoomed off screen takes its handles with it (a drag keeps them).
            if manipulation == nil, !StudioViewportPlacement.showsHandles(objectRect: screenRect, size: size, insets: insets) {
                scaleKnob.isHidden = true; rotateKnob.isHidden = true
                return
            }
            let area = StudioViewportPlacement.handleArea(size: size, insets: insets)
            func clamp(_ p: CGPoint) -> CGPoint {
                CGPoint(x: min(max(p.x, area.minX), area.maxX), y: min(max(p.y, area.minY), area.maxY))
            }
            if !draggingHandle {
                let placement = StudioPrepareFraming.handles(objectRect: screenRect, projectedCorners: points, size: size, insets: insets)
                if let center = placement.resize { scaleKnob.center = center } else { scaleKnob.isHidden = true }
                if let center = placement.rotate { rotateKnob.center = center } else { rotateKnob.isHidden = true }
            }
            let rotateBelow = rotateKnob.center.y > screenRect.midY
            scaleKnob.isActive = manipulation?.kind == .scale
            rotateKnob.isActive = manipulation?.kind == .rotate
            if let manipulation {
                hud.text = hudText(manipulation, onPlate: box?.onPlate ?? true)
                hud.sizeToFit()
                hud.center = clamp(CGPoint(x: (minX + maxX) / 2, y: minY - (rotateBelow ? 30 : 72)))
            }
        }

        private func hudText(_ m: Manipulation, onPlate: Bool) -> String {
            func mm(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(1))) }
            let warning = onPlate ? "" : "  ·  Off the plate"
            switch m.kind {
            case .move where m.volumeID != nil:
                func signed(_ value: Float) -> String {
                    Double(value).formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false)))
                }
                return "Part  X \(signed(m.delta.x))   Y \(signed(m.delta.y)) mm"
            case .move:
                let x = (m.instance.offset.first ?? 0) + Double(m.delta.x)
                let y = (m.instance.offset.count > 1 ? m.instance.offset[1] : 0) + Double(m.delta.y)
                return "X \(mm(x))   Y \(mm(y)) mm" + warning
            case .rotate:
                let axis = mode == .select ? "Spin Z" : ["X", "Y", "Z"][m.rotationAxis]
                return "\(axis)  \(Int((m.angle * 180 / .pi).rounded()))°" + warning
            case .scale:
                let percent = Int(((m.instance.scale.first ?? 1) * Double(m.factor) * 100).rounded())
                let size = m.dimensions.map { mm($0 * Double(m.factor)) }.joined(separator: " × ")
                return "\(percent)%   \(size) mm" + warning
            }
        }

        @objc private func manipulateObject(_ recognizer: UIPanGestureRecognizer) {
            guard let host else { return }
            let point = recognizer.location(in: host)
            switch recognizer.state {
            case .began:
                guard editable, !busy, let target = candidate, let object = objectsByID[target.objectID],
                      let instance = object.instances.first(where: { $0.id == target.instanceID }),
                      let bounds = instanceBounds[target.objectID + "\u{1}" + target.instanceID], bounds.valid else {
                    candidate = nil; recognizer.isEnabled = false; recognizer.isEnabled = true; return
                }
                candidate = nil
                resizeFitIncludesPlate = nil
                // A drag on any object of a multi-selection moves them all.
                if isGroup && group.contains(target.objectID) && (target.kind == .move || target.kind == .rotate) {
                    liveGroup = group
                } else {
                    liveGroup = []
                    if !isSelected(target.objectID, target.instanceID) { select(target.objectID, instanceID: target.instanceID) }
                }
                let start = CGPoint(x: point.x - recognizer.translation(in: host).x, y: point.y - recognizer.translation(in: host).y)
                var m = Manipulation(kind: target.kind, objectID: target.objectID, instanceID: target.instanceID,
                                     instance: instance, dimensions: object.dimensions, bounds: bounds)
                switch target.kind {
                case .move:
                    m.grab = target.point
                    m.volumeID = target.volumeID
                    if let touched = target.volumeID ?? target.touchedVolume, target.objectID == selected, !isGroup {
                        partPickHandler(target.objectID, touched)
                    }
                case .rotate:
                    guard !rotationSuspended, let source = rotationSource,
                          source.poses == Dictionary(uniqueKeysWithValues: rotationTargets.map { ($0.key, $0.context.pose) }) else {
                        manipulation = nil; liveGroup = []; requestDraw(); return
                    }
                    m.rotationSource = source
                    m.rotationAxis = target.rotationAxis
                    m.rotationTargets = rotationTargets
                    m.rotationMeshIDs = Set(rotationTargets.flatMap { meshIDs($0.objectID, $0.instanceID) })
                    guard let bounds = StudioPrepareRotation.bounds(m.rotationTargets),
                          let plans = StudioPrepareRotation.plans(m.rotationTargets, axis: m.rotationAxis, degrees: 0) else {
                        manipulation = nil; liveGroup = []; requestDraw(); return
                    }
                    m.rotationPlans = plans
                    m.grab = SIMD3<Float>(bounds.center)
                    m.rotationStart = start
                    rotationRadius = max(5, Float(simd_length(bounds.size)) * 0.58 + 3)
                    let nearest = rotationPaths[m.rotationAxis].enumerated().min { a, b in
                        hypot(a.element.x - start.x, a.element.y - start.y) < hypot(b.element.x - start.x, b.element.y - start.y)
                    }?.offset
                    let angle = nearest.map { Float($0) * 2 * .pi / 96 } ?? rotationHandleAngles[m.rotationAxis]
                    let matrices = cameraMatrices(aspect: Float(host.bounds.width / max(host.bounds.height, 1)))
                    let a = project(StudioPrepareRotation.ringPoint(axis: m.rotationAxis, angle: angle, center: m.grab, radius: rotationRadius), mvp: matrices.mvp, size: host.bounds.size)
                    let b = project(StudioPrepareRotation.ringPoint(axis: m.rotationAxis, angle: angle + 0.05, center: m.grab, radius: rotationRadius), mvp: matrices.mvp, size: host.bounds.size)
                    if let a, let b {
                        let length = hypot(b.x - a.x, b.y - a.y)
                        if length > 0.01 {
                            m.rotationTangent = CGVector(dx: (b.x - a.x) / length, dy: (b.y - a.y) / length)
                            m.pixelsPerRadian = max(24, length / 0.05)
                        }
                    }
                    if let point = rotationPlanePoint(at: start, axis: m.rotationAxis, center: m.grab) {
                        m.rotationUsesPlane = true
                        m.lastAngle = StudioPrepareRotation.angle(axis: m.rotationAxis, point: point, center: m.grab)
                    }
                case .scale:
                    let mvp = cameraMatrices(aspect: Float(host.bounds.width / max(host.bounds.height, 1))).mvp
                    m.screenCenter = project((bounds.minimum + bounds.maximum) / 2, mvp: mvp, size: host.bounds.size) ?? start
                    m.startDistance = max(24, Float(hypot(start.x - m.screenCenter.x, start.y - m.screenCenter.y)))
                }
                #if targetEnvironment(simulator)
                if host.exposesPrepareTestGeometry, target.kind == .scale || target.kind == .rotate {
                    let knob = target.kind == .scale ? scaleKnob : (mode == .rotate ? rotationKnobs[m.rotationAxis] : rotateKnob)
                    host.beginPrepareHandleDrag(center: knob.center)
                }
                #endif
                manipulation = m
                UISelectionFeedbackGenerator().selectionChanged()
                updateManipulation(to: point)
            case .changed:
                updateManipulation(to: point)
            case .ended:
                updateManipulation(to: point)
                commitManipulation()
                claimKeyboardFocus()
            default:
                manipulation = nil; liveGroup = []
                requestDraw()
            }
        }

        private func updateManipulation(to point: CGPoint) {
            guard var m = manipulation else { return }
            switch m.kind {
            case .move:
                if let p = planePoint(at: point, z: m.grab.z) {
                    let extent = platesBounds
                    let limit = max(bed.x, bed.y) * 2 + max(extent.maximum.x - extent.minimum.x, extent.maximum.y - extent.minimum.y)
                    m.delta = simd_clamp(SIMD2(p.x - m.grab.x, p.y - m.grab.y), SIMD2(repeating: -limit), SIMD2(repeating: limit))
                }
            case .rotate:
                if m.rotationUsesPlane {
                    if let p = rotationPlanePoint(at: point, axis: m.rotationAxis, center: m.grab) {
                        let current = StudioPrepareRotation.angle(axis: m.rotationAxis, point: p, center: m.grab)
                        m.unsnappedAngle += StudioPrepareRotation.angularStep(from: m.lastAngle, to: current)
                        m.lastAngle = current
                    }
                } else {
                    let distance = (point.x - m.rotationStart.x) * m.rotationTangent.dx + (point.y - m.rotationStart.y) * m.rotationTangent.dy
                    m.unsnappedAngle = Float(distance / m.pixelsPerRadian)
                }
                m.angle = m.unsnappedAngle
            case .scale:
                let distance = Float(hypot(point.x - m.screenCenter.x, point.y - m.screenCenter.y))
                m.factor = min(max(distance / m.startDistance, 0.05), 20)
            }
            manipulation = m.kind == .rotate ? snapped(m) : m
            requestDraw()
        }

        /// Applied values: rotation snaps to 15° near it (else whole degrees),
        /// scale to whole percent with a detent at 100%.
        private func snapped(_ m: Manipulation) -> Manipulation {
            var m = m
            switch m.kind {
            case .move: break
            case .rotate:
                let degrees = m.angle * 180 / .pi
                let fifteen = (degrees / 15).rounded() * 15
                m.angle = (abs(degrees - fifteen) < 3 ? fifteen : degrees.rounded()) * .pi / 180
                m.rotationPlans = StudioPrepareRotation.plans(m.rotationTargets, axis: m.rotationAxis,
                    degrees: Double(m.angle * 180 / .pi)) ?? m.rotationPlans
            case .scale:
                let base = Float(m.instance.scale.first ?? 1)
                var percent = (base * m.factor * 100).rounded()
                if abs(m.factor - 1) < 0.03 { percent = (base * 100).rounded() }
                m.factor = max(percent, 1) / 100 / max(base, 0.0001)
            }
            return m
        }

        private func commitManipulation() {
            guard let raw = manipulation else { return }
            manipulation = nil
            if raw.kind == .rotate {
                guard editable, !busy, !rotationSuspended, let source = raw.rotationSource, source == rotationSource,
                      source.poses == Dictionary(uniqueKeysWithValues: rotationTargets.map { ($0.key, $0.context.pose) }),
                      source.meshIDs == Set(raw.rotationTargets.flatMap { meshIDs($0.objectID, $0.instanceID) }) else {
                    liveGroup = []; requestDraw(); return
                }
            }
            let m = snapped(raw)
            let offset = (0..<3).map { m.instance.offset.indices.contains($0) ? m.instance.offset[$0] : 0 }
            let rotation = (0..<3).map { m.instance.rotation.indices.contains($0) ? m.instance.rotation[$0] : 0 }
            let scale = (0..<3).map { m.instance.scale.indices.contains($0) ? m.instance.scale[$0] : 1 }
            var newOffset = offset, newRotation = rotation, newScale = scale
            switch m.kind {
            case .move:
                guard simd_length(m.delta) > 0.05 else { liveGroup = []; requestDraw(); return }
                if m.volumeID != nil {
                    let token = UUID()
                    pendingCommit = PendingCommit(token: token, objectID: m.objectID, instanceID: m.instanceID, matrix: matrix(for: m),
                                                  bounds: m.bounds, meshIDs: meshIDs(m.objectID, m.instanceID),
                                                  volumeID: m.volumeID)
                    requestDraw()
                    let delta = SIMD2<Double>(Double(m.delta.x), Double(m.delta.y))
                    let handler = volumeMoveHandler
                    Task { @MainActor [weak self] in
                        let applied = await handler(delta)
                        if applied { try? await Task.sleep(for: .milliseconds(1200)) }
                        guard let self, self.pendingCommit?.token == token else { return }
                        self.pendingCommit = nil
                        self.requestDraw()
                    }
                    return
                }
                if !liveGroup.isEmpty {
                    // The whole selection moves by the same amount, one undo step.
                    let token = UUID()
                    pendingCommit = PendingCommit(token: token, objectID: m.objectID, instanceID: m.instanceID, matrix: matrix(for: m),
                                                  bounds: m.bounds, meshIDs: meshIDs(m.objectID, m.instanceID))
                    requestDraw()
                    let delta = SIMD2<Double>(Double(m.delta.x), Double(m.delta.y))
                    let handler = groupMoveHandler
                    Task { @MainActor [weak self] in
                        let applied = await handler(delta)
                        if applied { try? await Task.sleep(for: .milliseconds(1200)) }
                        guard let self, self.pendingCommit?.token == token else { return }
                        self.pendingCommit = nil; self.liveGroup = []
                        self.requestDraw()
                    }
                    return
                }
                newOffset[0] += Double(m.delta.x); newOffset[1] += Double(m.delta.y)
            case .rotate:
                guard abs(m.angle) > 0.001, !m.rotationPlans.isEmpty else { liveGroup = []; requestDraw(); return }
                let token = UUID()
                pendingCommit = PendingCommit(token: token, objectID: m.objectID, instanceID: m.instanceID,
                    matrix: matrix(for: m), rotationMatrices: Dictionary(uniqueKeysWithValues: m.rotationPlans.map { ($0.target.key, $0.delta) }),
                    rotationBoxes: rotationBoxes(m.rotationPlans), bounds: m.bounds, meshIDs: meshIDs(m.objectID, m.instanceID))
                requestDraw()
                guard let source = m.rotationSource else { pendingCommit = nil; liveGroup = []; requestDraw(); return }
                let commit = StudioViewportRotationCommit(source: source, transforms: m.rotationPlans.map(\.transform))
                let handler = rotationHandler
                Task { @MainActor [weak self] in
                    let applied = await handler(commit)
                    if applied { try? await Task.sleep(for: .milliseconds(1200)) }
                    guard let self, self.pendingCommit?.token == token else { return }
                    self.pendingCommit = nil; self.liveGroup = []; self.requestDraw()
                }
                return
            case .scale:
                guard abs(m.factor - 1) > 0.001 else { requestDraw(); return }
                let k = Double(m.factor), floor = Double(m.bounds.minimum.z)
                newScale = scale.map { $0 * k }
                // Keep the same height above the plate (usually resting on it).
                newOffset[2] = floor + k * (offset[2] - floor)
            }
            let token = UUID()
            pendingCommit = PendingCommit(token: token, objectID: m.objectID, instanceID: m.instanceID, matrix: matrix(for: m),
                                          bounds: m.bounds,
                                          meshIDs: meshIDs(m.objectID, m.instanceID))
            requestDraw()
            let change = StudioViewportTransform(objectID: m.objectID, instanceID: m.instanceID,
                                                 offset: newOffset, rotation: newRotation, scale: newScale)
            submit(change, token: token)
        }

        private func submit(_ change: StudioViewportTransform, token: UUID) {
            let handler = transformHandler
            Task { @MainActor [weak self] in
                let applied = await handler(change)
                // Normally the new geometry has replaced the pending drawing
                // by now; this only clears it after a refusal or no change.
                if applied { try? await Task.sleep(for: .milliseconds(1200)) }
                guard let self, self.pendingCommit?.token == token else { return }
                self.pendingCommit = nil
                self.requestDraw()
            }
        }

        /// Bambu Studio's keys: arrows move the selection 10 mm (Shift: 1 mm), Delete removes it.
        private func handleKey(_ input: String, modifiers: UIKeyModifierFlags) {
            if displayingPreview {
                let step = modifiers.contains(.shift) ? 10 : 1
                switch input {
                case UIKeyCommand.inputUpArrow: layerStepHandler(step)
                case UIKeyCommand.inputDownArrow: layerStepHandler(-step)
                case UIKeyCommand.inputLeftArrow: stepPreviewMoves(by: -step)
                case UIKeyCommand.inputRightArrow: stepPreviewMoves(by: step)
                default: break
                }
                return
            }
            guard editable, manipulation == nil, selected != nil else { return }
            if input == UIKeyCommand.inputDelete || input == "\u{8}" {
                if !busy && pendingCommit == nil { deleteHandler() }
                return
            }
            let step: Double = modifiers.contains(.shift) ? 1 : 10
            var move = SIMD2<Double>(0, 0)
            switch input {
            case UIKeyCommand.inputUpArrow: move.y = step
            case UIKeyCommand.inputDownArrow: move.y = -step
            case UIKeyCommand.inputLeftArrow: move.x = -step
            case UIKeyCommand.inputRightArrow: move.x = step
            default: return
            }
            // A press while the engine works is kept and added to the next nudge, never dropped.
            if busy || pendingCommit != nil { queuedNudge += move; return }
            nudge(by: move)
        }

        private func stepPreviewMoves(by delta: Int) {
            guard let moveFractionHandler else { return }
            let count = streamSource.flatMap { $0.index.layers.indices.contains(currentLayer) ? $0.index.layers[currentLayer].segments.count : nil }
                ?? (StudioPreviewDraw.count(previewLayers, through: currentLayer) - StudioPreviewDraw.count(previewLayers, through: currentLayer - 1))
            let fraction = StudioPreviewFraming.steppedMoveFraction(moveFraction, by: delta, moves: count)
            currentMoveDelivery.invalidate()
            moveFraction = fraction
            moveFractionHandler(fraction)
            requestDraw()
        }

        private func nudge(by move: SIMD2<Double>) {
            if !isGroup, focusedVolume != nil {
                let handler = volumeMoveHandler
                Task { @MainActor in _ = await handler(move) }
                return
            }
            if isGroup {
                let handler = groupMoveHandler
                Task { @MainActor in _ = await handler(move) }
                return
            }
            guard editable, let selected, let instance = selectedCopy(for: selected) else { return }
            let offset = (0..<3).map { instance.offset.indices.contains($0) ? instance.offset[$0] : 0 }
            let change = StudioViewportTransform(objectID: selected, instanceID: instance.id,
                                                 offset: [offset[0] + move.x, offset[1] + move.y, offset[2]],
                                                 rotation: instance.rotation, scale: instance.scale)
            let handler = transformHandler
            Task { @MainActor in _ = await handler(change) }
        }

        /// The canvas takes the keyboard (arrows, Delete) unless a text field is
        /// being typed in, so keys never move a part while someone types.
        private func claimKeyboardFocus() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let host = self.host, host.window != nil, self.editable,
                      !StudioTextEditingMonitor.shared.isEditing, !host.isFirstResponder else { return }
                _ = host.becomeFirstResponder()
            }
        }

        // MARK: Lay on face highlight

        /// Trackpad or mouse: the flat face under the pointer lights up.
        @objc private func hoverFace(_ recognizer: UIHoverGestureRecognizer) {
            if mode == .paint, let host {
                // A hovering Pencil (or the pointer) shows where the brush lands.
                let hovering = recognizer.state == .began || recognizer.state == .changed
                updateBrushRing(at: hovering ? recognizer.location(in: host) : nil)
                return
            }
            guard let host, mode == .layOnFace, !displayingPreview else {
                if highlightPlane != nil { highlightPlane = nil; requestDraw() }
                return
            }
            var next: StudioFacePlane?
            if recognizer.state == .began || recognizer.state == .changed,
               let hit = pick(at: recognizer.location(in: host)), isSelected(hit.objectID, hit.instanceID) {
                next = StudioLayOnFacePick.plane(for: StudioFacePick(objectID: hit.objectID, instanceID: hit.instanceID,
                                                                    point: SIMD3<Double>(hit.point), normal: SIMD3<Double>(hit.normal)),
                                                 in: facePlanes)
            }
            if next != highlightPlane { highlightPlane = next; requestDraw() }
        }

        /// Variable layer height colours the selected object by its layer
        /// heights, as desktop's layer editing does: (on, bottom z, height,
        /// base) then 128 heights from the bed up, 0 thinnest to 1 thickest.
        private var layerTint: [Float] {
            var values = [Float](repeating: 0, count: Self.layerTintSamples + 4)
            guard mode == .layerHeight, !displayingPreview, let profile = layerProfile,
                  let bottom = selected.flatMap({ selectedCopy(for: $0) })?.boundsMin?[2] else { return values }
            let heights: [Float]
            if let cache = layerTintCache, cache.profile == profile { heights = cache.values } else {
                let span = max(profile.maximum - profile.minimum, 1e-6)
                heights = (0..<Self.layerTintSamples).map { index in
                    let z = (Double(index) + 0.5) / Double(Self.layerTintSamples) * profile.height
                    return Float(min(max((profile.layerHeight(at: z) - profile.minimum) / span, 0), 1))
                }
                layerTintCache = (profile, heights)
            }
            values[0] = 1; values[1] = Float(bottom); values[2] = Float(profile.height)
            values[3] = Float(min(max((profile.base - profile.minimum) / max(profile.maximum - profile.minimum, 1e-6), 0.01), 0.99))
            values.replaceSubrange(4..., with: heights)
            return values
        }
        static let layerTintSamples = 128

        /// Shader inputs: plane (normal, distance) and (on, tolerance in mm).
        private var highlightUniform: (plane: SIMD4<Float>, info: SIMD4<Float>) {
            // Measure tints a picked plane the way Lay on face tints its face.
            if mode == .measure, let plane = measureMarkers.plane {
                let n = SIMD3<Float>(simd_normalize(plane.normal))
                return (SIMD4(n, simd_dot(n, SIMD3<Float>(plane.point))), SIMD4(1, 0.4, 0, 0))
            }
            // Cut: the kept parts tinted on each side of the plane (x = 3).
            if mode == .cut, let cutSession { return cutSession.tint }
            // Support painting: overhangs (x = 4, y = the normal's Z limit), as
            // desktop's "Highlight overhang areas".
            if mode == .paint, let paint = paintSession, paint.kind == .supports, paint.showOverhangs {
                return (.zero, SIMD4(4, Float(-cos(paint.overhangAngle * .pi / 180)), 0, 0))
            }
            // Variable layer height: the brush's edit area as a band on the object (x = 2, z..w = world Z).
            if mode == .layerHeight, let cursor = layerHeightCursor, let band = layerHeight?.band,
               let bottom = selected.flatMap({ selectedCopy(for: $0) })?.boundsMin?[2] {
                return (.zero, SIMD4(2, 0, Float(bottom + cursor - band / 2), Float(bottom + cursor + band / 2)))
            }
            guard mode == .layOnFace, let plane = highlightPlane else { return (.zero, .zero) }
            let n = SIMD3<Float>(plane.normal)
            return (SIMD4(n, simd_dot(n, SIMD3<Float>(plane.point))), SIMD4(1, 0.4, 0, 0))
        }

        // MARK: Context menu (long press, secondary click)

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            guard editable, !displayingPreview, manipulation == nil, let provider = contextMenuProvider,
                  knobHit(location) == nil else { return nil }
            let hit = pick(at: location)
            // The menu acts on what is under the finger or pointer: select it first.
            if let hit, !isSelected(hit.objectID, hit.instanceID) { select(hit.objectID, instanceID: hit.instanceID); requestDraw() }
            guard let menu = provider(hit?.objectID) else { return nil }
            placeContextAnchor(at: location)
            // Opens in written order whichever way it opens (desktop's menu order).
            return StudioCanvasContextMenu.configuration(menu)
        }

        /// Lift a 1 pt clear point instead of a snapshot of the whole canvas.
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configuration: UIContextMenuConfiguration,
                                    highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
            guard let anchor = contextAnchor else { return nil }
            let parameters = UIPreviewParameters()
            parameters.backgroundColor = .clear
            parameters.visiblePath = UIBezierPath(rect: anchor.bounds)
            return UITargetedPreview(view: anchor, parameters: parameters)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                                    animator: (any UIContextMenuInteractionAnimating)?) {
            let anchor = contextAnchor
            contextAnchor = nil
            if let animator { animator.addCompletion { anchor?.removeFromSuperview() } } else { anchor?.removeFromSuperview() }
        }

        private func placeContextAnchor(at point: CGPoint) {
            contextAnchor?.removeFromSuperview()
            let anchor = UIView(frame: CGRect(x: point.x, y: point.y, width: 1, height: 1))
            anchor.backgroundColor = .clear
            anchor.isUserInteractionEnabled = false
            anchor.isAccessibilityElement = false
            host?.addSubview(anchor)
            contextAnchor = anchor
        }

        // MARK: Gesture arbitration

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === manipulator { pointerDrag = touch.type == .indirectPointer }
            if gestureRecognizer === objectTapper, mode == .paint {
                // The finger switch applies to dabs as well as dragged strokes.
                if touch.type == .pencil { paintSession?.pencilTouched() }
                return touch.type == .pencil || touch.type == .indirectPointer ||
                    (paintWithFingers && touch.type == .direct)
            }
            if gestureRecognizer === painter {
                // The first Pencil stroke hands fingers back to the view (StudioPaintSession.pencilTouched).
                if mode == .paint, touch.type == .pencil { paintSession?.pencilTouched() }
                let accepted = mode == .paint && !displayingPreview && (touch.type == .pencil || (paintWithFingers && touch.type == .direct))
                if accepted, gestureRecognizer.state == .possible { painterIsFinger = touch.type == .direct }
                return accepted
            }
            if gestureRecognizer === orbiter {
                // While painting the Pencil never orbits, and fingers that paint turn the view with two.
                if mode == .paint, touch.type == .pencil { return false }
                if gestureRecognizer.state == .possible, let orbiter {
                    orbiter.minimumNumberOfTouches = mode == .paint && paintWithFingers && !displayingPreview ? 2 : 1
                }
            }
            return true
        }

        /// A trackpad pinch arrives as a transform event (no touches); remember
        /// it so the pinch uses the damped trackpad tuning.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
            if gestureRecognizer === pincher, gestureRecognizer.state == .possible {
                pinchFromTrackpad = event.type == .transform
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === towerDragger { return towerDragStarts(gestureRecognizer as? UIPanGestureRecognizer) }
            if (gestureRecognizer === orbiter || gestureRecognizer === manipulator), towerDragStarts(gestureRecognizer as? UIPanGestureRecognizer) { return false }
            if gestureRecognizer === jointDragger { return cutDragStarts(gestureRecognizer as? UIPanGestureRecognizer) }
            // A drag that starts on a connector or the plane's knob moves it instead of the view.
            if gestureRecognizer === orbiter, cutDragStarts(gestureRecognizer as? UIPanGestureRecognizer) { return false }
            if gestureRecognizer === painter { return mode == .paint }
            if gestureRecognizer === boxSelector { return boxSelectStarts(gestureRecognizer as? UIPanGestureRecognizer) }
            // The rectangle takes one-finger drags from empty space in Select multiple.
            if gestureRecognizer === orbiter, boxSelectStarts(gestureRecognizer as? UIPanGestureRecognizer) { return false }
            // Fingers that paint orbit with two fingers instead of one.
            if gestureRecognizer === orbiter, mode == .paint, paintWithFingers, (gestureRecognizer as? UIPanGestureRecognizer)?.numberOfTouches ?? 0 < 2 {
                return false
            }
            guard let host, let pan = gestureRecognizer as? UIPanGestureRecognizer, pan.allowedScrollTypesMask.isEmpty else { return true }
            let manipulates = pan === manipulator
            // A modified or secondary-button pointer drag always pans the camera.
            let cameraDrag = pan.modifierFlags.contains(.shift) || pan.modifierFlags.contains(.alternate) || pan.buttonMask.contains(.secondary)
            guard pan.numberOfTouches <= 1, !cameraDrag else { return !manipulates }
            let start = CGPoint(x: pan.location(in: host).x - pan.translation(in: host).x,
                                y: pan.location(in: host).y - pan.translation(in: host).y)
            let target = manipulationTarget(at: start)
            if manipulates { candidate = target }
            return manipulates ? target != nil : target == nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === towerDragger || otherGestureRecognizer === towerDragger { return false }
            // Touch: two-finger orbit and pinch together. A trackpad pinch must
            // not also orbit, and scroll-zoom runs alone. Editing runs alone.
            // Trackpad pinch and two-finger scroll run together; the pinch wins
            // once it starts zooming (StudioPinchScrollArbiter).
            if (gestureRecognizer === scroller && otherGestureRecognizer === pincher) ||
                (gestureRecognizer === pincher && otherGestureRecognizer === scroller) { return true }
            // The painter runs alone, except that a pinch or a two-finger turn
            // may still start during a stroke: one that starts on a finger stroke
            // cancels it (cancelFingerStroke, before its held-back start is
            // painted), so fingers never paint while zooming; the Pencil keeps painting.
            if gestureRecognizer === painter || otherGestureRecognizer === painter {
                let other = gestureRecognizer === painter ? otherGestureRecognizer : gestureRecognizer
                return other === pincher || other === orbiter
            }
            let scrolls = { (recognizer: UIGestureRecognizer) in
                !((recognizer as? UIPanGestureRecognizer)?.allowedScrollTypesMask.isEmpty ?? true)
            }
            let edits = { [manipulator] (recognizer: UIGestureRecognizer) in recognizer === manipulator }
            guard !scrolls(gestureRecognizer), !scrolls(otherGestureRecognizer),
                  !edits(gestureRecognizer), !edits(otherGestureRecognizer) else { return false }
            return (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer) ||
                (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer)
        }

        // MARK: Pointer

        func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest,
                                defaultRegion: UIPointerRegion) -> UIPointerRegion? {
            if mode == .rotate {
                for axis in 0..<3 where !rotationKnobs[axis].isHidden && rotationKnobs[axis].frame.contains(request.location) {
                    return UIPointerRegion(rect: rotationKnobs[axis].frame, identifier: "rotate.\(axis)" as NSString)
                }
                // Ring arcs remain draggable, but a pointer lift must name
                // the visible handle under it, never the hidden Select knob.
                return nil
            }
            switch knobHit(request.location) {
            case .scale: return UIPointerRegion(rect: scaleKnob.frame, identifier: "scale" as NSString)
            case .rotate: return UIPointerRegion(rect: rotateKnob.frame, identifier: "rotate" as NSString)
            default: return nil
            }
        }

        func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
            let id = region.identifier as? String ?? ""
            let knob: StudioViewportKnob
            if id.hasPrefix("rotate."), let axis = Int(id.dropFirst(7)), (0..<3).contains(axis), mode == .rotate {
                knob = rotationKnobs[axis]
            } else if id == "scale" { knob = scaleKnob }
            else if id == "rotate", mode == .select { knob = rotateKnob }
            else { return nil }
            guard knob.window != nil, !knob.isHidden else { return nil }
            return UIPointerStyle(effect: .lift(UITargetedPreview(view: knob)))
        }
        private func requestDraw() {
            if previewFailureShown, !hasFatalError, !allocationFailed {
                previewFailureShown = false; host?.clearFailure(); host?.showPreviewStatus(updating: false, issue: nil)
                host?.canvasElement.accessibilityLabel = displayingPreview ? "3D toolpath preview" : "3D build plate"
            }
            host?.metalView?.setNeedsDisplay()
        }

        /// Triangles (9 floats each) as mesh vertices: position and flat
        /// normal, placed by an instance's matrix when there is one.
        private static func flatShaded(_ positions: [Float], linear: simd_float3x3? = nil, offset: SIMD3<Float> = .zero) -> [Float] {
            var vertices: [Float] = []
            vertices.reserveCapacity(positions.count * 2)
            for start in stride(from: 0, to: positions.count - 8, by: 9) {
                var a = SIMD3(positions[start], positions[start + 1], positions[start + 2])
                var b = SIMD3(positions[start + 3], positions[start + 4], positions[start + 5])
                var c = SIMD3(positions[start + 6], positions[start + 7], positions[start + 8])
                if let linear { a = linear * a + offset; b = linear * b + offset; c = linear * c + offset }
                let cross = simd_cross(b - a, c - a)
                let n = simd_length(cross) > 0 ? simd_normalize(cross) : SIMD3<Float>(0, 0, 1)
                for p in [a, b, c] { vertices += [p.x, p.y, p.z, n.x, n.y, n.z] }
            }
            return vertices
        }

        /// The project's colour paint, one buffer per instance and filament.
        /// The drawn segment under the tool marker: the last one drawn while
        /// the move slider is in use.
        private func currentMove() -> Int? {
            guard displayingPreview, moveFraction != nil, !previewLayers.isEmpty else { return nil }
            guard let index = StudioPreviewDraw.currentMoveIndex(layers: previewLayers, top: currentLayer,
                lowest: lowestLayer, moveFraction: moveFraction),
                index < previewEnds.count, index < previewSourceRows.count else { return nil }
            return index
        }

        /// Desktop's stilized_arrow(16, 1.5, 3, 0.8, 3), tip down at the origin.
        private func makeToolMarker() {
            guard let device else { return }
            let positions = StudioPreviewDraw.toolMarker()
            let vertices = Self.flatShaded(positions)
            toolMarkerBuffer = device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<Float>.stride)
            toolMarkerCount = vertices.count / 6
        }

        /// Buffers for the moved pieces, rebuilt when a piece changes side.
        private func refreshCutPieceBuffers(_ pieces: StudioCutPieces) {
            if let drawn = cutPiecesDrawn, drawn.key == pieces.key, drawn.sides == pieces.sides { return }
            cutPiecesDrawn = (pieces.key, pieces.sides)
            cutPieceBuffers = []
            guard let device else { return }
            for index in pieces.solid where pieces.sides[index] != pieces.pieces[index].upper {
                let vertices = Self.flatShaded(pieces.pieces[index].vertices)
                guard !vertices.isEmpty,
                      let buffer = device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<Float>.stride) else { continue }
                cutPieceBuffers.append((buffer, vertices.count / 6, pieces.sides[index]))
            }
        }

        private func rebuildColourPaintBuffers() {
            colourPaintBuffers = []
            guard let device else { return }
            for paint in colourPaint {
                for instance in objectsByID[paint.objectID]?.instances ?? [] {
                    let l = (instance.linear ?? []).count == 9 ? instance.linear! : [1, 0, 0, 0, 1, 0, 0, 0, 1]
                    // The engine sends the matrix row by row.
                    let linear = simd_float3x3(rows: [SIMD3(Float(l[0]), Float(l[1]), Float(l[2])),
                                                      SIMD3(Float(l[3]), Float(l[4]), Float(l[5])),
                                                      SIMD3(Float(l[6]), Float(l[7]), Float(l[8]))])
                    let offset = instance.offset.count == 3 ? SIMD3(Float(instance.offset[0]), Float(instance.offset[1]), Float(instance.offset[2])) : .zero
                    for group in paint.groups {
                        let vertices = Self.flatShaded(group.vertices, linear: linear, offset: offset)
                        guard !vertices.isEmpty,
                              let buffer = device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<Float>.stride) else { continue }
                        colourPaintBuffers.append((paint.objectID, instance.id, buffer, vertices.count / 6, group.state))
                    }
                }
            }
        }

        /// Desktop's colours for parts that don't print as the object: negative
        /// grey, modifier yellow, support blocker red, support enforcer blue
        /// (the same red and blue as support painting).
        static func volumeTint(_ type: Int) -> SIMD4<Float> {
            switch type {
            case 1: return SIMD4(0.62, 0.65, 0.7, 1)
            case 2: return SIMD4(0.98, 0.84, 0.3, 1)
            case 3: return SIMD4(0.95, 0.33, 0.33, 1)
            default: return SIMD4(0.27, 0.56, 1, 1)
            }
        }

        /// Edges where the surface folds by more than 30°, and open edges, from
        /// mesh vertices (position, normal; three per triangle), as line ends.
        static func featureEdges(_ vertices: [Float]) -> [SIMD3<Float>] {
            struct Key: Hashable { let a: SIMD3<Int32>, b: SIMD3<Int32> }
            func snap(_ p: SIMD3<Float>) -> SIMD3<Int32> { SIMD3(Int32((p.x * 1000).rounded()), Int32((p.y * 1000).rounded()), Int32((p.z * 1000).rounded())) }
            var normals: [Key: (ends: (SIMD3<Float>, SIMD3<Float>), normals: [SIMD3<Float>])] = [:]
            for offset in stride(from: 0, to: vertices.count - 17, by: 18) {
                let corners = [0, 6, 12].map { SIMD3(vertices[offset + $0], vertices[offset + $0 + 1], vertices[offset + $0 + 2]) }
                let cross = simd_cross(corners[1] - corners[0], corners[2] - corners[0])
                guard simd_length(cross) > 0 else { continue }
                let n = simd_normalize(cross)
                for (i, j) in [(0, 1), (1, 2), (2, 0)] {
                    let p = snap(corners[i]), q = snap(corners[j])
                    let key = (p.x, p.y, p.z) < (q.x, q.y, q.z) ? Key(a: p, b: q) : Key(a: q, b: p)
                    normals[key, default: ((corners[i], corners[j]), [])].normals.append(n)
                }
            }
            var lines: [SIMD3<Float>] = []
            for edge in normals.values {
                let sharp = edge.normals.count != 2 || abs(simd_dot(edge.normals[0], edge.normals[1])) < 0.866
                if sharp { lines.append(edge.ends.0); lines.append(edge.ends.1) }
            }
            return lines
        }

        /// The brush ring under a screen point, on the object being painted.
        private func updateBrushRing(at point: CGPoint?) {
            var next: (center: SIMD3<Float>, direction: SIMD3<Float>)?
            if let point, !displayingPreview, let objectID = paintSession?.objectID,
               let hit = pick(at: point, solidOnly: true), hit.objectID == objectID, hit.instanceID == paintSession?.instanceID, let ray = ray(at: point) {
                next = (hit.point, ray.direction)
            }
            guard next?.center != brushRing?.center || (next == nil) != (brushRing == nil) else { return }
            brushRing = next
            requestDraw()
        }

        /// A circle of the brush radius facing the viewer, as desktop's brush
        /// cursor: dark outside, light inside, so it shows on any filament.
        private static func brushRingLines(center: SIMD3<Float>, direction: SIMD3<Float>, radius: Float) -> [LineVertex] {
            let axis = simd_length(direction) > 0 ? simd_normalize(direction) : SIMD3<Float>(0, 0, -1)
            let helper: SIMD3<Float> = abs(axis.z) < 0.9 ? SIMD3(0, 0, 1) : SIMD3(1, 0, 0)
            let u = simd_normalize(simd_cross(axis, helper)), v = simd_cross(axis, u)
            // 2 rings × 30 segments × 2 vertices × 32 B = 3,840 B: under Metal's
            // 4 KB setVertexBytes limit (48 segments overflowed it).
            let segments = 30
            var lines: [LineVertex] = []
            lines.reserveCapacity(segments * 4)
            for (scale, color) in [(Float(1), SIMD4<Float>(1, 1, 1, 0.95)), (Float(1.06), SIMD4<Float>(0.05, 0.07, 0.1, 0.85))] {
                for index in 0..<segments {
                    let a = Float(index) / Float(segments) * 2 * .pi, b = Float(index + 1) / Float(segments) * 2 * .pi
                    let p = center + (u * cos(a) + v * sin(a)) * radius * scale
                    let q = center + (u * cos(b) + v * sin(b)) * radius * scale
                    lines.append(LineVertex(position: SIMD4(p, 1), color: color))
                    lines.append(LineVertex(position: SIMD4(q, 1), color: color))
                }
            }
            return lines
        }

        /// Height range: two rectangles a little outside the object's outline,
        /// at the band's bottom and top.
        private static func bandLines(minimum: SIMD2<Float>, maximum: SIMD2<Float>, bottom: Float, top: Float) -> [LineVertex] {
            let pad: Float = 1.5
            let corners = [SIMD2(minimum.x - pad, minimum.y - pad), SIMD2(maximum.x + pad, minimum.y - pad),
                           SIMD2(maximum.x + pad, maximum.y + pad), SIMD2(minimum.x - pad, maximum.y + pad)]
            var lines: [LineVertex] = []
            for z in [bottom, top] {
                for index in 0..<4 {
                    let a = corners[index], b = corners[(index + 1) % 4]
                    lines.append(LineVertex(position: SIMD4(a.x, a.y, z, 1), color: SIMD4(1, 1, 1, 0.95)))
                    lines.append(LineVertex(position: SIMD4(b.x, b.y, z, 1), color: SIMD4(1, 1, 1, 0.95)))
                }
            }
            return lines
        }

        /// Painted triangles as mesh vertices (position, flat normal) per colour.
        private func rebuildPaintSection(_ geometry: StudioPaintSectionGeometry) {
            let mesh = Self.flatShaded(geometry.triangles)
            paintSectionBuffer = mesh.isEmpty ? nil : makeBuffer(mesh)
            paintSectionCount = mesh.count / 6
            let points = geometry.bedContour
            let lines = stride(from: 0, to: points.count, by: 3).map {
                LineVertex(position: SIMD4(points[$0], points[$0 + 1], points[$0 + 2], 1), color: SIMD4(1, 1, 1, 1))
            }
            paintBedOutlineBuffer = lines.isEmpty ? nil : makeBuffer(lines)
            paintBedOutlineCount = lines.count
        }

        /// Painted triangles as mesh vertices (position, flat normal) per colour.
        private func rebuildPaintBuffers() {
            paintBuffers = paintOverlay.groups.compactMap { group in
                guard !group.vertices.isEmpty, let device else { return nil }
                let vertices = Self.flatShaded(group.vertices)
                guard !vertices.isEmpty,
                      let buffer = device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<Float>.stride) else { return nil }
                // Supports and seam: enforce blue, block red; colour: the filament's colour.
                let color: SIMD4<Float>
                if paintOverlay.kind == .colour { color = materialColors.value(at: max(0, group.state - 1)).renderRGBA }
                else if paintOverlay.kind == .fuzzy { color = SIMD4(0.98, 0.62, 0.25, 1) }
                else { color = group.state == 1 ? SIMD4(0.27, 0.56, 1, 1) : SIMD4(0.95, 0.33, 0.33, 1) }
                return (buffer, vertices.count / 6, color)
            }
        }

        /// A Pencil (or finger) stroke: a brush step at each sample, with
        /// steps in between when the point moves fast.
        @objc private func paintStroke(_ recognizer: UIPanGestureRecognizer) {
            guard let host, mode == .paint else { return }
            let point = recognizer.location(in: host)
            switch recognizer.state {
            case .began:
                lastPaintPoint = point
                updateBrushRing(at: point)
                // A finger waits until it is clearly painting (see heldFingerStroke).
                if painterIsFinger { heldFingerStroke = (point, CACurrentMediaTime()); return }
                paint(at: point, starts: true)
            case .changed:
                updateBrushRing(at: point)
                if let held = heldFingerStroke {
                    if viewGestureActive { cancelFingerStroke(); return }
                    guard CACurrentMediaTime() - held.time >= 0.12 || hypot(point.x - held.start.x, point.y - held.start.y) >= 10 else { return }
                    heldFingerStroke = nil
                    paint(at: held.start, starts: true)
                }
                let previous = lastPaintPoint ?? point
                let distance = hypot(point.x - previous.x, point.y - previous.y)
                let steps = max(1, Int(distance / 6))
                for step in 1...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    paint(at: CGPoint(x: previous.x + (point.x - previous.x) * t, y: previous.y + (point.y - previous.y) * t), starts: false)
                }
                lastPaintPoint = point
            case .ended:
                // A short flick, never joined by a second finger: paint it now.
                if let held = heldFingerStroke, !viewGestureActive {
                    paint(at: held.start, starts: true)
                    if hypot(point.x - held.start.x, point.y - held.start.y) > 1 { paint(at: point, starts: false) }
                }
                heldFingerStroke = nil
                lastPaintPoint = nil
                updateBrushRing(at: nil)
            default:
                heldFingerStroke = nil
                lastPaintPoint = nil
                updateBrushRing(at: nil)
            }
        }

        /// A pinch or a two-finger turn is under way (they cancel finger strokes).
        private var viewGestureActive: Bool {
            [pincher as UIGestureRecognizer?, orbiter].contains { $0.map { $0.state == .began || $0.state == .changed } ?? false }
        }

        /// Drops a finger stroke: its held-back start is never painted, and
        /// the painter stops for the rest of the touch.
        private func cancelFingerStroke() {
            guard painterIsFinger, let painter else { return }
            heldFingerStroke = nil
            lastPaintPoint = nil
            // Off until the view gesture ends; the finger left behind then
            // belongs to no stroke (touches go to recognizers enabled when they began).
            painter.isEnabled = false
            painterHeldOff = true
            updateBrushRing(at: nil)
        }

        private var painterHeldOff = false
        /// After a pinch or turn: the next touch may paint again.
        private func restorePainter() {
            guard painterHeldOff, !viewGestureActive else { return }
            painterHeldOff = false
            painter?.isEnabled = true
        }

        private func paint(at point: CGPoint, starts: Bool) {
            guard let (origin, direction) = ray(at: point) else { return }
            paintSession?.stroke(origin: SIMD3<Double>(origin), direction: SIMD3<Double>(direction), camera: SIMD3<Double>(eye), starts: starts)
        }
        private func failAllocation() {
            allocationFailed = true
            failedMeshIDs = attemptedMeshIDs
            failedPreviewCount = attemptedPreviewCount
            meshCache.removeAll(); meshOrder.removeAll(); objectBounds.removeAll(); instanceBounds.removeAll()
            manipulation = nil; pendingCommit = nil
            previewBuffer = nil; previewSource = StudioPreviewRows([]); previewLayers.removeAll(); previewSourceMoves.removeAll(); previewSourceRows.removeAll(); previewEnds.removeAll()
            materialColorBuffer = nil; materialRenderPalette.removeAll()
            plateBuffer = nil; gridBuffer = nil; plateVertexCount = 0
            plateFillBuffer = nil; excludeBuffer = nil; logoBuffer = nil; thinGridBuffer = nil; boldGridBuffer = nil; excludeHatchBuffer = nil
            plateFillCount = 0; excludeCount = 0; thinGridCount = 0; boldGridCount = 0; excludeHatchCount = 0
            didFitScene = false
            host?.showFailure("The 3D scene could not fit in graphics memory.\nClose this project and open a smaller model.")
        }
    }
}

final class StudioViewportHost: UIView {
    fileprivate var metalView: MTKView?
    #if STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    /// Diagnostics: when a second finger lands, for StudioPinchDiagnostics.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if let event, (event.allTouches?.filter { $0.view.map { $0.isDescendant(of: self) } ?? false }.count ?? 0) >= 2 {
            StudioPinchDiagnostics.fingers(at: event.timestamp)
        }
    }
    #endif
    private var failureLabel: UILabel?
    fileprivate var keyAction: ((String, UIKeyModifierFlags) -> Void)?
    fileprivate var undoAction: (() -> Void)?
    fileprivate var redoAction: (() -> Void)?
    fileprivate var escapeAction: (() -> Void)?
    fileprivate var selectAllAction: (() -> Void)?
    fileprivate var toggleSidebarAction: (() -> Void)?
    /// Edit › Select All (⌘A) while the canvas has the keyboard: every object.
    override func selectAll(_ sender: Any?) { selectAllAction?() }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(selectAll(_:)) { return selectAllAction != nil }
        if action == #selector(toggleSidebarKey(_:)) { return isFirstResponder && toggleSidebarAction != nil }
        return super.canPerformAction(action, withSender: sender)
    }
    @objc private func toggleSidebarKey(_ command: UIKeyCommand) {
        guard isFirstResponder else { return }
        toggleSidebarAction?()
    }
    @objc private func escapeKey(_ command: UIKeyCommand) { escapeAction?() }
    /// An Esc press no key command took (see StudioAppDelegate).
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if escapeAction != nil, presses.contains(where: { $0.key?.keyCode == .keyboardEscape && $0.key?.modifierFlags.isDisjoint(with: [.command, .control, .alternate]) == true }) {
            NotificationCenter.default.post(name: .studioEscapePressed, object: nil)
            return
        }
        super.pressesBegan(presses, with: event)
    }
    @objc private func undoKey(_ command: UIKeyCommand) { undoAction?() }
    @objc private func redoKey(_ command: UIKeyCommand) { redoAction?() }
    fileprivate lazy var canvasElement = UIAccessibilityElement(accessibilityContainer: self)
    #if targetEnvironment(simulator)
    fileprivate let exposesPrepareTestGeometry = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"]
        .flatMap { UUID(uuidString: $0) } != nil
    fileprivate var prepareSelectionTestRect: CGRect?
    fileprivate var prepareFreeTestRect = CGRect.zero
    fileprivate var prepareCameraTestValue = ""
    private lazy var cameraTestElement = UIAccessibilityElement(accessibilityContainer: self)
    private lazy var selectionTestElement = UIAccessibilityElement(accessibilityContainer: self)
    private lazy var freeTestElement = UIAccessibilityElement(accessibilityContainer: self)
    private lazy var handleDragTestElement = UIAccessibilityElement(accessibilityContainer: self)
    private var handleDragTestOrigin: CGPoint?
    private var handleDragTestFrames = 0
    private var handleDragTestDrift: CGFloat = 0
    private var handleDragTestHidden = 0
    fileprivate func beginPrepareHandleDrag(center: CGPoint) {
        handleDragTestOrigin = center; handleDragTestFrames = 0
        handleDragTestDrift = 0; handleDragTestHidden = 0
    }
    fileprivate func recordPrepareHandleDrag(center: CGPoint, hidden: Bool) {
        guard let origin = handleDragTestOrigin else { return }
        handleDragTestFrames += 1
        handleDragTestDrift = max(handleDragTestDrift, hypot(center.x - origin.x, center.y - origin.y))
        if hidden { handleDragTestHidden += 1 }
    }
    #endif
    override var canBecomeFirstResponder: Bool { true }
    override var accessibilityElements: [Any]? {
        get {
            // The visible canvas: the view runs under the home indicator, which
            // VoiceOver (and the UI tests measuring from it) should not count.
            // SwiftUI gives this view no safe-area insets of its own, so take the
            // window's home-indicator band and cut off the part this view overlaps.
            var hidden = safeAreaInsets.bottom
            if let window {
                let safeBottom = window.bounds.maxY - window.safeAreaInsets.bottom
                hidden = max(hidden, convert(bounds, to: window).maxY - safeBottom)
            }
            canvasElement.accessibilityFrameInContainerSpace = bounds.inset(by: UIEdgeInsets(top: 0, left: 0, bottom: max(0, hidden), right: 0))
            var elements: [Any] = [canvasElement] + subviews.filter { $0 is StudioViewportKnob && !$0.isHidden }
            #if targetEnvironment(simulator)
            if exposesPrepareTestGeometry, !prepareCameraTestValue.isEmpty {
                cameraTestElement.accessibilityIdentifier = "canvas.prepare.camera"
                cameraTestElement.accessibilityLabel = "Rendered Prepare camera mode, selection, framed objects, yaw and pitch"
                cameraTestElement.accessibilityValue = prepareCameraTestValue
                cameraTestElement.accessibilityFrameInContainerSpace = CGRect(x: 0, y: 0, width: 1, height: 1)
                elements.append(cameraTestElement)
            }
            if exposesPrepareTestGeometry, let rect = prepareSelectionTestRect {
                selectionTestElement.accessibilityIdentifier = "canvas.selection.bounds"
                selectionTestElement.accessibilityLabel = "Selected model bounds"
                selectionTestElement.accessibilityFrameInContainerSpace = rect
                freeTestElement.accessibilityIdentifier = "canvas.free.bounds"
                freeTestElement.accessibilityLabel = "Free canvas bounds"
                freeTestElement.accessibilityFrameInContainerSpace = prepareFreeTestRect
                elements += [selectionTestElement, freeTestElement]
            }
            if exposesPrepareTestGeometry, handleDragTestFrames > 0 {
                handleDragTestElement.accessibilityIdentifier = "canvas.handle.drag"
                handleDragTestElement.accessibilityLabel = "Rendered handle drag frames, maximum drift, hidden frames"
                handleDragTestElement.accessibilityValue = "\(handleDragTestFrames)|\(handleDragTestDrift)|\(handleDragTestHidden)"
                handleDragTestElement.accessibilityFrameInContainerSpace = CGRect(x: 0, y: 0, width: 1, height: 1)
                elements.append(handleDragTestElement)
            }
            #endif
            if let previewStatus, !previewStatus.isHidden { elements.append(previewStatus) }
            return elements
        }
        set {}
    }
    /// Prepare nudges the selection. Preview claims arrows for its move and
    /// layer sliders so hidden SwiftUI shortcuts are not required.
    fileprivate var claimsArrowKeys = true
    fileprivate var previewArrowKeys = false
    override var keyCommands: [UIKeyCommand]? {
        let arrows: [(String, String)] = !claimsArrowKeys ? [] : [(UIKeyCommand.inputUpArrow, "back"), (UIKeyCommand.inputDownArrow, "forward"),
                                                                 (UIKeyCommand.inputLeftArrow, "left"), (UIKeyCommand.inputRightArrow, "right")]
        var commands = arrows.flatMap { input, direction in
            [UIKeyModifierFlags(), .shift].map { flags in
                let command = UIKeyCommand(input: input, modifierFlags: flags, action: #selector(key(_:)))
                if previewArrowKeys {
                    let axis = input == UIKeyCommand.inputLeftArrow || input == UIKeyCommand.inputRightArrow ? "moves" : "layers"
                    command.discoverabilityTitle = "Step \(flags.isEmpty ? 1 : 10) \(axis) \(direction)"
                } else {
                    command.discoverabilityTitle = "Move \(direction) \(flags.isEmpty ? 10 : 1) mm"
                }
                return command
            }
        }
        let backspace = UIKeyCommand(input: "\u{8}", modifierFlags: [], action: #selector(key(_:)))
        backspace.discoverabilityTitle = "Delete object"
        commands.append(backspace)
        let delete = UIKeyCommand(input: UIKeyCommand.inputDelete, modifierFlags: [], action: #selector(key(_:)))
        delete.discoverabilityTitle = "Delete object"
        commands.append(delete)
        if undoAction != nil {
            let undo = UIKeyCommand(input: "z", modifierFlags: .command, action: #selector(undoKey(_:)))
            undo.discoverabilityTitle = "Undo"
            commands.append(undo)
        }
        if redoAction != nil {
            let redo = UIKeyCommand(input: "z", modifierFlags: [.command, .shift], action: #selector(redoKey(_:)))
            redo.discoverabilityTitle = "Redo"
            commands.append(redo)
        }
        if escapeAction != nil {
            commands.append(UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escapeKey(_:))))
        }
        if isFirstResponder, toggleSidebarAction != nil {
            let sidebar = UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(toggleSidebarKey(_:)))
            sidebar.discoverabilityTitle = "Show or hide settings panel"
            commands.append(sidebar)
        }
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return commands
    }
    @objc private func key(_ command: UIKeyCommand) { keyAction?(command.input ?? "", command.modifierFlags) }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.055, green: 0.071, blue: 0.091, alpha: 1)
        // The canvas is one element; the edit handles are their own buttons.
        isAccessibilityElement = false
        canvasElement.accessibilityTraits = [.allowsDirectInteraction]
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func install(_ view: MTKView) {
        metalView = view
        view.isAccessibilityElement = false
        addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor)])
    }
    fileprivate var previewRetry: (() -> Void)?
    private var previewStatus: UIButton?
    /// What the button shows now: every preview draw reports its status, so
    /// the button changes only when the status does.
    private var shownPreviewStatus: (updating: Bool, issue: String?, reducedDetail: Bool)?
    private var pendingPreviewStatus: Task<Void, Never>?
    fileprivate func showPreviewStatus(updating: Bool, issue: String?, reducedDetail: Bool = false) {
        if let shown = shownPreviewStatus, shown.updating == updating, shown.issue == issue, shown.reducedDetail == reducedDetail { return }
        shownPreviewStatus = (updating, issue, reducedDetail)
        pendingPreviewStatus?.cancel(); pendingPreviewStatus = nil
        guard updating || issue != nil || reducedDetail else { previewStatus?.isHidden = true; return }
        // "Updating preview…" only when an update takes a moment: during a
        // layer drag a new frame follows within tens of milliseconds, and the
        // status flickered over the canvas. A failure shows at once.
        if issue == nil, !reducedDetail, previewStatusButton().isHidden {
            pendingPreviewStatus = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, !Task.isCancelled, let shown = shownPreviewStatus, shown.updating, shown.issue == nil else { return }
                presentPreviewStatus(issue: nil)
            }
            return
        }
        presentPreviewStatus(issue: issue)
    }
    private func presentPreviewStatus(issue: String?) {
        let button = previewStatusButton()
        button.isHidden = false; button.isEnabled = issue != nil
        button.setTitle(issue.map { "Preview update failed. \($0)\nTap to retry." } ?? (shownPreviewStatus?.reducedDetail == true ? "Reduced detail while moving" : "Updating preview…"), for: .normal)
    }
    /// The native progress/retry control, mounted hidden on first use.
    private func previewStatusButton() -> UIButton {
        let button: UIButton
        if let previewStatus { button = previewStatus }
        else {
            button = UIButton(type: .system); previewStatus = button
            button.backgroundColor = UIColor.black.withAlphaComponent(0.75); button.layer.cornerRadius = 12
            button.setTitleColor(.white, for: .normal); button.titleLabel?.font = .preferredFont(forTextStyle: .caption1)
            button.titleLabel?.numberOfLines = 0; button.titleLabel?.textAlignment = .center
            button.accessibilityIdentifier = "preview.renderStatus"
            button.addAction(UIAction { [weak self] _ in self?.previewRetry?() }, for: .touchUpInside)
            addSubview(button); button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([button.centerXAnchor.constraint(equalTo: centerXAnchor), button.topAnchor.constraint(equalTo: topAnchor, constant: 16),
                button.widthAnchor.constraint(lessThanOrEqualToConstant: 420), button.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
                button.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16), button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)])
            button.isHidden = true
        }
        return button
    }
    /// Only a failed presentation of the exact current completed frame may
    /// hide its drawable. Retained older frames keep their existing UI state.
    @discardableResult
    func showPreviewPresentationFailure(_ presentation: StudioPreviewStreamPresentation,
                                        frame: StudioPreviewStreamRenderer.Frame?, retry: @escaping () -> Bool) -> Bool {
        guard presentation.presentationFailed(frame: frame) else { return false }
        showFailure("The graphics processor could not display this preview. Tap Retry to try this view again.")
        showPreviewStatus(updating: false, issue: presentation.issue)
        previewRetry = { [weak self] in
            guard retry() else { return }
            self?.clearFailure()
        }
        return true
    }
    fileprivate func showFailure(_ text: String) {
        metalView?.isHidden = true
        if let failureLabel { failureLabel.text = text; canvasElement.accessibilityLabel = text; return }
        let label = UILabel()
        failureLabel = label
        label.text = text
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        label.numberOfLines = 0
        label.isAccessibilityElement = false
        addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28),
                                     label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -28), label.centerYAnchor.constraint(equalTo: centerYAnchor)])
        canvasElement.accessibilityLabel = text
    }
    fileprivate func clearFailure() {
        failureLabel?.removeFromSuperview()
        failureLabel = nil
        metalView?.isHidden = false
    }
}

/// A round canvas handle (resize, rotate), drawn like Freeform's: white disc,
/// green ring, a glyph naming what dragging it does.
final class StudioViewportKnob: UIView {
    private let ring = CAShapeLayer()
    private let glyph = UIImageView()
    private let disc = UIView()
    private let compact: Bool
    private let axisColor: UIColor?
    var isActive = false { didSet { if isActive != oldValue { refresh() } } }

    init(symbol: String, label: String, compact: Bool = false, color: UIColor? = nil) {
        self.compact = compact
        self.axisColor = color
        let hitSize: CGFloat = compact ? StudioPrepareFraming.handleHitSize : 34
        let visualSize: CGFloat = compact ? StudioPrepareFraming.handleVisualSize : 34
        super.init(frame: CGRect(x: 0, y: 0, width: hitSize, height: hitSize))
        isUserInteractionEnabled = false
        disc.frame = bounds.insetBy(dx: (hitSize - visualSize) / 2, dy: (hitSize - visualSize) / 2)
        disc.layer.cornerRadius = visualSize / 2
        disc.layer.shadowColor = UIColor.black.cgColor
        disc.layer.shadowOpacity = compact ? 0.25 : 0.35
        disc.layer.shadowRadius = compact ? 3 : 4
        disc.layer.shadowOffset = CGSize(width: 0, height: 1.5)
        addSubview(disc)
        ring.path = UIBezierPath(ovalIn: disc.bounds.insetBy(dx: 1, dy: 1)).cgPath
        ring.lineWidth = 2
        ring.fillColor = nil
        disc.layer.addSublayer(ring)
        glyph.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))
        glyph.contentMode = .center
        glyph.frame = disc.bounds
        disc.addSubview(glyph)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = label
        accessibilityHint = "Drag to " + label.lowercased() + " the selected object."
        accessibilityIdentifier = "canvas.knob." + label.lowercased()
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refresh() {
        let green = axisColor ?? StudioPalette.accentForegroundUIColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        disc.backgroundColor = isActive ? green : .white
        ring.strokeColor = (isActive ? UIColor.white : green).cgColor
        glyph.tintColor = isActive ? .white : (axisColor ?? UIColor(red: 0.02, green: 0.42, blue: 0.20, alpha: 1))
        let activeTransform = isActive ? CGAffineTransform(scaleX: 1.15, y: 1.15) : .identity
        if compact { disc.transform = activeTransform } else { transform = activeTransform }
    }
}

/// The live readout above an object while it is dragged.
final class StudioViewportHUD: UIView {
    private let label = UILabel()
    var text: String? { get { label.text } set { label.text = newValue } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = UIColor(white: 0.08, alpha: 0.82)
        layer.cornerRadius = 15
        layer.borderWidth = 0.5
        layer.borderColor = UIColor(white: 1, alpha: 0.18).cgColor
        label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        label.textAlignment = .center
        addSubview(label)
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let fitted = label.sizeThatFits(CGSize(width: 600, height: 30))
        return CGSize(width: ceil(fitted.width) + 26, height: 30)
    }
    override func sizeToFit() {
        bounds = CGRect(origin: .zero, size: sizeThatFits(.zero))
        label.frame = bounds
    }
}

private enum ViewportError: LocalizedError {
    case allocation
    var errorDescription: String? { "Metal could not allocate the rendering resources." }
}
/// The Preview draw maths, kept pure for StudioPreviewPresentationTests.
enum StudioPreviewDraw {
    /// A 64-bit hide mask as two words (bits 0–31, 32–63); values outside 0–63 are ignored.
    static func mask(_ values: Set<Int>) -> SIMD2<UInt32> {
        var low: UInt32 = 0, high: UInt32 = 0
        for value in values where (0..<64).contains(value) {
            if value < 32 { low |= 1 << UInt32(value) } else { high |= 1 << UInt32(value - 32) }
        }
        return SIMD2(low, high)
    }

    /// Sorted by layer, keeping the original order inside each layer.
    /// Desktop's tool marker shape (stilized_arrow(16, 1.5, 3, 0.8, 3), turned
    /// tip down): a cone from the tip at the origin up to radius 1.5 at 3 mm,
    /// then a 0.8 mm stem to 6 mm. Triangles, 9 numbers each.
    static func toolMarker(sides: Int = 16) -> [Float] {
        var out: [Float] = []
        func add(_ points: SIMD3<Float>...) { for point in points { out += [point.x, point.y, point.z] } }
        func ring(_ radius: Float, _ z: Float, _ i: Int) -> SIMD3<Float> {
            let angle = Float(i) / Float(sides) * 2 * .pi
            return SIMD3(radius * cos(angle), radius * sin(angle), z)
        }
        let tip = SIMD3<Float>(0, 0, 0), top = SIMD3<Float>(0, 0, 6)
        for i in 0..<sides {
            let j = i + 1
            add(tip, ring(1.5, 3, j), ring(1.5, 3, i))                                   // cone
            add(ring(1.5, 3, i), ring(1.5, 3, j), ring(0.8, 3, j))                        // shoulder
            add(ring(1.5, 3, i), ring(0.8, 3, j), ring(0.8, 3, i))
            add(ring(0.8, 3, i), ring(0.8, 3, j), ring(0.8, 6, j))                        // stem
            add(ring(0.8, 3, i), ring(0.8, 6, j), ring(0.8, 6, i))
            add(top, ring(0.8, 6, i), ring(0.8, 6, j))                                    // cap
        }
        return out
    }

    static func stableLayerOrder<T>(_ items: [T], layer: (T) -> Int) -> [T] {
        items.enumerated()
            .sorted { lhs, rhs in
                let a = layer(lhs.element), b = layer(rhs.element)
                return a != b ? a < b : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// Use source identities only when every item has one. Original position
    /// breaks ties for arc pieces; legacy rows retain their stable layer order.
    static func stableTimelineOrder<T>(_ items: [T], layer: (T) -> Int, sourceOrder: (T) -> Int?) -> [T] {
        let keyed = items.enumerated().map { (index: $0.offset, value: $0.element, layer: layer($0.element), order: sourceOrder($0.element)) }
        let complete = keyed.allSatisfy { $0.order != nil }
        return keyed.sorted { a, b in
            if a.layer != b.layer { return a.layer < b.layer }
            if complete, let x = a.order, let y = b.order, x != y { return x < y }
            return a.index < b.index
        }.map(\.value)
    }

    private static func integerColumn(_ row: [Double], _ column: Int) -> Int? {
        guard row.indices.contains(column) else { return nil }
        let value = row[column]
        guard value.isFinite, value >= 0, value < 9_007_199_254_740_992,
              value.rounded(.towardZero) == value else { return nil }
        return Int(value)
    }

    static func sourceMove(_ segment: [Double]) -> Int? { integerColumn(segment, 19) }
    static func segmentOrder(_ segment: [Double]) -> Int? { sourceMove(segment) ?? integerColumn(segment, 18) }
    static func markerOrder(_ marker: [Double]) -> Int? { marker.count == 7 ? integerColumn(marker, 5) : nil }

    /// Upstream appends a seam after the loop-closing move. Desktop displays
    /// that seam with the preceding move, not with the next travel. Keep the
    /// raw identity in the preview; only its playback threshold is adjusted.
    static func markerPlaybackOrder(_ marker: [Double]) -> Int? {
        guard let source = markerOrder(marker) else { return nil }
        return marker[4] == 3 ? max(0, source - 1) : source
    }

    /// Segments before the first one on a layer above `layer` (`layers` sorted).
    static func count(_ layers: [Int], through layer: Int) -> Int {
        var low = 0, high = layers.count
        while low < high {
            let middle = (low + high) / 2
            if layers[middle] <= layer { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The instances to draw: from the first segment of `lowest` (the base
    /// instance) to the top layer, whose moves are cut to `moveFraction`.
    static func range(layers: [Int], top: Int, lowest: Int?, moveFraction: Double?) -> Range<Int> {
        let end = count(layers, through: top)
        let topStart = count(layers, through: top - 1)
        var visibleEnd = end
        if let moveFraction, moveFraction.isFinite {
            let moves = end - topStart
            visibleEnd = topStart + Int((Double(moves) * min(max(moveFraction, 0), 1)).rounded())
        }
        let start = lowest.map { count(layers, through: min($0, top) - 1) } ?? 0
        return min(start, visibleEnd)..<visibleEnd
    }

    static func currentMoveIndex(layers: [Int], top: Int, lowest: Int?, moveFraction: Double?) -> Int? {
        guard moveFraction != nil else { return nil }
        let visible = range(layers: layers, top: top, lowest: lowest, moveFraction: moveFraction)
        return visible.isEmpty ? nil : visible.upperBound - 1
    }

    /// Markers share the processor's timeline with the moves. Whole layers
    /// include terminal markers after their final segment. During playback,
    /// show only markers reached by the last visible segment on the top layer.
    static func markerRange(layers: [Int], sourceMoves: [Int?], segmentLayers: [Int], segmentMoves: [Int?],
                            top: Int, lowest: Int?, moveFraction: Double?) -> Range<Int> {
        let end = count(layers, through: top)
        let start = lowest.map { count(layers, through: min($0, top) - 1) } ?? 0
        guard let fraction = moveFraction, fraction.isFinite, fraction < 1 else { return min(start, end)..<end }
        let topStart = count(layers, through: top - 1)
        let visible = range(layers: segmentLayers, top: top, lowest: lowest, moveFraction: fraction)
        let segmentTopStart = count(segmentLayers, through: top - 1)
        // Old previews have no marker timeline. Do not present future markers
        // as already reached; they remain available for the whole-layer view.
        guard visible.upperBound > segmentTopStart,
              visible.upperBound <= segmentMoves.count,
              let lastMove = segmentMoves[visible.upperBound - 1],
              end <= sourceMoves.count, sourceMoves[topStart..<end].allSatisfy({ $0 != nil }) else {
            return min(start, topStart)..<topStart
        }
        // An arc's interpolated pieces share one source move. Its seam is
        // reached only after the final retained piece, not its first piece.
        let next = visible.upperBound
        let incompleteArc = next < segmentLayers.count && next < segmentMoves.count &&
            segmentLayers[next] == top && segmentMoves[next] == lastMove
        let cutoff = incompleteArc ? lastMove - 1 : lastMove
        var low = topStart, high = end
        while low < high {
            let middle = (low + high) / 2
            if let move = sourceMoves[middle], move <= cutoff { low = middle + 1 } else { high = middle }
        }
        return min(start, low)..<low
    }
}

/// Immutable CPU preparation shared by overview and detailed previews. Metal's
/// segment/marker layouts are unchanged; no UIKit or GPU resource crosses actors.
struct StudioPreparedPreviewDraw: Sendable {
    struct Segment: Equatable, Sendable {
        let start: SIMD4<Float>
        let end: SIMD4<Float>
        let materialSlot: SIMD4<Float>
        let feature: SIMD4<Float>
        let info: SIMD4<Float>
        let values: SIMD4<Float>
    }
    struct Marker: Equatable, Sendable {
        let position: SIMD4<Float>
        let color: SIMD4<Float>
    }
    struct PrintedBounds: Equatable, Sendable {
        let minimum: SIMD3<Float>
        let maximum: SIMD3<Float>
        static func union(_ a: Self?, _ b: Self?) -> Self? {
            guard let a else { return b }
            guard let b else { return a }
            return Self(minimum: simd_min(a.minimum, b.minimum), maximum: simd_max(a.maximum, b.maximum))
        }
    }

    enum MetadataMode: Equatable, Sendable { case none, complete, exceptRanges }
    struct PreviewMetadata: Sendable {
        let ranges: [StudioPreviewColorMode: ClosedRange<Float>]
        let optionTypes: Set<Int>
        let extrusionTools: [Int]
        let extrusionRoles: [Int]
        let firstGcodeLines: [Int: Int]
    }
    struct MetadataAccumulator: Sendable {
        var ranges: StudioPreviewColorMode.RangeAccumulator?
        var optionTypes = Set<Int>(), tools = Set<Int>(), roles = Set<Int>()
        var firstLines: [Int: Int] = [:]
        init(includeRanges: Bool) { ranges = includeRanges ? .init() : nil }
        mutating func includeSegment(_ row: [Double]) {
            ranges?.include(row)
            if row.count > 9, Int(exactly: row[9].rounded(.towardZero)) == 9 { optionTypes.insert(9) }
            if row.count > 18, let layer = Int(exactly: row[6].rounded(.towardZero)),
               firstLines[layer] == nil, let line = Int(exactly: row[18].rounded(.towardZero)) { firstLines[layer] = line }
            guard row.count >= 12 && row[9] == 10 else { return }
            if row[7].isFinite, row[7] >= 0, row[7] < 256, row[7].rounded(.towardZero) == row[7] { tools.insert(Int(row[7])) }
            if row[8].isFinite, row[8] >= 0, row[8] < 22, row[8].rounded(.towardZero) == row[8] { roles.insert(Int(row[8])) }
        }
        mutating func includeMarker(_ row: [Double]) {
            if row.count >= 5, let type = Int(exactly: row[4].rounded(.towardZero)) { optionTypes.insert(type) }
        }
        /// Folds in the accumulator of rows that came later: sets and extremes
        /// combine, and each layer keeps the first G-code line already seen.
        mutating func merge(_ later: Self) {
            if let other = later.ranges { ranges?.merge(other) }
            optionTypes.formUnion(later.optionTypes); tools.formUnion(later.tools); roles.formUnion(later.roles)
            firstLines.merge(later.firstLines) { earlier, _ in earlier }
        }
        var result: PreviewMetadata {
            PreviewMetadata(ranges: ranges?.result ?? [:], optionTypes: optionTypes,
                extrusionTools: tools.sorted(), extrusionRoles: roles.sorted(), firstGcodeLines: firstLines)
        }
    }
    let previewMetadata: PreviewMetadata?

    let segments: [Segment]
    let sourceRows: [Int]
    let sourceMoves: [Int?]
    let ends: [SIMD3<Float>]
    let layers: [Int]
    let markers: [Marker]
    let markerSourceRows: [Int]
    let markerMoves: [Int?]
    let markerLayers: [Int]
    let printedBounds: PrintedBounds?
    let segmentsAlreadyOrdered: Bool
    let markersAlreadyOrdered: Bool

    /// Retain the existing shared-storage fast path. Comparing millions of
    /// equal-but-separately-loaded rows on the main actor is not a cache hit.
    static func reusesSource(_ previous: [[Double]], _ source: [[Double]]) -> Bool {
        reusesSource(StudioPreviewRows(previous), StudioPreviewRows(source))
    }
    static func reusesSource(_ previous: StudioPreviewRows, _ source: StudioPreviewRows) -> Bool {
        previous.sharesStorage(with: source) || (source.count < 4096 && previous == source)
    }

    private struct OrderScan {
        var complete = true
        var layersOrdered = true
        var timelineOrdered = true
        var previousLayer: Int?
        var previousOrder: Int?

        mutating func include(layer: Int, order: Int?) {
            if order == nil { complete = false }
            if let previousLayer {
                if layer < previousLayer { layersOrdered = false }
                if layer == previousLayer, let order, let previousOrder, order < previousOrder {
                    timelineOrdered = false
                }
            }
            previousLayer = layer; previousOrder = order
        }
        var alreadyOrdered: Bool { layersOrdered && (!complete || timelineOrdered) }
    }

    /// Returns no value only on cancellation. All arrays remain local until
    /// every segment, marker and index is complete; cancellation cannot publish
    /// a shortened preview. The injectable check makes partial-work tests deterministic.
    static func prepare(segments source: [[Double]], markers markerSource: [[Double]], metadataMode: MetadataMode = .none,
                        isCancelled: () -> Bool = { Task.isCancelled }) -> Self? {
        prepare(segments: StudioPreviewRows(source), markers: StudioPreviewRows(markerSource), metadataMode: metadataMode, isCancelled: isCancelled)
    }
    static func prepare(segments source: StudioPreviewRows, markers markerSource: StudioPreviewRows, metadataMode: MetadataMode = .none,
                        moveInfo: StudioPreviewMoveInfo? = nil, isCancelled: () -> Bool = { Task.isCancelled }) -> Self? {
        guard !isCancelled() else { return nil }
        var rows: [Int] = [], markerRows: [Int] = []
        rows.reserveCapacity(source.count); markerRows.reserveCapacity(markerSource.count)
        var segmentScan = OrderScan(), markerScan = OrderScan()
        var metadata = metadataMode == .none ? nil : MetadataAccumulator(includeRanges: metadataMode == .complete)
        var ordinaryBounds: PrintedBounds?, allBounds: PrintedBounds?
        for (index, row) in source.enumerated() {
            if index.isMultiple(of: 1024), isCancelled() { return nil }
            // Metadata deliberately sees every original row, including ones
            // skipped by the stricter GPU-validity rules and before sorting.
            metadata?.includeSegment(row)
            includePrintedBounds(row, ordinary: &ordinaryBounds, all: &allBounds)
            guard validSegment(row) else { continue }
            rows.append(index)
            // Match the old renderer's layer after Double -> Float conversion.
            segmentScan.include(layer: Int(Float(row[6])), order: StudioPreviewDraw.segmentOrder(row))
        }
        for (index, marker) in markerSource.enumerated() {
            if index.isMultiple(of: 1024), isCancelled() { return nil }
            metadata?.includeMarker(marker)
            guard (marker.count == 5 || marker.count == 7), marker.allSatisfy(\.isFinite),
                  let layer = Int(exactly: marker[3].rounded(.towardZero)),
                  Int(exactly: marker[4].rounded(.towardZero)) != nil else { continue }
            markerRows.append(index)
            markerScan.include(layer: layer, order: StudioPreviewDraw.markerPlaybackOrder(marker))
        }
        guard order(&rows, scan: segmentScan, layer: { Int(Float(source[$0][6])) },
                    sourceOrder: { StudioPreviewDraw.segmentOrder(source[$0]) }, isCancelled: isCancelled),
              order(&markerRows, scan: markerScan, layer: { Int(markerSource[$0][3]) },
                    sourceOrder: { StudioPreviewDraw.markerPlaybackOrder(markerSource[$0]) }, isCancelled: isCancelled)
        else { return nil }

        var segments: [Segment] = [], moves: [Int?] = [], ends: [SIMD3<Float>] = [], layers: [Int] = []
        segments.reserveCapacity(rows.count); moves.reserveCapacity(rows.count)
        ends.reserveCapacity(rows.count); layers.reserveCapacity(rows.count)
        for (position, rowIndex) in rows.enumerated() {
            if position.isMultiple(of: 1024), isCancelled() { return nil }
            let row = source[rowIndex]
            let start = SIMD3<Float>(Float(row[0]), Float(row[1]), Float(row[2]))
            let end = SIMD3<Float>(Float(row[3]), Float(row[4]), Float(row[5]))
            let type = Int(row[9]), role = Int(row[8]), extrusion = type == 10
            func column(_ index: Int) -> Float { index < row.count ? Float(row[index]) : 0 }
            // Only travel/wipe vertices use homogeneous start.w. Extrusions
            // have an unused float there, so the 96-byte chunk ABI stays fixed.
            let move = StudioPreviewDraw.sourceMove(row)
            var startW: Float = 1
            if extrusion, let move, let moveInfo, !moveInfo.labels.isEmpty {
                startW = Float(moveInfo.packedColor(sourceMove: move))
            }
            segments.append(Segment(start: SIMD4(start, startW), end: SIMD4(end, 1),
                materialSlot: SIMD4(Float(Int(row[7])), Float(role), column(16), Float(type)),
                feature: StudioViewportPalette.featureRGBA(role),
                info: SIMD4(extrusion ? Float(row[10]) : 0, Float(row[6]),
                            extrusion ? 1 + max(column(17), 0) : 0, extrusion ? Float(row[11]) : 0),
                values: SIMD4(column(12), column(13), column(14), column(15))))
            moves.append(move)
            ends.append(end); layers.append(Int(Float(row[6])))
        }
        var markers: [Marker] = [], markerMoves: [Int?] = [], markerLayers: [Int] = []
        markers.reserveCapacity(markerRows.count); markerMoves.reserveCapacity(markerRows.count)
        markerLayers.reserveCapacity(markerRows.count)
        for (position, rowIndex) in markerRows.enumerated() {
            if position.isMultiple(of: 1024), isCancelled() { return nil }
            let marker = markerSource[rowIndex]
            let color = StudioPreviewMarker(rawValue: Int(marker[4]))?.rgba ?? SIMD4(0.886, 0.825, 0.262, 1)
            markers.append(Marker(position: SIMD4(Float(marker[0]), Float(marker[1]), Float(marker[2]), Float(marker[4])), color: color))
            markerLayers.append(Int(marker[3])); markerMoves.append(StudioPreviewDraw.markerPlaybackOrder(marker))
        }
        guard !isCancelled() else { return nil }
        return Self(previewMetadata: metadata?.result, segments: segments, sourceRows: rows, sourceMoves: moves, ends: ends, layers: layers,
                    markers: markers, markerSourceRows: markerRows, markerMoves: markerMoves, markerLayers: markerLayers,
                    printedBounds: ordinaryBounds ?? allBounds, segmentsAlreadyOrdered: segmentScan.alreadyOrdered,
                    markersAlreadyOrdered: markerScan.alreadyOrdered)
    }

    /// Only compact source indices are sorted. Native chronological input
    /// skips sorting entirely. Ties retain the original arc-piece/row order.
    private static func order(_ rows: inout [Int], scan: OrderScan, layer: (Int) -> Int,
                              sourceOrder: (Int) -> Int?, isCancelled: () -> Bool) -> Bool {
        guard !isCancelled() else { return false }
        guard !scan.alreadyOrdered else { return true }
        var comparisons = 0
        do {
            try rows.sort { a, b in
                comparisons += 1
                if comparisons.isMultiple(of: 4096), isCancelled() { throw CancellationError() }
                let x = layer(a), y = layer(b)
                if x != y { return x < y }
                if scan.complete, let x = sourceOrder(a), let y = sourceOrder(b), x != y { return x < y }
                return a < b
            }
        } catch { return false }
        return !isCancelled()
    }

    private static func validSegment(_ row: [Double]) -> Bool {
        guard row.count >= 12, row.allSatisfy(\.isFinite), row[6] >= 0,
              row[6] < Double(Int32.max), abs(row[7]) < Double(Int32.max),
              abs(row[8]) < Double(Int32.max), abs(row[9]) < Double(Int32.max) else { return false }
        let start = SIMD3<Float>(Float(row[0]), Float(row[1]), Float(row[2]))
        let end = SIMD3<Float>(Float(row[3]), Float(row[4]), Float(row[5]))
        guard allFinite(start), allFinite(end), simd_length_squared(end - start) > 0.00000001 else { return false }
        let type = Int(row[9])
        guard type == 10 || type == 8 || type == 9 else { return false }
        if type == 10 {
            let width = Float(row[10]), height = Float(row[11])
            return width.isFinite && height.isFinite && width > 0 && height > 0
        }
        return true
    }

    /// Exact StudioPreviewFraming printed-bounds rules, including custom-only
    /// fallback and rows with invalid optional attributes outside the first 12
    /// columns. Computing it here removes another O(n) main-actor traversal.
    static func includePrintedBounds(_ row: [Double], ordinary: inout PrintedBounds?, all: inout PrintedBounds?) {
        guard row.count >= 12, row.prefix(12).allSatisfy(\.isFinite), row[9] == 10,
              row[10] > 0, row[11] > 0 else { return }
        let start = SIMD3<Float>(Float(row[0]), Float(row[1]), Float(row[2]))
        let end = SIMD3<Float>(Float(row[3]), Float(row[4]), Float(row[5]))
        let width = Float(row[10]), height = Float(row[11])
        guard allFinite(start), allFinite(end), width.isFinite, height.isFinite,
              simd_length_squared(end - start) > 0.00000001 else { return }
        let minimum = simd_min(start, end) - SIMD3(width / 2, width / 2, height)
        let maximum = simd_max(start, end) + SIMD3(width / 2, width / 2, 0)
        guard allFinite(minimum), allFinite(maximum) else { return }
        func including(_ previous: PrintedBounds?) -> PrintedBounds {
            previous.map { PrintedBounds(minimum: simd_min($0.minimum, minimum), maximum: simd_max($0.maximum, maximum)) }
                ?? PrintedBounds(minimum: minimum, maximum: maximum)
        }
        all = including(all)
        if row[8] != 19 { ordinary = including(ordinary) }
    }
}

private struct Uniforms {
    var mvp: simd_float4x4
    var viewport: SIMD4<Float>
    var parameters: SIMD4<Float>
    var baseColor: SIMD4<Float>
    /// Preview hide masks: x, y = line types 0–31, 32–63; z, w = filament slots 0–31, 32–63.
    var hidden: SIMD4<UInt32>
    /// The camera position (world mm), for the selection rim.
    var eye: SIMD4<Float>
    /// Lay on face: the highlighted plane (normal, distance from origin) …
    var face: SIMD4<Float>
    /// … and (x: 1 on, y: tolerance in mm), x: 2 for Variable layer height's band from z to w (world mm),
    /// or x: 3 for Cut (y, z: upper and lower part kept).
    var faceInfo: SIMD4<Float>
    /// Paint's Section view: world points with xyz·p > w are not drawn.
    var clip: SIMD4<Float> = Uniforms.noClip
    static let noClip = SIMD4<Float>(0, 0, 0, 1e30)
    /// Show Overhang: x 1 on, y the normal's Z limit (desktop's slope.normal_z).
    var slope: SIMD4<Float> = .zero
    var liveWorld: simd_float4x4 = matrix_identity_float4x4
    var liveNormal: simd_float3x3 = matrix_identity_float3x3
}
private struct LineVertex { var position: SIMD4<Float>; var color: SIMD4<Float> }
private struct CachedMesh {
    var objectID: String
    var instanceID: String
    var vertices: [Float]
    var colorIndex: Int
    var volumeType: Int
    var buffer: MTLBuffer
    var wireframe: MTLBuffer?
    var bounds: Bounds
    var volumeID = ""
    var isDisplayProxy = false
    /// Each `pickChunk` triangles' bounds (pick's culling).
    var chunks: [Bounds] = []
}
private struct Bounds {
    var minimum = SIMD3<Float>(repeating: .infinity)
    var maximum = SIMD3<Float>(repeating: -.infinity)
    var valid: Bool { minimum.x <= maximum.x }
    mutating func include(_ point: SIMD3<Float>) { minimum = simd_min(minimum, point); maximum = simd_max(maximum, point) }
    mutating func include(_ other: Bounds) { if other.valid { include(other.minimum); include(other.maximum) } }
    func intersects(origin: SIMD3<Float>, direction: SIMD3<Float>, maximum limit: Float) -> Bool {
        var near: Float = 0, far = limit
        for axis in 0..<3 {
            if abs(direction[axis]) < 0.0000001 {
                if origin[axis] < minimum[axis] || origin[axis] > maximum[axis] { return false }
            } else {
                let a = (minimum[axis] - origin[axis]) / direction[axis]
                let b = (maximum[axis] - origin[axis]) / direction[axis]
                near = max(near, min(a, b)); far = min(far, max(a, b))
                if near > far { return false }
            }
        }
        return true
    }
    static let edges = [(0,1),(1,2),(2,3),(3,0),(4,5),(5,6),(6,7),(7,4),(0,4),(1,5),(2,6),(3,7)]
    func corners(padding: Float) -> [SIMD3<Float>] {
        guard valid else { return [] }
        let lo = minimum - SIMD3(repeating: padding), hi = maximum + SIMD3(repeating: padding)
        return [SIMD3(lo.x, lo.y, lo.z), SIMD3(hi.x, lo.y, lo.z), SIMD3(hi.x, hi.y, lo.z), SIMD3(lo.x, hi.y, lo.z),
                SIMD3(lo.x, lo.y, hi.z), SIMD3(hi.x, lo.y, hi.z), SIMD3(hi.x, hi.y, hi.z), SIMD3(lo.x, hi.y, hi.z)]
    }
}
private func sameStorage<T>(_ lhs: [T], _ rhs: [T]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    return lhs.withUnsafeBufferPointer { a in rhs.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress } }
}
private func allFinite(_ value: SIMD3<Float>) -> Bool { value.x.isFinite && value.y.isFinite && value.z.isFinite }
private func rayTriangle(_ origin: SIMD3<Float>, _ direction: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Float? {
    let edge1 = b - a, edge2 = c - a
    let p = simd_cross(direction, edge2), determinant = simd_dot(edge1, p)
    guard abs(determinant) > 0.0000001 else { return nil }
    let inverse = 1 / determinant, t = origin - a
    let u = simd_dot(t, p) * inverse
    guard u >= 0, u <= 1 else { return nil }
    let q = simd_cross(t, edge1), v = simd_dot(direction, q) * inverse
    guard v >= 0, u + v <= 1 else { return nil }
    let distance = simd_dot(edge2, q) * inverse
    return distance > 0 ? distance : nil
}
/// Triangles per CachedMesh.chunks box.
private let pickChunk = 256

/// The bounds of each run of `pickChunk` triangles (18 floats each).
private func pickChunks(_ vertices: [Float]) -> [Bounds] {
    let triangles = vertices.count / 18
    return vertices.withUnsafeBufferPointer { v in
        (0..<(triangles + pickChunk - 1) / pickChunk).map { chunk in
            var box = Bounds()
            for offset in stride(from: chunk * pickChunk * 18, to: min(triangles, chunk * pickChunk + pickChunk) * 18, by: 6) {
                box.include(SIMD3(v[offset], v[offset + 1], v[offset + 2]))
            }
            return box
        }
    }
}

/// The triangle (float offset) rayTriangle hits nearest, if strictly closer
/// than `limit`; ties go to the lowest offset, as a serial first-strictly-closer
/// scan. Chunk boxes are padded 1e-4 of the scale, far past float rounding, so
/// culling never drops a hit. Many candidates run on all cores (read-only).
private func nearestTriangle(_ vertices: [Float], chunks: [Bounds], origin: SIMD3<Float>, direction: SIMD3<Float>,
                             limit: Float) -> (distance: Float, offset: Int)? {
    let triangles = vertices.count / 18, count = (triangles + pickChunk - 1) / pickChunk
    let reach = 1 + simd_abs(origin).max()
    let candidates = chunks.count != count ? Array(0..<count) : (0..<count).filter { index in
        let box = chunks[index]
        let pad = SIMD3<Float>(repeating: 1e-4 * (reach + max(simd_abs(box.minimum).max(), simd_abs(box.maximum).max())))
        return Bounds(minimum: box.minimum - pad, maximum: box.maximum + pad).intersects(origin: origin, direction: direction, maximum: limit)
    }
    guard !candidates.isEmpty else { return nil }
    // A few chunks: here; dispatch costs more than it saves.
    guard candidates.count > 48 else {
        let found = vertices.withUnsafeBufferPointer { scanChunks($0, candidates[...], triangles, origin, direction, limit) }
        return found.offset >= 0 ? found : nil
    }
    let stripes = min(candidates.count, 2 * ProcessInfo.processInfo.activeProcessorCount)
    let per = (candidates.count + stripes - 1) / stripes
    let lock = NSLock()
    nonisolated(unsafe) var best = (distance: limit, offset: -1)
    DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
        let range = min(candidates.count, stripe * per)..<min(candidates.count, stripe * per + per)
        let found = vertices.withUnsafeBufferPointer { scanChunks($0, candidates[range], triangles, origin, direction, limit) }
        guard found.offset >= 0 else { return }
        lock.lock()
        if found.distance < best.distance || (found.distance == best.distance && found.offset < best.offset) { best = found }
        lock.unlock()
    }
    return best.offset >= 0 ? best : nil
}

/// rayTriangle over `chunks` in order: the nearest hit under `limit` (offset -1: none).
private func scanChunks(_ v: UnsafeBufferPointer<Float>, _ chunks: ArraySlice<Int>, _ triangles: Int,
                        _ origin: SIMD3<Float>, _ direction: SIMD3<Float>, _ limit: Float) -> (distance: Float, offset: Int) {
    var closest = limit, found = -1
    for chunk in chunks {
        for offset in stride(from: chunk * pickChunk * 18, to: min(triangles, chunk * pickChunk + pickChunk) * 18, by: 18) {
            let p0 = SIMD3(v[offset], v[offset + 1], v[offset + 2])
            let p1 = SIMD3(v[offset + 6], v[offset + 7], v[offset + 8])
            let p2 = SIMD3(v[offset + 12], v[offset + 13], v[offset + 14])
            if let distance = rayTriangle(origin, direction, p0, p1, p2), distance < closest { closest = distance; found = offset }
        }
    }
    return (closest, found)
}

/// Compiled viewport pipelines per Metal device (pipeline states are
/// immutable and safe to share between viewports and threads).
final class StudioViewportPipelineCache: @unchecked Sendable {
    struct Pipelines {
        let mesh: MTLRenderPipelineState; let line: MTLRenderPipelineState; let preview: MTLRenderPipelineState
        let thick: MTLRenderPipelineState; let texture: MTLRenderPipelineState; let marker: MTLRenderPipelineState
        /// The selection's silhouette (screen-offset copies, stencil-tested).
        let outline: MTLRenderPipelineState
        var macro: StudioPreviewMacroLighting.Pipelines? = nil
        /// `preview` without colour blending (StudioPreviewStreamRenderer opaque passes).
        var opaquePreview: MTLRenderPipelineState? = nil
        /// `opaquePreview` that skips beads the occlusion test hid (moving frames).
        var listedOpaquePreview: MTLRenderPipelineState? = nil
    }
    static let shared = StudioViewportPipelineCache()
    private let lock = NSLock()
    private var byDevice: [String: Pipelines] = [:]
    /// Legacy: single-sample pipelines.
    func pipelines(for device: MTLDevice, build: () throws -> Pipelines) throws -> Pipelines {
        try pipelines(for: device, sampleCount: 1, build: build)
    }
    /// Per device and raster sample count (the pipelines must match the pass).
    func pipelines(for device: MTLDevice, sampleCount: Int, build: () throws -> Pipelines) throws -> Pipelines {
        lock.lock(); defer { lock.unlock() }
        let key = "\(device.registryID)x\(sampleCount)"
        if let cached = byDevice[key] { return cached }
        let built = try build()
        byDevice[key] = built
        return built
    }
}

/// Rendering-only marker placement. Source coordinates and typed metadata stay
/// unchanged. This exact Metal helper is also exercised by GPU geometry tests.
enum StudioPreviewMarkerGeometry {
    /// Maximum world offset (mm), seam diameter (mm), minimum pixel diameter,
    /// maximum seam diameter (pixels). Other marker sizes retain their style.
    static func parameters(pixelScale: Float) -> SIMD4<Float> {
        SIMD4(0.02, 0.3, 1, 2 * max(pixelScale, 1))
    }

    static let metalSource = """
    float4 preview_marker_clip_measured(float3 point, float3 eye, float4x4 mvp, float maximumOffset, thread float3& actualOffset) {
        actualOffset = float3(0);
        float4 original = mvp * float4(point, 1);
        // Do not pull a clipped/behind-eye source point into the visible scene.
        if (!all(isfinite(original)) || original.w <= 0 || original.z < 0 || original.z > original.w) return original;
        float3 towardEye = eye - point;
        float distance = length(towardEye);
        if (!isfinite(distance) || distance <= 0.000001) return original;
        float offset = min(max(maximumOffset, 0.0), 0.5 * distance);
        float3 moved = point + towardEye * (offset / distance);
        actualOffset = moved - point;
        // Adding a small displacement to a large Float coordinate can round
        // outward beyond the cap. Keep the real representable offset bounded.
        if (length(actualOffset) > offset) {
            moved = point + towardEye * ((offset * 0.99) / distance);
            actualOffset = moved - point;
            if (length(actualOffset) > offset) { actualOffset = float3(0); return original; }
        }
        float4 shifted = mvp * float4(moved, 1);
        if (!all(isfinite(shifted)) || shifted.w <= 0) { actualOffset = float3(0); return original; }
        if (shifted.z < 0) {
            // Clip-space interpolation avoids moving a point across the near plane.
            float fraction = clamp(0.999 * original.z / max(original.z - shifted.z, 0.000000000001), 0.0, 1.0);
            actualOffset *= fraction;
            shifted = mix(original, shifted, fraction);
        }
        return shifted;
    }
    float4 preview_marker_clip(float3 point, float3 eye, float4x4 mvp, float maximumOffset) {
        float3 unusedOffset;
        return preview_marker_clip_measured(point, eye, mvp, maximumOffset, unusedOffset);
    }
    float preview_marker_diameter(float4 clip, float4 viewport, float normalDiameter, float4 style, bool seam) {
        if (!seam) return normalDiameter;
        float projected = style.y * 0.5 * viewport.y * abs(viewport.z) / max(clip.w, 0.0001);
        return clamp(projected, style.z, style.w);
    }
    """
}

private extension StudioViewport.Coordinator {
    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    \(StudioPreviewMarkerGeometry.metalSource)
    struct Uniforms { float4x4 mvp; float4 viewport; float4 parameters; float4 baseColor; uint4 hidden; float4 eye; float4 face; float4 faceInfo; float4 clip; float4 slope; float4x4 liveWorld; float3x3 liveNormal; };
    struct MeshVertex { packed_float3 position; packed_float3 normal; };
    struct LineVertex { float4 position; float4 color; };
    struct PreviewSegment { float4 start; float4 end; float4 materialSlot; float4 feature; float4 info; float4 values; };
    // Desktop's range colours (BaseRenderer::Range_Colors), lowest value first.
    constant float3 rangeColors[10] = { float3(1.0, 0.0, 1.0), float3(1.0, 0.333, 0.663), float3(0.996, 0.529, 0.471),
        float3(1.0, 0.722, 0.278), float3(1.0, 0.851, 0.145), float3(1.0, 1.0, 0.0), float3(0.847, 1.0, 0.0),
        float3(0.678, 1.0, 0.016), float3(0.463, 1.0, 0.004), float3(0.0, 1.0, 0.0) };
    float3 range_color(float value, float2 range) {
        float span = range.y - range.x;
        float t = span > 0.000001 ? clamp((value - range.x) / span, 0.0, 1.0) * 9.0 : 0.0;
        int low = min(int(t), 9), high = min(low + 1, 9);
        return mix(rangeColors[low], rangeColors[high], t - float(low));
    }
    struct Raster { float4 position [[position]]; float3 normal; float4 color; float3 world; };
    vertex Raster mesh_vertex(uint id [[vertex_id]], const device MeshVertex* vertices [[buffer(0)]], constant Uniforms& u [[buffer(1)]]) {
        Raster out;
        out.position = u.mvp * float4(float3(vertices[id].position), 1);
        float3 normal = float3(vertices[id].normal);
        normal = u.liveNormal * normal;
        out.normal = dot(normal, normal) > 0.000001 ? normalize(normal) : float3(0,0,1);
        out.color = u.baseColor;
        out.world = (u.liveWorld * float4(float3(vertices[id].position), 1)).xyz;
        // parameters.w: bit 1 = over the plate edge (orange, as desktop).
        if (u.parameters.w > 1.5) out.color.rgb = mix(out.color.rgb, float3(1.0,0.55,0.18), 0.55);
        return out;
    }
    fragment float4 mesh_fragment(Raster in [[stage_in]], constant Uniforms& u [[buffer(1)]], constant float* tint [[buffer(2)]]) {
        if (dot(u.clip.xyz, in.world) > u.clip.w) discard_fragment();
        float3 n = normalize(in.normal);
        float diffuse = max(dot(n, normalize(float3(0.35,-0.45,0.82))), 0.0);
        float fill = max(dot(n, normalize(float3(-0.6,0.2,0.5))), 0.0);
        float light = 0.36 + 0.52 * diffuse + 0.12 * fill;
        float3 color = in.color.rgb * light;
        // Reflected light reveals the shape of dark filament against the bed.
        float luma = dot(in.color.rgb, float3(0.2126, 0.7152, 0.0722));
        float reflected = (1.0 - smoothstep(0.12, 0.36, luma)) * (0.055 + 0.12 * diffuse);
        color += float3(reflected);
        // Desktop's Show Overhang (gouraud.fs slope): the plate contact light
        // blue, faces past the support angle half red.
        if (u.slope.x > 0.5) {
            if (abs(in.world.z) < 0.1) color = float3(0.73, 1.0, 1.0) * light;
            else if (n.z < u.slope.y - 0.0001) color = color * 0.5 + float3(0.78, 0.0, 0.0) * 0.5 * light;
        }
        // parameters.w: bit 0 = selected. No tint (the filament keeps its
        // colour): a soft neutral rim toward the edges; the silhouette pass
        // (outline_vertex) draws the dark and white line round it.
        float w = u.parameters.w;
        if (w > 0.5 && (w < 1.5 || w > 2.5)) {
            float3 toEye = u.eye.xyz - in.world;
            float3 v = dot(toEye, toEye) > 0.000001 ? normalize(toEye) : float3(0,0,1);
            float rim = pow(1.0 - abs(dot(n, v)), 3.0);
            color = mix(color, float3(1.0), 0.30 * rim);
            // Variable layer height: thinner than the process height blue, thicker amber.
            if (tint[0] > 0.5) {
                float t = (in.world.z - tint[1]) / max(tint[2], 0.001);
                if (t >= 0.0 && t <= 1.0) {
                    float h = tint[4 + min(int(t * 128.0), 127)], base = tint[3];
                    float3 neutral = float3(0.70,0.72,0.75);
                    float3 heat = h <= base ? mix(float3(0.28,0.58,1.0), neutral, h / base)
                                            : mix(neutral, float3(1.0,0.60,0.25), (h - base) / (1.0 - base));
                    color = mix(color, heat, 0.6);
                }
            }
            // Support painting: faces overhanging past the angle, in coral.
            if (u.faceInfo.x > 3.5) {
                if (n.z < u.faceInfo.y) color = mix(color, float3(1.0,0.48,0.36), 0.6);
            // Cut: the upper part blue, the lower amber; a side not kept is dimmed.
            } else if (u.faceInfo.x > 2.5) {
                bool upper = dot(u.face.xyz, in.world) - u.face.w >= 0.0;
                bool kept = upper ? u.faceInfo.y > 0.5 : u.faceInfo.z > 0.5;
                color = kept ? mix(color, upper ? float3(0.45,0.72,1.0) : float3(1.0,0.78,0.42), 0.45) : mix(color, float3(0.2), 0.65);
            // Variable layer height: the brush's edit area, in warm white.
            } else if (u.faceInfo.x > 1.5) {
                if (in.world.z >= u.faceInfo.z && in.world.z <= u.faceInfo.w) color = mix(color, float3(1.0,0.86,0.52), 0.55);
            // Lay on face: the flat face under the pointer, in blue.
            } else if (u.faceInfo.x > 0.5 && abs(dot(u.face.xyz, in.world) - u.face.w) < u.faceInfo.y &&
                abs(dot(n, u.face.xyz)) > 0.97) {
                color = mix(color, float3(0.30,0.60,1.0), 0.75);
            }
        }
        return float4(color, in.color.a);
    }
    // The selection's silhouette: the mesh shifted `offset` pixels on screen,
    // a hair toward the eye so it isn't lost where the object meets the bed.
    vertex Raster outline_vertex(uint id [[vertex_id]], const device MeshVertex* vertices [[buffer(0)]],
                                 constant Uniforms& u [[buffer(1)]], constant float2& offset [[buffer(2)]]) {
        Raster out;
        out.position = u.mvp * float4(float3(vertices[id].position), 1);
        out.position.xy += offset * 2.0 / u.viewport.xy * out.position.w;
        out.position.z -= 0.000002 * out.position.w;
        out.normal = float3(0,0,1); out.color = u.baseColor; out.world = float3(vertices[id].position);
        return out;
    }
    fragment float4 outline_fragment(Raster in [[stage_in]], constant Uniforms& u [[buffer(1)]]) {
        if (dot(u.clip.xyz, in.world) > u.clip.w) discard_fragment();
        return in.color;
    }
    vertex Raster line_vertex(uint id [[vertex_id]], const device LineVertex* vertices [[buffer(0)]], constant Uniforms& u [[buffer(1)]]) {
        Raster out;
        out.position = u.mvp * vertices[id].position;
        out.position.z -= 0.0000002 * out.position.w;
        out.normal = float3(0,0,1); out.color = vertices[id].color; out.world = float3(0);
        return out;
    }
    fragment float4 line_fragment(Raster in [[stage_in]]) { return in.color; }
    // Clip the centerline before perspective division and screen-space extrusion.
    // This retains the visible part of long bed lines that cross the near/eye planes.
    bool clip_thick_line_plane(thread float4& pa, thread float4& pb, float da, float db) {
        if (da < 0 && db < 0) return false;
        if ((da < 0) != (db < 0)) {
            float denominator = da - db;
            if (!isfinite(denominator) || denominator == 0) return false;
            float4 crossing = mix(pa, pb, da / denominator);
            if (!all(isfinite(crossing))) return false;
            if (da < 0) pa = crossing; else pb = crossing;
        }
        return true;
    }
    // A line as a screen-space quad `width` pixels wide (one instance per line).
    vertex Raster thick_vertex(uint id [[vertex_id]], uint line [[instance_id]], const device LineVertex* vertices [[buffer(0)]],
                               constant Uniforms& u [[buffer(1)]], constant float& width [[buffer(2)]]) {
        Raster out; out.normal = float3(0,0,1); out.world = float3(0);
        // Rejected instances collapse outside Metal's clip volume.
        out.position = float4(2,2,2,1);
        LineVertex a = vertices[line * 2], b = vertices[line * 2 + 1];
        out.color = a.color;
        float4 pa = u.mvp * a.position, pb = u.mvp * b.position;
        if (!all(isfinite(pa)) || !all(isfinite(pb)) ||
            !all(isfinite(u.viewport.xy)) || any(u.viewport.xy <= 0) || !isfinite(width) || width <= 0) return out;
        // Metal's visible depth begins at clip.z == 0. The positive-w plane
        // also makes division safe for unusual finite projection inputs.
        if (!clip_thick_line_plane(pa, pb, pa.z, pb.z) ||
            !clip_thick_line_plane(pa, pb, pa.w - 0.0001, pb.w - 0.0001) || pa.w <= 0 || pb.w <= 0) return out;
        float2 half_size = u.viewport.xy * 0.5;
        float2 direction = (pb.xy / pb.w - pa.xy / pa.w) * half_size;
        float span = length(direction);
        if (!isfinite(span) || span <= 0.0001) return out;
        direction /= span;
        float2 side = float2(-direction.y, direction.x) * (width * 0.5) / half_size;
        const int ends[6] = {0, 0, 1, 1, 0, 1};
        const float signs[6] = {-1, 1, -1, -1, 1, 1};
        float4 p = ends[id] == 0 ? pa : pb;
        out.position = float4(p.xy + side * signs[id] * p.w, p.z - 0.0000002 * p.w, p.w);
        return out;
    }
    struct TexturedVertex { float4 position; float4 uv; };
    struct TexturedRaster { float4 position [[position]]; float2 uv; };
    vertex TexturedRaster texture_vertex(uint id [[vertex_id]], const device TexturedVertex* vertices [[buffer(0)]],
                                         constant Uniforms& u [[buffer(1)]]) {
        TexturedRaster out;
        out.position = u.mvp * vertices[id].position;
        out.uv = vertices[id].uv.xy;
        return out;
    }
    fragment float4 texture_fragment(TexturedRaster in [[stage_in]], texture2d<float> image [[texture(0)]]) {
        constexpr sampler smooth(filter::linear, mip_filter::linear, address::clamp_to_edge);
        float4 c = image.sample(smooth, in.uv);
        // The image is premultiplied; the pipeline blends straight alpha.
        return c.a > 0.0001 ? float4(c.rgb / c.a, c.a) : float4(0);
    }
    bool preview_masked(float value, uint low, uint high) {
        if (value < 0 || value >= 64) return false;
        uint bit = uint(value);
        return ((bit < 32 ? low >> bit : high >> (bit - 32)) & 1u) != 0;
    }
    static inline Raster preview_vertex_body(uint vertexID, uint instanceID, const device PreviewSegment* segments,
                                             constant Uniforms& u, const device float4* beadVertices,
                                             const device float4* materialColors, constant float2& range, constant uint2& visible,
                                             bool thin = false) {
        const PreviewSegment segment = segments[instanceID];
        Raster out; out.normal = float3(0,0,1); out.world = float3(0);
        bool travel = segment.info.z < 0.5;
        bool travelPass = u.parameters.z > 0.5;
        if (travel != travelPass) { out.position = float4(2,2,2,1); out.color = float4(0); return out; }
        if (!travel) {
            // Hidden line types and filaments are skipped like the travel pass.
            if (preview_masked(segment.materialSlot.y, u.hidden.x, u.hidden.y) ||
                preview_masked(segment.materialSlot.x, u.hidden.z, u.hidden.w)) {
                out.position = float4(2,2,2,1); out.color = float4(0); return out;
            }
            float3 direction = normalize(segment.end.xyz - segment.start.xyz);
            float3 right = float3(direction.y, -direction.x, 0);
            // A vertical custom extrusion needs a stable cross-section basis.
            right = dot(right, right) > 0.000001 ? normalize(right) : float3(1,0,0);
            float3 up = normalize(cross(right, direction));
            float halfWidth = 0.5 * segment.info.x, halfHeight = 0.5 * segment.info.w;
            float4 unit = beadVertices[vertexID];
            // Consecutive extrusions of one path meet on their bisecting plane,
            // so a curved wall reads as one continuous filament (desktop draws
            // a path as one tube), not capped pieces. Sharp turns (over 60°),
            // ends and neighbours outside the drawn range keep a square end.
            bool atStart = unit.z < 0.5, joined = false;
            if (atStart ? instanceID > visible.x : instanceID + 1 < visible.y) {
                const PreviewSegment next = segments[atStart ? instanceID - 1 : instanceID + 1];
                float3 shared = atStart ? next.end.xyz : next.start.xyz;
                float3 here = atStart ? segment.start.xyz : segment.end.xyz;
                float3 along = next.end.xyz - next.start.xyz;
                if (next.info.z >= 0.5 && all(abs(shared - here) < 0.0005) && dot(along, along) > 1e-12) {
                    float3 tangent = normalize(normalize(along) + direction);
                    float turn = dot(tangent, direction);
                    float3 side = float3(tangent.y, -tangent.x, 0);
                    if (turn > 0.866 && dot(side, side) > 0.000001) {
                        right = normalize(side) / turn;
                        up = normalize(cross(normalize(side), tangent));
                        joined = true;
                    }
                }
            }
            // LegacyRenderer places the nozzle path at the bead top. For a
            // planar layer this spans [path.z - height, path.z], in world mm.
            float3 center = mix(segment.start.xyz, segment.end.xyz, unit.z) - halfHeight * up;
            // An open end shades round, like extruded filament, instead of a
            // dark flat octagon: its rim shares the sides' normals and only its
            // centre faces along the path. (Its shape is unchanged, so it never
            // overlaps a neighbour.) A joined end stays inside the path.
            bool tipCenter = unit.w != 0 && !joined && unit.x == 0 && unit.y == 0;
            float3 position = center + halfWidth * unit.x * right + halfHeight * unit.y * up;
            right = normalize(right);
            out.position = u.mvp * float4(position, 1);
            // Far out a bead is a few pixels wide and its rounded top shades as
            // light and dark stripes (the moiré): there the top flattens out,
            // fully below 2 px, not at all above 6 px (viewport.z = projection y scale).
            float pixels = segment.info.x * 0.5 * u.viewport.y * u.viewport.z / max(out.position.w, 0.0001);
            float flatten = 1.0 - smoothstep(2.0, 6.0, pixels);
            float2 section = float2(unit.x / halfWidth, unit.y / halfHeight);
            if (unit.y > 0.01) section.x *= 1.0 - flatten;
            // A thin moving bead has 4 sides: its side corners lean up like the
            // octagon's flattened upper corners, so walls keep their brightness.
            if (thin && unit.w == 0 && abs(unit.y) < 0.01) section.y += 0.8 * flatten * abs(section.x);
            out.normal = unit.w != 0 && (joined || tipCenter) ? unit.w * direction : normalize(section.x * right + section.y * up);
            // Desktop's Gouraud specular: independent of filament albedo, so
            // dark materials retain shape. Use the already flattened normal
            // at small bead widths to avoid reintroducing striped highlights.
            float3 towardEye = u.eye.xyz - position;
            float eyeLength = length(towardEye);
            if (u.parameters.x < 0.5 && eyeLength > 0.0001) {
                float3 lightDirection = normalize(float3(0.35,-0.45,0.82));
                float reflected = max(dot(towardEye / eyeLength, reflect(-lightDirection, out.normal)), 0.0);
                out.world.x = 0.075 * pow(reflected, 20.0); // desktop 0.125 * 0.6, shininess 20
            }
            float slot = segment.materialSlot.x;
            uint colorIndex = slot >= 0 && slot < u.viewport.w ? uint(slot) : uint(u.viewport.w);
            // parameters.x: 0 filament, 1 line type, 2-9 ranges, 10 object.
            float mode = u.parameters.x;
            if (mode < 0.5) {
                out.color = materialColors[colorIndex];
            } else if (mode < 1.5) {
                out.color = segment.feature;
            } else if (mode > 9.5) {
                uint rgb = segment.start.w > 1.0 ? uint(segment.start.w) : 0x949CA6u;
                out.color = float4(float3(rgb >> 16, (rgb >> 8) & 255u, rgb & 255u) / 255.0, 1.0);
            } else {
                float value = mode < 2.5 ? segment.info.w : mode < 3.5 ? segment.info.x : mode < 4.5 ? segment.values.x :
                    mode < 5.5 ? segment.values.y : mode < 6.5 ? segment.values.z : mode < 7.5 ? segment.values.w :
                    mode < 8.5 ? segment.materialSlot.z : segment.info.z - 1.0;
                out.color = float4(range_color(value, range), 1);
            }
            // Every drawn layer keeps its legend colour (desktop dims nothing by default).
            return out;
        }
        // Travel is an unlit one-pixel translucent line, rendered in a separate
        // depth-read-only pass using the same source segment buffer.
        float4 a = u.mvp * segment.start, b = u.mvp * segment.end;
        // Retain the visible portion when zoom/orbit puts one endpoint behind
        // the eye. Clip before dividing, as for the bed/grid thick lines.
        if (!all(isfinite(a)) || !all(isfinite(b)) ||
            !clip_thick_line_plane(a, b, a.z, b.z) ||
            !clip_thick_line_plane(a, b, a.w - 0.0001, b.w - 0.0001) || a.w <= 0 || b.w <= 0) {
            out.position = float4(2,2,2,1); out.color = float4(0); return out;
        }
        float2 pixelDirection = (b.xy / b.w - a.xy / a.w) * u.viewport.xy;
        float lengthPixels = length(pixelDirection);
        float2 perpendicular = lengthPixels > 0.001 ? float2(-pixelDirection.y, pixelDirection.x) / lengthPixels : float2(0,1);
        constexpr uint endpoints[6] = {0,1,1,0,1,0};
        constexpr float signs[6] = {-1,-1,1,-1,1,1};
        float4 clip = endpoints[vertexID] == 0 ? a : b;
        clip.xy += perpendicular * signs[vertexID] / u.viewport.xy * clip.w;
        out.position = clip;
        // parameters.w: bit 1 travel shown, bit 2 wipes (move type 9, desktop's yellow) shown.
        bool wipe = segment.materialSlot.w > 8.5;
        uint shown = uint(u.parameters.w + 0.5);
        if ((wipe && (shown & 2u) == 0) || (!wipe && (shown & 1u) == 0)) { out.position = float4(2,2,2,1); out.color = float4(0); return out; }
        out.color = wipe ? float4(1.0,1.0,0.0,0.85) : float4(0.55,0.65,0.75,0.28);
        return out;
    }
    vertex Raster preview_vertex(uint vertexID [[vertex_id]], uint instanceID [[instance_id]],
                                  const device PreviewSegment* segments [[buffer(0)]], constant Uniforms& u [[buffer(1)]],
                                  const device float4* beadVertices [[buffer(2)]],
                                  const device float4* materialColors [[buffer(3)]],
                                  constant float2& range [[buffer(4)]],
                                  constant uint2& visible [[buffer(5)]]) {
        return preview_vertex_body(vertexID, instanceID, segments, u, beadVertices, materialColors, range, visible);
    }
    // Moving frames: the same bead shader reading its bead from a compacted,
    // source-ordered list of the beads the occlusion test found visible
    // (instanceID includes the list's start, the draw's baseInstance).
    // Joins still read the bead's real neighbours; beads outside this frame's
    // layers (a list from the last frame) are skipped. thin: a 4-sided bead.
    vertex Raster preview_vertex_listed(uint vertexID [[vertex_id]], uint instanceID [[instance_id]],
                                         const device PreviewSegment* segments [[buffer(0)]], constant Uniforms& u [[buffer(1)]],
                                         const device float4* beadVertices [[buffer(2)]],
                                         const device float4* materialColors [[buffer(3)]],
                                         constant float2& range [[buffer(4)]],
                                         constant uint2& visible [[buffer(5)]],
                                         const device uint* list [[buffer(6)]], constant uint& thin [[buffer(7)]]) {
        uint bead = list[instanceID];
        if (bead < visible.x || bead >= visible.y) {
            Raster out; out.normal = float3(0,0,1); out.world = float3(0);
            out.position = float4(2,2,2,1); out.color = float4(0); return out;
        }
        return preview_vertex_body(vertexID, bead, segments, u, beadVertices, materialColors, range, visible, thin != 0);
    }
    struct MarkerPoint { float4 position; float4 color; };
    // A marker as a round screen-space dot `size` pixels across; `mask` has a bit per shown move type.
    vertex Raster marker_vertex(uint id [[vertex_id]], uint index [[instance_id]], const device MarkerPoint* points [[buffer(0)]],
                                constant Uniforms& u [[buffer(1)]], constant float& size [[buffer(2)]], constant uint& mask [[buffer(3)]],
                                constant float4& style [[buffer(4)]]) {
        Raster out; out.normal = float3(0,0,1);
        MarkerPoint point = points[index];
        uint type = uint(point.position.w + 0.5);
        float4 clip = preview_marker_clip(point.position.xyz, u.eye.xyz, u.mvp, style.x);
        if (((mask >> type) & 1u) == 0 || clip.w <= 0) { out.position = float4(2,2,2,1); out.color = float4(0); out.world = float3(0); return out; }
        const float2 corners[6] = {float2(-1,-1), float2(1,-1), float2(1,1), float2(-1,-1), float2(1,1), float2(-1,1)};
        float2 corner = corners[id];
        float diameter = preview_marker_diameter(clip, u.viewport, size, style, type == 3);
        clip.xy += corner * diameter / u.viewport.xy * clip.w;
        out.position = clip; out.color = point.color; out.world = float3(corner, 0);
        return out;
    }
    fragment float4 marker_fragment(Raster in [[stage_in]]) {
        if (length(in.world.xy) > 1.0) discard_fragment();
        return in.color;
    }
    float3 preview_readable_dark(float3 albedo, float3 shaded, float surfaceKey) {
        float hi = max(albedo.r, max(albedo.g, albedo.b));
        float lo = min(albedo.r, min(albedo.g, albedo.b));
        float saturation = hi > 0.00001 ? (hi - lo) / hi : 0.0;
        float dark = 1.0 - smoothstep(0.035, 0.12, hi);
        float neutral = 1.0 - smoothstep(0.035, 0.12, saturation);
        // Preserve surface contrast as the close-up pass blends reconstructed normals.
        float displayLight = dark * neutral * (0.02 + 0.12 * clamp(surfaceKey, 0.0, 1.0));
        return shaded + float3(displayLight);
    }
    fragment float4 preview_fragment(Raster in [[stage_in]], constant Uniforms& u [[buffer(1)]]) {
        if (u.parameters.z > 0.5) return in.color;
        float3 normal = normalize(in.normal);
        // Half-Lambert key over a 0.40 ambient: a bead's top shows its legend
        // colour (about 0.98), sides away from the light stay readable (about
        // 0.58) and the contrast that fed the moiré is gone.
        float key = dot(normal, normalize(float3(0.35,-0.45,0.82))) * 0.5 + 0.5;
        float fill = max(dot(normal, normalize(float3(-0.6,0.2,0.5))), 0.0);
        float light = 0.40 + 0.60 * key + 0.06 * fill;
        float3 shaded = min(in.color.rgb * light + in.world.x, float3(1.0));
        if (u.parameters.x < 1.5 && in.color.a >= 0.9999)
            shaded = preview_readable_dark(in.color.rgb, shaded, max(2.0 * key - 1.0, 0.0));
        return float4(shaded, in.color.a);
    }
    """
}

/// Original eight-sided bead with center-fan caps. Keep the established
/// rasterization/depth behavior while sharing the immutable mesh factory.
enum StudioPreviewBeadGeometry {
    struct Mesh: Sendable {
        let vertices: [SIMD4<Float>]
        let indices: [UInt16]
    }
    static let ring: [SIMD2<Float>] = [SIMD2(1, 0), SIMD2(0.70710678, 0.70710678),
        SIMD2(0, 1), SIMD2(-0.70710678, 0.70710678), SIMD2(-1, 0),
        SIMD2(-0.70710678, -0.70710678), SIMD2(0, -1), SIMD2(0.70710678, -0.70710678)]
    static let octagonal: Mesh = {
        let ring = Self.ring
        var vertices: [SIMD4<Float>] = []
        var indices: [UInt16] = []
        for end in 0...1 {
            vertices += ring.map { SIMD4($0.x, $0.y, Float(end), 0) }
        }
        for i in 0..<8 {
            let a = UInt16(i), b = UInt16((i + 1) % 8)
            indices += [a, a + 8, b + 8, a, b + 8, b]
        }
        for end in 0...1 {
            let center = UInt16(vertices.count)
            let normal: Float = end == 0 ? -1 : 1
            vertices.append(SIMD4(0, 0, Float(end), normal))
            vertices += ring.map { SIMD4($0.x, $0.y, Float(end), normal) }
            for i in 0..<8 {
                let a = center + 1 + UInt16(i), b = center + 1 + UInt16((i + 1) % 8)
                // right × up points against the extrusion direction.
                indices += end == 0 ? [center, a, b] : [center, b, a]
            }
        }
        return Mesh(vertices: vertices, indices: indices)
    }()
    /// Moving frames only: a line under 4 pixels wide as a 4-sided bead on the
    /// octagon's side, top and bottom corners (indices into `octagonal`'s
    /// vertices): its sides first, then its caps, like the octagon.
    static let thinIndices: [UInt16] = {
        var indices: [UInt16] = []
        for i in stride(from: 0, to: 8, by: 2) {
            let a = UInt16(i), b = UInt16((i + 2) % 8)
            indices += [a, a + 8, b + 8, a, b + 8, b]
        }
        for end in 0...1 {
            let center = UInt16(16 + end * 9)
            for i in stride(from: 0, to: 8, by: 2) {
                let a = center + 1 + UInt16(i), b = center + 1 + UInt16((i + 2) % 8)
                indices += end == 0 ? [center, a, b] : [center, b, a]
            }
        }
        return indices
    }()
    /// The moving-camera bead: the octagonal bead's eight sides without its end
    /// caps (16 triangles instead of 32), so it shades exactly like the bead.
    static let moving: Mesh = {
        let full = octagonal
        return Mesh(vertices: Array(full.vertices.prefix(16)), indices: Array(full.indices.prefix(48)))
    }()
}

// Internal streaming prototype shares the exact production shader and ABI.
// No ordinary viewport path calls it; the small-preview path stays intact.
extension StudioViewport.Coordinator {
    static var previewStreamShaderSource: String { shaderSource }
    static func previewStreamUniforms(device: MTLDevice, style: StudioPreviewStreamStyle, travel: Bool) -> MTLBuffer? {
        let shading = travel || !(style.shadingScale > 0 && style.shadingScale <= 1) ? 1 : style.shadingScale
        var uniforms = Uniforms(mvp: style.mvp,
            viewport: SIMD4(Float(style.width) / shading, Float(style.height) / shading, style.projectionY, Float(max(0, style.palette.count - 1))),
            parameters: SIMD4(Float(style.mode.rawValue), Float(style.top), travel ? 1 : 0,
                travel ? (style.travel ? 1 : 0) + (style.markers.contains(StudioPreviewMarker.wipe.rawValue) ? 2 : 0) : 0),
            baseColor: .zero, hidden: style.hidden, eye: SIMD4(style.eye, 1), face: .zero, faceInfo: .zero)
        return withUnsafePointer(to: &uniforms) {
            device.makeBuffer(bytes: $0, length: MemoryLayout<Uniforms>.stride, options: .storageModeShared)
        }
    }
}

#if targetEnvironment(simulator)
// Read-only simulator test access to the exact production shader and buffer ABI.
// This creates isolated test buffers; it never creates or changes a viewport.
extension StudioViewport.Coordinator {
    static var thickLineTestShaderSource: String { shaderSource }
    // Read-only simulator qualification of the actual hosted coordinator.
    // No frame creation, source override or startup bypass is provided here.
    var previewStreamTestTexture: MTLTexture? { streamPresentation?.frame?.texture }
    var previewStreamTestSource: UUID? { streamPresentation?.frame?.source }
    var previewStreamTestInputSource: UUID? { streamSource?.identity }
    var previewStreamTestQueue: MTLCommandQueue? { queue }
    var previewStreamTestPendingCommands: Int { streamPresentation?.renderer.statistics.pending ?? 0 }
    var previewStreamTestRetiring: Bool { previewResourcesSuspended }
    var previewStreamTestRetirementWitnesses: [AnyObject] { streamPresentation?.renderer.retirementResourceWitnesses ?? [] }
    var previewCameraTestState: (target: SIMD3<Float>, distance: Float, automatic: Bool) {
        (target, distance, resizeFitIncludesPlate != nil)
    }
    var previewCameraTestInsets: UIEdgeInsets { previewOcclusion }
    func previewTestZoom(by factor: Float, toward point: CGPoint) { zoom(by: factor, toward: point) }
    var previewStreamTestResources: (meshBytes: Int, frame: StudioPreviewStreamRenderer.Statistics?) {
        (meshCache.values.reduce(0) { $0 + $1.buffer.length + ($1.wireframe?.length ?? 0) }, streamPresentation?.frame?.statistics)
    }


    /// Exercise the production bead vertex/fragment and exact uniform ABI.
    static func previewBeadTestBuffers(device: MTLDevice, segments: [StudioPreparedPreviewDraw.Segment],
                                      palette: [SIMD4<Float>], mvp: simd_float4x4, viewport: SIMD4<Float>,
                                      mode: StudioPreviewColorMode, eye: SIMD3<Float>, hidden: SIMD4<UInt32> = .zero)
        -> (segments: MTLBuffer, uniforms: MTLBuffer, palette: MTLBuffer, range: MTLBuffer)? {
        var uniforms = Uniforms(mvp: mvp, viewport: SIMD4(viewport.x, viewport.y, viewport.z, Float(max(0, palette.count - 1))),
            parameters: SIMD4(Float(mode.rawValue), 0, 0, 0), baseColor: .zero,
            hidden: hidden, eye: SIMD4(eye, 1), face: .zero, faceInfo: .zero)
        var range = SIMD2<Float>(0, 200)
        func buffer<Value>(_ value: inout Value) -> MTLBuffer? {
            withUnsafePointer(to: &value) {
                device.makeBuffer(bytes: $0, length: MemoryLayout<Value>.stride, options: .storageModeShared)
            }
        }
        func arrayBuffer<Value>(_ values: [Value]) -> MTLBuffer? {
            values.withUnsafeBufferPointer {
                guard let base = $0.baseAddress, !$0.isEmpty else { return nil }
                return device.makeBuffer(bytes: base, length: $0.count * MemoryLayout<Value>.stride, options: .storageModeShared)
            }
        }
        guard let segmentBuffer = arrayBuffer(segments), let uniformBuffer = buffer(&uniforms),
              let paletteBuffer = arrayBuffer(palette), let rangeBuffer = buffer(&range) else { return nil }
        return (segmentBuffer, uniformBuffer, paletteBuffer, rangeBuffer)
    }

    /// Isolated shell buffers using the production mesh shader/uniform ABI.
    /// This creates no viewport and cannot alter a mounted coordinator.
    static func previewShellTestBuffers(device: MTLDevice, vertices: [Float], color: SIMD4<Float>)
        -> (vertices: MTLBuffer, uniforms: MTLBuffer, tint: MTLBuffer)? {
        var uniforms = Uniforms(mvp: matrix_identity_float4x4, viewport: SIMD4(128, 128, 1, 0),
            parameters: .zero, baseColor: color, hidden: .zero, eye: .zero, face: .zero, faceInfo: .zero)
        let tint = [Float](repeating: 0, count: Self.layerTintSamples + 4)
        guard let vertexBuffer = vertices.withUnsafeBufferPointer({ p in
            p.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: p.count * MemoryLayout<Float>.stride, options: .storageModeShared) }
        }), let uniformBuffer = withUnsafeBytes(of: &uniforms, { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }),
        let tintBuffer = tint.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else { return nil }
        return (vertexBuffer, uniformBuffer, tintBuffer)
    }

    /// The production travel vertex, including its real segment/uniform ABI.
    static func previewTravelTestBuffers(device: MTLDevice, start: SIMD4<Float>, end: SIMD4<Float>, wipe: Bool = false)
        -> (segments: MTLBuffer, uniforms: MTLBuffer, dummy: MTLBuffer)? {
        var segment = StudioPreparedPreviewDraw.Segment(start: start, end: end,
            materialSlot: SIMD4(0, 0, 0, wipe ? 9 : 8), feature: .zero, info: .zero, values: .zero)
        var uniforms = Uniforms(mvp: matrix_identity_float4x4, viewport: SIMD4(128, 128, 1, 0),
            parameters: SIMD4(0, 0, 1, wipe ? 2 : 1), baseColor: .zero, hidden: .zero,
            eye: .zero, face: .zero, faceInfo: .zero)
        func buffer<Value>(_ value: inout Value) -> MTLBuffer? {
            withUnsafePointer(to: &value) {
                device.makeBuffer(bytes: $0, length: MemoryLayout<Value>.stride, options: .storageModeShared)
            }
        }
        guard let segments = buffer(&segment), let uniformBuffer = buffer(&uniforms),
              let dummy = device.makeBuffer(length: 16, options: .storageModeShared) else { return nil }
        return (segments, uniformBuffer, dummy)
    }

    static func thickLineTestBuffers(device: MTLDevice, start: SIMD4<Float>, end: SIMD4<Float>,
                                     color: SIMD4<Float>, endColor: SIMD4<Float>? = nil,
                                     mvp: simd_float4x4, viewport: SIMD2<Float>, width: Float)
        -> (vertices: MTLBuffer, uniforms: MTLBuffer, width: MTLBuffer)? {
        let vertices = [LineVertex(position: start, color: color),
                        LineVertex(position: end, color: endColor ?? color)]
        var uniforms = Uniforms(mvp: mvp, viewport: SIMD4(viewport.x, viewport.y, 1, 0),
                                parameters: .zero, baseColor: color, hidden: .zero,
                                eye: .zero, face: .zero, faceInfo: .zero)
        var lineWidth = width
        let vertexBuffer = vertices.withUnsafeBufferPointer { values in
            device.makeBuffer(bytes: values.baseAddress!, length: values.count * MemoryLayout<LineVertex>.stride,
                              options: .storageModeShared)
        }
        func buffer<Value>(_ value: inout Value) -> MTLBuffer? {
            withUnsafePointer(to: &value) {
                device.makeBuffer(bytes: $0, length: MemoryLayout<Value>.stride, options: .storageModeShared)
            }
        }
        guard let vertexBuffer, let uniformBuffer = buffer(&uniforms), let widthBuffer = buffer(&lineWidth) else { return nil }
        return (vertexBuffer, uniformBuffer, widthBuffer)
    }
}
#endif
