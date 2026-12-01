import XCTest
import SwiftUI
import UIKit
@testable import Studio

#if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
@MainActor final class StudioWorkspaceTelemetryTests: XCTestCase {
    func testActualWorkspaceRootSkipsTelemetryWhileMountedDeviceBadgeStaysLive() async throws {
        let mounted = try await MountedWorkspace()
        defer { mounted.close() }
        await wait(diagnostic: { mounted.diagnostic("workspace.device") }) {
            mounted.presented("workspace.device") == "printer online"
        }
        try await Task.sleep(for: .milliseconds(250))
        let rootBodies = mounted.rootBodies, ancestorBodies = mounted.ancestor.bodies

        for (index, state) in ["PAUSE", "RUNNING", "PAUSE", "RUNNING"].enumerated() {
            mounted.transport.emit(state: state, progress: index + 2)
            await wait(diagnostic: { mounted.diagnostic("workspace.device") }) {
                mounted.device.statusIsFresh && mounted.device.snapshot?.state == state
            }
            XCTAssertTrue(mounted.device.statusIsFresh, mounted.diagnostic("workspace.device"))
            XCTAssertEqual(mounted.device.snapshot?.state, state, mounted.diagnostic("workspace.device"))
            let badge = state == "PAUSE" ? "printer needs attention" : "printer online"
            await wait(diagnostic: { mounted.diagnostic("workspace.device") }) {
                mounted.presented("workspace.device") == badge
            }
            XCTAssertEqual(mounted.rootBodies, rootBodies, "The actual StudioView root must not redraw for LAN reports")
        }
        XCTAssertGreaterThan(mounted.ancestor.bodies, ancestorBodies,
                             "The real root must also stay unchanged when its observing ancestor receives telemetry")

        // Expire both read models, then let only the synthetic controller
        // regain freshness. The tab's controller subscription must stay live.
        mounted.clock.uptime += 31
        mounted.device.checkFreshness()
        await wait(diagnostic: { mounted.diagnostic("workspace.device") }) {
            mounted.presented("workspace.device") == "printer offline"
        }
        mounted.api.report = mounted.report()
        await mounted.controller.refresh()
        await wait(diagnostic: { mounted.diagnostic("workspace.device") }) {
            mounted.presented("workspace.device") == "printer online"
        }
        XCTAssertEqual(mounted.rootBodies, rootBodies)
        mounted.controller.disconnect()
        await wait(diagnostic: { mounted.diagnostic("workspace.device") }) {
            mounted.presented("workspace.device") == "printer offline"
        }
        XCTAssertEqual(mounted.rootBodies, rootBodies)

        // Equality gates parent reconstruction, not the child's own inputs.
        mounted.model.title = "Telemetry model update"
        await wait(diagnostic: { mounted.diagnostic("document.actions") }) {
            mounted.rootBodies > rootBodies
        }
        XCTAssertEqual(mounted.model.title, "Telemetry model update")
        XCTAssertGreaterThan(mounted.rootBodies, rootBodies, "The mounted StudioView must keep observing its model")
        let beforeEnvironment = mounted.rootBodies
        mounted.presentation.typeSize = .accessibility2
        await wait(diagnostic: { "Dynamic Type did not reach StudioView: " + mounted.diagnostic("document.actions") }) {
            mounted.rootBodies > beforeEnvironment
        }
        XCTAssertEqual(mounted.transport.commands, 0)
        XCTAssertEqual(mounted.api.forbiddenCalls, 0)
    }

    func testProductionControllerRegionReceivesLocalStateWithoutWorkspaceRedraws() async throws {
        // accessibilityActivate can acknowledge SwiftUI's menu button without
        // opening a sheet. Mount the production panel/region directly while
        // keeping the real gated workspace behind it; no startup route changes.
        let mounted = try await MountedWorkspace(showsControllerPanel: true)
        defer { mounted.close() }
        await wait(diagnostic: { mounted.diagnostic("controller.reportedPrinterState") }) {
            mounted.presented("controller.reportedPrinterState") == "Printing"
        }
        try await Task.sleep(for: .milliseconds(250))
        let rootBodies = mounted.rootBodies

        // Several prompt changes distinguish the device observation boundary
        // from the controller panel's independent two-second TimelineView.
        for (index, state) in ["PAUSE", "RUNNING", "PAUSE", "RUNNING"].enumerated() {
            mounted.transport.emit(state: state, progress: index + 3)
            await wait(diagnostic: { mounted.diagnostic("controller.reportedPrinterState") }) {
                mounted.device.statusIsFresh && mounted.device.snapshot?.state == state
            }
            XCTAssertTrue(mounted.device.statusIsFresh, mounted.diagnostic("controller.reportedPrinterState"))
            XCTAssertEqual(mounted.device.snapshot?.state, state, mounted.diagnostic("controller.reportedPrinterState"))
            let expected = state == "PAUSE" ? "Paused" : "Printing"
            await wait(timeout: 0.75, diagnostic: { mounted.diagnostic("controller.reportedPrinterState") }) {
                mounted.presented("controller.reportedPrinterState") == expected
            }
            XCTAssertEqual(mounted.rootBodies, rootBodies)
        }
        XCTAssertEqual(mounted.transport.commands, 0)
        XCTAssertEqual(mounted.api.forbiddenCalls, 0)
    }

