import Foundation

/// Printing through the Mac (the "Mac route"): the iPad uploads the sliced
/// package to the paired controller (PUT /v1/artifacts), records the job, then
/// sends one POST /v1/lan-prints. The Mac's printer-link helper uploads the
/// file to the printer's USB stick over FTPS and publishes the same
/// `project_file` the iPad sends directly (StudioProjectFile). The iPad then
/// only reads the Mac's record of the job; it never sends the POST again.
///
/// The direct route (StudioLANPrinter.start) is unchanged and is always used
/// when this iPad has its own local session to the printer.
enum StudioRemotePrintPolicy {
    /// Fallback for older companions without bounded chunk admission.
    static let packageByteLimit = 30 * 1_048_576
    /// The longest a job can stay in flight on the Mac, on its own clock
    /// (controller/server/lan_print.py): 15 min to upload to the printer,
    /// 60 s for the printer's answer, then 25 min + 60 s watching the start.
    static let macJobLifetime: TimeInterval = 15 * 60 + 60 + 25 * 60 + 60
    /// How long the iPad keeps reading the Mac's record after the Mac last
    /// answered: past the Mac's longest job life, so a job still in flight
    /// there has settled by then. After that the owner can check again.
    static let macFollowWindow: TimeInterval = macJobLifetime + 5 * 60

    /// The lowercase SHA-256 of a printer serial, as the Mac reports its
    /// printer link's printer (lan_print.printer_serial_sha256).
    static func printerSerialSHA256(_ serial: String) -> String {
        StudioControllerConfiguration.sha256(Data(serial.utf8))
    }
}

/// Whether the paired controller can take a print right now.
enum StudioRemotePrintReadiness: Equatable {
    case ready(controllerID: UUID, sessionID: UUID)
    case unavailable(String)

    var isReady: Bool { if case .ready = self { return true }; return false }
    /// Why the Mac can't print now, in plain English.
    var reason: String? { if case .unavailable(let reason) = self { return reason }; return nil }
}

/// What the Mac route needs from the controller connection: its last
/// /v1/status, whether that answer is current (connected, under 15 s old,
/// same controller and session), and the authenticated API of that same
/// connection. It must not depend on the Bambu Connect printer observation,
/// which goes stale while the printer is in LAN-only mode.
struct StudioRemotePrintModelProof: Equatable {
    let controllerID: UUID
    let controllerSession: UUID
    let connectionGeneration: UUID
    let printerSerialSHA256: String
    let printerSubscription: UUID
    var printerModel: String? = nil
    var printerProduct: String? = nil
    static let h2cProduct = "Bambu Lab H2C"
    var verifiedH2CProduct = false

    // Do not derive a variant (O1C, O1C2, ...) from a product name. The
    // v2 route requires the same corroboration at review and handoff.
    func feedReviewVersion(_ lan: StudioControllerLanPrintStatus?) -> Int? {
        guard let lan, lan.helperReady, lan.printer_serial_sha256 == printerSerialSHA256,
              lan.feed_review == 1, exactModel != nil else { return nil }
        if let printerModel { return !printerModel.isEmpty && !verifiedH2CProduct ? 1 : nil }
        return verifiedH2CProduct && printerProduct == Self.h2cProduct &&
            lan.h2c_product_review == 1 && lan.h2c_tool_review == 1 ? 2 : nil
    }

    var exactModel: String? {
        StudioPrinterIdentityPolicy.exactSupportedModel(code: printerModel, product: printerProduct)
    }
}

extension StudioH2CObservedInventory {
    /// A product name alone cannot distinguish this topology. All relevant
    /// domains must come from one fresh full report, not a set of later deltas.
    func verifiesH2CProduct(full: StudioH2CObservationReceipt, now: StudioH2CObservationReceipt) -> Bool {
        let model = StudioRemotePrintModelProof.h2cProduct
        guard rackSupported.receipt == full, case .known(true) = rackSupported.evidence,
              extruders.receipt == full, nozzles.receipt == full, ams.receipt == full,
              let hardware = try? syncInventory(kind: .printer, model: model, now: now),
              !hardware.nozzles.isEmpty, hardware.nozzles.allSatisfy({ (0.1...1).contains($0.diameter ?? 0) }),
              let feeds = try? syncInventory(kind: .filaments, model: model, now: now),
              !feeds.slots.isEmpty else { return false }
        return true
    }
}

