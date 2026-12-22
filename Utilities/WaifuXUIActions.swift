import AppKit

/// Runtime services request a UI action without depending on AppDelegate.
@MainActor
enum WaifuXUIActions {
    enum Action: String, Codable, Sendable {
        case main, library, wallpaperDetail, settings, deskStudio, scheduler, updates, releaseMemory

        /// Whether this action presents the main library/explore window.
        /// Non-main actions (such as settings, desk studio, or scheduler) must not
        /// pop up or flash the main window when launched.
        var requiresMainWindow: Bool {
            switch self {
            case .main, .library, .wallpaperDetail:
                return true
            case .settings, .deskStudio, .scheduler, .updates, .releaseMemory:
                return false
            }
        }

        /// Whether this action stays in accessory (no-Dock) mode when opened
        /// standalone without the main window or any other regular window.
        /// Settings/scheduler/updates keep independent no-Dock presentation;
        /// full workspaces like Desk Studio use `.regular` so Dock / ⌘Tab / Window menu work.
        var prefersAccessoryWhenStandalone: Bool {
            switch self {
            case .settings, .scheduler, .updates, .releaseMemory:
                return true
            case .main, .library, .wallpaperDetail, .deskStudio:
                return false
            }
        }
    }

    /// A single request travels through both launch arguments (cold start) and
    /// the URL event (already running). Its ID prevents presenting it twice.
    struct Request: Equatable {
        static let launchArgument = "--waifux-ui-request"
        static let launchEnvironmentKey = "WAIFUX_UI_REQUEST"
        let action: Action
        let id: UUID

        init(action: Action, id: UUID = UUID()) {
            self.action = action
            self.id = id
        }

        init?(url: URL) {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.scheme == "waifux", components.host == "ui",
                  components.user == nil, components.password == nil, components.port == nil,
                  let action = Action(rawValue: String(components.path.dropFirst())),
                  action != .releaseMemory,
                  let value = components.queryItems?.first(where: { $0.name == "request" })?.value,
                  let id = UUID(uuidString: value) else { return nil }
            self.init(action: action, id: id)
        }

        var url: URL {
            URL(string: "waifux://ui/\(action.rawValue)?request=\(id.uuidString)")!
        }

        static func from(
            arguments: [String],
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> Request? {
            if let index = arguments.firstIndex(of: launchArgument),
               arguments.indices.contains(index + 1),
               let url = URL(string: arguments[index + 1]),
               let request = Request(url: url) {
                return request
            }
            if let raw = environment[launchEnvironmentKey],
               let url = URL(string: raw),
               let request = Request(url: url) {
                return request
            }
            return nil
        }

        func openConfiguration() -> NSWorkspace.OpenConfiguration {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false // Only the requested window activates the UI.
            configuration.arguments = [Self.launchArgument, url.absoluteString]
            configuration.environment = [Self.launchEnvironmentKey: url.absoluteString]
            return configuration
        }
    }

    struct RequestRouter {
        private(set) var isReady = false
        private var pending: [Action] = []
        private var handledIDs: [UUID] = []

        mutating func receive(_ request: Request) -> Action? {
            guard !handledIDs.contains(request.id) else { return nil }
            handledIDs.append(request.id)
            if handledIDs.count > 64 { handledIDs.removeFirst() }
            if isReady { return request.action }
            pending.append(request.action)
            return nil
        }

        mutating func start(
            arguments: [String],
            environment: [String: String] = ProcessInfo.processInfo.environment,
            launchedWithURLEvent: Bool = false
        ) -> [Action] {
            guard !isReady else { return [] }
            if let request = Request.from(arguments: arguments, environment: environment) {
                _ = receive(request)
            }
            isReady = true
            let actions: [Action]
            if !pending.isEmpty {
                actions = pending
            } else if launchedWithURLEvent {
                // Launched by a URL Apple Event whose `application(_:open:)` has not
                // arrived yet; wait for the URL callback instead of flashing `.main`.
                actions = []
            } else {
                actions = [.main]
            }
            pending.removeAll()
            return actions
        }
    }

    static var handler: ((Action) -> Void)?

    static func perform(_ action: Action) {
        handler?(action)
    }
}
