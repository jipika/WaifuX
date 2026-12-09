import AppKit
import Carbon.HIToolbox
import Combine

private func globalShortcutCarbonCallback(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else {
        return OSStatus(eventNotHandledErr)
    }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr,
          hotKeyID.signature == GlobalShortcutManager.hotKeySignature,
          let action = GlobalShortcutAction(carbonHotKeyID: hotKeyID.id)
    else {
        return OSStatus(eventNotHandledErr)
    }

    let manager = Unmanaged<GlobalShortcutManager>.fromOpaque(userData).takeUnretainedValue()
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            manager.handleTriggered(action)
        }
    } else {
        Task { @MainActor in
            manager.handleTriggered(action)
        }
    }
    return noErr
}

/// Manages system-wide Carbon hotkeys inside WaifuXHelper and coordinates recording suspension / HUD preview.
@MainActor
final class GlobalShortcutManager: ObservableObject {
    static let shared = GlobalShortcutManager()
    nonisolated static let hotKeySignature: OSType = 0x5746584B // 'WFXK'

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [GlobalShortcutAction: EventHotKeyRef] = [:]
    private var suspendedSessions = Set<String>()
    private var isStarted = false
    private var lastTriggerTimeByAction: [GlobalShortcutAction: TimeInterval] = [:]
    private let debounceInterval: TimeInterval = 0.08

    private init() {}

    func start() {
        guard BackgroundRuntimeRole.isHelper,
              !BackgroundRuntimeRole.isIsolatedTest,
              !isStarted
        else { return }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            globalShortcutCarbonCallback,
            1,
            &eventSpec,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandlerRef
        )

        if status != noErr {
            AppLogger.error(.general, "Failed to install Carbon shortcut handler", metadata: [
                "status": status,
            ])
            return
        }