    func testActualWorkspaceOnlyBuildsExactRotationInputForSelectAndRotate() async throws {
        let mounted = try await MountedWorkspace()
        defer { mounted.close() }
        let model = mounted.model
        await model.openSampleFixture(); await model.newProject(); await model.addShape(.cube, size: 10)
        XCTAssertNil(model.error)
        model.canvasMode = .move
        try await Task.sleep(for: .milliseconds(150))
        let initialBuilds = model.diagnosticRotationInputBuildCount
        for mode in [StudioCanvasMode.move, .scale] {
            model.canvasMode = mode
            let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
            var offset = instance.offset; offset[0] += 1
            let beforeBodies = mounted.rootBodies
            let applied = await model.transform(.init(objectID: object.id, instanceID: instance.id,
                offset: offset, rotation: instance.rotation, scale: instance.scale))
            XCTAssertTrue(applied); XCTAssertNil(model.error)
            await wait { mounted.rootBodies > beforeBodies }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(model.diagnosticRotationInputBuildCount, initialBuilds,
                           "The actual mounted workspace must not scan exact rotation geometry for Move/Scale")
        }
        // The default Select corner handle is a real rotation consumer too.
        // It must remain live rather than being disabled by a rings-only gate.
        model.canvasMode = .select
        await wait { model.diagnosticRotationInputBuildCount > initialBuilds }
        XCTAssertEqual(model.viewportRotationTargets.count, 1)
        XCTAssertEqual(model.viewportRotationSource.poses.count, 1)
        model.canvasMode = .rotate
        let source = model.viewportRotationSource
        let plans = try XCTUnwrap(StudioPrepareRotation.plans(model.viewportRotationTargets, axis: 0, degrees: 23))
        let applied = await model.commitViewportRotation(.init(source: source, transforms: plans.map(\.transform)))
        XCTAssertTrue(applied); XCTAssertNil(model.error)
        let current = try XCTUnwrap(model.objects.first?.instances.first)
        XCTAssertEqual(try XCTUnwrap(current.boundsMin)[2], 0, accuracy: 0.001)
        XCTAssertEqual(mounted.transport.commands, 0); XCTAssertEqual(mounted.api.forbiddenCalls, 0)
    }

    func testActualWorkspaceDefaultSelectReusesImmutableGeometryAcrossAcceptedPoses() async throws {
        let mounted = try await MountedWorkspace()
        defer { mounted.close() }
        let model = mounted.model
        await model.openSampleFixture(); await model.newProject(); await model.addShape(.cube, size: 10)
        model.canvasMode = .select
        await wait { model.diagnosticRotationGeometryBuildCount > 0 }
        try await Task.sleep(for: .milliseconds(100))
        let builds = model.diagnosticRotationGeometryBuildCount
        for axis in 0..<3 {
            let object = try XCTUnwrap(model.objects.first), instance = try XCTUnwrap(object.instances.first)
            var offset = instance.offset; offset[0] += 1
            var rotation = instance.rotation; rotation[axis] += 13
            let previousBodies = mounted.rootBodies
            let applied = await model.transform(.init(objectID: object.id, instanceID: instance.id,
                offset: offset, rotation: rotation, scale: instance.scale))
            XCTAssertTrue(applied); XCTAssertNil(model.error)
            await wait { mounted.rootBodies > previousBodies }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(model.diagnosticRotationGeometryBuildCount, builds,
                           "Real SwiftUI redraws, including the native-acceptance/background-conversion gap, must reuse original geometry")
        }
        XCTAssertEqual(mounted.transport.commands, 0); XCTAssertEqual(mounted.api.forbiddenCalls, 0)
    }

