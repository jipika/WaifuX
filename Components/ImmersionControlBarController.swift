import AppKit
import QuartzCore
import SwiftUI

/// 沉浸模式底边极简液态玻璃浮动条控制器（运行于 WaifuXHelper）。
///
/// 交互规则：
/// - 进入沉浸模式时在当前鼠标所在屏幕短暂轻现 1.8 秒后自动收起，让屏幕保持纯净；
/// - 鼠标移至任意屏幕底边热区（距底边 ≤ 14pt）时，胶囊式液态玻璃条弹簧上浮；
/// - 鼠标移离控制条及热区约 0.85 秒后优雅淡出收起；
/// - 复用 `ShortcutHUDController` 的液态玻璃实现（macOS 26+ `NSGlassEffectView` + even-odd 外投影，
///   macOS 14–15 回退 `NSVisualEffectView` + 细高光描边，无 WindowServer 1px 暗边框）。
@MainActor
final class ImmersionControlBarController {
    static let shared = ImmersionControlBarController()

    private static let capsuleHeight: CGFloat = 44
    private static let bottomMargin: CGFloat = 24
    private static let bottomTriggerHeight: CGFloat = 14
    private static let horizontalEdgeInset: CGFloat = 16
    private static let hoverPadding: CGFloat = 18
    private static let autoHideDelay: TimeInterval = 0.85
    private static let introDisplayDelay: TimeInterval = 1.8

    private static let shadowInsetHorizontal: CGFloat = 28
    private static let shadowInsetTop: CGFloat = 24
    private static let shadowInsetBottom: CGFloat = 34

    private let viewModel = ImmersionControlBarViewModel()
    private var panel: NSPanel?
    private var containerView: NSView?
    private var shadowHostView: NSView?
    private var shadowContainerLayer: CALayer?
    private var shadowMaskLayer: CAShapeLayer?
    private var shadowEmitterLayer: CAShapeLayer?
    private var surfaceView: NSView?
    private var hostingController: NSHostingController<ImmersionControlBarView>?

    private var isActivated = false
    private var isVisible = false
    private var activeScreenID: String?
    private var currentCapsuleRectOnScreen: NSRect = .zero
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var hideWorkItem: DispatchWorkItem?
    private var hoverPollTimer: Timer?
    private var animationGeneration: UInt64 = 0

    private init() {}

    func activate() {
        guard BackgroundRuntimeRole.isHelper,
              BackgroundRuntimeRole.allowsDesktopRendering,
              !isActivated
        else { return }

        isActivated = true
        refreshStatus()
        installMouseMonitors()

        // 进入沉浸时在鼠标所在屏轻显一次，提示极简控制条与 Esc 退出
        if let screen = Self.screenContainingMouse() ?? NSScreen.main ?? NSScreen.screens.first {
            showBar(on: screen, autoHideAfter: Self.introDisplayDelay)
        }
    }

    func deactivate() {
        guard isActivated || isVisible || panel != nil else { return }
        isActivated = false
        cancelScheduledHide()
        stopHoverPollTimer()
        removeMouseMonitors()
        hideBar(animated: false)
    }

