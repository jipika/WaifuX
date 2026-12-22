import AppKit
import QuartzCore
import SwiftUI

/// Presents a non-activating window-level Liquid Glass HUD capsule in response to global shortcuts.
@MainActor
final class ShortcutHUDController {
    static let shared = ShortcutHUDController()

    static let minPanelWidth: CGFloat = 148
    static let maxPanelWidth: CGFloat = 340
    static let minPanelHeight: CGFloat = 42
    static let maxPanelHeight: CGFloat = 60
    static let shadowInsetHorizontal: CGFloat = 28
    static let shadowInsetTop: CGFloat = 24
    static let shadowInsetBottom: CGFloat = 36

    private var panel: NSPanel?
    private var containerView: NSView?
    private var shadowHostView: NSView?
    private var shadowContainerLayer: CALayer?
    private var shadowMaskLayer: CAShapeLayer?
    private var shadowEmitterLayer: CAShapeLayer?
    private var surfaceView: NSView?
    private var hostingController: NSHostingController<LiquidGlassShortcutHUDView>?
    private var triggerCount: Int = 0
    private var isVisible = false
    private var dismissTask: Task<Void, Never>?
    private var presentationGeneration: UInt64 = 0
    private var isTerminating = false
    private var isImmersionModeActive = false

    private var preferredWindowLevel: NSWindow.Level {
        isImmersionModeActive
            ? .init(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 3)
            : .statusBar
    }

    func setImmersionMode(_ enabled: Bool) {
        isImmersionModeActive = enabled
        panel?.level = preferredWindowLevel
    }

    private init() {}

