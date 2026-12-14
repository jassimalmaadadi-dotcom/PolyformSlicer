import CryptoKit
import Foundation

/// A customer update runs in the new app, alongside the original. Only the
/// sealed Python transaction may change the original, its agents or its records.
struct CompanionCustomerUpdate {
    struct Review: Equatable {
        let installed: String
        let offered: String
        let seal: String
    }
    enum Problem: Error, Equatable {
        case notNewer, busy, notReady, printerConfirmation, closeOriginal, changed, restored, recovery, archive, untrusted, incomplete
        init(code: String) {
            switch code {
            case "newer_build_required", "already_installed": self = .notNewer
            case "update_busy", "transaction_busy": self = .busy
            case "update_activity_unavailable": self = .notReady
            case "update_printer_confirmation_required": self = .printerConfirmation
            case "companion_window_open": self = .closeOriginal
            case "plan_changed": self = .changed
            case "update_failed_previous_restored": self = .restored
            case "backup_unavailable": self = .archive
            case "recovery_required", "rollback_incomplete", "recovery_blocked": self = .recovery
            case "runtime_file_changed", "installation_file_changed", "release_owner_mismatch",
                 "candidate_copy_changed", "install_metadata_invalid", "service_definition_changed",
                 "incompatible_release", "separate_candidate_required": self = .untrusted
            default: self = .incomplete
            }
        }
        var message: String {
            switch self {
            case .notNewer: return "This copy is the same build or older. Open the Companion you already set up."
            case .busy: return "Finish active jobs, transfers and remote sessions. Check for any print that needs attention, then try again."
            case .notReady: return "Open the installed Companion to check printer status and finish any pending jobs. Quit its window before retrying."
            case .printerConfirmation: return "Wait for the additional printer to finish. In Slicer, select it and open its files through Companion for a fresh report. Then retry the update."
            case .closeOriginal: return "Quit the original Companion window. Leave its files in place, then check again."
            case .changed: return "The installation changed since you reviewed it. Check both copies again before installing."
            case .restored: return "The new services did not start correctly. Your previous Companion was restored."
            case .archive: return "The update switched to the new build, but the backup needs attention. Keep both copies. Check free space and reopen the installed Companion to finish recovery."
            case .recovery: return "An earlier update needs attention. Leave both copies in place and open the installed Companion to recover. Contact support if recovery cannot finish."
            case .untrusted: return "Companion could not verify both copies. Keep the original app and your setup. Use a separate official update from Polyform."
            case .incomplete: return "Companion could not confirm the result. Keep both copies and check the installed app before trying again."
            }
        }
    }

    let installed: URL
    let candidate: URL
    let run: @MainActor ([String]) async throws -> (Int32, Data)

    private struct Receipt: Decodable {
        let status: String
        let printer_actions: Int
        let installed_build: String?
        let new_build: String?
        let plan_sha256: String?
        let error: String?
    }

    @MainActor func perform(review: Review? = nil) async throws -> Review {
        guard installed.isFileURL, candidate.isFileURL, installed.path != candidate.path else { throw Problem.untrusted }
        var arguments = ["-m", "controller.fresh_update", review == nil ? "inspect-install" : "apply-install",
                         "--candidate", candidate.path]
        if let review { arguments += ["--expected-plan", review.seal] }
        let (status, bytes) = try await run(arguments)
        guard bytes.count <= 16384, let reply = try? JSONDecoder().decode(Receipt.self, from: bytes),
              reply.printer_actions == 0 else { throw Problem.incomplete }
        if status != 0 || reply.status == "failed" { throw Problem(code: reply.error ?? "") }
        guard reply.status == (review == nil ? "reviewed" : "committed"), reply.error == nil,
              let before = reply.installed_build, let after = reply.new_build,
              let old = Int(before), old > 0, String(old) == before,
              let new = Int(after), new > old, String(new) == after,
              let seal = reply.plan_sha256, seal.utf8.count == 64,
              seal.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw Problem.incomplete }
        let checked = Review(installed: before, offered: after, seal: seal)
        if let review, checked != review { throw Problem.incomplete }
        return checked
    }

    /// Never try to enroll or restart on top of an unjournaled Finder swap.
    /// The running signature has already been checked at the GUI entry point.
    static func matchesInstallation(app: URL, runtimeSeal: String, executableSeal: String) -> Bool {
        func digest(_ relative: String, limit: Int) -> String? {
            let file = app.appendingPathComponent(relative)
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= limit, let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                  data.count == size else { return nil }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return digest("Contents/Resources/FreshRuntime/manifest.json", limit: 1 << 20) == runtimeSeal
            && digest("Contents/MacOS/studio-printer-link", limit: 256 << 20) == executableSeal
    }
}

enum CompanionUpgradeScreen: Equatable {
    case checking, review(previous: String, next: String), applying, installed(String)
    case problem(CompanionCustomerUpdate.Problem), replaced
}

extension CompanionSetupEnvironment {
    var customerUpdate: CompanionCustomerUpdate? { nil }
    func installedPayloadMatches() async -> Bool { true }
}