extension StudioDeviceStore {
    /// Independent end-to-end printer observation used only for a v2
    /// Companion project print. No control, storage or Direct LAN exemption.
    func h2cProductBinding(serial: String) -> StudioH2CObservationBinding? {
        guard let binding = printerSyncObservation()?.binding, binding.deviceKey == serial,
              projectPrinterModel == StudioRemotePrintModelProof.h2cProduct,
              printReviewSnapshot?.printerModel == nil, printReviewSnapshot?.productName == StudioRemotePrintModelProof.h2cProduct,
              let generic = observedPrinterSyncInventory, generic.binding == binding,
              generic.modelCode == nil, !generic.blocksSnapshotFallback,
              let inventory = observedH2CInventory, inventory.binding == binding,
              let full = printFullReceipt else { return nil }
        let now = printReviewBoundary()
        guard inventory.verifiesH2CProduct(full: .init(receivedAt: full.receivedAt, receivedUptime: full.receivedUptime),
                                          now: .init(receivedAt: now.receivedAt, receivedUptime: now.receivedUptime))
        else { return nil }
        return binding
    }
}

@MainActor protocol StudioRemotePrintLink: AnyObject, Sendable {
    var printerScopeDigest: String? { get }
    func recoveryAPI(controllerID: UUID, printerScope: String?) -> (any StudioControllerAPI)?
    var remotePrintModelProof: StudioRemotePrintModelProof? { get }
    var remoteProjectPrintModelProof: StudioRemotePrintModelProof? { get }
    func remoteRackPrintModelProof(for printer: StudioRackPrinter) -> StudioRemotePrintModelProof?
    var remotePrintStatus: StudioControllerStatus? { get }
    var remotePrintStatusIsFresh: Bool { get }
    /// The controller's current client, or nil while it isn't connected.
    var remotePrintAPI: (any StudioControllerAPI)? { get }
}

extension StudioRemotePrintLink {
    var printerScopeDigest: String? { nil }
    func recoveryAPI(controllerID: UUID, printerScope: String?) -> (any StudioControllerAPI)? {
        guard printerScope == printerScopeDigest, remotePrintStatusIsFresh,
              remotePrintStatus?.controller_id == controllerID else { return nil }
        return remotePrintAPI
    }

    // Legacy and test links cannot silently authorize a write.
    var remotePrintModelProof: StudioRemotePrintModelProof? { nil }
    var remoteProjectPrintModelProof: StudioRemotePrintModelProof? { remotePrintModelProof }
    func remoteRackPrintModelProof(for printer: StudioRackPrinter) -> StudioRemotePrintModelProof? { nil }
    var remotePrintReadiness: StudioRemotePrintReadiness {
        guard remotePrintAPI != nil, remotePrintStatusIsFresh, let status = remotePrintStatus else {
            return .unavailable("Your computer isn't connected right now.")
        }
        guard let lan = status.lan_print else { return .unavailable("Polyform Slicer Companion on your computer can't print over its network link yet.") }
        guard !lan.unreadable else { return .unavailable("Your computer's print status couldn't be read.") }
        guard lan.enabled else { return .unavailable("Printing through your computer is turned off on the computer.") }
        if let blocker = lan.admission_blocker { return .unavailable(StudioRemotePrintText.admissionIssue(blocker)) }
        switch lan.helper {
        case "ready": return .ready(controllerID: status.controller_id, sessionID: status.session_id)
        case "credential_unavailable": return .unavailable("On your computer, open Polyform Slicer Companion and enter the printer's access code.")
        case "starting": return .unavailable("Your computer's printer link is starting.")
        default: return .unavailable("Your computer's printer link isn't running.")
        }
    }

    /// Available only from a current authenticated connection to the exact
    /// printer the owner is checking. Generic blockers have no review action.
    func remoteMotionReviewForPrinter(_ expected: String?) -> StudioControllerMotionReviewContext? {
        guard remotePrintAPI != nil, remotePrintStatusIsFresh, let status = remotePrintStatus,
              let expected, StudioControllerReviewValidation.digest(expected),
              let lan = status.lan_print, !lan.unreadable,
              lan.printer_serial_sha256 == expected,
              let review = lan.admission_blocker?.review,
              review.printer_serial_sha256 == expected else { return nil }
        return .init(controllerID: status.controller_id, sessionID: status.session_id, review: review)
    }

