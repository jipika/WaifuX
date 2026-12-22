import AppKit
import SwiftUI

/// 桌搭工坊窗口控制器：独立 NSWindow（与设置窗同级），全应用复用同一实例。
/// 关闭窗口只结束工坊视图，不退出主程序 UI；主窗口其他生命周期逻辑保持不变。
@MainActor
final class DeskStudioWindowController: NSObject, NSWindowDelegate {
    static let shared = DeskStudioWindowController()

    private var window: NSWindow?
    private var viewModel: DeskStudioViewModel?
    private(set) var hostingView: NSView?

    var windowForTesting: NSWindow? { window }

    private override init() {
        super.init()
    }

    /// 展示工坊窗口；已存在则复用并前置。
    func show() {
        guard ModuleAvailability.isDeskStudioEnabled else { return }
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            present(window)
            return
        }
        let vm = DeskStudioViewModel()
        let root = DeskStudioView(viewModel: vm)
        let window = ScreenClampedWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1160, height: 653),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = t("desk.window.title")
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(red: 0.075, green: 0.078, blue: 0.098, alpha: 1)
        window.minSize = NSSize(width: 960, height: 600)
        window.isReleasedWhenClosed = false
        window.level = .normal
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]
        if #available(macOS 15.0, *) {
            window.titlebarSeparatorStyle = .none
        }
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.delegate = self
        WindowSpaceCoordinator.register(window, role: .standardSecondary)

        let hosting = EdgeToEdgeHostingView(
            rootView: root
                .environment(\.colorScheme, .dark)
                .environment(\.themeColors, ThemeColors(isDarkMode: true))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
        )
        hosting.sizingOptions = []
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1160, height: 653))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        window.contentView = container
        self.window = window
        self.viewModel = vm
        self.hostingView = hosting
        vm.start()
        window.center()
        present(window)
    }

    /// 从壁纸详情页进入：用详情页当前壁纸作为画作打开工坊。
    /// - Parameters:
    ///   - localFileURL: 已落盘的本地图片文件（原图/已下载文件/临时导出的静帧）
    ///   - title: 画作显示名（壁纸标题）
    func show(withDetailArtwork localFileURL: URL, title: String) {
        guard ModuleAvailability.isDeskStudioEnabled else { return }
        show()
        viewModel?.adoptDetailArtwork(localFileURL: localFileURL, title: title)
    }

    private func present(_ window: NSWindow) {
        let hasVisibleRegular = WindowSpaceCoordinator.hasVisibleRegularSessionWindow(excluding: window)
        WindowSpaceCoordinator.show(
            window,
            role: .standardSecondary,
            activateAllWindows: !hasVisibleRegular
        )
    }

    /// 关闭工坊（从内部按钮触发）。
    func close() {
        window?.performClose(nil)
    }

    /// 精确关闭工坊窗口（供自绘红绿灯调用）。
    func performClose() {
        window?.performClose(nil)
    }

    /// 精确最小化工坊窗口（供自绘红绿灯调用）。
    func performMiniaturize() {
        window?.performMiniaturize(nil)
    }

    /// 精确切换工坊全屏（供自绘红绿灯调用）。
    func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }

    /// 判断窗口是否属于工坊（供 AppDelegate 窗口生命周期分流）。
    func owns(_ candidate: NSWindow?) -> Bool {
        guard let candidate, let window else { return false }
        return candidate === window
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        let closedWindow = (notification.object as? NSWindow) ?? window
        viewModel?.stop()
        viewModel = nil
        hostingView = nil
        window = nil
        if let closedWindow {
            AppDelegate.shared?.handleAuxiliaryWindowDidClose(closedWindow)
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        (NSApp.delegate as? AppDelegate)?.refreshBackgroundModeAfterAuxiliaryWindowChange()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        (NSApp.delegate as? AppDelegate)?.refreshBackgroundModeAfterAuxiliaryWindowChange()
    }
}
