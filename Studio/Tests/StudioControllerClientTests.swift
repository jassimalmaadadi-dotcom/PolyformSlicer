import Synchronization
import Foundation
import Security
import UIKit
import X509
import XCTest
@testable import Studio

@MainActor final class StudioControllerClientTests: XCTestCase {
    func testTwoSimulatorsPublishIndependentPrinterLists() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let role = env["STUDIO_FLEET_ROLE"] else {
            throw XCTSkip("Requires the two-device Companion HTTPS test")
        }
        let presence = try XCTUnwrap(StudioMobilePresence.current)
        XCTAssertEqual(role, presence.device.rawValue)
        let installation = UUID()
        let certificate = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(env["STUDIO_SMOKE_CERT"])))
        let config = try StudioControllerConfiguration(address: try XCTUnwrap(env["STUDIO_SMOKE_URL"]),
            certificate: certificate, fingerprint: try XCTUnwrap(env["STUDIO_SMOKE_PIN"]))
        let session = URLSessionConfiguration.ephemeral
        session.httpAdditionalHeaders = ["X-Smoke-Client": role]
        let api = try StudioControllerClient(configuration: config, token: try XCTUnwrap(env["STUDIO_SMOKE_TOKEN"]),
                                              sessionConfiguration: session)
        defer { api.invalidate() }
        let controller = try await api.status().session_id
        let run = try XCTUnwrap(env["STUDIO_FLEET_RUN"].flatMap(UUID.init(uuidString:)))
        func checkpoint(_ phase: Int) async throws {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("fleet-\(run.uuidString)-\(phase)")
            try Data().write(to: file)
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(180))
            while !FileManager.default.fileExists(atPath: file.appendingPathExtension("next").path) {
                if clock.now >= deadline { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try await checkpoint(0)
        typealias Inventory = StudioMobileFleetInventory
        func printer(_ name: String, _ octet: Int) throws -> Inventory.Printer {
            let address = "192.168.72." + String(octet)
            return try XCTUnwrap(Inventory.Printer(.init(name: name, host: address, serial: "FLEETTEST" + String(octet))))
        }
        let isPad = role == "ipad"
        let main = try printer("Main", 10), shared = try printer("Shared", 11)
        let personal = try printer(isPad ? "Pad printer" : "Phone printer", isPad ? 12 : 13)
        for phase in 1...4 {
            let printers: [Inventory.Printer]
            if isPad && phase >= 3 { printers = [] }
            else if (isPad && phase >= 2) || phase == 4 { printers = [main, personal] }
            else { printers = [main, shared, personal] }
            let selected = printers.isEmpty ? nil : ((phase == 1 && isPad) || (phase == 2 && !isPad) ? shared : personal)
            let states = printers.filter { $0 != main }.map {
                Inventory.Observation(id: $0.id, state: $0 == shared ? "idle" : isPad ? "paused" : "printing", age_seconds: 0)
            }
            let inventory = Inventory(printers: printers, selected: selected?.id, observations: states)
            try await api.reportFleet(.init(inventory: inventory, presence: presence, installation: installation,
                                            controllerSession: controller, revision: phase))
            try await checkpoint(phase)
        }
        if !isPad {
            let released = FileManager.default.temporaryDirectory.appendingPathComponent("fleet-\(run.uuidString)-ipad-offline")
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(80))
            while !FileManager.default.fileExists(atPath: released.path) {
                if clock.now >= deadline { throw URLError(.timedOut) }
                _ = try await api.status()
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    func testSharedMacCompanionRecoversBothMobileClients() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let role = env["STUDIO_SMOKE_ROLE"] else {
            throw XCTSkip("Requires the isolated shared Companion HTTPS harness")
        }
        XCTAssertEqual(role, UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
        let runID = try XCTUnwrap(env["STUDIO_SMOKE_RUN"].flatMap(UUID.init(uuidString:)))
        let controller = try XCTUnwrap(env["STUDIO_SMOKE_CONTROLLER"].flatMap(UUID.init(uuidString:)))
        let certificate = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(env["STUDIO_SMOKE_CERT"])))
        let config = try StudioControllerConfiguration(address: try XCTUnwrap(env["STUDIO_SMOKE_URL"]),
            certificate: certificate, fingerprint: try XCTUnwrap(env["STUDIO_SMOKE_PIN"]))
        let session = URLSessionConfiguration.ephemeral
        session.httpAdditionalHeaders = ["X-Smoke-Client": role]
        let api = try StudioControllerClient(configuration: config, token: try XCTUnwrap(env["STUDIO_SMOKE_TOKEN"]),
                                             sessionConfiguration: session, readTimeout: 3)
        defer { api.invalidate() }
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("studio-smoke-\(runID.uuidString).json")
        let start = ProcessInfo.processInfo.systemUptime
        var milestones: [String: Double] = [:]
        func record(_ name: String) throws {
            milestones[name] = ProcessInfo.processInfo.systemUptime - start
            try JSONEncoder().encode(milestones).write(to: marker, options: .atomic)
        }

        var firstPrinter: StudioControllerStatus.Printer?
        var sessionID: UUID?
        var subscriptionID: UUID?
        while ProcessInfo.processInfo.systemUptime - start < 240 {
            if FileManager.default.fileExists(atPath: marker.appendingPathExtension("pause").path) {
                if milestones["pausedReading"] == nil { try record("pausedReading") }
                try await Task.sleep(for: .milliseconds(250))
                continue
            }
            do {
                let health = try await api.health()
                XCTAssertTrue(health.ok)
                XCTAssertEqual(health.controller_id, controller)
                let status = try await api.status()
                XCTAssertEqual(status.controller_id, controller)
                XCTAssertTrue(status.worker.connected)
                if let sessionID { XCTAssertEqual(status.session_id, sessionID) }
                if firstPrinter == nil, let printer = status.printer {
                    XCTAssertEqual(printer.state, "idle")
                    XCTAssertEqual(printer.identity?.source, "lan_authenticated_mqtt")
                    XCTAssertEqual(printer.identity?.serial_sha256, env["STUDIO_SMOKE_SERIAL_HASH"])
                    XCTAssertLessThan(abs(printer.observed_at.timeIntervalSinceNow), 12)
                    sessionID = status.session_id
                    subscriptionID = try XCTUnwrap(status.printer_model_subscription?.session_id)
                    firstPrinter = printer
                    try record("online")
                } else if firstPrinter != nil, status.printer == nil, milestones["withoutPrinter"] == nil {
                    XCTAssertNil(status.printer_model_subscription)
                    try record("withoutPrinter")
                } else if milestones["offline"] != nil, milestones["restored"] == nil,
                          let printer = status.printer, let firstPrinter {
                    XCTAssertEqual(printer.state, "paused")
                    XCTAssertEqual(printer.id, firstPrinter.id)
                    XCTAssertEqual(printer.identity, firstPrinter.identity)
                    XCTAssertGreaterThan(printer.observed_at, firstPrinter.observed_at)
                    XCTAssertLessThan(abs(printer.observed_at.timeIntervalSinceNow), 12)
                    XCTAssertNotEqual(try XCTUnwrap(status.printer_model_subscription?.session_id), subscriptionID)
                    try record("restored")
                } else if milestones["pausedReading"] != nil, milestones["resumedReading"] == nil {
                    XCTAssertEqual(status.printer?.state, "paused")
                    XCTAssertEqual(status.printer?.identity, firstPrinter?.identity)
                    try record("resumedReading")
                } else if milestones["restored"] != nil,
                          FileManager.default.fileExists(atPath: marker.appendingPathExtension("finish").path) {
                    XCTAssertEqual(status.printer?.state, "paused")
                    try record("completed")
                    return
                }
            } catch let error as URLError {
                guard milestones["withoutPrinter"] != nil, [.cannotConnectToHost, .networkConnectionLost,
                    .notConnectedToInternet, .timedOut].contains(error.code) else { throw error }
                if milestones["offline"] == nil { try record("offline") }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        XCTFail("Timed out after milestones \(milestones.keys.sorted())")
    }

    private func motionConfirmation() -> StudioControllerMotionAcknowledgment {
        let review = StudioControllerMotionReview(job_id: UUID(), kind: .home, created_at: Date(timeIntervalSince1970: 1_792_173_600),
            printer_serial_sha256: String(repeating: "a", count: 64), record_sha256: String(repeating: "b", count: 64),
            binding_sha256: String(repeating: "c", count: 64))
        return .init(context: .init(controllerID: UUID(), sessionID: UUID(), review: review), clientInstanceID: UUID())
    }
    private func motionResolution(_ request: StudioControllerMotionAcknowledgment) -> [String: Any] {
        ["schema_version": 1, "acknowledgment_id": request.acknowledgment_id.uuidString,
         "job_id": request.context.review.job_id.uuidString, "kind": "home", "resolved_at": "2026-10-25T19:00:00Z",
         "printer_serial_sha256": request.printer_serial_sha256, "record_sha256": request.record_sha256,
         "binding_sha256": request.binding_sha256]
    }

    func testMotionAcknowledgmentUsesOnlyTheBoundReviewRouteAndExactRequestFields() async throws {
        let confirmation = motionConfirmation(), calls = ControllerCallCount()
        let bytes = try JSONSerialization.data(withJSONObject: ["resolution": motionResolution(confirmation)])
        let api = try client { request in
            calls.increment()
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/jobs/" + confirmation.context.review.job_id.uuidString.lowercased() + "/motion-acknowledgment")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: controllerRequestBody(request)) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["schema_version", "acknowledgment_id", "controller_id", "session_id", "client_instance_id",
                "printer_serial_sha256", "record_sha256", "binding_sha256", "previous_motion_finished", "no_motion_pending", "no_retry_confirmed"])
            for (key, value) in [("acknowledgment_id", confirmation.acknowledgment_id), ("controller_id", confirmation.controller_id),
                                 ("session_id", confirmation.session_id), ("client_instance_id", confirmation.client_instance_id)] {
                XCTAssertEqual((body[key] as? String).flatMap(UUID.init(uuidString:)), value)
            }
            XCTAssertEqual(body["record_sha256"] as? String, confirmation.record_sha256)
            XCTAssertEqual(body["binding_sha256"] as? String, confirmation.binding_sha256)
            XCTAssertEqual(body["printer_serial_sha256"] as? String, confirmation.printer_serial_sha256)
            for key in ["previous_motion_finished", "no_motion_pending", "no_retry_confirmed"] { XCTAssertEqual(body[key] as? Bool, true) }
            return (200, bytes)
        }
        defer { api.invalidate() }
        let response = try await api.acknowledgeMotion(confirmation)
        XCTAssertTrue(response.matches(confirmation)); XCTAssertEqual(calls.value, 1)
    }

    func testMotionAcknowledgmentRejectsEveryMismatchedReceiptAndNeverRetriesAmbiguousReplies() async throws {
        let confirmation = motionConfirmation()
        let changes: [(String, Any)] = [("schema_version", 2), ("schema_version", true), ("schema_version", 1.5),
            ("acknowledgment_id", UUID().uuidString), ("job_id", UUID().uuidString), ("kind", "jog"),
            ("printer_serial_sha256", String(repeating: "d", count: 64)), ("record_sha256", String(repeating: "d", count: 64)),
            ("binding_sha256", String(repeating: "d", count: 64)), ("resolved_at", "not-a-date")]
        for (key, value) in changes {
            var resolution = motionResolution(confirmation); resolution[key] = value
            let bytes = try JSONSerialization.data(withJSONObject: ["resolution": resolution]), calls = ControllerCallCount()
            let api = try client { _ in calls.increment(); return (200, bytes) }; defer { api.invalidate() }
            do { _ = try await api.acknowledgeMotion(confirmation); XCTFail("Accepted wrong \(key)") } catch {}
            XCTAssertEqual(calls.value, 1)
        }
        for mode in ["timeout", "unreadable", "server-error"] {
            let calls = ControllerCallCount()
            let api = try client { _ in
                calls.increment()
                if mode == "timeout" { throw URLError(.timedOut) }
                return (mode == "server-error" ? 500 : 200, Data("{}".utf8))
            }
            defer { api.invalidate() }
            do { _ = try await api.acknowledgeMotion(confirmation); XCTFail("Accepted ambiguous reply") } catch {}
            XCTAssertEqual(calls.value, 1, "No automatic retry after \(mode)")
        }
    }

    func testAcceptedTLSOrHTTPResponsePermanentlyClosesPeerFallbackGate() {
        let rejected = StudioControllerPeerVerification()
        XCTAssertFalse(rejected.rejectedBeforeAuthentication)
        rejected.record(accepted: false)
        XCTAssertTrue(rejected.rejectedBeforeAuthentication)
        rejected.record(accepted: true)
        XCTAssertFalse(rejected.rejectedBeforeAuthentication)
        rejected.record(accepted: false)
        XCTAssertFalse(rejected.rejectedBeforeAuthentication, "Later TLS failures cannot become initial peer fallback")
        let accepted = StudioControllerPeerVerification()
        accepted.record(accepted: true); accepted.record(accepted: false)
        XCTAssertFalse(accepted.rejectedBeforeAuthentication)
    }

    func testPushRegistrationIsBoundAndUsesOnlyTheRegistrationRoute() async throws {
        let controller = UUID(), session = UUID(), installation = UUID(), token = String(repeating: "a", count: 64)
        let calls = ControllerCallCount()
        let bytes = try JSONSerialization.data(withJSONObject: ["installation_id": installation.uuidString.lowercased(), "enabled": true, "configured": true])
        let api = try client { request in
            calls.increment()
            XCTAssertEqual(request.url?.path, "/v1/print-notifications/installations")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: controllerRequestBody(request)) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["controller_id", "session_id", "installation_id", "device_token", "enabled"])
            XCTAssertEqual(body["controller_id"] as? String, controller.uuidString.lowercased())
            XCTAssertEqual(body["session_id"] as? String, session.uuidString.lowercased())
            XCTAssertEqual(body["device_token"] as? String, token)
            return (200, bytes)
        }
        defer { api.invalidate() }
        let result = try await api.registerPrintNotifications(controllerID: controller, sessionID: session, installationID: installation, token: token, enabled: true)
        XCTAssertTrue(result.configured); XCTAssertEqual(result.installation_id, installation)
        XCTAssertEqual(calls.value, 1)
    }

    func testPushRegistrationRejectsWrongIdentityAndNeverRetriesLostReplies() async throws {
        let installation = UUID()
        for mode in ["wrong-id", "timeout", "oversize"] {
            let calls = ControllerCallCount()
            let api = try client { _ in
                calls.increment()
                if mode == "timeout" { throw URLError(.timedOut) }
                if mode == "oversize" { return (200, Data(repeating: 32, count: 4097)) }
                return (200, try JSONSerialization.data(withJSONObject: ["installation_id": UUID().uuidString, "enabled": true, "configured": true]))
            }
            defer { api.invalidate() }
            do {
                _ = try await api.registerPrintNotifications(controllerID: UUID(), sessionID: UUID(), installationID: installation, token: String(repeating: "b", count: 64), enabled: true)
                XCTFail("Invalid registration response was accepted: \(mode)")
            } catch {}
            XCTAssertEqual(calls.value, 1)
        }
    }
    func testActualPythonHTTPStatusCarriesOptionalSerialProofWithoutInventingCloudReadiness() async throws {
        guard let directory = ProcessInfo.processInfo.environment["GUARDED_PYTHON_FIXTURE_DIR"] else {
            throw XCTSkip("Independent Python HTTP samples are supplied by the qualification harness.")
        }
        for name in ["selected-device-status", "missing-scene-status", "legacy-status"] {
            let data = try Data(contentsOf: URL(fileURLWithPath: directory).appendingPathComponent(name + ".json"))
            let api = try client { _ in (200, data) }; defer { api.invalidate() }
            let report = try await api.status()
            XCTAssertFalse(report.capabilities["print"] ?? true)
            if name == "selected-device-status" {
                XCTAssertEqual(report.printer?.identity?.source, "connect_selected_device_ui")
                XCTAssertEqual(report.printer?.identity?.serial_sha256, StudioControllerConfiguration.sha256(Data("SYNTHETIC12345".utf8)))
                XCTAssertNil(report.printer?.cloud_connected)
                XCTAssertEqual(report.printer?.state, "unknown")
            } else { XCTAssertNil(report.printer?.identity) }
        }
    }
    func testActualPythonPrintTrackingWireKeepsUnknownOutcomeAndBoundReceipts() async throws {
        guard let directory = ProcessInfo.processInfo.environment["GUARDED_PYTHON_FIXTURE_DIR"] else { throw XCTSkip("Supply current Python tracking wire fixtures") }
        for name in ["tracking-preparing","tracking-printing","tracking-finished","tracking-acknowledged","tracking-recovered"] {
            let data = try Data(contentsOf:URL(fileURLWithPath:directory).appendingPathComponent(name + ".json"))
            struct Envelope: Decodable { let job: StudioControllerJob }
            let decoded = try StudioControllerCoding.decoder().decode(Envelope.self,from:data).job
            let api = try client { _ in (200,data) };defer { api.invalidate() }
            let job = try await api.job(id:decoded.id)
            XCTAssertEqual(job.state,.uncertain)
            XCTAssertNotNil(job.print_observation ?? job.print_resolution)
            if let observed = job.print_observation { XCTAssertTrue(observed.matches(job)) }
            if let resolved = job.print_resolution { XCTAssertTrue(resolved.matches(job)) }
            if name == "tracking-preparing" { XCTAssertEqual(job.print_observation?.phase,"preparing");XCTAssertNil(job.print_resolution) }
            if name == "tracking-recovered" { XCTAssertNil(job.result);XCTAssertNotNil(job.recovered_print_result) }
        }
    }
    func testMalformedPresentIdentityIsRejectedWithoutChangingLegacyStatusSupport() async throws {
        let base: [String: Any] = ["api_version":1,"controller_id":controllerID.uuidString,"session_id":UUID().uuidString,
            "worker":["connected":true,"heartbeat_age_seconds":0],"capabilities":[:],
            "printer":["id":"synthetic-printer","name":"Same friendly name","state":"unknown",
                "observed_at":"2026-10-14T20:00:00Z","cloud_connected":NSNull()]]
        let proofs: [[String:Any]] = [[:], ["schema_version":1,"serial_sha256":String(repeating:"A",count:64),"source":"connect_about_ui"],
                ["schema_version":1,"serial_sha256":String(repeating:"a",count:64),"source":"name-match"]]
        for proof in proofs {
            var fields=base; var printer=fields["printer"] as! [String:Any]; printer["identity"]=proof; fields["printer"]=printer
            let data=try JSONSerialization.data(withJSONObject:fields), api=try client { _ in (200,data) }
            defer { api.invalidate() }
            do { _ = try await api.status(); XCTFail("Malformed identity must not become serial proof") }
            catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse) }
        }
    }
    func testReadOnlyDeadlineCancelsStalledHealthStatusAndContractRequests() async throws {
        for endpoint in ["health", "status", "contract"] {
            let session = URLSessionConfiguration.ephemeral
            session.protocolClasses = [ControllerStalledURLProtocol.self]
            let requestID = UUID().uuidString
            session.httpAdditionalHeaders = ["X-Controller-Deadline-Test": requestID]
            let readStarted = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let deadlineReached = expectation(description: "\(endpoint) reached the injected deadline after starting")
            let stopped = expectation(description: "\(endpoint) URLProtocol acknowledged cancellation")
            let returned = expectation(description: "\(endpoint) returned from its deadline")
            ControllerStalledURLProtocol.setObserver(.init(
                started: { readStarted.continuation.yield(()) },
                stopped: { stopped.fulfill() }), for: requestID)
            defer {
                readStarted.continuation.finish()
                ControllerStalledURLProtocol.setObserver(nil, for: requestID)
            }
            let api = try StudioControllerClient(configuration: StudioControllerTestFixture.configuration(),
                token: "synthetic-controller-token", sessionConfiguration: session, readTimeout: 0.05,
                waitForReadDeadline: { seconds in
                    XCTAssertEqual(seconds, 0.05)
                    for await _ in readStarted.stream {
                        try Task.checkCancellation()
                        deadlineReached.fulfill()
                        return
                    }
                    throw CancellationError()
                })
            let read = Task {
                defer { returned.fulfill() }
                let start = ProcessInfo.processInfo.systemUptime
                do {
                    switch endpoint {
                    case "health": _ = try await api.health()
                    case "status": _ = try await api.status()
                    default: _ = try await api.printReviewContract()
                    }
                    XCTFail("Stalled reads must terminate")
                } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut, endpoint) }
                XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2, endpoint)
                XCTAssertFalse(api.hasActiveRequests, "A timed-out request releases its route fence")
            }
            defer { read.cancel(); api.invalidate() }
            await fulfillment(of: [deadlineReached, stopped, returned], timeout: 2)
        }
    }

    func testReadOnlyDeadlineRespondsToLifecycleCancellationWithoutWaitingForTimeout() async throws {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [ControllerStalledURLProtocol.self]
        let starts = ControllerStalledURLProtocol.starts.value, stops = ControllerStalledURLProtocol.stops.value
        let api = try StudioControllerClient(configuration: StudioControllerTestFixture.configuration(),
            token: "synthetic-controller-token", sessionConfiguration: session)
        let task = Task { try await api.health() }
        for _ in 0..<1000 where ControllerStalledURLProtocol.starts.value == starts { await Task.yield() }
        XCTAssertGreaterThan(ControllerStalledURLProtocol.starts.value, starts)
        XCTAssertTrue(api.hasActiveRequests, "An active URLSession read holds its client route")
        let start = ProcessInfo.processInfo.systemUptime; task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled lifecycle must terminate its read") }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 2)
        for _ in 0..<1000 where ControllerStalledURLProtocol.stops.value == stops { await Task.yield() }
        XCTAssertGreaterThan(ControllerStalledURLProtocol.stops.value, stops)
        XCTAssertFalse(api.hasActiveRequests, "Cancellation releases the route fence")
        api.invalidate()
    }

    func testReadOnlyDeadlineRejectsInvalidBudgets() throws {
        for timeout in [0, -1, Double.nan, Double.infinity, 21] {
            XCTAssertThrowsError(try StudioControllerClient(configuration: StudioControllerTestFixture.configuration(),
                token: "synthetic-controller-token", readTimeout: timeout)) {
                XCTAssertEqual($0 as? StudioControllerError, .invalidConfiguration)
            }
        }
    }

    private let controllerID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private func client(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) throws -> StudioControllerClient {
        let id = UUID().uuidString
        ControllerProtocolRegistry.shared.add(id, handler)
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [ControllerURLProtocol.self]
        session.httpAdditionalHeaders = ["X-Controller-Test": id]
        return try StudioControllerClient(configuration: StudioControllerTestFixture.configuration(), token: "synthetic-controller-token", sessionConfiguration: session)
    }
    func testConfigurationRejectsInsecureAmbiguousAndUnpinnedEndpoints() throws {
        let d = StudioControllerTestFixture.certificate, pin = StudioControllerConfiguration.sha256(d)
        for url in ["http://controller.test", "https://" + "user:pass" + "@" + "controller.test", "https://controller.test/path", "https://controller.test?token=x", "https://controller.test#fragment", "https://controller.test:0"] {
            XCTAssertThrowsError(try StudioControllerConfiguration(address: url, certificate: d, fingerprint: pin))
        }
        XCTAssertThrowsError(try StudioControllerConfiguration(address: "https://controller.test", certificate: d, fingerprint: String(repeating: "0", count: 64)))
        XCTAssertThrowsError(try StudioControllerConfiguration(address: "https://controller.test", certificate: Data("invalid".utf8), fingerprint: pin))
        let c = try StudioControllerTestFixture.configuration()
        XCTAssertEqual(try JSONDecoder().decode(StudioControllerConfiguration.self, from: JSONEncoder().encode(c)), c)
    }
    func testControllerOriginAcceptsOnlyASCIIHostCaseAtTheSameHTTPSPort() throws {
        let configured = try XCTUnwrap(URL(string: "https://Jassims-Mac-mini.local:9443"))
        XCTAssertTrue(StudioControllerOrigin.hostsMatch("jassims-mac-mini.local", configured.host))
        XCTAssertTrue(StudioControllerOrigin.matches(try XCTUnwrap(URL(string: "https://jassims-mac-mini.local:9443/v1/health")), configured))
        for address in ["http://jassims-mac-mini.local:9443", "https://jassims-mac-mini.local:9444",
                        "https://other.Jassims-Mac-mini.local:9443", "https://jassims-mac-mini.local.evil:9443",
                        "https://jassims-mac-mini.local.:9443"] {
            XCTAssertFalse(StudioControllerOrigin.matches(try XCTUnwrap(URL(string: address)), configured), address)
        }
        XCTAssertFalse(StudioControllerOrigin.hostsMatch(nil, configured.host))
        XCTAssertFalse(StudioControllerOrigin.hostsMatch("", ""))
        XCTAssertFalse(StudioControllerOrigin.hostsMatch("contröller.test", "contrÖller.test"))
        XCTAssertFalse(StudioControllerOrigin.hostsMatch("controller.test", "cоntroller.test")) // Cyrillic o.
    }
    func testHostCaseCorrectionDoesNotRewritePersistedCredentialIdentity() throws {
        let original = try StudioControllerConfiguration(address: "https://Controller.test:8443",
            certificate: StudioControllerTestFixture.certificate,
            fingerprint: StudioControllerConfiguration.sha256(StudioControllerTestFixture.certificate))
        let roundtrip = try StudioControllerCoding.decoder().decode(StudioControllerConfiguration.self,
            from: StudioControllerCoding.encoder().encode(original))
        XCTAssertEqual(roundtrip.baseURL, original.baseURL)
        XCTAssertEqual(roundtrip.credentialAccount, original.credentialAccount)
        XCTAssertTrue(StudioControllerOrigin.hostsMatch("controller.test", roundtrip.baseURL.host))
    }
    func testHealthAcceptsTheCFNetworkNormalizedResponseHost() async throws {
        let configuration = try StudioControllerConfiguration(address: "https://Controller.test:8443",
            certificate: StudioControllerTestFixture.certificate,
            fingerprint: StudioControllerConfiguration.sha256(StudioControllerTestFixture.certificate))
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [ControllerNormalizedHostURLProtocol.self]
        let api = try StudioControllerClient(configuration: configuration, token: "synthetic-controller-token", sessionConfiguration: session)
        defer { api.invalidate() }
        let health = try await api.health()
        XCTAssertEqual(health.controller_id, controllerID)
    }
    private func pairingObject() -> [String: Any] {
        ["schema_version": 1, "address": "https://controller.test:8443",
         "certificate_pem": "-----BEGIN CERTIFICATE-----\n" + StudioControllerTestFixture.certificate.base64EncodedString() + "\n-----END CERTIFICATE-----\n",
         "certificate_sha256": StudioControllerConfiguration.sha256(StudioControllerTestFixture.certificate),
         "token": "synthetic-controller-token"]
    }
    func testPairingStagesExactPinnedSettingsWithoutNetworkOrCredentialPersistence() throws {
        let pairing = try StudioControllerPairing.decode(JSONSerialization.data(withJSONObject: pairingObject()))
        XCTAssertEqual(pairing.configuration, try StudioControllerTestFixture.configuration())
        XCTAssertEqual(pairing.token, "synthetic-controller-token")
    }
    func testPairingRejectsUnknownKeysTypesAndInvalidVersion() throws {
        for (key, value) in [("schema_version", true as Any), ("schema_version", 2), ("token", NSNull()),
                             ("address", ["https://controller.test"]), ("private_key", "private key must not enter pairing")] {
            var object = pairingObject(); object[key] = value
            XCTAssertThrowsError(try StudioControllerPairing.decode(JSONSerialization.data(withJSONObject: object)))
        }
        var object = pairingObject(); object.removeValue(forKey: "token")
        XCTAssertThrowsError(try StudioControllerPairing.decode(JSONSerialization.data(withJSONObject: object)))
        let valid = try JSONSerialization.data(withJSONObject: pairingObject(), options: [.sortedKeys])
        let floatVersion = Data(String(decoding: valid, as: UTF8.self).replacingOccurrences(of: "\"schema_version\":1", with: "\"schema_version\":1.5").utf8)
        XCTAssertThrowsError(try StudioControllerPairing.decode(floatVersion))
    }
    func testPairingRejectsPrivateKeyMultipleCertificatesAndUnpinnedEndpoint() throws {
        let pem = pairingObject()["certificate_pem"] as! String
        for (key, value) in [("certificate_pem", pem + pem), ("certificate_pem", pem + "-----BEGIN PRIVATE KEY-----"),
                             ("certificate_pem", "invalid"), ("certificate_sha256", String(repeating: "0", count: 64)),
                             ("address", "https://controller.test?token=synthetic"), ("address", "http://controller.test")] {
            var object = pairingObject(); object[key] = value
            XCTAssertThrowsError(try StudioControllerPairing.decode(JSONSerialization.data(withJSONObject: object)))
        }
    }
    func testPairingBoundsTokenAndFileAndRejectsHeaderInjection() throws {
        for token in ["short", "contains whitespace token", "synthetic-token\r\nInjected: true", String(repeating: "a", count: 4097), "synthetic-token-☃"] {
            var object = pairingObject(); object["token"] = token
            XCTAssertThrowsError(try StudioControllerPairing.decode(JSONSerialization.data(withJSONObject: object)))
        }
        XCTAssertThrowsError(try StudioControllerPairing.decode(Data()))
        XCTAssertThrowsError(try StudioControllerPairing.decode(Data(repeating: 32, count: 131_073)))
    }
    // Production evaluates trust on URLSession's delegate queue. Exercise the
    // synchronous Security fixture off the main actor as that callback does.
    func testPinnedAnchorStillRequiresHostnameAndValidityDates() async throws {
        let results = try await Task.detached(priority: .utility) { () throws -> [Bool] in
            // Thread's synchronous check is unavailable directly from an async
            // closure in Swift 6; keep the check synchronous inside this task.
            let isMainThread = { () -> Bool in Thread.isMainThread }()
            guard !isMainThread else { throw StudioControllerError.invalidResponse }
            let configuration = try StudioControllerTestFixture.configuration()
            guard let certificate = SecCertificateCreateWithData(nil, configuration.certificateDER as CFData) else {
                throw StudioControllerError.invalidCertificate
            }
            func trust() throws -> SecTrust {
                var result: SecTrust?
                guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, "controller.test" as CFString), &result) == errSecSuccess,
                      let result else { throw StudioControllerError.invalidCertificate }
                return result
            }
            let valid = StudioControllerTestFixture.verificationDate
            let upperHost = try StudioControllerConfiguration(address: "https://Controller.test", certificate: configuration.certificateDER, fingerprint: configuration.certificateSHA256)
            let wrongHost = try StudioControllerConfiguration(address: "https://wrong.test", certificate: configuration.certificateDER, fingerprint: configuration.certificateSHA256)
            return [StudioControllerTrust.evaluate(try trust(), configuration: configuration, date: valid),
                    StudioControllerTrust.evaluate(try trust(), configuration: upperHost, date: valid),
                    StudioControllerTrust.evaluate(try trust(), configuration: wrongHost, date: valid),
                    StudioControllerTrust.evaluate(try trust(), configuration: configuration, date: Date(timeIntervalSince1970: 0)),
                    StudioControllerTrust.evaluate(try trust(), configuration: configuration, date: Date(timeIntervalSince1970: 2_680_000_000))]
        }.value
        XCTAssertEqual(results, [true, true, false, false, false])
    }
    func testFleetReportUsesAuthenticatedScopedEndpointAndExplicitNullSelection() async throws {
        let device = try XCTUnwrap(StudioMobilePresence.current)
        let installation = UUID(), companion = UUID()
        let printer = try XCTUnwrap(StudioMobileFleetInventory.Printer(.init(name: "Workshop",
            host: "192.168.1.2", serial: "SYNTHETIC0001")))
        let report = StudioMobileFleetReport(inventory: .init(printers: [printer], selected: nil, observations: []),
            presence: device, installation: installation, controllerSession: companion, revision: 7)
        let api = try client { request in
            XCTAssertEqual(request.url?.path, "/v1/remote/fleet")
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-controller-token")
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: controllerRequestBody(request)) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["schema_version", "installation_id", "controller_session_id", "revision",
                                            "session_id", "device_class", "printers", "selected_printer_id", "observations"])
            XCTAssertEqual(body["installation_id"] as? String, installation.uuidString.lowercased())
            XCTAssertEqual(body["session_id"] as? String, device.session.uuidString.lowercased())
            XCTAssertEqual(body["controller_session_id"] as? String, companion.uuidString.lowercased())
            XCTAssertEqual(body["device_class"] as? String, device.device.rawValue)
            XCTAssertEqual(body["revision"] as? Int, 7)
            XCTAssertTrue(body["selected_printer_id"] is NSNull)
            XCTAssertEqual(body["printers"] as? [[String: String]], [["id": printer.id, "name": "Workshop", "host": printer.host]])
            return (200, Data(#"{"schema_version":1,"accepted":true}"#.utf8))
        }
        try await api.reportFleet(report)
        let old = try client { request in
            XCTAssertEqual(request.url?.path, "/v1/remote/fleet", "No legacy replacement write")
            return (404, Data())
        }
        do { try await old.reportFleet(report); XCTFail("Missing API must be recognized") }
        catch StudioControllerError.notFound { }
    }

    func testMobilePresenceTagsOnlyAuthenticatedHealthAndStatusWithOneEphemeralSession() async throws {
        let expectedClass = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let ids = Mutex([String]())
        let controller = controllerID.uuidString
        let reportedSession = UUID().uuidString
        let job = UUID()
        let handle: @Sendable (URLRequest) throws -> (Int, Data) = { request in
            let path = try XCTUnwrap(request.url?.path)
            let kind = request.value(forHTTPHeaderField: "X-Polyform-Device-Class")
            let session = request.value(forHTTPHeaderField: "X-Polyform-Mobile-Session")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-controller-token")
            XCTAssertEqual(request.httpMethod, "GET")
            if path.hasPrefix("/v1/jobs/") {
                XCTAssertNil(kind)
                XCTAssertNil(session)
                return (404, Data())
            }
            XCTAssertEqual(kind, expectedClass)
            let value = try XCTUnwrap(session)
            XCTAssertEqual(try XCTUnwrap(UUID(uuidString: value)).uuidString.lowercased(), value)
            ids.withLock { $0.append(value) }
            if path == "/v1/health" {
                return (200, try JSONSerialization.data(withJSONObject: ["api_version": 1, "controller_id": controller, "ok": true]))
            }
            XCTAssertEqual(path, "/v1/status")
            return (200, try JSONSerialization.data(withJSONObject: ["api_version": 1, "controller_id": controller,
                "session_id": reportedSession, "worker": ["connected": false], "capabilities": [:]]))
        }
        let first = try client(handle), replacement = try client(handle)
        defer { first.invalidate(); replacement.invalidate() }
        _ = try await first.health()
        _ = try await first.status()
        _ = try? await first.job(id: job)
        _ = try await replacement.status()
        let observed = ids.withLock { $0 }
        XCTAssertEqual(observed.count, 3)
        XCTAssertEqual(Set(observed).count, 1, "Changing transports in the same app must keep its presence session")
    }

    func testHealthUsesBearerAndExactV1Path() async throws {
        let id = controllerID.uuidString
        let api = try client { request in
            XCTAssertEqual(request.url?.path, "/v1/health")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-controller-token")
            return (200, Data("{\"api_version\":1,\"controller_id\":\"\(id)\",\"ok\":true}".utf8))
        }
        defer { api.invalidate() }
        let health = try await api.health(); XCTAssertEqual(health.controller_id, controllerID)
    }
    func testUnknownAPIVersionAndWrongTypesReject() async throws {
        for body in ["{\"api_version\":2,\"controller_id\":\"\(controllerID)\",\"ok\":true}", "{\"api_version\":true,\"controller_id\":\"\(controllerID)\",\"ok\":true}"] {
            let api = try client { _ in (200, Data(body.utf8)) }
            do { _ = try await api.health(); XCTFail("Invalid API must reject") } catch { }
            api.invalidate()
        }
    }
    func testAuthorizationAndTransportFailureNeverRetry() async throws {
        let calls = ControllerCallCount()
        let api = try client { _ in calls.increment(); throw URLError(.timedOut) }
        do { _ = try await api.health(); XCTFail("Expected timeout") } catch { }
        XCTAssertEqual(calls.value, 1); api.invalidate()
        let denied = try client { _ in (401, Data("{\"error\":{\"message\":\"do not echo secret\"}}".utf8)) }
        do { _ = try await denied.health(); XCTFail("Expected denied") }
        catch { XCTAssertEqual(error as? StudioControllerError, .denied) }
        denied.invalidate()
    }
    func testRedirectResponseDoesNotBecomeSuccessOrTriggerReplay() async throws {
        let calls = ControllerCallCount()
        let api = try client { _ in calls.increment(); return (302, Data()) }
        do { _ = try await api.health(); XCTFail("Redirect must reject") } catch { }
        XCTAssertEqual(calls.value, 1); api.invalidate()
    }
    func testUploadRequiresExactArtifactDigestByteCountAndIdentity() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("immutable".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let digest = StudioControllerConfiguration.sha256(Data("immutable".utf8)), id = UUID()
        let api = try client { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.url?.path, "/v1/artifacts/" + id.uuidString.lowercased())
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Artifact-SHA256"), digest)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), "9")
            return (201, Data("{\"artifact_id\":\"\(id)\",\"sha256\":\"\(digest)\",\"byte_count\":10}".utf8))
        }
        defer { api.invalidate() }
        do { _ = try await api.upload(file: file, id: id, sha256: digest, byteCount: 9); XCTFail("Different bytes must reject") }
        catch { XCTAssertEqual(error as? StudioControllerError, .changedArtifact) }
    }
    func testPreparationPOSTRetainsArtifactAndStrictParameters() async throws {
        let request = StudioControllerRequest(id: UUID(), kind: .preparePrint, controller_id: controllerID,
            session_id: UUID(), printer_id: "printer-a", parameters: ["plate_index": .integer(1),
                "artifact_sha256": .string(String(repeating: "a", count: 64)), "artifact_byte_count": .integer(123)], artifact_id: UUID())
        let body = try StudioControllerCoding.encoder().encode(request)
        let response = try StudioControllerCoding.encoder().encode(["job": preparationJob(request, state: .accepted)])
        let api = try client { r in
            XCTAssertEqual(r.httpMethod, "POST"); XCTAssertEqual(r.url?.path, "/v1/jobs")
            XCTAssertEqual(controllerRequestBody(r), body)
            return (201, response)
        }
        defer { api.invalidate() }
        let job = try await api.submit(request)
        XCTAssertEqual(job.kind, .preparePrint); XCTAssertEqual(job.parameters, request.parameters)
        XCTAssertEqual(job.artifact_id, request.artifact_id)
    }

    func testExplicitPreparationReconcileUsesSameUUIDAndCurrentBoundContextOnce() async throws {
        let request = StudioControllerRequest(id: UUID(), kind: .preparePrint, controller_id: controllerID,
            session_id: UUID(), printer_id: "printer-a", parameters: ["plate_index": .integer(1),
                "artifact_sha256": .string(String(repeating: "a", count: 64)), "artifact_byte_count": .integer(123)], artifact_id: UUID())
        let currentSession = UUID(), calls = ControllerCallCount()
        let response = try StudioControllerCoding.encoder().encode(["job": preparationJob(request, state: .uncertain)])
        let api = try client { r in
            calls.increment()
            XCTAssertEqual(r.httpMethod, "POST")
            XCTAssertEqual(r.url?.path, "/v1/jobs/" + request.id.uuidString.lowercased() + "/reconcile")
            XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-controller-token")
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: controllerRequestBody(r)) as? [String: String])
            XCTAssertEqual(body, ["controller_id": request.controller_id.uuidString, "session_id": currentSession.uuidString, "printer_id": request.printer_id])
            return (202, response)
        }
        defer { api.invalidate() }
        let job = try await api.reconcilePreparation(id: request.id, controllerID: request.controller_id, sessionID: currentSession, printerID: request.printer_id)
        XCTAssertEqual(job.state, .uncertain); XCTAssertEqual(calls.value, 1)
        let failedCalls = ControllerCallCount()
        let unavailable = try client { _ in failedCalls.increment(); throw URLError(.networkConnectionLost) }
        do { _ = try await unavailable.reconcilePreparation(id: request.id, controllerID: request.controller_id, sessionID: currentSession, printerID: request.printer_id); XCTFail("Expected lost reply") } catch { }
        XCTAssertEqual(failedCalls.value, 1); unavailable.invalidate()
    }

    private func preparationJob(_ request: StudioControllerRequest, state: StudioControllerJob.State) -> StudioControllerJob {
        .init(id: request.id, kind: request.kind, printer_id: request.printer_id, state: state,
              artifact_id: request.artifact_id, parameters: request.parameters,
              created_at: Date(timeIntervalSince1970: 1_850_000_000), expires_at: Date(timeIntervalSince1970: 1_850_000_300), result: nil, error: nil)
    }

    func testPrintReviewNegotiationUsesVersionedPathAndDoesNotTrustUnknownVersion() async throws {
        let calls = ControllerCallCount()
        let api = try client { r in
            calls.increment(); XCTAssertEqual(r.httpMethod, "GET"); XCTAssertEqual(r.url?.path, "/v1/contracts/print-review")
            return (200, Data("{\"schema_version\":1,\"review_supported\":true,\"dispatch_qualified\":false,\"acceptance_qualified\":false}".utf8))
        }
        let contract = try await api.printReviewContract(); XCTAssertTrue(contract.review_supported)
        XCTAssertFalse(contract.dispatch_qualified); XCTAssertFalse(contract.acceptance_qualified)
        XCTAssertEqual(calls.value, 1); api.invalidate()
        for text in ["{\"schema_version\":2,\"review_supported\":true,\"dispatch_qualified\":false,\"acceptance_qualified\":false}", "{\"schema_version\":true,\"review_supported\":true,\"dispatch_qualified\":false,\"acceptance_qualified\":false}"] {
            let bad = try client { _ in (200, Data(text.utf8)) }
            do { _ = try await bad.printReviewContract(); XCTFail("Unknown or ill-typed extension must reject") } catch { }
            bad.invalidate()
        }
    }

    func testPrintReviewCreateAndReadKeepExactIntentAndImmutableBody() async throws {
        let intent = try reviewIntent()
        let review = try StudioControllerPrintReview(fields: controllerReviewFields(intent: intent, at: Date(timeIntervalSince1970: 1_850_000_000.123)))
        let envelope = try StudioControllerCoding.encoder().encode(["review": review])
        let body = try StudioControllerCoding.encoder().encode(intent), calls = ControllerCallCount()
        let api = try client { r in
            calls.increment(); XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-controller-token")
            if r.httpMethod == "POST" {
                XCTAssertEqual(r.url?.path, "/v1/print-reviews"); XCTAssertEqual(controllerRequestBody(r), body)
                XCTAssertEqual(r.timeoutInterval, 40)
                let fields = try JSONSerialization.jsonObject(with: controllerRequestBody(r)) as! [String: Any]
                XCTAssertEqual(Set(fields.keys), ["schema_version", "controller_id", "session_id", "printer_id", "artifact_id", "parameters"])
                XCTAssertEqual(Set((fields["parameters"] as! [String: Any]).keys), ["plate_index", "artifact_sha256", "artifact_byte_count", "project_revision"])
                return (201, envelope)
            }
            XCTAssertEqual(r.httpMethod, "GET"); XCTAssertEqual(r.url?.path, "/v1/print-reviews/" + review.reviewID.uuidString.lowercased())
            XCTAssertNotEqual(r.timeoutInterval, 40)
            return (200, envelope)
        }
        let created = try await api.createPrintReview(intent), read = try await api.printReview(id: created.reviewID)
        XCTAssertEqual(created, review); XCTAssertEqual(read, created); XCTAssertEqual(read.reference, review.reference)
        XCTAssertEqual(read.mapping.first?["rack_id"], .null); XCTAssertEqual(read.observation["source_reported_at"], .null)
        XCTAssertEqual(calls.value, 2); api.invalidate()
    }

    func testPrintReviewCreateRejectsWrongArtifactRevisionAndTargetWithoutRetry() async throws {
        let intent = try reviewIntent(), fields = controllerReviewFields(intent: intent, at: Date(timeIntervalSince1970: 1_850_000_000))
        let mutations: [(String, String, StudioControllerValue)] = [("artifact", "project_revision", .integer(8)), ("artifact", "artifact_id", .string(UUID().uuidString.lowercased())), ("artifact", "sha256", .string(String(repeating: "c", count: 64))), ("artifact", "byte_count", .integer(401)), ("artifact", "plate_index", .integer(2)), ("target", "printer_id", .string("replaced"))]
        for (object, key, value) in mutations {
            let review = try StudioControllerPrintReview(fields: controllerReviewChanging(fields, object: object, key: key, value: value))
            let envelope = try StudioControllerCoding.encoder().encode(["review": review]), calls = ControllerCallCount()
            let api = try client { _ in calls.increment(); return (201, envelope) }
            do { _ = try await api.createPrintReview(intent); XCTFail("Mismatched " + key) }
            catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse) }
            XCTAssertEqual(calls.value, 1); api.invalidate()
        }
    }

    func testPrintReviewReadRejectsWrongIDMalformedBodyAndOversizeEnvelope() async throws {
        let intent = try reviewIntent(), review = try StudioControllerPrintReview(fields: controllerReviewFields(intent: intent, at: Date(timeIntervalSince1970: 1_850_000_000)))
        let valid = try StudioControllerCoding.encoder().encode(["review": review])
        let floatRevision = Data(String(decoding: valid, as: UTF8.self).replacingOccurrences(of: "\"project_revision\":7", with: "\"project_revision\":7.0").utf8)
        for data in [valid, floatRevision, Data("{\"review\":{\"schema_version\":1}}".utf8), Data(repeating: 32, count: 65_537)] {
            let calls = ControllerCallCount(), api = try client { _ in calls.increment(); return (200, data) }
            do { _ = try await api.printReview(id: data == valid ? UUID() : review.reviewID); XCTFail("Invalid review must reject") }
            catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse) }
            XCTAssertEqual(calls.value, 1); api.invalidate()
        }
    }

    func testFuturePrintPOSTEchoesFrozenReferenceAndCannotProveSuccess() async throws {
        let intent = try reviewIntent(), review = try StudioControllerPrintReview(fields: controllerReviewFields(intent: intent, at: Date(timeIntervalSince1970: 1_850_000_000)))
        let request = try review.frozenPrintRequest(id: UUID(), intent: intent)
        let job = StudioControllerJob(id: request.id, kind: .print, printer_id: request.printer_id, state: .accepted,
            artifact_id: request.artifact_id, parameters: request.parameters, created_at: review.createdAt, expires_at: review.expiresAt,
            result: nil, error: nil, print_review: review.reference)
        let envelope = try StudioControllerCoding.encoder().encode(["job": job]), calls = ControllerCallCount()
        let api = try client { r in
            calls.increment(); XCTAssertEqual(r.httpMethod, "POST"); XCTAssertEqual(r.url?.path, "/v1/jobs")
            XCTAssertNotEqual(r.timeoutInterval, 40)
            let decoded = try StudioControllerCoding.decoder().decode(StudioControllerRequest.self, from: controllerRequestBody(r))
            XCTAssertEqual(decoded, request); XCTAssertEqual(decoded.print_review, review.reference)
            let wire = try JSONSerialization.jsonObject(with: controllerRequestBody(r)) as! [String: Any]
            let ref = wire["print_review"] as! [String: Any]
            XCTAssertEqual(ref["review_id"] as? String, review.reviewID.uuidString.lowercased())
            XCTAssertEqual(ref["review_sha256"] as? String, review.reference.review_sha256)
            return (201, envelope)
        }
        let received = try await api.submit(request); XCTAssertEqual(received, job); XCTAssertEqual(calls.value, 1); api.invalidate()
        let bare = StudioControllerRequest(id: UUID(), kind: .print, controller_id: intent.controller_id,
            session_id: intent.session_id, printer_id: intent.printer_id, parameters: intent.parameters, artifact_id: intent.artifact_id)
        let unused = ControllerCallCount(), blocked = try client { _ in unused.increment(); return (201, envelope) }
        do { _ = try await blocked.submit(bare); XCTFail("Bare print cannot reach HTTP") }
        catch { XCTAssertEqual(error as? StudioControllerError, .invalidIntent) }
        XCTAssertEqual(unused.value, 0); blocked.invalidate()
        let succeeded = StudioControllerJob(id: request.id, kind: .print, printer_id: request.printer_id, state: .succeeded,
            artifact_id: request.artifact_id, parameters: request.parameters, created_at: review.createdAt, expires_at: review.expiresAt,
            result: .object(["evidence": .string("printer_acceptance_confirmed")]), error: nil, print_review: review.reference)
        XCTAssertTrue(succeeded.matches(request)); XCTAssertFalse(succeeded.hasValidSuccessEvidence(for: request))
        let wrongRef = StudioControllerJob(id: request.id, kind: .print, printer_id: request.printer_id, state: .accepted,
            artifact_id: request.artifact_id, parameters: request.parameters, created_at: review.createdAt, expires_at: review.expiresAt,
            result: nil, error: nil, print_review: .init(reviewID: UUID(), sha256: review.reference.review_sha256))
        XCTAssertFalse(wrongRef.matches(request))
    }

    func testLostReviewCreateReplyDoesNotRetryPOST() async throws {
        let calls = ControllerCallCount(), api = try client { _ in calls.increment(); throw URLError(.networkConnectionLost) }
        do { _ = try await api.createPrintReview(try reviewIntent()); XCTFail("Expected lost response") } catch { }
        XCTAssertEqual(calls.value, 1); api.invalidate()
    }

    func testApprovedReferenceRefreshUsesFlatEnvelopeAndNeverCreatesReplacementChoices() async throws {
        let intent = try reviewIntent(), identity = UUID()
        var fields = controllerReviewFields(intent: intent, at: Date(timeIntervalSince1970: 1_850_000_000))
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        fields["expires_at"] = .string(formatter.string(from: Date(timeIntervalSince1970: 1_850_000_120)))
        let original = try StudioControllerPrintReview(fields: fields), calls = ControllerCallCount()
        let reply: [String: StudioControllerValue] = ["review": .object(original.fields), "supervised_print": .null,
            "readiness_blocker": .string("owner_supervised_readiness_unavailable")]
        let data = try StudioControllerCoding.encoder().encode(reply)
        let api = try client { r in
            calls.increment(); XCTAssertEqual(r.httpMethod, "POST"); XCTAssertEqual(r.url?.path, "/v1/print-reviews")
            XCTAssertEqual(r.timeoutInterval, 40)
            let body = try JSONSerialization.jsonObject(with: controllerRequestBody(r)) as! [String: Any]
            XCTAssertEqual(Set(body.keys), ["schema_version", "controller_id", "session_id", "printer_id", "artifact_id", "parameters", "approved_review", "client_instance_id"])
            XCTAssertEqual(body["client_instance_id"] as? String, identity.uuidString.lowercased())
            let ref = body["approved_review"] as! [String: Any]
            XCTAssertEqual(ref["review_id"] as? String, original.reviewID.uuidString.lowercased())
            XCTAssertEqual(ref["review_sha256"] as? String, original.reference.review_sha256)
            XCTAssertNil(body["options"]); XCTAssertNil(body["mapping"])
            return (201, data)
        }
        let result = try await api.refreshApprovedPrintReview(intent, approved: original.reference, clientInstanceID: identity)
        XCTAssertEqual(result.review, original); XCTAssertNil(result.supervisedPrint)
        XCTAssertEqual(result.readinessBlocker, "owner_supervised_readiness_unavailable")
        XCTAssertEqual(calls.value, 1); api.invalidate()
    }

    func testApprovedReferenceRefreshRejectsNestedOrChangedReferenceWithoutRetry() async throws {
        let intent = try reviewIntent(), original = try StudioControllerPrintReview(fields: controllerReviewFields(intent: intent, at: Date(timeIntervalSince1970: 1_850_000_000)))
        for malformed in ["nested", "changed"] {
            var fields = original.fields
            if malformed == "changed" { fields["review_id"] = .string(UUID().uuidString.lowercased()) }
            let flat: [String: StudioControllerValue] = ["review": .object(fields), "supervised_print": .null,
                "readiness_blocker": .string("owner_supervised_readiness_unavailable")]
            let response = malformed == "nested" ? ["review": StudioControllerValue.object(flat)] : flat
            let data = try StudioControllerCoding.encoder().encode(response), calls = ControllerCallCount()
            let api = try client { _ in calls.increment(); return (201, data) }
            do { _ = try await api.refreshApprovedPrintReview(intent, approved: original.reference, clientInstanceID: UUID()); XCTFail(malformed) }
            catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse) }
            XCTAssertEqual(calls.value, 1); api.invalidate()
        }
        let calls = ControllerCallCount(), api = try client { _ in calls.increment(); throw URLError(.networkConnectionLost) }
        do { _ = try await api.refreshApprovedPrintReview(intent, approved: original.reference, clientInstanceID: UUID()); XCTFail("Lost reply cannot retry") } catch { }
        XCTAssertEqual(calls.value, 1); api.invalidate()
    }

    func testPairedNativeConfirmationUsesFinalTapExactJobAndNoOwnerAttestation() async throws {
        let f = try guardedFixture(), requestID = UUID(), calls = ControllerCallCount()
        var fields = f.authorization.fields
        fields["schema_version"] = .integer(2); fields["source"] = .string("paired_native_dispatch_authorization")
        fields["intended_request_id"] = .string(requestID.uuidString.lowercased())
        let authorization = try StudioControllerDispatchAuthorization(fields: fields)
        let payload: [String: StudioControllerValue] = ["review": .object(f.review.fields), "dispatch_authorization": .object(fields), "authorization_blocker": .null]
        let data = try StudioControllerCoding.encoder().encode(payload)
        let api = try client { request in
            calls.increment(); XCTAssertEqual(request.url?.path, "/v1/print-confirmations")
            let body = try JSONSerialization.jsonObject(with: controllerRequestBody(request)) as! [String: Any]
            let consent = try XCTUnwrap(body["confirmation"] as? [String: Any])
            XCTAssertEqual(consent["source"] as? String, "paired_native_print_confirmation")
            XCTAssertEqual(consent["intended_request_id"] as? String, requestID.uuidString.lowercased())
            XCTAssertEqual(consent["stage_request_id"] as? String, f.authorization.stageRequestID.uuidString.lowercased())
            XCTAssertEqual(consent["user_confirmed"] as? Bool, true)
            XCTAssertNil(consent["human_readiness_confirmed"]); XCTAssertNil(consent["cloud_handy_ready_confirmed"])
            return (201, data)
        }
        let response = try await api.confirmPrint(f.intent, approved: f.review, clientInstanceID: f.clientID,
            requestID: requestID, stageRequestID: f.authorization.stageRequestID, confirmedAt: f.authorization.issuedAt)
        XCTAssertEqual(response.dispatchAuthorization, authorization); XCTAssertEqual(calls.value, 1); api.invalidate()
        let binding = StudioControllerGuardedPrintBinding(authorization: authorization, review: f.review)
        XCTAssertNoThrow(try binding.frozenPrintRequest(id: requestID, intent: f.intent))
        XCTAssertThrowsError(try binding.frozenPrintRequest(id: UUID(), intent: f.intent))
        for mutation in [fields.merging(["schema_version": .integer(1)]) { _, n in n },
                         fields.merging(["source": .string("owner_supervised_dispatch_authorization")]) { _, n in n },
                         fields.merging(["intended_request_id": .null]) { _, n in n }] {
            XCTAssertThrowsError(try StudioControllerDispatchAuthorization(fields: mutation))
        }
    }

    func testPairedNativeConfirmationLostReplyDoesNotRetryOrFallBackToOwnerRoute() async throws {
        let f = try guardedFixture(), calls = ControllerCallCount()
        let api = try client { request in
            calls.increment(); XCTAssertEqual(request.url?.path, "/v1/print-confirmations")
            throw URLError(.networkConnectionLost)
        }
        do { _ = try await api.confirmPrint(f.intent, approved: f.review, clientInstanceID: f.clientID,
                requestID: UUID(), stageRequestID: f.authorization.stageRequestID, confirmedAt: f.authorization.issuedAt)
            XCTFail("Lost confirmation must stop")
        } catch { }
        XCTAssertEqual(calls.value, 1); api.invalidate()
    }

    func testGuardedAuthorizationUsesDistinctFastPathAndPreservesExactOldChoices() async throws {
        let f = try guardedFixture(), calls = ControllerCallCount()
        let response: [String: StudioControllerValue] = ["review": .object(f.review.fields),
            "dispatch_authorization": .object(f.authorization.fields), "authorization_blocker": .null]
        let data = try StudioControllerCoding.encoder().encode(response)
        let api = try client { request in
            calls.increment(); XCTAssertEqual(request.url?.path, "/v1/print-authorizations"); XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNotEqual(request.timeoutInterval, 40)
            let body = try JSONSerialization.jsonObject(with: controllerRequestBody(request)) as! [String: Any]
            XCTAssertEqual(Set(body.keys), ["schema_version", "controller_id", "session_id", "printer_id", "artifact_id", "parameters",
                "approved_review", "client_instance_id", "mode"])
            XCTAssertEqual(body["mode"] as? String, "guarded_dispatch")
            XCTAssertEqual(body["client_instance_id"] as? String, f.clientID.uuidString.lowercased())
            XCTAssertEqual((body["approved_review"] as? [String: Any])?["review_sha256"] as? String, f.review.reference.review_sha256)
            XCTAssertNil(body["mapping"]); XCTAssertNil(body["observed_at"]); XCTAssertNil(body["qualified"])
            return (201, data)
        }
        let received = try await api.authorizePrint(f.intent, approved: f.review, clientInstanceID: f.clientID)
        XCTAssertEqual(received.review, f.review); XCTAssertEqual(received.dispatchAuthorization, f.authorization)
        XCTAssertFalse(received.review.hasFreshDeclaredContext(at: f.authorization.issuedAt))
        XCTAssertEqual(received.review.expiresAt, f.created.addingTimeInterval(120))
        XCTAssertTrue(f.authorization.isAdmissible(at: f.created.addingTimeInterval(45)))
        XCTAssertFalse(f.authorization.isAdmissible(at: f.created.addingTimeInterval(60)))
        XCTAssertEqual(calls.value, 1); api.invalidate()
    }

    func testGuardedAuthorizationMissingOwnerKeepsOriginalReviewAndLostReplyDoesNotRetry() async throws {
        let f = try guardedFixture(), response: [String: StudioControllerValue] = ["review": .object(f.review.fields),
            "dispatch_authorization": .null, "authorization_blocker": .string("owner_supervised_readiness_unavailable")]
        let data = try StudioControllerCoding.encoder().encode(response), calls = ControllerCallCount()
        let api = try client { request in calls.increment(); XCTAssertEqual(request.url?.path, "/v1/print-authorizations"); return (201, data) }
        let received = try await api.authorizePrint(f.intent, approved: f.review, clientInstanceID: f.clientID)
        XCTAssertEqual(received.review, f.review); XCTAssertNil(received.dispatchAuthorization)
        XCTAssertEqual(received.authorizationBlocker, "owner_supervised_readiness_unavailable"); XCTAssertEqual(calls.value, 1); api.invalidate()
        let lost = ControllerCallCount(), failed = try client { _ in lost.increment(); throw URLError(.networkConnectionLost) }
        do { _ = try await failed.authorizePrint(f.intent, approved: f.review, clientInstanceID: f.clientID); XCTFail("Lost reply must reject") } catch { }
        XCTAssertEqual(lost.value, 1); failed.invalidate()
    }

    func testGuardedAuthorizationRejectsChangedBodyWrongClientAndNestedEnvelopeWithoutRetry() async throws {
        let f = try guardedFixture()
        for mutation in ["body", "client", "nested", "observation"] {
            var review = f.review.fields, auth = f.authorization.fields
            if mutation == "body" { review["blockers"] = .array([.string("physical_hardware_acceptance_pending")]) }
            if mutation == "client" { auth["client_instance_id"] = .string(UUID().uuidString.lowercased()) }
            if mutation == "observation" { auth["observed_at"] = .string(guardedDate(f.created.addingTimeInterval(45))) }
            let flat: [String: StudioControllerValue] = ["review": .object(review), "dispatch_authorization": .object(auth), "authorization_blocker": .null]
            let data = try StudioControllerCoding.encoder().encode(mutation == "nested" ? ["review": .object(flat)] : flat)
            let calls = ControllerCallCount(), api = try client { _ in calls.increment(); return (201, data) }
            do { _ = try await api.authorizePrint(f.intent, approved: f.review, clientInstanceID: f.clientID); XCTFail(mutation) }
            catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse, mutation) }
            XCTAssertEqual(calls.value, 1); api.invalidate()
        }
    }

    func testGuardedAuthorizationStrictDTORejectsObservationalFieldsAndDeadlineRenewal() throws {
        let f = try guardedFixture()
        for (key, value) in [("schema_version", StudioControllerValue.bool(true)), ("source", .string("owner_supervised_readiness")),
            ("observed_at", .string(guardedDate(f.created))), ("qualified", .bool(true)),
            ("admission_expires_at", .string(guardedDate(f.created.addingTimeInterval(61)))),
            ("owner_expires_at", .string(guardedDate(f.created.addingTimeInterval(59)))),
            ("artifact", .object(f.authorization.artifact.merging(["byte_count": .bool(true)]) { _, new in new }))] {
            var fields = f.authorization.fields; fields[key] = value
            XCTAssertThrowsError(try StudioControllerDispatchAuthorization(fields: fields), key)
        }
        XCTAssertFalse(f.authorization.isAdmissible(at: f.created))
        XCTAssertFalse(f.authorization.matches(f.intent, review: f.review, stageRequestID: UUID(), clientInstanceID: f.clientID))
        XCTAssertFalse(f.authorization.matches(f.intent, review: f.review, stageRequestID: f.authorization.stageRequestID, clientInstanceID: UUID()))
    }

    func testGuardedPrintModeAndReferenceAreTogetherOnlyForPrintAndEchoExactly() async throws {
        let f = try guardedFixture(), request = try f.binding.frozenPrintRequest(id: UUID(), intent: f.intent)
        let job = guardedJob(request, state: .accepted, result: nil, created: f.authorization.issuedAt)
        let data = try StudioControllerCoding.encoder().encode(["job": job]), calls = ControllerCallCount()
        let api = try client { r in
            calls.increment(); let sent = try StudioControllerCoding.decoder().decode(StudioControllerRequest.self, from: controllerRequestBody(r))
            XCTAssertEqual(sent, request); XCTAssertEqual(sent.mode, "guarded_dispatch"); XCTAssertEqual(sent.dispatch_authorization, f.authorization.reference)
            return (201, data)
        }
        let received = try await api.submit(request)
        XCTAssertEqual(received, job); XCTAssertEqual(calls.value, 1); api.invalidate()
        let malformed: [(StudioControllerCommand, String?, StudioControllerDispatchAuthorizationReference?)] = [
            (.print, nil, f.authorization.reference), (.print, "guarded_dispatch", nil), (.print, "other", f.authorization.reference),
            (.home, "guarded_dispatch", f.authorization.reference)]
        for (kind, mode, ref) in malformed {
            let bad = StudioControllerRequest(id: UUID(), kind: kind, controller_id: f.intent.controller_id, session_id: f.intent.session_id,
                printer_id: f.intent.printer_id, parameters: f.intent.parameters, artifact_id: f.intent.artifact_id,
                print_review: f.review.reference, mode: mode, dispatch_authorization: ref)
            let blocked = ControllerCallCount(), unused = try client { _ in blocked.increment(); return (201, data) }
            do { _ = try await unused.submit(bad); XCTFail("Mixed dispatch mode must fail locally") }
            catch { XCTAssertEqual(error as? StudioControllerError, .invalidIntent) }
            XCTAssertEqual(blocked.value, 0); unused.invalidate()
        }
        let missing = guardedJob(request, state: .accepted, result: nil, created: f.authorization.issuedAt, echoMode: false)
        XCTAssertFalse(missing.matches(request))
        let missedData = try StudioControllerCoding.encoder().encode(["job": missing])
        let badAPI = try client { _ in (201, missedData) }
        do { _ = try await badAPI.submit(request); XCTFail("Echo missing authorization must reject") }
        catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse) }; badAPI.invalidate()
    }

    func testGuardedWireDecoderRejectsExplicitNullMixedReferencesAndUnknownMode() throws {
        let f = try guardedFixture(), request = try f.binding.frozenPrintRequest(id: UUID(), intent: f.intent)
        let raw = try StudioControllerCoding.encoder().encode(request)
        let object = try StudioControllerCoding.decoder().decode([String: StudioControllerValue].self, from: raw)
        for key in ["mode", "dispatch_authorization"] {
            var fields = object; fields[key] = .null
            XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerRequest.self, from: StudioControllerCoding.encoder().encode(fields)))
        }
        var legacy = object; legacy.removeValue(forKey: "mode"); legacy.removeValue(forKey: "dispatch_authorization")
        XCTAssertNoThrow(try StudioControllerCoding.decoder().decode(StudioControllerRequest.self, from: StudioControllerCoding.encoder().encode(legacy)))
        legacy["mode"] = .null; legacy["dispatch_authorization"] = .null
        XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerRequest.self, from: StudioControllerCoding.encoder().encode(legacy)))
        var ref: [String: StudioControllerValue] = ["schema_version": .bool(true), "authorization_id": .string(UUID().uuidString.lowercased())]
        XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerDispatchAuthorizationReference.self, from: StudioControllerCoding.encoder().encode(ref)))
        ref["schema_version"] = .integer(1); ref["observed_at"] = .string(guardedDate(f.created))
        XCTAssertThrowsError(try StudioControllerCoding.decoder().decode(StudioControllerDispatchAuthorizationReference.self, from: StudioControllerCoding.encoder().encode(ref)))
    }

    func testGuardedSubmitOversizeResponseRejectsBeforeNumericParsingWithoutRetry() async throws {
        let f = try guardedFixture(), request = try f.binding.frozenPrintRequest(id: UUID(), intent: f.intent)
        let oversized = Data(repeating: 0x20, count: 1_048_577), calls = ControllerCallCount()
        let api = try client { _ in calls.increment(); return (201, oversized) }
        do { _ = try await api.submit(request); XCTFail("Oversize must reject") }
        catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse) }
        XCTAssertEqual(calls.value, 1); api.invalidate()
        for (status, expected) in [(401, StudioControllerError.denied), (409, .rejected), (503, .unavailable)] {
            let errors = ControllerCallCount(), errorData = Data("{\"error\":{\"elapsed\":1.5}}".utf8)
            let rejected = try client { _ in errors.increment(); return (status, errorData) }
            do { _ = try await rejected.submit(request); XCTFail("Expected HTTP category") }
            catch { XCTAssertEqual(error as? StudioControllerError, expected) }
            XCTAssertEqual(errors.value, 1); rejected.invalidate()
        }
    }

    func testGuardedTypedOutcomeRequiresExactApprovalAndInDispatchFreshSource() throws {
        let f = try guardedFixture(), request = try f.binding.frozenPrintRequest(id: UUID(), intent: f.intent)
        let result = guardedDispatchOutcome(f, request: request), job = guardedJob(request, state: .uncertain, result: .object(result), created: f.authorization.issuedAt)
        XCTAssertTrue(job.hasValidGuardedPrintOutcome(for: request, binding: f.binding))
        XCTAssertFalse(job.hasValidGuardedPrintOutcome(for: request, binding: nil))
        XCTAssertFalse(job.hasValidSupervisedPrintOutcome(for: request, confirmation: nil))
        var details: [String: StudioControllerValue]
        guard case .object(let original)? = result["details"] else { return XCTFail("fixture") }; details = original
        let mutations: [(String, StudioControllerValue)] = [("schema_version", .integer(1)), ("dispatch_observed_at", .null),
            ("dispatch_observed_at", .string(guardedDate(f.created.addingTimeInterval(49)))),
            ("send_attempted_at", .string(guardedDate(f.created.addingTimeInterval(75)))),
            ("process_started_at", .bool(true)), ("client_instance_id", .string(UUID().uuidString.lowercased())),
            ("dispatch_authorization", .object(["schema_version": .integer(1), "authorization_id": .string(UUID().uuidString.lowercased())]))]
        for (key, value) in mutations {
            details = original; details[key] = value
            let bad = guardedJob(request, state: .uncertain, result: .object(["evidence": .string("print_dispatch_observed"), "details": .object(details)]), created: f.authorization.issuedAt)
            XCTAssertFalse(bad.hasValidGuardedPrintOutcome(for: request, binding: f.binding), key)
        }
        details = original; details["dispatch_observed_at"] = .string(guardedDate(f.created.addingTimeInterval(50)))
        details["send_attempted_at"] = .string(guardedDate(f.created.addingTimeInterval(65)))
        let stale = guardedJob(request, state: .uncertain, result: .object(["evidence": .string("print_dispatch_observed"), "details": .object(details)]), created: f.authorization.issuedAt)
        XCTAssertFalse(stale.hasValidGuardedPrintOutcome(for: request, binding: f.binding))
        details = original; details["schema_version"] = .integer(1)
        for key in ["mode", "dispatch_authorization", "execution_authorization", "dispatch_observed_at"] { details.removeValue(forKey: key) }
        let legacy = guardedJob(request, state: .uncertain, result: .object(["evidence": .string("print_dispatch_observed"), "details": .object(details)]), created: f.authorization.issuedAt)
        XCTAssertFalse(legacy.hasValidSupervisedPrintOutcome(for: request, confirmation: nil))
    }

    func testGuardedTypedOutcomeKeepsTaskObservationAfterExecutionSeparateFromSendPermission() throws {
        let f = try guardedFixture(), request = try f.binding.frozenPrintRequest(id: UUID(), intent: f.intent)
        let result = guardedDispatchOutcome(f, request: request)
        let task = guardedJob(request, state: .uncertain, result: .object(result), created: f.authorization.issuedAt)
        XCTAssertTrue(task.hasValidGuardedPrintOutcome(for: request, binding: f.binding)) // task observed at100, execution expires75
        guard case .object(var details)? = result["details"], case .object(var outcome)? = details["outcome"] else { return XCTFail("fixture") }
        outcome["staged_filename"] = .string("PolyformDaily.gcode.3mf"); details["outcome"] = .object(outcome)
        XCTAssertFalse(guardedJob(request, state: .uncertain, result: .object(["evidence": .string("print_dispatch_observed"), "details": .object(details)]),
            created: f.authorization.issuedAt).hasValidGuardedPrintOutcome(for: request, binding: f.binding))
        outcome["staged_filename"] = .string("stage-" + f.authorization.stageRequestID.uuidString.lowercased() + ".gcode.3mf")
        outcome["task_state"] = .string("sending"); details["outcome"] = .object(outcome)
        XCTAssertFalse(guardedJob(request, state: .uncertain, result: .object(["evidence": .string("print_dispatch_observed"), "details": .object(details)]),
            created: f.authorization.issuedAt).hasValidGuardedPrintOutcome(for: request, binding: f.binding))
    }

    func testGuardedUnsupportedRouteCanReportTypedNotSentWithoutInventingObservation() throws {
        let f = try guardedFixture(), request = try f.binding.frozenPrintRequest(id: UUID(), intent: f.intent)
        var result = guardedOutcome(f, request: request)
        guard case .object(var details)? = result["details"] else { return XCTFail("fixture") }
        details["send_attempted"] = .bool(false); details["send_attempted_at"] = .null; details["execution_authorization"] = .null
        details["dispatch_observed_at"] = .null
        details["outcome"] = .object(["kind": .string("not_sent"), "staged_filename": .string("stage-" + f.authorization.stageRequestID.uuidString.lowercased() + ".gcode.3mf"),
            "task_state": .null, "correlation_id": .null])
        result["details"] = .object(details); result["evidence"] = .string("print_dispatch_observed")
        let job = guardedJob(request, state: .failed, result: .object(result), created: f.authorization.issuedAt)
        XCTAssertTrue(job.hasValidGuardedPrintOutcome(for: request, binding: f.binding))
        let bare = guardedJob(request, state: .failed, result: .object(["evidence": .string("print_dispatch_observed")]), created: f.authorization.issuedAt)
        XCTAssertFalse(bare.hasValidGuardedPrintOutcome(for: request, binding: f.binding))
    }

    func testGuardedProtocolDefaultForLegacyFakeCannotIssueAuthorization() async throws {
        let f = try guardedFixture(), legacy: any StudioControllerAPI = GuardedLegacyControllerAPI()
        do { _ = try await legacy.authorizePrint(f.intent, approved: f.review, clientInstanceID: f.clientID); XCTFail("Default must fail closed") }
        catch { XCTAssertEqual(error as? StudioControllerError, .printUnqualified) }
    }

    func testGuardedJobWireKeepsIntegralPIDStrictWhileProcessStartMayBeFractional() async throws {
        let f = try guardedFixture(), request = try f.binding.frozenPrintRequest(id: UUID(), intent: f.intent)
        let result = guardedDispatchOutcome(f, request: request)
        let encoded = try StudioControllerCoding.encoder().encode(["job": guardedJob(request, state: .uncertain,
            result: .object(result), created: f.authorization.issuedAt)])
        let text = String(decoding: encoded, as: UTF8.self)
        for fractionalPID in [true, false] {
            let changed = fractionalPID ? text.replacingOccurrences(of: "\"process_id\":123", with: "\"process_id\":123.0") :
                text.replacingOccurrences(of: "\"process_started_at\":1849999000", with: "\"process_started_at\":1849999000.25")
            XCTAssertNotEqual(changed, text)
            let wire = Data(changed.utf8), api = try client { _ in (200, wire) }
            if fractionalPID {
                do { _ = try await api.job(id: request.id); XCTFail("PID must be integer token") }
                catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse) }
            } else {
                let received = try await api.job(id: request.id)
                XCTAssertTrue(received.hasValidGuardedPrintOutcome(for: request, binding: f.binding))
            }
            api.invalidate()
        }
    }

    func testGuardedActualPythonServerWireRoundTripPreservesAuthAndBothTypedOutcomes() async throws {
        guard let directory = ProcessInfo.processInfo.environment["GUARDED_PYTHON_FIXTURE_DIR"] else {
            throw XCTSkip("Independent Python wire fixtures are supplied by the bounded qualification harness.")
        }
        struct Envelope: Decodable { let job: StudioControllerJob }
        for sample in ["uncertain", "not-sent", "paired-uncertain", "paired-not-sent"] {
            let base = URL(fileURLWithPath: directory, isDirectory: true)
            let authData = try Data(contentsOf: base.appendingPathComponent(sample + "-authorization.json"))
            let requestData = try Data(contentsOf: base.appendingPathComponent(sample + "-request.json"))
            let acceptedData = try Data(contentsOf: base.appendingPathComponent(sample + "-accepted.json"))
            let outcomeData = try Data(contentsOf: base.appendingPathComponent(sample + "-outcome.json"))
            let permission = try StudioControllerCoding.decoder().decode(StudioControllerPrintAuthorization.self, from: authData)
            let request = try StudioControllerCoding.decoder().decode(StudioControllerRequest.self, from: requestData)
            let authorization = try XCTUnwrap(permission.dispatchAuthorization)
            let binding = StudioControllerGuardedPrintBinding(authorization: authorization, review: permission.review)
            let artifactID = try XCTUnwrap(request.artifact_id)
            guard case .string(let hash)? = request.parameters["artifact_sha256"],
                  case .integer(let bytes)? = request.parameters["artifact_byte_count"],
                  case .integer(let plate)? = request.parameters["plate_index"],
                  case .integer(let revision)? = request.parameters["project_revision"] else { return XCTFail("Python intent shape") }
            let intent = try StudioControllerPrintReviewIntent(controllerID: request.controller_id, sessionID: request.session_id,
                printerID: request.printer_id, artifact: .init(artifact_id: artifactID, sha256: hash, byte_count: bytes),
                plateIndex: Int(plate), projectRevision: UInt64(revision))
            XCTAssertTrue(binding.matches(request)); XCTAssertTrue(authorization.isAdmissible(at: authorization.issuedAt))
            let calls = ControllerCallCount(), api = try client { r in
                calls.increment()
                switch r.url?.path {
                case "/v1/print-authorizations", "/v1/print-confirmations": return (201, authData)
                case "/v1/jobs": return (201, acceptedData)
                default: return (200, outcomeData)
                }
            }
            let received: StudioControllerPrintAuthorization
            if let requestID = authorization.intendedRequestID {
                received = try await api.confirmPrint(intent, approved: permission.review, clientInstanceID: authorization.clientInstanceID,
                    requestID: requestID, stageRequestID: authorization.stageRequestID, confirmedAt: authorization.issuedAt)
            } else {
                received = try await api.authorizePrint(intent, approved: permission.review, clientInstanceID: authorization.clientInstanceID)
            }
            XCTAssertEqual(received, permission)
            let accepted = try await api.submit(request)
            XCTAssertEqual(accepted, try StudioControllerCoding.decoder().decode(Envelope.self, from: acceptedData).job)
            XCTAssertTrue(accepted.matches(request)); XCTAssertFalse(accepted.hasValidGuardedPrintOutcome(for: request, binding: binding))
            let outcome = try await api.job(id: request.id)
            XCTAssertEqual(outcome.state, sample.hasSuffix("uncertain") ? .uncertain : .failed)
            XCTAssertTrue(outcome.hasValidGuardedPrintOutcome(for: request, binding: binding), sample)
            XCTAssertFalse(outcome.hasValidSupervisedPrintOutcome(for: request, confirmation: nil))
            XCTAssertEqual(calls.value, 3); api.invalidate()
        }
    }

    private struct GuardedFixture: Sendable {
        let intent: StudioControllerPrintReviewIntent
        let review: StudioControllerPrintReview
        let authorization: StudioControllerDispatchAuthorization
        let clientID: UUID
        let created: Date
        var binding: StudioControllerGuardedPrintBinding { .init(authorization: authorization, review: review) }
    }
    private func guardedDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
    private func guardedFixture() throws -> GuardedFixture {
        let intent = try reviewIntent(), clientID = UUID(), created = Date(timeIntervalSince1970: 1_850_000_000)
        var fields = controllerReviewFields(intent: intent, at: created)
        fields["paired_client_id"] = .null; fields["expires_at"] = .string(guardedDate(created.addingTimeInterval(120)))
        let review = try StudioControllerPrintReview(fields: fields)
        let auth: [String: StudioControllerValue] = ["schema_version": .integer(1), "source": .string("owner_supervised_dispatch_authorization"),
            "authorization_id": .string(UUID().uuidString.lowercased()), "readiness_id": .string(UUID().uuidString.lowercased()),
            "client_instance_id": .string(clientID.uuidString.lowercased()), "controller_id": .string(intent.controller_id.uuidString.lowercased()),
            "session_id": .string(intent.session_id.uuidString.lowercased()), "printer_id": .string(intent.printer_id),
            "stage_request_id": .string(UUID().uuidString.lowercased()),
            "print_review": .object(["schema_version": .integer(1), "review_id": .string(review.reviewID.uuidString.lowercased()), "review_sha256": .string(review.reference.review_sha256)]),
            "artifact": .object(review.artifact), "issued_at": .string(guardedDate(created.addingTimeInterval(45))),
            "admission_expires_at": .string(guardedDate(created.addingTimeInterval(60))),
            "owner_expires_at": .string(guardedDate(created.addingTimeInterval(110))), "review_expires_at": fields["expires_at"]!]
        return .init(intent: intent, review: review, authorization: try .init(fields: auth), clientID: clientID, created: created)
    }
    private func guardedJob(_ request: StudioControllerRequest, state: StudioControllerJob.State, result: StudioControllerValue?,
                            created: Date, echoMode: Bool = true) -> StudioControllerJob {
        .init(id: request.id, kind: request.kind, printer_id: request.printer_id, state: state, artifact_id: request.artifact_id,
            parameters: request.parameters, created_at: created, expires_at: created.addingTimeInterval(300), result: result, error: nil,
            print_review: request.print_review, mode: echoMode ? request.mode : nil, dispatch_authorization: echoMode ? request.dispatch_authorization : nil)
    }
    private func guardedDispatchOutcome(_ f: GuardedFixture, request: StudioControllerRequest) -> [String: StudioControllerValue] {
        var result = guardedOutcome(f,request:request)
        guard case .object(var d)? = result["details"], case .object(var outcome)? = d["outcome"] else { return [:] }
        outcome["kind"] = .string("send_outcome_unknown"); outcome["task_state"] = .null
        d["outcome"] = .object(outcome); result["details"] = .object(d); result["evidence"] = .string("print_dispatch_observed")
        return result
    }
    func testBareGuardedStartClaimCannotResolveACommand() throws {
        let f = try guardedFixture(), request = try f.binding.frozenPrintRequest(id:UUID(),intent:f.intent)
        let job = guardedJob(request,state:.succeeded,result:.object(guardedOutcome(f,request:request)),created:f.authorization.issuedAt)
        XCTAssertFalse(job.hasValidGuardedPrintOutcome(for:request,binding:f.binding))
    }
    private func guardedOutcome(_ f: GuardedFixture, request: StudioControllerRequest) -> [String: StudioControllerValue] {
        let a = f.authorization
        return ["evidence": .string("printer_execution_observed"), "details": .object([
            "schema_version": .integer(2), "mode": .string("guarded_dispatch"), "job_id": .string(request.id.uuidString.lowercased()),
            "readiness_id": .string(a.readinessID.uuidString.lowercased()), "client_instance_id": .string(f.clientID.uuidString.lowercased()),
            "controller_id": .string(request.controller_id.uuidString.lowercased()), "session_id": .string(request.session_id.uuidString.lowercased()),
            "stage_request_id": .string(a.stageRequestID.uuidString.lowercased()), "printer_id": .string(request.printer_id),
            "print_review": a.fields["print_review"]!, "artifact": .object(a.artifact),
            "serial_sha256": .string(StudioControllerConfiguration.sha256(Data("synthetic-serial".utf8))),
            "adapter": .object(["id": f.review.adapter["id"]!, "version": f.review.adapter["version"]!]),
            "process_id": .integer(123), "process_started_at": .integer(1_849_999_000),
            "dispatch_authorization": .object(["schema_version": .integer(1), "authorization_id": .string(a.authorizationID.uuidString.lowercased())]),
            "execution_authorization": .object(["schema_version": .integer(1), "readiness_id": .string(a.readinessID.uuidString.lowercased()),
                "original_owner_expires_at": a.fields["owner_expires_at"]!, "original_review_expires_at": a.fields["review_expires_at"]!,
                "issued_at": .string(guardedDate(f.created.addingTimeInterval(50))),
                "execution_expires_at": .string(guardedDate(f.created.addingTimeInterval(75)))]),
            "dispatch_observed_at": .string(guardedDate(f.created.addingTimeInterval(52))), "send_attempted": .bool(true),
            "send_attempted_at": .string(guardedDate(f.created.addingTimeInterval(55))), "observed_at": .string(guardedDate(f.created.addingTimeInterval(100))),
            "outcome": .object(["kind": .string("connect_unique_task_started"), "staged_filename": .string("stage-" + a.stageRequestID.uuidString.lowercased() + ".gcode.3mf"),
                "task_state": .string("printing"), "correlation_id": .null])])]
    }

    private func reviewIntent() throws -> StudioControllerPrintReviewIntent {
        try .init(controllerID: controllerID, sessionID: UUID(), printerID: "printer-a",
            artifact: .init(artifact_id: UUID(), sha256: String(repeating: "b", count: 64), byte_count: 400), plateIndex: 1, projectRevision: 7)
    }

    func testSubmissionKeepsExactIdentityAndRejectsMismatchedJobWithoutRetry() async throws {
        let request = StudioControllerRequest(id: UUID(), kind: .home, controller_id: controllerID, session_id: UUID(), printer_id: "printer-a", parameters: ["axes": .array([.string("x"), .string("y"), .string("z")])], artifact_id: nil)
        let expected = try StudioControllerCoding.encoder().encode(request), calls = ControllerCallCount()
        let api = try client { r in
            calls.increment(); XCTAssertEqual(r.httpMethod, "POST"); XCTAssertEqual(r.url?.path, "/v1/jobs")
            let body: Data
            if let data = r.httpBody { body = data }
            else if let stream = r.httpBodyStream {
                stream.open(); defer { stream.close() }; var bytes = [UInt8](repeating: 0, count: 65536)
                let n = stream.read(&bytes, maxLength: bytes.count); body = Data(bytes.prefix(max(0, n)))
            } else { body = Data() }
            XCTAssertEqual(body, expected)
            return (201, Data("{\"job\":{\"id\":\"\(UUID())\",\"kind\":\"home\",\"printer_id\":\"printer-a\",\"state\":\"accepted\",\"created_at\":\"2026-10-13T00:00:00Z\",\"expires_at\":\"2026-10-13T00:05:00Z\",\"result\":null,\"error\":null}}".utf8))
        }
        defer { api.invalidate() }
        do { _ = try await api.submit(request); XCTFail("Different job must reject") }
        catch { XCTAssertEqual(error as? StudioControllerError, .invalidResponse) }
        XCTAssertEqual(calls.value, 1)
    }
}