    private func wait(timeout: TimeInterval = 5, diagnostic: () -> String = { "Condition was not reached" },
                      file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping () -> Bool) async {
        // Predicate expectations poll too slowly for the sub-second case.
        // Yield the main actor so the real store/SwiftUI callbacks can run.
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), diagnostic(), file: file, line: line)
    }

    @MainActor private final class Counter { var bodies = 0 }
    @MainActor private final class PresentationCapture { var values: [String: String] = [:] }
    @MainActor private final class Presentation: ObservableObject {
        @Published var typeSize = DynamicTypeSize.large
    }
    @MainActor private final class Clock {
        var uptime: TimeInterval = 100
        var date: Date { StudioControllerTestFixture.verificationDate.addingTimeInterval(uptime) }
    }

    /// The production app's outer workspace also observes both stores. This
    /// host mounts the actual StudioView, rather than substituting a dummy root.
    private struct ObservingAncestor: View {
        @ObservedObject var model: StudioModel
        @ObservedObject var device: StudioDeviceStore
        @ObservedObject var controller: StudioControllerStore
        let counter: Counter
        @ObservedObject var presentation: Presentation
        let showsControllerPanel: Bool
        var body: some View {
            let _ = { counter.bodies += 1 }()
            StudioWorkspaceRoot(model: model, device: device, controller: controller)
                .equatable()
                .overlay {
                    if showsControllerPanel {
                        NavigationStack {
                            StudioWorkspaceDeviceRegion(device: device) { localStatus in
                                StudioControllerPanel(store: controller, package: nil,
                                    currentRevision: { model.profileRevision }, preparePackage: { nil },
                                    localPrinterStatusForDisplay: localStatus,
                                    localPrinterStatus: { device.localPrinterStatusForDisplay })
                            }
                        }
                        .frame(width: 680, height: 756)
                    }
                }
                .environment(\.dynamicTypeSize, presentation.typeSize)
        }
    }

    @MainActor private final class MountedWorkspace {
        let root: URL
        let model: StudioModel
        let clock: Clock
        let transport: Transport
        let api: API
        let ancestor = Counter()
        let presentation = Presentation()
        let device: StudioDeviceStore
        let controller: StudioControllerStore
        let window: UIWindow
        let previous: UIWindow?
        private let rootCounter = Counter()
        private let oldObserver = StudioSettingsScrollDiagnostics.workspaceBodyObserverForTesting
        private let oldPresentationObserver = StudioSettingsScrollDiagnostics.presentationObserverForTesting
        private let capture = PresentationCapture()
        private let serial = "SYNTHETIC12345"
        var rootBodies: Int { rootCounter.bodies }

        init(showsControllerPanel: Bool = false) async throws {
            // Existing normal test-session behavior isolates storage, starts
            // in the workspace and avoids production route monitoring. Do not
            // alter startup behavior or process environment for this regression.
            let environment = ProcessInfo.processInfo.environment
            try XCTSkipUnless(environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)) != nil &&
                              environment["STUDIO_UI_TEST_HOME"] != "1", "Requires the isolated hosted-test session")
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-telemetry-" + UUID().uuidString)
            self.root = root
            let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
            self.model = model
            let clock = Clock(), transport = Transport(), api = API()
            self.clock = clock; self.transport = transport; self.api = api
            // Every LAN message precedes the synthetic expiry step. Capture
            // the immutable receipt; transport callbacks are Sendable and may
            // not read the main-actor test clock from an arbitrary queue.
            let receipt = StudioDeviceStore.TransportReceipt(receivedAt: clock.date, receivedUptime: clock.uptime)
            device = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                makeTransport: { transport }, uptime: { clock.uptime }, date: { clock.date },
                receiptClock: { receipt }, modelHistory: .fixture(session: UUID()))
            controller = StudioControllerStore(credentials: StudioControllerMemoryCredentials(), persistence: StudioControllerMemoryPersistence(),
                makeClient: { _, _ in api }, now: { clock.date }, uptime: { clock.uptime })
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first(where: { $0.activationState == .foregroundActive }), "Hosted workspace needs an active window scene")
            previous = scene.windows.first(where: \.isKeyWindow)
            window = UIWindow(windowScene: scene)
            window.frame = scene.effectiveGeometry.coordinateSpace.bounds
            window.windowLevel = .normal + 1
            await model.start()
            XCTAssertTrue(model.initialized); XCTAssertNil(model.error)
            controller.bindPrinterMonitoring(serial: serial)
            api.report = report()
            await controller.connect(configuration: try StudioControllerTestFixture.configuration(), token: "synthetic-token", remember: false)
            XCTAssertTrue(controller.statusIsFresh)
            XCTAssertTrue(device.connect(name: "Synthetic printer", host: "192.168.1.20", serial: serial,
                                         accessCode: "synthetic-code", remember: false))
            transport.emit(.subscribed); transport.emit(state: "RUNNING", progress: 1)
            let deliveryDeadline = ProcessInfo.processInfo.systemUptime + 5
            while (!device.statusIsFresh || device.snapshot?.state != "RUNNING"),
                  ProcessInfo.processInfo.systemUptime < deliveryDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(device.statusIsFresh, "Initial synthetic LAN phase=\(device.phase) state=\(device.snapshot?.state ?? "nil")")
            XCTAssertEqual(device.snapshot?.state, "RUNNING")
            let owner = ObjectIdentifier(model), counter = rootCounter, old = oldObserver
            StudioSettingsScrollDiagnostics.workspaceBodyObserverForTesting = { seen in
                old?(seen)
                if seen == owner { counter.bodies += 1 }
            }
            let deviceID = ObjectIdentifier(device), controllerID = ObjectIdentifier(controller), capture = capture
            let oldPresentation = oldPresentationObserver
            StudioSettingsScrollDiagnostics.presentationObserverForTesting = { owner, id, value in
                oldPresentation?(owner, id, value)
                if (id == "workspace.device" && owner == deviceID) || (id == "controller.reportedPrinterState" && owner == controllerID) {
                    capture.values[id] = value
                }
            }
            window.rootViewController = UIHostingController(rootView: ObservingAncestor(
                model: model, device: device, controller: controller, counter: ancestor,
                presentation: presentation, showsControllerPanel: showsControllerPanel))
            window.makeKeyAndVisible()
        }

        func report() -> StudioControllerStatus {
            .init(api_version: 1, controller_id: api.controllerID, session_id: api.sessionID,
                  worker: .init(connected: true, heartbeat_age_seconds: 1),
                  capabilities: Dictionary(uniqueKeysWithValues: StudioControllerCommand.allCases.map { ($0.rawValue, false) }),
                  printer: .init(id: "synthetic-printer", name: "Synthetic printer", state: "unknown", observed_at: clock.date,
                                 cloud_connected: true, identity: .init(schema_version: 1,
                                    serial_sha256: StudioControllerConfiguration.sha256(Data(serial.utf8)), source: "connect_selected_device_ui")))
        }

        func presented(_ id: String) -> String? { capture.values[id] }
        func diagnostic(_ id: String) -> String {
            "Presented[\(id)]=\(capture.values[id] ?? "nil"); LAN fresh=\(device.statusIsFresh) state=\(device.snapshot?.state ?? "nil"); controller fresh=\(controller.statusIsFresh); rootBodies=\(rootBodies) ancestorBodies=\(ancestor.bodies)"
        }

        func close() {
            window.endEditing(true); window.isHidden = true; window.rootViewController = nil
            StudioSettingsScrollDiagnostics.workspaceBodyObserverForTesting = oldObserver
            StudioSettingsScrollDiagnostics.presentationObserverForTesting = oldPresentationObserver
            device.disconnect(); controller.disconnect(); previous?.makeKeyAndVisible()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private final class Transport: StudioLANTransport {
        var callback: (@Sendable (StudioLANEvent) -> Void)?
        var commands = 0
        func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) { callback = event }
        func disconnect() {}
        func requestFullStatus() {}
        func sendPrinterCommand(_ data: Data, completion: @escaping @Sendable (Bool) -> Void) { commands += 1; completion(false) }
        func emit(_ event: StudioLANEvent) { callback?(event) }
        func emit(state: String, progress: Int) {
            emit(.message(Data("{\"print\":{\"command\":\"push_status\",\"msg\":0,\"printer_type\":\"O1C2\",\"gcode_state\":\"\(state)\",\"mc_percent\":\(progress),\"bed_temper\":55}}".utf8)))
        }
    }

    private final class API: StudioControllerAPI {
        let controllerID = UUID(), sessionID = UUID()
        var report: StudioControllerStatus!
        var forbiddenCalls = 0
        var hasActiveRequests: Bool { false }
        func health() async throws -> StudioControllerHealth { .init(api_version: 1, controller_id: controllerID, ok: true) }
        func status() async throws -> StudioControllerStatus { report }
        func invalidate() {}
        func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact { forbiddenCalls += 1; throw StudioControllerError.unavailable }
        func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob { forbiddenCalls += 1; throw StudioControllerError.unavailable }
        func job(id: UUID) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
        func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
        func printReviewContract() async throws -> StudioControllerPrintReviewContract { throw StudioControllerError.incompatibleAPI }
        func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview { forbiddenCalls += 1; throw StudioControllerError.incompatibleAPI }
        func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference, clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh { throw StudioControllerError.incompatibleAPI }
        func printReview(id: UUID) async throws -> StudioControllerPrintReview { throw StudioControllerError.incompatibleAPI }
    }
}
#endif
