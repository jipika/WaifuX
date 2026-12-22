import AppKit
import Combine
import SwiftUI

// MARK: - 预览窗口管理器
@MainActor
final class PreviewWindowManager: ObservableObject {
    static let shared = PreviewWindowManager()

    private var windowController: NSWindowController?
    private var windowObservers: [NSObjectProtocol] = []
    @Published private(set) var isPresented = false

    private init() {}

    func closePreview() {
        guard isPresented else { return }
        removeWindowObservers()
        if let window = windowController?.window {
            // 主动断开 hosting view，确保 SwiftUI 视图树立即销毁
            // (PreviewPlayer @StateObject 走 deinit → AVPlayer 停播)
            window.contentView = nil
            WindowSpaceCoordinator.unregister(window)
        }
        windowController?.close()
        windowController = nil
        isPresented = false
        AppDelegate.shared?.refreshBackgroundModeAfterAuxiliaryWindowChange()
    }

    private func removeWindowObservers() {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
    }

    func openPreview(url: URL, aspectRatio: Double? = nil, isWeb: Bool = false, posterURL: URL? = nil) {
        removeWindowObservers()
        if let oldWindow = windowController?.window {
            oldWindow.contentView = nil
            WindowSpaceCoordinator.unregister(oldWindow)
        }
        windowController?.close()
        windowController = nil

        let screen = WindowSpaceCoordinator.referenceWindow?.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let screenFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let maxWidth = max(1000, screenFrame.width * 0.85)
        let maxHeight = max(700, screenFrame.height * 0.85)

        var width = maxWidth
        var height = maxHeight

        // 根据图片实际比例计算窗口尺寸，竖图窗口也保持竖比例
        if let ratio = aspectRatio, ratio > 0 {
            let containerAspect = maxWidth / maxHeight
            if ratio > containerAspect {
                // 图片比容器更宽：宽度撑满，高度按比例
                width = maxWidth
                height = maxWidth / ratio
            } else {
                // 图片比容器更高（含竖图）：高度撑满，宽度按比例
                height = maxHeight
                width = maxHeight * ratio
            }
        }

        let x = screenFrame.midX - width / 2
        let y = screenFrame.midY - height / 2

        let window = NSWindow(
            contentRect: NSRect(x: x, y: y, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = t("预览")
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 400, height: 400)
        WindowSpaceCoordinator.register(window, role: .standardSecondary)

        let hostingView = NSHostingView(
            rootView: WallpaperPreviewSheet(url: url, isWeb: isWeb, posterURL: posterURL)
        )
        // #130/#132：预览含 WKWebView / AVPlayerLayer 平台视图，窗口尺寸已按媒体
        // 比例算好；禁止内容反推窗口尺寸，避免约束更新循环。
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView

        windowController = NSWindowController(window: window)
        windowController?.showWindow(nil)
        WindowSpaceCoordinator.show(window, role: .standardSecondary)
        isPresented = true

        // 监听窗口关闭与最小化/还原（同步状态并接入统一生命周期）
        let closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let closedWindow = window ?? self.windowController?.window
                self.removeWindowObservers()
                // 主动断开 hosting view，触发 SwiftUI .onDisappear /
                // PreviewPlayer.deinit，避免 AVPlayer 在窗口隐藏后继续播放音频
                if let win = self.windowController?.window {
                    win.contentView = nil
                }
                self.windowController = nil
                self.isPresented = false
                if let closedWindow {
                    AppDelegate.shared?.handleAuxiliaryWindowDidClose(closedWindow)
                }
            }
        }
        let miniaturizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMiniaturizeNotification,
            object: window,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                AppDelegate.shared?.refreshBackgroundModeAfterAuxiliaryWindowChange()
            }
        }
        let deminiaturizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: window,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                AppDelegate.shared?.refreshBackgroundModeAfterAuxiliaryWindowChange()
            }
        }
        windowObservers = [closeObserver, miniaturizeObserver, deminiaturizeObserver]
    }
}