    /// remotePrintReadiness, and the Mac's printer link drives the same
    /// printer this iPad read the AMS slots and hotends from (`expected`: the
    /// SHA-256 of that printer's serial). A mismatch, or a printer either side
    /// can't name, is not ready: the mapping would go to the wrong trays.
    func remotePrintReadinessForPrinter(_ expected: String?) -> StudioRemotePrintReadiness {
        let readiness = remotePrintReadiness
        guard readiness.isReady else { return readiness }
        guard let expected, StudioControllerReviewValidation.digest(expected) else {
            return .unavailable("Polyform Slicer doesn't know which printer the filaments were matched against. Open the printer on the Device tab, then open this sheet again.")
        }
        guard let macPrinter = remotePrintStatus?.lan_print?.printer_serial_sha256 else {
            return .unavailable("Your computer didn't say which printer it prints to, so Polyform Slicer can't check that it's this printer. Update Polyform Slicer Companion on your computer.")
        }
        guard macPrinter == expected else {
            return .unavailable("Your computer prints to a different printer than the one the filaments were matched against.")
        }
        return readiness
    }
}

/// Adopted by StudioControllerStore (in its own file, where its client is
/// visible) to hand the Mac route the client of its current connection, so
/// the route never opens a second relay session. nil while not connected.
@MainActor protocol StudioRemotePrintAPIProviding: AnyObject {
    var remotePrintAPI: (any StudioControllerAPI)? { get }
}

/// The app's controller store as the Mac route's link.
@MainActor final class StudioControllerRemotePrintLink: StudioRemotePrintLink {
    let controller: StudioControllerStore
    init(_ controller: StudioControllerStore) { self.controller = controller }

    var remotePrintModelProof: StudioRemotePrintModelProof? {
        controller.modelIdentityChangeBlock == nil ? printerModelProof : nil
    }

    var remoteProjectPrintModelProof: StudioRemotePrintModelProof? {
        if let a1 = controller.a1ProjectModelEvidence { return a1 }
        guard var proof = remotePrintModelProof else { return nil }
        if proof.printerModel == nil, proof.printerProduct == StudioRemotePrintModelProof.h2cProduct {
            proof.verifiedH2CProduct = controller.hasCurrentH2CProduct
        }
        return proof
    }

    private var printerModelProof: StudioRemotePrintModelProof? {
        guard let status = controller.status,
              let serial = status.printer?.identity?.serial_sha256,
              let subscription = status.printer_model_subscription,
              let evidence = status.printer_model_evidence,
              subscription.printer_serial_sha256 == serial else { return nil }
        return .init(controllerID: status.controller_id, controllerSession: status.session_id,
                     connectionGeneration: controller.recoveryConnectionGeneration,
                     printerSerialSHA256: serial, printerSubscription: subscription.session_id,
                     printerModel: evidence.printer_type, printerProduct: evidence.product_name)
    }
    func remoteRackPrintModelProof(for printer: StudioRackPrinter) -> StudioRemotePrintModelProof? {
        controller.rackProjectModelEvidence(for: printer)
    }
    var printerScopeDigest: String? { controller.printerScopeDigest }
    func recoveryAPI(controllerID: UUID, printerScope: String?) -> (any StudioControllerAPI)? {
        guard let target = controller.recoveryController(for: printerScope),
              target.transportIsFresh, target.status?.controller_id == controllerID else { return nil }
        return target.ledgerReadAPI
    }
    var remotePrintStatus: StudioControllerStatus? { controller.status }
    /// Connected, /v1/status under 15 s old, same controller and session.
    var remotePrintStatusIsFresh: Bool { controller.transportIsFresh }
    var remotePrintAPI: (any StudioControllerAPI)? { controller.remotePrintAPI }
}

/// Which way a print can go now, and what still stands in the way. One gate
/// across every ledger: this iPad's (direct and Mac jobs), the Mac's LAN
/// print ledger, its bridge ledger and the controller's own command record.
struct StudioPrintRouteGate: Equatable {
    /// This iPad has its own local session to the printer.
    var canSendLocal: Bool
    /// nil when this screen has no controller to ask.
    var mac: StudioRemotePrintReadiness?
    /// lan.blockingJob: a job of either route in flight or still to check.
    var ledgerBlocking: Bool
    /// lan.watchingJob: a direct print is still starting.
    var watching: Bool
    /// controller.attempt: an unresolved command sent through the controller.
    var controllerAttemptUnresolved: Bool
    /// status.lan_print.blocking_job_id (or an unreadable lan_print section).
    var macPrintBlocks: Bool
    /// status.bridge_print.blocking_job_id.
    var bridgePrintBlocks: Bool
    var packageBytes: Int?
    var maximumMacPackageBytes: Int = StudioRemotePrintPolicy.packageByteLimit

