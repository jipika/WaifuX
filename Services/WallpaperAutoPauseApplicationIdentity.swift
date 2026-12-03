/// Auto-pause treats the main interface and background Helper as one app.
/// Bundle identity is used instead of process names, which can be ambiguous.
enum WallpaperAutoPauseApplicationIdentity {
    static func isWaifuX(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier == "com.waifux.app" || bundleIdentifier == "com.waifux.app.helper"
    }

    /// 第三方关窗/最小化特效叠层工具（如 Exit）。
    /// 它们在关窗瞬间依赖 AX 销毁通知并在 `NSStatusWindowLevel` (25) 上播放短暂动画。
    static let windowEffectOverlayBundleIdentifiers: Set<String> = [
        "io.github.kadaliao.Exit"
    ]

    /// Exit 等工具播关窗特效时的叠层窗口层级（`NSStatusWindowLevel` = 25）。
    static let windowEffectOverlayLayer = 25
    /// 过滤同在 layer 25 的菜单栏状态项（`NSStatusBarWindow`，高度约 24–38pt）和 4×4 预热面板。
    static let windowEffectOverlayMinimumDimension = 64.0

    static func isWindowEffectOverlayApplication(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return windowEffectOverlayBundleIdentifiers.contains(bundleIdentifier)
    }

    static func windowEffectOverlayProcessIDs(
        applications: [(bundleIdentifier: String?, processIdentifier: Int32)]
    ) -> Set<Int32> {
        var result: Set<Int32> = []
        for application in applications where isWindowEffectOverlayApplication(application.bundleIdentifier) && application.processIdentifier > 0 {
            result.insert(application.processIdentifier)
        }
        return result
    }

    static func isActiveWindowEffectOverlayWindow(
        ownerPID: Int32,
        layer: Int,
        alpha: Double,
        width: Double,
        height: Double,
        effectOverlayProcessIDs: Set<Int32>
    ) -> Bool {
        effectOverlayProcessIDs.contains(ownerPID)
            && layer == windowEffectOverlayLayer
            && alpha > 0
            && width >= windowEffectOverlayMinimumDimension
            && height >= windowEffectOverlayMinimumDimension
    }

    static func shouldInspectForeground(_ bundleIdentifier: String?) -> Bool {
        !isWaifuX(bundleIdentifier) && bundleIdentifier != "com.apple.finder"
    }

    static func excludedProcessIDs(
        applications: [(bundleIdentifier: String?, processIdentifier: Int32)],
        currentProcessIdentifier: Int32,
        rendererProcessIDs: Set<Int32> = []
    ) -> Set<Int32> {
        // Renderers are command-line children and need not appear in
        // NSWorkspace.runningApplications. Their windows still belong to us,
        // including during first-frame setup when WindowServer reports layer 0.
        var result = rendererProcessIDs.filter { $0 > 0 }
        result.insert(currentProcessIdentifier)
        for application in applications where isWaifuX(application.bundleIdentifier) && application.processIdentifier > 0 {
            result.insert(application.processIdentifier)
        }
        return result
    }

    static func isForeignContentWindow(
        ownerPID: Int32, layer: Int, alpha: Double, excluding processIDs: Set<Int32>
    ) -> Bool {
        !processIDs.contains(ownerPID) && layer == 0 && alpha > 0
    }
}
