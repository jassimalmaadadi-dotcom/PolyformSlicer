import Foundation

/// Independent preferences: opening Preview must not hide Prepare's setup.
enum StudioWorkspaceSidebar {
    static func defaultVisible(_ workspace: StudioWorkspace) -> Bool { workspace == .prepare }

    static func key(_ workspace: StudioWorkspace,
                    environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        StudioPreviewPreferences.key("workspace.sidebar." + workspace.rawValue.lowercased() + ".v1", environment: environment)
    }

    static func visible(_ workspace: StudioWorkspace, defaults: UserDefaults,
                        environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let key = key(workspace, environment: environment)
        return defaults.object(forKey: key) as? Bool ?? defaultVisible(workspace)
    }
}