@MainActor private final class GuardedLegacyControllerAPI: StudioControllerAPI {
    func health() async throws -> StudioControllerHealth { throw StudioControllerError.unavailable }
    func status() async throws -> StudioControllerStatus { throw StudioControllerError.unavailable }
    func upload(file: URL, id: UUID, sha256: String, byteCount: Int64) async throws -> StudioControllerArtifact { throw StudioControllerError.unavailable }
    func submit(_ request: StudioControllerRequest) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
    func printReviewContract() async throws -> StudioControllerPrintReviewContract { throw StudioControllerError.unavailable }
    func createPrintReview(_ intent: StudioControllerPrintReviewIntent) async throws -> StudioControllerPrintReview { throw StudioControllerError.unavailable }
    func refreshApprovedPrintReview(_ intent: StudioControllerPrintReviewIntent, approved: StudioControllerPrintReviewReference,
                                   clientInstanceID: UUID) async throws -> StudioControllerPrintReviewRefresh { throw StudioControllerError.unavailable }
    func printReview(id: UUID) async throws -> StudioControllerPrintReview { throw StudioControllerError.unavailable }
    func job(id: UUID) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
    func reconcilePreparation(id: UUID, controllerID: UUID, sessionID: UUID, printerID: String) async throws -> StudioControllerJob { throw StudioControllerError.unavailable }
    func invalidate() { }
}