    func show(_ payload: ShortcutHUDPayload, on screen: NSScreen? = nil) {
        guard !isTerminating, BackgroundRuntimeRole.allowsDesktopRendering else { return }

        let targetScreen = screen
            ?? Self.screenContainingMouse()
            ?? NSScreen.main
            ?? NSScreen.screensOrderedForDisplay.first
        guard let targetScreen else { return }

        dismissTask?.cancel()
        dismissTask = nil
        presentationGeneration &+= 1
        let generation = presentationGeneration
        triggerCount &+= 1

        let panel = ensurePanel(initialPayload: payload)
        withoutImplicitAnimation {
            hostingController?.rootView = makeHUDView(payload: payload)
        }

        let capsuleSize = hostingController.map { measurePanelSize(using: $0) }
            ?? NSSize(width: Self.minPanelWidth, height: Self.minPanelHeight)
        let fullPanelSize = panelSize(forCapsuleSize: capsuleSize)
        let targetOrigin = targetOrigin(forCapsuleSize: capsuleSize, on: targetScreen)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !isVisible {
            let startOrigin = NSPoint(
                x: targetOrigin.x,
                y: targetOrigin.y - (reduceMotion ? 0 : 8)
            )
            withoutImplicitAnimation {
                applySurfaceGeometry(
                    capsuleSize: capsuleSize,
                    backingScale: targetScreen.backingScaleFactor
                )
                panel.alphaValue = 0
                panel.setFrame(NSRect(origin: startOrigin, size: fullPanelSize), display: true)
            }
            isVisible = true
            panel.orderFrontRegardless()

            NSAnimationContext.runAnimationGroup { context in
                context.duration = reduceMotion ? 0.12 : 0.24
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
                panel.animator().alphaValue = 1
                panel.animator().setFrameOrigin(targetOrigin)
            }
        } else {
            withoutImplicitAnimation {
                applySurfaceGeometry(
                    capsuleSize: capsuleSize,
                    backingScale: targetScreen.backingScaleFactor
                )
                panel.animator().alphaValue = 1
                panel.animator().setFrame(NSRect(origin: targetOrigin, size: fullPanelSize), display: true)
            }
            panel.orderFrontRegardless()
        }

        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self,
                  !Task.isCancelled,
                  !self.isTerminating,
                  self.presentationGeneration == generation,
                  let panel = self.panel else { return }

            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let exitOrigin = NSPoint(
                x: panel.frame.origin.x,
                y: panel.frame.origin.y - (reduceMotion ? 0 : 5)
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
                    guard let self,
                          !self.isTerminating,
                          self.presentationGeneration == generation else { return }
                    self.isVisible = false
                    self.panel?.orderOut(nil)
                }
            }
        }
    }

    func showPreview() {
        let badge = GlobalShortcutSettingsStore.shared.config
            .combo(for: .nextWallpaper)?.displayString ?? "⌥⌘→"
        show(
            ShortcutHUDPayload(
                symbolName: "forward.end.fill",
                title: t("shortcuts.hud.previewTitle"),
                subtitle: t("shortcuts.hud.previewSubtitle"),
                shortcutBadge: badge,
                tone: .accent
            )
        )
    }

    func prepareForProcessTermination() {
        isTerminating = true
        dismissTask?.cancel()
        dismissTask = nil
        isVisible = false
        panel?.orderOut(nil)
        if #available(macOS 26.0, *), let glassView = surfaceView as? NSGlassEffectView {
            glassView.contentView = nil
        }
        panel?.contentView = nil
        shadowEmitterLayer = nil
        shadowMaskLayer = nil
        shadowContainerLayer = nil
        shadowHostView = nil
        containerView = nil
        hostingController = nil
        surfaceView = nil
        panel = nil
    }

    private func ensurePanel(initialPayload: ShortcutHUDPayload) -> NSPanel {
        if let panel {
            return panel
        }

        let hostingController = NSHostingController(rootView: makeHUDView(payload: initialPayload))
        // Keep panel sizing decoupled from AppKit constraints to avoid layout loops on macOS 14/15.
        hostingController.sizingOptions = []
        hostingController.view.wantsLayer = true
        hostingController.view.layer?.backgroundColor = NSColor.clear.cgColor
        hostingController.view.autoresizingMask = [.width, .height]

        let initialCapsuleSize = measurePanelSize(using: hostingController)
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
        // Disable WindowServer's window rim (which draws a 1px dark outline around borderless panels on macOS 26/27);
        // the outer-only soft drop shadow is rendered on `shadowHostView` below.
        created.hasShadow = false
        created.ignoresMouseEvents = true
        created.isMovable = false
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.isExcludedFromWindowsMenu = true
        created.level = preferredWindowLevel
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
            shadowEmitter.shadowOpacity = 0.22
            shadowEmitter.shadowRadius = 14
            shadowEmitter.shadowOffset = CGSize(width: 0, height: -6)
            shadowContainer.addSublayer(shadowEmitter)
            shadowHost.layer?.addSublayer(shadowContainer)
            container.addSubview(shadowHost)

            let surface: NSView
            if #available(macOS 26.0, *) {
                let glassView = NSGlassEffectView(frame: initialCapRect)
                glassView.style = .clear
                glassView.tintColor = nil
                glassView.cornerRadius = initialCapsuleSize.height * 0.5
                hostingController.view.frame = glassView.bounds
                glassView.contentView = hostingController.view
                surface = glassView
            } else {
                let effectView = NSVisualEffectView(frame: initialCapRect)
                effectView.material = .hudWindow
                effectView.blendingMode = .behindWindow
                effectView.state = .active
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
            applySurfaceGeometry(
                capsuleSize: initialCapsuleSize,
                backingScale: created.backingScaleFactor
            )
        }
        return created
    }

    private func makeHUDView(payload: ShortcutHUDPayload) -> LiquidGlassShortcutHUDView {
        let usesLegacyHairlineBorder: Bool
        if #available(macOS 26.0, *) {
            usesLegacyHairlineBorder = false
        } else {
            usesLegacyHairlineBorder = true
        }
        return LiquidGlassShortcutHUDView(
            payload: payload,
            triggerCount: triggerCount,
            usesLegacyHairlineBorder: usesLegacyHairlineBorder
        )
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
            // Keep the shadow-casting fill 1.5pt inside the even-odd cutout so NSGlassEffectView
            // refracts pure desktop pixels with zero dark subpixel fringe along the capsule edge.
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
        } else {
            surfaceView?.layer?.cornerRadius = radius
        }
        hostingController?.view.frame = surfaceView?.bounds ?? CGRect(origin: .zero, size: capsuleSize)
    }

    private func measurePanelSize(
        using hostingController: NSHostingController<LiquidGlassShortcutHUDView>
    ) -> NSSize {
        let measured = hostingController.sizeThatFits(
            in: CGSize(width: Self.maxPanelWidth, height: Self.maxPanelHeight)
        )
        let rawWidth = measured.width.isFinite ? ceil(measured.width) : Self.minPanelWidth
        let rawHeight = measured.height.isFinite ? ceil(measured.height) : Self.minPanelHeight
        return NSSize(
            width: min(max(rawWidth, Self.minPanelWidth), Self.maxPanelWidth),
            height: min(max(rawHeight, Self.minPanelHeight), Self.maxPanelHeight)
        )
    }

    private func targetOrigin(forCapsuleSize capsuleSize: NSSize, on screen: NSScreen) -> NSPoint {
        let visible = screen.visibleFrame
        let rawX = visible.midX - capsuleSize.width * 0.5
        let rawY = visible.minY + 56
        let minX = visible.minX + 12
        let maxX = max(minX, visible.maxX - capsuleSize.width - 12)
        let minY = visible.minY + 12
        let maxY = max(minY, visible.maxY - capsuleSize.height - 12)
        let capsuleOrigin = NSPoint(
            x: round(min(max(rawX, minX), maxX)),
            y: round(min(max(rawY, minY), maxY))
        )
        return NSPoint(
            x: capsuleOrigin.x - Self.shadowInsetHorizontal,
            y: capsuleOrigin.y - Self.shadowInsetBottom
        )
    }

    private func withoutImplicitAnimation<T>(_ body: () -> T) -> T {
        var result: T!
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            result = body()
        }
        return result
    }

    private static func screenContainingMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
    }
}