    var route: StudioLANPrintJob.Route? {
        if canSendLocal { return .direct }
        if mac?.isReady == true { return .viaMac }
        return nil
    }

    var packageTooLargeForMac: Bool {
        route == .viaMac && (packageBytes ?? 0) > maximumMacPackageBytes
    }

    /// A job recorded somewhere other than this iPad's ledger that must be
    /// finished or checked first. An old status still blocks; it never enables.
    var otherLedgerBlocker: String? {
        if controllerAttemptUnresolved { return "A command sent through your computer needs checking first." }
        if macPrintBlocks { return "Your computer is still handling a print, or one needs checking first." }
        if bridgePrintBlocks { return "A print sent through the Bambu bridge on your computer needs checking first." }
        return nil
    }

    var allowsPrint: Bool {
        route != nil && !ledgerBlocking && !watching && otherLedgerBlocker == nil && !packageTooLargeForMac
    }

    /// The controller's own ledgers as they stand now (its command record,
    /// its LAN print ledger and its bridge ledger), for checking again right
    /// before a print command is sent.
    @MainActor static func controllerLedgerBlocker(of controller: StudioControllerStore) -> String? {
        StudioPrintRouteGate(canSendLocal: false, mac: nil, ledgerBlocking: false, watching: false,
            controllerAttemptUnresolved: controller.attempt != nil,
            macPrintBlocks: controller.status?.lan_print?.blocks == true,
            bridgePrintBlocks: controller.bridgePrintBlocks, packageBytes: nil).otherLedgerBlocker
    }
}

/// Plain-English reasons for Mac-route outcomes.
enum StudioRemotePrintText {
    static func admissionIssue(_ blocker: StudioControllerPrintAdmissionBlocker) -> String {
        guard let review = blocker.review else { return "Your computer reports an issue that needs attention before printing. Check Studio on your computer." }
        let date = review.created_at.formatted(date: .abbreviated, time: .shortened)
        return "The \(review.actionName) action from \(date) never confirmed. Review it before printing."
    }

    static func printerStatus(connected: Bool, needsAttention: Bool, printerIdle: Bool) -> String {
        if needsAttention { return "Needs attention" }
        if !connected { return "Not connected" }
        return printerIdle ? "Idle" : "Busy"
    }

    static func routeTitle(_ route: StudioLANPrintJob.Route?, latencyMilliseconds: Int? = nil, hasMac: Bool) -> String {
        switch route {
        case .direct: return "Direct · Local network"
        case .viaMac: return "Via Companion"
        case nil: return "Not connected"
        }
    }

    static func uploadFailure(_ error: Error) -> String {
        let base = "The upload to your computer failed, so nothing was sent to the printer."
        if let failure = error as? StudioPrintPackageError {
            return base + " " + (failure.errorDescription ?? "The print file couldn't be read. Slice the plate again.")
        }
        if let failure = error as? StudioControllerError {
            switch failure {
            case .changedArtifact, .rejected: return base + " Your computer didn't accept the print file. Slice the plate again."
            case .denied: return base + " Your computer rejected Polyform Slicer's authorization."
            default: break
            }
        }
        if let url = error as? URLError, url.code == .timedOut {
            return base + " It took too long; printing through your computer works best with smaller files."
        }
        return base
    }

    /// Why the Mac refused the one POST (nothing was recorded there).
    static func refusal(_ code: String?) -> String {
        "Your computer didn't take the print, so nothing was sent to the printer. " +
            (StudioLanPrintFailure.describe(code) ?? "It refused the request" + (code.map { " (\($0))" } ?? "") + ".")
    }

