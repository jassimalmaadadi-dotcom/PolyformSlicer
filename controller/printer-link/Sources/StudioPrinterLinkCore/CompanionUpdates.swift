import AppKit

extension CompanionSetupEnvironment {
    var updates: CompanionUpdates? { nil }
}

/// One redacted reply from the installed interpreter. Checking never runs an installer.
struct CompanionUpdates {
    enum Command: String { case settings, enable, disable, check }
    struct Reply: Decodable {
        let status: String
        let automatic: Bool
        let build: String
        let offered: String?
        let printer_actions: Int

        var message: String {
            switch status {
            case "current": return "Build \(build) is up to date."
            case "ready":
                return "Build \(offered ?? "") downloaded. " + (automatic
                    ? "Close this window and quit Companion. Installation waits until the Mac is idle at night."
                    : "Automatic updates are off. Turn them on to install overnight, or use the official installer.")
            case "busy": return "Update postponed. Wait for prints, transfers and camera sessions to finish. Companion will try again overnight."
            case "window_open": return "Update postponed while Companion was open. Quit the app when you’re done. Background connections stay on."
            case "refused": return "Companion couldn’t verify the update. Check again later."
            case "recovery": return "An update needs attention. Keep your files in place and reopen Companion to finish recovery."
            case "rolled_back": return "The last update failed. Companion restored the previous build."
            case "unavailable": return "Update information is unavailable. Companion will keep working. Try again later."
            case "installed": return "Companion updated to build \(build)."
            default: return automatic ? "Automatic updates are on." : "Automatic updates are off."
            }
        }
    }

    let build: String
    let run: @MainActor ([String]) async throws -> (Int32, Data)

    @MainActor func perform(_ command: Command) async throws -> Reply {
        let (exit, bytes) = try await run(["-m", "controller.mac_update", command.rawValue])
        guard exit == 0, bytes.count <= 4096,
              let reply = try? JSONDecoder().decode(Reply.self, from: bytes), reply.printer_actions == 0,
              reply.build == build, let current = Int(build), current > 0, String(current) == build,
              ["settings", "current", "ready", "unavailable", "refused", "busy", "window_open", "recovery",
               "rolled_back", "installed"].contains(reply.status),
              command != .enable || reply.automatic, command != .disable || !reply.automatic else {
            throw CompanionSetupError.changedInstallation
        }
        if reply.status == "ready" {
            guard let offered = reply.offered, let next = Int(offered), next > current,
                  String(next) == offered else { throw CompanionSetupError.changedInstallation }
        }
        return reply
    }
}

/// Keep the connection screen compact. The sheet stays responsive during discovery.
@MainActor final class CompanionUpdatesSheet: NSObject {
    let alert = NSAlert()
    let automatic = NSButton(checkboxWithTitle: "Install updates automatically", target: nil, action: nil)
    let check = NSButton(title: "Check for Updates", target: nil, action: nil)
    let status = NSTextField(wrappingLabelWithString: "")
    private let client: CompanionUpdates
    private var working = false

    init(_ client: CompanionUpdates) {
        self.client = client
        super.init()
        alert.messageText = "Companion updates · Build \(client.build)"
        alert.informativeText = "At 3:30 AM, Companion checks for updates and installs them when its window is closed and no prints or transfers are active."
        let area = NSView(frame: NSRect(x: 0, y: 0, width: 330, height: 126))
        automatic.setAccessibilityIdentifier("companion.automaticUpdates")
        automatic.target = self
        automatic.action = #selector(toggle)
        automatic.frame = NSRect(x: 0, y: 100, width: 320, height: 22)
        check.setAccessibilityIdentifier("companion.checkForUpdates")
        check.target = self
        check.action = #selector(checkNow)
        check.frame = NSRect(x: -5, y: 64, width: 164, height: 32)
        check.bezelStyle = .rounded
        status.setAccessibilityIdentifier("companion.updateStatus")
        status.frame = NSRect(x: 0, y: 0, width: 330, height: 60)
        status.font = .systemFont(ofSize: 13)
        area.addSubview(automatic)
        area.addSubview(check)
        area.addSubview(status)
        alert.accessoryView = area
        let done = alert.addButton(withTitle: "Done")
        automatic.nextKeyView = check
        check.nextKeyView = done
        alert.window.initialFirstResponder = check
        automatic.isEnabled = false
        check.isEnabled = false
    }

    @objc private func toggle() { submit(automatic.state == .on ? .enable : .disable) }
    @objc private func checkNow() { submit(.check) }

    func submit(_ command: CompanionUpdates.Command) {
        guard !working else { return }
        working = true
        automatic.isEnabled = false
        check.isEnabled = false
        switch command {
        case .check: status.stringValue = "Checking for updates…"
        case .settings: status.stringValue = "Reading settings…"
        case .enable, .disable: status.stringValue = "Saving settings…"
        }
        Task {
            do {
                let result = try await client.perform(command)
                automatic.allowsMixedState = false
                automatic.state = result.automatic ? .on : .off
                automatic.isEnabled = true
                status.stringValue = result.message
            } catch {
                automatic.allowsMixedState = true
                automatic.state = .mixed
                status.stringValue = "Couldn’t confirm update settings. Reopen Updates and try again."
            }
            check.isEnabled = true
            working = false
            NSAccessibility.post(element: status, notification: .valueChanged)
        }
    }
}
