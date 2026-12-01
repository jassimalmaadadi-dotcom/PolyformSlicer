import Combine
import GameController
import UIKit

/// Keyboard presence changes presentation only. UIKit continues to own typing,
/// selection, shortcuts and focus, including when an accessory is attached mid-edit.
@MainActor final class StudioKeyboardPresence: ObservableObject {
    static let shared = StudioKeyboardPresence(
        testOverride: simulatorOverride(environment: ProcessInfo.processInfo.environment))

    @Published private(set) var isConnected: Bool
    private let readConnection: () -> Bool
    private let testOverride: Bool?
    private var observations: [AnyCancellable] = []

    init(readConnection: @escaping () -> Bool = { GCKeyboard.coalesced != nil },
         notifications: NotificationCenter = .default, testOverride: Bool? = nil) {
        self.readConnection = readConnection
        self.testOverride = testOverride
        isConnected = testOverride ?? readConnection()
        observations = [
            notifications.publisher(for: .GCKeyboardDidConnect)
                .receive(on: RunLoop.main).sink { [weak self] _ in self?.connectionChanged(true) },
            notifications.publisher(for: .GCKeyboardDidDisconnect)
                .receive(on: RunLoop.main).sink { [weak self] _ in self?.connectionChanged(false) },
            notifications.publisher(for: UIApplication.didBecomeActiveNotification)
                .receive(on: RunLoop.main).sink { [weak self] _ in self?.refresh() }
        ]
    }

    func refresh() { connectionChanged(readConnection()) }

    func hardwareKeyPressed() {
        // UIPress.key is also useful when the first actual key event reaches
        // UIKit before GameController publishes its connection notification.
        connectionChanged(true)
    }

    private func connectionChanged(_ connected: Bool) {
        let next = testOverride ?? connected
        if isConnected != next { isConnected = next }
    }

    static func simulatorOverride(environment: [String: String]) -> Bool? {
        #if targetEnvironment(simulator)
        guard let session = environment["STUDIO_UI_TEST_SESSION"], UUID(uuidString: session) != nil else { return nil }
        switch environment["STUDIO_UI_TEST_KEYBOARD"] {
        case "connected": return true
        case "disconnected": return false
        default: return nil
        }
        #else
        return nil
        #endif
    }
}