private final class ControllerCallCount: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
private final class ControllerProtocolRegistry: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)
    static let shared = ControllerProtocolRegistry()
    private let lock = NSLock(); private var handlers: [String: Handler] = [:]
    func add(_ id: String, _ handler: @escaping Handler) { lock.lock(); handlers[id] = handler; lock.unlock() }
    func handler(_ id: String) -> Handler? { lock.lock(); defer { lock.unlock() }; return handlers[id] }
}
/// Model CFNetwork's real lowercased response URL without real network access.
private final class ControllerNormalizedHostURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        components.host = components.host?.lowercased()
        guard let normalized = components.url,
              let response = HTTPURLResponse(url: normalized, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"api_version\":1,\"controller_id\":\"11111111-1111-4111-8111-111111111111\",\"ok\":true}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
private final class ControllerStalledURLProtocol: URLProtocol, @unchecked Sendable {
    struct Observer: Sendable {
        let started: @Sendable () -> Void
        let stopped: @Sendable () -> Void
    }

    static let starts = ControllerCallCount(), stops = ControllerCallCount()
    private static let observers = Mutex([String: Observer]())

    static func setObserver(_ observer: Observer?, for id: String) {
        observers.withLock { $0[id] = observer }
    }

    private var observer: Observer? {
        guard let id = request.value(forHTTPHeaderField: "X-Controller-Deadline-Test") else { return nil }
        return Self.observers.withLock { $0[id] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.starts.increment(); observer?.started() }
    override func stopLoading() { Self.stops.increment(); observer?.stopped() }
}
private final class ControllerURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let id = request.value(forHTTPHeaderField: "X-Controller-Test"), let handler = ControllerProtocolRegistry.shared.handler(id), let url = request.url else { throw URLError(.badURL) }
            let (code, data) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json", "Location": "https://elsewhere.test/"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}

private func controllerRequestBody(_ request: URLRequest) -> Data {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open(); defer { stream.close() }
    var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
    while data.count <= 65_536 {
        let count = stream.read(&bytes, maxLength: bytes.count)
        if count <= 0 { break }; data.append(contentsOf: bytes.prefix(count))
    }
    return data
}


extension StudioControllerClientTests {
    private func lampAckWire(id: UUID, context: StudioControllerLampAcknowledgmentContext) -> [String: Any] {
        let date = "2026-10-14T08:00:00.123Z"
        let proof: [String: Any] = ["schema_version": 1, "job_id": id.uuidString, "printer_id": context.printer_id,
            "controller_id": context.controller_id.uuidString, "session_id": context.session_id.uuidString,
            "acknowledged_at": date, "state": "on", "observed_at": date, "process_id": 901, "window_id": 789,
            "source": "studio_reported_state", "prior_outcome": "unknown"]
        return ["job": ["id": id.uuidString, "kind": "set_chamber_light", "printer_id": context.printer_id, "state": "uncertain",
            "artifact_id": NSNull(), "parameters": ["on": true], "created_at": "2026-10-14T07:59:00.123Z",
            "expires_at": "2026-10-14T08:04:00.123Z", "result": NSNull(), "error": ["code": "chamber_light_outcome_unknown"],
            "lamp_acknowledgment": proof],
            "chamber_light": ["schema_version": 1, "printer_id": context.printer_id, "state": "on", "observed_at": date,
                "process_id": 901, "window_id": 789, "selected_printer_label_verified": true, "online_verified": true]]
    }
    func testLampAcknowledgmentExactMetadataWireWithoutCommandPOST() async throws {
        let id = UUID(), context = StudioControllerLampAcknowledgmentContext(controller_id: controllerID, session_id: UUID(), printer_id: "printer-a")
        let bytes = try JSONSerialization.data(withJSONObject: lampAckWire(id: id, context: context)); let calls = ControllerCallCount()
        let api = try client { request in
            calls.increment(); XCTAssertEqual(request.url?.path, "/v1/jobs/" + id.uuidString.lowercased() + "/chamber-light-acknowledgment")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: lampAckRequestBody(request)) as? [String: String])
            XCTAssertEqual(Set(body.keys), ["controller_id", "session_id", "printer_id"])
            XCTAssertEqual(UUID(uuidString: body["session_id"]!), context.session_id)
            return (200, bytes)
        }
        let reply = try await api.acknowledgeChamberLight(id: id, controllerID: context.controller_id, sessionID: context.session_id, printerID: context.printer_id)
        XCTAssertEqual(reply.job.state, .uncertain); XCTAssertEqual(reply.job.lamp_acknowledgment?.job_id, id)
        XCTAssertEqual(calls.value, 1); api.invalidate()
    }
    func testLampAcknowledgmentRejectsMismatchedTypedProofAndMixedKind() async throws {
        let id = UUID(), context = StudioControllerLampAcknowledgmentContext(controller_id: controllerID, session_id: UUID(), printer_id: "printer-a")
        let changes: [[String: Any]] = [["job_id": UUID().uuidString], ["controller_id": UUID().uuidString], ["session_id": UUID().uuidString],
            ["printer_id": "other"], ["source": "printer_success"], ["prior_outcome": "accepted"], ["state": "unknown"],
            ["process_id": true], ["window_id": 0], ["schema_version": 1.5], ["extra": "unknown"]]
        for change in changes {
            var wire = lampAckWire(id: id, context: context), job = wire["job"] as! [String: Any], proof = job["lamp_acknowledgment"] as! [String: Any]
            change.forEach { proof[$0.key] = $0.value }; job["lamp_acknowledgment"] = proof; wire["job"] = job
            let bytes = try JSONSerialization.data(withJSONObject: wire); let api = try client { _ in (200, bytes) }
            do { _ = try await api.acknowledgeChamberLight(id: id, controllerID: context.controller_id, sessionID: context.session_id, printerID: context.printer_id); XCTFail("Bad proof accepted") } catch { }
            api.invalidate()
        }
        for kind in ["print", "prepare_print"] {
            var wire = lampAckWire(id: id, context: context), job = wire["job"] as! [String: Any]; job["kind"] = kind; wire["job"] = job
            let bytes = try JSONSerialization.data(withJSONObject: wire); let api = try client { _ in (200, bytes) }
            do { _ = try await api.job(id: id); XCTFail("Acknowledgment cannot attach to another kind") } catch { }; api.invalidate()
        }
    }
    func testLampAcknowledgmentLostReplyAndOversizedBodyNeverRetry() async throws {
        let id = UUID(), context = StudioControllerLampAcknowledgmentContext(controller_id: controllerID, session_id: UUID(), printer_id: "printer-a")
        for oversized in [false, true] {
            let calls = ControllerCallCount(); let api = try client { _ in
                calls.increment(); if oversized { return (200, Data(repeating: 32, count: 1_048_577)) }; throw URLError(.networkConnectionLost)
            }
            do { _ = try await api.acknowledgeChamberLight(id: id, controllerID: context.controller_id, sessionID: context.session_id, printerID: context.printer_id); XCTFail("Expected rejection") } catch { }
            XCTAssertEqual(calls.value, 1); api.invalidate()
        }
    }
    func testLampAcknowledgmentHistoricalGETPreservesUnknownAndExactProofDates() async throws {
        let id = UUID(), context = StudioControllerLampAcknowledgmentContext(controller_id: controllerID, session_id: UUID(), printer_id: "printer-a")
        let wire = lampAckWire(id: id, context: context); let bytes = try JSONSerialization.data(withJSONObject: ["job": wire["job"]!]); let calls = ControllerCallCount()
        let api = try client { request in calls.increment(); XCTAssertEqual(request.httpMethod, "GET"); return (200, bytes) }
        let job = try await api.job(id: id); XCTAssertEqual(job.state, .uncertain)
        let proof = try XCTUnwrap(job.lamp_acknowledgment)
        let roundtrip = try StudioControllerCoding.decoder().decode(StudioControllerLampAcknowledgment.self, from: StudioControllerCoding.encoder().encode(proof))
        XCTAssertEqual(roundtrip, proof); XCTAssertEqual(calls.value, 1); api.invalidate()
    }
}

