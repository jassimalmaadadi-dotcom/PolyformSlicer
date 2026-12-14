import Foundation
#if targetEnvironment(simulator)
import Combine
import os
@MainActor final class StudioSyncFixtureEvidence: ObservableObject { @Published var revision = 0 }

@MainActor final class StudioSavedNoReportFixtureEvidence: ObservableObject {
    @Published private(set) var commandCount = 0
    @Published private(set) var connectionCount = 0
    func recordAttempt() { commandCount += 1 }
    func recordConnection() { connectionCount += 1 }
}
#endif

/// Only deterministic, source-shaped data. A valid isolated UI-test session and
/// an exact built-in fixture name are both required. No file paths, credentials,
/// network connection, or user documents can supply a fixture.
enum StudioDeviceUIFixture {
    static let phoneAlertAck = "phase3-alert-ack"
    #if targetEnvironment(simulator)
    static let stopAway = "stop-away-paused"
    static let stopRecheck = "stop-recheck"
    #endif
    static let names = ["monitoring", "monitoring-expiring", "unknown", "sync", "task-controls"] + delayedSyncNames + motionFixtureNames + dropdownFixtureNames + phase3Names
    private static var phase3Names: [String] {
        #if targetEnvironment(simulator)
        return [stopAway, stopRecheck, "phase3-alert", phoneAlertAck, "phase3-printing", "phase3-overnight-printing", "phase3-paused", "phase3-idle", "phase3-finished", "phase3-remote-idle", "phase3-remote-printing", "phase3-storage-endpoint", "saved-no-report", "phone-awaiting-report", "phone-printer-rejected", "first-local-setup"]
        #else
        return []
        #endif
    }
    private static var dropdownFixtureNames: [String] {
        #if targetEnvironment(simulator)
        return ["dropdown-stream", "print-hotends", "print-hotends-away", "sync-mixed-nozzles", "sync-ambiguous-nozzles", "sync-active-p1s", "sync-a1-mini",
                "sync-a1-mini-companion", "sync-a1-mini-projects", "sync-a1-mini-conflict", "sync-a1-mini-external", "sync-a1-capture", "sync-a1-capture-companion",
                "sync-p2s-cleared", "sync-p1s-capture", "sync-h3c-rack", "sync-h3c-rack-mismatch",
                "sync-p3c-rack", "sync-p3c-rack-unloaded"]
        #else
        return []
        #endif
    }
    private static var motionFixtureNames: [String] {
        #if targetEnvironment(simulator)
        return ["motion-idle", "preparing", "filament", "filament-track-switch", "flow-dynamics"]
        #else
        return []
        #endif
    }
    fileprivate static var delayedSyncNames: [String] {
        #if targetEnvironment(simulator)
        return ["sync-p2s-print-retry", "sync-routing", "sync-delayed-report", "sync-no-response", "sync-deltas-before-report", "sync-report-before-refresh"]
        #else
        return []
        #endif
    }

    static func selectedName(testSession: UUID?, environment: [String: String]) -> String? {
        #if targetEnvironment(simulator)
        guard testSession != nil, let name = environment["STUDIO_UI_TEST_DEVICE_FIXTURE"],
              names.contains(name) else { return nil }
        if name == "dropdown-stream", environment["STUDIO_UI_TEST_DROPDOWN_REPORTS"] != "1" { return nil }
        return name
        #else
        return nil
        #endif
    }

    static var activeName: String? {
        let environment = ProcessInfo.processInfo.environment
        return selectedName(testSession: environment["STUDIO_UI_TEST_SESSION"].flatMap(UUID.init(uuidString:)),
                            environment: environment)
    }