    func handleScreensChanged() {
        guard isActivated else { return }
        if isVisible {
            guard let targetScreen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == activeScreenID })
                ?? Self.screenContainingMouse()
                ?? NSScreen.screens.first else {
                hideBar(animated: false)
                return
            }
            repositionPanel(on: targetScreen, animated: false)
        }
    }

    func refreshStatus() {
        let targetScreen = NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == activeScreenID })
            ?? Self.screenContainingMouse()
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let video = VideoWallpaperManager.shared
        let we = WallpaperEngineXBridge.shared
        let hasLive = video.isVideoWallpaperActive || we.isControllingExternalEngine
        let isPaused: Bool
        if we.isControllingExternalEngine {
            isPaused = we.isExternalPaused
        } else if let targetScreen, video.isVideoWallpaperActive {
            isPaused = video.isPaused(on: targetScreen)
        } else {
            isPaused = video.isPaused
        }
        viewModel.hasLiveWallpaper = hasLive
        viewModel.isPaused = isPaused
        viewModel.isMuted = video.isMuted

        if isVisible, let targetScreen {
            repositionPanel(on: targetScreen, animated: false)
        }
    }

    // MARK: - 鼠标底边热区监听

    private func installMouseMonitors() {
        removeMouseMonitors()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluatePointerLocation(NSEvent.mouseLocation)
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .mouseEntered, .mouseExited]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.evaluatePointerLocation(NSEvent.mouseLocation)
            }
            return event
        }
    }

    private func removeMouseMonitors() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }

    private func startHoverPollTimer() {
        guard hoverPollTimer == nil else { return }
        hoverPollTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActivated, self.isVisible else { return }
                self.evaluatePointerLocation(NSEvent.mouseLocation)
            }
        }
    }

    private func stopHoverPollTimer() {
        hoverPollTimer?.invalidate()
        hoverPollTimer = nil
    }

    private func evaluatePointerLocation(_ location: NSPoint) {
        guard isActivated else { return }

        // 若鼠标位于当前可见控制条的容差区内，保持常亮
        if isVisible, currentCapsuleRectOnScreen.insetBy(dx: -Self.hoverPadding, dy: -Self.hoverPadding).contains(location) {
            cancelScheduledHide()
            return
        }

        // 检测鼠标是否进入任意屏幕的底边触发热区
        for screen in NSScreen.screens {
            let frame = screen.frame
            let triggerRect = NSRect(
                x: frame.minX + Self.horizontalEdgeInset,
                y: frame.minY,
                width: max(0, frame.width - Self.horizontalEdgeInset * 2),
                height: Self.bottomTriggerHeight
            )
            if triggerRect.contains(location) {
                cancelScheduledHide()
                if !isVisible || activeScreenID != screen.wallpaperScreenIdentifier {
                    refreshStatus()
                    showBar(on: screen, autoHideAfter: nil)
                }
                return
            }
        }

        // 鼠标不在热区也不在控制条内 → 启动延迟自动收起
        if isVisible, hideWorkItem == nil {
            scheduleHide(after: Self.autoHideDelay)
        }
    }

    // MARK: - 面板显隐与弹簧动画

    private func showBar(on screen: NSScreen, autoHideAfter delay: TimeInterval?) {
        guard isActivated else { return }
        cancelScheduledHide()
        animationGeneration &+= 1
        activeScreenID = screen.wallpaperScreenIdentifier

        let panel = ensurePanel()
        panel.level = ImmersionModeManager.controlBarWindowLevel
        let capsuleSize = measureCapsuleSize()
        let fullSize = panelSize(forCapsuleSize: capsuleSize)
        let targetOrigin = targetOrigin(forCapsuleSize: capsuleSize, on: screen)
        currentCapsuleRectOnScreen = NSRect(
            x: targetOrigin.x + Self.shadowInsetHorizontal,
            y: targetOrigin.y + Self.shadowInsetBottom,
            width: capsuleSize.width,
            height: capsuleSize.height
        )

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !isVisible {
            let startOrigin = NSPoint(
                x: targetOrigin.x,
                y: targetOrigin.y - (reduceMotion ? 0 : 12)
            )
            withoutImplicitAnimation {
                applySurfaceGeometry(capsuleSize: capsuleSize, backingScale: screen.backingScaleFactor)
                panel.alphaValue = 0
                panel.setFrame(NSRect(origin: startOrigin, size: fullSize), display: true)
            }
            isVisible = true
            panel.orderFrontRegardless()
            startHoverPollTimer()

            NSAnimationContext.runAnimationGroup { context in
                context.duration = reduceMotion ? 0.12 : 0.24
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
                panel.animator().alphaValue = 1
                panel.animator().setFrameOrigin(targetOrigin)
            }
        } else {
            withoutImplicitAnimation {
                applySurfaceGeometry(capsuleSize: capsuleSize, backingScale: screen.backingScaleFactor)
                panel.alphaValue = 1
                panel.setFrame(NSRect(origin: targetOrigin, size: fullSize), display: true)
            }
            panel.orderFrontRegardless()
        }

        if let delay {
            scheduleHide(after: delay)
        }
    }

    private func repositionPanel(on screen: NSScreen, animated: Bool) {
        guard let panel, isVisible else { return }
        activeScreenID = screen.wallpaperScreenIdentifier
        let capsuleSize = measureCapsuleSize()
        let fullSize = panelSize(forCapsuleSize: capsuleSize)
        let targetOrigin = targetOrigin(forCapsuleSize: capsuleSize, on: screen)
        currentCapsuleRectOnScreen = NSRect(
            x: targetOrigin.x + Self.shadowInsetHorizontal,
            y: targetOrigin.y + Self.shadowInsetBottom,
            width: capsuleSize.width,
            height: capsuleSize.height
        )
        withoutImplicitAnimation {
            applySurfaceGeometry(capsuleSize: capsuleSize, backingScale: screen.backingScaleFactor)
            if animated {
                panel.animator().setFrame(NSRect(origin: targetOrigin, size: fullSize), display: true)
            } else {
                panel.setFrame(NSRect(origin: targetOrigin, size: fullSize), display: true)
            }
        }
        panel.orderFrontRegardless()
    }

    private func scheduleHide(after delay: TimeInterval) {
        cancelScheduledHide()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                let mouse = NSEvent.mouseLocation
                if self.currentCapsuleRectOnScreen.insetBy(dx: -Self.hoverPadding, dy: -Self.hoverPadding).contains(mouse) {
                    self.hideWorkItem = nil
                    return
                }
                self.hideBar(animated: true)
            }
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelScheduledHide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
    }

    private func hideBar(animated: Bool) {
        cancelScheduledHide()
        stopHoverPollTimer()
        animationGeneration &+= 1
        let gen = animationGeneration

        guard let panel else {
            isVisible = false
            return
        }
        guard animated, isVisible else {
            isVisible = false
            panel.alphaValue = 0
            panel.orderOut(nil)
            return
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let exitOrigin = NSPoint(
            x: panel.frame.origin.x,
            y: panel.frame.origin.y - (reduceMotion ? 0 : 8)
        )
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.10 : 0.20
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 1, 1)
            panel.animator().alphaValue = 0
            if !reduceMotion {
                panel.animator().setFrameOrigin(exitOrigin)
            }
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.animationGeneration == gen else { return }
                self.isVisible = false
                self.panel?.orderOut(nil)
            }
        }
    }

    // MARK: - 按钮动作

    private func activeTargetScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.wallpaperScreenIdentifier == activeScreenID })
            ?? Self.screenContainingMouse()
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func handlePreviousWallpaper() {
        guard let screen = activeTargetScreen() else { return }
        _ = StatusBarController.shared.switchToPreviousWallpaper(for: screen)
        scheduleStatusRefreshBurst()
    }

    private func handleNextWallpaper() {
        guard let screen = activeTargetScreen() else { return }
        _ = StatusBarController.shared.switchToNextWallpaper(for: screen)
        scheduleStatusRefreshBurst()
    }

    private func handleTogglePause() {
        guard let screen = activeTargetScreen() else { return }
        _ = StatusBarController.shared.togglePlayback(for: screen)
        refreshStatus()
    }

    private func handleToggleMute() {
        _ = StatusBarController.shared.toggleMutePlayback(requireActiveWallpaper: false)
        refreshStatus()
    }

    private func handleExitImmersion() {
        ImmersionModeManager.shared.exit(reason: "control-bar")
    }

    private func scheduleStatusRefreshBurst() {
        refreshStatus()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.refreshStatus()
        }
    }

    // MARK: - 液态玻璃面板构造（复用 ShortcutHUDController 视觉规范）

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let usesLegacyHairlineBorder: Bool
        if #available(macOS 26.0, *) {
            usesLegacyHairlineBorder = false
        } else {
            usesLegacyHairlineBorder = true
        }

        let rootView = ImmersionControlBarView(
            viewModel: viewModel,
            usesLegacyHairlineBorder: usesLegacyHairlineBorder,
            onPrevious: { [weak self] in self?.handlePreviousWallpaper() },
            onTogglePause: { [weak self] in self?.handleTogglePause() },
            onToggleMute: { [weak self] in self?.handleToggleMute() },
            onNext: { [weak self] in self?.handleNextWallpaper() },
            onExit: { [weak self] in self?.handleExitImmersion() }
        )

        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = []
        hostingController.view.wantsLayer = true
        hostingController.view.layer?.backgroundColor = NSColor.clear.cgColor
        hostingController.view.autoresizingMask = [.width, .height]

        let initialCapsuleSize = measureCapsuleSize(using: hostingController)
        let initialPanelSize = panelSize(forCapsuleSize: initialCapsuleSize)
        let initialCapRect = capsuleRect(for: initialCapsuleSize)

        let created = NSPanel(
            contentRect: NSRect(origin: .zero, size: initialPanelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = false
        created.ignoresMouseEvents = false
        created.isMovable = false
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.isExcludedFromWindowsMenu = true
        created.level = ImmersionModeManager.controlBarWindowLevel
        created.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle, .transient]
        created.animationBehavior = .none
        created.alphaValue = 0

        let views = withoutImplicitAnimation { () -> (
            container: NSView,
            shadowHost: NSView,
            shadowContainer: CALayer,
            holeMask: CAShapeLayer,
            shadowEmitter: CAShapeLayer,
            surface: NSView
        ) in
            let container = NSView(frame: NSRect(origin: .zero, size: initialPanelSize))
            container.wantsLayer = true
            container.layer?.backgroundColor = NSColor.clear.cgColor
            container.layer?.masksToBounds = false
            container.autoresizingMask = [.width, .height]

            let shadowHost = NSView(frame: container.bounds)
            shadowHost.wantsLayer = true
            shadowHost.layer?.backgroundColor = NSColor.clear.cgColor
            shadowHost.layer?.masksToBounds = false
            shadowHost.autoresizingMask = [.width, .height]

            let shadowContainer = CALayer()
            shadowContainer.frame = container.bounds
            shadowContainer.masksToBounds = false

            let holeMask = CAShapeLayer()
            holeMask.frame = container.bounds
            holeMask.fillRule = .evenOdd
            holeMask.fillColor = NSColor.black.cgColor
            shadowContainer.mask = holeMask

            let shadowEmitter = CAShapeLayer()
            shadowEmitter.fillColor = NSColor.black.cgColor
            shadowEmitter.shadowColor = NSColor.black.cgColor
            shadowEmitter.shadowOpacity = 0.26
            shadowEmitter.shadowRadius = 16
            shadowEmitter.shadowOffset = CGSize(width: 0, height: -6)
            shadowContainer.addSublayer(shadowEmitter)
            shadowHost.layer?.addSublayer(shadowContainer)
            container.addSubview(shadowHost)

            let surface: NSView
            let darkAppearance = NSAppearance(named: .darkAqua)
            created.appearance = darkAppearance
            if #available(macOS 26.0, *) {
                let glassView = NSGlassEffectView(frame: initialCapRect)
                glassView.style = .clear
                glassView.tintColor = nil
                glassView.cornerRadius = initialCapsuleSize.height * 0.5
                glassView.appearance = darkAppearance
                hostingController.view.frame = glassView.bounds
                glassView.contentView = hostingController.view
                surface = glassView
            } else {
                let effectView = NSVisualEffectView(frame: initialCapRect)
                effectView.material = .hudWindow
                effectView.blendingMode = .behindWindow
                effectView.state = .active
                effectView.appearance = darkAppearance
                effectView.wantsLayer = true
                effectView.layer?.cornerRadius = initialCapsuleSize.height * 0.5
                effectView.layer?.cornerCurve = .continuous
                effectView.layer?.masksToBounds = true
                hostingController.view.frame = effectView.bounds
                effectView.addSubview(hostingController.view)
                surface = effectView
            }
            container.addSubview(surface)
            created.contentView = container
            return (container, shadowHost, shadowContainer, holeMask, shadowEmitter, surface)
        }

        self.panel = created
        self.containerView = views.container
        self.shadowHostView = views.shadowHost
        self.shadowContainerLayer = views.shadowContainer
        self.shadowMaskLayer = views.holeMask
        self.shadowEmitterLayer = views.shadowEmitter
        self.surfaceView = views.surface
        self.hostingController = hostingController

        withoutImplicitAnimation {
            applySurfaceGeometry(capsuleSize: initialCapsuleSize, backingScale: created.backingScaleFactor)
        }
        return created
    }

    private func measureCapsuleSize(using controller: NSHostingController<ImmersionControlBarView>? = nil) -> NSSize {
        let activeController = controller ?? hostingController
        if let activeController {
            let fitting = activeController.sizeThatFits(in: CGSize(width: 420, height: Self.capsuleHeight))
            return NSSize(
                width: max(180, ceil(fitting.width)),
                height: Self.capsuleHeight
            )
        }
        return NSSize(width: viewModel.hasLiveWallpaper ? 256 : 188, height: Self.capsuleHeight)
    }

    private func panelSize(forCapsuleSize capsuleSize: NSSize) -> NSSize {
        NSSize(
            width: capsuleSize.width + Self.shadowInsetHorizontal * 2,
            height: capsuleSize.height + Self.shadowInsetTop + Self.shadowInsetBottom
        )
    }

    private func capsuleRect(for capsuleSize: NSSize) -> NSRect {
        NSRect(
            x: Self.shadowInsetHorizontal,
            y: Self.shadowInsetBottom,
            width: capsuleSize.width,
            height: capsuleSize.height
        )
    }

    private func targetOrigin(forCapsuleSize capsuleSize: NSSize, on screen: NSScreen) -> NSPoint {
        let frame = screen.frame
        let capsuleX = frame.midX - capsuleSize.width * 0.5
        let capsuleY = frame.minY + Self.bottomMargin
        return NSPoint(
            x: round(capsuleX - Self.shadowInsetHorizontal),
            y: round(capsuleY - Self.shadowInsetBottom)
        )
    }

    private func applySurfaceGeometry(capsuleSize: NSSize, backingScale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let fullSize = panelSize(forCapsuleSize: capsuleSize)
        let fullBounds = CGRect(origin: .zero, size: fullSize)
        let capRect = capsuleRect(for: capsuleSize)
        let radius = capsuleSize.height * 0.5
        let scale = max(backingScale, 1.0)

        containerView?.frame = fullBounds
        shadowHostView?.frame = fullBounds
        shadowContainerLayer?.frame = fullBounds
        shadowContainerLayer?.contentsScale = scale

        if let shadowMaskLayer {
            let holePath = CGMutablePath()
            holePath.addRect(fullBounds)
            holePath.addRoundedRect(in: capRect, cornerWidth: radius, cornerHeight: radius)
            shadowMaskLayer.frame = fullBounds
            shadowMaskLayer.contentsScale = scale
            shadowMaskLayer.path = holePath
        }

        if let shadowEmitterLayer {
            let localBounds = CGRect(origin: .zero, size: capsuleSize)
            let insetBounds = localBounds.insetBy(dx: 1.5, dy: 1.5)
            let insetRadius = max(0, radius - 1.5)
            shadowEmitterLayer.frame = capRect
            shadowEmitterLayer.contentsScale = scale
            shadowEmitterLayer.shadowPath = CGPath(
                roundedRect: localBounds,
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            )
            shadowEmitterLayer.path = CGPath(
                roundedRect: insetBounds,
                cornerWidth: insetRadius,
                cornerHeight: insetRadius,
                transform: nil
            )
        }

        surfaceView?.frame = capRect
        if #available(macOS 26.0, *), let glassView = surfaceView as? NSGlassEffectView {
            glassView.cornerRadius = radius
            hostingController?.view.frame = glassView.bounds
        } else {
            surfaceView?.layer?.cornerRadius = radius
            hostingController?.view.frame = NSRect(origin: .zero, size: capRect.size)
        }
    }

    private func withoutImplicitAnimation<T>(_ work: () -> T) -> T {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        return work()
    }

    private static func screenContainingMouse() -> NSScreen? {
        let loc = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(loc) }
    }
}