    /// The Mac's own error field for a job, when it has one: the codes the
    /// controller writes (controller/server/lan_print.py) and the ones its
    /// printer-link helper reports and the controller passes through
    /// (PrintLinkEngine.swift, ArtifactUploader.swift, PrinterSession.swift).
    /// The same code can end a job as failed, uncertain or unconfirmed, so
    /// each text says what happened, never whether something printed; the
    /// job's state says that.
    static func jobReason(_ error: String?) -> String? {
        guard let error, !error.isEmpty else { return nil }
        switch error {
        // Written by the controller.
        case "controller_restarted": return "Polyform Slicer Companion on your computer restarted."
        case "helper_stopped": return "The printer link on your computer stopped."
        case "upload_timeout": return "The upload to the printer took too long."
        case "result_timeout": return "The printer didn't answer the print command in time."
        case "watch_timeout": return "The printer hadn't reported printing after 25 minutes."
        case "helper_write_failed": return "Your computer couldn't confirm its printer link got the go-ahead."
        case "helper_protocol_error": return "Your computer's printer link answered out of order."
        case "printer_refused": return "The printer refused the print."
        case "printer_reply_unknown": return "The printer's answer to the print command wasn't clear."
        case "not_sent": return "Your computer's printer link didn't send the print."
        // Reported by the printer link on the Mac.
        case "busy": return "The printer link on your computer was busy with another print."
        case "printer_busy": return "The printer was busy."
        case "printer_status_stale": return "Your computer had no current report from the printer."
        case "rack_review_changed", "rack_review_unavailable", "rack_review_required":
            return "Refresh the printer and review the hotends and filament assignments again."
        case "printer_unreachable", "connection_closed", "connection_lost", "keepalive_timeout":
            return "Your computer couldn't reach the printer."
        case "local_network_denied": return "Your computer isn't allowed to use the local network. Check its Local Network privacy setting."
        case "tls_rejected", "certificate_chain_unavailable", "trust_unavailable":
            return "Your computer couldn't verify the printer's identity."
        case "invalid_credential", "authentication_rejected":
            return "The printer didn't accept the access code your computer has. Check it on the computer."
        case "subscription_rejected", "protocol_rejected": return "The printer refused your computer's connection."
        case "session_changed": return "Your computer's connection to the printer changed before the print command."
        case "go_expired": return "The go-ahead to start the print expired before it was used."
        case "go_rejected", "token_unavailable": return "Your computer's printer link didn't accept the go-ahead."
        case "send_failed": return "Your computer couldn't send the print command."
        case "mapped_slot_empty", "no_mapped_filament":
            return "The selected feeder is empty or its material is unknown. Check the loaded filament, then refresh."
        case "printer_identity_unavailable", "feed_review_changed", "feed_review_required":
            return "The printer, loaded filament or nozzle could not be verified. Refresh the printer and review the plate."
        case "task_id_in_use":
            return "The printer already reports this task ID. No start command was sent."
        case "invalid_mapping", "mapped_ams_missing":
            return "The AMS slots chosen for this print don't match what the printer reports."
        case "artifact_missing", "artifact_invalid", "artifact_unreadable":
            return "Your computer couldn't read the uploaded print file."
        case "artifact_changed": return "The print file on your computer changed. Slice the plate again."
        case "upload_failed": return "The upload to the printer failed."
        default:
            if error.hasPrefix("upload_") { return uploadReason(error) }
            if let known = StudioLanPrintFailure.describe(error) { return known }
            let text = String(error.prefix(80)).replacingOccurrences(of: "_", with: " ")
            return "Your computer reported: \(text)."
        }
    }

    /// The helper's upload codes: "upload_" + the transfer failure, plus
    /// "_partial_file_possible" when part of the file may be on the stick.
    private static func uploadReason(_ code: String) -> String {
        let marker = "_partial_file_possible"
        let partial = code.hasSuffix(marker)
        let kind = String(code.dropFirst("upload_".count).dropLast(partial ? marker.count : 0))
        let base: String
        switch kind {
        case "certificate_rejected": base = "Your computer couldn't verify the printer's identity for the upload."
        case "session_not_resumed": base = "The printer did not confirm the protected data connection."
        case "connection_failed": base = "Your computer could not open the printer's upload connection. Check LAN settings and network access."
        case "timeout": base = "The upload to the printer took too long."
        case "protocol_rejected": base = "The printer rejected a file transfer command. Check firmware and LAN transfer compatibility."
        case "remote_rejected": base = "The printer refused the upload. Check for writable printer storage with enough free space."
        case "package_changed", "integrity_mismatch": base = "The print file changed during the upload. Slice the plate again."
        case "cancelled": base = "The upload to the printer was stopped."
        case "busy": base = "The printer was already receiving another upload."
        default: base = "The upload to the printer failed."
        }
        return partial ? base + " Part of the file may be left on the printer's storage." : base
    }
}
