import AppKit
import Carbon.HIToolbox
import Combine

private func immersionEscapeCarbonCallback(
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
          hotKeyID.signature == ImmersionModeManager.escapeHotKeySignature,
          hotKeyID.id == ImmersionModeManager.escapeHotKeyID
    else {
        return OSStatus(eventNotHandledErr)
    }

    let manager = Unmanaged<ImmersionModeManager>.fromOpaque(userData).takeUnretainedValue()
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            manager.exit(reason: "escape-hotkey")
        }
    } else {
        Task { @MainActor in
            manager.exit(reason: "escape-hotkey")
        }
    }
    return noErr
}

/// 沉浸模式总控管理器（运行于 WaifuXHelper）。
///
/// 职责：
/// - 将所有在线桌面壁纸窗口（原生视频 / 静态图 Overlay / WE Web / WE Scene）及颗粒蒙层、过渡海报
///   统一临时抬升至 `screenSaver` 层级，覆盖所有应用窗口、桌面图标、小组件、Dock 与菜单栏；
/// - 为无独立壁纸窗的屏幕（系统原生静图模式）以及切壁纸过渡期提供 `screenSaver - 1` 底托窗防漏底；
/// - 桌面时钟/音频挂件保持在 `desktop + 20`，沉浸态自然隐去；
/// - 沉浸期间临时注册免权限 Carbon `Esc` 热键与系统休眠/锁屏自动退出保护；
/// - 协调底边液态玻璃极简浮动条与自动暂停豁免。
@MainActor
final class ImmersionModeManager: ObservableObject {
    static let shared = ImmersionModeManager()

    nonisolated static let escapeHotKeySignature: OSType = 0x57465849 // 'WFXI'
    nonisolated static let escapeHotKeyID: UInt32 = 1

    /// 沉浸模式下统一窗口层级规划（相对 `kCGScreenSaverWindowLevel` = 1000）。
    nonisolated static var baseWindowLevelRawValue: Int {
        Int(CGWindowLevelForKey(.screenSaverWindow))
    }

    static var backdropWindowLevel: NSWindow.Level {
        .init(rawValue: baseWindowLevelRawValue - 1)
    }

    static var wallpaperWindowLevel: NSWindow.Level {
        .init(rawValue: baseWindowLevelRawValue)
    }

    static var overlayWindowLevel: NSWindow.Level {
        .init(rawValue: baseWindowLevelRawValue + 1)
    }

    static var controlBarWindowLevel: NSWindow.Level {
        .init(rawValue: baseWindowLevelRawValue + 2)
    }

    static var hudWindowLevel: NSWindow.Level {
        .init(rawValue: baseWindowLevelRawValue + 3)
    }

    @Published private(set) var isActive: Bool = false

    private var backdropWindows: [String: NSWindow] = [:]
    private var escapeEventHandlerRef: EventHandlerRef?
    private var escapeHotKeyRef: EventHotKeyRef?
    private var localKeyMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var defaultObservers: [NSObjectProtocol] = []
    private var stateCancellables = Set<AnyCancellable>()
    private var isTerminating = false

    private init() {
        // 不读取 UserDefaults，遵守 macOS 26+ _CFXPreferences 约束。
    }