    #if targetEnvironment(simulator)
    static let syntheticProjectStarts = ["sync-a1-mini-external", "sync-h3c-rack", "sync-p3c-rack"]
    static let a1MiniExternal = #"""
    {"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","nozzle_diameter":"0.4",
      "ams":{"ams_exist_bits":"0","tray_exist_bits":"0","ams":[]},"vt_tray":{"id":"255","tray_type":"PLA","remain":0}}}
    """#

    @MainActor static func application(testSession: UUID?, modelHistory: StudioModelRestrictionHistory) -> StudioDeviceStore? {
        guard let testSession, let name = selectedName(testSession: testSession, environment: ProcessInfo.processInfo.environment) else { return nil }
        #if targetEnvironment(simulator)
        if name == "first-local-setup" {
            return StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
                makeTransport: { StudioDeviceFixtureTransport(name: "monitoring") }, modelHistory: modelHistory)
        }
        if name == "phase3-storage-endpoint" || name == "saved-no-report" {
            let endpoints = StudioPrinterMemoryEndpoint()
            try? endpoints.saveSetup(.init(name: "Synthetic UI printer", host: "192.0.2.20", serial: "STUDIOTEST0001"), reconnect: false)
            // Saved identity only: no credentials, connect, report or real transport.
            return StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                makeTransport: { StudioDeviceFixtureTransport(name: name) }, modelHistory: modelHistory)
        }
        #endif
        let fixtureDate = Date()
        // Most layout fixtures intentionally freeze time. Freshness and repeated
        // report fixtures use a real monotonic clock.
        let environment = ProcessInfo.processInfo.environment
        let checksDryingReplies = name == "filament" &&
            (environment["STUDIO_UI_TEST_AMS_HT_DRYING_BLOCK"] == "1" ||
             environment["STUDIO_UI_TEST_AMS_HT_DRYING_CHECKING"] == "1")
        let expires = name == "monitoring-expiring" || name == "task-controls" || name == "dropdown-stream"
            || name == phoneAlertAck || name == "sync-a1-mini-external" || name == "sync-p2s-print-retry" || checksDryingReplies
            || name == stopAway || name == stopRecheck
        let clock: @Sendable () -> StudioDeviceStore.TransportReceipt = {
            expires ? .init(receivedAt: Date(), receivedUptime: ProcessInfo.processInfo.systemUptime)
                : .init(receivedAt: fixtureDate, receivedUptime: 0)
        }
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: StudioPrinterMemoryEndpoint(),
            makeTransport: { StudioDeviceFixtureTransport(name: name == "monitoring-expiring" ? "monitoring" : name) },
            uptime: { clock().receivedUptime }, date: { clock().receivedAt }, receiptClock: clock,
            modelHistory: modelHistory)
        _ = store.connect(name: "Studio test printer", host: "192.168.1.20", serial: ["phase3-alert", phoneAlertAck, stopAway, stopRecheck].contains(name) ? "31BTEST000001" : "STUDIOTEST0001",
                      accessCode: "synthetic-ui-fixture", remember: true)
        return store
    }

    @MainActor final class StopEvidence: ObservableObject {
        @Published var reads = 0
        @Published var commands = 0
        var stopped = false
        private var session: UUID?
        private var pulse: Task<Void, Never>?

        func attach(_ id: UUID, event: @escaping @Sendable (StudioLANEvent) -> Void) {
            pulse?.cancel()
            session = id
            // Keep the initial anonymous phone report anonymous until the
            // explicit read. After recovery send ordinary matching reports
            // while paused, even during a long simulator launch.
            pulse = Task { @MainActor in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard session == id, !stopped else { return }
                    event(.message(StudioDeviceUIFixture.stopReport("PAUSE", identified: reads > 0)))
                }
            }
        }

        func detach(_ id: UUID) {
            guard session == id else { return }
            pulse?.cancel(); pulse = nil; session = nil
        }
    }
    @MainActor static let stopEvidence = StopEvidence()

    /// Synthetic H2C field types only, no printer data or actual files.
    static func stopReport(_ state: String, identified: Bool = true) -> Data {
        let report: [String: Any] = [
            "command": "push_status", "msg": 0, "printer_type": "O1C2", "gcode_state": state,
            "job_id": "0", "task_id": identified ? "41027" : "0", "subtask_id": "0",
            "subtask_name": "Synthetic bracket", "gcode_file": "bracket.gcode",
            "mc_percent": 0, "layer_num": 0, "total_layer_num": 70, "stg_cur": 13,
            "hms": state == "FAILED" ? [] : [["attr": 0x0700_F400, "code": 0x0002_0001],
                                             ["attr": 0x1800_9300, "code": 0x0002_0003]],
            "print_error": 0
        ]
        return try! JSONSerialization.data(withJSONObject: ["print": report])
    }

    @MainActor static let savedNoReportEvidence = StudioSavedNoReportFixtureEvidence()
    @MainActor static let phoneTransportEvidence = StudioSavedNoReportFixtureEvidence()

    /// STUDIO_UI_TEST_SECOND_PRINTER=1: a second synthetic printer, for the printer menu.
    static let additionalID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
    private static var wantsSecondPrinter: Bool { ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SECOND_PRINTER"] == "1" }
    @MainActor static func additionalRoster() -> StudioPrinterRoster {
        guard wantsSecondPrinter else { return .init() }
        return .init(slots: [.init(id: additionalID, name: "Second test printer", host: "192.168.1.21",
                                   serial: "STUDIOTEST0002", reconnectAutomatically: true)], picked: nil)
    }
    /// Saved identity and synthetic reports only: no credentials or real transport.
    @MainActor static func additional(endpoints: any StudioPrinterEndpointStore, modelHistory: StudioModelRestrictionHistory) -> StudioDeviceStore? {
        // Start with an empty slot. The normal add flow must verify and save it.
        if activeName == "sync-p1s-capture",
           ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SECOND_PRINTER_FIXTURE"] == "add-p2s" {
            return StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
                makeTransport: { StudioDeviceFixtureTransport(name: "add-p2s") }, modelHistory: modelHistory)
        }
        guard wantsSecondPrinter else { return nil }
        let fixtureDate = Date()
        let clock: @Sendable () -> StudioDeviceStore.TransportReceipt = { .init(receivedAt: fixtureDate, receivedUptime: 0) }
        let simulateSwitch = activeName == "sync" &&
            ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SECOND_PRINTER_FIXTURE"] == "sync-a1-mini"
        let store = StudioDeviceStore(credentials: StudioPrinterMemoryCredentials(), endpoints: endpoints,
            makeTransport: { StudioDeviceFixtureTransport(name: simulateSwitch ? "sync-a1-mini" : "monitoring") },
            uptime: { clock().receivedUptime }, date: { clock().receivedAt }, receiptClock: clock, modelHistory: modelHistory)
        if let endpoint = try? endpoints.read() {
            _ = store.connect(name: endpoint.name, host: endpoint.host, serial: endpoint.serial,
                              accessCode: "synthetic-ui-fixture", remember: true)
        }
        return store
    }
    #endif

    @MainActor private static var taskEvent: (@Sendable (StudioLANEvent) -> Void)?
    @MainActor private static var taskFixtureID: UUID?
    @MainActor private static var taskState = "RUNNING"
    @MainActor private static var taskPulse: Task<Void, Never>?
    @MainActor static func attachTaskFixture(_ event: @escaping @Sendable (StudioLANEvent) -> Void, id: UUID) {
        taskPulse?.cancel(); taskEvent = event; taskFixtureID = id
        // This control-flow fixture simulates an actively reporting printer.
        // It is independent of controller polling. The separate expiring
        // fixture still emits exactly one report for freshness acceptance.
        taskPulse = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard !Task.isCancelled, taskFixtureID == id else { return }
                event(.message(taskReport(state: taskState)))
            }
        }
    }
    @MainActor static func detachTaskFixture(id: UUID) {
        guard taskFixtureID == id else { return }
        taskPulse?.cancel(); taskPulse = nil; taskEvent = nil; taskFixtureID = nil
    }
    @MainActor static func repeatTaskReport(id: UUID) {
        guard taskFixtureID == id else { return }
        taskEvent?(.message(taskReport(state: taskState)))
    }
    static func taskReport(state: String) -> Data {
        var body = try! JSONSerialization.jsonObject(with: Data(monitoring.utf8)) as! [String: Any]
        var report = body["print"] as! [String: Any]
        report["job_id"] = 12345; report["task_id"] = "synthetic-task-A"; report["gcode_file"] = "bracket.gcode.3mf"
        report["gcode_state"] = state; body["print"] = report
        return try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
    @MainActor static func applySyntheticTaskState(_ state: String) {
        guard activeName == "task-controls" else { return }
        taskState = state
        taskEvent?(.message(taskReport(state: state)))
    }

    #if targetEnvironment(simulator)
    // Explicit simulator fixture only. It starts when Device becomes visible,
    // not while the app is still loading its catalog. Default: 40 seconds;
    // the opt-in cross-workspace scrolling test has a bounded 180-second stream.
    @MainActor private static var dropdownEvent: (@Sendable (StudioLANEvent) -> Void)?
    @MainActor private static var dropdownID: UUID?
    @MainActor private static var dropdownPulse: Task<Void, Never>?
    @MainActor private static var dropdownStartRequested = false
    @MainActor private static var dropdownFinished = false
    @MainActor private static var dropdownReportCount = 0
    @MainActor private static var dropdownRejectedCommands = 0
    @MainActor private static var dropdownReportTimes: [TimeInterval] = []
    @MainActor private static var dropdownReportLimit: Int {
        activeName == "dropdown-stream"
            && ProcessInfo.processInfo.environment["STUDIO_UI_TEST_DROPDOWN_LONG_STREAM"] == "1" ? 720 : 80
    }

    @MainActor static func attachDropdown(_ event: @escaping @Sendable (StudioLANEvent) -> Void, id: UUID) {
        dropdownPulse?.cancel(); dropdownPulse = nil
        dropdownEvent = event; dropdownID = id; dropdownFinished = false
        dropdownReportCount = 0; dropdownRejectedCommands = 0; dropdownReportTimes = []
        publishDropdownReport(id: id)
        if dropdownStartRequested { startDropdownReports() }
    }

    @MainActor static func startDropdownReports() {
        guard activeName == "dropdown-stream" else { return }
        dropdownStartRequested = true
        guard dropdownPulse == nil, !dropdownFinished, let id = dropdownID else { return }
        dropdownPulse = Task { @MainActor in
            for _ in 0..<dropdownReportLimit {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard !Task.isCancelled, dropdownID == id else { return }
                publishDropdownReport(id: id)
            }
            guard dropdownID == id else { return }
            dropdownFinished = true; dropdownPulse = nil
        }
    }

    @MainActor static func detachDropdown(id: UUID) {
        guard dropdownID == id else { return }
        dropdownPulse?.cancel(); dropdownPulse = nil; dropdownEvent = nil; dropdownID = nil
    }

    @MainActor static func rejectDropdownCommand(id: UUID) {
        guard dropdownID == id else { return }
        dropdownRejectedCommands += 1
    }

    @MainActor static func publishDropdownReport(id: UUID) {
        guard dropdownID == id, let event = dropdownEvent else { return }
        dropdownReportCount += 1
        var body = try! JSONSerialization.jsonObject(with: Data(monitoring.utf8)) as! [String: Any]
        var report = body["print"] as! [String: Any]
        report["bed_temper"] = 50 + (dropdownReportCount / 2) % 2
        report["mc_percent"] = 20 + (dropdownReportCount / 4) % 4
        body["print"] = report
        dropdownReportTimes.append(Date().timeIntervalSinceReferenceDate)
        if dropdownReportTimes.count > dropdownReportLimit + 1 { dropdownReportTimes.removeFirst() }
        event(.message(try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])))
    }

    @MainActor static var dropdownTestEvidence: String {
        guard activeName == "dropdown-stream", dropdownID != nil else { return "" }
        let value: [String: Any] = ["fixture": "dropdown-stream", "transport": "synthetic",
            "network_client_created": false, "reports": dropdownReportCount,
            "rejected_commands": dropdownRejectedCommands, "report_times": dropdownReportTimes]
        let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor private static var delayedSyncEvent: (@Sendable (StudioLANEvent) -> Void)?
    @MainActor private static var delayedSyncID: UUID?
    @MainActor private static var delayedSyncRequested = false
    @MainActor private static var delayedSyncMode = ""
    @MainActor static let syncEvidence = StudioSyncFixtureEvidence()
    @MainActor private static var syncStatusRequests = 0 { didSet { syncEvidence.revision &+= 1 } }
    @MainActor private static var syncFullReports = 0 { didSet { syncEvidence.revision &+= 1 } }
    @MainActor private static var syncDeltaReports = 0 { didSet { syncEvidence.revision &+= 1 } }
    @MainActor private static var releasedDelayedSync = false
    @MainActor private static var delayedSyncTask: Task<Void, Never>?

    @MainActor static func attachDelayedSync(_ event: @escaping @Sendable (StudioLANEvent) -> Void, id: UUID, mode: String) {
        delayedSyncTask?.cancel(); delayedSyncTask = nil
        delayedSyncEvent = event; delayedSyncID = id; delayedSyncRequested = false; delayedSyncMode = mode
        releasedDelayedSync = false
        syncStatusRequests = 0; syncFullReports = 1; syncDeltaReports = 0
        if mode == "sync-p2s-print-retry" {
            event(.message(p2sSyncStatus(cleared: false)))
            // Keep monitoring connected during slow UI runs. Temperature deltas
            // cannot replace a full report or renew the nozzle or AMS evidence.
            delayedSyncTask = Task { @MainActor in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard delayedSyncID == id else { return }
                    syncDeltaReports += 1
                    event(.message(Data(#"{"print":{"command":"push_status","msg":1,"bed_temper":27}}"#.utf8)))
                }
            }
            return
        }
        event(.message(mode == "sync-routing" ? Data(syncRouting.utf8) : (mode == "sync" || mode == "sync-no-response" ? Data(sync.utf8) : delayedSyncReport(changed: false))))
    }
    @MainActor static func detachDelayedSync(id: UUID) {
        guard delayedSyncID == id else { return }
        delayedSyncTask?.cancel(); delayedSyncTask = nil
        delayedSyncEvent = nil; delayedSyncID = nil
    }
    @MainActor static func requestDelayedSync(id: UUID) {
        guard delayedSyncID == id else { return }
        syncStatusRequests += 1
        if delayedSyncMode == "sync-p2s-print-retry" {
            // Lose the automatic read. Only the next admitted review gets a full response.
            guard syncStatusRequests == 2 else { return }
            syncFullReports += 1
            delayedSyncEvent?(.message(p2sSyncStatus(cleared: false)))
            return
        }
        supplyNextReport(id: id)
    }

    /// A synthetic unsolicited push. Never invokes the Device or Companion
    /// client; the app must react exactly as it does to an incoming report.
    @MainActor static func pushSyncFixtureReport() {
        guard ProcessInfo.processInfo.environment["STUDIO_UI_TEST_REPORT_CONTROL"] == "1",
              activeName == delayedSyncMode, let id = delayedSyncID else { return }
        if delayedSyncMode == "sync-p2s-print-retry" {
            // Tray presence changed, but the printer has not supplied the new spool identities.
            syncDeltaReports += 1
            delayedSyncEvent?(.message(Data(#"{"print":{"command":"push_status","msg":1,"gcode_state":"IDLE","ams":{"tray_exist_bits":"3"}}}"#.utf8)))
            return
        }
        supplyNextReport(id: id)
    }

    @MainActor private static func supplyNextReport(id: UUID) {
        if delayedSyncMode == "sync" || delayedSyncMode == "sync-routing" {
            // Same-report retention must observe an actual full response, not
            // accidentally pass by re-reading the existing cached inventory.
            syncFullReports += 1; delayedSyncEvent?(.message(Data((delayedSyncMode == "sync-routing" ? syncRouting : sync).utf8)))
            return
        }
        guard delayedSyncMode != "sync-no-response", !delayedSyncRequested else { return }
        delayedSyncRequested = true
        let includesDeltas = delayedSyncMode == "sync-deltas-before-report"
        delayedSyncTask = Task { @MainActor in
            if includesDeltas {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, delayedSyncID == id else { return }
                syncDeltaReports += 1
                delayedSyncEvent?(.message(Data(#"{"print":{"command":"push_status","msg":1,"bed_temper":27}}"#.utf8)))
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, delayedSyncID == id else { return }
                syncDeltaReports += 1
                delayedSyncEvent?(.message(Data(#"{"print":{"command":"push_status","msg":1,"device":{"nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS01","stat":0},{"id":1,"diameter":0.4,"type":"HS01","stat":0},{"id":16,"diameter":0.4,"type":"HS01","stat":0}]}}}}"#.utf8)))
            }
            // The delta test explicitly releases the final report after it has
            // observed and checked the intermediate state in accessibility.
            if includesDeltas { return }
            if delayedSyncMode != "sync-report-before-refresh" {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
            guard !Task.isCancelled, delayedSyncID == id else { return }
            syncFullReports += 1
            delayedSyncEvent?(.message(delayedSyncReport(changed: true)))
        }
    }
    @MainActor static var canReleaseDelayedSync: Bool {
        activeName == "sync-deltas-before-report" && delayedSyncMode == "sync-deltas-before-report"
            && delayedSyncID != nil && delayedSyncEvent != nil && delayedSyncRequested
            && syncDeltaReports == 2 && !releasedDelayedSync
    }
    @MainActor static func releaseDelayedSync() {
        guard canReleaseDelayedSync else { return }
        releasedDelayedSync = true
        syncFullReports += 1
        delayedSyncEvent?(.message(delayedSyncReport(changed: true)))
    }

    private static func delayedSyncReport(changed: Bool) -> Data {
        var body = try! JSONSerialization.jsonObject(with: Data(sync.utf8)) as! [String: Any]
        var report = body["print"] as! [String: Any]
        var ams = report["ams"] as! [String: Any]
        var units = ams["ams"] as! [[String: Any]]
        let first = (units[0]["tray"] as! [[String: Any]])[0]
        var second = first
        second["id"] = "1"; second["tray_color"] = "F6B542FF"
        if changed {
            // A PETG spool set from the owner's own Bambu Studio preset, as the
            // real H2C reports it (ownerCustomPETGTray): an unknown "P"+hex ID
            // and no setting_id. Sync falls back to Generic PETG and says so.
            second["tray_type"] = "PETG"
            second["tray_info_idx"] = "Paa8e5ea"
            second.removeValue(forKey: "setting_id")
            second["tray_color"] = "20242AFF"
        }
        units[0]["tray"] = [first, second]
        ams["tray_exist_bits"] = "3"; ams["ams"] = units
        report["ams"] = ams; body["print"] = report
        return try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
    #endif

    @MainActor static var syncRefreshTestEvidence: String {
        #if targetEnvironment(simulator)
        guard let activeName, activeName == "sync" || delayedSyncNames.contains(activeName),
              delayedSyncID != nil else { return "" }
        let values: [String: Any] = ["fixture": activeName, "status_requests": syncStatusRequests,
                                    "full_reports": syncFullReports, "delta_reports": syncDeltaReports,
                                    "network_client_created": false]
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]) else { return "" }
        return String(decoding: data, as: UTF8.self)
        #else
        return ""
        #endif
    }

    /// The owner's H2C AMS HT spool, copied from controller/bridge/tests/
    /// h2c-report-sanitized.json (redacted tag and uuid left out): PETG set
    /// from a user preset ("P" + 7 hex), so it has no setting_id. The
    /// monitoring report carries the same tray (colour kept as the fixture's).
    static let ownerCustomPETGTray = #"{"id":"0","bed_temp":"0","bed_temp_type":"0","cali_idx":-1,"cols":["000000FF"],"ctype":2,"drying_temp":"0","drying_time":"0","nozzle_temp_max":"260","nozzle_temp_min":"230","remain":-1,"state":11,"total_len":330000,"tray_color":"000000FF","tray_diameter":"1.75","tray_id_name":"","tray_info_idx":"Paa8e5ea","tray_sub_brands":"","tray_type":"PETG","tray_weight":"0"}"#

    static let version = #"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.02.00.00","product_name":"Bambu Lab H2C"},{"name":"n3f/0","sw_ver":"04.00.00.00"},{"name":"n3s/128","sw_ver":"04.00.00.00"}]}}"#

    static let monitoring = #"""
    {"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING","subtask_name":"Bracket sample","mc_percent":42,"mc_remaining_time":86,"layer_num":84,"total_layer_num":200,"bed_temper":59,"bed_target_temper":60,"chamber_temper":32,"ctt":0,"fun2":"20","device":{"extruder":{"state":2,"info":[{"id":0,"temp":13762765},{"id":1,"temp":25}]},"nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS01","stat":0},{"id":1,"diameter":0.6,"type":"HH05","stat":0},{"id":16,"diameter":0.2,"type":"HS00","stat":0},{"id":17,"diameter":0.4,"type":"HS01","stat":0},{"id":18,"diameter":0.6,"type":"HH05","stat":0},{"id":19,"diameter":0.4,"type":"HS01","stat":1},{"id":20,"diameter":0,"type":"N/A"}]}},"ams":{"ams_exist_bits":"11","tray_exist_bits":"1000d","calibrate_remain_flag":true,"ams":[{"id":"0","info":"40800023","temp":45,"humidity_raw":12,"dry_time":54,"tray":[{"id":"0","tray_type":"PLA","tray_color":"218959FF","remain":42,"tag_uid":"SYNTHETIC-RFID","tray_info_idx":"GFA00"},{"id":"1","tray_type":"PLA","tray_color":"808080FF","remain":100},{"id":"2","tray_type":"PETG","tray_color":"20242AFF","remain":70,"tag_uid":"SYNTHETIC-RFID","tray_info_idx":"GFA00"},{"id":"3","tray_type":"PLA","tray_color":"F6B542FF","remain":0,"tag_uid":"SYNTHETIC-RFID","tray_info_idx":"GFA00"}]},{"id":"128","info":"4","temp":24,"humidity_raw":9,"tray":[{"id":"0","bed_temp":"0","bed_temp_type":"0","cali_idx":-1,"cols":["FAFAFAFF"],"ctype":2,"drying_temp":"0","drying_time":"0","nozzle_temp_max":"260","nozzle_temp_min":"230","remain":-1,"state":11,"total_len":330000,"tray_color":"FAFAFAFF","tray_diameter":"1.75","tray_id_name":"","tray_info_idx":"Paa8e5ea","tray_sub_brands":"","tray_type":"PETG","tray_weight":"0"}]}]},"vir_slot":[{"id":"254","tray_type":"PLA","tray_color":"F8F8F8FF","remain":0},{"id":"255","remain":0}]}}
    """#

    #if targetEnvironment(simulator)
    /// Layout-only companion to the independent controller motion report pulse.
    /// Inventory remains synthetic; no active print, heater target or dry cycle
    /// is implied. application() deliberately retains the frozen layout clock.
    static let motionIdle: Data = {
        var body = try! JSONSerialization.jsonObject(with: Data(monitoring.utf8)) as! [String: Any]
        var report = body["print"] as! [String: Any]
        report["gcode_state"] = "IDLE"
        for key in ["subtask_name", "mc_percent", "mc_remaining_time", "layer_num", "total_layer_num", "job_id", "task_id", "gcode_file"] {
            report.removeValue(forKey: key)
        }
        report["bed_temper"] = 25; report["bed_target_temper"] = 0
        report["chamber_temper"] = 25; report["ctt"] = 0
        var device = report["device"] as! [String: Any]
        var extruder = device["extruder"] as! [String: Any]
        extruder["info"] = (extruder["info"] as! [[String: Any]]).map { value in
            var cold = value
            cold["temp"] = 25 // Packed current25°C / target0°C.
            return cold
        }
        device["extruder"] = extruder; report["device"] = device
        var ams = report["ams"] as! [String: Any]
        ams["ams"] = (ams["ams"] as! [[String: Any]]).map { value in
            var idle = value
            let info = UInt64(value["info"] as! String, radix: 16)!
            // Retain type, binding and inventory flags; clear drying4...7 and
            // drying-substate22...23, matching the real telemetry decoder.
            idle["info"] = String(info & ~UInt64(0xf0 | (3 << 22)), radix: 16)
            idle["temp"] = 24; idle["dry_time"] = 0
            return idle
        }
        report["ams"] = ams; body["print"] = report
        return try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }()
    #endif

    #if targetEnvironment(simulator)
    /// Layout-only: a print getting ready. Bambu's planned stages (stg) with the
    /// current one (stg_cur), and the filament in each nozzle (snow: AMS id in
    /// bits 8–15, slot in 0–7): right nozzle A1 PLA, left nozzle AMS HT PETG.
    static let preparing: Data = {
        var body = try! JSONSerialization.jsonObject(with: Data(monitoring.utf8)) as! [String: Any]
        var report = body["print"] as! [String: Any]
        report["gcode_state"] = "PREPARE"
        report["subtask_name"] = "3DBenchy"
        report["mc_percent"] = 0; report["layer_num"] = 0; report["total_layer_num"] = 240
        report["mc_remaining_time"] = 39
        report["stg"] = [13, 1, 7, 8, 39, 0]
        report["stg_cur"] = 1
        report["mc_print_stage"] = 2
        var device = report["device"] as! [String: Any]
        var extruder = device["extruder"] as! [String: Any]
        extruder["info"] = [["id": 0, "temp": 13762765, "snow": 0x0000, "info": 14], ["id": 1, "temp": 25, "snow": 0x8000, "info": 14]]
        device["extruder"] = extruder; report["device"] = device
        body["print"] = report
        return try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }()
    #endif

    #if targetEnvironment(simulator)
    /// Every field is synthetic. The acknowledgment scenario republishes this
    /// same paused job when the app requests fresh status.
    static func phase3Report(_ name: String) -> Data {
        let idle = name == "phase3-idle" || name == "phase3-remote-idle" || name == "phase3-finished"
        var body = try! JSONSerialization.jsonObject(with: idle ? motionIdle : Data(monitoring.utf8)) as! [String: Any]
        var report = body["print"] as! [String: Any]
        // The job-control fixture represents an identified active job. Anonymous reports are exercised separately.
        if !idle {
            report["job_id"] = 37; report["task_id"] = "fixture-phase3"; report["gcode_file"] = "synthetic-bracket.gcode"
        }
        report.removeValue(forKey: "spd_lvl"); report.removeValue(forKey: "spd_mag")
        if name == "phase3-overnight-printing" {
            let now = Date()
            let calendar = Calendar(identifier: .gregorian)
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
            let finish = calendar.date(bySettingHour: 22, minute: 41, second: 0, of: tomorrow)!
            report["mc_remaining_time"] = Int(ceil(finish.timeIntervalSince(now) / 60))
            report["layer_num"] = 9864
            report["total_layer_num"] = 12000
        }
        if name == "phase3-alert" || name == phoneAlertAck {
            report["gcode_state"] = "PAUSE"
            report["printer_type"] = "O1C2"
            report["print_error"] = 0x0300_8016
            report["job_attr"] = 0
            report["hms"] = []
        }
        if name == "phase3-paused" { report["gcode_state"] = "PAUSE" }
        if name == "phase3-finished" {
            report["gcode_state"] = "FINISH"; report["subtask_name"] = "Synthetic bracket"
            report["mc_percent"] = 100; report["mc_remaining_time"] = 0
        } else if !idle { report["subtask_name"] = "Synthetic bracket" }
        if !idle {
            var device = report["device"] as! [String: Any]
            var extruder = device["extruder"] as! [String: Any]
            var nozzles = extruder["info"] as! [[String: Any]]
            if let right = nozzles.firstIndex(where: { $0["id"] as? Int == 0 }) {
                nozzles[right]["snow"] = 0; nozzles[right]["info"] = 2
            }
            extruder["info"] = nozzles; device["extruder"] = extruder; report["device"] = device
        }
        body["print"] = report
        return try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
    #endif

    static let unknown = #"""
    {"print":{"command":"push_status","msg":0,"gcode_state":"FINISH","mc_percent":100,"mc_remaining_time":0,"printer_type":"FUTURE_MODEL","device":{"extruder":{"state":2,"info":[{"id":0}]},"nozzle":{"info":[{"id":32,"type":"UNKNOWN","diameter":0}]}},"ams":{"ams":[{"id":"128","info":"4","tray":[{"id":"0","remain":0}]}]},"vir_slot":[{"id":"254","remain":0},{"id":"255","remain":0}]}}
    """#

    static let sync = #"""
    {"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE","device":{"extruder":{"state":2,"info":[{"id":0},{"id":1}]},"nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS01","stat":0},{"id":1,"diameter":0.4,"type":"HS01","stat":0},{"id":16,"diameter":0.4,"type":"HS01","stat":0}]}},"ams":{"ams_exist_bits":"1","tray_exist_bits":"1","ams":[{"id":"0","info":"40800023","tray":[{"id":"0","tray_type":"PLA","tray_info_idx":"GFA00","setting_id":"GFSA00_22","tray_color":"218959FF"}]}]}}}
    """#

    // Allowlisted telemetry fields from ha-bambulab #834 and bambu-rs pushall-n1-idle.json.
    // Endpoints, identifiers, job details and all other device metadata are excluded.
    static let a1CapturedVersion = #"{"info":{"command":"get_version","module":[{"name":"ota","hw_ver":"OTA","sw_ver":"01.04.00.00","project_name":"N2S"},{"name":"esp32","hw_ver":"AP05","sw_ver":"01.11.33.55","project_name":"N2S"}]}}"#
    static let a1CapturedStatus = #"""
    {"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING","sdcard":true,"nozzle_diameter":"0.4","nozzle_type":"hardened_steel","flag3":15,"ams":{"ams_exist_bits":"1","tray_exist_bits":"3","ams":[{"id":"0","tray":[{"id":"0","tray_type":"PLA","tray_info_idx":"GFL99","tray_color":"BCBCBCFF","remain":100},{"id":"1","tray_type":"PETG","tray_info_idx":"GFG99","tray_color":"D3B7A7FF","remain":100},{"id":"2"},{"id":"3"}]}]},"vt_tray":{"id":"254","tray_type":"PETG","tray_info_idx":"GFG02","tray_color":"FFFFFFFF","remain":0}}}
    """#
    static let a1MiniCapturedStatus = #"""
    {"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","sdcard":true,"nozzle_diameter":"0.4","nozzle_type":"stainless_steel","flag3":8863,"ams":{"ams_exist_bits":"1","tray_exist_bits":"f","ams":[{"id":"0","info":"1002","tray":[{"id":"0","tray_type":"PLA","tray_info_idx":"GFA01","tray_color":"DE4343FF","remain":0},{"id":"1","tray_type":"PLA","tray_info_idx":"GFA16","tray_color":"918669FF","remain":0},{"id":"2","tray_type":"PETG","tray_info_idx":"GFG01","tray_color":"D6ABFF80","remain":0},{"id":"3","tray_type":"PLA","tray_info_idx":"GFA01","tray_color":"000000FF","remain":0}]}]},"vt_tray":{"id":"254","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"161616FF","remain":0}}}
    """#
    static let a1MiniCapturedVersion = #"{"info":{"command":"get_version","module":[{"name":"ota","hw_ver":"OTA","sw_ver":"01.07.02.00","product_name":"Bambu Lab A1 mini"},{"name":"esp32","hw_ver":"AP05","sw_ver":"01.16.39.58","product_name":""},{"name":"ams_f1/0","hw_ver":"AMS_F102","sw_ver":"00.00.08.15","product_name":"AMS Lite"}]}}"#

    // Allowlisted fields from ha-bambulab #1476. The report omits the
    // printer_type and includes one empty tray and an external placeholder.
    static let p1sCapturedStatus = #"""
    {"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING","nozzle_diameter":"0.4","nozzle_type":"stainless_steel",
     "ams":{"ams_exist_bits":"1","tray_exist_bits":"b","ams":[{"id":"0","info":"2003","tray":[
       {"id":"0","tray_type":"PETG","tray_color":"161616FF"},{"id":"1","tray_type":"PETG","tray_color":"FFFFFFFF"},
       {"id":"2"},{"id":"3","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"FFFFFFFF"}]}]},
     "vt_tray":{"id":"254","tray_type":"","tray_info_idx":"","tray_color":"00000000","remain":0}}}
    """#
    static let p1sCapturedVersion = #"{"info":{"command":"get_version","module":[{"name":"ota","hw_ver":"OTA","product_name":"Bambu Lab P1S","sw_ver":"01.08.02.00"},{"name":"esp32","hw_ver":"AP04","product_name":"","sw_ver":"01.11.35.64"}]}}"#

    // The public P2S AMS field notes document the cleared fields. The model,
    // envelope and configured-spool comparison are synthetic.
    static func p2sSyncStatus(cleared: Bool) -> Data {
        let tray = cleared
            ? #"{"id":"0","state":11,"tray_type":"","tray_info_idx":"","tray_color":"00000000"}"#
            : #"{"id":"0","state":11,"tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"000000FF"}"#
        return Data(#"""
        {"print":{"command":"push_status","msg":0,"printer_type":"N7","gcode_state":"IDLE","nozzle_diameter":"0.4",
         "ams":{"ams_exist_bits":"1","tray_exist_bits":"1","ams":[{"id":"0","info":"1003","tray":[\#(tray)]}]}}}
        """#.utf8)
    }

    // Synthetic values. Identity fields match the published A1 mini version capture.
    static let a1MiniVersion = #"{"info":{"command":"get_version","module":[{"name":"ota","product_name":"Bambu Lab A1 mini","sw_ver":"01.07.02.00"},{"name":"esp32","hw_ver":"AP05"}]}}"#
    // A1 mini firmware may return both project identifiers without a product label.
    // Synthetic subset only. No device or component identifiers.
    static let a1MiniProjects = #"{"info":{"command":"get_version","module":[{"name":"ota","project_name":"N1","sw_ver":"01.04.00.00"},{"name":"esp32","project_name":"N1","hw_ver":"AP05"}]}}"#
    static let a1MiniAMS = #"""
    {"print":{"command":"push_status","msg":0,"gcode_state":"IDLE","nozzle_diameter":"0.4","ams":{"ams_exist_bits":"1","tray_exist_bits":"f","ams":[{"id":"0","tray":[{"id":"0","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"EBEBEBFF"},{"id":"1","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"0086D6FF"},{"id":"2","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"D85A05FF"},{"id":"3","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"218959FF"}]}]}}}
    """#

    #if targetEnvironment(simulator)
    fileprivate static func rackStationID(for printer: StudioRackPrinter) -> Int {
        printer == .h3c ? 32 : 33
    }

    static func rackReport(printer: StudioRackPrinter, compatible: Bool) -> Data {
        let code = printer == .h3c ? "N10" : "N11-V2"
        let holder = printer == .h3c ? 131 : 133
        let state = printer == .h3c ? 32 : compatible ? 128 : 0
        let station = rackStationID(for: printer)
        let occupant = (station << 8) | (compatible ? 2 : 3)
        let amsBits = printer == .h3c ? "2000" : "4000"
        let trayBits = printer == .h3c ? "40000000" : "8000000000"
        let amsInfo = printer == .h3c ? "e06" : "e07"
        return Data(#"""
        {"print":{"command":"push_status","msg":0,"printer_type":"\#(code)","gcode_state":"IDLE",
          "device":{"holder":{"stat":0,"info2":\#(holder)},"extruder":{"state":1,"info":[{"id":0}]},
          "nozzle":{"exist":262144,"hc":4,"state":0,"info":[{"id":18,"addr_id":2,"diameter":0.4,"type":"HS01","stat":\#(state),"snow":\#(occupant)}]}},
          "ams":{"ams_exist_bits":"\#(amsBits)","tray_exist_bits":"\#(trayBits)",
          "ams":[{"id":"\#(station)","info":"\#(amsInfo)","tray":[{"id":"2","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"EBEBEBFF"}]}]}}}
        """#.utf8)
    }

    static func rackReport(fixture: String) -> Data? {
        switch fixture {
        case "sync-h3c-rack": return rackReport(printer: .h3c, compatible: true)
        case "sync-h3c-rack-mismatch": return rackReport(printer: .h3c, compatible: false)
        case "sync-p3c-rack": return rackReport(printer: .p3c, compatible: true)
        case "sync-p3c-rack-unloaded": return rackReport(printer: .p3c, compatible: false)
        default: return nil
        }
    }

    fileprivate static var conflictingA1MiniStatus: String {
        a1MiniAMS.replacingOccurrences(of: #""msg":0"#, with: #""msg":0,"printer_type":"O1C2""#)
    }

    /// Synthetic exact full report; no network or printer commands.
    static var syncRouting: String {
        sync.replacingOccurrences(of: #"{"id":0},{"id":1}"#,
            with: #"{"id":0,"snow":0,"info":2},{"id":1,"snow":65535,"info":0}"#)
    }
    // The Away sheet keeps this identical A4 report throughout. Only
    // Companion's separate, authenticated model evidence changes on refresh.
    static let productOnlyH2C = ProcessInfo.processInfo.environment["STUDIO_UI_TEST_H2C_PRODUCT_ONLY"] == "1"
    static let awayHotendReport = Data((productOnlyH2C
        ? sync.replacingOccurrences(of: #""printer_type":"O1C2""#, with: #""fun":"1000000000000000""#)
        : sync)
        .replacingOccurrences(of: #""tray_exist_bits":"1""#, with: #""tray_exist_bits":"8""#)
        .replacingOccurrences(of: #""tray":[{"id":"0""#, with: #""tray":[{"id":"3""#).utf8)
    // Record each request before the controller can read status in the
    // same turn. Transport callbacks are not restricted to the main actor.
    fileprivate static let awayHotendCounters = OSAllocatedUnfairLock(initialState: (reads: 0, commands: 0))
    static var awayHotendEvidence: (reads: Int, commands: Int) { awayHotendCounters.withLock { $0 } }

    static var syncMixedNozzles: Data {
        var report = try! JSONSerialization.jsonObject(with: Data(sync.utf8)) as! [String: Any]
        var printReport = report["print"] as! [String: Any]
        var device = printReport["device"] as! [String: Any]
        device["nozzle"] = ["info": [
            ["id": 0, "diameter": 0.4, "type": "HS01", "stat": 0],
            ["id": 1, "diameter": 0.4, "type": "HS01", "stat": 0],
            ["id": 16, "diameter": 0.2, "type": "HS01", "stat": 0],
            ["id": 17, "diameter": 0.6, "type": "HS01", "stat": 0]]]
        printReport["device"] = device; report["print"] = printReport
        return try! JSONSerialization.data(withJSONObject: report)
    }
    #endif
}

final class StudioDeviceFixtureTransport: StudioLANTransport {
    private let name: String
    private let taskFixtureID = UUID()
    private var printEvent: (@Sendable (StudioLANEvent) -> Void)?
    private var stopSerial: String?
    private static let fixtureLimiter = StudioStatusRequestLimiter()
    private var fixtureSerial: String { "synthetic-" + (ProcessInfo.processInfo.environment["STUDIO_UI_TEST_SESSION"] ?? "unscoped") }
    private var fixtureDeferred: DispatchWorkItem?
    private var fixtureGeneration = UUID()
    private var useFixtureLimiter: Bool { ProcessInfo.processInfo.environment["STUDIO_UI_TEST_STATUS_LIMITER"] == "p1" }
    init(name: String) { self.name = name }
    #if targetEnvironment(simulator)
    private var pairingSetup: StudioSetupBundle?
    convenience init(pairingSetup: StudioSetupBundle) {
        self.init(name: "phase3-idle")
        self.pairingSetup = pairingSetup
    }
    #endif
    var usesRemoteAccess: Bool {
        #if targetEnvironment(simulator)
        return [StudioDeviceUIFixture.stopAway, "phase3-remote-idle", "phase3-remote-printing", "print-hotends-away", "sync-a1-mini-companion", "sync-a1-capture-companion"].contains(name)
        #else
        return false
        #endif
    }
    /// Isolated print fixtures use an in-memory upload with a synthetic chain.
    var verifiedCertificateChain: [Data]? {
        #if targetEnvironment(simulator)
        return name == "flow-dynamics" || StudioDeviceUIFixture.syntheticProjectStarts.contains(name)
            ? [Data("synthetic-print-fixture".utf8)] : nil
        #else
        return nil
        #endif
    }


    func connect(host: String, serial: String, accessCode: String, event: @escaping @Sendable (StudioLANEvent) -> Void) {
        #if targetEnvironment(simulator)
        if let expected = pairingSetup,
           host != expected.printer.host || serial != expected.printer.serial || accessCode != expected.accessCode {
            event(.failed("The simulated printer rejected the connection."))
            return
        }
        // Even an accidental reconnect cannot turn this identity-only fixture
        // into a telemetry connection or construct a real network transport.
        if name == "phase3-storage-endpoint" || name == "saved-no-report" { return }
        if name == "phone-printer-rejected" {
            event(.failed("The printer declined the access code."))
            return
        }
        // Repeated interruption before subscription keeps the real backoff
        // running until the owner cancels this draft and tries again.
        if name == "add-p2s", host == "192.168.1.22", serial == "STUDIOTEST0003", accessCode == "12345677" {
            event(.interrupted("The printer could not be reached."))
            return
        }
        if name == "add-p2s", host != "192.168.1.22" || serial != "STUDIOTEST0003" || accessCode != "12345678" {
            event(.failed("The printer rejected the LAN access code. Check the code on the printer and reconnect."))
            return
        }
        #endif
        event(.connecting)
        event(.authenticating)
        event(.subscribed)
        #if targetEnvironment(simulator)
        if name == "phone-awaiting-report" {
            // Frozen clock, fake transport, and deliberately no full report.
            // Opening Connection must not restart this session or send a command.
            Task { @MainActor in StudioDeviceUIFixture.phoneTransportEvidence.recordConnection() }
            return
        }
        #endif
        #if targetEnvironment(simulator)
        if let report = StudioDeviceUIFixture.rackReport(fixture: name) {
            printEvent = event
            event(.message(report))
            return
        }
        if ["sync-a1-mini", "sync-a1-mini-companion", "sync-a1-mini-projects", "sync-a1-mini-conflict", "sync-a1-mini-external"].contains(name) {
            printEvent = event
            let report = name == "sync-a1-mini-external" ? StudioDeviceUIFixture.a1MiniExternal :
                name == "sync-a1-mini-conflict" ? StudioDeviceUIFixture.conflictingA1MiniStatus : StudioDeviceUIFixture.a1MiniAMS
            event(.message(Data(report.utf8)))
            let identity = name == "sync-a1-mini-projects" ? StudioDeviceUIFixture.a1MiniProjects : StudioDeviceUIFixture.a1MiniVersion
            event(.message(Data(identity.utf8)))
            if name == "sync-a1-mini-conflict" {
                event(.message(Data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.07.02.00"}]}}"#.utf8)))
            }
            return
        }
        if ["sync-a1-capture", "sync-a1-capture-companion"].contains(name) {
            printEvent = event
            event(.message(Data(StudioDeviceUIFixture.a1CapturedStatus.utf8)))
            event(.message(Data(StudioDeviceUIFixture.a1CapturedVersion.utf8)))
            return
        }
        if name == "sync-p2s-cleared" || name == "add-p2s" {
            printEvent = event
            event(.message(StudioDeviceUIFixture.p2sSyncStatus(cleared: name == "sync-p2s-cleared")))
            return
        }
        if name == "sync-p1s-capture" {
            printEvent = event
            event(.message(Data(StudioDeviceUIFixture.p1sCapturedStatus.utf8)))
            event(.message(Data(StudioDeviceUIFixture.p1sCapturedVersion.utf8)))
            return
        }
        #endif
        if useFixtureLimiter { _ = Self.fixtureLimiter.request(serial: fixtureSerial) }
        if name != "unknown" && name != "sync-p2s-print-retry" {
            let version = name == "sync-active-p1s" ? StudioDeviceUIFixture.p1sCapturedVersion : StudioDeviceUIFixture.version
            event(.message(Data(version.utf8)))
        }
        #if targetEnvironment(simulator)
        if name == StudioDeviceUIFixture.stopAway || name == StudioDeviceUIFixture.stopRecheck {
            stopSerial = serial
            printEvent = event
            let id = taskFixtureID
            Task { @MainActor in StudioDeviceUIFixture.stopEvidence.attach(id, event: event) }
            if name == StudioDeviceUIFixture.stopAway {
                event(.message(StudioDeviceUIFixture.stopReport("RUNNING")))
                event(.message(Data(#"{"print":{"command":"push_status","msg":1,"gcode_state":"PAUSE"}}"#.utf8)))
            } else {
                event(.message(StudioDeviceUIFixture.stopReport("PAUSE", identified: false)))
            }
            return
        }
        if name.hasPrefix("phase3-") {
            if name == StudioDeviceUIFixture.phoneAlertAck {
                printEvent = event
                Task { @MainActor in StudioDeviceUIFixture.phoneTransportEvidence.recordConnection() }
            }
            event(.message(StudioDeviceUIFixture.phase3Report(name)))
            return
        }
        if name == "print-hotends" || name == "print-hotends-away" {
            printEvent = event
            event(.message(name == "print-hotends-away" ? StudioDeviceUIFixture.awayHotendReport : Data(StudioDeviceUIFixture.sync.utf8)))
            return
        }
        if name == "dropdown-stream" {
            let id = taskFixtureID
            Task { @MainActor in StudioDeviceUIFixture.attachDropdown(event, id: id) }
            return
        }
        if name == "motion-idle" {
            event(.message(StudioDeviceUIFixture.motionIdle))
            return
        }
        if name == "sync-active-p1s" {
            event(.message(Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"C12","gcode_state":"IDLE","nozzle_diameter":"0.4","nozzle_type":"hardened_steel","ams":{"ams_exist_bits":"1","tray_exist_bits":"3","ams":[{"id":"0","tray":[{"id":"0","tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"000000FF"},{"id":"1","tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"D85A05FF"}]}]}}}"#.utf8))); return
        }
        if name == "sync-mixed-nozzles" || name == "sync-ambiguous-nozzles" {
            let report = name == "sync-mixed-nozzles" ? StudioDeviceUIFixture.syncMixedNozzles :
                Data(StudioDeviceUIFixture.sync
                    .replacingOccurrences(of: #""diameter":0.4"#, with: #""diameter":0.6"#)
                    .replacingOccurrences(of: #""id":16,"diameter":0.6"#, with: #""id":16,"diameter":0.2"#).utf8)
            event(.message(report)); return
        }
        if name == "preparing" {
            event(.message(StudioDeviceUIFixture.preparing))
            return
        }
        if ["filament", "filament-track-switch", "flow-dynamics"].contains(name) {
            let variant = name
            Task { @MainActor in StudioFilamentUIFixture.shared.attach(event, trackSwitch: variant == "filament-track-switch",
                                                                       flowDynamics: variant == "flow-dynamics") }
            return
        }
        if name == "sync" || StudioDeviceUIFixture.delayedSyncNames.contains(name) {
            let id = taskFixtureID, mode = name
            Task { @MainActor in StudioDeviceUIFixture.attachDelayedSync(event, id: id, mode: mode) }
            return
        }
        #endif
        let report = name == "sync" ? StudioDeviceUIFixture.sync : (name == "monitoring" ? StudioDeviceUIFixture.monitoring : StudioDeviceUIFixture.unknown)
        if name == "task-controls" {
            let id = taskFixtureID
            Task { @MainActor in StudioDeviceUIFixture.attachTaskFixture(event, id: id) }
            event(.message(StudioDeviceUIFixture.taskReport(state: "RUNNING")))
        } else { event(.message(Data(report.utf8))) }
    }
    func disconnect() {
        fixtureGeneration = UUID(); fixtureDeferred?.cancel(); fixtureDeferred = nil
        printEvent = nil; stopSerial = nil
        #if targetEnvironment(simulator)
        if name == StudioDeviceUIFixture.stopAway || name == StudioDeviceUIFixture.stopRecheck {
            let id = taskFixtureID
            Task { @MainActor in StudioDeviceUIFixture.stopEvidence.detach(id) }
            return
        }
        if name == "dropdown-stream" {
            let id = taskFixtureID
            Task { @MainActor in StudioDeviceUIFixture.detachDropdown(id: id) }
            return
        }
        if ["filament", "filament-track-switch", "flow-dynamics"].contains(name) { Task { @MainActor in StudioFilamentUIFixture.shared.detach() }; return }
        if name == "sync" || StudioDeviceUIFixture.delayedSyncNames.contains(name) {
            let id = taskFixtureID
            Task { @MainActor in StudioDeviceUIFixture.detachDelayedSync(id: id) }
            return
        }
        #endif
        guard name == "task-controls" else { return }
        let id = taskFixtureID
        Task { @MainActor in StudioDeviceUIFixture.detachTaskFixture(id: id) }
    }
    #if targetEnvironment(simulator)
    func sendConfirmedStop(_ json: Data, permit: StudioStopPublicationPermit, completion: @escaping @Sendable (Bool) -> Void) {
        guard let event = printEvent, let serial = stopSerial else { completion(false); return }
        let id = taskFixtureID
        Task { @MainActor in
            let evidence = StudioDeviceUIFixture.stopEvidence
            guard !evidence.stopped,
                  let packet = try? JSONDecoder().decode([String: [String: String]].self, from: json),
                  let sequence = packet["print"]?["sequence_id"], sequence == permit.sequence,
                  packet == ["print": ["command": "stop", "param": "", "sequence_id": sequence]],
                  permit.publish(serial: serial, { evidence.stopped = true }) else {
                completion(false); return
            }
            evidence.detach(id)
            evidence.commands += 1
            completion(true)
            let reply = ["print": ["command": "stop", "sequence_id": sequence, "result": "success"]]
            event(.message(try! JSONEncoder().encode(reply)))
            event(.message(StudioDeviceUIFixture.stopReport("FAILED")))
        }
    }

    func sendPrinterCommand(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) {
        if name == "phone-awaiting-report" {
            Task { @MainActor in StudioDeviceUIFixture.phoneTransportEvidence.recordAttempt(); completion(false) }
            return
        }
        if name == StudioDeviceUIFixture.phoneAlertAck {
            let printEvent = self.printEvent
            // Publish the attempt before any synthetic delivery or reply.
            // A separate Task could acknowledge before the UI evidence updated.
            Task { @MainActor in
                StudioDeviceUIFixture.phoneTransportEvidence.recordAttempt()
                guard let printEvent, let envelope = try? JSONDecoder().decode([String: [String: String]].self, from: json),
                      envelope.count == 1, let body = envelope["print"], let sequence = body["sequence_id"],
                      UInt32(sequence) != nil, let command = body["command"], command == "resume",
                      let job = body["job_id"], job == "37", let error = body["err"], error == String(0x0300_8016),
                      body["param"] == "reserve", body.count == 5 else { completion(false); return }
                let reply = ["print": ["command": command, "sequence_id": sequence, "result": "success",
                                       "job_id": job, "err": error]]
                guard let data = try? JSONEncoder().encode(reply) else { completion(false); return }
                completion(true)
                printEvent(.message(data))
            }
            return
        }
        if name == "print-hotends-away" {
            StudioDeviceUIFixture.awayHotendCounters.withLock { $0.commands += 1 }
            completion(false)
            return // Even a read-only query must go through Companion.
        }
        if name == "saved-no-report" {
            Task { @MainActor in StudioDeviceUIFixture.savedNoReportEvidence.recordAttempt(); completion(false) }
            return
        }
        if StudioDeviceUIFixture.syntheticProjectStarts.contains(name) {
            sendSyntheticProject(json, completion: completion)
            return
        }
        if name == "print-hotends" {
            guard let envelope = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
                  let body = envelope["print"] as? [String: Any],
                  body["command"] as? String == "get_auto_nozzle_mapping",
                  let sequence = body["sequence_id"] as? String, let printEvent else { completion(false); return }
            let reply: [String: Any] = ["print": ["command": "get_auto_nozzle_mapping", "sequence_id": sequence,
                "result": "success", "version": body["version"] as? Int ?? 0, "mapping": [0]]]
            guard let data = try? JSONSerialization.data(withJSONObject: reply) else { completion(false); return }
            completion(true); printEvent(.message(data))
            return // Synthetic reply only. Every actuator command is refused.
        }
        if name == "dropdown-stream" {
            let id = taskFixtureID
            Task { @MainActor in
                StudioDeviceUIFixture.rejectDropdownCommand(id: id)
                completion(false)
            }
            return // Reject, count, never forward to another transport.
        }
        guard ["filament", "filament-track-switch", "flow-dynamics"].contains(name) else { completion(false); return }
        Task { @MainActor in completion(StudioFilamentUIFixture.shared.receive(json)) }
    }

    private func sendSyntheticProject(_ json: Data, completion: @escaping @Sendable (Bool) -> Void) {
        let model = name == "sync-h3c-rack" ? "N10" : name == "sync-p3c-rack" ? "N11-V2" : "N1"
        let rack = StudioRackPrinter(code: model)
        let mapping = rack.map { ["ams_id": StudioDeviceUIFixture.rackStationID(for: $0), "slot_id": 2] } ??
            ["ams_id": 255, "slot_id": 0]
        let tray = rack.map { $0.trayBase + 2 } ?? -1
        guard let printEvent,
              let envelope = try? JSONSerialization.jsonObject(with: json) as? [String: [String: Any]],
              let fields = envelope["print"], let sequence = fields["sequence_id"] as? String,
              fields["command"] as? String == "project_file", fields["param"] as? String == "Metadata/plate_1.gcode",
              fields["file"] as? String == "synthetic-project.gcode.3mf", fields["use_ams"] as? Bool == (model != "N1"),
              fields["ams_mapping"] as? [Int] == [tray], fields["ams_mapping2"] as? [[String: Int]] == [mapping],
              fields["nozzle_mapping"] == nil else { completion(false); return }
        let ack = ["print": ["command": "project_file", "sequence_id": sequence, "result": "success"]]
        let status: [String: Any] = ["print": [
            "command": "push_status", "msg": 1, "printer_type": model, "gcode_state": "RUNNING",
            "gcode_file": "synthetic-project.gcode.3mf", "subtask_id": fields["subtask_id"] as? String ?? "0"
        ]]
        guard let response = try? JSONSerialization.data(withJSONObject: ack),
              let report = try? JSONSerialization.data(withJSONObject: status) else { completion(false); return }
        completion(true)
        printEvent(.message(response))
        printEvent(.message(report))
    }
    #endif
    #if targetEnvironment(simulator)
    func requestPrintStatus(_ read: StudioStatusRequestLimiter.PrintRead, serial: String) -> StudioStatusRequestLimiter.Decision {
        guard name == "sync-p2s-print-retry" else { requestFullStatus(); return .sent }
        let decision = Self.fixtureLimiter.requestForPrint(read, serial: fixtureSerial)
        if decision == .sent, read == .review {
            let id = taskFixtureID
            Task { @MainActor in StudioDeviceUIFixture.requestDelayedSync(id: id) }
        }
        return decision
    }
    #endif
    func requestFullStatus() { requestFixtureStatus(interactive: false) { _ in } }
    func requestFullStatus(completion: @escaping @Sendable (StudioStatusRequestLimiter.Decision?) -> Void) {
        requestFixtureStatus(interactive: true, completion: completion)
    }
    private func requestFixtureStatus(interactive: Bool, completion: @escaping @Sendable (StudioStatusRequestLimiter.Decision?) -> Void) {
        guard useFixtureLimiter else { publishFullStatus(interactive: interactive); completion(.sent); return }
        let decision = Self.fixtureLimiter.request(serial: fixtureSerial)
        fixtureDeferred?.cancel(); fixtureDeferred = nil
        switch decision {
        case .sent: publishFullStatus(interactive: interactive)
        case .deferred(_, let delay):
            let generation = fixtureGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.fixtureGeneration == generation else { return }
                self.requestFixtureStatus(interactive: interactive) { _ in }
            }
            fixtureDeferred = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        completion(decision)
    }
    private func publishFullStatus(interactive: Bool) {
        #if targetEnvironment(simulator)
        if name == StudioDeviceUIFixture.stopAway || name == StudioDeviceUIFixture.stopRecheck {
            let event = printEvent
            Task { @MainActor in
                let evidence = StudioDeviceUIFixture.stopEvidence
                evidence.reads += 1
                event?(.message(StudioDeviceUIFixture.stopReport(evidence.stopped ? "FAILED" : "PAUSE")))
            }
            return
        }
        if let report = StudioDeviceUIFixture.rackReport(fixture: name) {
            printEvent?(.message(report))
            return
        }
        if name == "print-hotends-away" {
            if interactive { StudioDeviceUIFixture.awayHotendCounters.withLock { $0.reads += 1 } }
            printEvent?(.message(StudioDeviceUIFixture.awayHotendReport))
            return
        }
        if name == "sync-p1s-capture" {
            printEvent?(.message(Data(StudioDeviceUIFixture.p1sCapturedStatus.utf8)))
            return
        }
        if name == "sync-p2s-cleared" || name == "add-p2s" {
            printEvent?(.message(StudioDeviceUIFixture.p2sSyncStatus(cleared: name == "sync-p2s-cleared")))
            return
        }
        if ["sync-a1-capture", "sync-a1-capture-companion"].contains(name) {
            printEvent?(.message(Data(StudioDeviceUIFixture.a1CapturedStatus.utf8)))
            return
        }
        if ["sync-a1-mini", "sync-a1-mini-companion", "sync-a1-mini-projects", "sync-a1-mini-conflict", "sync-a1-mini-external"].contains(name) {
            let report = name == "sync-a1-mini-external" ? StudioDeviceUIFixture.a1MiniExternal :
                name == "sync-a1-mini-conflict" ? StudioDeviceUIFixture.conflictingA1MiniStatus : StudioDeviceUIFixture.a1MiniAMS
            printEvent?(.message(Data(report.utf8)))
            return
        }
        if name == StudioDeviceUIFixture.phoneAlertAck {
            printEvent?(.message(StudioDeviceUIFixture.phase3Report(name)))
            return
        }
        if name == "dropdown-stream" {
            let id = taskFixtureID
            Task { @MainActor in StudioDeviceUIFixture.publishDropdownReport(id: id) }
            return
        }
        if ["filament", "filament-track-switch", "flow-dynamics"].contains(name) {
            Task { @MainActor in StudioFilamentUIFixture.shared.publishRequestedStatus(interactive: interactive) }
            return
        }
        if name == "sync-p2s-print-retry" { return }
        if name == "sync" || StudioDeviceUIFixture.delayedSyncNames.contains(name) {
            let id = taskFixtureID
            Task { @MainActor in StudioDeviceUIFixture.requestDelayedSync(id: id) }
            return
        }
        #endif
        guard name == "task-controls" else { return }
        let id = taskFixtureID
        Task { @MainActor in StudioDeviceUIFixture.repeatTaskReport(id: id) }
    }
}
