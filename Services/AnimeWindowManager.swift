import Foundation
import SwiftUI
import AppKit

// MARK: - 播放器窗口控制器
class AnimePlayerWindowController: NSWindowController {
    let animeId: String
    let viewModel: AnimeDetailViewModel
    let player = NativeVideoPlayer()
    private var didReleaseResources = false
    
    nonisolated(unsafe) private var keyMonitor: Any?
    nonisolated(unsafe) private var mouseMonitor: Any?
    
    init(anime: AnimeSearchResult, viewModel: AnimeDetailViewModel) {
        self.animeId = anime.id
        self.viewModel = viewModel
        
        // 创建窗口（使用 ScreenClampedWindow 获得 macOS 14/15 布局环熔断保护）
        let window = ScreenClampedWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        
        // 窗口设置
        window.title = anime.title
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(Color(hex: "0A0A0C"))
        
        // 隐藏原生标题栏，使用自定义标题栏
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        
        // 设置大小限制
        window.minSize = NSSize(width: 900, height: 500)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        WindowSpaceCoordinator.register(window, role: .standardSecondary)
        if let visibleFrame = WindowSpaceCoordinator.visibleFrame() {
            let origin = NSPoint(
                x: visibleFrame.midX - window.frame.width / 2,
                y: visibleFrame.midY - window.frame.height / 2
            )
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
        
        super.init(window: window)
        
        // 设置代理
        window.delegate = self
        
        // 监听全屏切换通知
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleToggleFullScreen(_:)),
            name: .togglePlayerFullScreen,
            object: nil
        )
        
        // 设置键盘和鼠标事件监听（在 NSHostingView 创建之前注册，
        // 确保优先级高于 SwiftUI 内部事件 monitor，避免空格键被 SwiftUI 焦点系统拦截）
        setupEventMonitors()
        
        // 设置内容视图（传入 player）
        let contentView = AnimePlayerWindow(viewModel: viewModel, player: player)
            .environment(\.colorScheme, .dark)
            .environment(\.themeColors, ThemeColors(isDarkMode: true))
        let playerHosting = EdgeToEdgeHostingView(rootView: contentView)
        // #130/#132：播放器窗尺寸由 NSWindow 管理（minSize 900×500），用普通容器
        // 承载宿主，尺寸单向传递，避免内嵌视频/平台视图反推窗口约束形成布局循环。
        playerHosting.sizingOptions = []
        let playerContainer = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 700))
        playerHosting.frame = playerContainer.bounds
        playerHosting.autoresizingMask = [.width, .height]
        playerContainer.addSubview(playerHosting)
        window.contentView = playerContainer
    }
    
    @objc private func handleToggleFullScreen(_ notification: Notification) {
        guard notification.object as? String == animeId else { return }
        window?.toggleFullScreen(nil)
    }
    
    private func setupEventMonitors() {
        // 键盘事件监听
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let playerWindow = self.window,
                  event.window === playerWindow,
                  playerWindow.isKeyWindow else {
                return event
            }
            
            // 文本输入与附着sheet保留自己的空格/方向键，不能被播放快捷键截走。
            if playerWindow.attachedSheet != nil || playerWindow.firstResponder is NSTextView ||
                event.modifierFlags.intersection([.command, .control, .option]).isEmpty == false {
                return event
            }
            switch event.keyCode {
            case 49: // 空格键
                self.togglePlayPause()
                return nil
            case 123: // 左方向键
                self.player.skip(by: -15)
                return nil
            case 124: // 右方向键
                self.player.skip(by: 15)
                return nil
            case 126: // 上方向键
                let newVolume = min(self.player.playbackVolume + 0.1, 1.0)
                self.player.playbackVolume = newVolume
                self.player.isMuted = false
                return nil
            case 125: // 下方向键
                let newVolume = max(self.player.playbackVolume - 0.1, 0.0)
                self.player.playbackVolume = newVolume
                if newVolume == 0 { self.player.isMuted = true }
                return nil
            case 53: // ESC 键
                if self.window?.styleMask.contains(.fullScreen) == true {
                    self.window?.toggleFullScreen(nil)
                    return nil
                }
                return event
            default:
                return event
            }
        }
        
        // 鼠标移动监听（用于控制栏显隐）
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseEntered, .leftMouseDragged]) { [weak self] event in
            guard let self,
                  let playerWindow = self.window,
                  event.window === playerWindow,
                  playerWindow.isKeyWindow else {
                return event
            }
            self.showControlBar()
            return event
        }
    }
    
    nonisolated private func removeEventMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
    }
    
    private func togglePlayPause() {
        if player.state.isPlaying {
            player.pause()
        } else {
            player.play()
        }
    }
    
    private func showControlBar() {
        // 只负责通知 SwiftUI 显示控制栏，是否自动隐藏由 SwiftUI 根据当前状态决定
        NotificationCenter.default.post(name: .playerShowControlBar, object: animeId)
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
        removeEventMonitors()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    func showWindow() {
        guard let window else { return }
        WindowSpaceCoordinator.show(window, role: .standardSecondary)
    }
    
    func closeWindow() {
        releaseResourcesForClose()
        if let window {
            WindowSpaceCoordinator.unregister(window)
        }
        window?.close()
    }

    private func releaseResourcesForClose() {
        guard !didReleaseResources else { return }
        didReleaseResources = true

        viewModel.releaseForegroundMemory()
        player.releaseResources()
        removeEventMonitors()

        window?.contentView = nil
    }
}