// MARK: - SwiftUI 极简浮动条视图

@MainActor
private final class ImmersionControlBarViewModel: ObservableObject {
    @Published var hasLiveWallpaper: Bool = false
    @Published var isPaused: Bool = false
    @Published var isMuted: Bool = false
}

private struct ImmersionControlBarView: View {
    @ObservedObject var viewModel: ImmersionControlBarViewModel
    let usesLegacyHairlineBorder: Bool
    let onPrevious: () -> Void
    let onTogglePause: () -> Void
    let onToggleMute: () -> Void
    let onNext: () -> Void
    let onExit: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            ImmersionBarIconButton(
                symbolName: "backward.end.fill",
                helpText: t("immersion.bar.previous"),
                action: onPrevious
            )

            if viewModel.hasLiveWallpaper {
                ImmersionBarIconButton(
                    symbolName: viewModel.isPaused ? "play.fill" : "pause.fill",
                    helpText: viewModel.isPaused ? t("resumeWallpaper") : t("pauseWallpaper"),
                    action: onTogglePause
                )

                ImmersionBarIconButton(
                    symbolName: viewModel.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    helpText: viewModel.isMuted ? t("statusbar.unmuteWallpaper") : t("statusbar.muteWallpaper"),
                    action: onToggleMute
                )
            }