        isStarted = true
        syncRegistrations()
    }

    func stop() {
        unregisterAllHotKeys()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        suspendedSessions.removeAll()
        isStarted = false
    }

    func syncRegistrations() {
        guard BackgroundRuntimeRole.isHelper,
              !BackgroundRuntimeRole.isIsolatedTest,
              isStarted
        else { return }

        unregisterAllHotKeys()

        let config = GlobalShortcutSettingsStore.shared.config
        guard config.isEnabled, suspendedSessions.isEmpty else { return }

        for action in GlobalShortcutAction.allCases {
            guard let combo = config.combo(for: action),
                  combo.isValidForGlobalRegistration
            else { continue }

            let hotKeyID = EventHotKeyID(
                signature: Self.hotKeySignature,
                id: action.carbonHotKeyID
            )
            var hotKeyRef: EventHotKeyRef?
            let status = RegisterEventHotKey(
                combo.keyCode,
                combo.carbonModifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &hotKeyRef
            )
            if status == noErr, let hotKeyRef {
                hotKeyRefs[action] = hotKeyRef
            } else {
                AppLogger.error(.general, "Failed to register global shortcut", metadata: [
                    "action": action.rawValue,
                    "combo": combo.displayString,
                    "status": status,
                ])
            }
        }
    }

    func setRecordingSuspended(_ suspended: Bool, sessionID: String) {
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.send(
                "shortcuts.setSuspended",
                ["suspended": suspended, "sessionID": sessionID]
            )
            return
        }
        if suspended {
            suspendedSessions.insert(sessionID)
        } else {
            suspendedSessions.remove(sessionID)
        }
        syncRegistrations()
    }

    func clearAllRecordingSuspensions() {
        guard BackgroundRuntimeRole.isHelper, !suspendedSessions.isEmpty else { return }
        suspendedSessions.removeAll()
        syncRegistrations()
    }

    func previewHUD() {
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.send("overlay.shortcutHUDPreview", [:])
            return
        }
        ShortcutHUDController.shared.showPreview()
    }

    private func unregisterAllHotKeys() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
    }

    fileprivate func handleTriggered(_ action: GlobalShortcutAction) {
        let config = GlobalShortcutSettingsStore.shared.config
        guard config.isEnabled, suspendedSessions.isEmpty else { return }

        let now = ProcessInfo.processInfo.systemUptime
        if let lastTime = lastTriggerTimeByAction[action], now - lastTime < debounceInterval {
            return
        }
        lastTriggerTimeByAction[action] = now

        let targetScreen = Self.activeTargetScreen()
        let badge = config.combo(for: action)?.displayString

        let payload: ShortcutHUDPayload
        switch action {
        case .nextWallpaper:
            payload = performNextWallpaper(on: targetScreen, badge: badge)
        case .previousWallpaper:
            payload = performPreviousWallpaper(on: targetScreen, badge: badge)
        case .togglePause:
            payload = performTogglePause(on: targetScreen, badge: badge)
        case .toggleMute:
            payload = performToggleMute(on: targetScreen, badge: badge)
        case .toggleImmersionMode:
            payload = performToggleImmersionMode(badge: badge)
        }

        if config.showHUD {
            ShortcutHUDController.shared.show(payload, on: targetScreen)
        }
    }

    private func performNextWallpaper(on screen: NSScreen?, badge: String?) -> ShortcutHUDPayload {
        guard let screen else {
            return ShortcutHUDPayload(
                symbolName: "photo.on.rectangle.angled",
                title: t("shortcuts.hud.noWallpapers"),
                subtitle: t("shortcuts.hud.noWallpapersDesc"),
                shortcutBadge: badge,
                tone: .neutral
            )
        }
        let result = StatusBarController.shared.switchToNextWallpaper(for: screen)
        guard result.triggered else {
            return ShortcutHUDPayload(
                symbolName: "photo.on.rectangle.angled",
                title: t("shortcuts.hud.noWallpapers"),
                subtitle: t("shortcuts.hud.noWallpapersDesc"),
                shortcutBadge: badge,
                tone: .neutral
            )
        }
        return ShortcutHUDPayload(
            symbolName: "forward.end.fill",
            title: t("shortcuts.hud.nextWallpaper"),
            subtitle: result.title ?? multiScreenSubtitle(for: screen),
            shortcutBadge: badge,
            tone: .accent
        )
    }

    private func performPreviousWallpaper(on screen: NSScreen?, badge: String?) -> ShortcutHUDPayload {
        guard let screen else {
            return ShortcutHUDPayload(
                symbolName: "photo.on.rectangle.angled",
                title: t("shortcuts.hud.noWallpapers"),
                subtitle: t("shortcuts.hud.noWallpapersDesc"),
                shortcutBadge: badge,
                tone: .neutral
            )
        }
        let result = StatusBarController.shared.switchToPreviousWallpaper(for: screen)
        if result.triggered {
            return ShortcutHUDPayload(
                symbolName: "backward.end.fill",
                title: t("shortcuts.hud.previousWallpaper"),
                subtitle: result.title ?? multiScreenSubtitle(for: screen),
                shortcutBadge: badge,
                tone: .accent
            )
        }
        if result.noItems {
            return ShortcutHUDPayload(
                symbolName: "photo.on.rectangle.angled",
                title: t("shortcuts.hud.noWallpapers"),
                subtitle: t("shortcuts.hud.noWallpapersDesc"),
                shortcutBadge: badge,
                tone: .neutral
            )
        }
        return ShortcutHUDPayload(
            symbolName: "backward.end.fill",
            title: t("shortcuts.hud.noPrevious"),
            subtitle: t("shortcuts.hud.noPreviousDesc"),
            shortcutBadge: badge,
            tone: .neutral
        )
    }

    private func performTogglePause(on screen: NSScreen?, badge: String?) -> ShortcutHUDPayload {
        guard let didPause = StatusBarController.shared.togglePlayback(for: screen) else {
            return ShortcutHUDPayload(
                symbolName: "pause.circle",
                title: t("shortcuts.hud.noLiveWallpaper"),
                subtitle: nil,
                shortcutBadge: badge,
                tone: .neutral
            )
        }

        let subtitle = multiScreenSubtitle(for: screen) ?? t("shortcuts.hud.liveWallpaper")
        if didPause {
            return ShortcutHUDPayload(
                symbolName: "pause.fill",
                title: t("shortcuts.hud.paused"),
                subtitle: subtitle,
                shortcutBadge: badge,
                tone: .warning
            )
        }
        return ShortcutHUDPayload(
            symbolName: "play.fill",
            title: t("shortcuts.hud.resumed"),
            subtitle: subtitle,
            shortcutBadge: badge,
            tone: .positive
        )
    }

    private func performToggleMute(on screen: NSScreen?, badge: String?) -> ShortcutHUDPayload {
        guard let newMuted = StatusBarController.shared.toggleMutePlayback() else {
            return ShortcutHUDPayload(
                symbolName: "speaker.slash",
                title: t("shortcuts.hud.noLiveWallpaper"),
                subtitle: nil,
                shortcutBadge: badge,
                tone: .neutral
            )
        }

        if newMuted {
            return ShortcutHUDPayload(
                symbolName: "speaker.slash.fill",
                title: t("shortcuts.hud.muted"),
                subtitle: t("shortcuts.hud.audioOff"),
                shortcutBadge: badge,
                tone: .muted
            )
        }

        let videoManager = VideoWallpaperManager.shared
        let effectiveVolume = screen.map { videoManager.volume(for: $0) } ?? videoManager.volume
        let symbolName: String
        if effectiveVolume < 0.01 {
            symbolName = "speaker.fill"
        } else if effectiveVolume < 0.35 {
            symbolName = "speaker.wave.1.fill"
        } else if effectiveVolume < 0.7 {
            symbolName = "speaker.wave.2.fill"
        } else {
            symbolName = "speaker.wave.3.fill"
        }
        let volumePercent = Int((min(max(effectiveVolume, 0), 1) * 100).rounded())
        return ShortcutHUDPayload(
            symbolName: symbolName,
            title: t("shortcuts.hud.unmuted"),
            subtitle: String(format: t("shortcuts.hud.volumePercent"), volumePercent),
            shortcutBadge: badge,
            tone: .positive
        )
    }

    private func performToggleImmersionMode(badge: String?) -> ShortcutHUDPayload {
        let isActive = ImmersionModeManager.shared.toggle()
        if isActive {
            return ShortcutHUDPayload(
                symbolName: "viewfinder",
                title: t("shortcuts.hud.immersionEntered"),
                subtitle: t("shortcuts.hud.immersionExitHint"),
                shortcutBadge: badge,
                tone: .accent
            )
        }
        return ShortcutHUDPayload(
            symbolName: "arrow.down.right.and.arrow.up.left",
            title: t("shortcuts.hud.immersionExited"),
            subtitle: nil,
            shortcutBadge: badge,
            tone: .neutral
        )
    }

    private func multiScreenSubtitle(for screen: NSScreen?) -> String? {
        guard NSScreen.screens.count > 1 else { return nil }
        if WallpaperSchedulerService.shared.isGlobalDisplaySyncEnabled {
            return t("statusbar.globalDisplaySettings")
        }
        return screen?.localizedName
    }

    private static func activeTargetScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screensOrderedForDisplay.first
    }
}