// MARK: - NSWindowDelegate
extension AnimePlayerWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        let closedWindow = (notification.object as? NSWindow) ?? window
        releaseResourcesForClose()
        AnimeWindowManager.shared.windowWillClose(animeId: animeId)
        if let closedWindow {
            AppDelegate.shared?.handleAuxiliaryWindowDidClose(closedWindow)
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        AppDelegate.shared?.refreshBackgroundModeAfterAuxiliaryWindowChange()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        AppDelegate.shared?.refreshBackgroundModeAfterAuxiliaryWindowChange()
    }
    
    func windowWillEnterFullScreen(_ notification: Notification) {
        NotificationCenter.default.post(name: .playerDidEnterFullScreen, object: animeId)
    }
    
    func windowDidExitFullScreen(_ notification: Notification) {
        NotificationCenter.default.post(name: .playerDidExitFullScreen, object: animeId)
    }
}

// MARK: - 动漫窗口管理器
@MainActor
class AnimeWindowManager: ObservableObject {
    static let shared = AnimeWindowManager()
    
    private var windowControllers: [String: AnimePlayerWindowController] = [:]
    private var downloadVerificationWindows: [String: AnimeDownloadVerificationWindowController] = [:]
    
    private init() {}
    
    /// 打开或聚焦播放器窗口
    /// - Returns: 是否创建了新窗口
    @discardableResult
    func openPlayerWindow(for anime: AnimeSearchResult, using viewModel: AnimeDetailViewModel) -> Bool {
        // 检查是否已存在该动漫的窗口
        if let existingController = windowControllers[anime.id] {
            // 已存在，聚焦窗口
            existingController.showWindow()
            return false
        }
        
        // 创建新的窗口控制器
        let controller = AnimePlayerWindowController(anime: anime, viewModel: viewModel)
        windowControllers[anime.id] = controller
        controller.showWindow()
        
        // 规则装载完成后再检索所有源；两步在同一任务里串行，杜绝空规则时检索被静默跳过。
        Task {
            await viewModel.loadRulesAndSearchAllSources()
        }
        
        return true
    }
    
    /// 窗口即将关闭（由 WindowController 调用）
    func windowWillClose(animeId: String) {
        windowControllers.removeValue(forKey: animeId)
    }
    