private func lampAckRequestBody(_ request: URLRequest) -> Data {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open(); defer { stream.close() }
    var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
    while data.count <= 65_536 {
        let n = stream.read(&bytes, maxLength: bytes.count)
        if n <= 0 { break }; data.append(contentsOf: bytes.prefix(n))
    }
    return data
}


extension StudioControllerClientTests {
    func testConnectionFaultUnauthorizedHealthAndStatusNeverRetry() async throws {
        for stage in ["health", "status"] {
            let calls = ControllerCallCount()
            let api = try client { request in
                calls.increment(); XCTAssertEqual(request.url?.path, "/v1/" + stage)
                return (401, Data("{\"error\":{\"message\":\"synthetic-secret-must-not-echo\"}}".utf8))
            }
            do {
                if stage == "health" { _ = try await api.health() }
                else { _ = try await api.status() }
                XCTFail("401 handshake must reject")
            } catch {
                XCTAssertEqual(error as? StudioControllerError, .denied)
                XCTAssertFalse(error.localizedDescription.contains("synthetic-secret"))
            }
            XCTAssertEqual(calls.value, 1); api.invalidate()
        }
    }
    func testConnectionFaultChangedValidPeerCertificateRequiresExplicitNewPinAndMatchesSANDate() async throws {
        let publicCertificate = Data(base64Encoded: "MIIBfDCCASKgAwIBAgIJAMnSXcCOZrtcMAoGCCqGSM49BAMCMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDAeFw0yNjEwMTQwODM1NThaFw0yNjEwMjEwODM1NThaMBoxGDAWBgNVBAMMD2NvbnRyb2xsZXIudGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABP14xvByoNr+Lp/eD8ohBCe7xPbDS7X0yK00SHfdTE8XT+9IpkFxs37q8W0yJPkjGbXCwRc17royAIYokeMnqVOjUTBPMBoGA1UdEQQTMBGCD2NvbnRyb2xsZXIudGVzdDATBgNVHSUEDDAKBggrBgEFBQcDATAOBgNVHQ8BAf8EBAMCB4AwDAYDVR0TAQH/BAIwADAKBggqhkjOPQQDAgNIADBFAiBrY3hwSsSqrOq5CJ+w1kQ6DfozMVWO+voR/SI9zQdaZAIhAKXIbh6ww9+BKhxm/crfmsiV0JSCcRiS6I1u1b0Hp3e0")!
        let verificationDate = Date(timeIntervalSince1970: 1791970558.0)
        let result = try await Task.detached(priority: .utility) { () throws -> [Bool] in
            let old = try StudioControllerTestFixture.configuration()
            let replacement = try StudioControllerConfiguration(address: old.baseURL.absoluteString, certificate: publicCertificate,
                fingerprint: StudioControllerConfiguration.sha256(publicCertificate))
            guard let oldLeaf = SecCertificateCreateWithData(nil, old.certificateDER as CFData),
                  let replacementLeaf = SecCertificateCreateWithData(nil, publicCertificate as CFData) else {
                throw StudioControllerError.invalidCertificate
            }
            func trust(_ leaf: SecCertificate) throws -> SecTrust {
                var value: SecTrust?
                guard SecTrustCreateWithCertificates(leaf, SecPolicyCreateSSL(true, "controller.test" as CFString), &value) == errSecSuccess,
                      let value else { throw StudioControllerError.invalidCertificate }
                return value
            }
            let parsed: Certificate
            do { parsed = try Certificate(replacementLeaf) }
            catch { print("PUBLIC_CERT_PARSER_ERROR", String(describing: error)); throw error }
            let diagnosticTrust = try trust(replacementLeaf)
            let statuses = [SecTrustSetPolicies(diagnosticTrust, SecPolicyCreateSSL(true, "controller.test" as CFString)),
                SecTrustSetAnchorCertificates(diagnosticTrust, [replacementLeaf] as CFArray),
                SecTrustSetAnchorCertificatesOnly(diagnosticTrust, true),
                SecTrustSetNetworkFetchAllowed(diagnosticTrust, false),
                SecTrustSetVerifyDate(diagnosticTrust, verificationDate as CFDate)]
            var diagnosticError: CFError?
            let directValidity = SecTrustEvaluateWithError(diagnosticTrust, &diagnosticError)
            print("PUBLIC_CERT_DIAGNOSTIC", statuses, "dateInBounds", parsed.notValidBefore <= verificationDate && verificationDate <= parsed.notValidAfter,
                  "directValidity", directValidity, "securityErrorCode", diagnosticError.map { CFErrorGetCode($0) } ?? 0)
            let wrongHost = try StudioControllerConfiguration(address: "https://wrong.test", certificate: publicCertificate,
                fingerprint: replacement.certificateSHA256)
            return [StudioControllerTrust.evaluate(try trust(oldLeaf), configuration: old, date: verificationDate),
                    StudioControllerTrust.evaluate(try trust(replacementLeaf), configuration: old, date: verificationDate),
                    StudioControllerTrust.evaluate(try trust(replacementLeaf), configuration: replacement, date: verificationDate),
                    StudioControllerTrust.evaluate(try trust(replacementLeaf), configuration: wrongHost, date: verificationDate),
                    StudioControllerTrust.evaluate(try trust(replacementLeaf), configuration: replacement, date: verificationDate.addingTimeInterval(8 * 86400))]
        }.value
        XCTAssertEqual(result, [true, false, true, false, false], "Only an explicitly selected new pin with valid SAN/date can accept the new public peer leaf.")
    }
}
