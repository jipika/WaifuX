import Combine
import Foundation

/// Shared store for user-configured global shortcuts across UI and Helper processes.
@MainActor
final class GlobalShortcutSettingsStore: ObservableObject {
    static let shared = GlobalShortcutSettingsStore()
    static let preferencesKey = "global_shortcuts_config_v1"

    @Published private(set) var config: GlobalShortcutsConfiguration = .init()

    private var isReloadingPreferences = false
    private var cloudSyncObserver: AnyCancellable?

    private init() {
        // Preferences are loaded after launch completes to avoid _CFXPreferences recursion.
        if BackgroundRuntimeRole.isRemoteUI {
            cloudSyncObserver = NotificationCenter.default.publisher(for: .cloudSyncSettingsImported)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.reloadFromPreferences()
                }
        }
    }

    /// Read-only reload from `WaifuXPreferences`. Never writes back to UserDefaults.
    func reloadFromPreferences() {
        isReloadingPreferences = true
        defer { isReloadingPreferences = false }

        let decoded: GlobalShortcutsConfiguration
        if let data = WaifuXPreferences.shared.data(forKey: Self.preferencesKey),
           let stored = try? JSONDecoder().decode(GlobalShortcutsConfiguration.self, from: data) {
            decoded = stored
        } else {
            decoded = .init()
        }

        if config != decoded {
            config = decoded
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard config.isEnabled != enabled else { return }
        config.isEnabled = enabled
        persistIfNeeded()
    }

    func setShowHUD(_ showHUD: Bool) {
        guard config.showHUD != showHUD else { return }
        config.showHUD = showHUD
        persistIfNeeded()
    }

    /// Assigns or clears a shortcut for `action`. Returns the conflicting action if already bound elsewhere.
    @discardableResult
    func setCombo(_ combo: ShortcutKeyCombo?, for action: GlobalShortcutAction) -> GlobalShortcutAction? {
        if let combo, let conflict = config.conflictingAction(for: combo, excluding: action) {
            return conflict
        }
        guard config.combo(for: action) != combo else { return nil }
        config.setCombo(combo, for: action)
        persistIfNeeded()
        return nil
    }

    func clearAllBindings() {
        guard config.hasAnyBinding else { return }
        config.bindings.removeAll()
        persistIfNeeded()
    }

    private func persistIfNeeded() {
        guard !isReloadingPreferences,
              let data = try? JSONEncoder().encode(config)
        else { return }
        WaifuXPreferences.shared.set(data, forKey: Self.preferencesKey)
    }
}