    /// 切换沉浸模式开关，返回切换后的激活状态。
    @discardableResult
    func toggle() -> Bool {
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.send("immersion.toggle", [:])
            return !isActive
        }
        if isActive {
            exit(reason: "toggle")
        } else {
            enter()
        }
        return isActive
    }

    /// 进入全屏沉浸模式。
    func enter() {
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.send("immersion.set", ["active": true])
            return
        }
        guard BackgroundRuntimeRole.isHelper,
              !BackgroundRuntimeRole.isIsolatedTest,
              BackgroundRuntimeRole.allowsDesktopRendering,
              !isTerminating,
              !isActive
        else { return }

        guard !NSScreen.screens.isEmpty else { return }

        isActive = true
        AppLogger.info(.wallpaper, "Entering immersion mode", metadata: [
            "screens": NSScreen.screens.count,
        ])

        // 1. 先建每屏底托窗（系统原生静图展示 + 切壁纸防漏底护盾）
        rebuildBackdropWindows()

        // 2. 通知所有渲染器与蒙层抬升层级，并豁免自动暂停
        applyImmersionStateToRenderers(true)

        // 3. 注册临时 Esc 退出热键与系统安全退出监听
        installEscapeExitHandlers()
        installLifecycleObservers()
        installWallpaperStateSubscriptions()

        // 4. 启动底边极简液态玻璃浮动条（初见轻显后自动收起）
        ImmersionControlBarController.shared.activate()

        // 5. 同步菜单栏文案
        StatusBarController.shared.refreshImmersionMenuState()
    }

    /// 退出沉浸模式，瞬间归还桌面层级并清理所有临时窗口与热键。
    func exit(reason: String = "user") {
        if BackgroundRuntimeRole.isRemoteUI {
            BackgroundRuntimeBridge.send("immersion.set", ["active": false])
            return
        }
        guard isActive else { return }

        isActive = false
        AppLogger.info(.wallpaper, "Exiting immersion mode", metadata: [
            "reason": reason,
        ])

        // 1. 立刻注销 Esc 热键与系统监听
        removeEscapeExitHandlers()
        removeLifecycleObservers()
        stateCancellables.removeAll()

        // 2. 收起浮动条
        ImmersionControlBarController.shared.deactivate()

        // 3. 归还所有渲染器与蒙层层级，恢复自动暂停判定
        applyImmersionStateToRenderers(false)

        // 4. 销毁底托窗
        teardownBackdropWindows()

        // 5. 同步菜单栏文案
        StatusBarController.shared.refreshImmersionMenuState()
    }

    /// 壁纸切换、播放/静音变化或桌面图更新时调用，保持底托与浮动条同步。
    func handleWallpaperStateDidChange() {
        guard isActive, BackgroundRuntimeRole.isHelper else { return }
        rebuildBackdropWindows()
        ImmersionControlBarController.shared.refreshStatus()
    }

    /// 进程退出前的安全清理。
    func prepareForProcessTermination() {
        isTerminating = true
        if isActive {
            exit(reason: "termination")
        } else {
            removeEscapeExitHandlers()
            removeLifecycleObservers()
            teardownBackdropWindows()
            ImmersionControlBarController.shared.deactivate()
        }
    }

    // MARK: - 渲染器联动

    private func applyImmersionStateToRenderers(_ enabled: Bool) {
        VideoWallpaperManager.shared.setImmersionMode(enabled)
        StaticImageWallpaperOverlayManager.shared.setImmersionMode(enabled)
        WallpaperEngineXBridge.shared.setImmersionMode(enabled)
        StaticWallpaperGrainManager.shared.setImmersionMode(enabled)
        SceneTransitionPosterPresenter.shared.setImmersionMode(enabled)
        ShortcutHUDController.shared.setImmersionMode(enabled)
        DynamicWallpaperAutoPauseManager.shared.setImmersionModeActive(enabled)
    }

    // MARK: - 底托窗（系统原生静图 + 切壁纸防漏底）

    private func rebuildBackdropWindows() {
        let screens = NSScreen.screens
        let activeScreenIDs = Set(screens.map(\.wallpaperScreenIdentifier))

        // 移除已断开屏幕的底托窗
        for (screenID, window) in backdropWindows where !activeScreenIDs.contains(screenID) {
            window.orderOut(nil)
            window.contentView = nil
            backdropWindows.removeValue(forKey: screenID)
        }

        for screen in screens {
            let screenID = screen.wallpaperScreenIdentifier
            let window = backdropWindows[screenID] ?? makeBackdropWindow(for: screen)
            window.setFrame(screen.frame, display: false)
            window.level = Self.backdropWindowLevel
            updateBackdropContent(of: window, for: screen, screenID: screenID)
            backdropWindows[screenID] = window
            window.orderFrontRegardless()
        }
    }

    private func makeBackdropWindow(for screen: NSScreen) -> NSWindow {
        let window = NSWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.level = Self.backdropWindowLevel
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.isMovable = false
        window.animationBehavior = .none
        window.setFrame(screen.frame, display: false)
        return window
    }

    private func updateBackdropContent(of window: NSWindow, for screen: NSScreen, screenID: String) {
        let hasDedicatedWallpaperWindow =
            VideoWallpaperManager.shared.hasActiveVideoWindow(for: screenID)
            || StaticImageWallpaperOverlayManager.shared.hasActiveImageWindow(for: screenID)
            || WallpaperEngineXBridge.shared.isManaging(screenID: screenID)

        if hasDedicatedWallpaperWindow {
            // 已有上层专用壁纸窗口，底托仅作纯黑防漏底护盾（避免重复解码图片耗内存）
            if !(window.contentView is ImmersionBlackBackdropView) {
                let view = ImmersionBlackBackdropView(frame: NSRect(origin: .zero, size: screen.frame.size))
                view.autoresizingMask = [.width, .height]
                window.contentView = view
            }
            return
        }

        // 系统原生静图模式：读取系统当前桌面图铺满底托窗
        let imageURL = NSWorkspace.shared.desktopImageURL(for: screen)
        let imageView: ImmersionStaticBackdropView
        if let existing = window.contentView as? ImmersionStaticBackdropView {
            imageView = existing
        } else {
            imageView = ImmersionStaticBackdropView(frame: NSRect(origin: .zero, size: screen.frame.size))
            imageView.autoresizingMask = [.width, .height]
            window.contentView = imageView
        }
        imageView.frame = NSRect(origin: .zero, size: screen.frame.size)
        imageView.configure(imageURL: imageURL)
    }

    private func teardownBackdropWindows() {
        for (_, window) in backdropWindows {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        backdropWindows.removeAll()
    }

    // MARK: - 临时 Esc 退出热键（免辅助功能权限）

    private func installEscapeExitHandlers() {
        removeEscapeExitHandlers()

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            immersionEscapeCarbonCallback,
            1,
            &eventSpec,
            Unmanaged.passUnretained(self).toOpaque(),
            &escapeEventHandlerRef
        )
        if handlerStatus == noErr {
            let hotKeyID = EventHotKeyID(
                signature: Self.escapeHotKeySignature,
                id: Self.escapeHotKeyID
            )
            var ref: EventHotKeyRef?
            let regStatus = RegisterEventHotKey(
                UInt32(kVK_Escape),
                0,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if regStatus == noErr, let ref {
                escapeHotKeyRef = ref
            } else {
                AppLogger.error(.wallpaper, "Failed to register temporary immersion Escape hotkey", metadata: [
                    "status": regStatus,
                ])
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == UInt16(kVK_Escape) {
                Task { @MainActor [weak self] in
                    self?.exit(reason: "escape-local")
                }
                return nil
            }
            return event
        }
    }

    private func removeEscapeExitHandlers() {
        if let ref = escapeHotKeyRef {
            UnregisterEventHotKey(ref)
            escapeHotKeyRef = nil
        }
        if let handler = escapeEventHandlerRef {
            RemoveEventHandler(handler)
            escapeEventHandlerRef = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    // MARK: - 系统生命周期保护（锁屏 / 休眠 / 多屏变更）

    private func installLifecycleObservers() {
        removeLifecycleObservers()

        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.exit(reason: "system-sleep")
                }
            }
        )
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.exit(reason: "screen-sleep")
                }
            }
        )

        let distCenter = DistributedNotificationCenter.default()
        distributedObservers.append(
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.exit(reason: "screen-locked")
                }
            }
        )

        let nc = NotificationCenter.default
        defaultObservers.append(
            nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    if NSScreen.screens.isEmpty {
                        self.exit(reason: "no-screens")
                        return
                    }
                    self.rebuildBackdropWindows()
                    self.applyImmersionStateToRenderers(true)
                    ImmersionControlBarController.shared.handleScreensChanged()
                }
            }
        )
    }

    private func removeLifecycleObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            wsCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        let distCenter = DistributedNotificationCenter.default()
        for observer in distributedObservers {
            distCenter.removeObserver(observer)
        }
        distributedObservers.removeAll()

        let nc = NotificationCenter.default
        for observer in defaultObservers {
            nc.removeObserver(observer)
        }
        defaultObservers.removeAll()
    }

    private func installWallpaperStateSubscriptions() {
        stateCancellables.removeAll()
        let video = VideoWallpaperManager.shared
        let overlay = StaticImageWallpaperOverlayManager.shared
        let bridge = WallpaperEngineXBridge.shared

        Publishers.MergeMany(
            video.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            overlay.$stateChangeSignal.map { _ in () }.eraseToAnyPublisher(),
            bridge.$renderStateChangeCount.map { _ in () }.eraseToAnyPublisher(),
            bridge.$isExternalPaused.map { _ in () }.eraseToAnyPublisher(),
            CurrentWallpaperService.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        )
        .debounce(for: .milliseconds(80), scheduler: RunLoop.main)
        .sink { [weak self] _ in
            self?.handleWallpaperStateDidChange()
        }
        .store(in: &stateCancellables)
    }
}

// MARK: - 底托视图

private final class ImmersionBlackBackdropView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    required init?(coder: NSCoder) { fatalError() }
}

private final class ImmersionStaticBackdropView: NSView {
    private var currentURL: URL?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspectFill
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(imageURL: URL?) {
        guard currentURL != imageURL else { return }
        currentURL = imageURL
        guard let imageURL,
              let image = NSImage(contentsOf: imageURL),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            layer?.contents = nil
            return
        }
        layer?.contents = cgImage
    }
}