            ImmersionBarIconButton(
                symbolName: "forward.end.fill",
                helpText: t("immersion.bar.next"),
                action: onNext
            )

            Rectangle()
                .fill(Color.white.opacity(0.18))
                .frame(width: 1, height: 18)
                .padding(.horizontal, 4)

            ImmersionExitButton(
                helpText: t("immersion.bar.exit"),
                action: onExit
            )
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .overlay {
            if usesLegacyHairlineBorder {
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.32),
                                Color.white.opacity(0.08)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.5
                    )
            }
        }
    }
}

private struct ImmersionBarIconButton: View {
    let symbolName: String
    let helpText: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbolName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(isHovered ? 1.0 : 0.86))
                .shadow(color: .black.opacity(0.32), radius: 2, y: 1)
                .frame(width: 32, height: 32)
                .background(
                    Circle()
                        .fill(Color.white.opacity(isHovered ? 0.18 : 0.0))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
    }
}

private struct ImmersionExitButton: View {
    let helpText: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 12, weight: .semibold))
                Text("Esc")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .tracking(0.2)
            }
            .foregroundStyle(Color.white.opacity(isHovered ? 1.0 : 0.90))
            .shadow(color: .black.opacity(0.32), radius: 2, y: 1)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                Capsule()
                    .fill(Color.white.opacity(isHovered ? 0.22 : 0.10))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
    }
}