    func presentDownloadVerification(rule: AnimeRule, episode: AnimeDetail.AnimeEpisodeItem) {
        if let existing = downloadVerificationWindows[rule.id], let window = existing.window {
            WindowSpaceCoordinator.show(window, role: .utilitySecondary)
            return
        }
        guard let url = URL(string: episode.url), ["http", "https"].contains(url.scheme ?? "") else { return }
        let session = CaptchaVerificationSession(rule: rule, startURL: url, replayEpisode: episode, isDownload: true)
        let controller = AnimeDownloadVerificationWindowController(session: session) { [weak self] in
            self?.downloadVerificationWindows.removeValue(forKey: rule.id)
        }
        downloadVerificationWindows[rule.id] = controller
        if let window = controller.window {
            WindowSpaceCoordinator.show(window, role: .utilitySecondary)
        }
    }

    /// 精确关闭指定动漫的播放窗口（供自绘红绿灯调用，不依赖 keyWindow）。
    func performClose(for animeId: String) {
        windowControllers[animeId]?.window?.performClose(nil)
    }

    /// 精确最小化指定动漫的播放窗口（供自绘红绿灯调用，不依赖 keyWindow）。
    func performMiniaturize(for animeId: String) {
        windowControllers[animeId]?.window?.performMiniaturize(nil)
    }

    /// 关闭指定动漫的窗口
    func closeWindow(for animeId: String) {
        windowControllers[animeId]?.closeWindow()
        windowControllers.removeValue(forKey: animeId)
    }

    /// 主窗口进入后台极致释放时，关闭所有独立动漫播放窗口并释放播放器/WebView 资源。
    func closeAllWindowsForMemoryRelease() {
        let controllers = Array(windowControllers.values)
        windowControllers.removeAll()
        controllers.forEach { $0.closeWindow() }
        let verificationControllers = Array(downloadVerificationWindows.values)
        downloadVerificationWindows.removeAll()
        verificationControllers.forEach {
            if let win = $0.window { WindowSpaceCoordinator.unregister(win) }
            $0.close()
        }
    }
}

/// 下载可在播放器关闭或已有sheet时要求验证，使用独立窗口承载同一手动验证页。
@MainActor
private final class AnimeDownloadVerificationWindowController: NSWindowController, NSWindowDelegate {
    private let onClosed: () -> Void
    private var verificationTask: Task<Void, Never>?

    init(session: CaptchaVerificationSession, onClosed: @escaping () -> Void) {
        self.onClosed = onClosed
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = t("player.securityVerification") + " · " + session.rule.name
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        WindowSpaceCoordinator.register(window, role: .utilitySecondary)
        super.init(window: window)
        window.delegate = self
        window.center()
        let hostingView = NSHostingView(rootView: LiquidGlassCaptchaSheet(
            session: session,
            onCancel: { [weak self] in self?.close() },
            onVerified: { [weak self] in
                guard let self, self.verificationTask == nil else { return }
                self.verificationTask = Task { @MainActor [weak self] in
                    await WebViewCookieSync.syncWKWebsiteDataStoreToSharedHTTPCookieStorage()
                    guard let self, !Task.isCancelled else { return }
                    AnimeDownloadEngine.shared.resume(episodeId: session.replayEpisode?.id ?? "", sourceId: session.rule.id)
                    self.close()
                }
            }
        ))
        // #130/#132：验证页含 WKWebView，尺寸由窗口单向传给内容，不参与窗口约束。
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(x: 0, y: 0, width: 940, height: 740)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func windowWillClose(_ notification: Notification) {
        let closedWindow = (notification.object as? NSWindow) ?? window
        verificationTask?.cancel()
        verificationTask = nil
        window?.contentView = nil
        onClosed()
        if let closedWindow {
            AppDelegate.shared?.handleAuxiliaryWindowDidClose(closedWindow)
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        AppDelegate.shared?.refreshBackgroundModeAfterAuxiliaryWindowChange()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        AppDelegate.shared?.refreshBackgroundModeAfterAuxiliaryWindowChange()
    }
}
